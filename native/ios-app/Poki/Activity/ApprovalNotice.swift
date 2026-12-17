import Foundation
import UserNotifications

protocol NoticeCenter {
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func add(_ request: UNNotificationRequest, withCompletionHandler completionHandler: (@Sendable (Error?) -> Void)?)
}

extension UNUserNotificationCenter: NoticeCenter {}

enum NoticeDelivery {
    enum Removal { case pending, delivered, both }

    private static let queue = DispatchQueue(label: "poki.notifications", qos: .userInitiated)
    @TaskLocal static var center: @Sendable () -> any NoticeCenter = { UNUserNotificationCenter.current() }

    static func post(_ request: UNNotificationRequest, replacing: Removal? = nil, validUntil: Date? = nil) {
        enqueue { center in
            if let validUntil, validUntil <= Date() { return }
            if let replacing { remove(request.identifier, replacing, from: center) }
            // add returns before the system has registered the request. Hold subsequent edits until then.
            queue.suspend()
            center.add(request) { _ in queue.resume() }
        }
    }

    static func clear(_ id: String, _ removal: Removal) {
        enqueue { center in remove(id, removal, from: center) }
    }

    private static func enqueue(_ work: @escaping @Sendable (any NoticeCenter) -> Void) {
        let makeCenter = center
        queue.async { work(makeCenter()) }
    }

    private static func remove(_ id: String, _ removal: Removal, from center: any NoticeCenter) {
        if removal != .delivered { center.removePendingNotificationRequests(withIdentifiers: [id]) }
        if removal != .pending { center.removeDeliveredNotifications(withIdentifiers: [id]) }
    }
}

/// A time-sensitive notification that keeps an unanswered approval available after iOS collapses
/// the island. Without a Live Activity, the notification is the immediate prompt.
enum ApprovalNotice {
    static let islandReminderDelay: TimeInterval = 8
    static let category = "approval"
    /// The same buttons and Don't Ask Again, for a step the owner can stop being asked about.
    static let optionalCategory = "approval.optional"
    static let allow = "approval.allow"
    static let deny = "approval.deny"
    static let stopAsking = "approval.stop"

    /// Allow and Don't Allow on the notification itself (touch and hold it, or pull it down), so an
    /// approval can be answered without opening Poki. Allow asks for Face ID or the passcode first.
    @MainActor static func registerActions() {
        let allowAction = UNNotificationAction(identifier: allow, title: AppLocalization.text(LocalizedStringResource("Allow")),
                                               options: [.authenticationRequired], icon: UNNotificationActionIcon(systemImageName: "checkmark"))
        let denyAction = UNNotificationAction(identifier: deny, title: AppLocalization.text(LocalizedStringResource("Don’t Allow")),
                                              options: [.destructive], icon: UNNotificationActionIcon(systemImageName: "xmark"))
        let stopAction = UNNotificationAction(identifier: stopAsking, title: AppLocalization.text(LocalizedStringResource("Don’t ask again")),
                                              options: [.authenticationRequired], icon: UNNotificationActionIcon(systemImageName: "bell.slash"))
        let approvals = UNNotificationCategory(identifier: category, actions: [allowAction, denyAction], intentIdentifiers: [],
                                               options: [.hiddenPreviewsShowTitle])
        let optional = UNNotificationCategory(identifier: optionalCategory, actions: [allowAction, denyAction, stopAction], intentIdentifiers: [],
                                              options: [.hiddenPreviewsShowTitle])
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories([approvals, optional])
        center.delegate = ApprovalNoticeDelegate.shared
    }

    static func requestPermission() {
        Task { @MainActor in registerActions() }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            Task { @MainActor in AppLog.shared.add("notice", granted ? "notifications allowed" : "notifications not allowed") }
        }
    }

    static func post(_ approval: PendingApproval, after delay: TimeInterval = 0) {
        let content = UNMutableNotificationContent()
        // The one question, as on the card: from the rules' kind, never the agent's words.
        content.title = approval.question
        content.categoryIdentifier = approval.offersStopAsking ? optionalCategory : category
        content.userInfo = ["approval": approval.id]
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = "approvals"
        let trigger = delay > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false) : nil
        let request = UNNotificationRequest(identifier: "approval-\(approval.id)", content: content, trigger: trigger)
        NoticeDelivery.post(request, validUntil: approval.expires.addingTimeInterval(-delay))
    }

    static func clear(_ id: String) {
        NoticeDelivery.clear("approval-\(id)", .both)
    }
}

/// Answers from the notification's buttons go the same way as the Live Activity's (ApprovalIntentBridge).
final class ApprovalNoticeDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = ApprovalNoticeDelegate()

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["approval"] as? String
        let action = response.actionIdentifier
        #if DEBUG && POKI_LEARNING_LAB
        if response.notification.request.identifier == SensesNotice.id, action == UNNotificationDefaultActionIdentifier {
            Task { @MainActor in
                LocalHistory.shared.openSettings = true
                completionHandler()
            }
            return
        }
        #endif
        DispatchQueue.main.async {
            guard let id, [ApprovalNotice.allow, ApprovalNotice.deny, ApprovalNotice.stopAsking].contains(action) else {
                completionHandler()
                return
            }
            Task { @MainActor in
                await ApprovalIntentBridge.submit(ApprovalDecision(approvalID: id, approved: action != ApprovalNotice.deny,
                                                                   stopAsking: action == ApprovalNotice.stopAsking,
                                                                   waitForIslandCollapse: false))
                completionHandler()
            }
        }
    }

    /// While Poki is open the banner still shows, so the buttons are there too.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        #if DEBUG && POKI_LEARNING_LAB
        if notification.request.identifier == SensesNotice.id {
            return await MainActor.run {
                let history = LocalHistory.shared
                return history.recording && history.isAuthorized && !history.pausedForTask &&
                    SensesNotice.due(now: .now, last: nil) ? [.banner, .list] : []
            }
        }
        #endif
        return [.banner, .sound, .list]
    }
}

/// The notification for a sign-in from a client outside the relay's known list. A tap opens Poki,
/// where the owner answers (Allow asks for Face ID or the passcode on the alert's own button).
enum ConnectionNotice {
    @MainActor static func post(_ ask: AppModel.ConnectionAsk) {
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.text(LocalizedStringResource("Allow \(ask.client) to connect?"))
        content.body = AppLocalization.text(LocalizedStringResource("A client (\(ask.callback)) is signing in with \(ask.connector). Open Poki to allow or deny it."))
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = "connections"
        NoticeDelivery.post(UNNotificationRequest(identifier: "connection-\(ask.id)", content: content, trigger: nil))
    }

    @MainActor static func clear(_ ask: AppModel.ConnectionAsk) {
        NoticeDelivery.clear("connection-\(ask.id)", .delivered)
    }
}

/// The pairing code as a time-sensitive banner, so it shows over Settings' Pair with Poki screen.
enum PairingNotice {
    static let id = "pairing-code"
    @MainActor static func post(pin: String) {
        let content = UNMutableNotificationContent()
        let shown = pin.count == 6 ? "\(pin.prefix(3)) \(pin.suffix(3))" : pin
        content.title = AppLocalization.text(LocalizedStringResource("Pairing code \(shown)"))
        content.body = AppLocalization.text(LocalizedStringResource("Type it on the Pair with Poki screen in Settings."))
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        NoticeDelivery.post(UNNotificationRequest(identifier: id, content: content, trigger: nil), replacing: .delivered)
    }
    @MainActor static func clear() {
        NoticeDelivery.clear(id, .both)
    }
}

/// What the Live Activity would pop up for (the agent's hand-off, a problem) when there is no Live
/// Activity to pop up: dismissed, off in Settings, or Poki turned on from the background, where iOS does
/// not let an app start one. A time-sensitive banner instead.
enum AttentionNotice {
    static let id = "poki-attention"
    @MainActor static func post(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        NoticeDelivery.post(UNNotificationRequest(identifier: id, content: content, trigger: nil), replacing: .delivered)
    }
    @MainActor static func clear() {
        NoticeDelivery.clear(id, .delivered)
    }
}

/// The one reminder for the chat's question: ten minutes after it was asked, if it still waits. The
/// Live Activity says the question at once; this banner comes once and never again. Scheduled with the
/// system, so it comes while Poki is in the background too.
enum QuestionNotice {
    static let id = "poki-question"
    static let after: TimeInterval = 600

    @MainActor static func schedule(text: String) {
        let content = UNMutableNotificationContent()
        content.title = StatusWord.needsAnswer.text
        content.body = String(text.prefix(160))
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: after, repeats: false)
        NoticeDelivery.post(UNNotificationRequest(identifier: id, content: content, trigger: trigger), replacing: .pending)
    }

    @MainActor static func cancel() {
        NoticeDelivery.clear(id, .both)
    }
}
