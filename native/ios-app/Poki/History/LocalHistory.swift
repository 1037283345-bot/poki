#if DEBUG && POKI_LEARNING_LAB
import ActivityKit
import BackgroundTasks
import SwiftUI

struct LocalHistoryConsent {
    let id = UUID()
    let deadline: ContinuousClock.Instant
    let apps: Set<String>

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

@MainActor
@Observable
final class LocalHistory {
    static let shared = LocalHistory()
    private let identifier = "nz.zheha.poki.lab.history"
    private var registered = false
    private var scheduled: UUID?
    private var session: Task<Void, Never>?
    private var activity: Activity<TeachingActivity>?
    private var reader: TeachingReader?
    private var consent: LocalHistoryConsent?
    private var reading = false
    private var lastRead: ContinuousClock.Instant?
    private var previous: Int?
    private(set) var deadline: Date?
    private(set) var count = 0
    private(set) var unavailable = false
    private(set) var occasional = true
    private(set) var refreshUnavailable = false
    var active: Bool { session != nil }

    func register() {
        guard !registered else { return }
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            let job = Task { @MainActor in
                let history = LocalHistory.shared
                if let ticket = history.scheduled {
                    history.scheduled = nil
                    await history.wake(ticket: ticket)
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
        request.earliestBeginDate = Date.now.addingTimeInterval(15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
            scheduled = consent.id
            refreshUnavailable = false
        } catch {
            refreshUnavailable = true
        }
    }

    private static func allowedApps(_ capture: HistoryCapture) -> Set<String> {
        guard capture.enabled, capture.listMode == .include else { return [] }
        return Set(capture.included.filter { app in
            capture.keeps(app) && !HistoryAppNames.isProcess(app) && !HistoryCapture.isWeb(app)
                && app.lowercased() != "com.apple.springboard"
                && !HistoryCapture.suggested.contains(where: { $0.caseInsensitiveCompare(app) == .orderedSame })
        })
    }

    func start(model: AppModel, occasional: Bool) {
        guard !active else { return }
        let apps = Self.allowedApps(.shared)
        guard !apps.isEmpty, HistoryLock.shared.unlocked, UIApplication.shared.applicationState == .active,
              model.claimTeachingSession() else { unavailable = true; return }
        self.occasional = occasional
        unavailable = false
        refreshUnavailable = false
        count = 0
        previous = nil
        lastRead = nil
        session = Task { [self] in
            defer {
                session = nil
                deadline = nil
                model.releaseTeachingSession()
            }
            let limit = ContinuousClock.now.advanced(by: .seconds(8 * 3600))
            let end = Date.now.addingTimeInterval(8 * 3600)
            guard !Task.isCancelled, let live = try? Activity.request(
                attributes: TeachingActivity(deadline: end, history: true),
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
            if await source.attach(), !Task.isCancelled {
                reader = source
                consent = LocalHistoryConsent(deadline: limit, apps: apps)
                schedule()
                while !Task.isCancelled, ContinuousClock.now < limit, live.activityState == .active,
                      !apps.isDisjoint(with: Self.allowedApps(.shared)) {
                    if !occasional, let ticket = consent?.id { await wake(ticket: ticket) }
                    try? await Task.sleep(until: min(limit, .now.advanced(by: .seconds(occasional ? 900 : 60))), clock: .continuous)
                }
            } else { unavailable = !Task.isCancelled }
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

    func stop() {
        consent = nil
        scheduled = nil
        session?.cancel()
    }

    func validate() {
        guard let consent else { return }
        if ContinuousClock.now >= consent.deadline || activity?.activityState != .active ||
            consent.apps.isDisjoint(with: Self.allowedApps(.shared)) {
            stop()
        }
    }

    private func permitted(_ ticket: UUID) -> Bool {
        !Task.isCancelled && consent?.allows(ticket, now: .now,
            unlocked: UIApplication.shared.isProtectedDataAvailable && !HistoryCapture.shared.screenOff,
            visible: activity?.activityState == .active) == true
    }

    @discardableResult
    func wake(ticket: UUID) async -> Bool {
        guard let current = consent, let source = reader, !reading, permitted(ticket),
              lastRead.map({ $0.duration(to: .now) >= .seconds(60) }) ?? true else { return false }
        let apps = current.apps.intersection(Self.allowedApps(.shared))
        guard !apps.isEmpty else { return false }
        let revision = HistoryCapture.accessRevision
        lastRead = .now
        reading = true
        defer { reading = false }
        let result = await current.sampleIfAllowed(ticket: ticket, eligible: {
            self.permitted(current.id) && revision == HistoryCapture.accessRevision
        }, read: { await source.history(apps: apps, deadline: current.deadline) })
        guard let sample = result, permitted(current.id), revision == HistoryCapture.accessRevision,
              Self.allowedApps(.shared).contains(sample.app) else { return false }
        var hash = Hasher()
        hash.combine(sample.app)
        hash.combine(sample.text)
        let digest = hash.finalize()
        guard previous != digest, HistoryCapture.shared.keep(sample, localSample: true) else { return false }
        previous = digest
        count += 1
        return true
    }

    func onPush() async -> Bool {
        guard let ticket = consent?.id else { return false }
        return await wake(ticket: ticket)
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
    @Environment(AppModel.self) private var model
    @ObservedObject private var capture = HistoryCapture.shared
    @State private var history = LocalHistory.shared
    @State private var occasional = true

    var body: some View {
        Section {
            NavigationLink {
                HistoryPage()
            } label: {
                Label("Screen History", systemImage: "clock.arrow.circlepath")
            }
            if history.active {
                if let end = history.deadline {
                    Text(timerInterval: end.addingTimeInterval(-8 * 3600)...end)
                }
                LabeledContent("Local samples", value: history.count.formatted())
                if history.refreshUnavailable && history.occasional {
                    Text("iOS declined background refresh. No samples are scheduled.").settingsFooter()
                }
                Button("Stop Recording", role: .destructive) { history.stop() }
            } else if capture.enabled && capture.listMode == .include && !capture.included.isEmpty {
                Picker("Sampling", selection: $occasional) {
                    Text("On system wakes").tag(true)
                    Text("While running").tag(false)
                }
                Button("Start local samples") {
                    Task {
                        guard await HistoryLock.shared.open() else { return }
                        history.start(model: model, occasional: occasional)
                    }
                }
                if history.unavailable { Text("Check automation and Live Activities").settingsFooter() }
            } else {
                Text("Turn on Screen History and choose Include Only These Apps first.").settingsFooter()
            }
        } header: {
            Text("Local samples")
        } footer: {
            Text("For up to 8 hours Poki saves screen labels from included apps directly to Screen History. Samples can inform memories and suggestions. This pauses on lock and may have gaps. Stop to use phone automation.").settingsFooter()
        }
    }
}
#endif
