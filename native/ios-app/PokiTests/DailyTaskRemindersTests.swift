import Foundation
import UserNotifications
import XCTest
@testable import Poki

@MainActor
final class DailyTaskRemindersTests: XCTestCase {
    func testPausedTaskRemovesItsReminderAndOnlyResumesWithPermission() async throws {
        try await withReminders { h in
            await h.reminders.refresh()
            XCTAssertEqual(h.center.pending.count, 1)
            let paused = h.plan.settingEnabled(false)
            let saved = try await h.reminders.save(paused, replacing: h.plan.noticeID) {
                XCTFail("Turning off a task must not ask for permission")
                return false
            }
            XCTAssertTrue(saved)
            XCTAssertTrue(h.center.pending.isEmpty)
            await h.reminders.refresh()
            XCTAssertTrue(h.center.pending.isEmpty)
            let resumed = paused.settingEnabled(true)
            let denied = try await h.reminders.save(resumed, replacing: paused.noticeID) { false }
            XCTAssertFalse(denied)
            XCTAssertEqual(h.tasks.plans, [paused])
            XCTAssertTrue(h.center.pending.isEmpty)
            let allowed = try await h.reminders.save(resumed, replacing: paused.noticeID) { true }
            XCTAssertTrue(allowed)
            XCTAssertEqual(h.tasks.plans, [resumed])
            XCTAssertEqual(Array(h.center.pending.keys), [DailyTaskReminder.identifier(resumed.noticeID)])
        }
    }

    func testRefreshRegistersARepeatingRequestAndSkipsTheClaimedOccurrence() async throws {
        try await withReminders { h in
            await h.reminders.refresh()
            XCTAssertNil(h.reminders.nextRefresh)
            let initial = try XCTUnwrap(h.center.pending.values.first)
            XCTAssertEqual(initial.content.title, "Public name")
            XCTAssertFalse(initial.content.body.contains(h.plan.prompt))
            let firstTrigger = try XCTUnwrap(initial.trigger as? UNCalendarNotificationTrigger)
            XCTAssertTrue(firstTrigger.repeats)
            XCTAssertEqual(firstTrigger.dateComponents.second, 10)
            _ = h.tasks.run(.init(id: h.plan.noticeID, date: h.due), ready: true, at: h.due, calendar: h.calendar) { _ in }
            for offset in [0.201, 1, 10.013] {
                h.now = h.due.addingTimeInterval(offset)
                await h.reminders.refresh()
                // iOS can deliver a trigger matching the current whole second.
                let request = try XCTUnwrap(h.center.pending.values.first)
                let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
                XCTAssertTrue(trigger.repeats)
                let beforeSecond = h.due.addingTimeInterval(offset.rounded(.down) - 1)
                let next = try XCTUnwrap(h.center.starts[request.identifier] ?? h.calendar.nextDate(
                    after: beforeSecond, matching: trigger.dateComponents, matchingPolicy: .nextTime))
                let tomorrow = try XCTUnwrap(h.calendar.date(byAdding: .day, value: 1, to: h.due))
                XCTAssertTrue(h.calendar.isDate(next, inSameDayAs: tomorrow), "offset: \(offset)")
            }
            h.now = try XCTUnwrap(h.reminders.nextRefresh)
            XCTAssertEqual(h.now, h.due.addingTimeInterval(11))
            await h.reminders.refresh()
            XCTAssertNil(h.reminders.nextRefresh)
            let future = try XCTUnwrap(h.center.pending.values.first?.trigger as? UNCalendarNotificationTrigger)
            XCTAssertTrue(future.repeats)
            XCTAssertEqual(future.dateComponents.second, 10)
            XCTAssertTrue(try XCTUnwrap(h.calendar.nextDate(after: h.now, matching: future.dateComponents, matchingPolicy: .nextTime)) > h.now)
        }
    }

    func testMovingAClaimedTaskLaterKeepsDailyRemindersWithoutAnotherRefresh() async throws {
        try await withReminders { h in
            let event = DailyTask.Delivery(id: h.plan.noticeID, date: h.due)
            XCTAssertEqual(h.tasks.run(event, ready: true, at: h.due, calendar: h.calendar) { _ in }, .submitted)
            h.now = h.due.addingTimeInterval(3600)
            let edited = DailyTask.Plan(id: h.plan.id, prompt: h.plan.prompt, hour: 21, minute: 0)
            let saved = try await h.reminders.save(edited, replacing: h.plan.noticeID) { true }
            XCTAssertTrue(saved)
            let id = DailyTaskReminder.identifier(edited.noticeID)
            XCTAssertEqual(Array(h.center.pending.keys), [id])
            let request = try XCTUnwrap(h.center.pending[id])
            let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
            XCTAssertTrue(trigger.repeats)
            let first = try XCTUnwrap(h.center.starts[id])
            let tomorrow = DateComponents(year: 2026, month: 11, day: 19, hour: 21, minute: 0, second: 10)
            XCTAssertEqual(first, h.calendar.date(from: tomorrow))
            let second = h.calendar.nextDate(after: first, matching: trigger.dateComponents, matchingPolicy: .nextTime)
            XCTAssertEqual(second, h.calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 21, minute: 0, second: 10)))
            #if os(iOS)
            let reminder = SystemDailyTaskNotifications.deferredReminder(for: request, startingAt: first)
            XCTAssertEqual(reminder.fireDate, first)
            XCTAssertEqual(reminder.repeatInterval, .day)
            XCTAssertEqual(reminder.userInfo?[DailyTaskReminder.identifierKey] as? String, id)
            #endif
        }
    }

    func testDeniedAuthorizationDoesNotAddOrLogEveryTick() async throws {
        try await withReminders { h in
            h.center.authorized = false
            for second in 0..<60 {
                h.now = h.due.addingTimeInterval(Double(second))
                await h.reminders.refresh()
            }
            XCTAssertEqual(h.center.authorizationChecks, 1)
            XCTAssertEqual(h.center.adds, 0)
            XCTAssertEqual(h.logs, 0)
            h.now = try XCTUnwrap(h.reminders.nextRefresh)
            XCTAssertEqual(h.now, h.due.addingTimeInterval(60))
            h.center.authorized = true
            await h.reminders.refresh()
            XCTAssertEqual(h.center.adds, 1)
        }
    }

    func testFailedAddsBackOffAndRecoverWithoutPerSecondLogs() async throws {
        try await withReminders { h in
            h.center.failing = true
            for second in 0..<90 {
                h.now = h.due.addingTimeInterval(Double(second))
                await h.reminders.refresh()
            }
            XCTAssertEqual(h.center.adds, 2, "Attempts at seconds zero and thirty only")
            XCTAssertEqual(h.logs, 2)
            h.now = try XCTUnwrap(h.reminders.nextRefresh)
            XCTAssertEqual(h.now, h.due.addingTimeInterval(90))
            h.center.failing = false
            await h.reminders.refresh()
            XCTAssertEqual(h.center.adds, 3)
            XCTAssertEqual(h.center.pending.count, 1)
            XCTAssertEqual(h.logs, 2)
        }
    }

    func testExpiredSuppressionFailureDoesNotScheduleAnotherRetry() async throws {
        try await withReminders { h in
            await h.reminders.refresh()
            h.tasks.run(.init(id: h.plan.noticeID, date: h.due), ready: true, at: h.due, calendar: h.calendar) { _ in }
            h.center.failing = true
            await h.reminders.refresh()
            h.now = try XCTUnwrap(h.reminders.nextRefresh)
            XCTAssertEqual(h.now, h.due.addingTimeInterval(30))
            await h.reminders.refresh()
            XCTAssertNil(h.reminders.nextRefresh)
        }
    }

    func testClaimWhileAddIsInFlightCannotRestoreTodaysReminder() async throws {
        try await withReminders { h in
            h.now = h.due.addingTimeInterval(1)
            h.center.duringAdd = {
                _ = h.tasks.run(.init(id: h.plan.noticeID, date: h.due), ready: true, at: h.now, calendar: h.calendar) { _ in }
            }
            await h.reminders.refresh()
            XCTAssertEqual(h.center.adds, 2)
            XCTAssertEqual((h.center.pending.values.first?.trigger as? UNCalendarNotificationTrigger)?.dateComponents.second, 0)
        }
    }

    func testDeletionWhileAddIsInFlightRemovesTheStaleRequest() async throws {
        try await withReminders { h in
            h.center.duringAdd = { _ = try? h.tasks.remove(h.plan.id) }
            await h.reminders.refresh()
            XCTAssertTrue(h.center.pending.isEmpty)
            await h.reminders.refresh()
            XCTAssertEqual(h.center.adds, 1)
        }
    }

    private func withReminders(_ test: (Harness) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await test(Harness(file: folder.appendingPathComponent("tasks.json")))
    }

    @MainActor private final class Harness {
        let calendar = DailyTask.localCalendar
        let due: Date
        var now: Date
        let tasks: DailyTask
        let plan = DailyTask.Plan(name: "Public name", prompt: "Private task instructions", hour: 9, minute: 0)
        let center = FakeCenter()
        var logs = 0
        var reminders: DailyTaskReminders!
        init(file: URL) throws {
            due = calendar.date(from: DateComponents(year: 2026, month: 11, day: 18, hour: 9))!
            now = due
            tasks = DailyTask(file: file)
            try tasks.save(plan)
            reminders = DailyTaskReminders(tasks: tasks, center: center, now: { [unowned self] in now }, request: {
                DailyTaskReminder.request(for: $0, schedule: $1, title: "Daily Task Ready", body: "Tap to run.")
            }, logFailure: { [unowned self] in logs += 1 })
        }
    }

    private final class FakeCenter: DailyTaskNotificationCenter {
        var authorized = true
        var failing = false
        var authorizationChecks = 0
        var adds = 0
        var pending: [String: UNNotificationRequest] = [:]
        var starts: [String: Date] = [:]
        var duringAdd: (() -> Void)?
        func allowed() async -> Bool { authorizationChecks += 1; return authorized }
        func add(_ request: UNNotificationRequest, startingAt firstFire: Date?) async throws {
            adds += 1
            if failing { throw URLError(.notConnectedToInternet) }
            let callback = duringAdd; duringAdd = nil
            callback?()
            pending[request.identifier] = request
            starts[request.identifier] = firstFire
        }
        func remove(_ identifiers: [String]) { for id in identifiers { pending[id] = nil; starts[id] = nil } }
    }
}
