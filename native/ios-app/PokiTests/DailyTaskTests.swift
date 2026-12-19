import AppIntents
import Foundation
@testable import PokiCore
import XCTest
@testable import Poki

@MainActor
final class DailyTaskTests: XCTestCase {
    private let action = "Run Due Poki Tasks"

    private func element(_ label: String, _ type: String = "Button", id: String? = nil, value: String? = nil,
                         node: Int = 0, end: Int = 0, x: Double = 20) -> Element {
        Element(type: type, label: label, value: value, identifier: id,
                frame: Rect(x: x, y: 100, width: 80, height: 30), depth: 1, node: node, end: end)
    }

    private var empty: [Element] {
        [element("Automation", "NavigationBar"), element("No Automations", "StaticText"),
         element("New Shortcut", id: "main.button.newshortcut")]
    }

    private var list: [Element] {
        [element("Automation", "NavigationBar"), element("New Shortcut", id: "main.button.newshortcut"),
         element("09:00, Daily, \(action)", "Switch", value: "1", node: 3, end: 6),
         element("Automation Toggle", "Switch", value: "1", node: 4, x: 250),
         element(action, "StaticText", node: 6)]
    }

    private var editor: [Element] {
        [element(action, "NavigationBar"), element("Back", id: "BackButton"),
         element("editor", "Other", id: "editor", node: 3, end: 32),
         element("Time", id: "dateComponentsPicker", value: "09:00", node: 4),
         element("Time of Day", node: 5), element("Daily", node: 6),
         element("Automation", "Switch", value: "1", node: 7), element("Collapse", node: 8),
         element(action, "Other", node: 10, end: 11), element(action, "StaticText", node: 11)]
    }

    private func withSlot(_ exercise: (DailyTask, DailyTask.Plan) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tasks = DailyTask(file: folder.appendingPathComponent("tasks.json"))
        let plan = DailyTask.Plan(name: "Private", prompt: "Confidential request", hour: 9, minute: 0)
        try tasks.save(plan)
        try await exercise(tasks, plan)
    }

    private func screen(_ controls: [Element], offset: Int = 0, image: Data? = nil) -> PokiCore.ToolAnswer {
        let refs = Dictionary(uniqueKeysWithValues: controls.enumerated().map { ($0.offset + offset + 1, $0.element) })
        return .init(text: "", jpeg: image, isError: false, numberedScreen: .init(bundleID: "com.apple.shortcuts", elements: refs))
    }

    private func run(_ setup: DailyTaskAutomation, pages: [[Element]], help: Int? = nil) async -> [String] {
        var calls: [String] = []
        var index = 0
        do {
            try await setup.run(tool: { name, json in
                let args = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
                XCTAssertEqual(args["full"] as? Bool, true)
                XCTAssertEqual(args["picture"] as? Bool, true)
                let operations = args["actions"] as? [[String: Any]] ?? []
                XCTAssertEqual(operations.count, name == "look" ? 0 : 1)
                if let op = operations.first, let ref = op["tap"] as? Int { calls.append("tap \(ref)") }
                else if let op = operations.first, let value = op["type"] as? String { calls.append("type \(value)") }
                else { calls.append(operations.first?.keys.first ?? name) }
                defer { index += 1 }
                return self.screen(pages[min(index, pages.count - 1)])
            }, recover: { _ in
                calls.append("help")
                return help
            })
        } catch { calls.append("stopped") }
        return calls
    }

    func testNewSlotWaitsForTheGenericActionThenVerifiesTheReopenedEditor() async throws {
        try await withSlot { tasks, plan in
            let setup = try DailyTaskAutomation(plan, tasks: tasks)
            let trigger = [element("Time of Day", "Cell", node: 1, end: 2), element("Time of Day", "StaticText", node: 2)]
            let search = element("Search", "SearchField")
            let emptyEditor = [element("New Shortcut", "NavigationBar")] + editor.dropFirst().dropLast(2) + [search]
            let query = element("Search", "SearchField", value: "Poki")
            let pages = [empty, [element("Scripting"), element("Automation")], trigger, emptyEditor,
                         [search, element("Cancel")], [query, element("Cancel"), element("Run Poki Daily Task", "Cell")],
                         [query, element("Cancel"), element(action, "Cell")], editor, list, editor]
            let calls = await run(setup, pages: pages)
            XCTAssertEqual(calls, ["launch", "tap 3", "tap 2", "tap 1", "tap 9", "type Poki", "look", "tap 3", "tap 2", "tap 5"])
            XCTAssertTrue(tasks.hasAutomation(hour: 9, minute: 0))
            XCTAssertNil(tasks.shortcutReceipt(for: plan))
            let other = DailyTask.Plan(prompt: "Different", hour: 9, minute: 0)
            try tasks.save(other)
            let again = await run(try DailyTaskAutomation(other, tasks: tasks), pages: [])
            XCTAssertTrue(again.isEmpty)
        }
    }

    func testExistingSlotIsReadOnlyAndRequiresTheActionInsideTheEditor() async throws {
        try await withSlot { tasks, plan in
            var wrongTime = editor
            wrongTime[3].value = "09:01"
            var off = editor
            off[6].value = "0"
            var legacy = editor
            legacy.append(element("Task", "Other", id: "editor.action.org.example.RunDailyTaskIntent.task"))
            for invalid in [wrongTime, off, legacy, Array(editor.dropLast(2)), editor + [element("Allow Running When Locked", "Switch", value: "0")]] {
                let calls = await run(try DailyTaskAutomation(plan, tasks: tasks), pages: [list, invalid])
                XCTAssertEqual(calls.filter { $0.hasPrefix("tap") }, ["tap 5"])
                XCTAssertFalse(tasks.hasAutomation(hour: 9, minute: 0))
            }
            let calls = await run(try DailyTaskAutomation(plan, tasks: tasks), pages: [list, editor])
            XCTAssertEqual(calls, ["launch", "tap 5"])
            XCTAssertTrue(tasks.hasAutomation(hour: 9, minute: 0))
        }
    }

    func testRecoveryChoosesANativeLibraryEntryAndReturnsControlToTheScript() async throws {
        try await withSlot { tasks, plan in
            let library = [element("Library", "NavigationBar"), element("Personal", "Cell"), element("Automation", "Cell")]
            let pages = Array(repeating: library, count: 6) + [list, editor]
            let denied = await run(try DailyTaskAutomation(plan, tasks: tasks), pages: pages, help: 2)
            XCTAssertFalse(denied.contains("tap 2"))
            XCTAssertFalse(tasks.hasAutomation(hour: 9, minute: 0))
            let calls = await run(try DailyTaskAutomation(plan, tasks: tasks), pages: pages, help: 3)
            XCTAssertEqual(calls.suffix(4), ["help", "look", "tap 3", "tap 5"])
            XCTAssertTrue(tasks.hasAutomation(hour: 9, minute: 0))
        }
    }

    func testASecondSlotLeavesOnlyTheUnchangedRegisteredEditor() async throws {
        try await withSlot { tasks, plan in
            var previous = editor
            previous[3].value = "08:00"
            var undo = element("Undo", node: 41)
            undo.enabled = false
            var redo = element("Redo", node: 42)
            redo.enabled = false
            previous += [element("Remove Action", node: 9), element("Remove Action", node: 12), undo, redo]
            let stop = [element("Stop", "Alert")]
            let unknown = await run(try DailyTaskAutomation(plan, tasks: tasks), pages: [previous, stop])
            XCTAssertFalse(unknown.contains("tap 2"))
            try tasks.markAutomationConfigured(hour: 8, minute: 0)
            var draft = previous
            draft[draft.count - 2].enabled = true
            var privateTitle = previous
            privateTitle[0].label = "Personal"
            var titleOnly = previous
            titleOnly.remove(at: 9)
            for unsafe in [draft, privateTitle, titleOnly, Array(previous.dropLast()),
                           previous + [element("Remove Action", node: 15)],
                           previous + [element("Task", "Other", id: "editor.action.org.example.RunDailyTaskIntent.task")]] {
                let calls = await run(try DailyTaskAutomation(plan, tasks: tasks), pages: [unsafe, stop])
                XCTAssertEqual(calls, ["launch", "look", "stopped"])
            }

            var oldList = list
            oldList[2].label = "08:00, Daily, \(action)"
            let search = element("Search", "SearchField")
            let blank = [element("New Shortcut", "NavigationBar")] + editor.dropFirst().dropLast(2) + [search]
            let pages = [previous, previous, oldList, oldList, oldList, [element("Time of Day")], blank,
                         [search, element("Cancel")], [element("Search", "SearchField", value: "Poki"), element(action, "Cell")],
                         editor, list, editor]
            let calls = await run(try DailyTaskAutomation(plan, tasks: tasks), pages: pages)
            XCTAssertEqual(calls, ["launch", "tap 2", "look", "swipe", "swipe", "tap 2", "tap 1",
                                   "tap 9", "type Poki", "tap 2", "tap 2", "tap 5"])
            XCTAssertTrue(tasks.hasAutomation(hour: 8, minute: 0))
            XCTAssertTrue(tasks.hasAutomation(hour: 9, minute: 0))
        }
    }

    func testDelayedLibraryTransitionOnlyReadsUntilTheListArrives() async throws {
        try await withSlot { tasks, plan in
            let library = [element("Library", "NavigationBar"), element("Automation")]
            let calls = await run(try DailyTaskAutomation(plan, tasks: tasks), pages: [library, library, list, editor])
            XCTAssertEqual(calls, ["launch", "tap 2", "look", "tap 5"])
            XCTAssertTrue(tasks.hasAutomation(hour: 9, minute: 0))
        }
    }

    func testRefusedScrollCannotEstablishThatTheSlotIsAbsent() async throws {
        try await withSlot { tasks, plan in
            let setup = try DailyTaskAutomation(plan, tasks: tasks)
            var calls = 0
            do {
                try await setup.run(tool: { _, _ in
                    calls += 1
                    if calls == 1 { return self.screen([self.empty[0], self.empty[2], self.element("Alarm", "Switch")]) }
                    if calls == 2 { return .init(text: "not_sent from action 1: the owner declined on the phone", jpeg: nil, isError: true) }
                    return self.screen([self.element("Allow", "Alert")])
                }, recover: { _ in XCTFail("Do not route a declined request to a model"); return nil })
                XCTFail("A refused input cannot verify a slot")
            } catch {
                XCTAssertEqual(calls, 2)
                XCTAssertFalse(setup.configured)
            }
        }
    }

    func testSlowWheelsUseEachFreshReferenceAndRecheckTheHourAfterMinuteWrap() async throws {
        try await withSlot { tasks, plan in
            var blank = [element("New Shortcut", "NavigationBar")] + editor.dropFirst().dropLast(2)
            blank[3].value = nil
            let setup = try DailyTaskAutomation(plan, tasks: tasks)
            var index = 0
            var reads = 0
            let wheels = (30...59).map { (9, $0) } + [(10, 0), (9, 0)]
            do {
                try await setup.run(tool: { name, json in
                    let args = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
                    let input = (args["actions"] as? [[String: Any]])?.first
                    defer { index += 1 }
                    switch index {
                    case 0: return self.screen(self.empty)
                    case 1: return self.screen([self.element("Time of Day")])
                    case 2: return self.screen(blank)
                    case 3: XCTAssertEqual(input?["tap"] as? Int, 4)
                    default:
                        let previous = index - 4
                        if previous == wheels.count - 1 {
                            XCTAssertEqual(input?["tap"] as? Int, previous * 3 + 1)
                            return self.screen([self.element("Stop", "Alert")])
                        }
                        let adjust = input?["adjust"] as? [String: Int]
                        XCTAssertEqual(adjust?["ref"], previous * 3 + (previous < 30 ? 3 : 2))
                        reads += 1
                    }
                    let sample = wheels[index - 3]
                    return self.screen([self.element("Dismiss", "Other", id: "PopoverDismissRegion"),
                                        self.element("", "PickerWheel", value: "\(sample.0)点"),
                                        self.element("", "PickerWheel", value: "\(sample.1)分钟", x: 130)], offset: (index - 3) * 3)
                }, recover: { _ in XCTFail("Moving wheels are progress"); return nil })
                XCTFail("A picker alone cannot prove setup")
            } catch {
                XCTAssertEqual(reads, 31)
                XCTAssertFalse(setup.configured)
            }
        }
    }

    func testUnknownSaveDoesNotResendOrAcceptModelSuccess() async throws {
        try await withSlot { tasks, plan in
            let search = element("Search", "SearchField")
            let pages = [empty, [element("Time of Day")], [element("New Shortcut", "NavigationBar")] + editor.dropFirst().dropLast(2) + [search],
                         [search, element("Cancel")],
                         [element("Search", "SearchField", value: "Poki"), element(action, "Cell")], editor]
            let calls = await run(try DailyTaskAutomation(plan, tasks: tasks), pages: pages, help: 2)
            XCTAssertEqual(calls.filter { $0 == "tap 2" }.count, 2, "One action selection and one Back")
            XCTAssertEqual(calls.filter { $0 == "tap 3" }.count, 1)
            XCTAssertFalse(tasks.hasAutomation(hour: 9, minute: 0))
        }
    }

    func testChangedPlanAndPermissionPromptCannotStartOrContinueSetup() async throws {
        try await withSlot { tasks, plan in
            let setup = try DailyTaskAutomation(plan, tasks: tasks)
            let calls = await run(setup, pages: [[element("Allow", "Alert")]])
            XCTAssertEqual(calls, ["launch", "stopped"])
            try tasks.remove(plan.id)
            let stale = await run(setup, pages: [empty])
            XCTAssertEqual(stale, ["stopped"])
            XCTAssertThrowsError(try DailyTaskAutomation(plan, tasks: tasks))
        }
    }

    func testShortcutUsesOnlyTodaysScheduledMinuteAndSharesTheDailyClaim() async throws {
        try withSchedule { file, plan in
            let tasks = DailyTask(file: file)
            let due = time(18)
            for offset in [-1.0, 60.0] {
                XCTAssertEqual(try tasks.receiveShortcut(at: due.addingTimeInterval(offset), calendar: utc), [])
            }
            let event = try XCTUnwrap(tasks.receiveShortcut(at: due.addingTimeInterval(59), calendar: utc).first)
            XCTAssertEqual(event, delivery(plan, on: 18))
            XCTAssertEqual(tasks.run(event, ready: true, at: due.addingTimeInterval(59), calendar: utc) { _ in }, .submitted)
            let edited = DailyTask.Plan(id: plan.id, prompt: "Read the date.", hour: 10, minute: 0)
            try tasks.save(edited, replacing: plan.noticeID)
            let reopened = DailyTask(file: file)
            let later = time(18, hour: 10)
            XCTAssertEqual(try reopened.receiveShortcut(at: later, calendar: utc), [])
            XCTAssertFalse(reopened.shouldRemind(.init(id: edited.noticeID, date: later), at: later, calendar: utc))
            let tomorrow = time(19, hour: 10)
            XCTAssertEqual(try reopened.receiveShortcut(at: tomorrow, calendar: utc).first?.id, edited.noticeID)
        }
    }

    func testLegacyScheduleCanBePausedAndResumedWithoutReplayingItsReminder() async throws {
        try withSchedule { file, plan in
            let legacy = ["plans": [["id": plan.id.uuidString, "revision": plan.noticeID.uuidString,
                                     "prompt": plan.prompt, "hour": 9, "minute": 0] as [String: Any]]]
            try JSONSerialization.data(withJSONObject: legacy).write(to: file)
            let tasks = DailyTask(file: file)
            XCTAssertEqual(tasks.plans, [plan])
            XCTAssertTrue(try XCTUnwrap(tasks.plans.first).autoUnlockWhenLocked)
            let original = delivery(plan, on: 18)
            tasks.request(original, at: time(18), calendar: utc)
            XCTAssertEqual(tasks.pending.count, 1)

            let paused = plan.settingEnabled(false)
            try tasks.save(paused, replacing: plan.noticeID)
            XCTAssertTrue(tasks.pending.isEmpty)
            let reopened = DailyTask(file: file)
            XCTAssertEqual(reopened.plans, [paused])
            let clock = DailyTaskClock(now: time(18).addingTimeInterval(-1))
            XCTAssertTrue(clock.advance(to: time(18), plans: reopened.plans, calendar: utc).isEmpty)
            for event in [original, delivery(paused, on: 18)] {
                XCTAssertFalse(reopened.shouldRemind(event, at: time(18), calendar: utc))
                XCTAssertEqual(reopened.run(event, ready: true, at: time(18), calendar: utc) { _ in
                    XCTFail("A paused task must not run")
                }, .ignored)
            }
            let resumed = paused.settingEnabled(true)
            try reopened.save(resumed, replacing: paused.noticeID)
            XCTAssertThrowsError(try reopened.remove(plan.id, matching: paused.noticeID))
            XCTAssertFalse(reopened.shouldRemind(original, at: time(18), calendar: utc))
            var submitted: [String] = []
            let result = reopened.run(delivery(resumed, on: 19), ready: true, at: time(19), calendar: utc) {
                submitted.append($0)
            }
            XCTAssertEqual(result, .submitted)
            XCTAssertEqual(submitted, [plan.prompt])
        }
    }

    func testUnlockPreferenceSurvivesPauseAndReloadAndRejectsInvalidValues() throws {
        try withSchedule { file, plan in
            var fields: [String: Any] = ["id": plan.id.uuidString, "revision": plan.noticeID.uuidString,
                                         "prompt": plan.prompt, "hour": 9, "minute": 0, "autoUnlockWhenLocked": false]
            try JSONSerialization.data(withJSONObject: ["plans": [fields]]).write(to: file)
            let tasks = DailyTask(file: file)
            let paused = try XCTUnwrap(tasks.plans.first).settingEnabled(false)
            try tasks.save(paused, replacing: plan.noticeID)
            let reopened = DailyTask(file: file)
            let resumed = try XCTUnwrap(reopened.plans.first).settingEnabled(true)
            try reopened.save(resumed, replacing: paused.noticeID)
            let saved = try XCTUnwrap(DailyTask(file: file).plans.first)
            XCTAssertFalse(saved.autoUnlockWhenLocked)

            fields["autoUnlockWhenLocked"] = "false"
            try JSONSerialization.data(withJSONObject: ["plans": [fields]]).write(to: file)
            XCTAssertFalse(DailyTask(file: file).isAvailable)
        }
    }

    func testClaimIsPersistedBeforeSubmissionAndSurvivesReopening() async throws {
        try withSchedule { file, plan in
            let app = DailyTask(file: file)
            let delivery = delivery(plan, on: 18)
            var submitted: [String] = []
            app.request(delivery, at: time(18), calendar: utc)
            let pending = try XCTUnwrap(app.pending.first?.delivery)
            XCTAssertEqual(app.run(pending, ready: false, at: time(18), calendar: utc) { submitted.append($0) }, .waiting)
            XCTAssertEqual(app.pending.map(\.delivery), [delivery])
            XCTAssertTrue(submitted.isEmpty)

            XCTAssertEqual(app.run(pending, ready: true, at: time(18), calendar: utc) {
                let otherLaunch = DailyTask(file: file)
                otherLaunch.request(delivery, at: time(18), calendar: utc)
                XCTAssertTrue(otherLaunch.pending.isEmpty, "The claim must already be durable when submission begins")
                submitted.append($0)
            }, .submitted)
            XCTAssertTrue(app.pending.isEmpty)
            XCTAssertEqual(app.run(delivery, ready: true, at: time(18), calendar: utc) { submitted.append($0) }, .ignored)

            let reopened = DailyTask(file: file)
            reopened.request(delivery, at: time(18), calendar: utc)
            XCTAssertTrue(reopened.pending.isEmpty)
            XCTAssertEqual(reopened.run(delivery, ready: true, at: time(18), calendar: utc) { submitted.append($0) }, .ignored)
            XCTAssertEqual(submitted, [plan.prompt])
        }
    }

    func testOnlyLatestDueOccurrenceCanRunAndTomorrowCanRunAgain() async throws {
        try withSchedule { file, plan in
            let app = DailyTask(file: file)
            let yesterday = delivery(plan, on: 17)
            let delayed = DailyTask.Delivery(id: plan.noticeID, date: time(18, hour: 7))
            let today = delivery(plan, on: 18)
            let tomorrow = delivery(plan, on: 19)
            var submitted: [String] = []
            XCTAssertEqual(app.run(delayed, ready: true, at: time(18, hour: 8), calendar: utc) { submitted.append($0) }, .submitted)
            XCTAssertEqual(app.run(yesterday, ready: true, at: time(18, hour: 8), calendar: utc) { submitted.append($0) }, .ignored)
            XCTAssertEqual(app.run(yesterday, ready: true, at: time(18), calendar: utc) { submitted.append($0) }, .ignored)
            XCTAssertEqual(app.run(today, ready: true, at: time(18), calendar: utc) { submitted.append($0) }, .submitted)
            XCTAssertEqual(app.run(tomorrow, ready: true, at: time(19), calendar: utc) { submitted.append($0) }, .submitted)
            XCTAssertEqual(submitted, [plan.prompt, plan.prompt, plan.prompt])
        }
    }

    func testEditingOrCancellingRejectsAnAlreadyDeliveredNotification() async throws {
        try withSchedule { file, plan in
            let app = DailyTask(file: file)
            let old = delivery(plan, on: 18)
            app.request(old, at: time(18), calendar: utc)
            let edited = DailyTask.Plan(id: plan.id, prompt: "Read the date.", hour: 9, minute: 0)
            try app.save(edited, replacing: plan.noticeID)
            XCTAssertTrue(app.pending.isEmpty)
            let editedDelivery = delivery(edited, on: 18)
            app.request(old, at: time(18), calendar: utc)
            XCTAssertTrue(app.pending.isEmpty)
            try app.remove(edited.id)
            app.request(editedDelivery, at: time(18), calendar: utc)
            XCTAssertTrue(app.pending.isEmpty)
            XCTAssertTrue(DailyTask(file: file).plans.isEmpty)
        }
    }

    func testTwoSameTimeTasksWaitInTapOrderAndClaimIndependently() async throws {
        try withSchedule { file, first in
            let second = DailyTask.Plan(name: "Date", prompt: "Read the date.", hour: 9, minute: 0)
            try DailyTask(file: file).save(second)
            let app = DailyTask(file: file)
            XCTAssertEqual(app.plans, [first, second])

            let a = delivery(first, on: 18), b = delivery(second, on: 18)
            var submitted: [String] = []
            app.request(b, at: time(18), calendar: utc)
            app.request(a, at: time(18), calendar: utc)
            app.request(b, at: time(18), calendar: utc)
            XCTAssertEqual(app.pending.map(\.delivery), [b, a])
            XCTAssertEqual(app.run(b, ready: true, at: time(18), calendar: utc) { submitted.append($0) }, .submitted)
            XCTAssertEqual(app.pending.map(\.delivery), [a])
            XCTAssertEqual(app.run(a, ready: false, at: time(18), calendar: utc) { submitted.append($0) }, .waiting)
            XCTAssertEqual(app.pending.map(\.delivery), [a])
            XCTAssertEqual(app.run(a, ready: true, at: time(18), calendar: utc) { submitted.append($0) }, .submitted)
            XCTAssertEqual(submitted, [second.prompt, first.prompt])

            let reopened = DailyTask(file: file)
            for entry in [a, b] { reopened.request(entry, at: time(18), calendar: utc) }
            XCTAssertTrue(reopened.pending.isEmpty)
        }
    }

    func testEditingKeepsTheDueClaimAndRemovingLeavesOthersWaiting() async throws {
        try withSchedule { file, first in
            let app = DailyTask(file: file)
            let second = DailyTask.Plan(prompt: "Check the date.", hour: 9, minute: 0)
            try app.save(second)
            let secondDelivery = delivery(second, on: 18)
            app.request(secondDelivery, at: time(18), calendar: utc)
            XCTAssertEqual(app.run(delivery(first, on: 18), ready: true, at: time(18), calendar: utc) { _ in }, .submitted)

            let edited = DailyTask.Plan(id: first.id, prompt: "Read the build number.", hour: 9, minute: 0)
            try app.save(edited, replacing: first.noticeID)
            app.request(delivery(edited, on: 18), at: time(18), calendar: utc)
            XCTAssertEqual(app.pending.map(\.delivery), [secondDelivery])
            try app.remove(first.id)
            XCTAssertEqual(app.pending.map(\.delivery), [secondDelivery])
            XCTAssertEqual(DailyTask(file: file).plans, [second])
        }
    }

    func testAnEditInFlightCannotResurrectADeletedSchedule() async throws {
        try withSchedule { file, plan in
            let app = DailyTask(file: file)
            let edit = DailyTask.Plan(id: plan.id, prompt: "Read the date.", hour: 9, minute: 0)
            try app.remove(plan.id)
            XCTAssertThrowsError(try app.save(edit, replacing: plan.noticeID))
            XCTAssertTrue(app.plans.isEmpty)
        }
    }

    func testAtCapacityEditingIsAllowedButAddingDoesNotReplaceAnyTask() async throws {
        XCTAssertEqual(DailyTask.capacity, 20)
        try withSchedule { file, first in
            let app = DailyTask(file: file)
            for index in 1..<DailyTask.capacity {
                try app.save(.init(prompt: "Task \(index)", hour: 12, minute: 0))
            }
            let before = app.plans
            XCTAssertThrowsError(try app.save(.init(prompt: "One too many", hour: 9, minute: 0)))
            XCTAssertEqual(app.plans, before)
            let edited = DailyTask.Plan(id: first.id, prompt: "Edited task", hour: 11, minute: 0)
            try app.save(edited, replacing: first.noticeID)
            XCTAssertEqual(app.plans.count, DailyTask.capacity)
            XCTAssertEqual(app.plans.first, edited)
        }
    }

    func testPersistenceFailureDoesNotSubmit() async throws {
        try withSchedule { file, plan in
            let app = DailyTask(file: file)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            XCTAssertEqual(app.run(delivery(plan, on: 18), ready: true, at: time(18), calendar: utc) { _ in
                XCTFail("The claim must be saved before the task can act")
            }, .waiting)
        }
    }

    func testUnreadableSchedulesCannotBeOverwrittenAndRecoverOnRetry() async throws {
        try withSchedule { file, plan in
            let original = DailyTask(file: file)
            let due = delivery(plan, on: 18)
            XCTAssertEqual(original.run(due, ready: true, at: time(18), calendar: utc) { _ in }, .submitted)
            let bytes = try Data(contentsOf: file)
            var readable = false
            let tasks = DailyTask(file: file, read: { url in
                guard readable else { throw CocoaError(.fileReadNoPermission) }
                return try Data(contentsOf: url)
            })
            XCTAssertFalse(tasks.isAvailable)
            XCTAssertThrowsError(try tasks.save(.init(prompt: "Must not replace existing data", hour: 10, minute: 0)))
            XCTAssertThrowsError(try tasks.remove(plan.id))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            tasks.retryLoading()
            XCTAssertFalse(tasks.isAvailable)
            readable = true
            tasks.retryLoading()
            XCTAssertTrue(tasks.isAvailable)
            XCTAssertEqual(tasks.plans, original.plans)
            XCTAssertEqual(tasks.run(due, ready: true, at: time(18), calendar: utc) { _ in XCTFail("The saved claim must survive") }, .ignored)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            let next = DailyTask.Plan(prompt: "A new task after recovery", hour: 10, minute: 0)
            try tasks.save(next)
            XCTAssertEqual(DailyTask(file: file).plans, original.plans + [next])
        }
    }

    func testInvalidExistingSchedulesAreNotReplacedWithAnEmptyList() async throws {
        try withSchedule { file, plan in
            let bytes = Data("not valid schedule JSON".utf8)
            try bytes.write(to: file)
            let tasks = DailyTask(file: file)
            XCTAssertFalse(tasks.isAvailable)
            XCTAssertThrowsError(try tasks.save(.init(prompt: "Must not overwrite", hour: 10, minute: 0)))
            XCTAssertThrowsError(try tasks.remove(plan.id))
            tasks.retryLoading()
            XCTAssertFalse(tasks.isAvailable)
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testCorruptPlanValuesKeepTheOriginalFileReadOnly() async throws {
        try withSchedule { file, plan in
            let original = try Data(contentsOf: file)
            let next = DailyTask.Plan(prompt: "New task", hour: 10, minute: 0)
            for damaged in [
                [plan, plan],
                [plan, .init(id: plan.id, prompt: "Another task", hour: 11, minute: 0)],
                [.init(prompt: "Outside the day", hour: 24, minute: 0)],
                [.init(prompt: "Invalid minute", hour: 9, minute: -1)],
                [.init(prompt: "   ", hour: 9, minute: 0)]
            ] {
                let bytes = try JSONEncoder().encode(["plans": damaged])
                try bytes.write(to: file)
                let tasks = DailyTask(file: file)
                XCTAssertFalse(tasks.isAvailable)
                XCTAssertTrue(tasks.plans.isEmpty)
                XCTAssertThrowsError(try tasks.save(next))
                XCTAssertThrowsError(try tasks.remove(plan.id))
                tasks.retryLoading()
                XCTAssertFalse(tasks.isAvailable)
                XCTAssertEqual(try Data(contentsOf: file), bytes)

                try original.write(to: file)
                tasks.retryLoading()
                XCTAssertTrue(tasks.isAvailable)
                XCTAssertEqual(tasks.plans, [plan])
                try tasks.save(next)
                XCTAssertEqual(DailyTask(file: file).plans, [plan, next])
            }
        }
    }

    func testWestwardTravelDoesNotSkipTheNextLocalDueInstant() async throws {
        try withSchedule { file, plan in
            let tasks = DailyTask(file: file)
            var tokyo = utc; tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
            var losAngeles = utc; losAngeles.timeZone = TimeZone(identifier: "America/Los_Angeles")!
            let day = DateComponents(year: 2026, month: 11, day: 18, hour: 9)
            let first = tokyo.date(from: day)!, next = losAngeles.date(from: day)!
            XCTAssertTrue(next > first)
            XCTAssertEqual(tasks.run(.init(id: plan.noticeID, date: first), ready: true, at: first, calendar: tokyo) { _ in }, .submitted)
            let reopened = DailyTask(file: file)
            XCTAssertEqual(reopened.run(.init(id: plan.noticeID, date: next), ready: true, at: next, calendar: losAngeles) { _ in }, .submitted)
            XCTAssertEqual(reopened.run(.init(id: plan.noticeID, date: next), ready: true, at: next, calendar: losAngeles) { _ in }, .ignored)
        }
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func time(_ day: Int, hour: Int = 9) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: 0))!
    }

    private func delivery(_ plan: DailyTask.Plan, on day: Int) -> DailyTask.Delivery {
        DailyTask.Delivery(id: plan.noticeID, date: time(day))
    }

    private func withSchedule(_ exercise: (URL, DailyTask.Plan) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("daily-task.json")
        let plan = DailyTask.Plan(prompt: "Read the iOS version.", hour: 9, minute: 0)
        try DailyTask(file: file).save(plan)
        try exercise(file, plan)
    }
}
