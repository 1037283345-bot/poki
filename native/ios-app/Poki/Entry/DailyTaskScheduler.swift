import Foundation

/// The production scheduling path. UIKit and the lock probe supply observations at the boundary;
/// tests supply the same observations and a controllable clock, without substituting readiness for a lock.
@MainActor
final class DailyTaskScheduler {
    enum LockState { case unlocked, locked, temporarilyUnlocked }

    struct Submission {
        let event: DailyTask.Delivery
        let prompt: String
        let automatic: Bool
        let lockState: LockState
        var needsUnlock: Bool { lockState == .locked }
        var needsRelock: Bool { automatic && lockState != .unlocked }
    }

    private let tasks: DailyTask
    private let now: () -> Date
    private let calendar: () -> Calendar
    private let foreground: () -> Bool
    private let locked: () -> Bool?
    private let ready: () -> Bool
    private let submit: (Submission) -> Void
    private let canStartLocked: () -> Bool
    private var clock: DailyTaskClock

    init(tasks: DailyTask, now: @escaping () -> Date = Date.init,
         calendar: @escaping () -> Calendar = { DailyTask.localCalendar },
         foreground: @escaping () -> Bool, locked: @escaping () -> Bool?,
         ready: @escaping () -> Bool, canStartLocked: @escaping () -> Bool = { false },
         submit: @escaping (Submission) -> Void) {
        self.tasks = tasks
        self.now = now
        self.calendar = calendar
        self.foreground = foreground
        self.locked = locked
        self.ready = ready
        self.submit = submit
        self.canStartLocked = canStartLocked
        clock = DailyTaskClock(now: now())
    }

    private func unlockFailure(_ event: DailyTask.Delivery) -> DailyTask.WakeError? {
        guard tasks.allowsUnlock(event) else {
            return tasks.plans.contains { $0.noticeID == event.id && $0.isEnabled } ? .taskUnlockDisabled : .changed
        }
        return canStartLocked() ? nil : .unlockUnavailable
    }

    func checkClaim(_ submission: Submission) throws {
        try tasks.checkClaim(submission.event, automatic: submission.automatic, at: now(), calendar: calendar())
    }

    struct Shortcut {
        let prepare: @MainActor () async throws -> Void
        let unlock: @MainActor () async -> Bool
        let relock: @MainActor () async -> Bool
        let run: @MainActor (Submission, @escaping () -> Void) async -> DailyTask.Outcome
        let didSubmit: @MainActor (DailyTask.Delivery) -> Void
        let finished: @MainActor (DailyTask.Outcome, Bool) -> Void
    }

    private typealias Failure = DailyTask.WakeError

    private struct Batch {
        let events: [DailyTask.Delivery]
        let locked: Bool
        let shortcut: Shortcut
    }

    private var batches: [Batch] = []
    private var executing = false
    private var awaitingRelock = false

    private func lockState() -> LockState? {
        guard let isLocked = locked() else { return nil }
        if isLocked, !executing, batches.isEmpty { awaitingRelock = false }
        if isLocked { return .locked }
        return awaitingRelock ? .temporarilyUnlocked : .unlocked
    }

    func submissionFinished(relocked: Bool? = nil) {
        executing = false
        if let relocked { awaitingRelock = !relocked }
        if !batches.isEmpty { startBatch() }
    }

    func wake(deadline: ContinuousClock.Instant = .now + .seconds(25), shortcut: Shortcut) async -> DailyTask.WakeError? {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return .timedOut }
        let events: [DailyTask.Delivery]
        do {
            events = try tasks.receiveShortcut(at: now(), calendar: calendar(), excluding: Set(batches.flatMap(\.events)))
        } catch { return .unavailable }
        guard !events.isEmpty else { return nil }
        guard let state = lockState() else { return .lockUnknown }

        batches.append(Batch(events: events, locked: state != .unlocked, shortcut: shortcut))
        // A queued invocation can outlive the system's reply window.
        guard !executing, batches.count == 1 else { return nil }
        let (responses, reply) = AsyncStream<Result<Void, Failure>>.makeStream()
        let work = startBatch(deadline: deadline, reply: reply)
        let timeout = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            try Task.checkCancellation()
            reply.yield(.failure(.timedOut))
        }
        defer { timeout.cancel() }
        for await response in responses {
            switch response {
            case .success: return nil
            case .failure(let reason):
                if reason == .timedOut { work.cancel() }
                return reason
            }
        }
        work.cancel()
        return .timedOut
    }

    @discardableResult
    private func startBatch(deadline: ContinuousClock.Instant? = nil,
                            reply: AsyncStream<Result<Void, Failure>>.Continuation? = nil) -> Task<Void, Never> {
        let batch = batches[0]
        return Task { @MainActor [self] in
            defer {
                reply?.finish()
                batches.removeFirst()
                if !batches.isEmpty { startBatch() }
            }
            var started = false
            var firstFailure: Failure?
            for event in batch.events {
                guard !Task.isCancelled else { break }
                if tasks.hasPendingTap(for: event) { continue }
                do {
                    try await runShortcut(event, in: batch, deadline: started ? nil : deadline) {
                        started = true
                        reply?.yield(.success(()))
                        reply?.finish()
                    }
                } catch let failure as Failure {
                    if firstFailure == nil { firstFailure = failure }
                    if failure == .timedOut || failure == .busy || failure == .session { break }
                } catch is CancellationError {
                    firstFailure = .timedOut
                    break
                } catch {
                    firstFailure = .session
                    break
                }
            }
            if !started { reply?.yield(.failure(firstFailure ?? .notStarted)) }
        }
    }

    private func authorizedLockState(for event: DailyTask.Delivery, in batch: Batch) throws -> LockState {
        guard let state = lockState() else { throw Failure.lockUnknown }
        if batch.locked || state != .unlocked, let reason = unlockFailure(event) { throw reason }
        return state
    }

    private func runShortcut(_ event: DailyTask.Delivery, in batch: Batch,
                             deadline: ContinuousClock.Instant?, started: @escaping () -> Void) async throws {
        try Task.checkCancellation()
        guard tasks.shouldRemind(event, at: now(), calendar: calendar()) else { throw Failure.changed }
        let shortcut = batch.shortcut
        _ = try authorizedLockState(for: event, in: batch)
        try await shortcut.prepare()
        // Chat can finish before the previous phone operation has released the session.
        if deadline == nil {
            let limit = ContinuousClock.now + .seconds(25)
            while !ready(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(100)) }
        }
        try Task.checkCancellation()
        if let deadline, ContinuousClock.now >= deadline { throw Failure.timedOut }
        guard ready() else { throw Failure.busy }
        let state = try authorizedLockState(for: event, in: batch)

        guard !tasks.hasPendingTap(for: event) else { return }
        var text: String?
        let result = tasks.run(event, ready: true, at: now(), calendar: calendar()) { text = $0 }
        guard let text else { throw result == .ignored ? Failure.changed : Failure.unavailable }
        let submission = Submission(event: event, prompt: text, automatic: true, lockState: state)
        shortcut.didSubmit(event)
        var mustRelock = state == .temporarilyUnlocked
        var outcome = DailyTask.Outcome.stopped
        var failure: Error?
        do {
            let checkClaim: @MainActor () throws -> Void = {
                if let deadline, ContinuousClock.now >= deadline { throw Failure.timedOut }
                try self.checkClaim(submission)
                guard self.ready() else { throw Failure.busy }
            }
            if submission.needsUnlock {
                // Keep the unlock result for cleanup even if Shortcuts stops waiting.
                awaitingRelock = true
                mustRelock = try await Task {
                    try checkClaim()
                    guard let stillLocked = self.locked() else { throw Failure.lockUnknown }
                    guard stillLocked else { return false }
                    if let reason = self.unlockFailure(event) { throw reason }
                    guard await shortcut.unlock() else { throw Failure.unlockFailed }
                    return true
                }.value
            }
            try Task.checkCancellation()
            try checkClaim()
            guard locked() == false else { throw Failure.lockUnknown }
            var confirmed = false
            outcome = await shortcut.run(submission) {
                confirmed = true
                self.tasks.recordShortcut(.started, for: event, at: self.now())
                started()
            }
            if confirmed, outcome == .completed {
                tasks.recordShortcut(.completed, for: event, at: now())
            }
            if !confirmed { failure = Failure.notStarted }
        } catch {
            if error as? Failure == .unlockFailed { outcome = .unlockFailed }
            failure = error
        }
        let restored = mustRelock ? await Task { await shortcut.relock() }.value : true
        awaitingRelock = !restored
        shortcut.finished(outcome, restored)
        if let failure { throw failure }
    }

    func resetClock() { clock = DailyTaskClock(now: now()) }

    /// Use the last observation as the lower bound so a crossing during a slow submission
    /// still fires. Only queued requests need to retry while Poki becomes ready.
    var nextTick: Date? {
        let calendar = calendar()
        var next: Date? = tasks.pending.isEmpty ? nil : now().addingTimeInterval(1)
        for plan in tasks.plans where plan.isEnabled {
            let time = DateComponents(hour: plan.hour, minute: plan.minute, second: 0)
            if let due = calendar.nextDate(after: clock.checkedAt, matching: time, matchingPolicy: .nextTime),
               next.map({ due < $0 }) ?? true {
                next = due
            }
        }
        return next
    }

    /// UIKit's actual inactive/active notifications, including a round-trip with no timer tick.
    /// The owner retains and removes the subscriptions; tests use the same path with a private center.
    func observeActivity(in center: NotificationCenter = .default,
                         resigning: Notification.Name, active: Notification.Name,
                         onActive: @escaping @MainActor () -> Void) -> [NSObjectProtocol] {
        [resigning, active].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.resetClock()
                    if name == active { onActive() }
                }
            }
        }
    }

    @discardableResult func tick() -> DailyTask.Delivery? {
        let date = now()
        let calendar = calendar()
        let due = clock.advance(to: date, plans: tasks.plans, calendar: calendar)
        guard !due.isEmpty, ready() || executing || !batches.isEmpty else { return drain() }
        guard let state = lockState() else { return drain() }
        let requiresPermission = state != .unlocked
        for delivery in due where !batches.contains(where: { $0.events.contains(delivery) }) {
            if requiresPermission ? unlockFailure(delivery) == nil : foreground() {
                tasks.request(delivery, source: requiresPermission ? .locked : .foreground, at: date, calendar: calendar)
            }
        }
        return drain()
    }

    /// Only a confirmed lock can start an automatic task outside Poki. A notification tap
    /// still requires the foreground and uses iOS's authentication.
    @discardableResult func drain() -> DailyTask.Delivery? {
        guard !executing, batches.isEmpty else { return nil }
        let date = now(), zone = calendar()
        guard !tasks.pending.isEmpty else { return nil }
        guard let state = lockState() else { return nil }
        tasks.discardExpiredRequests(at: date, calendar: zone, locked: state != .unlocked, foreground: foreground())
        for request in tasks.pending {
            if request.automatic && state != .unlocked {
                guard unlockFailure(request.delivery) == nil else { continue }
            } else {
                guard state != .locked, foreground() else { continue }
            }
            let result = tasks.run(request.delivery, ready: ready(), at: date, calendar: zone) { prompt in
                executing = true
                if state == .locked { awaitingRelock = true }
                submit(Submission(event: request.delivery, prompt: prompt, automatic: request.automatic, lockState: state))
            }
            switch result {
            case .ignored: continue
            case .waiting: return nil
            case .submitted: return request.delivery
            }
        }
        return nil
    }
}
