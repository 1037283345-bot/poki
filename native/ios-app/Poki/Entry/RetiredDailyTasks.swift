import AppIntents
import Foundation
import UserNotifications

/// Daily tasks are paused in this version. Builds that had them left a repeating reminder for
/// each task and one-off result notices with the system, and nothing here handles them anymore,
/// so every launch removes them. Saved task files stay untouched for a later version to read.
enum RetiredDailyTasks {
    static let prefixes = ["poki.daily-task.", "poki.daily-result."]
    static let category = "daily-task"

    static func isRetired(_ request: UNNotificationRequest) -> Bool {
        request.content.categoryIdentifier == category || prefixes.contains { request.identifier.hasPrefix($0) }
    }

    static func removeNotices(from center: any RetiredNoticeCenter = UNUserNotificationCenter.current()) async {
        let pending = await center.pendingRequests().filter(isRetired).map(\.identifier)
        let delivered = await center.deliveredRequests().filter(isRetired).map(\.identifier)
        if !pending.isEmpty { center.removePendingNotificationRequests(withIdentifiers: pending) }
        if !delivered.isEmpty { center.removeDeliveredNotifications(withIdentifiers: delivered) }
    }
}

protocol RetiredNoticeCenter: Sendable {
    func pendingRequests() async -> [UNNotificationRequest]
    func deliveredRequests() async -> [UNNotificationRequest]
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: RetiredNoticeCenter {
    func pendingRequests() async -> [UNNotificationRequest] { await pendingNotificationRequests() }
    func deliveredRequests() async -> [UNNotificationRequest] { await deliveredNotifications().map(\.request) }
}

/// Personal automations made by earlier builds still call this action by its type name. Keep it
/// hidden from the action picker and finish without doing anything, so those automations stop
/// failing every day. Running it also launches Poki, which removes the leftover reminders.
struct RunDailyTaskIntent: AppIntent {
    static let title = LocalizedStringResource("Run Due Poki Tasks", table: "Entry")
    static let isDiscoverable = false
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    func perform() async throws -> some IntentResult { .result() }
}
