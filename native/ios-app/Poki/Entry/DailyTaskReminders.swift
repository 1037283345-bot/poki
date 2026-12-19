import Foundation
import UserNotifications

enum DailyTaskReminder {
    static let categoryID = "daily-task"
    static let identifierKey = "dailyTaskIdentifier"
    static let runID = "daily-task.run"
    static let prefix = "poki.daily-task."
    static func identifier(_ id: UUID) -> String { prefix + id.uuidString }

    struct Schedule: Equatable {
        let components: DateComponents
        let firstFire: Date?
        let restoreAt: Date?

        @MainActor init(_ plan: DailyTask.Plan, at now: Date) {
            let calendar = DailyTask.localCalendar
            var time = DateComponents(hour: plan.hour, minute: plan.minute, second: 10)
            var first: Date?
            var restore: Date?
            if let claim = plan.lastDue, calendar.isDate(claim, inSameDayAs: now),
               let due = calendar.date(bySettingHour: plan.hour, minute: plan.minute, second: 0, of: now),
               now < due.addingTimeInterval(11) {
                // iOS can deliver the current whole second. An edit may also move the
                // claimed task to a later time today.
                if now < due.addingTimeInterval(1) {
                    first = calendar.date(byAdding: .day, value: 1, to: due)?.addingTimeInterval(10)
                    restore = due.addingTimeInterval(1)
                } else {
                    time.second = 0
                    restore = due.addingTimeInterval(11)
                }
            }
            firstFire = first
            components = time
            restoreAt = restore
        }
    }

    @MainActor static func request(for plan: DailyTask.Plan, schedule: Schedule, title: String, body: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = plan.name ?? title
        content.body = body
        content.categoryIdentifier = categoryID
        content.sound = .default
        let trigger = UNCalendarNotificationTrigger(dateMatching: schedule.components, repeats: true)
        return UNNotificationRequest(identifier: identifier(plan.noticeID), content: content, trigger: trigger)
    }
}

@MainActor
protocol DailyTaskNotificationCenter {
    func allowed() async -> Bool
    func add(_ request: UNNotificationRequest, startingAt firstFire: Date?) async throws
    func remove(_ identifiers: [String])
}

/// Reconciles repeating reminders, serializing add() with edits and claims. Failed adds back off
/// 30, 60, 120 ... seconds (at most an hour); denied authorization is checked only once a minute.
@MainActor
final class DailyTaskReminders {
    typealias Schedule = DailyTaskReminder.Schedule
    private let tasks: DailyTask
    private let center: any DailyTaskNotificationCenter
    private let now: () -> Date
    private let request: (DailyTask.Plan, Schedule) -> UNNotificationRequest
    private let logFailure: () -> Void
    private var installed: [UUID: Schedule] = [:]
    private var failures: [UUID: (count: Int, next: Date)] = [:]
    private var authorizationRetryAt: Date?
    private var refreshing = false
    private var refreshAgain = false

    init(tasks: DailyTask, center: any DailyTaskNotificationCenter, now: @escaping () -> Date = Date.init,
         request: @escaping (DailyTask.Plan, Schedule) -> UNNotificationRequest, logFailure: @escaping () -> Void) {
        self.tasks = tasks; self.center = center; self.now = now
        self.request = request; self.logFailure = logFailure
    }

    /// Enabling installs the new revision before committing it. Pausing must still work when
    /// notification access has been revoked, and removes the old request only after a durable save.
    func save(_ plan: DailyTask.Plan, replacing previousID: UUID?,
              authorize: @MainActor () async throws -> Bool) async throws -> Bool {
        guard tasks.isAvailable else { throw DailyTask.ChangeError.unavailable }
        if previousID == nil, tasks.plans.count >= DailyTask.capacity {
            throw DailyTask.ChangeError.tooManyPlans
        }
        if plan.isEnabled {
            guard try await authorize() else { return false }
            let previous = tasks.plans.first { $0.noticeID == previousID }
            let schedule = Schedule(plan.carryingClaim(from: previous), at: now())
            try await center.add(request(plan, schedule), startingAt: schedule.firstFire)
        }
        do {
            if let previous = try tasks.save(plan, replacing: previousID) {
                remove(previous.noticeID)
            }
        } catch {
            if plan.isEnabled { remove(plan.noticeID) }
            throw error
        }
        invalidate(plan.noticeID)
        return true
    }

    func remove(_ id: UUID) {
        center.remove([DailyTaskReminder.identifier(id)])
        installed[id] = nil; failures[id] = nil
    }

    func invalidate(_ id: UUID) { installed[id] = nil; failures[id] = nil }

    /// Repeating requests need no maintenance between changes, except to restore
    /// second ten after a claim or to retry a failed installation.
    var nextRefresh: Date? {
        guard !refreshing, tasks.isAvailable else { return nil }
        let date = now()
        let enabled = tasks.plans.filter(\.isEnabled)
        guard !enabled.isEmpty else { return nil }
        if let authorizationRetryAt, authorizationRetryAt > date { return authorizationRetryAt }
        return enabled.compactMap { plan -> Date? in
            if let failure = failures[plan.noticeID] { return failure.next }
            return installed[plan.noticeID]?.restoreAt
        }.min()
    }

    func refresh() async {
        if refreshing { refreshAgain = true; return }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshAgain = false
            await reconcile()
        } while refreshAgain
    }

    private func reconcile() async {
        guard tasks.isAvailable else { return }
        let enabled = tasks.plans.filter(\.isEnabled)
        let ids = Set(enabled.map(\.noticeID))
        for id in Set(installed.keys).union(failures.keys).subtracting(ids) { remove(id) }
        let date = now()
        guard authorizationRetryAt.map({ date >= $0 }) ?? true else { return }
        let needed = enabled.filter { plan in
            let id = plan.noticeID
            guard installed[id] != Schedule(plan, at: date) else {
                // A failed suppression can expire while the original request remains correct.
                failures[id] = nil
                return false
            }
            return failures[id].map { date >= $0.next } ?? true
        }
        guard !needed.isEmpty else { return }
        guard await center.allowed() else {
            authorizationRetryAt = now().addingTimeInterval(60)
            return
        }
        authorizationRetryAt = nil
        for plan in needed {
            guard let current = tasks.plans.first(where: { $0.noticeID == plan.noticeID }) else { continue }
            let schedule = Schedule(current, at: now())
            let value = request(current, schedule)
            do {
                try await center.add(value, startingAt: schedule.firstFire)
                installed[current.noticeID] = schedule
                failures[current.noticeID] = nil
                if let latest = tasks.plans.first(where: { $0.noticeID == current.noticeID }) {
                    if Schedule(latest, at: now()) != schedule { refreshAgain = true }
                } else {
                    // Deletion may have happened while add() was suspended.
                    remove(current.noticeID)
                }
            } catch {
                let count = (failures[current.noticeID]?.count ?? 0) + 1
                let delay = min(3600, 30 * pow(2, Double(min(count - 1, 7))))
                failures[current.noticeID] = (count, now().addingTimeInterval(delay))
                logFailure()
            }
        }
    }
}
