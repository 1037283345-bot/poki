import UIKit
import UserNotifications

/// The system owns delivery, including when Poki is not running. A tap is routed by the shared
/// notification delegate, not by a URL another app could open.
enum DailyTaskNotice {
    static let categoryID = DailyTaskReminder.categoryID
    static let runID = DailyTaskReminder.runID
    @MainActor private static var timer: Timer?
    @MainActor private static var reminderTimer: Timer?
    @MainActor private static let scheduler = DailyTaskScheduler(tasks: .shared,
        foreground: { UIApplication.shared.applicationState == .active },
        locked: { PKInProcess.shared().screenLockState()?.boolValue },
        ready: {
            guard let app = AskPoki.app, let chat = AskPoki.chat else { return false }
            return canStart(app: app, chat: chat)
        }, canStartLocked: {
            AskPoki.app?.canUnlockForDailyTask == true
        }, submit: execute)
    @MainActor private static let reminders = DailyTaskReminders(tasks: .shared,
        center: SystemDailyTaskNotifications(), request: reminder,
        logFailure: { AppLog.shared.add("daily-task", "could not refresh a reminder; retrying with backoff") })

    // Reset at UIKit's boundaries so resuming never backfills a missed occurrence.
    @MainActor private static let lifecycleObservers: [NSObjectProtocol] = scheduler.observeActivity(
        resigning: UIApplication.willResignActiveNotification,
        active: UIApplication.didBecomeActiveNotification,
        onActive: { schedulesChanged() }) + [
            UIApplication.significantTimeChangeNotification, .NSSystemTimeZoneDidChange
        ].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    // Midnight may be reported before the timer for a midnight schedule fires.
                    if let timer, timer.fireDate <= Date() { didSubmit(scheduler.tick()) }
                    schedulesChanged()
                }
            }
        }

    @MainActor private static var deferredStarted = false

    @MainActor static func install(deferSchedule: Bool = false) {
        let delegate = ApprovalNoticeDelegate.shared
        delegate.handleReminder = { notification, action in
            if notification.request.identifier.hasPrefix("poki.daily-result.") {
                if action == UNNotificationDefaultActionIdentifier { PokiEntry.shared.ask(.show) }
                return true
            }
            guard let delivery = delivery(notification) else { return false }
            if action == runID || action == UNNotificationDefaultActionIdentifier {
                DailyTask.shared.retryLoading()
                DailyTask.shared.request(delivery)
                PokiEntry.shared.ask(.show)
                didSubmit(scheduler.drain())
                schedulesChanged()
            }
            return true
        }
        delegate.shouldPresent = { notification in
            guard let delivery = delivery(notification) else { return true }
            return DailyTask.shared.shouldRemind(delivery)
        }
        if !deferSchedule {
            deferredStarted = true
            schedulesChanged()
        }
    }

    @MainActor static func startDeferred() {
        guard !deferredStarted else { return }
        deferredStarted = true
        schedulesChanged()
    }

    @MainActor static func schedulesChanged() {
        _ = lifecycleObservers
        DailyTask.shared.retryLoading()
        scheduler.resetClock()
        scheduleTick()
        refreshReminders()
    }

    @MainActor private static func scheduleTick() {
        timer?.invalidate()
        timer = once(at: scheduler.nextTick) {
            didSubmit(scheduler.tick())
            scheduleTick()
        }
    }

    @MainActor private static func refreshReminders() {
        reminderTimer?.invalidate()
        Task {
            await reminders.refresh()
            reminderTimer?.invalidate()
            reminderTimer = once(at: reminders.nextRefresh) { refreshReminders() }
        }
    }

    @MainActor private static func once(at date: Date?, perform: @escaping @MainActor () -> Void) -> Timer? {
        guard let date else { return nil }
        let timer = Timer(fire: date, interval: 0, repeats: false) { _ in
            MainActor.assumeIsolated { perform() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    @MainActor static func wake() async throws {
        let app = AskPoki.app, chat = AskPoki.chat
        let failure = await scheduler.wake(shortcut: .init(prepare: {
            guard let app, let chat, !FirstRun.isDue(), ModelKeys.hasUsableKey(in: app.storage),
                  !InProcessWDA.automationDeclined else { throw DailyTask.WakeError.session }
            guard await chat.prepareForDailyTask() else { throw DailyTask.WakeError.busy }
            try Task.checkCancellation()
            await app.restoreForDailyTask()
            guard app.sessionOn, !InProcessWDA.automationDeclined else { throw DailyTask.WakeError.session }
        }, unlock: {
            await app?.unlockForDailyTask() == true
        }, relock: {
            await app?.relockAfterDailyTask() == true
        }, run: { submission, started in
            guard let chat else { return .stopped }
            return await run(submission, in: chat, started: started)
        }, didSubmit: didSubmit, finished: postResult))
        if let failure { throw failure }
    }

    @MainActor private static func run(_ submission: DailyTaskScheduler.Submission, in chat: ChatModel,
                                       started: @escaping () -> Void = {}) async -> DailyTask.Outcome {
        await DailyTask.$current.withValue(submission.event) {
            await chat.runDailyTask(submission.prompt, automatically: submission.automatic, onStarted: started)
        }
    }

    @MainActor private static func execute(_ submission: DailyTaskScheduler.Submission) {
        Task {
            var relocked: Bool?
            defer { scheduler.submissionFinished(relocked: relocked ?? (submission.needsUnlock ? true : nil)) }
            guard let app = AskPoki.app, let chat = AskPoki.chat else { return }
            guard canStart(app: app, chat: chat), (try? scheduler.checkClaim(submission)) != nil else {
                postResult(.stopped)
                return
            }
            if submission.needsUnlock {
                guard DailyTask.shared.allowsUnlock(submission.event), await app.unlockForDailyTask() else {
                    chat.recordUnstartedDailyTask(submission.prompt, reason: AppLocalization.text(resultMessage(.unlockFailed)))
                    postResult(.unlockFailed)
                    return
                }
            }
            let outcome: DailyTask.Outcome
            if canStart(app: app, chat: chat), (try? scheduler.checkClaim(submission)) != nil,
               submission.needsRelock || UIApplication.shared.applicationState == .active,
               PKInProcess.shared().screenLockState()?.boolValue == false {
                outcome = await run(submission, in: chat)
            } else {
                outcome = .stopped
            }
            if submission.needsRelock { relocked = await app.relockAfterDailyTask() }
            postResult(outcome, relocked: relocked ?? true)
        }
    }

    @MainActor private static func resultMessage(_ outcome: DailyTask.Outcome) -> LocalizedStringResource {
        switch outcome {
        case .completed: "Daily task completed. Open Poki to see the result."
        case .declined: "A step was declined. Open Poki to see where the daily task stopped."
        case .expired: "An approval expired. Open Poki to see where the daily task stopped."
        case .stopped: "The daily task stopped. Open Poki to see its progress."
        case .unconfirmed: "Poki couldn’t confirm completion. Open Poki to see the daily task’s progress."
        case .unlockFailed: "Poki couldn’t unlock your iPhone. The daily task did not start."
        }
    }

    @MainActor private static func postResult(_ result: DailyTask.Outcome, relocked: Bool = true) {
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.text(LocalizedStringResource("Daily Task Result"))
        content.body = AppLocalization.text(resultMessage(result))
        if !relocked {
            AppLog.shared.add("daily-task", "could not confirm that the phone locked again")
            content.body += "\n" + AppLocalization.text(LocalizedStringResource("Poki couldn’t confirm that your iPhone locked again."))
        }
        content.sound = .default
        content.userInfo = ["poki_link": "poki://chat"]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "poki.daily-result.\(UUID())", content: content, trigger: nil))
    }

    @MainActor private static func didSubmit(_ delivery: DailyTask.Delivery?) {
        guard let delivery else { return }
        reminders.remove(delivery.id)
        refreshReminders()
    }

    @MainActor static var category: UNNotificationCategory {
        let run = UNNotificationAction(identifier: runID,
                                       title: AppLocalization.text(LocalizedStringResource("Run Task")),
                                       options: [.authenticationRequired, .foreground])
        return UNNotificationCategory(identifier: categoryID, actions: [run], intentIdentifiers: [])
    }

    static func delivery(_ notification: UNNotification) -> DailyTask.Delivery? {
        let request = notification.request
        guard request.content.categoryIdentifier == categoryID, !(request.trigger is UNPushNotificationTrigger) else { return nil }
        let identifier = request.content.userInfo[DailyTaskReminder.identifierKey] as? String ?? request.identifier
        guard identifier.hasPrefix(DailyTaskReminder.prefix),
              let id = UUID(uuidString: String(identifier.dropFirst(DailyTaskReminder.prefix.count))) else { return nil }
        return DailyTask.Delivery(id: id, date: notification.date)
    }

    @MainActor static func save(_ plan: DailyTask.Plan, replacing previousID: UUID?) async throws -> Bool {
        let saved = try await reminders.save(plan, replacing: previousID) {
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            if status == .notDetermined {
                return try await center.requestAuthorization(options: [.alert, .sound, .badge])
            }
            return status != .denied
        }
        if saved { schedulesChanged() }
        return saved
    }

    @MainActor private static func reminder(for plan: DailyTask.Plan, schedule: DailyTaskReminder.Schedule) -> UNNotificationRequest {
        DailyTaskReminder.request(for: plan, schedule: schedule,
            title: AppLocalization.text(LocalizedStringResource("Daily Task Ready")),
            body: AppLocalization.text(LocalizedStringResource("Run Task")))
    }

    @MainActor static func cancel(_ plan: DailyTask.Plan) throws {
        if let previous = try DailyTask.shared.remove(plan.id, matching: plan.noticeID) {
            reminders.remove(previous.noticeID)
        }
        schedulesChanged()
    }

    @MainActor private static func canStart(app: AppModel, chat: ChatModel) -> Bool {
        app.readyForDailyTask && !chat.running && !chat.hasDraft && !chat.isSample && !chat.isDemo
            && ChatModel.delegatedBusy == nil && AskPoki.liveSessionID == nil && SessionStore.shared.activeSessionID == nil
            && !InProcessWDA.automationDeclined
            && !FirstRun.isDue() && ModelKeys.hasUsableKey(in: app.storage)
    }
}

@MainActor
struct SystemDailyTaskNotifications: DailyTaskNotificationCenter {
    let center = UNUserNotificationCenter.current()
    func allowed() async -> Bool {
        let status = await center.notificationSettings().authorizationStatus
        switch status {
        case .authorized, .provisional, .ephemeral: return true
        default: return false
        }
    }

    func add(_ request: UNNotificationRequest, startingAt firstFire: Date?) async throws {
        guard let firstFire else {
            try await center.add(request)
            cancelDeferred([request.identifier])
            return
        }
        let reminder = Self.deferredReminder(for: request, startingAt: firstFire)
        cancelDeferred([request.identifier])
        UIApplication.shared.scheduleLocalNotification(reminder)
        guard UIApplication.shared.scheduledLocalNotifications?.contains(where: {
            $0.userInfo?[DailyTaskReminder.identifierKey] as? String == request.identifier
                && $0.fireDate == firstFire && $0.repeatInterval == .day
        }) == true else {
            cancelDeferred([request.identifier])
            throw DailyTask.ChangeError.unavailable
        }
        center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
    }

    // UNCalendarNotificationTrigger cannot skip today's match and then repeat daily.
    // UIKit supports a first fire date independent of the calendar repeat interval.
    static func deferredReminder(for request: UNNotificationRequest, startingAt firstFire: Date) -> UILocalNotification {
        let reminder = UILocalNotification()
        reminder.fireDate = firstFire
        reminder.timeZone = .autoupdatingCurrent
        reminder.repeatCalendar = DailyTask.localCalendar
        reminder.repeatInterval = .day
        reminder.alertTitle = request.content.title
        reminder.alertBody = request.content.body
        reminder.category = request.content.categoryIdentifier
        reminder.soundName = UILocalNotificationDefaultSoundName
        reminder.userInfo = [DailyTaskReminder.identifierKey: request.identifier]
        return reminder
    }

    private func cancelDeferred(_ identifiers: [String]) {
        for reminder in UIApplication.shared.scheduledLocalNotifications ?? [] {
            if let id = reminder.userInfo?[DailyTaskReminder.identifierKey] as? String, identifiers.contains(id) {
                UIApplication.shared.cancelLocalNotification(reminder)
            }
        }
    }

    func remove(_ identifiers: [String]) {
        cancelDeferred(identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        Task {
            let delivered = await center.deliveredNotifications()
            let deferred = delivered.compactMap { notification -> String? in
                let request = notification.request
                guard request.content.categoryIdentifier == DailyTaskReminder.categoryID,
                      let id = request.content.userInfo[DailyTaskReminder.identifierKey] as? String,
                      identifiers.contains(id) else { return nil }
                return request.identifier
            }
            if !deferred.isEmpty { center.removeDeliveredNotifications(withIdentifiers: deferred) }
        }
    }
}
