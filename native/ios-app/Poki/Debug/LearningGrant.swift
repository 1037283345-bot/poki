#if DEBUG
import BackgroundTasks
import Foundation

enum LearningWindow: Int, CaseIterable {
    case demonstration = 30
    case tenMinutes = 600
    case hour = 3600

    var isLong: Bool { self != .demonstration }
    var interval: Int { isLong ? 15_000 : 500 }
}

@MainActor
final class LearningGrant {
    private var task: BGTask?
    private var progress: Progress?
    private var waiting: CheckedContinuation<Bool, Never>?
    private var expired = false
    private var identifier: String?

    func request(_ window: LearningWindow, stop: @escaping @MainActor () -> Void) async -> Bool {
        guard window.isLong else { return true }
        guard #available(iOS 26, *), let bundle = Bundle.main.bundleIdentifier,
              let identifiers = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String],
              identifiers.contains(bundle + ".learning.*") else { return false }
        let id = bundle + ".learning." + UUID().uuidString
        identifier = id
        let scheduler = BGTaskScheduler.shared
        guard scheduler.register(forTaskWithIdentifier: id, using: .main, launchHandler: { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, self.waiting != nil, let continued = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.task = continued
                self.progress = continued.progress
                continued.progress.totalUnitCount = Int64(window.rawValue / 15)
                continued.expirationHandler = { [weak self] in
                    Task { @MainActor in
                        guard let self, self.task != nil else { return }
                        self.expired = true
                        stop()
                        self.finish(success: false)
                    }
                }
                self.resolve(true)
            }
        }) else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting = continuation
                let request = BGContinuedProcessingTaskRequest(
                    identifier: id, title: AppLocalization.text("Let Poki learn"),
                    subtitle: AppLocalization.text("Learning from the chosen app"))
                request.strategy = .fail
                do { try scheduler.submit(request) } catch { resolve(false); return }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(8))
                    if self?.waiting != nil { self?.finish(success: false) }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(success: false) }
        }
    }

    private func resolve(_ granted: Bool) {
        let pending = waiting
        waiting = nil
        pending?.resume(returning: granted)
    }

    func sampled() {
        guard let progress, !expired else { return }
        progress.completedUnitCount = min(progress.totalUnitCount - 1, progress.completedUnitCount + 1)
    }

    func finish(success: Bool) {
        if waiting != nil, let identifier { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
        resolve(false)
        if success, let progress { progress.completedUnitCount = progress.totalUnitCount }
        task?.setTaskCompleted(success: success && !expired)
        task = nil
        progress = nil
    }
}
#endif
