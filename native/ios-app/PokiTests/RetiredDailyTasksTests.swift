import UserNotifications
import XCTest
@testable import Poki

/// Upgrading from a build with daily tasks must clear its repeating reminders and result notices
/// and leave every other Poki notification alone.
final class RetiredDailyTasksTests: XCTestCase {
    private final class Center: RetiredNoticeCenter, @unchecked Sendable {
        var pending: [UNNotificationRequest]
        var delivered: [UNNotificationRequest]
        init(pending: [UNNotificationRequest], delivered: [UNNotificationRequest]) {
            self.pending = pending
            self.delivered = delivered
        }
        func pendingRequests() async -> [UNNotificationRequest] { pending }
        func deliveredRequests() async -> [UNNotificationRequest] { delivered }
        func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
            pending.removeAll { identifiers.contains($0.identifier) }
        }
        func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
            delivered.removeAll { identifiers.contains($0.identifier) }
        }
    }

    private func request(_ id: String, category: String = "") -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = category
        return UNNotificationRequest(identifier: id, content: content, trigger: nil)
    }

    func testLaunchRemovesLeftoverDailyNoticesOnly() async {
        let reminder = "poki.daily-task.6F9619FF-8B86-D011-B42D-00C04FC964FF"
        let center = Center(
            pending: [request(reminder, category: "daily-task"), request("approval-7", category: "approval"),
                      request("other-reminder", category: "daily-task")],
            delivered: [request("poki.daily-result.1C1E0F3A-5D0B-4C2B-9C59-3F8E2B7E0A11"), request(reminder),
                        request("poki-reply"), request("connection-3")])

        await RetiredDailyTasks.removeNotices(from: center)
        XCTAssertEqual(center.pending.map(\.identifier), ["approval-7"])
        XCTAssertEqual(center.delivered.map(\.identifier), ["poki-reply", "connection-3"])

        await RetiredDailyTasks.removeNotices(from: center)
        XCTAssertEqual(center.pending.map(\.identifier), ["approval-7"])
        XCTAssertEqual(center.delivered.map(\.identifier), ["poki-reply", "connection-3"])
    }
}
