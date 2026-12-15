#if DEBUG
import XCTest
import PokiCore
@testable import Poki

final class TeachingTraceTests: XCTestCase {
    func testSecureFieldThenLockCannotRestoreEarlierSteps() async {
        var trace = TeachingTrace(bundle: "example")
        trace.sample([control("Switch", "0")], second: 0)
        trace.sample([control("Switch", "1")], second: 15)
        let reader = TeachingReader(trace: trace)
        let field = control("SecureTextField", "secret")
        let result = await reader.pollWhileUnlocked(unlocked: { false }) { source in
            source.receive([field], second: 30)
        }
        XCTAssertEqual(result, .interrupted)
        let draft = await reader.finish()
        XCTAssertEqual(draft.interruption, .secureField)
        XCTAssertTrue(draft.changes.isEmpty)
        XCTAssertNil(draft.skill(named: "Example"))
    }

    @MainActor
    func testLockDuringSuspendedReadDropsOnlyThatSample() async {
        var trace = TeachingTrace(bundle: "example")
        trace.sample([control("Switch", "0")], second: 0)
        trace.sample([control("Switch", "1")], second: 15)
        let reader = TeachingReader(trace: trace)
        let inFlight = control("Switch", "0")
        var unlocked = true
        let result = await reader.pollWhileUnlocked(unlocked: { unlocked }) { source in
            await MainActor.run { unlocked = false }
            return source.receive([inFlight], second: 30)
        }
        XCTAssertEqual(result, .paused)
        _ = await reader.receive([control("Switch", "0")], second: 45)
        let draft = await reader.finish()
        XCTAssertEqual(draft.changes.map(\.second), [15])
        XCTAssertNil(draft.interruption)
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testUnavailableLongSessionNeverFallsBackToRecording() async throws {
        let model = AppModel(launcher: FakeLauncher(), pairer: FakePairing(), computerPrepared: true)
        let session = TeachingSession()
        for _ in 0..<50 where UIApplication.shared.applicationState != .active {
            try await Task.sleep(for: .milliseconds(100))
        }
        session.start(bundle: "local.pokimcp.axfixture", model: model, window: .hour)
        let job = try XCTUnwrap(session.job)
        await job.value
        XCTAssertTrue(session.denied)
        XCTAssertEqual(session.samples, 0)
        XCTAssertNil(session.draft)
        XCTAssertFalse(model.teaching)
    }
    #endif

    func testLockThenExpirationClearsEarlierStepsBeforeReview() {
        var trace = TeachingTrace(bundle: "example")
        trace.sample([control("Switch", "0")], second: 0)
        trace.sample([control("Switch", "1")], second: 15)
        trace.finish()
        XCTAssertEqual(trace.changes.count, 1)
        trace.interrupt(.system)
        XCTAssertEqual(trace.interruption, .system)
        XCTAssertTrue(trace.changes.isEmpty)
        XCTAssertNil(trace.skill(named: "Example"))
    }

    @MainActor
    func testShortDemoNeedsNoExtendedGrant() async {
        let grant = LearningGrant()
        let ok = await grant.request(.demonstration) { XCTFail("Unexpected expiration") }
        XCTAssertTrue(ok)
        grant.finish(success: true)
    }

    func testReviewedMemoryIsScopedAndDoesNotReplacePriorNotes() {
        let store = SkillStore(url: nil)
        XCTAssertFalse(store.saveLearningNote(" ", app: "example"))
        XCTAssertTrue(store.saveLearningNote("My preference", app: "example"))
        XCTAssertFalse(store.saveLearningNote("my preference", app: "elsewhere"))
        XCTAssertEqual(store.notes.map(\.text), ["My preference"])
        XCTAssertEqual(store.notes.first?.app, "example")
        XCTAssertTrue(store.skills.isEmpty)
    }

    func testLongLearningDoesNotJoinChangesAcrossAPause() {
        var trace = TeachingTrace(bundle: "example")
        trace.sample([control("Switch", "0")], second: 0)
        trace.finish()
        trace.sample([control("Switch", "1")], second: 30)
        XCTAssertTrue(trace.changes.isEmpty)
        XCTAssertEqual(LearningWindow.hour.rawValue, 3600)
        XCTAssertGreaterThanOrEqual(LearningWindow.tenMinutes.interval, 15000)
    }

    @MainActor
    func testTeachingNeedsPreparedModeAndExclusiveOwnership() {
        let regular = AppModel(launcher: FakeLauncher(), pairer: FakePairing(), computerPrepared: false)
        XCTAssertFalse(regular.claimTeachingSession())
        let prepared = AppModel(launcher: FakeLauncher(), pairer: FakePairing(), imageMounted: { true }, computerPrepared: true)
        XCTAssertTrue(prepared.claimTeachingSession())
        XCTAssertFalse(prepared.claimTeachingSession())
        prepared.startSession()
        XCTAssertFalse(prepared.sessionOn)
        prepared.releaseTeachingSession()
        XCTAssertTrue(prepared.claimTeachingSession())
        prepared.releaseTeachingSession()
    }

    private func control(_ type: String, _ value: String) -> PKElementNode {
        let node = PKElementNode()
        node.type = type
        node.identifier = "field"
        node.label = "Example"
        node.value = value
        node.frame = CGRect(x: 10, y: 10, width: 50, height: 30)
        node.enabled = true
        return node
    }

    func testRedactionAndParameterizedReplay() throws {
        var trace = TeachingTrace(bundle: "local.pokimcp.axfixture")
        trace.sample([control("TextField", ""), control("Switch", "0")], second: 0)
        trace.sample([control("TextField", "private"), control("Switch", "0")], second: 1)
        trace.sample([control("TextField", "private data"), control("Switch", "0")], second: 2)
        trace.sample([control("TextField", "private data"), control("Switch", "1")], second: 3)
        XCTAssertEqual(trace.changes.map(\.second), [1, 3])
        XCTAssertNil(trace.skill(named: "Example"))
        trace.changes[0].replacement = "public"
        let skill = try XCTUnwrap(trace.skill(named: "Example"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(skill), as: UTF8.self).contains("private"))
        XCTAssertEqual(skill.params, ["text_1": "public"])
        XCTAssertEqual(skill.steps.first?.action["ref"], "@")
        XCTAssertEqual(skill.steps.last?.action["tap"], "@")
        XCTAssertEqual(skill.steps.first?.target?.identifier, "field")
        XCTAssertEqual(skill.steps.last?.expect, ["Example"])
        trace.changes.removeFirst()
        XCTAssertEqual(trace.skill(named: "Example")?.params, [:])
        let store = SkillStore(url: nil)
        XCTAssertTrue(store.saveNewSkill(skill))
        XCTAssertFalse(store.saveNewSkill(try XCTUnwrap(trace.skill(named: "example"))))
        XCTAssertEqual(store.skills.first?.params, skill.params)
    }

    func testFailedWriteDoesNotPublishSkill() throws {
        var trace = TeachingTrace(bundle: "example")
        trace.sample([control("Switch", "0")], second: 0)
        trace.sample([control("Switch", "1")], second: 1)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SkillStore(url: folder.appendingPathComponent("skills.json"))
        XCTAssertFalse(store.saveNewSkill(try XCTUnwrap(trace.skill(named: "Test"))))
        XCTAssertTrue(store.skills.isEmpty)
    }

    func testSecureFieldDiscardsEvenEarlierStepsAndStops() {
        var trace = TeachingTrace(bundle: "example")
        trace.sample([control("Switch", "0")], second: 0)
        trace.sample([control("Switch", "1")], second: 1)
        XCTAssertEqual(trace.changes.count, 1)
        trace.sample([control("SecureTextField", "secret")], second: 2)
        trace.sample([control("Switch", "0")], second: 3)
        XCTAssertEqual(trace.interruption, .secureField)
        XCTAssertTrue(trace.changes.isEmpty)
        XCTAssertNil(trace.skill(named: "Test"))
    }

    func testUnsupportedChangeCannotReplayAFragment() {
        var trace = TeachingTrace(bundle: "example")
        trace.sample([control("Slider", "0"), control("Switch", "0")], second: 0)
        trace.sample([control("Slider", "0"), control("Switch", "1")], second: 1)
        trace.sample([control("Slider", "50")], second: 2)
        XCTAssertEqual(trace.interruption, .unsupportedChange)
        XCTAssertNil(trace.skill(named: "Test"))
    }

    func testFailedReadAfterSwitchCannotSavePartialDemonstration() {
        var trace = TeachingTrace(bundle: "example")
        XCTAssertEqual(trace.receive([control("Switch", "0")], second: 0), .sampled)
        XCTAssertEqual(trace.receive([control("Switch", "1")], second: 1), .sampled)
        XCTAssertNotNil(trace.skill(named: "Example"))
        XCTAssertEqual(trace.receive(nil, second: 2), .interrupted)
        trace.finish()
        XCTAssertEqual(trace.interruption, .readFailed)
        XCTAssertTrue(trace.changes.isEmpty)
        XCTAssertNil(trace.skill(named: "Example"))
    }

    func testSkipsDuplicatesAndConcurrentChanges() {
        var trace = TeachingTrace(bundle: "example")
        trace.sample([control("Switch", "0")], second: 0)
        trace.sample([control("Switch", "1"), control("Switch", "0")], second: 1)
        trace.sample([control("Switch", "1"), control("TextField", "")], second: 2)
        trace.sample([control("Switch", "0"), control("TextField", "change")], second: 3)
        XCTAssertEqual(trace.interruption, .unsupportedChange)
        XCTAssertTrue(trace.changes.isEmpty)
        XCTAssertNil(trace.skill(named: "Test"))
    }
}
#endif
