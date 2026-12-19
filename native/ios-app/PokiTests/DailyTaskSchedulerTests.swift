import Foundation
import UIKit
import XCTest
@testable import Poki

@MainActor
final class DailyTaskSchedulerTests: XCTestCase {
    func testLegacyReceiptDoesNotRegisterAnAutomationAndEmptySlotsSurviveRestart() throws {
        let h = try Harness()
        let file = h.folder.appendingPathComponent("legacy.json")
        let legacy = """
        {"plans":[{"id":"00000000-0000-0000-0000-000000000001",
        "revision":"00000000-0000-0000-0000-000000000002","prompt":"Read the time.",
        "hour":9,"minute":0,"receipt":{"receivedAt":123,"dueAt":123,"completedAt":125}}]}
        """
        try Data(legacy.utf8).write(to: file)
        let tasks = DailyTask(file: file)
        let plan = try XCTUnwrap(tasks.plans.first)
        XCTAssertNotNil(tasks.shortcutReceipt(for: plan)?.completedAt)
        XCTAssertFalse(tasks.hasAutomation(hour: 9, minute: 0))
        XCTAssertThrowsError(try tasks.markAutomationConfigured(hour: 8, minute: 60))
        try tasks.markAutomationConfigured(hour: 9, minute: 0)
        try tasks.markAutomationConfigured(hour: 9, minute: 0)
        try tasks.remove(plan.id)
        let reopened = DailyTask(file: file)
        XCTAssertTrue(reopened.plans.isEmpty)
        XCTAssertTrue(reopened.hasAutomation(hour: 9, minute: 0))
        XCTAssertFalse(reopened.hasAutomation(hour: 8, minute: 60))
        XCTAssertFalse(reopened.hasAutomation(hour: 9, minute: 1))
    }

    func testEmptyMinuteDoesNothingAndDueBatchFinishesAfterTheMinute() async throws {
        let h = try Harness()
        let other = DailyTask.Plan(prompt: "Another task.", hour: 9, minute: 0)
        try h.tasks.save(other)
        let early = await h.wake()
        XCTAssertNil(early)
        XCTAssertNil(h.tasks.shortcutReceipt(for: h.first))
        XCTAssertTrue(h.sent.isEmpty)
        XCTAssertTrue(h.tasks.pending.isEmpty)

        h.now = h.due
        h.ready = false
        let busy = await h.wake()
        XCTAssertEqual(busy, .busy)
        let due = try XCTUnwrap(h.tasks.shortcutReceipt(for: h.first))
        XCTAssertEqual(due.dueAt, h.due)
        XCTAssertNil(due.startedAt)
        XCTAssertNil(due.completedAt)

        h.ready = true
        let finished = expectation(description: "Both tasks posted their results")
        finished.expectedFulfillmentCount = 2
        let result = await h.wake(beforeFinish: {
            guard h.sent.count == 1 else { return }
            let running = h.tasks.shortcutReceipt(for: h.first)
            XCTAssertEqual(running?.startedAt, h.due.addingTimeInterval(2))
            XCTAssertNil(running?.completedAt)
            h.now = h.due.addingTimeInterval(65)
        }, finished: { finished.fulfill() }, prepare: { if h.sent.isEmpty { h.now = h.due.addingTimeInterval(2) } })
        XCTAssertNil(result)
        await fulfillment(of: [finished], timeout: 5)
        let reopened = DailyTask(file: h.folder.appendingPathComponent("tasks.json"))
        let completed = try XCTUnwrap(reopened.shortcutReceipt(for: h.first))
        XCTAssertEqual(completed.receivedAt, h.due)
        XCTAssertEqual(completed.startedAt, h.due.addingTimeInterval(2))
        XCTAssertEqual(completed.completedAt, h.due.addingTimeInterval(65))
        XCTAssertEqual(reopened.shortcutReceipt(for: other)?.startedAt, h.due.addingTimeInterval(65))
        XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt, other.prompt])
        XCTAssertTrue(try reopened.receiveShortcut(at: h.due.addingTimeInterval(50), calendar: h.calendar).isEmpty)
    }

    func testBusyWakeDoesNotReportYesterdaysCompletionOrClaimToday() async throws {
        let h = try Harness()
        h.now = h.due
        let finished = expectation(description: "First occurrence completed")
        let first = await h.wake(finished: { finished.fulfill() })
        XCTAssertNil(first)
        await fulfillment(of: [finished], timeout: 5)
        let duplicate = await h.wake()
        XCTAssertNil(duplicate)
        XCTAssertNotNil(h.tasks.shortcutReceipt(for: h.first)?.completedAt)

        h.now = h.due.addingTimeInterval(86400)
        h.ready = false
        let busy = await h.wake()
        XCTAssertEqual(busy, .busy)
        let receipt = try XCTUnwrap(h.tasks.shortcutReceipt(for: h.first))
        XCTAssertEqual(receipt.dueAt, h.now)
        XCTAssertNil(receipt.startedAt)
        XCTAssertNil(receipt.completedAt)
        XCTAssertTrue(h.tasks.shouldRemind(.init(id: h.first.noticeID, date: h.now), at: h.now, calendar: h.calendar))
        XCTAssertEqual(h.sent.count, 1)
    }

    func testShortcutEvidenceExpiresWithTheSavedRevision() async throws {
        let h = try Harness()
        let edited = DailyTask.Plan(id: h.first.id, prompt: "Updated task", hour: 10, minute: 0)
        let finished = expectation(description: "The previous revision finished")
        h.now = h.due
        let result = await h.wake(beforeFinish: {
            XCTAssertNotNil(h.tasks.shortcutReceipt(for: h.first)?.startedAt)
            do { try h.tasks.save(edited, replacing: h.first.noticeID) }
            catch { XCTFail("Edit failed: \(error)") }
        }, finished: { finished.fulfill() })
        XCTAssertNil(result)
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertNil(h.tasks.shortcutReceipt(for: h.first))
        XCTAssertNil(h.tasks.shortcutReceipt(for: edited))

        let originalTime = DailyTask.Plan(id: h.first.id, prompt: "Updated task", hour: 9, minute: 0)
        try h.tasks.save(originalTime, replacing: edited.noticeID)
        XCTAssertNil(h.tasks.shortcutReceipt(for: originalTime))
        h.now = h.due.addingTimeInterval(86400)
        h.ready = false
        let check = await h.wake()
        XCTAssertEqual(check, .busy)
        let previous = try XCTUnwrap(h.tasks.plans.first)
        XCTAssertNotNil(h.tasks.shortcutReceipt(for: previous))
        let paused = previous.settingEnabled(false)
        try h.tasks.save(paused, replacing: previous.noticeID)
        let disabled = await h.wake()
        XCTAssertNil(disabled)
        XCTAssertNil(h.tasks.shortcutReceipt(for: previous))
        let resumed = paused.settingEnabled(true)
        try h.tasks.save(resumed, replacing: paused.noticeID)
        XCTAssertNil(h.tasks.shortcutReceipt(for: resumed))
        _ = await h.wake()
        XCTAssertNotNil(h.tasks.shortcutReceipt(for: resumed))
        let deleted = try XCTUnwrap(h.tasks.remove(resumed.id))
        XCTAssertNil(h.tasks.shortcutReceipt(for: deleted))
        try h.tasks.save(deleted)
        XCTAssertNil(h.tasks.shortcutReceipt(for: deleted))
    }

    func testWakeRejectsBusyUnknownAndUnauthorizedStatesWithoutQueueing() async throws {
        let h = try Harness()
        h.now = h.due
        h.ready = false
        let busy = await h.wake()
        XCTAssertEqual(busy, .busy)
        h.ready = true
        h.locked = nil
        let unknown = await h.wake()
        XCTAssertEqual(unknown, .lockUnknown)
        h.locked = true
        let denied = await h.wake()
        XCTAssertEqual(denied, .unlockUnavailable)
        XCTAssertTrue(h.tasks.pending.isEmpty)
        XCTAssertTrue(h.sent.isEmpty)
        XCTAssertTrue(h.tasks.shouldRemind(.init(id: h.first.noticeID, date: h.due), at: h.now, calendar: h.calendar))
    }

    func testWakeRechecksAfterRestoringAndUnlocking() async throws {
        let h = try Harness()
        h.now = h.due
        let removed = await h.wake(prepare: {
            let concurrent = await h.wake()
            XCTAssertNil(concurrent)
            XCTAssertNil(h.scheduler.tick())
            try h.tasks.remove(h.first.id)
        })
        XCTAssertEqual(removed, .changed)
        try h.tasks.save(h.first)
        h.locked = true
        h.canStartLocked = true
        let changed = await h.wake(onUnlock: {
            let edited = DailyTask.Plan(id: h.first.id, prompt: "Another task", hour: 10, minute: 0)
            try h.tasks.save(edited, replacing: h.first.noticeID)
        })
        XCTAssertEqual(changed, .changed)
        XCTAssertEqual(h.locked, true)
        XCTAssertTrue(h.sent.isEmpty)
    }

    func testWakeDoesNotStartAfterUnlockCrossesTheNextOccurrence() async throws {
        let h = try Harness()
        h.locked = true
        h.canStartLocked = true
        h.now = h.due.addingTimeInterval(59)
        let result = await h.wake(onUnlock: { h.now = h.due.addingTimeInterval(86400) })
        XCTAssertEqual(result, .notDue)
        XCTAssertEqual(h.locked, true)
        XCTAssertTrue(h.sent.isEmpty)
    }

    func testTimedOutWakeNeverClaimsTheTask() async throws {
        let h = try Harness()
        h.now = h.due
        let result = await h.wake(deadline: .now - .seconds(1))
        XCTAssertEqual(result, .timedOut)
        XCTAssertTrue(h.sent.isEmpty)
        XCTAssertTrue(h.tasks.shouldRemind(.init(id: h.first.noticeID, date: h.due), at: h.now, calendar: h.calendar))
    }

    func testBackgroundWakeRestoresOnlyDueTasksAndRequiresARealStart() async throws {
        let h = try Harness()
        let second = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 1)
        try h.tasks.save(second)
        h.foreground = false
        h.now = h.due.addingTimeInterval(3)
        h.ready = false
        h.resetScheduler()
        let started = await h.wake(prepare: { h.ready = true })
        XCTAssertNil(started)
        XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt])
        XCTAssertNil(h.tasks.shortcutReceipt(for: second))
        h.now = h.due.addingTimeInterval(60)
        let rejected = await h.wake(accept: false)
        XCTAssertEqual(rejected, .notStarted)
        XCTAssertTrue(h.tasks.pending.isEmpty)
    }

    func testTimerThenShortcutAndReminderShareOneBatchAcrossMinutes() async throws {
        let h = try Harness()
        let second = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 0)
        try h.tasks.save(second)
        h.now = h.due
        XCTAssertEqual(h.scheduler.tick()?.id, h.first.noticeID)
        let finished = expectation(description: "The second task finished")
        let result = await h.wake(finished: { finished.fulfill() })
        XCTAssertNil(result)
        h.tasks.request(.init(id: h.first.noticeID, date: h.now), at: h.now, calendar: h.calendar)
        XCTAssertNil(h.scheduler.drain())
        XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt])
        h.now = h.due.addingTimeInterval(75)
        h.finishTimer()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertNil(h.scheduler.tick())
        XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt, second.prompt])
        XCTAssertTrue(h.tasks.pending.isEmpty)
    }

    func testNextMinuteQueuesOnceWhilePreviousShortcutIsRunning() async throws {
        let h = try Harness()
        let first = DailyTask.Plan(id: h.first.id, prompt: "Before midnight.", hour: 23, minute: 59)
        try h.tasks.save(first, replacing: h.first.noticeID)
        let next = DailyTask.Plan(prompt: "Read the build.", hour: 0, minute: 0)
        try h.tasks.save(next)
        let start = try XCTUnwrap(h.calendar.date(bySettingHour: 23, minute: 59, second: 0, of: h.due))
        h.now = start
        let finished = expectation(description: "The next minute finished")
        let (release, gate) = AsyncStream<Void>.makeStream()
        let result = await h.wake(beforeFinish: { for await _ in release {} })
        XCTAssertNil(result)
        h.now = start.addingTimeInterval(60)
        let queued = await h.wake(finished: { finished.fulfill() })
        XCTAssertNil(queued)
        let duplicate = await h.wake()
        XCTAssertNil(duplicate)
        XCTAssertNil(h.scheduler.tick())
        XCTAssertEqual(h.sent.map(\.prompt), [first.prompt])
        h.now = start.addingTimeInterval(135)
        gate.finish()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(h.sent.map(\.prompt), [first.prompt, next.prompt])
        XCTAssertEqual(h.tasks.shortcutReceipt(for: next)?.completedAt, h.now)
    }

    func testReminderTapWhileWaitingKeepsManualApprovalAndCannotReplay() async throws {
        let h = try Harness()
        let next = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 0)
        try h.tasks.save(next)
        h.now = h.due
        let tapped = DailyTask.Delivery(id: next.noticeID, date: h.due.addingTimeInterval(10))
        let finished = expectation(description: "The first task finished")
        let result = await h.wake(beforeFinish: {
            guard h.sent.count == 1 else { return }
            h.now = tapped.date
            h.tasks.request(tapped, at: h.now, calendar: h.calendar)
            XCTAssertNil(h.scheduler.drain())
        }, finished: { if h.sent.count == 1 { finished.fulfill() } })
        XCTAssertNil(result)
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(h.scheduler.drain(), tapped)
        XCTAssertEqual(h.sent.map(\.automatic), [true, false])
        h.finishTimer()
        XCTAssertTrue(try h.tasks.receiveShortcut(at: h.now, calendar: h.calendar).isEmpty)
    }

    func testStoppedTaskDoesNotBlockPeersOrRunEditedPausedAndDeletedRevisions() async throws {
        let h = try Harness()
        let edited = DailyTask.Plan(prompt: "Edit me.", hour: 9, minute: 0)
        let paused = DailyTask.Plan(prompt: "Pause me.", hour: 9, minute: 0)
        let removed = DailyTask.Plan(prompt: "Delete me.", hour: 9, minute: 0)
        let last = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 0)
        for plan in [edited, paused, removed, last] { try h.tasks.save(plan) }
        h.now = h.due
        let finished = expectation(description: "Only the first and last tasks post results")
        finished.expectedFulfillmentCount = 2
        let result = await h.wake(beforeFinish: {
            guard h.sent.count == 1 else { return }
            do {
                try h.tasks.save(.init(id: edited.id, prompt: "Later", hour: 10, minute: 0), replacing: edited.noticeID)
                try h.tasks.save(paused.settingEnabled(false), replacing: paused.noticeID)
                try h.tasks.remove(removed.id)
            } catch { XCTFail("Edit failed: \(error)") }
        }, outcome: { $0 == h.first.prompt ? .stopped : .completed }, finished: { finished.fulfill() })
        XCTAssertNil(result)
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt, last.prompt])
        XCTAssertNil(h.tasks.shortcutReceipt(for: h.first)?.completedAt)
        XCTAssertNotNil(h.tasks.shortcutReceipt(for: last)?.completedAt)
        XCTAssertTrue(try h.tasks.receiveShortcut(at: h.now, calendar: h.calendar).isEmpty)
    }

    func testLockedBatchRelocksAndSkipsOptOutBetweenAllowedTasks() async throws {
        let h = try Harness()
        let denied = DailyTask.Plan(prompt: "Private.", hour: 9, minute: 0, autoUnlockWhenLocked: false)
        let last = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 0)
        try h.tasks.save(denied)
        try h.tasks.save(last)
        h.now = h.due
        h.foreground = false
        h.locked = true
        h.canStartLocked = true
        let finished = expectation(description: "Both allowed tasks relocked")
        finished.expectedFulfillmentCount = 2
        let result = await h.wake(finished: {
            XCTAssertEqual(h.locked, true)
            finished.fulfill()
        })
        XCTAssertNil(result)
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt, last.prompt])
        XCTAssertTrue(h.tasks.shouldRemind(.init(id: denied.noticeID, date: h.now), at: h.now, calendar: h.calendar))
        XCTAssertNil(h.tasks.shortcutReceipt(for: denied)?.startedAt)
    }

    func testFailedRelockKeepsAuthorizedPeerAndReportsBothLockResults() async throws {
        let h = try Harness()
        let denied = DailyTask.Plan(prompt: "Private.", hour: 9, minute: 0, autoUnlockWhenLocked: false)
        let allowed = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 0)
        try h.tasks.save(denied)
        try h.tasks.save(allowed)
        h.foreground = false
        h.locked = true
        h.canStartLocked = true
        h.relockSucceeds = false
        h.now = h.due
        let finished = expectation(description: "The authorized peer finished")
        let response = await h.wake(finished: {
            h.relockSucceeds = true
            if h.sent.last?.prompt == allowed.prompt { finished.fulfill() }
        })
        XCTAssertNil(response)
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt, allowed.prompt])
        XCTAssertEqual(h.lockResults, [false, true])
        XCTAssertEqual(h.locked, true)
        XCTAssertTrue(h.tasks.shouldRemind(.init(id: denied.noticeID, date: h.due), at: h.now, calendar: h.calendar))
    }

    func testAlreadyQueuedTasksRecheckAuthorizationAfterFailedRelock() async throws {
        let h = try Harness()
        let middle = DailyTask.Plan(prompt: "Unlock.", hour: 9, minute: 1)
        let denied = DailyTask.Plan(prompt: "Private.", hour: 9, minute: 2, autoUnlockWhenLocked: false)
        let allowed = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 2)
        for plan in [middle, denied, allowed] { try h.tasks.save(plan) }
        h.foreground = false
        h.canStartLocked = true
        h.relockSucceeds = false
        h.now = h.due
        let (hold, gate) = AsyncStream<Void>.makeStream()
        let first = await h.wake(beforeFinish: { for await _ in hold {} })
        XCTAssertNil(first)
        h.now = h.due.addingTimeInterval(60)
        let queued = await h.wake()
        XCTAssertNil(queued)
        h.now = h.due.addingTimeInterval(120)
        let finished = expectation(description: "The final authorized task finished")
        let last = await h.wake(finished: {
            if h.sent.last?.prompt == allowed.prompt { finished.fulfill() }
        })
        XCTAssertNil(last)
        h.locked = true
        gate.finish()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt, middle.prompt, allowed.prompt])
        XCTAssertEqual(h.lockResults, [true, false, false])
        XCTAssertTrue(h.tasks.shouldRemind(.init(id: denied.noticeID, date: h.now), at: h.now, calendar: h.calendar))
    }

    func testLockedTimerKeepsAuthorizedPeerAfterFailedRelockWithoutUnlockingAgain() throws {
        let h = try Harness()
        let peer = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 0)
        try h.tasks.save(peer)
        h.now = h.due
        h.foreground = false
        h.locked = true
        h.canStartLocked = true
        XCTAssertEqual(h.scheduler.tick()?.id, h.first.noticeID)
        h.now = h.due.addingTimeInterval(75)
        h.locked = false
        h.ready = true
        h.scheduler.submissionFinished(relocked: false)
        XCTAssertEqual(h.scheduler.tick()?.id, peer.noticeID)
        XCTAssertEqual(h.sentWhileLocked, [h.first.prompt])
        XCTAssertEqual(h.sent.map(\.prompt), [peer.prompt])
    }

    func testUnknownLockOnShortcutDoesNotDisplaceQueuedTimerTask() async throws {
        let h = try Harness()
        let second = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 0)
        try h.tasks.save(second)
        h.now = h.due
        XCTAssertEqual(h.scheduler.tick()?.id, h.first.noticeID)
        h.locked = nil
        let rejected = await h.wake()
        XCTAssertEqual(rejected, .lockUnknown)
        h.now = h.due.addingTimeInterval(3)
        h.locked = false
        h.finishTimer()
        XCTAssertEqual(h.scheduler.tick()?.id, second.noticeID)
        XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt, second.prompt])
    }

    func testQueuedShortcutDoesNotInheritAnEarlierTasksTemporaryUnlock() async throws {
        let h = try Harness()
        h.locked = true
        h.canStartLocked = true
        h.relockSucceeds = false
        h.foreground = false
        h.now = h.due
        let denied = DailyTask.Plan(prompt: "Private.", hour: 9, minute: 1, autoUnlockWhenLocked: false)
        let allowed = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 1)
        try h.tasks.save(denied)
        try h.tasks.save(allowed)
        let finished = expectation(description: "The next authorized task finished")
        let (release, gate) = AsyncStream<Void>.makeStream()
        let first = await h.wake(beforeFinish: { for await _ in release {} })
        XCTAssertNil(first)
        XCTAssertEqual(h.locked, false)
        h.now = h.due.addingTimeInterval(60)
        let queued = await h.wake(finished: { if h.sent.last?.prompt == allowed.prompt { finished.fulfill() } })
        XCTAssertNil(queued)
        gate.finish()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt, allowed.prompt])
        XCTAssertTrue(h.tasks.shouldRemind(.init(id: denied.noticeID, date: h.now), at: h.now, calendar: h.calendar))
    }

    func testForegroundTickSubmitsOnceAndALaterTapCannotReplayIt() async throws {
        try withScheduler { h in
            h.now = h.due
            XCTAssertEqual(h.scheduler.tick()?.id, h.first.noticeID)
            XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt])
            XCTAssertEqual(h.sent.map(\.automatic), [true])
            XCTAssertNil(h.tasks.shortcutReceipt(for: h.first))
            h.now = h.due.addingTimeInterval(11)
            h.tasks.request(.init(id: h.first.noticeID, date: h.now), at: h.now, calendar: h.calendar)
            XCTAssertNil(h.scheduler.tick())
            XCTAssertTrue(h.tasks.pending.isEmpty)
            XCTAssertEqual(h.sent.count, 1)
        }
    }

    func testBackgroundDueTimeRequiresATapEvenAfterReturningToForeground() async throws {
        try withScheduler { h in
            h.foreground = false; h.now = h.due
            XCTAssertNil(h.scheduler.tick())
            XCTAssertTrue(h.tasks.pending.isEmpty)
            h.foreground = true; h.now = h.due.addingTimeInterval(11)
            XCTAssertNil(h.scheduler.tick())
            h.tasks.request(.init(id: h.first.noticeID, date: h.now), at: h.now, calendar: h.calendar)
            XCTAssertNotNil(h.scheduler.drain())
            XCTAssertEqual(h.sent.map(\.automatic), [false])
            XCTAssertNil(h.tasks.shortcutReceipt(for: h.first))
        }
    }

    func testShortBackgroundRoundTripWithoutATimerTickRequiresATap() async throws {
        try withScheduler { h in
            let center = NotificationCenter()
            var activations = 0
            let observers = h.scheduler.observeActivity(in: center,
                resigning: UIApplication.willResignActiveNotification,
                active: UIApplication.didBecomeActiveNotification,
                onActive: { activations += 1 })
            defer { observers.forEach(center.removeObserver) }
            h.foreground = false
            center.post(name: UIApplication.willResignActiveNotification, object: nil)
            // The process has no tick while away; the whole trip is shorter than ten seconds.
            h.now = h.due.addingTimeInterval(1)
            h.foreground = true
            center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            XCTAssertEqual(activations, 1, "Recovery uses the same production activation subscription")
            h.now = h.due.addingTimeInterval(2)
            XCTAssertNil(h.scheduler.tick())
            XCTAssertTrue(h.tasks.pending.isEmpty)
            XCTAssertTrue(h.sent.isEmpty)
            let delivery = DailyTask.Delivery(id: h.first.noticeID, date: h.now)
            XCTAssertTrue(h.tasks.shouldRemind(delivery, at: h.now, calendar: h.calendar))
            h.tasks.request(delivery, at: h.now, calendar: h.calendar)
            XCTAssertNotNil(h.scheduler.drain())
            XCTAssertEqual(h.sent.map(\.automatic), [false])
        }
    }

    func testLockedOrUnknownLockStateCannotQueueAnAutomaticRun() async throws {
        for lock in [true, nil] as [Bool?] {
            try withScheduler { h in
                h.locked = lock; h.now = h.due
                XCTAssertNil(h.scheduler.tick())
                XCTAssertTrue(h.tasks.pending.isEmpty)
                h.locked = false; h.now = h.due.addingTimeInterval(1)
                XCTAssertNil(h.scheduler.tick())
                XCTAssertTrue(h.sent.isEmpty)
            }
        }
    }

    func testLockedOccurrenceUsesAutomaticUnlockOnlyOnceWhenEnabled() async throws {
        try withScheduler { h in
            h.foreground = false
            h.locked = true
            h.canStartLocked = true
            h.now = h.due
            let delivery = DailyTask.Delivery(id: h.first.noticeID, date: h.due)
            XCTAssertEqual(h.scheduler.tick(), delivery)
            XCTAssertEqual(h.sentWhileLocked, [h.first.prompt])
            XCTAssertTrue(h.sent.isEmpty)

            h.now = h.due.addingTimeInterval(1)
            h.tasks.request(delivery, at: h.now, calendar: h.calendar)
            h.finishTimer()
            XCTAssertNil(h.scheduler.tick())
            XCTAssertEqual(h.sentWhileLocked, [h.first.prompt])
            XCTAssertFalse(h.tasks.shouldRemind(delivery, at: h.now, calendar: h.calendar))
        }
    }

    func testOptOutBlocksLockedTimerAndShortcutButKeepsTheReminder() async throws {
        let h = try Harness()
        let plan = DailyTask.Plan(id: h.first.id, prompt: "Read the date.", hour: 9, minute: 0,
                                  autoUnlockWhenLocked: false)
        try h.tasks.save(plan, replacing: h.first.noticeID)
        h.canStartLocked = true
        h.locked = true
        h.foreground = false
        h.now = h.due
        let result = await h.wake(onUnlock: { XCTFail("This plan cannot unlock the phone") })
        XCTAssertEqual(result, .taskUnlockDisabled)
        XCTAssertNil(h.scheduler.tick())
        XCTAssertTrue(h.tasks.pending.isEmpty)
        XCTAssertTrue(h.sentWhileLocked.isEmpty)
        XCTAssertTrue(h.sent.isEmpty)
        let event = DailyTask.Delivery(id: plan.noticeID, date: h.due)
        XCTAssertTrue(h.tasks.shouldRemind(event, at: h.now, calendar: h.calendar))
        h.locked = false
        let started = await h.wake()
        XCTAssertNil(started)
        XCTAssertEqual(h.sent.map(\.prompt), [plan.prompt])
    }

    func testLateForegroundRequestCannotUnlockButATapStillWorks() throws {
        let h = try Harness()
        let second = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 0)
        try h.tasks.save(second)
        h.now = h.due
        XCTAssertEqual(h.scheduler.tick()?.id, h.first.noticeID)
        h.now = h.due.addingTimeInterval(60)
        h.locked = true
        h.canStartLocked = true
        h.finishTimer()
        XCTAssertNil(h.scheduler.drain())
        XCTAssertTrue(h.tasks.pending.isEmpty)
        XCTAssertTrue(h.sentWhileLocked.isEmpty)
        h.locked = false
        h.tasks.request(.init(id: second.noticeID, date: h.now), at: h.now, calendar: h.calendar)
        XCTAssertEqual(h.scheduler.drain()?.id, second.noticeID)
        XCTAssertEqual(h.sent.map(\.automatic), [true, false])
    }

    func testBusyAtDueTimeLeavesTheOccurrenceForNotification() async throws {
        try withScheduler { h in
            h.ready = false; h.now = h.due
            XCTAssertNil(h.scheduler.tick())
            XCTAssertTrue(h.tasks.pending.isEmpty)
            h.ready = true; h.now = h.due.addingTimeInterval(1)
            XCTAssertNil(h.scheduler.tick())
            XCTAssertTrue(h.tasks.shouldRemind(.init(id: h.first.noticeID, date: h.now), at: h.now, calendar: h.calendar))
        }
    }

    func testTwoTasksDueTogetherQueueBeforeTheFirstMakesPokiBusy() async throws {
        try withScheduler { h in
            let second = DailyTask.Plan(prompt: "Read the build.", hour: 9, minute: 0)
            try h.tasks.save(second)
            h.now = h.due
            XCTAssertEqual(h.scheduler.tick()?.id, h.first.noticeID)
            XCTAssertEqual(h.tasks.pending.map(\.delivery.id), [second.noticeID])
            XCTAssertNil(h.scheduler.drain(), "The first task is still running")
            XCTAssertEqual(h.scheduler.nextTick, h.now.addingTimeInterval(1))
            h.now = h.due.addingTimeInterval(75)
            h.finishTimer()
            XCTAssertEqual(h.scheduler.drain()?.id, second.noticeID)
            XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt, second.prompt])
            XCTAssertEqual(h.sent.map(\.automatic), [true, true])
            XCTAssertTrue(h.tasks.pending.isEmpty)
        }
    }

    func testColdStartAndLongSuspensionDoNotBackfillAutomaticRuns() async throws {
        for cold in [false, true] {
            try withScheduler { h in
                if cold {
                    h.now = h.due.addingTimeInterval(1)
                    h.resetScheduler()
                    h.now = h.due.addingTimeInterval(2)
                } else { h.now = h.due.addingTimeInterval(15) }
                XCTAssertNil(h.scheduler.tick())
                XCTAssertTrue(h.tasks.pending.isEmpty)
                XCTAssertTrue(h.sent.isEmpty)
            }
        }
    }

    func testTappedRequestWaitsForForegroundAndReadinessWithoutBecomingAutomatic() async throws {
        try withScheduler { h in
            h.now = h.due; h.foreground = false
            h.tasks.request(.init(id: h.first.noticeID, date: h.now), at: h.now, calendar: h.calendar)
            XCTAssertNil(h.scheduler.drain())
            h.foreground = true; h.ready = false
            XCTAssertNil(h.scheduler.drain())
            XCTAssertEqual(h.tasks.pending.count, 1)
            h.ready = true
            XCTAssertNotNil(h.scheduler.drain())
            XCTAssertEqual(h.sent.map(\.automatic), [false])
        }
    }

    func testIdleScheduleFiresOnTimeWithoutIntermediateTicks() async throws {
        try withScheduler { h in
            h.now = h.due.addingTimeInterval(-12 * 3600)
            h.resetScheduler()
            XCTAssertEqual(h.scheduler.nextTick, h.due)
            h.now = h.due
            XCTAssertEqual(h.scheduler.tick()?.id, h.first.noticeID)
            XCTAssertEqual(h.sent.map(\.prompt), [h.first.prompt])
            XCTAssertEqual(h.scheduler.nextTick, h.due.addingTimeInterval(24 * 3600))
            h.calendar.timeZone = TimeZone(secondsFromGMT: -8 * 3600)!
            h.scheduler.resetClock()
            XCTAssertEqual(h.scheduler.nextTick, h.due.addingTimeInterval(8 * 3600))
            try h.tasks.save(h.first.settingEnabled(false), replacing: h.first.noticeID)
            XCTAssertNil(h.scheduler.nextTick)
        }
    }

    func testRestartingTheClockAfterAnIdlePeriodObservesTheNextCrossing() async throws {
        try withScheduler { h in
            h.now = h.due.addingTimeInterval(-60)
            h.resetScheduler()
            h.now = h.due.addingTimeInterval(-1)
            h.scheduler.resetClock()
            h.now = h.due
            XCTAssertNotNil(h.scheduler.tick())
        }
    }

    private func withScheduler(_ test: (Harness) throws -> Void) throws {
        try test(Harness())
    }

    @MainActor private final class Harness {
        var calendar: Calendar
        let due: Date
        var now: Date
        var foreground = true
        var locked: Bool? = false
        var ready = true
        var canStartLocked = false
        var relockSucceeds = true
        var lockResults: [Bool] = []
        let tasks: DailyTask
        let first = DailyTask.Plan(prompt: "Read the date.", hour: 9, minute: 0)
        var sent: [(prompt: String, automatic: Bool)] = []
        var sentWhileLocked: [String] = []
        var scheduler: DailyTaskScheduler!

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        deinit { try? FileManager.default.removeItem(at: folder) }

        init() throws {
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            self.calendar = calendar
            due = calendar.date(from: DateComponents(year: 2026, month: 11, day: 18, hour: 9))!
            now = due.addingTimeInterval(-1)
            tasks = DailyTask(file: folder.appendingPathComponent("tasks.json"))
            try tasks.save(first)
            resetScheduler()
        }

        func wake(accept: Bool = true,
                  deadline: ContinuousClock.Instant = .now + .seconds(25),
                  onUnlock: @escaping @MainActor () throws -> Void = {},
                  beforeFinish: @escaping @MainActor () async -> Void = {},
                  outcome: @escaping @MainActor (String) -> DailyTask.Outcome = { _ in .completed },
                  finished: @escaping @MainActor () -> Void = {},
                  prepare: @escaping @MainActor () async throws -> Void = {}) async -> DailyTask.WakeError? {
            await scheduler.wake(deadline: deadline, shortcut: .init(prepare: prepare, unlock: {
                    self.locked = false
                    do { try onUnlock() } catch { XCTFail("Edit failed: \(error)") }
                    return true
                },
                relock: { self.locked = self.relockSucceeds; return self.relockSucceeds }, run: { submission, started in
                    guard accept else { return .stopped }
                    self.sent.append((submission.prompt, submission.automatic))
                    started()
                    await beforeFinish()
                    return outcome(submission.prompt)
                }, didSubmit: { _ in }, finished: { _, restored in
                    self.lockResults.append(restored)
                    finished()
                }))
        }

        func finishTimer() {
            ready = true
            scheduler.submissionFinished()
        }

        func resetScheduler() {
            scheduler = DailyTaskScheduler(tasks: tasks, now: { [unowned self] in now }, calendar: { [unowned self] in calendar },
                foreground: { [unowned self] in foreground }, locked: { [unowned self] in locked }, ready: { [unowned self] in ready },
                canStartLocked: { [unowned self] in canStartLocked },
                submit: { [unowned self] submission in
                    if submission.needsUnlock { sentWhileLocked.append(submission.prompt) }
                    else { sent.append((submission.prompt, submission.automatic)) }
                    ready = false
                })
        }
    }
}
