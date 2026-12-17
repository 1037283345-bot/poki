#if DEBUG && POKI_LEARNING_LAB
import XCTest
@testable import Poki

@MainActor
final class LocalHistoryTests: XCTestCase {
    #if targetEnvironment(simulator)
    func testQuietHistoryReaderNeverEnablesAutomation() async {
        let native = PKInProcess.shared()
        XCTAssertFalse(native.historyAutomationOn())
        let reader = QuietHistoryReader()
        _ = await reader.attach()
        XCTAssertFalse(native.historyAutomationOn())
        _ = await reader.history(deadline: .now.advanced(by: .seconds(5))) { _ in false }
        XCTAssertFalse(native.historyAutomationOn())
        _ = native.close()
    }
    #endif

    func testPhoneTaskPreemptsHistoryAndReturnsAfterCleanup() async throws {
        let storage = try IsolatedTestStorage()
        defer { try? storage.tearDown() }
        let launcher = FakeLauncher()
        let automation = FakeAutomation()
        let model = AppModel(launcher: launcher, automation: automation, imageMounted: { true },
                             storage: storage.storage, computerPrepared: true)
        let history = LocalHistory()
        XCTAssertTrue(model.registerHistory(history))
        defer { model.unregisterHistory(history); model.stopSession() }
        let before = history.taskRevision
        await model.chatTaskBegan()
        model.startSession()
        model.wakeRunner()
        XCTAssertTrue(model.sessionOn)
        XCTAssertEqual(launcher.starts, 1)
        XCTAssertTrue(history.pausedForTask)
        model.runnerChanged(RunnerStatus(state: "running", code: "local_ddi"))
        for _ in 0..<100 where !automation.isOpen { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(automation.isOpen)
        let consent = LocalHistoryConsent(deadline: .now.advanced(by: .seconds(60)), apps: .exclude([]))
        var reads = 0
        _ = await consent.sampleIfAllowed(ticket: consent.id, eligible: { !history.pausedForTask }) {
            reads += 1
            return nil
        }
        XCTAssertEqual(reads, 0)
        await withCheckedContinuation { done in model.finishTask(switching: false) { done.resume() } }
        for _ in 0..<100 where history.pausedForTask { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(history.pausedForTask)
        XCTAssertNotEqual(before, history.taskRevision)
        _ = await consent.sampleIfAllowed(ticket: consent.id, eligible: { !history.pausedForTask }) {
            reads += 1
            return nil
        }
        XCTAssertEqual(reads, 1)
    }

    func testStoppingHistoryDuringTaskDoesNotCloseThePhoneOrRestartHistory() async throws {
        let storage = try IsolatedTestStorage()
        defer { try? storage.tearDown() }
        let automation = FakeAutomation()
        let model = AppModel(launcher: FakeLauncher(), automation: automation, imageMounted: { true },
                             storage: storage.storage, computerPrepared: true)
        defer { model.stopSession() }
        let history = LocalHistory()
        XCTAssertTrue(model.registerHistory(history))
        model.startSession()
        await model.chatTaskBegan()
        model.wakeRunner()
        model.runnerChanged(RunnerStatus(state: "running", code: "local_ddi"))
        for _ in 0..<100 where !automation.isOpen { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(history.pausedForTask)
        history.stop()
        model.unregisterHistory(history)
        XCTAssertTrue(model.sessionOn)
        XCTAssertTrue(automation.isOpen)
        await withCheckedContinuation { done in model.finishTask(switching: false) { done.resume() } }
        XCTAssertFalse(history.recording)
        XCTAssertFalse(history.isAuthorized)
    }

    func testSensesNoticesStayInDaylightAndRespectFourHours() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let morning = Date(timeIntervalSince1970: 8 * 3600)
        XCTAssertFalse(SensesNotice.due(now: morning.addingTimeInterval(-1), last: nil, calendar: calendar))
        XCTAssertTrue(SensesNotice.due(now: morning, last: nil, calendar: calendar))
        XCTAssertFalse(SensesNotice.due(now: morning.addingTimeInterval(14399), last: morning, calendar: calendar))
        XCTAssertTrue(SensesNotice.due(now: morning.addingTimeInterval(14400), last: morning, calendar: calendar))
        XCTAssertFalse(SensesNotice.due(now: morning.addingTimeInterval(13 * 3600), last: morning, calendar: calendar))
        XCTAssertEqual(SensesNotice.content().interruptionLevel, .active)
        XCTAssertNil(SensesNotice.content().sound)
    }

    func testShortcutCannotStartWithoutOwnerAuthorization() async {
        let history = LocalHistory()
        do {
            try await history.startFromShortcut()
            XCTFail("Expected a localized authorization error")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
        XCTAssertFalse(history.recording)
        XCTAssertFalse(history.active)
        XCTAssertFalse(StartSensesIntent.openAppWhenRun)
        XCTAssertFalse(StopSensesIntent.openAppWhenRun)
    }

    func testDefaultExclusionsPermitUnlistedAppsButNeverSystemSheets() {
        let policy = LocalHistoryPolicy.exclude(HistoryCapture.suggested)
        XCTAssertTrue(policy.allows("com.example.notes"))
        for app in HistoryCapture.suggested + HistoryCapture.overlays + ["com.apple.springboard", "com.apple.WebKit.WebContent", "not-a-bundle"] {
            XCTAssertFalse(policy.allows(app.lowercased()), app)
        }
        XCTAssertFalse(policy.allows(Bundle.main.bundleIdentifier!))
        XCTAssertFalse(LocalHistoryPolicy.exclude(["com.example.Notes"]).allows("com.example.notes"))
        XCTAssertTrue(LocalHistoryPolicy.include(["com.example.Notes"]).allows("com.example.notes"))
        XCTAssertFalse(LocalHistoryPolicy.include([]).allows("com.example.notes"))
    }

    func testAppOpensAndRefreshShareTheReadBudget() {
        var cadence = HistoryCadence()
        let start = ContinuousClock.now
        XCTAssertTrue(cadence.admit(.timer, now: start))
        XCTAssertFalse(cadence.admit(.appOpened, now: start.advanced(by: .seconds(30))))
        XCTAssertTrue(cadence.admit(.appOpened, now: start.advanced(by: .seconds(60))))
        XCTAssertFalse(cadence.admit(.refresh, now: start.advanced(by: .seconds(61))))
        XCTAssertTrue(cadence.admit(.refresh, now: start.advanced(by: .seconds(120))))
        XCTAssertFalse(cadence.admit(.refresh, now: start.advanced(by: .seconds(1919))))
        XCTAssertTrue(cadence.admit(.refresh, now: start.advanced(by: .seconds(1920))))
        cadence.completed(changed: false)
        XCTAssertEqual(cadence.interval, .seconds(300))
        cadence.completed(changed: true)
        XCTAssertEqual(cadence.interval, .seconds(120))
    }

    func testRefreshConsumesThePushBudgetForThirtyMinutes() {
        var cadence = HistoryCadence()
        let start = ContinuousClock.now
        XCTAssertTrue(cadence.admit(.refresh, now: start))
        XCTAssertFalse(cadence.admit(.push, now: start.advanced(by: .seconds(1799))))
        XCTAssertTrue(cadence.admit(.push, now: start.advanced(by: .seconds(1800))))
        XCTAssertFalse(cadence.admit(.refresh, now: start.advanced(by: .seconds(3599))))
    }

    func testStopRevokesQueuedInsertBeforeItCanCount() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = DispatchQueue(label: "history.delayed")
        let store = HistoryStore(folder: folder, queue: queue)
        let history = LocalHistory()
        queue.suspend()
        let saved = await history.save(deadline: .now.advanced(by: .seconds(60)), revision: HistoryCapture.accessRevision) { permit in
            await withCheckedContinuation { result in
                store.add(at: .now, app: "example", title: "Demo", text: "Sample", localSample: true, permit: permit) {
                    result.resume(returning: $0)
                }
                history.stop()
                queue.resume()
            }
        }
        XCTAssertFalse(saved)
        XCTAssertEqual(history.count, 0)
        XCTAssertNil(history.lastSaved)
        let rows = await store.recent()
        XCTAssertTrue(rows.isEmpty)
        let expired = HistoryStore.WritePermit(deadline: .now, revision: HistoryCapture.accessRevision)
        store.add(at: .now, app: "example", title: "Expired", text: "Sample", localSample: true, permit: expired)
        let live = HistoryStore.WritePermit(deadline: .now.advanced(by: .seconds(60)), revision: HistoryCapture.accessRevision)
        store.add(at: .now, app: "example", title: "Control", text: "Sample", localSample: true, permit: live)
        let control = await store.recent()
        XCTAssertEqual(control.map(\.title), ["Control"])
        store.close()
        _ = await store.summaryGeneration()
    }

    func testIdleAutomationCannotOpenOrRearmAHistorySession() async {
        let history = LocalHistory()
        let fromShortcut = await history.appOpened()
        let fromPush = await history.onPush()
        XCTAssertFalse(fromShortcut)
        XCTAssertFalse(fromPush)
        XCTAssertFalse(history.active)
        XCTAssertEqual(history.attempts, 0)
        XCTAssertEqual(history.count, 0)
    }

    func testFailedLocalInsertCannotCountAsSaved() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let store = HistoryStore(folder: path)
        let written = await withCheckedContinuation { done in
            store.add(at: .now, app: "example", title: "Demo", text: "Sample", localSample: true) {
                done.resume(returning: $0)
            }
        }
        XCTAssertFalse(written)
    }

    func testTruncatedTreeWithAnOrdinaryLabelStoresNoRow() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = HistoryStore(folder: url)
        let button = PKElementNode()
        button.type = "Button"
        button.label = "Next"
        button.frame = CGRect(x: 0, y: 0, width: 40, height: 30)
        let deep = PKElementNode()
        deep.depth = 63
        deep.type = "Other"
        for nodes in [[button, deep], Array(repeating: button, count: 10_000)] {
            if let sample = LocalHistorySample.reduce(nodes, app: "example"), let text = sample.text {
                store.add(at: Date(), app: sample.app, title: sample.title, text: text, localSample: true)
            }
        }
        let rows = await store.recent()
        XCTAssertTrue(rows.isEmpty)
        store.close()
        _ = await store.summaryGeneration()
        try FileManager.default.removeItem(at: url)
    }

    func testConsentExpiresAfterSchedulingBeforeWake() async {
        var now = ContinuousClock.now
        let consent = LocalHistoryConsent(deadline: now.advanced(by: .seconds(60)), apps: .include(["example"]))
        let scheduled = consent.id
        XCTAssertTrue(consent.allows(scheduled, now: now, unlocked: true, recording: true))
        now = now.advanced(by: .seconds(61))
        var reads = 0
        let sample = await consent.sampleIfAllowed(ticket: scheduled, now: { now }, eligible: { true }) {
            reads += 1
            return HistoryBridge.Read(["ok": true, "app": "example", "text": ["Synthetic"]])
        }
        XCTAssertNil(sample)
        XCTAssertEqual(reads, 0)
    }

    func testExpiredDuringReadAndStaleTicketsCannotPublish() async {
        var now = ContinuousClock.now
        let consent = LocalHistoryConsent(deadline: now.advanced(by: .seconds(1)), apps: .include(["example"]))
        XCTAssertFalse(consent.allows(UUID(), now: now, unlocked: true, recording: true))
        XCTAssertFalse(consent.allows(consent.id, now: now, unlocked: false, recording: true))
        XCTAssertFalse(consent.allows(consent.id, now: now, unlocked: true, recording: false))
        let result = await consent.sampleIfAllowed(ticket: consent.id, now: { now }, eligible: { true }) {
            now = consent.deadline
            return HistoryBridge.Read(["ok": true, "app": "example", "text": ["Synthetic"]])
        }
        XCTAssertNil(result)
    }

    func testSensitiveScreensAreRejectedAndValuesNeverCopied() {
        let button = PKElementNode()
        button.type = "Button"
        button.label = "Next"
        button.value = "Not for history"
        button.frame = CGRect(x: 0, y: 0, width: 40, height: 30)
        XCTAssertEqual(LocalHistorySample.reduce([button], app: "example")?.text, "Next")
        for type in ["SecureTextField", "Keyboard", "TextField", "SearchField", "TextView"] {
            let field = PKElementNode()
            field.type = type
            XCTAssertNil(LocalHistorySample.reduce([button, field], app: "example"))
        }
    }

    func testReviewKeepsLocalAndConnectedSourcesDistinct() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = HistoryStore(folder: url)
        let now = Date()
        store.add(at: now, app: "example", title: "Same", text: "Same")
        store.add(at: now.addingTimeInterval(1), app: "example", title: "Same", text: "Same", localSample: true)
        let rows = await store.entries(from: now.addingTimeInterval(-1), to: now.addingTimeInterval(3))
        XCTAssertEqual(rows.map(\.localSample), [false, true])
        let recent = await store.recent()
        XCTAssertEqual(recent.map(\.localSample), [true, false])
        store.close()
        _ = await store.summaryGeneration()
        try FileManager.default.removeItem(at: url)
    }
}
#endif
