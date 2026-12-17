#if DEBUG && POKI_LEARNING_LAB
import UserNotifications
import AppIntents
import UniformTypeIdentifiers
import SwiftUI

struct LocalHistoryConsent {
    let id = UUID()
    let deadline: ContinuousClock.Instant
    let apps: LocalHistoryPolicy

    func allows(_ ticket: UUID, now: ContinuousClock.Instant, unlocked: Bool, recording: Bool) -> Bool {
        ticket == id && now < deadline && unlocked && recording
    }

    @MainActor
    func sampleIfAllowed(ticket: UUID, now: () -> ContinuousClock.Instant = { .now },
                         eligible: () -> Bool, read: () async -> HistoryBridge.Read?) async -> HistoryBridge.Read? {
        guard id == ticket, now() < deadline, eligible() else { return nil }
        let sample = await read()
        guard now() < deadline, eligible() else { return nil }
        return sample
    }
}

enum LocalHistoryPolicy: Equatable, Sendable {
    case exclude([String])
    case include([String])

    @MainActor
    static func current(_ capture: HistoryCapture) -> Self? {
        guard capture.enabled else { return nil }
        if capture.listMode == .exclude { return .exclude(capture.excluded) }
        let policy = Self.include(capture.included)
        return capture.included.contains(where: policy.allows) ? policy : nil
    }

    @MainActor
    func allows(_ app: String) -> Bool {
        guard !HistoryAppNames.isProcess(app), !HistoryCapture.isWeb(app),
              app.lowercased() != "com.apple.springboard" else { return false }
        switch self {
        case .exclude(let apps): return HistoryCapture.keeps(app, mode: .exclude, list: apps)
        case .include(let apps): return HistoryCapture.keeps(app, mode: .include, list: apps)
        }
    }

    @MainActor
    func source(_ supplied: String?) -> String? {
        let value = supplied?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if value.isEmpty {
            guard case .exclude = self, allows(ScreenHistoryOCR.unknownApp) else { return nil }
            return ScreenHistoryOCR.unknownApp
        }
        let app = DynamicApps.id(forName: value) ?? (KnownApps.byID[value.lowercased()] == nil ? KnownApps.find(value)?.id : nil) ?? value
        return allows(app) ? app : nil
    }
}

struct HistoryCadence {
    enum Trigger { case timer, appOpened, refresh, push }
    private var lastAttempt: ContinuousClock.Instant?
    private var lastSystem: ContinuousClock.Instant?
    private var unchanged = false

    var interval: Duration { .seconds(unchanged ? 300 : 120) }

    mutating func admit(_ trigger: Trigger, now: ContinuousClock.Instant) -> Bool {
        if let lastAttempt, lastAttempt.duration(to: now) < .seconds(60) { return false }
        if trigger == .refresh || trigger == .push {
            if let lastSystem, lastSystem.duration(to: now) < .seconds(1800) { return false }
            lastSystem = now
        }
        lastAttempt = now
        return true
    }

    mutating func completed(changed: Bool) { unchanged = !changed }
}

@MainActor
@Observable
final class LocalHistory {
    static let shared = LocalHistory()
    private var session: Task<Void, Never>?
    private(set) var recording = false
    private(set) var pausedForTask = false
    private(set) var taskRevision = 0
    var openSettings = false
    private var consent: LocalHistoryConsent?
    private var pendingWrite: HistoryStore.WritePermit?
    private var reading = false
    private var cadence = HistoryCadence()
    private var previous: Int?
    private(set) var deadline: Date?
    private(set) var count = 0
    private(set) var unavailable = false
    private(set) var lastSaved: Date?
    private(set) var attempts = 0
    var active: Bool { session != nil }
    var isAuthorized: Bool {
        guard let consent else { return false }
        return ContinuousClock.now < consent.deadline
    }

    func start(model: AppModel, waitForShortcut: Bool = false) {
        guard !active else { return }
        guard let apps = LocalHistoryPolicy.current(.shared), HistoryLock.shared.unlocked, UIApplication.shared.applicationState == .active,
              Self.powerAllowsSampling,
              model.registerHistory(self) else { unavailable = true; return }
        pausedForTask = false
        unavailable = false
        count = 0
        previous = nil
        lastSaved = nil
        attempts = 0
        cadence = HistoryCadence()
        session = Task { [self] in
            defer {
                session = nil
                deadline = nil
                model.unregisterHistory(self)
            }
            let limit = ContinuousClock.now.advanced(by: .seconds(8 * 3600))
            deadline = Date.now.addingTimeInterval(8 * 3600)
            guard !Task.isCancelled else { return }
            if apps == LocalHistoryPolicy.current(.shared) {
                consent = LocalHistoryConsent(deadline: limit, apps: apps)
                let events = [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification,
                              UIApplication.didEnterBackgroundNotification, UIApplication.didBecomeActiveNotification,
                              UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.protectedDataWillBecomeUnavailableNotification]
                let subscriptions = events.map { event in
                    NotificationCenter.default.addObserver(forName: event, object: nil, queue: .main) { _ in
                        MainActor.assumeIsolated { LocalHistory.shared.conditionsChanged() }
                    }
                }
                Task { @MainActor [weak self] in
                    let granted = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                    if granted == true, self?.recording == true, self?.pausedForTask == false, self?.isAuthorized == true {
                        SensesNotice.postIfDue()
                    }
                }
                if !waitForShortcut { activate() }
                try? await Task.sleep(until: limit, clock: .continuous)
                for token in subscriptions { NotificationCenter.default.removeObserver(token) }
            } else { unavailable = !Task.isCancelled }
            pendingWrite?.revoke()
            pendingWrite = nil
            consent = nil
            recording = false
            SensesNotice.clear()
        }
    }

    private func activate() {
        guard !recording, isAuthorized else { return }
        recording = true
        conditionsChanged()
    }

    func startFromShortcut() async throws {
        validate()
        guard isAuthorized else { throw SensesError.authorization }
        activate()
        if !pausedForTask { SensesNotice.postIfDue() }
    }

    func taskChanged(busy: Bool) {
        guard pausedForTask != busy else { return }
        pausedForTask = busy
        taskRevision += 1
        conditionsChanged()
    }

    func stop() {
        recording = false
        SensesNotice.clear()
        pendingWrite?.revoke()
        pendingWrite = nil
        consent = nil
        session?.cancel()
    }

    private static var powerAllowsSampling: Bool {
        !ProcessInfo.processInfo.isLowPowerModeEnabled && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    func conditionsChanged() {
        pendingWrite?.revoke()
    }

    func validate() {
        guard let consent else { return }
        if ContinuousClock.now >= consent.deadline ||
            consent.apps != LocalHistoryPolicy.current(.shared) {
            stop()
        }
    }

    private func permitted(_ ticket: UUID) -> Bool {
        !Task.isCancelled && Self.powerAllowsSampling && consent?.allows(ticket, now: .now,
            unlocked: UIApplication.shared.isProtectedDataAvailable && !HistoryCapture.shared.screenOff,
            recording: recording && !pausedForTask) == true
    }

    func canSave(source: String) -> Bool {
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let consent, !reading, permitted(consent.id), consent.apps == LocalHistoryPolicy.current(.shared) else { return false }
        return consent.apps.source(source) != nil
    }

    func receive(_ image: IntentFile?, text: String? = nil, source: String?, after: String? = nil) async throws -> Bool {
        validate()
        guard let current = consent, recording else { throw SensesError.authorization }
        let supplied = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasText = supplied?.isEmpty == false
        guard hasText || image != nil else { throw SensesError.image }
        let ticket = current.id
        guard !reading, permitted(ticket), let app = current.apps.source(source),
              after == nil || current.apps.source(after)?.caseInsensitiveCompare(app) == .orderedSame,
              cadence.admit(.appOpened, now: .now) else { return false }
        let revision = HistoryCapture.accessRevision
        let task = taskRevision
        SensesNotice.postIfDue()
        attempts += 1
        let attemptDeadline = min(current.deadline, ContinuousClock.now.advanced(by: .seconds(10)))
        reading = true
        var stored = false
        defer { reading = false; cadence.completed(changed: stored) }
        let result = await current.sampleIfAllowed(ticket: ticket, eligible: {
            self.permitted(current.id) && task == self.taskRevision && revision == HistoryCapture.accessRevision
        }, read: {
            if let supplied, hasText {
                guard supplied.utf8.count <= 128 * 1024 else { return nil }
                return ScreenHistoryOCR.reduce(supplied.components(separatedBy: .newlines), app: app)
            }
            guard let image else { return nil }
            return await ScreenHistoryOCR.read(image, app: app)
        })
        guard let sample = result, permitted(current.id), task == taskRevision, revision == HistoryCapture.accessRevision,
              current.apps.allows(sample.app) else { return false }
        var hash = Hasher()
        hash.combine(sample.app)
        hash.combine(sample.text)
        let digest = hash.finalize()
        guard previous != digest, await save(deadline: attemptDeadline, revision: revision, write: {
            await HistoryCapture.shared.storeLocal(sample, permit: $0)
        }),
              consent?.id == ticket else { return false }
        previous = digest
        AppLog.shared.add("history", hasText ? "saved from Shortcuts text" : "saved from Shortcuts screenshot OCR")
        stored = true
        return true
    }

    func save(deadline: ContinuousClock.Instant, revision: UInt64,
              write: (HistoryStore.WritePermit) async -> Bool) async -> Bool {
        let permit = HistoryStore.WritePermit(deadline: deadline, revision: revision)
        pendingWrite = permit
        defer { if pendingWrite === permit { pendingWrite = nil } }
        guard await write(permit), pendingWrite === permit else { return false }
        count += 1
        lastSaved = .now
        return true
    }

    func appOpened(_ image: IntentFile? = nil, source: String? = nil) async throws -> Bool {
        guard let image else { throw SensesError.image }
        return try await receive(image, source: source)
    }
}

enum SensesNotice {
    static let id = "poki.senses.recording"
    static let interval: TimeInterval = 4 * 3600

    static func due(now: Date, last: Date?, calendar: Calendar = .current) -> Bool {
        (8..<21).contains(calendar.component(.hour, from: now)) && now.timeIntervalSince(last ?? .distantPast) >= interval
    }

    static func content() -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.text("Senses is on")
        content.body = AppLocalization.text("Poki is collecting screen information for Senses. Tap to manage Screen History.")
        content.interruptionLevel = .active
        return content
    }

    @MainActor static func postIfDue() {
        let now = Date()
        let key = id + ".last"
        guard due(now: now, last: UserDefaults.standard.object(forKey: key) as? Date) else { return }
        UserDefaults.standard.set(now, forKey: key)
        NoticeDelivery.post(UNNotificationRequest(identifier: id, content: content(), trigger: nil), replacing: .both,
                            validUntil: Calendar.current.date(bySettingHour: 21, minute: 0, second: 0, of: now))
    }

    static func clear() { NoticeDelivery.clear(id, .both) }
}

enum SensesError: LocalizedError {
    case authorization, image
    var errorDescription: String? {
        switch self {
        case .authorization: AppLocalization.text("Open Screen History in Poki and allow a shortcut to start Senses.")
        case .image: AppLocalization.text("Pass screen text or a screenshot to Save Screen to History.")
        }
    }
}

struct StartSensesIntent: AppIntent {
    static let title = LocalizedStringResource("Start Senses", table: "Entry")
    static let description = IntentDescription(LocalizedStringResource("Start collecting Screen History with your current permission and app list.", table: "Entry"))
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult {
        try await LocalHistory.shared.startFromShortcut()
        return .result()
    }
}

struct StopSensesIntent: AppIntent {
    static let title = LocalizedStringResource("Stop Senses", table: "Entry")
    static let description = IntentDescription(LocalizedStringResource("Stop Screen History and revoke permission to start it from Shortcuts.", table: "Entry"))
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult {
        LocalHistory.shared.stop()
        return .result()
    }
}

struct SampleScreenHistoryIntent: AppIntent {
    static let title = LocalizedStringResource("Sample Screen History", table: "Entry")
    static let description = IntentDescription(LocalizedStringResource("Read a screenshot supplied by Shortcuts while Screen History is recording.", table: "Entry"))
    static let openAppWhenRun = false
    @Parameter(title: LocalizedStringResource("Screenshot", table: "Entry"), supportedContentTypes: [.image])
    var screenshot: IntentFile?
    @Parameter(title: LocalizedStringResource("App name or bundle ID", table: "Entry"))
    var sourceApp: String?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        .result(value: try await LocalHistory.shared.appOpened(screenshot, source: sourceApp))
    }
}

struct CanSaveScreenIntent: AppIntent {
    static let title = LocalizedStringResource("Can Save Screen to History", table: "Entry")
    static let description = IntentDescription(LocalizedStringResource("Check permission and the current app before collecting anything.", table: "Entry"))
    static let openAppWhenRun = false
    @Parameter(title: LocalizedStringResource("App name or bundle ID", table: "Entry"))
    var sourceApp: String

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        .result(value: LocalHistory.shared.canSave(source: sourceApp))
    }
}

struct SaveScreenToHistoryIntent: AppIntent {
    static let title = LocalizedStringResource("Save Screen to History", table: "Entry")
    static let description = IntentDescription(LocalizedStringResource("Save text from Shortcuts or recognize a screenshot on this iPhone. Poki does not keep the image.", table: "Entry"))
    static let openAppWhenRun = false

    @Parameter(title: LocalizedStringResource("Screen text", table: "Entry"))
    var screenText: String?
    @Parameter(title: LocalizedStringResource("Screenshot", table: "Entry"), supportedContentTypes: [.image])
    var screenshot: IntentFile?
    @Parameter(title: LocalizedStringResource("App name or bundle ID", table: "Entry"))
    var sourceApp: String?
    @Parameter(title: LocalizedStringResource("App after capture", table: "Entry"))
    var appAfterCapture: String?

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        .result(value: try await LocalHistory.shared.receive(screenshot, text: screenText, source: sourceApp, after: appAfterCapture))
    }
}

struct LocalHistorySection: View {
    @Environment(AppModel.self) private var model: AppModel?
    @ObservedObject private var capture = HistoryCapture.shared
    @State private var history = LocalHistory.shared

    var body: some View {
        Section {
            if history.active {
                if let end = history.deadline {
                    LabeledContent("Permission expires") { Text(end, style: .time) }
                }
                LabeledContent("Local samples", value: history.count.formatted())
                if let date = history.lastSaved {
                    LabeledContent("Last saved") { Text(date, style: .time) }
                }
                Button("Stop Recording", role: .destructive) { history.stop() }
            } else if !capture.enabled {
                Text("Turn on Screen History and review your app list before recording.").settingsFooter()
            } else if let model, LocalHistoryPolicy.current(capture) != nil {
                if capture.listMode == .exclude {
                    Text("Only send screenshots from apps you want Poki to remember.").settingsFooter()
                }
                Button {
                    Task {
                        guard await HistoryLock.shared.open() else { return }
                        history.start(model: model)
                    }
                } label: {
                    Label("Start Screen History", systemImage: "record.circle")
                }
                Button("Allow Start Senses from Shortcuts") {
                    Task {
                        guard await HistoryLock.shared.open() else { return }
                        history.start(model: model, waitForShortcut: true)
                    }
                }
                if history.unavailable {
                    Text("Turn off Low Power Mode and try again when the phone is cool and idle.").settingsFooter()
                }
            } else {
                Text("Choose which apps Poki can read before starting.").settingsFooter()
            }
            NavigationLink {
                HistoryAutomationGuide()
            } label: {
                Label("Set Up Screen History in Shortcuts", systemImage: "bolt")
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Poki only reads text or screenshots from Shortcuts. It saves text, not images. Exclusions need the correct app name. Filters may miss private information.")
                Text("Poki sends occasional daytime reminders if notifications are allowed. Stop recording here or with Stop Senses in Shortcuts.")
            }.settingsFooter()
        }
    }
}

private struct HistoryAutomationGuide: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            Section {
                Label("In Shortcuts, create an App automation. Choose one safe app and Is Opened.", systemImage: "1.circle")
                Label("Wait a second if needed. Use Get Current App and pass its bundle ID to Can Save Screen to History. Continue only if true.", systemImage: "2.circle")
                Label("On iOS 27, add Get What’s On Screen and choose Text. If that app gives no text, use Take Screenshot instead.", systemImage: "3.circle")
                Label("Get Current App again. In Save Screen to History, pass Screen text or Screenshot and both app IDs in order.", systemImage: "4.circle")
                Label("Choose Run Immediately if available. Check the prompts and start Screen History in Poki.", systemImage: "5.circle")
            } header: {
                Text("When an app opens").settingsHeader()
            } footer: {
                Text("Without an app ID, exclusions cannot be checked and Include Only skips the sample. A quick app switch may capture the wrong screen. Never choose sensitive apps.").settingsFooter()
            }
            Section {
                Text("For longer reading sessions, add separate Time of Day automations or a Focus change. Reuse the same app checks and only continue for apps you chose.")
            } header: {
                Text("At other times").settingsHeader()
            }
            Button("Create Shortcut") {
                if let url = URL(string: "shortcuts://create-shortcut") { openURL(url) }
            }
        }
        .navigationTitle(AppLocalization.text("Set Up Screen History in Shortcuts"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
