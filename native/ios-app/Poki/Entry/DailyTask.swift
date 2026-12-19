import Foundation
import Observation

/// Local-time schedules. Automatic starts and notification taps share the same durable claim.
@Observable @MainActor
final class DailyTask {
    /// Independent observations of this revision. The system doesn't identify the trigger
    /// that invoked an intent, even when it arrives during the scheduled minute.
    struct ShortcutReceipt: Codable, Hashable {
        fileprivate(set) var receivedAt: Date
        fileprivate(set) var dueAt: Date?
        fileprivate(set) var startedAt: Date?
        fileprivate(set) var completedAt: Date?
    }

    struct Plan: Codable, Hashable, Identifiable {
        let id: UUID
        private let revision: UUID
        let name: String?
        let prompt: String
        let hour: Int
        let minute: Int
        let isEnabled: Bool
        let autoUnlockWhenLocked: Bool
        fileprivate(set) var lastDue: Date?
        fileprivate var receipt: ShortcutReceipt?

        var noticeID: UUID { revision }

        init(id: UUID = UUID(), name: String? = nil, prompt: String, hour: Int, minute: Int,
             isEnabled: Bool = true, autoUnlockWhenLocked: Bool = true) {
            self.id = id
            revision = UUID()
            self.name = name
            self.prompt = prompt
            self.hour = hour
            self.minute = minute
            self.isEnabled = isEnabled
            self.autoUnlockWhenLocked = autoUnlockWhenLocked
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UUID.self, forKey: .id)
            revision = try values.decode(UUID.self, forKey: .revision)
            name = try values.decodeIfPresent(String.self, forKey: .name)
            prompt = try values.decode(String.self, forKey: .prompt)
            hour = try values.decode(Int.self, forKey: .hour)
            minute = try values.decode(Int.self, forKey: .minute)
            lastDue = try values.decodeIfPresent(Date.self, forKey: .lastDue)
            receipt = try values.decodeIfPresent(ShortcutReceipt.self, forKey: .receipt)
            // Missing switches keep legacy behavior. Invalid values must not grant access.
            isEnabled = values.contains(.isEnabled) ? try values.decode(Bool.self, forKey: .isEnabled) : true
            autoUnlockWhenLocked = values.contains(.autoUnlockWhenLocked)
                ? try values.decode(Bool.self, forKey: .autoUnlockWhenLocked) : true
        }

        func carryingClaim(from previous: Plan?) -> Plan {
            var copy = self
            copy.lastDue = previous?.lastDue
            return copy
        }

        func settingEnabled(_ enabled: Bool) -> Plan {
            Plan(id: id, name: name, prompt: prompt, hour: hour, minute: minute,
                 isEnabled: enabled, autoUnlockWhenLocked: autoUnlockWhenLocked)
        }
    }

    struct Delivery: Hashable, Sendable {
        let id: UUID
        let date: Date
    }

    // Phone tools may encounter a new lock after the chat has already started.
    @TaskLocal static var current: Delivery?

    struct Request: Equatable {
        enum Source { case tap, foreground, locked }
        let delivery: Delivery
        let source: Source
        var automatic: Bool { source != .tap }
    }

    enum Result: Equatable { case ignored, waiting, submitted }

    enum Outcome {
        case completed, declined, expired, stopped, unconfirmed, unlockFailed
    }

    static let shared = DailyTask(file: URL.applicationSupportDirectory.appending(path: "PokiDailyTask.json"))
    // Reserve most of iOS's notification budget for suggestions and to-do reminders.
    static let capacity = 20

    private struct Saved: Codable {
        var plans: [Plan] = []
        var automationMinutes: Set<Int>?

        // An ambiguous identifier could route a reminder or an edit to the wrong task.
        @MainActor func validate() throws {
            guard automationMinutes?.allSatisfy({ (0..<1440).contains($0) }) != false,
                  plans.count <= DailyTask.capacity,
                  Set(plans.map(\.id)).count == plans.count,
                  Set(plans.map(\.noticeID)).count == plans.count,
                  plans.allSatisfy({
                      (0..<24).contains($0.hour) && (0..<60).contains($0.minute)
                          && !$0.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  }) else { throw ChangeError.unavailable }
        }
    }

    enum ChangeError: Error { case scheduleChanged, tooManyPlans, unavailable }

    enum WakeError: Error {
        case unavailable, changed, notDue, busy, session, lockUnknown
        case taskUnlockDisabled, unlockUnavailable, unlockFailed, timedOut, notStarted
    }

    private let file: URL
    private let read: (URL) throws -> Data
    private var saved = Saved()
    private(set) var isAvailable = false
    var plans: [Plan] { saved.plans }
    private(set) var pending: [Request] = []

    init(file: URL, read: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) }) {
        self.file = file
        self.read = read
        retryLoading()
    }

    /// Only a genuinely missing file means a new schedule list. An unreadable or invalid existing
    /// file stays untouched, with writes disabled until a later read succeeds.
    func retryLoading() {
        guard !isAvailable else { return }
        do {
            let loaded = try JSONDecoder().decode(Saved.self, from: read(file))
            try loaded.validate()
            saved = loaded
            isAvailable = true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            isAvailable = true
        } catch {
            isAvailable = false
        }
    }

    func hasAutomation(hour: Int, minute: Int) -> Bool {
        guard (0..<24).contains(hour), (0..<60).contains(minute) else { return false }
        return saved.automationMinutes?.contains(hour * 60 + minute) == true
    }

    func markAutomationConfigured(hour: Int, minute: Int) throws {
        guard (0..<24).contains(hour), (0..<60).contains(minute) else { throw ChangeError.unavailable }
        var minutes = saved.automationMinutes ?? []
        guard minutes.insert(hour * 60 + minute).inserted else { return }
        var next = saved
        next.automationMinutes = minutes
        try persist(next)
    }

    /// Check the old revision after the notification request is installed. An edit never replaces
    /// a newer save or resurrects a schedule deleted while the system was processing the request.
    @discardableResult
    func save(_ plan: Plan, replacing noticeID: UUID? = nil) throws -> Plan? {
        guard isAvailable else { throw ChangeError.unavailable }
        var next = saved
        let index = next.plans.firstIndex { $0.id == plan.id }
        let previous = index.map { next.plans[$0] }
        guard previous?.noticeID == noticeID else { throw ChangeError.scheduleChanged }
        // Receipt history never comes from an editor snapshot or a reinserted plan.
        var plan = plan.carryingClaim(from: previous)
        plan.receipt = nil
        if let index {
            next.plans[index] = plan
        } else {
            guard next.plans.count < Self.capacity else { throw ChangeError.tooManyPlans }
            next.plans.append(plan)
        }
        try persist(next)
        if let previous { pending.removeAll { $0.delivery.id == previous.noticeID } }
        return previous
    }

    @discardableResult
    func remove(_ id: UUID, matching noticeID: UUID? = nil) throws -> Plan? {
        guard isAvailable else { throw ChangeError.unavailable }
        var next = saved
        guard let index = next.plans.firstIndex(where: { $0.id == id }) else { return nil }
        if let noticeID, next.plans[index].noticeID != noticeID { throw ChangeError.scheduleChanged }
        let previous = next.plans.remove(at: index)
        try persist(next)
        pending.removeAll { $0.delivery.id == previous.noticeID }
        return previous
    }

    /// Keep one requested occurrence per schedule, in request order. A new request cannot replace
    /// another schedule's request while a task is running or the first scene is still starting.
    func request(_ delivery: Delivery, source: Request.Source = .tap, at now: Date = .now, calendar: Calendar = localCalendar) {
        guard eligible(delivery, at: now, calendar: calendar) != nil else { return }
        if let index = pending.firstIndex(where: { $0.delivery.id == delivery.id }) {
            let existing = pending[index]
            let latest = existing.delivery.date < delivery.date ? delivery : existing.delivery
            // An actual tap changes a waiting automatic request into a manually started one.
            pending[index] = Request(delivery: latest, source: source == .tap ? .tap : existing.source)
        } else {
            pending.append(Request(delivery: delivery, source: source))
        }
    }

    func discardExpiredRequests(at now: Date, calendar: Calendar, locked: Bool?, foreground: Bool) {
        pending.removeAll { request in
            guard eligible(request.delivery, at: now, calendar: calendar) != nil else { return true }
            guard now.timeIntervalSince(request.delivery.date) >= 60 else { return false }
            switch request.source {
            case .tap: return false
            case .foreground: return !foreground || locked != false
            case .locked: return locked != true
            }
        }
    }

    func hasPendingTap(for event: Delivery) -> Bool {
        pending.contains { $0.source == .tap && $0.delivery.id == event.id && $0.delivery.date >= event.date }
    }

    func allowsUnlock(_ event: Delivery) -> Bool {
        plans.contains { $0.noticeID == event.id && $0.isEnabled && $0.autoUnlockWhenLocked }
    }

    func checkClaim(_ event: Delivery, automatic: Bool, at now: Date, calendar: Calendar) throws {
        guard let plan = plans.first(where: { $0.noticeID == event.id && $0.isEnabled }) else { throw WakeError.changed }
        guard let due = Self.due(at: now, plan: plan, calendar: calendar), plan.lastDue == due,
              !automatic || due == event.date else {
            throw WakeError.notDue
        }
    }

    func shouldRemind(_ delivery: Delivery, at now: Date = .now, calendar: Calendar = localCalendar) -> Bool {
        eligible(delivery, at: now, calendar: calendar) != nil
    }

    func shortcutReceipt(for plan: Plan) -> ShortcutReceipt? {
        guard isAvailable, plan.isEnabled else { return nil }
        return plans.first {
            $0.id == plan.id && $0.noticeID == plan.noticeID && $0.isEnabled
                && $0.hour == plan.hour && $0.minute == plan.minute
        }?.receipt
    }

    func receiveShortcut(at now: Date, calendar: Calendar, excluding reserved: Set<Delivery> = []) throws -> [Delivery] {
        retryLoading()
        guard isAvailable else { throw WakeError.unavailable }
        var next = saved
        var events: [Delivery] = []
        for (index, plan) in plans.enumerated() where plan.isEnabled {
            guard let due = Self.automaticDue(for: plan, at: now, calendar: calendar) else { continue }
            let event = Delivery(id: plan.noticeID, date: due)
            guard !reserved.contains(event), !hasPendingTap(for: event),
                  eligible(event, at: now, calendar: calendar) != nil else { continue }
            next.plans[index].receipt = ShortcutReceipt(receivedAt: now, dueAt: now)
            events.append(event)
        }
        guard !events.isEmpty else { return [] }
        do { try persist(next) } catch { throw WakeError.unavailable }
        return events
    }

    enum ShortcutProgress { case started, completed }

    func recordShortcut(_ progress: ShortcutProgress, for event: Delivery, at now: Date) {
        guard let index = plans.firstIndex(where: {
            $0.noticeID == event.id && $0.isEnabled && $0.lastDue == event.date
        }), var receipt = plans[index].receipt else { return }
        switch progress {
        case .started: receipt.startedAt = now
        case .completed: receipt.completedAt = now
        }
        var next = saved
        next.plans[index].receipt = receipt
        // Losing a receipt must never undo a durable claim or retry an actual phone action.
        do { try persist(next) } catch { AppLog.shared.add("daily-task", "could not save shortcut progress") }
    }

    fileprivate static func automaticDue(for plan: Plan, at now: Date, calendar: Calendar) -> Date? {
        guard calendar.component(.hour, from: now) == plan.hour, calendar.component(.minute, from: now) == plan.minute,
              let due = calendar.date(bySettingHour: plan.hour, minute: plan.minute, second: 0, of: now),
              due <= now, now.timeIntervalSince(due) < 60 else { return nil }
        return due
    }

    @discardableResult
    func run(_ delivery: Delivery, ready: Bool, at now: Date = .now, calendar: Calendar = localCalendar,
             submit: (String) -> Void) -> Result {
        guard let (index, due) = eligible(delivery, at: now, calendar: calendar) else {
            pending.removeAll { $0.delivery == delivery }
            return .ignored
        }
        guard ready else { return .waiting }
        var next = saved
        next.plans[index].lastDue = due
        // Claim before any side effects. A duplicate callback or a cold launch must not resubmit
        // a task that may already have acted, even if the previous process didn't finish the run.
        do { try persist(next) } catch { return .waiting }
        pending.removeAll { $0.delivery.id == delivery.id }
        submit(next.plans[index].prompt)
        return .submitted
    }

    private func persist(_ next: Saved) throws {
        guard isAvailable else { throw ChangeError.unavailable }
        try next.validate()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        saved = next
    }

    private func eligible(_ delivery: Delivery, at now: Date, calendar: Calendar) -> (index: Int, due: Date)? {
        guard isAvailable, delivery.date <= now,
              let index = plans.firstIndex(where: { $0.noticeID == delivery.id }) else { return nil }
        let plan = plans[index]
        guard plan.isEnabled, let due = Self.due(at: delivery.date, plan: plan, calendar: calendar),
              due == Self.due(at: now, plan: plan, calendar: calendar),
              plan.lastDue.map({ $0 < due && !calendar.isDate($0, inSameDayAs: due) }) ?? true else { return nil }
        return (index, due)
    }

    /// A late tap on yesterday's reminder can run until the next scheduled occurrence.
    private static func due(at date: Date, plan: Plan, calendar: Calendar) -> Date? {
        guard let today = calendar.date(bySettingHour: plan.hour, minute: plan.minute, second: 0, of: date) else { return nil }
        if date >= today { return today }
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: date) else { return nil }
        return calendar.date(bySettingHour: plan.hour, minute: plan.minute, second: 0, of: yesterday)
    }

    nonisolated static var localCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        return calendar
    }
}

/// Observes time only while the process actually runs. Restarting, returning from suspension or
/// unlocking must not silently start an old occurrence that already asked the owner to tap.
@MainActor
final class DailyTaskClock {
    private(set) var checkedAt: Date

    init(now: Date = .now) { checkedAt = now }

    func advance(to now: Date, plans: [DailyTask.Plan], calendar: Calendar = DailyTask.localCalendar) -> [DailyTask.Delivery] {
        let previous = checkedAt
        checkedAt = now
        guard now > previous else { return [] }
        // A one-shot timer can sleep for hours. Only lateness relative to the occurrence
        // matters, and the fallback reminder owns it once the ten-second window ends.
        return plans.compactMap { plan in
            guard plan.isEnabled, let due = DailyTask.automaticDue(for: plan, at: now, calendar: calendar),
                  due > previous, now.timeIntervalSince(due) < 10 else { return nil }
            return DailyTask.Delivery(id: plan.noticeID, date: due)
        }
    }
}
