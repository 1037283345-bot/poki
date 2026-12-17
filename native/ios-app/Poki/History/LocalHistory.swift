#if DEBUG && POKI_LEARNING_LAB
import UserNotifications
import AppIntents
import BackgroundTasks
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
}

enum LocalHistorySample {
    static func reduce(_ nodes: [PKElementNode], app: String) -> HistoryBridge.Read? {
        guard nodes.count < 10_000, !nodes.contains(where: {
            $0.depth >= 63 || $0.type.hasSuffix("Field") || ["Keyboard", "TextView"].contains($0.type)
        }) else { return nil }
        var lines = [String]()
        var title = ""
        for node in nodes where ["NavigationBar", "StaticText", "Button", "Switch"].contains(node.type) {
            guard !node.frame.isEmpty, let label = node.label?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !label.isEmpty, label.count <= 160, !lines.contains(label) else { continue }
            if node.type == "NavigationBar" { title = label }
            lines.append(label)
            if lines.count == 24 { break }
        }
        guard !lines.isEmpty else { return nil }
        return HistoryBridge.Read(["ok": true, "app": app, "title": title, "text": lines])
    }
}

actor QuietHistoryReader {
    func attach() -> Bool { PKInProcess.shared().openHistoryReader() }

    func history(deadline: ContinuousClock.Instant, allowed: @MainActor @Sendable (String) -> Bool) async -> HistoryBridge.Read? {
        let native = PKInProcess.shared()
        guard !Task.isCancelled, ContinuousClock.now < deadline, !native.historyAutomationOn(),
              let app = native.historyFrontBundle() else { return nil }
        let generation = native.generation()
        guard await allowed(app), !Task.isCancelled, ContinuousClock.now < deadline,
              !native.historyAutomationOn(), native.generation() == generation,
              let nodes = native.historySnapshot(bundle: app), native.generation() == generation,
              !native.historyAutomationOn(), !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
        return LocalHistorySample.reduce(nodes, app: app)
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
    private let identifier = (Bundle.main.bundleIdentifier ?? "") + ".history"
    private var registered = false
    private var scheduled: UUID?
    private var session: Task<Void, Never>?
    private(set) var recording = false
    private(set) var pausedForTask = false
    private(set) var taskRevision = 0
    var openSettings = false
    private var reader: QuietHistoryReader?
    private var consent: LocalHistoryConsent?
    private var pendingWrite: HistoryStore.WritePermit?
    private var reading = false
    private var cadence = HistoryCadence()
    private var timer: Task<Void, Never>?
    private var previous: Int?
    private(set) var deadline: Date?
    private(set) var count = 0
    private(set) var unavailable = false
    private(set) var lastSaved: Date?
    private(set) var attempts = 0
    private(set) var refreshUnavailable = false
    var active: Bool { session != nil }
    var isAuthorized: Bool {
        guard let consent else { return false }
        return ContinuousClock.now < consent.deadline
    }

    func register() {
        guard !registered else { return }
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            let job = Task { @MainActor in
                let history = LocalHistory.shared
                if let ticket = history.scheduled {
                    history.scheduled = nil
                    await history.wake(ticket: ticket, trigger: .refresh)
                    history.schedule()
                }
                task.setTaskCompleted(success: !Task.isCancelled)
            }
            task.expirationHandler = { job.cancel() }
        }
    }

    private func schedule() {
        guard recording, let consent, ContinuousClock.now < consent.deadline else { return }
        guard registered else { refreshUnavailable = true; return }
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date.now.addingTimeInterval(30 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
            scheduled = consent.id
            refreshUnavailable = false
        } catch {
            refreshUnavailable = true
        }
    }

    func start(model: AppModel, waitForShortcut: Bool = false) {
        guard !active else { return }
        guard let apps = LocalHistoryPolicy.current(.shared), HistoryLock.shared.unlocked, UIApplication.shared.applicationState == .active,
              Self.powerAllowsSampling,
              model.registerHistory(self) else { unavailable = true; return }
        pausedForTask = false
        unavailable = false
        refreshUnavailable = false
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
            let source = QuietHistoryReader()
            if await source.attach(), !Task.isCancelled,
               ContinuousClock.now < limit, apps == LocalHistoryPolicy.current(.shared) {
                reader = source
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
            timer?.cancel()
            timer = nil
            pendingWrite?.revoke()
            pendingWrite = nil
            consent = nil
            scheduled = nil
            reader = nil
            recording = false
            SensesNotice.clear()
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
    }

    private func activate() {
        guard !recording, isAuthorized else { return }
        recording = true
        schedule()
        conditionsChanged()
    }

    func startFromShortcut() async throws {
        validate()
        guard isAuthorized else { throw SensesError.authorization }
        activate()
        if !pausedForTask { SensesNotice.postIfDue() }
        _ = await appOpened()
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
        timer?.cancel()
        timer = nil
        consent = nil
        scheduled = nil
        session?.cancel()
    }

    private static var powerAllowsSampling: Bool {
        !ProcessInfo.processInfo.isLowPowerModeEnabled && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    func conditionsChanged() {
        pendingWrite?.revoke()
        timer?.cancel()
        timer = nil
        guard let ticket = consent?.id, UIApplication.shared.applicationState == .background, permitted(ticket) else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            while let self, self.permitted(ticket), UIApplication.shared.applicationState == .background {
                await self.wake(ticket: ticket, trigger: .timer)
                try? await Task.sleep(for: self.cadence.interval, tolerance: .seconds(10))
            }
        }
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

    @discardableResult
    func wake(ticket: UUID, trigger: HistoryCadence.Trigger) async -> Bool {
        guard let current = consent, let source = reader, !reading, permitted(ticket) else { return false }
        guard current.apps == LocalHistoryPolicy.current(.shared), cadence.admit(trigger, now: .now) else { return false }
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
        }, read: { await source.history(deadline: attemptDeadline) { app in
            self.permitted(ticket) && task == self.taskRevision && revision == HistoryCapture.accessRevision && current.apps.allows(app)
        } })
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

    func onPush() async -> Bool {
        guard let ticket = consent?.id else { return false }
        return await wake(ticket: ticket, trigger: .push)
    }

    func appOpened() async -> Bool {
        guard let ticket = consent?.id, permitted(ticket) else { return false }
        let task = taskRevision
        try? await Task.sleep(for: .seconds(2))
        guard task == taskRevision else { return false }
        return await wake(ticket: ticket, trigger: .appOpened)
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
    case authorization
    var errorDescription: String? {
        AppLocalization.text("Open Screen History in Poki and allow a shortcut to start Senses.")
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
    static let description = IntentDescription(LocalizedStringResource("Check the open app while Screen History is recording. This never starts recording.", table: "Entry"))
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        .result(value: await LocalHistory.shared.appOpened())
    }
}

final class HistoryWakeDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completion: @escaping (UIBackgroundFetchResult) -> Void) {
        guard userInfo["poki_history_wake"] as? Bool == true else { completion(.noData); return }
        Task { @MainActor in
            completion(await LocalHistory.shared.onPush() ? .newData : .noData)
        }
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
                if history.refreshUnavailable {
                    Text("Background refresh is unavailable. App automations can still request a sample.").settingsFooter()
                }
            } else if !capture.enabled {
                Text("Turn on Screen History and review your app list before recording.").settingsFooter()
            } else if let model, LocalHistoryPolicy.current(capture) != nil {
                if capture.listMode == .exclude {
                    Text("Poki can record all apps except those you exclude. Screen labels may contain private information.").settingsFooter()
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
                    Text("Check computer preparation and Low Power Mode. Try again when the phone is cool and idle.").settingsFooter()
                }
            } else {
                Text("Choose which apps Poki can read before starting.").settingsFooter()
            }
            NavigationLink {
                HistoryAutomationGuide()
            } label: {
                Label("Sample when apps open", systemImage: "bolt")
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Poki saves changed screen labels using your app list. Recording pauses during phone tasks, while locked, in Low Power Mode or when the phone gets hot. iOS may suspend Poki.")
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
                Label("Add Sample Screen History from Poki to a new shortcut.", systemImage: "1.circle")
                Label("In Edit choose Automation, then App. Select apps you use often and choose Is Opened.", systemImage: "2.circle")
                Label("Allow automatic runs if offered. Return to Poki and start Screen History.", systemImage: "3.circle")
            } footer: {
                Text("Sample Screen History only checks the open app while recording. To start later, allow Start Senses in Poki and use that action in your automation before permission expires.").settingsFooter()
            }
            Button("Create Shortcut") {
                if let url = URL(string: "shortcuts://create-shortcut") { openURL(url) }
            }
        }
        .navigationTitle(AppLocalization.text("Sample when apps open"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
