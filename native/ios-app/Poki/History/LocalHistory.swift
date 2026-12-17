#if DEBUG && POKI_LEARNING_LAB
import ActivityKit
import AppIntents
import BackgroundTasks
import SwiftUI

struct LocalHistoryConsent {
    let id = UUID()
    let deadline: ContinuousClock.Instant
    let apps: LocalHistoryPolicy

    func allows(_ ticket: UUID, now: ContinuousClock.Instant, unlocked: Bool, visible: Bool) -> Bool {
        ticket == id && now < deadline && unlocked && visible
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
    private var activity: Activity<TeachingActivity>?
    private var reader: TeachingReader?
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
        return ContinuousClock.now < consent.deadline && activity?.activityState == .active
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
        guard let consent, ContinuousClock.now < consent.deadline else { return }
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

    func start(model: AppModel) {
        guard !active else { return }
        guard let apps = LocalHistoryPolicy.current(.shared), HistoryLock.shared.unlocked, UIApplication.shared.applicationState == .active,
              Self.powerAllowsSampling,
              model.claimTeachingSession() else { unavailable = true; return }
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
                model.releaseTeachingSession()
            }
            let limit = ContinuousClock.now.advanced(by: .seconds(8 * 3600))
            let end = Date.now.addingTimeInterval(8 * 3600)
            guard !Task.isCancelled, let live = try? Activity.request(
                attributes: TeachingActivity(deadline: end, history: true, sessionID: UUID().uuidString),
                content: ActivityContent(state: .init(), staleDate: end), pushType: nil
            ) else { unavailable = true; return }
            deadline = end
            activity = live
            let observer = Task {
                for await state in live.activityStateUpdates {
                    guard !Task.isCancelled else { return }
                    if state != .active {
                        stop()
                        return
                    }
                }
            }
            defer { observer.cancel() }
            let source = TeachingReader(bundle: "")
            if await source.attach(), !Task.isCancelled, live.activityState == .active,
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
                schedule()
                conditionsChanged()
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
            observer.cancel()
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            _ = await source.finish()
            await live.end(nil, dismissalPolicy: .immediate)
            activity = nil
        }
    }

    func stop(activityID: String? = nil) {
        if let activityID, activityID != activity?.attributes.sessionID { return }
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
        if ContinuousClock.now >= consent.deadline || activity?.activityState != .active ||
            consent.apps != LocalHistoryPolicy.current(.shared) {
            stop()
        }
    }

    private func permitted(_ ticket: UUID) -> Bool {
        !Task.isCancelled && Self.powerAllowsSampling && consent?.allows(ticket, now: .now,
            unlocked: UIApplication.shared.isProtectedDataAvailable && !HistoryCapture.shared.screenOff,
            visible: activity?.activityState == .active) == true
    }

    @discardableResult
    func wake(ticket: UUID, trigger: HistoryCadence.Trigger) async -> Bool {
        guard let current = consent, let source = reader, !reading, permitted(ticket) else { return false }
        guard current.apps == LocalHistoryPolicy.current(.shared), cadence.admit(trigger, now: .now) else { return false }
        let revision = HistoryCapture.accessRevision
        attempts += 1
        let attemptDeadline = min(current.deadline, ContinuousClock.now.advanced(by: .seconds(10)))
        reading = true
        var stored = false
        defer { reading = false; cadence.completed(changed: stored) }
        let result = await current.sampleIfAllowed(ticket: ticket, eligible: {
            self.permitted(current.id) && revision == HistoryCapture.accessRevision
        }, read: { await source.history(deadline: attemptDeadline) { app in
            self.permitted(ticket) && revision == HistoryCapture.accessRevision && current.apps.allows(app)
        } })
        guard let sample = result, permitted(current.id), revision == HistoryCapture.accessRevision,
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
        try? await Task.sleep(for: .seconds(2))
        return await wake(ticket: ticket, trigger: .appOpened)
    }
}

struct SampleScreenHistoryIntent: AppIntent {
    static let title = LocalizedStringResource("Sample Screen History", table: "Entry")
    static let description = IntentDescription(LocalizedStringResource("Check the open app during a visible Screen History session. This never starts recording.", table: "Entry"))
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
                    LabeledContent("Recording until") { Text(end, style: .time) }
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
                Text("Turn on Screen History, review your app list and start a visible session.").settingsFooter()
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
                if history.unavailable {
                    Text("Check Live Activities and computer preparation. End any active phone task and try again.").settingsFooter()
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
            Group {
                Text("For up to 8 hours Poki saves changed screen labels using your app list. Recording pauses on lock, in Low Power Mode and when the phone gets hot. iOS can suspend Poki. Add a Shortcuts automation for more chances to sample.")
                Text("Stop recording before starting a phone task.")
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
                Text("Only you can enable this automation. It checks the app in front during a visible session. It never starts recording or unlocks your phone.").settingsFooter()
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
