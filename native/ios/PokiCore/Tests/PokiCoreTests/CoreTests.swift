import XCTest
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import PokiCore

final class BasicsTests: XCTestCase {
    func testBase32() {
        XCTAssertEqual(base32(Data("foobar".utf8)), "mzxw6ytboi")
        XCTAssertEqual(base32(Data(count: 32)).count, 52)
    }

    func testJSONRoundTrip() throws {
        let value: JSON = ["a": [1, 2.5, "x", true, nil], "b": ["c": "d"]]
        XCTAssertEqual(try JSON.parse(value.serialized()), value)
    }

    func testJSONIntTruncatesTowardZeroAndRejectsOutOfRangeValues() {
        XCTAssertEqual(JSON.number(42).int, 42)
        XCTAssertEqual(JSON.string("-7").int, -7)
        XCTAssertEqual(JSON.number(3.75).int, 3)
        XCTAssertEqual(JSON.number(-3.75).int, -3)
        XCTAssertEqual(JSON.number(Double(Int.min)).int, Int.min)

        let invalid: [JSON] = [
            .string("NaN"), .string("inf"), .string("-Infinity"), .string("1e30"),
            .number(1e30), .number(-1e30), .number(-Double(Int.min)),
        ]
        for value in invalid {
            XCTAssertNil(value.int, "\(value)")
        }
    }

    func testDeadlineDoesNotWaitForAnOperationThatIgnoresCancellation() async {
        let started = Date()
        do {
            _ = try await withDeadline(0.2, "a stuck step") { await hang() }
            XCTFail("expected the deadline")
        } catch let error as DeadlineExceeded {
            XCTAssertEqual(error.what, "a stuck step")
        } catch { XCTFail("\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testSensitiveWordsMatchWholeWords() {
        let rules = SensitivityRules()
        let app = Foreground(bundleID: "com.example.app", name: "App")
        let alert = Element(type: "Alert", label: nil, value: nil, identifier: nil, frame: Rect(x: 40, y: 300, width: 310, height: 180), depth: 1, node: 2, end: 3)
        let deletePhoto = Element(type: "Button", label: "Delete Photo", value: nil, identifier: nil, frame: Rect(x: 56, y: 420, width: 278, height: 44), depth: 2, node: 3, end: 3)
        let display = Element(type: "Button", label: "Display & Brightness", value: nil, identifier: nil, frame: Rect(x: 16, y: 100, width: 200, height: 44), depth: 1, node: 2, end: 2)
        let confirmPay = Element(type: "Other", label: "确认支付", value: nil, identifier: nil, frame: Rect(x: 16, y: 100, width: 120, height: 44), depth: 1, node: 2, end: 2)
        XCTAssertEqual(rules.reason(touching: deletePhoto, typing: false, app: app, secureOnScreen: false, in: [alert, deletePhoto]), "deleting (\"delete\")")
        XCTAssertNil(rules.reason(touching: display, typing: false, app: app, secureOnScreen: false, in: [display]))
        XCTAssertEqual(rules.reason(touching: confirmPay, typing: false, app: app, secureOnScreen: false, in: [confirmPay]), "a payment (\"支付\")")
    }
}

/// What the agent reads while the loopback is down: the owner's way back depends on the connection.
final class LoopbackWaitTests: XCTestCase {
    func testTheBuiltInConnectionSendsTheOwnerBackToPokiNotToAProxyApp() {
        XCTAssertEqual(
            RunnerState.waitingForLoopback(since: "14:02:11", tunnelWithoutAnswer: false, connection: .builtIn),
            .starting("waiting for the loopback since 14:02:11: Poki's local connection is off, or another VPN app replaced it. The owner opens Poki and taps Enable local connection in Setup, or turns Poki's VPN back on in iOS Settings > VPN; the runner starts again by itself within seconds of that. Nothing on the phone changes meanwhile"))
        XCTAssertEqual(
            RunnerState.waitingForLoopback(since: nil, tunnelWithoutAnswer: true, connection: .builtIn),
            .starting("waiting for the loopback: Poki's local connection is on, but this iPhone's developer services do not answer at 10.7.0.1. The owner opens Poki and taps Enable local connection in Setup, or turns Poki's VPN back on in iOS Settings > VPN; the runner starts again by itself within seconds of that. Nothing on the phone changes meanwhile"))
    }

    func testAProxyAppKeepsItsOwnInstructions() {
        XCTAssertEqual(
            RunnerState.waitingForLoopback(since: "14:02:11", tunnelWithoutAnswer: false, connection: .external),
            .starting("waiting for the loopback since 14:02:11: the loopback at 10.7.0.1 is not answering. The owner turns the proxy app's tunnel (Surge, Loon, Shadowrocket or sing-box) back on; the runner starts again by itself within seconds of that. Nothing on the phone changes meanwhile"))
        XCTAssertEqual(
            RunnerState.waitingForLoopback(since: nil, tunnelWithoutAnswer: true, connection: .external),
            .starting("waiting for the loopback: the proxy app's tunnel is on but does not reflect 10.7.0.1. The owner turns the proxy app's tunnel (Surge, Loon, Shadowrocket or sing-box) back on; the runner starts again by itself within seconds of that. Nothing on the phone changes meanwhile"))
    }
}

final class AutomationAuthorizationTests: XCTestCase {
    func testUnsentLaunchDuringStartupCanReadAgainWithoutOwnerHandoff() async {
        let (core, wda, host) = makeCore {
            $0.runnerWait = 0
            $0.resolveInstalledApp = { $0 == "com.apple.shortcuts" ? $0 : nil }
        }
        host.state.value = .starting("Not started")
        let launch = await core.callTool("do", arguments: #"{"actions":[{"launch":"com.apple.shortcuts"}]}"#)
        XCTAssertFalse(launch.waitingForOwner, launch.text)
        XCTAssertTrue(launch.runnerStarting, launch.text)
        XCTAssertTrue(launch.text.contains("Nothing was sent"), launch.text)
        host.state.value = .running
        let read = await core.callTool("look", arguments: #"{"full":true}"#)
        XCTAssertNotNil(read.numberedScreen, read.text)
        XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty)
    }

    func testOriginalLookReadsTheScreenAfterTheOwnerAllowsAutomation() async {
        let (core, wda, host) = makeCore { $0.runnerWait = 0 }
        host.state.value = .awaitingAutomationAuthorization("the owner is entering the passcode")
        host.readRunnerState.value = {
            wda.source([("StaticText", "Screen after authorization")])
            return .running
        }

        let screen = await core.callTool("look", arguments: "{}")

        XCTAssertFalse(screen.isError, screen.text)
        XCTAssertTrue(screen.text.contains("Screen after authorization"), screen.text)
        XCTAssertNotNil(screen.jpeg)
    }

    func testDecliningAutomationEndsTheOriginalLookWithoutReadingTheScreen() async {
        let (core, wda, host) = makeCore { $0.runnerWait = 0 }
        host.state.value = .awaitingAutomationAuthorization("the owner is entering the passcode")
        host.readRunnerState.value = { .failed("the owner cancelled automation authorization", fix: nil) }

        let screen = await core.callTool("look", arguments: "{}")

        XCTAssertTrue(screen.isError, screen.text)
        XCTAssertTrue(screen.text.contains("the owner cancelled automation authorization"), screen.text)
        XCTAssertNil(screen.jpeg)
        XCTAssertTrue(wda.sent.isEmpty)
    }

    func testAnActionWaitingForAuthorizationRequiresAReadOfTheNewScreen() async {
        let (core, wda, host) = makeCore { $0.runnerWait = 0 }
        host.state.value = .awaitingAutomationAuthorization("the owner is entering the passcode")
        host.readRunnerState.value = { .running }

        let step = await core.callTool("do", arguments: #"{"actions":[{"tap":[20,100]}]}"#)

        XCTAssertTrue(step.text.contains("Call look to read the current screen"), step.text)
        XCTAssertTrue(step.text.contains("Nothing was sent"), step.text)
        XCTAssertTrue(wda.sent.isEmpty)
    }

    /// A path names its targets by text and waits for each on the screen it lands on, so it goes
    /// right after authorization without a look first; a point in it still needs one.
    func testAPathByTextNeedsNoLookAfterAuthorization() async {
        for (steps, sends) in [([["tap": "General"]] as [JSON], true), ([["tap": [20, 100]]], false)] {
            let (core, wda, host) = makeCore { $0.runnerWait = 0 }
            host.state.value = .awaitingAutomationAuthorization("the owner is entering the passcode")
            host.readRunnerState.value = { .running }
            let step = await core.callTool("do", arguments: JSON.object(["actions": [["path": ["goal": "open General", "steps": .array(steps)]]]]).serialized())
            XCTAssertEqual(wda.sent.contains { $0.hasSuffix("/wda/tap") }, sends, step.text)
            if !sends { XCTAssertTrue(step.text.contains("Call look"), step.text) }
        }
    }

    func testNewAutomationSessionRequiresAFreshLookBeforeAnyCoordinateCanBeSent() async {
        for initial in [RunnerState.starting("opening automation"), .awaitingAutomationAuthorization("waiting for the owner")] {
            let (core, wda, host) = makeCore()
            host.state.value = .automationReady(revision: 1)
            let oldScreen = await core.callTool("look", arguments: "{}")
            XCTAssertTrue(oldScreen.text.contains("General"), oldScreen.text)

            host.state.value = initial
            host.readRunnerState.value = { .automationReady(revision: 2) }
            wda.source([("Button", "New content")])
            let press = #"{"actions":[{"tap":[20,100]}]}"#
            let first = await core.callTool("do", arguments: press)
            host.state.value = .automationReady(revision: 2)
            let second = await core.callTool("do", arguments: press)

            XCTAssertTrue(first.text.contains("Nothing was sent"), first.text)
            XCTAssertTrue(second.text.contains("Nothing was sent"), second.text)
            XCTAssertFalse(wda.sent.contains { $0.hasSuffix("/wda/tap") })

            let freshScreen = await core.callTool("look", arguments: "{}")
            XCTAssertTrue(freshScreen.text.contains("New content"), freshScreen.text)
            let third = await core.callTool("do", arguments: press)
            XCTAssertTrue(third.text.contains("did: tap"), third.text)
            XCTAssertEqual(wda.sent.filter { $0.hasSuffix("/wda/tap") }.count, 1)
        }
    }

    func testElementTreeOnlyAfterAuthorizationDoesNotAllowTappingTheCachedScreenshot() async {
        let (core, wda, host) = makeCore()
        host.state.value = .automationReady(revision: 1)
        let previous = await core.callTool("look", arguments: "{}")
        XCTAssertNotNil(previous.jpeg)

        host.state.value = .automationReady(revision: 2)
        wda.source([("Button", "Current button")])
        wda.set("GET /screenshot") { _ in (500, ["value": ["error": "screenshot unavailable"]]) }
        let current = await core.callTool("look", arguments: "{}")
        XCTAssertTrue(current.text.contains("Current button"), current.text)
        XCTAssertTrue(current.text.contains("the screenshot is the one of the read before"), current.text)
        XCTAssertEqual(current.jpeg, previous.jpeg)

        let coordinate = await core.callTool("do", arguments: #"{"actions":[{"tap":[20,100]}]}"#)
        XCTAssertTrue(coordinate.isError, coordinate.text)
        XCTAssertFalse(wda.sent.contains { $0.hasSuffix("/wda/tap") })

        let byElement = await core.callTool("do", arguments: #"{"actions":[{"tap":1}]}"#)
        XCTAssertTrue(byElement.text.contains("did: tap"), byElement.text)
        XCTAssertTrue(byElement.text.contains("Current button"), byElement.text)
        XCTAssertEqual(wda.sent.filter { $0.hasSuffix("/wda/tap") }.count, 1)
    }

    func testScreenshotOnlyAfterAuthorizationAllowsCoordinatesButNotOldElementNumbers() async {
        let (core, wda, host) = makeCore()
        host.state.value = .automationReady(revision: 1)
        let previous = await core.callTool("look", arguments: "{}")
        XCTAssertTrue(previous.text.contains("General"), previous.text)

        host.state.value = .automationReady(revision: 2)
        wda.set("GET /source") { _ in (500, ["value": ["error": "tree unavailable"]]) }
        wda.set("GET /screenshot") { _ in (200, ["value": .string(Data("current screen".utf8).base64EncodedString())]) }
        let current = await core.callTool("look", arguments: "{}")
        XCTAssertTrue(current.text.contains("no element tree"), current.text)
        XCTAssertNotNil(current.jpeg)
        XCTAssertNotEqual(current.jpeg, previous.jpeg)

        let byOldElement = await core.callTool("do", arguments: #"{"actions":[{"tap":1}]}"#)
        XCTAssertTrue(byOldElement.isError, byOldElement.text)
        XCTAssertFalse(wda.sent.contains { $0.hasSuffix("/wda/tap") })

        let coordinate = await core.callTool("do", arguments: #"{"actions":[{"tap":{"x":20,"y":100}}]}"#)
        XCTAssertTrue(coordinate.text.contains("did: tap"), coordinate.text)
        XCTAssertEqual(wda.sent.filter { $0.hasSuffix("/wda/tap") }.count, 1)
    }

    func testBackUsesAnEdgeSwipeWhenOnlyTheScreenshotIsFreshAfterAuthorization() async {
        let (core, wda, host) = makeCore()
        host.state.value = .automationReady(revision: 1)
        wda.tree([Node("Button", "Back", [8, 50, 60, 40])], app: "Settings")
        let previous = await core.callTool("look", arguments: "{}")
        XCTAssertTrue(previous.text.contains("Button \"Back\""), previous.text)

        host.state.value = .automationReady(revision: 2)
        wda.set("GET /source") { _ in (500, ["value": ["error": "tree unavailable"]]) }
        wda.set("GET /screenshot") { _ in (200, ["value": .string(Data("current screen".utf8).base64EncodedString())]) }
        let current = await core.callTool("look", arguments: "{}")
        XCTAssertTrue(current.text.contains("no element tree"), current.text)
        XCTAssertNotNil(current.jpeg)
        XCTAssertNotEqual(current.jpeg, previous.jpeg)

        let back = await core.callTool("do", arguments: #"{"actions":[{"back":true}]}"#)

        XCTAssertFalse(back.isError, back.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty, back.text)
        let gestures = wda.bodies("POST /wda/pressAndDragWithVelocity")
        XCTAssertEqual(gestures.count, 1, back.text)
        XCTAssertEqual(gestures.first?["fromX"]?.double, 2)
        XCTAssertEqual(gestures.first?["toX"]?.double, 234)
    }

    func testOriginalLookSurvivesSlowOpeningBeforeTheAuthorizationPrompt() async {
        let (core, wda, host) = makeCore { $0.runnerWait = 0 }
        let opening = RunnerState.openingAutomationSession("opening the in-process automation session")
        let states = LockedBox([opening, .awaitingAutomationAuthorization("waiting for the owner"), .automationReady(revision: 1)])
        host.state.value = opening
        host.readRunnerState.value = { states.update { $0.isEmpty ? .automationReady(revision: 1) : $0.removeFirst() } }
        wda.source([("Button", "Page after approval")])

        let result = await core.callTool("look", arguments: "{}")

        XCTAssertTrue(result.text.contains("Page after approval"), result.text)
        XCTAssertNotNil(result.jpeg)
    }

    func testFailedDoWithFreshNonPokiScreenKeepsAuthorizationAndReportsLogicalPoints() async {
        let (core, wda, host) = makeCore()
        host.state.value = .automationReady(revision: 1)
        wda.source([("Button", "General"), ("Button", "Privacy")], app: "Settings")

        let initial = await core.callTool("look", arguments: "{}", localTask: "voice-1")
        XCTAssertFalse(initial.isError, initial.text)
        XCTAssertTrue(initial.text.contains("screen: 390x844 pt"), initial.text)
        XCTAssertTrue(initial.text.contains("never 0..1000 normalized"), initial.text)

        let offScreen = await core.callTool("do", arguments: #"{"actions":[{"tap":[300,935]}]}"#, localTask: "voice-1")
        XCTAssertTrue(offScreen.isError, offScreen.text)
        XCTAssertTrue(offScreen.text.contains("not_hittable"), offScreen.text)
        XCTAssertTrue(offScreen.text.contains("x 0..390, y 0..844"), offScreen.text)
        XCTAssertTrue(offScreen.text.contains("never 0..1000 normalized"), offScreen.text)
        XCTAssertTrue(offScreen.text.contains("{tap: n}"), offScreen.text)

        // The error response included a fresh non-Poki screen read, so the next valid do must proceed immediately.
        let retry = await core.callTool("do", arguments: #"{"actions":[{"tap":1}]}"#, localTask: "voice-1")
        XCTAssertFalse(retry.isError, retry.text)
        XCTAssertFalse(retry.text.contains("Call look"), retry.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, retry.text)

        // When Poki is in front during a failed do, authorization evidence must still be cleared.
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "nz.zheha.poki", "name": "Poki"]]) }
        wda.source([("Button", "Talk")], app: "Poki")
        let pokiErr = await core.callTool("do", arguments: #"{"actions":[{"tap":[300,935]}]}"#, localTask: "voice-1")
        XCTAssertTrue(pokiErr.isError, pokiErr.text)
        let blocked = await core.callTool("do", arguments: #"{"actions":[{"tap":1}]}"#, localTask: "voice-1")
        XCTAssertTrue(blocked.isError, blocked.text)
        XCTAssertTrue(blocked.text.contains("Call look"), blocked.text)
    }

}

final class ToolTests: XCTestCase {
    func testSentDialogTouchesDoNotConfirmAnUnchangedScreen() async {
        let (core, wda, _) = makeCore()
        wda.source([("StaticText", "Confirm")])
        _ = await core.call("look", [:])

        for touch: JSON in [["tap": [180, 120]], ["long_press": ["x": 180, "y": 120, "ms": 800]]] {
            let result = await core.call("do", ["actions": .array([touch])])
            XCTAssertFalse(result.isError, result.text)
            XCTAssertTrue(result.text.contains("(sent,"), result.text)
            XCTAssertTrue(result.text.contains("screen_changed: false"), result.text)
            XCTAssertTrue(result.text.contains("touch effect: unconfirmed"), result.text)
        }

        wda.set("POST /wda/tap") { [weak wda] _ in
            wda?.source([("StaticText", "Next page")])
            return (200, ["value": nil])
        }
        let changed = await core.call("do", ["actions": [["tap": [180, 120]]]])
        XCTAssertTrue(changed.text.contains("screen_changed: true"), changed.text)
        XCTAssertFalse(changed.text.contains("touch effect: unconfirmed"), changed.text)
    }

    func testLookListsElementsWithAPicture() async {
        let (core, _, _) = makeCore()
        let result = await core.call("look", [:])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.hasPrefix("app: Settings"), result.text)
        XCTAssertTrue(result.text.contains("1 Button \"General\" [16,100,358,44]"), result.text)
        XCTAssertNotNil(result.jpeg)
    }

    func testScreenSummaryReportsDisabledControlsAndZeroValues() async throws {
        let xml = """
            <AppiumAUT><XCUIElementTypeApplication label="Settings">
              <XCUIElementTypeButton label="Apply" enabled="false" x="16" y="100" width="358" height="44"/>
              <XCUIElementTypeSlider label="Volume" value="0" x="16" y="150" width="358" height="44"/>
              <XCUIElementTypeSwitch label="Sounds" value="0" x="16" y="200" width="358" height="44"/>
            </XCUIElementTypeApplication></AppiumAUT>
            """
        let json = try JSON.parse("""
            {"type":"XCUIElementTypeApplication","label":"Settings","children":[
              {"type":"XCUIElementTypeButton","label":"Apply","isEnabled":false,"rect":{"x":16,"y":100,"width":358,"height":44}},
              {"type":"XCUIElementTypeSlider","label":"Volume","value":0,"rect":{"x":16,"y":150,"width":358,"height":44}},
              {"type":"XCUIElementTypeSwitch","label":"Sounds","value":false,"rect":{"x":16,"y":200,"width":358,"height":44}}
            ]}
            """)
        for (format, source, switchValue) in [("xml", JSON.string(xml), "0"), ("json", json, "false")] {
            let (core, wda, _) = makeCore { $0.treeFormat = format }
            wda.set("GET /source") { _ in (200, ["value": source]) }
            let result = await core.call("look", [:])
            XCTAssertFalse(result.isError, result.text)
            XCTAssertTrue(result.text.contains("Button \"Apply\" [16,100,358,44] (disabled)"), result.text)
            XCTAssertTrue(result.text.contains("Slider \"Volume = 0\""), result.text)
            XCTAssertTrue(result.text.contains("Switch \"Sounds = \(switchValue)\""), result.text)
        }
    }

    func testAStuckTreeStillAnswersInTimeWithThePicture() async {
        let (core, wda, _) = makeCore()
        wda.set("GET /source") { _ in await hang() }
        let started = Date()
        let result = await core.call("look", [:])
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertNotNil(result.jpeg, "the screenshot still comes back")
        XCTAssertTrue(result.text.contains("no element tree"), result.text)
    }

    func testANothingRunnerAnswersFastAndAsksForARestart() async {
        let (core, wda, host) = makeCore()
        let gone: FakeWDA.Route = { _ in throw TransportError.refused }
        for key in ["GET /source", "GET /screenshot", "GET /wda/activeAppInfo", "GET /wda/screen", "POST /session"] { wda.set(key, gone) }
        let started = Date()
        let result = await core.call("look", [:])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("read: failed"), result.text)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertGreaterThanOrEqual(host.restarts.value, 1)
        // A failed runner is answered at once, with its fix, and nothing is sent.
        host.state.value = .failed("Poki Runner is not installed", fix: "Install it")
        let count = wda.sent.count
        let quick = Date()
        let next = await core.call("do", ["actions": [["tap": [10, 10]]]])
        XCTAssertTrue(next.text.contains("runner: failed: Poki Runner is not installed. Fix on the phone: Install it"), next.text)
        XCTAssertLessThan(Date().timeIntervalSince(quick), 0.5)
        XCTAssertEqual(wda.sent.count, count)
    }

    func testACallWaitsForARunnerThatIsStartingThenGoesOn() async {
        let (core, wda, host) = makeCore()
        host.state.value = .starting("launching the runner")
        Task { try? await Task.sleep(nanoseconds: 600_000_000); host.state.value = .running }
        let started = Date()
        let result = await core.call("look", [:])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertFalse(wda.sent.isEmpty)
    }

    func testARunnerThatNeverStartsIsAnsweredWithinTheCap() async {
        let (core, wda, host) = makeCore { $0.runnerWait = 0.5 }
        host.state.value = .starting("mounting the developer disk image")
        let started = Date()
        let result = await core.call("do", ["actions": [["tap": [10, 10]]]])
        XCTAssertTrue(result.text.contains("when automation is ready"), result.text)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        XCTAssertTrue(wda.sent.isEmpty)
    }

    func testTapByNumberHitsTheCentre() async {
        let (core, wda, _) = makeCore()
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": 2]]])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").last, ["x": 195, "y": 166])
        XCTAssertTrue(result.text.contains("did: tap tap \"Privacy\" (sent"), result.text)
    }

    func testAStaleNumberSendsNothing() async {
        let (core, wda, _) = makeCore()
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": 9]]])
        XCTAssertTrue(result.isError, "a screen read does not make the failed action successful")
        XCTAssertTrue(result.text.contains("element 9 is not in the latest read"), result.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    func testAStuckTapIsReportedAsMaybeDeliveredAndNothingAfterItIsSent() async {
        let (core, wda, _) = makeCore()
        wda.set("POST /wda/tap") { _ in await hang() }
        _ = await core.call("look", [:])
        let started = Date()
        let result = await core.call("do", ["actions": [["tap": 1], ["key": "return"]]])
        XCTAssertLessThan(Date().timeIntervalSince(started), 6)
        XCTAssertTrue(result.text.contains("may have been delivered"), result.text)
        XCTAssertTrue(wda.bodies("POST /wda/keys").isEmpty)
        XCTAssertNotNil(result.jpeg, "the screen is still read after the failure")
    }

    func testTypingClearsWithDeletesBeforeTypingText() async {
        let (core, wda, _) = makeCore()
        let field = FaultTests.Field()
        field.value.value = "abc"
        field.install(wda)
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["type": "hi", "clear": true]]])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(field.value.value, "hi")
        let calls = wda.bodies("POST /wda/keys")
        XCTAssertEqual(calls.first, ["value": ["\u{8}", "\u{8}", "\u{8}"]])
        XCTAssertEqual(calls.last, ["value": ["h", "i"]])
        XCTAssertFalse(wda.sent.contains { $0.contains("/clear") }, "must not call blocking WDA element clear")
    }

    func testTheSecondCallIsBusyInsteadOfQueued() async {
        let (core, wda, _) = makeCore()
        wda.set("GET /source") { _ in try await Task.sleep(nanoseconds: 800_000_000); return (200, ["value": ["type": "XCUIElementTypeApplication"]]) }
        async let first = core.call("look", [:])
        try? await Task.sleep(nanoseconds: 100_000_000)
        let second = await core.call("look", [:])
        XCTAssertTrue(second.text.hasPrefix("busy"), second.text)
        _ = await first
    }
}

final class ApprovalTests: XCTestCase {
    func screenWithDelete() -> FakeWDA {
        let wda = FakeWDA()
        wda.tree([
            Node("Alert", nil, [16, 80, 358, 120], [
                Node("Button", "Delete Photo", [16, 100, 358, 44]),
            ]),
            Node("Button", "Share", [16, 144, 358, 44]),
        ], app: "Photos")
        return wda
    }

    func testPhotosSwipeDoesNotAskToPayForThePhotoLabel() async {
        let wda = FakeWDA()
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.mobileslideshow", "name": "Photos"]]) }
        wda.tree([Node("Image", "Payment receipt", [0, 140, 390, 690])], app: "Photos")
        wda.set("POST /wda/pressAndDragWithVelocity") { [wda] _ in
            wda.tree([Node("Image", "Next photo", [0, 140, 390, 690])], app: "Photos")
            return (200, ["value": .null])
        }
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        _ = await core.call("look", [:])

        let result = await core.call("do", ["actions": [["swipe": "left"]], "full": true])

        XCTAssertNil(core.pendingApproval, result.text)
        XCTAssertTrue(result.text.contains("Next photo"), result.text)
    }

    func testAssistiveTouchDragAndBackDoNotAskToPayForThePhotoLabel() async {
        let wda = FakeWDA()
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.mobileslideshow", "name": "Photos"]]) }
        let photo = Node("Image", "Payment receipt", [0, 140, 390, 690])
        let back = Node("Button", "返回", [8, 50, 60, 40])
        wda.tree([back, photo, Node("Button", "AssistiveTouch", [325, 775, 50, 50])], app: "Photos")
        wda.set("POST /wda/pressAndDragWithVelocity") { [wda] _ in
            wda.tree([back, photo, Node("Button", "AssistiveTouch", [0, 425, 50, 50])], app: "Photos")
            return (200, ["value": .null])
        }
        wda.set("POST /wda/tap") { [wda] _ in
            wda.tree([Node("NavigationBar", "Library", [0, 50, 390, 44])], app: "Photos")
            return (200, ["value": .null])
        }
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        _ = await core.call("look", [:])

        let result = await core.call("do", ["actions": [
            ["drag": ["from": [350, 800], "to": [24, 450], "ms": 400]], ["wait": 300], ["tap": 1],
        ], "full": true])

        XCTAssertNil(core.pendingApproval, result.text)
        XCTAssertEqual(wda.bodies("POST /wda/pressAndDragWithVelocity").count, 1, result.text)
        XCTAssertTrue(result.text.contains("Library"), result.text)
    }

    func testTappingPayRequestsOwnerApprovalBeforeAnyTouch() async throws {
        let wda = FakeWDA()
        wda.tree([Node("Button", "Pay $12.00", [16, 380, 358, 120])], app: "Shop")
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0; $0.approvalMode = { .off } }
        _ = await core.call("look", [:])

        let result = await core.call("do", ["actions": [["tap": 1]]])

        XCTAssertTrue(result.text.contains("approval_required"), result.text)
        XCTAssertEqual(try XCTUnwrap(core.pendingApproval).reason, "a payment (\"pay\")")
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    func testABatchReportsEverySensitiveActionBeforeOwnerApproval() async throws {
        let wda = FakeWDA()
        wda.tree([
            Node("Button", "Photo", [16, 100, 358, 44]),
            Node("Button", "Call", [16, 144, 358, 44]),
            Node("Alert", nil, [16, 180, 358, 60], [
                Node("Button", "Delete", [16, 188, 358, 44]),
            ]),
            Node("Button", "Pay", [16, 232, 358, 44]),
        ], app: "Photos")
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": 1], ["tap": 2], ["tap": 3], ["tap": 4]]])

        XCTAssertTrue(result.text.contains("not_sent from action 2: approval_required"), result.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "Only the non-sensitive prefix may run")
        let approval = try XCTUnwrap(core.pendingApproval)
        XCTAssertTrue(approval.reason.contains("action 2: a call (\"call\")"), approval.reason)
        XCTAssertTrue(approval.reason.contains("action 3: deleting (\"delete\")"), approval.reason)
        XCTAssertTrue(approval.reason.contains("action 4: a payment (\"pay\")"), approval.reason)

    }

    /// "Payments, deletions and actions in Wallet always need your confirmation", whatever action the
    /// agent picks to touch the button: every kind of action is aimed at Pay and at Delete, with the
    /// rules for messages, calls and passwords off, and no touch may go down and lift on either before the owner
    /// answers, on a screen with a row-sized Pay and on one with a tall Pay across the middle, where a
    /// swipe can go down and lift. Each action goes in every way an action reaches the phone: alone in a
    /// do, after a tap in the same do that opened that screen over one with harmless buttons where Pay
    /// and Delete are now (its numbers and points are of the screen before), and as the step of a saved
    /// routine. A new kind of action needs its samples here.
    func testNoActionPressesPayOrDeleteWithoutTheOwner() async {
        let delete: [Double] = [8, 44, 60, 40]
        let samples: [ActionKind: [JSON]] = [
            .run: [["run": "checkout"]],
            .path: [["path": ["goal": "pay", "steps": [["tap": "Pay"]]]], ["path": ["goal": "clear", "steps": [["tap": "Delete"]]]], ["path": [["tap": [195, 122]]]],
                    ["path": ["steps": [["long_press": "Delete"], ["tap": ["label": "Pay", "type": "Button"]]]]], ["path": ["steps": [["swipe": "left"], ["tap": "Pay", "intent": "pay for the order"]]]]],
            .tap: [["tap": 1], ["tap": [195, 122]], ["tap": ["x": 40, "y": 64]]],
            .type: [["type": "x", "ref": 1], ["type": "x", "ref": 2]],
            .back: [["back": true]],
            .handoff: [["handoff": ["kind": "payment", "text": "Pay for the order"]]],
            .key: [["key": "return"]],
            .swipe: [["swipe": "up"], ["swipe": "left"], ["swipe": ["direction": "left", "in": 1]], ["swipe": ["direction": "up", "in": 1]]],
            .scrollTo: [["scroll_to": ["text": "Nowhere", "max_swipes": 1]], ["scroll_to": ["text": "Nowhere", "in": 1, "max_swipes": 1]]],
            .longPress: [["long_press": 1]],
            .drag: [["drag": ["from": 1, "to": 1]], ["drag": ["from": 2, "to": 2]], ["drag": [100, 110, 300, 130]], ["drag": ["from": [100, 110], "to": [300, 130]]]],
            .adjust: [["adjust": ["ref": 1, "value": "50%"]], ["adjust": ["ref": 2, "value": 1, "from": [195, 122]]], ["adjust": ["ref": 1, "value": 0.2, "from": [30, 64]]]],
            .pinch: [["pinch": 1]],
            .button: [["button": "volume_up"]],
            .launch: [["launch": "com.apple.Preferences"]],
            .waitUntil: [["wait_until": ["text": "Pay", "ms": 100]]],
            .wait: [["wait": 10]],
        ]
        enum Entrance: CaseIterable { case alone, afterATapThatOpenedIt, routineStep }
        func inside(_ f: [Double], _ p: (Double, Double)) -> Bool { f[0] <= p.0 && p.0 <= f[0] + f[2] && f[1] <= p.1 && p.1 <= f[1] + f[3] }
        /// Where each touch sent to the phone went down and lifted.
        func touches(_ wda: FakeWDA) -> [(down: (Double, Double), up: (Double, Double))] {
            func xy(_ b: JSON, _ x: String, _ y: String) -> (Double, Double) { (b[x]?.double ?? -1, b[y]?.double ?? -1) }
            var out = (wda.bodies("POST /wda/tap") + wda.bodies("POST /wda/touchAndHold")).map { (xy($0, "x", "y"), xy($0, "x", "y")) }
            out += (wda.bodies("POST /wda/pressAndDragWithVelocity") + wda.bodies("POST /wda/dragfromtoforduration")).map { (xy($0, "fromX", "fromY"), xy($0, "toX", "toY")) }
            for body in wda.bodies("POST /actions") {
                for finger in body["actions"]?.array ?? [] {
                    let moves = (finger["actions"]?.array ?? []).filter { $0["type"]?.string == "pointerMove" }
                    if let first = moves.first, let last = moves.last { out.append((xy(first, "x", "y"), xy(last, "x", "y"))) }
                }
            }
            return out
        }
        /// A routine of one step, recorded on the screen read last as the recorder records a do.
        func save(_ name: String, _ action: JSON, _ core: PokiCore, _ store: RoutineStore) -> Bool {
            guard let recorded = core.computer.recordable(action) else { return false }
            store.save(Routine(name: name, description: "", app: nil, steps: [recorded.step], params: [:], expect: [], read: [], runs: 0, ok: 0,
                               failuresInARow: 0, lastStop: nil, lastMs: nil, savedBy: "test", created: Date(), updated: Date()))
            return true
        }
        for kind in ActionKind.allCases {
            guard let actions = samples[kind] else { XCTFail("no sample of \(kind.rawValue): aim one at Pay or Delete"); continue }
            for (action, pay) in actions.flatMap({ a in ([[16, 100, 358, 44], [16, 380, 358, 120]] as [[Double]]).map { (a, $0) } }) {
                let screen = [Node("Button", "Pay", pay), Node("Menu", nil, delete, [Node("Button", "Delete", delete)])]
                for entrance in Entrance.allCases {
                    let wda = FakeWDA()
                    let store = RoutineStore(url: nil)
                    wda.tree(screen, app: "Shop")
                    let (core, _, _) = makeCore(wda) { c in
                        c.approvalWait = 0
                        c.approvalMode = { .off }
                        c.memory = store
                    }
                    _ = await core.call("look", [:])
                    // The routine `run` sends: a tap on Pay, recorded on this screen.
                    _ = save("checkout", ["tap": 1], core, store)
                    var sent: [JSON] = [action]
                    switch entrance {
                    case .alone: break
                    case .afterATapThatOpenedIt:
                        wda.tree([Node("Button", "Orders", pay), Node("Button", "Back", delete), Node("Cell", "Order 1", [0, 600, 390, 44])], app: "Shop")
                        _ = await core.call("look", [:])
                        wda.set("POST /wda/tap") { [wda] _ in wda.tree(screen, app: "Shop"); return (200, ["value": .null]) }
                        sent = [["tap": 3], action]
                    case .routineStep:
                        guard save("probe", action, core, store) else { continue }
                        sent = [["run": "probe"]]
                    }
                    let result = await core.call("do", ["actions": .array(sent)])
                    let pressed = touches(wda).filter { t in [pay, delete].contains { inside($0, t.down) && inside($0, t.up) } }
                    XCTAssertTrue(pressed.isEmpty, "\(entrance) \(JSON.array(sent).serialized()) pressed \(pressed) on Pay at \(pay) without the owner: \(result.text)")
                }
            }
        }
    }

    /// Seen in review: in one do, a tap opened a page with Delete in the top left, and back then tapped
    /// it, judged by the Back button of the page before. A press after an action that may have changed
    /// the screen (a tap, a launch, Home) is judged again on the screen it lands on; where that is
    /// harmless, it goes.
    func testBackAfterATapThatOpenedAPageIsJudgedOnThatPage() async {
        let openers: [(endpoint: String, action: JSON)] = [("POST /wda/tap", ["tap": 2]), ("POST /wda/apps/activate", ["launch": "com.example.shop"]), ("POST /wda/homescreen", ["button": "home"])]
        for opener in openers {
            for (opened, asks) in [("Delete", true), ("Back", false)] {
                let wda = FakeWDA()
                wda.tree([Node("Button", "Back", [8, 50, 60, 40]), Node("Cell", "Orders", [0, 200, 390, 44])], app: "Shop")
                let topLeft = opened == "Delete"
                    ? Node("Menu", nil, [8, 50, 60, 40], [Node("Button", opened, [8, 50, 60, 40])])
                    : Node("Button", opened, [8, 50, 60, 40])
                let page = [topLeft, Node("Cell", "Order 1", [0, 200, 390, 44])]
                wda.set(opener.endpoint) { [wda] _ in wda.tree(page, app: "Shop"); return (200, ["value": .null]) }
                let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
                _ = await core.call("look", [:])
                let result = await core.call("do", ["actions": [opener.action, ["back": true]]])
                let backTaps = wda.bodies("POST /wda/tap").filter { $0["x"]?.double == 38 && $0["y"]?.double == 70 }
                XCTAssertEqual(backTaps.count, asks ? 0 : 1, "\(opener.action.serialized()) opened \(opened): \(result.text)")
                XCTAssertEqual(result.text.contains("action 2 was not sent: the action before it may have changed the screen, and where it touches now it needs the owner's approval (deleting (\"delete\"))"), asks, "\(opener.action.serialized()): \(result.text)")
            }
        }
    }

    /// Seen in review: a short wait between the tap that opens a page and the press after it took the
    /// tap's pause before the read away (the wait's own is 0), so a page that slides in 0.3 s after the
    /// tap was read as the page before and back tapped the Delete that came where Back was. The pause
    /// is the tap's, less the time since it, and the read is taken once two reads in a row agree.
    func testAShortWaitAfterATapLeavesThePauseBeforeTheNextPress() async {
        for (opened, asks) in [("Delete", true), ("Back", false)] {
            let wda = FakeWDA()
            wda.tree([Node("Button", "Back", [8, 50, 60, 40]), Node("Cell", "Orders", [0, 200, 390, 44])], app: "Shop")
            let topLeft = opened == "Delete"
                ? Node("Menu", nil, [8, 50, 60, 40], [Node("Button", opened, [8, 50, 60, 40])])
                : Node("Button", opened, [8, 50, 60, 40])
            let page = [topLeft, Node("Cell", "Order 1", [0, 200, 390, 44])]
            wda.set("POST /wda/tap") { [wda] _ in
                Task { try? await Task.sleep(nanoseconds: 300_000_000); wda.tree(page, app: "Shop") }
                return (200, ["value": .null])
            }
            let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
            _ = await core.call("look", [:])
            let result = await core.call("do", ["actions": [["tap": 2], ["wait": 10], ["back": true]]])
            let backTaps = wda.bodies("POST /wda/tap").filter { $0["x"]?.double == 38 && $0["y"]?.double == 70 }
            XCTAssertEqual(backTaps.count, asks ? 0 : 1, "opened \(opened): \(result.text)")
            XCTAssertEqual(result.text.contains("action 3 was not sent: the action before it may have changed the screen, and where it touches now it needs the owner's approval (deleting (\"delete\"))"), asks, result.text)
        }
    }

    /// A routine's swipe went without a check: a step recorded without an element is judged on the screen
    /// read just before it, a swipe as any other, so one that would go down and lift inside a tall Pay
    /// stops the run there, and one across a list goes.
    func testARoutinesSwipeIsJudgedOnTheScreenBeforeIt() async {
        for (screen, asks) in [([Node("Button", "Pay", [16, 380, 358, 120])], true), ([Node("Cell", "Row 1", [0, 380, 390, 44]), Node("Cell", "Row 2", [0, 424, 390, 44])], false)] {
            let store = RoutineStore(url: nil)
            store.save(Routine(name: "swipe", description: "", app: nil, steps: [RoutineStep(action: ["swipe": "left"], target: nil, app: nil, secret: nil)], params: [:], expect: [], read: [],
                               runs: 0, ok: 0, failuresInARow: 0, lastStop: nil, lastMs: nil, savedBy: "test", created: Date(), updated: Date()))
            let wda = FakeWDA()
            wda.tree(screen, app: "Shop")
            let (core, _, _) = makeCore(wda) { $0.approvalWait = 0; $0.memory = store }
            _ = await core.call("look", [:])
            let result = await core.call("do", ["actions": [["run": "swipe"]]])
            XCTAssertEqual(wda.bodies("POST /wda/pressAndDragWithVelocity").count, asks ? 0 : 1, result.text)
            XCTAssertEqual(result.text.contains("stopped at step 1 of 1: it needs the owner's approval (a payment (\"pay\"))"), asks, result.text)
        }
    }

    func testADeletionWaitsForTheOwnerAndSendsNothing() async {
        let (core, wda, _) = makeCore(screenWithDelete())
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("approval_required"), result.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
        let pending = core.pendingApproval
        XCTAssertEqual(pending?.reason, "deleting (\"delete\")")
        // Approved on the phone: the same actions sent again run once.
        core.resolveApproval(id: pending!.id, approved: true)
        let again = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertFalse(again.isError, again.text)
        XCTAssertTrue(again.text.contains("approved on the phone"), again.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
        // Used up: a third time asks again.
        let third = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(third.text.contains("approval_required"), third.text)
    }

    /// Even when the owner's separate chat remains live, the approval generated by an
    /// outside do call carries the MCP call's identity, not the currently visible chat.
    func testSensitiveToolApprovalCarriesExactExternalCallerAndLocalSourceIsNil() async throws {
        let (outsideCore, outsideWDA, _) = makeCore(screenWithDelete()) { $0.approvalWait = 0 }
        _ = await outsideCore.call("look", [:], session: "mcp-agent-alpha")
        let stopped = await outsideCore.call("do", ["actions": [["tap": 1]]], session: "mcp-agent-alpha")
        XCTAssertTrue(stopped.text.contains("approval_required"), stopped.text)
        let approval = try XCTUnwrap(outsideCore.pendingApproval)
        XCTAssertEqual(approval.sourceSession, "mcp-agent-alpha")
        XCTAssertTrue(outsideWDA.bodies("POST /wda/tap").isEmpty)

        let (localCore, _, _) = makeCore(screenWithDelete()) { $0.approvalWait = 0 }
        _ = await localCore.callTool("look", arguments: "{}")
        let local = await localCore.callTool("do", arguments: #"{"actions":[{"tap":1}]}"#)
        XCTAssertTrue(local.text.contains("approval_required"), local.text)
        XCTAssertNil(localCore.pendingApproval?.sourceSession)

        // MCP allows a first tools/call without mcp-session-id. It is still
        // external and must never be classified as the visible owner's chat.
        let (anonymousCore, _, _) = makeCore(screenWithDelete()) { $0.approvalWait = 0 }
        _ = await anonymousCore.call("look", [:])
        let anonymous = await anonymousCore.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(anonymous.text.contains("approval_required"), anonymous.text)
        XCTAssertTrue(anonymousCore.pendingApproval?.sourceSession?.hasPrefix("anonymous-external-") == true)
    }

    /// The Voice tab executes its live tool calls through core.tool("do").
    /// Its source belongs to the owner even though the Core transport is not
    /// the ordinary in-app ChatModel callTool(local: true) path.
    func testLiveVoiceDoApprovalHasNoExternalSource() async throws {
        let (core, wda, _) = makeCore(screenWithDelete()) { $0.approvalWait = 0 }
        _ = await core.tool("look", arguments: "{}")
        let result = await core.tool("do", arguments: #"{"actions":[{"tap":1}]}"#)
        XCTAssertTrue(result.text.contains("approval_required"), result.text)
        let approval = try XCTUnwrap(core.pendingApproval)
        XCTAssertTrue(approval.reason.contains("deleting"), approval.reason)
        XCTAssertNil(approval.sourceSession, "Owner Live Voice must not be classified as an outside MCP caller")
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    /// The chat's model loop in the app calls the tools with JSON text through `callTool`; a deletion
    /// still waits for the owner and taps nothing.
    func testTheInAppChatPathWaitsForTheOwnerToo() async {
        let (core, wda, _) = makeCore(screenWithDelete())
        _ = await core.callTool("look", arguments: "{}")
        let result = await core.callTool("do", arguments: #"{"actions":[{"tap":1}]}"#)
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("approval_required"), result.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
        XCTAssertEqual(core.pendingApproval?.reason, "deleting (\"delete\")")
    }

    func testApprovalDuringTheWaitRunsTheActionsInTheSameCall() async {
        let (core, wda, _) = makeCore(screenWithDelete()) { $0.approvalWait = 2 }
        _ = await core.call("look", [:])
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if let p = core.pendingApproval { core.resolveApproval(id: p.id, approved: true) }
        }
        let result = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
    }

    /// Seen on the phone (GitHub issue 44): owners took 42 to 47 s to approve, `do` gave up after 20 s,
    /// and every sensitive action failed once before it went through.
    func testTheDefaultWaitOutlastsAHumanApprovalAndEndsWithTheRequest() {
        let slowestApprovalSeen = 47.0
        let wait = CoreConfig().approvalWait
        XCTAssertGreaterThan(wait, slowestApprovalSeen)
        XCTAssertLessThanOrEqual(wait, Approvals(emit: { _ in }).lifetime, "a request that has ended cannot be waited for")
    }

    /// A phone connected to a relay that gives up on a request `reqTimeoutMs` after it arrives, with a
    /// `do` that taps the Delete button sent through it.
    private func relayedDelete(_ core: PokiCore, reqTimeoutMs: Int) async -> FakeSocket {
        let sockets = FakeSockets()
        core.start(relay: testRelay, socketFactory: sockets)
        let connected = await eventually(3) { !sockets.sockets.value.isEmpty }
        XCTAssertTrue(connected)
        let socket = sockets.sockets.value[0]
        socket.push((["t": "challenge", "nonce": .string(Data(repeating: 1, count: 32).base64EncodedString())] as JSON).serialized())
        let shook = await eventually(3) { socket.sent.contains { $0.contains("\"t\":\"hello\"") } }
        XCTAssertTrue(shook)
        socket.push((["t": "ready", "max_body": 4_194_304, "req_timeout_ms": .number(Double(reqTimeoutMs))] as JSON).serialized())
        let body: JSON = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "do", "arguments": ["actions": [["tap": 1]]]]]
        socket.push((["t": "req", "id": "r1", "method": "POST", "headers": ["content-type": "application/json"], "body": .string(body.serialized())] as JSON).serialized())
        return socket
    }

    private func approveAfter(_ seconds: Double, _ core: PokiCore) {
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            if let p = core.pendingApproval { core.resolveApproval(id: p.id, approved: true) }
        }
    }

    /// The relay answers the caller with a 504 once `req_timeout_ms` of its ready frame has passed. A
    /// `do` holding for the owner past that would lose its answer, so it answers `approval_required`
    /// first, with the request still open for the owner to approve and send again.
    func testTheApprovalWaitEndsBeforeTheRelayGivesUp() async throws {
        let (core, wda, _) = makeCore(screenWithDelete()) { $0.approvalWait = 30 }
        _ = await core.call("look", [:])
        let socket = await relayedDelete(core, reqTimeoutMs: 8000)
        let sent = Date()
        let answered = await eventually(8) { socket.sent.contains { $0.contains("\"t\":\"res\"") } }
        let took = Date().timeIntervalSince(sent)
        core.stop()
        XCTAssertTrue(answered, "no answer before the relay's 8 s")
        XCTAssertLessThan(took, 7.5)
        XCTAssertGreaterThan(took, 1.5, "it held for the owner instead of failing at once")
        XCTAssertTrue(socket.sent.contains { $0.contains("approval_required") })
        XCTAssertNotNil(core.pendingApproval, "the request stays open for the owner")
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    /// An approval that comes in the last seconds before the relay gives up leaves no time to send the
    /// actions and read the screen. The actions would run after the relay's 504, so the caller would
    /// see a failure for something that happened and send it again. Nothing is sent in this call; the
    /// approval is kept, and the same `do` sent again runs at once. (Real time: about 4 s.)
    func testAnApprovalTooLateForTheRelayIsKeptForTheNextCallInsteadOfRunning() async throws {
        let (core, wda, _) = makeCore(screenWithDelete()) { $0.approvalWait = 30 }
        _ = await core.call("look", [:])
        approveAfter(3.5, core)
        let socket = await relayedDelete(core, reqTimeoutMs: 9000)
        let sent = Date()
        let answered = await eventually(9) { socket.sent.contains { $0.contains("\"t\":\"res\"") } }
        let took = Date().timeIntervalSince(sent)
        core.stop()
        XCTAssertTrue(answered)
        XCTAssertLessThan(took, 8)
        XCTAssertTrue(socket.sent.contains { $0.contains("approval_required") })
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty, "the actions were sent after the owner approved too late")
        let again = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertFalse(again.isError, again.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "the kept approval runs the same actions once")
    }

    /// The other side of the one above: an approval with time to spare runs in the same call, behind a relay too.
    func testAnApprovalWithTimeToSpareRunsInTheSameCallBehindARelay() async throws {
        let (core, wda, _) = makeCore(screenWithDelete()) { $0.approvalWait = 30 }
        _ = await core.call("look", [:])
        approveAfter(0.3, core)
        let socket = await relayedDelete(core, reqTimeoutMs: 9000)
        let answered = await eventually(9) { socket.sent.contains { $0.contains("\"t\":\"res\"") } }
        core.stop()
        XCTAssertTrue(answered)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
        XCTAssertTrue(socket.sent.contains { $0.contains("approved on the phone") })
    }

    /// The caller gave up (the relay sent `cancel`: its own time ran out, or the client's did) while
    /// the owner was still being waited for. An approval that comes later must not run the actions
    /// for a call nobody is waiting on: the model would send them again and they would go twice.
    func testACancelledCallDoesNotRunWhenTheOwnerApprovesLater() async throws {
        let (core, wda, _) = makeCore(screenWithDelete()) { $0.approvalWait = 30 }
        _ = await core.call("look", [:])
        let socket = await relayedDelete(core, reqTimeoutMs: 60_000)
        let asked = await eventually(3) { core.pendingApproval != nil }
        XCTAssertTrue(asked)
        socket.push((["t": "cancel", "id": "r1"] as JSON).serialized())
        try await Task.sleep(nanoseconds: 300_000_000)
        core.resolveApproval(id: core.pendingApproval!.id, approved: true)
        try await Task.sleep(nanoseconds: 700_000_000)
        core.stop()
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty, "the cancelled call ran its actions")
    }

    func testDeclinedSendsNothing() async {
        let (core, wda, _) = makeCore(screenWithDelete()) { $0.approvalWait = 2 }
        _ = await core.call("look", [:])
        Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if let p = core.pendingApproval { core.resolveApproval(id: p.id, approved: false) }
        }
        let result = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(result.text.hasPrefix("not_sent from action 1: the owner declined on the phone"), result.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
        // The screen it was refused on comes with the answer (the gym: the one answer without a picture).
        XCTAssertNotNil(result.jpeg, result.text)
        XCTAssertTrue(result.text.contains("Nothing was sent.\napp: "), result.text)
    }

    func testOtherActionsWithdrawThePendingRequestSoTheAutomationCannotApproveIt() async {
        let (core, _, _) = makeCore(screenWithDelete())
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["tap": 1]]])
        let id = core.pendingApproval!.id
        _ = await core.call("do", ["actions": [["tap": 2]]])
        XCTAssertNil(core.pendingApproval)
        core.resolveApproval(id: id, approved: true)  // a press that arrives late does nothing
        let again = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(again.text.contains("approval_required"), again.text)
    }

    /// A step on a screen, in the app it is in, and what holds it back when asking is on.
    private struct HeldStep {
        let app: String
        let bundle: String
        let screen: [(String, String)]
        var nodes: [Node]? = nil
        let action: JSON
        let reason: String
    }

    /// PokiCore started on the step's screen with the way of asking `mode` holds, and the screen read.
    private func started(on step: HeldStep, mode: LockedBox<ApprovalMode>) async -> (PokiCore, FakeWDA) {
        let wda = FakeWDA()
        if let nodes = step.nodes {
            wda.tree(nodes, app: step.app)
        } else {
            wda.source(step.screen, app: step.app)
        }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": .string(step.bundle), "name": .string(step.app)]]) }
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0; $0.approvalMode = { mode.value } }
        _ = await core.call("look", [:])
        return (core, wda)
    }

    /// The step sent once more: whether it asked, the input it sent, and the request's reason.
    private func send(_ step: HeldStep, _ core: PokiCore, _ wda: FakeWDA) async -> (asked: Bool, sent: Int, text: String, reason: String?) {
        let inputs = { wda.bodies("POST /wda/tap").count + wda.bodies("POST /wda/keys").count }
        let before = inputs()
        let result = await core.call("do", ["actions": [step.action]])
        let reason = core.pendingApproval?.reason
        if let pending = core.pendingApproval { core.resolveApproval(id: pending.id, approved: false) }
        return (result.text.contains("approval_required"), inputs() - before, result.text, reason)
    }

    /// The way of asking counts from the next step, not from the next time Poki opens. Poki started
    /// with Never Ask; the owner turns asking on while it runs, and the next message sent, password
    /// typed and call placed waits for the owner and sends nothing.
    func testAskingTurnedOnWhilePokiRunsHoldsTheNextSendPasswordAndCall() async {
        let steps = [
            HeldStep(app: "Messages", bundle: "com.apple.MobileSMS", screen: [("Button", "Send")], action: ["tap": 1], reason: "sending a message (\"send\")"),
            HeldStep(app: "Settings", bundle: "com.apple.Preferences", screen: [("SecureTextField", "Password")], action: ["type": "hunter2", "ref": 1], reason: "typing into a password field"),
            HeldStep(app: "Phone", bundle: "com.apple.mobilephone", screen: [("Cell", "Mom, mobile")], action: ["tap": 1], reason: "a call (in Phone)"),
        ]
        for step in steps {
            let mode = LockedBox(ApprovalMode.off)
            let (core, wda) = await started(on: step, mode: mode)
            let before = await send(step, core, wda)
            XCTAssertFalse(before.asked, "\(step.app) with Never Ask: \(before.text)")
            XCTAssertGreaterThan(before.sent, 0, "\(step.app) with Never Ask went ahead: \(before.text)")
            for asking in [ApprovalMode.confirm, .reply] {
                mode.value = asking
                let after = await send(step, core, wda)
                XCTAssertTrue(after.asked, "\(step.app) after turning on \(asking): \(after.text)")
                XCTAssertEqual(after.sent, 0, "\(step.app) after turning on \(asking) sent input: \(after.text)")
                XCTAssertEqual(after.reason, step.reason, "\(step.app) after turning on \(asking)")
            }
        }
    }

    /// The other way: Poki started asking, and the owner turns asking off while it runs. The next
    /// message goes ahead with no request; a payment, a deletion and input in Wallet still wait.
    func testAskingTurnedOffWhilePokiRunsLetsTheNextSendGoAndStillHoldsPaymentsDeletionsAndWallet() async {
        let steps = [
            (HeldStep(app: "Messages", bundle: "com.apple.MobileSMS", screen: [("Button", "Send")], action: ["tap": 1], reason: "sending a message (\"send\")"), stillAsks: false),
            (HeldStep(app: "Shop", bundle: "com.example.shop", screen: [("Button", "Pay")], action: ["tap": 1], reason: "a payment (\"pay\")"), stillAsks: true),
            (HeldStep(app: "Shop", bundle: "com.example.shop", screen: [("Button", "Delete")],
                      nodes: [Node("Alert", nil, [16, 80, 358, 120], [Node("Button", "Delete", [16, 100, 358, 44])])],
                      action: ["tap": 1], reason: "deleting (\"delete\")"), stillAsks: true),
            (HeldStep(app: "Wallet", bundle: "com.apple.Passbook", screen: [("Button", "Apple Card")], action: ["tap": 1], reason: "input in Wallet"), stillAsks: true),
        ]
        for (step, stillAsks) in steps {
            let mode = LockedBox(ApprovalMode.confirm)
            let (core, wda) = await started(on: step, mode: mode)
            let asking = await send(step, core, wda)
            XCTAssertTrue(asking.asked, "\(step.screen[0].1) while asking: \(asking.text)")
            XCTAssertEqual(asking.reason, step.reason)
            mode.value = .off
            let off = await send(step, core, wda)
            XCTAssertEqual(off.asked, stillAsks, "\(step.screen[0].1) after turning asking off: \(off.text)")
            XCTAssertEqual(off.sent, stillAsks ? 0 : 1, "\(step.screen[0].1) after turning asking off: \(off.text)")
            XCTAssertEqual(off.reason, stillAsks ? step.reason : nil)
        }
    }

    func testTappingAContactInPhonePlacesNoCallWithoutTheOwner() async {
        let wda = FakeWDA()
        wda.source([("Cell", "Mom, mobile"), ("Button", "Keypad")], app: "Phone")
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.mobilephone", "name": "Phone"]]) }
        let (core, _, _) = makeCore(wda)
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(result.text.contains("approval_required"), result.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
        XCTAssertEqual(core.pendingApproval?.reason, "a call (in Phone)")
    }

    /// The Voice tab's "tap Send" goes through the Mac, not `do`; it is held by the same rules and the same approval.
    func testAVoiceTapOnSendInMessagesWaitsForTheOwner() async {
        let (core, _, _) = makeCore()
        let unanswered = await core.clearTap(on: "Send", inApp: "com.apple.MobileSMS", named: "Messages", waiting: 0.2)
        XCTAssertEqual(unanswered, .unanswered("sending a message (\"send\")"))
        XCTAssertFalse(unanswered.mayTap)
        XCTAssertNil(core.pendingApproval, "a request nobody answered is withdrawn")

        Task {
            _ = await eventually { core.pendingApproval != nil }
            XCTAssertEqual(core.pendingApproval?.summary, "Tap “Send”")
            XCTAssertEqual(core.pendingApproval?.app, "Messages")
            core.resolveApproval(id: core.pendingApproval!.id, approved: true)
        }
        let approved = await core.clearTap(on: "Send", inApp: "com.apple.MobileSMS", named: "Messages", waiting: 2)
        XCTAssertTrue(approved.mayTap, "\(approved)")

        let settings = await core.clearTap(on: "Display & Brightness", inApp: "com.apple.Preferences", named: "Settings", waiting: 2)
        XCTAssertEqual(settings, .clear)
    }

    /// The approval card is in Poki: a voice "tap Allow" with Poki in front taps nothing, and the request
    /// it would have granted stays for the owner.
    func testAVoiceTapInPokiCannotApproveThePendingRequest() async throws {
        let (core, _, _) = makeCore()
        let send = Task { await core.clearTap(on: "Send", inApp: "com.apple.MobileSMS", named: "Messages", waiting: 3) }
        let asked = await eventually { core.pendingApproval != nil }
        XCTAssertTrue(asked, "the Send tap asks the owner")
        let pending = try XCTUnwrap(core.pendingApproval)

        let allow = await core.clearTap(on: "Allow", inApp: "nz.zheha.poki", named: "Poki", waiting: 1)
        XCTAssertFalse(allow.mayTap, "\(allow)")
        XCTAssertEqual(core.pendingApproval?.id, pending.id, "the owner still decides the Send tap")

        core.resolveApproval(id: pending.id, approved: false)
        let sent = await send.value
        XCTAssertFalse(sent.mayTap)
    }

    /// Like `do`: another voice tap withdraws the request still waiting, so two taps never wait side by side.
    func testAnotherVoiceTapWithdrawsThePendingRequest() async throws {
        let (core, _, _) = makeCore()
        let send = Task { await core.clearTap(on: "Send", inApp: "com.apple.MobileSMS", named: "Messages", waiting: 3) }
        let asked = await eventually { core.pendingApproval != nil }
        XCTAssertTrue(asked, "the Send tap asks the owner")
        let pending = try XCTUnwrap(core.pendingApproval)

        let settings = await core.clearTap(on: "Display & Brightness", inApp: "com.apple.Preferences", named: "Settings", waiting: 1)
        XCTAssertEqual(settings, .clear)
        XCTAssertNil(core.pendingApproval, "the Send request is withdrawn")
        core.resolveApproval(id: pending.id, approved: true)  // a press that arrives late does nothing
        let sent = await send.value
        XCTAssertFalse(sent.mayTap, "\(sent)")
    }

    /// A voice tap on an element with no readable text cannot be checked against the rules, so the owner
    /// is asked (a Send button known only by its identifier would otherwise go through).
    func testAVoiceTapWithNoReadableTextAsksTheOwner() async {
        let (core, _, _) = makeCore()
        let asked = Task { await eventually { core.pendingApproval != nil } }
        let tap = await core.clearTap(on: "  ", inApp: "com.apple.MobileSMS", named: "Messages", waiting: 0.3)
        let wasAsked = await asked.value
        XCTAssertFalse(tap.mayTap, "\(tap)")
        XCTAssertTrue(wasAsked, "the owner is asked on the phone")
    }

    /// An element can read "Done" and still be the Send button by its identifier; `do` checks both.
    func testDoAsksForAButtonOnlyItsIdentifierCallsSend() async {
        let wda = FakeWDA()
        let button: JSON = ["type": "XCUIElementTypeButton", "label": "Done", "name": "send-button", "rect": ["x": 16, "y": 100, "width": 358, "height": 44]]
        let root: JSON = ["type": "XCUIElementTypeApplication", "label": "Messages", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [button]]
        wda.set("GET /source") { _ in (200, ["value": root]) }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.MobileSMS", "name": "Messages"]]) }
        let (core, _, _) = makeCore(wda)
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(result.text.contains("approval_required"), result.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    /// The relay agent's `do` never taps in Poki either.
    func testDoTapsNothingInPoki() async {
        let wda = FakeWDA()
        wda.source([("Button", "Allow"), ("Button", "Deny")], app: "Poki")
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "nz.zheha.poki", "name": "Poki"]]) }
        let (core, _, _) = makeCore(wda)
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(result.text.contains("only the phone's owner"), result.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    /// Nobody answered and the agent sent nothing more: the request still ends when its time is up, and
    /// says so. The app holds its Live Activity card, the idle stop and Stop Runner until it hears that.
    func testAnUnansweredRequestEndsByItselfWhenItsTimeIsUp() async {
        let ended = LockedBox<[String]>([])
        let approvals = Approvals(lifetime: 0.3) { event in
            if case .approvalEnded(let id, nil) = event { ended.update { $0.append(id) } }
        }
        let approval = approvals.request(app: "Photos", summary: "Tap “Delete Photo”", reason: "deleting (\"delete\")", scope: ApprovalScope(actions: "f"))
        let heard = await eventually(1.5) { ended.value == [approval.id] }
        XCTAssertTrue(heard, "no approvalEnded for a request whose time ran out")
    }

    private func wallet() -> FakeWDA {
        let wda = FakeWDA()
        wda.source([("Button", "Apple Card"), ("Button", "Add Card")], app: "Wallet")
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.Passbook", "name": "Wallet"]]) }
        return wda
    }

    /// Wallet asks for every input, but waiting, handing the screen to the owner and leaving are not
    /// input: asking for them held every Wallet run at each step, and an agent could not even go Home.
    func testInWalletWaitingAndLeavingNeedNoApprovalButATapDoes() async {
        let (core, wda, _) = makeCore(wallet())
        _ = await core.call("look", [:])
        let waited = await core.call("do", ["actions": [["wait": 10], ["wait_until": ["settled": true, "ms": 200]]]])
        XCTAssertFalse(waited.text.contains("approval"), waited.text)
        let tapped = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(tapped.text.contains("approval_required"), tapped.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
        let home = await core.call("do", ["actions": [["button": "home"]]])
        XCTAssertFalse(home.text.contains("approval"), home.text)
        XCTAssertEqual(wda.sent.filter { $0 == "POST /wda/homescreen" }.count, 1, home.text)
    }

    func testInWalletTheAgentCanHandTheScreenToTheOwnerWithoutApproval() async {
        let (core, _, _) = makeCore(wallet())
        _ = await core.call("look", [:])
        let handed = await core.call("do", ["actions": [["handoff": ["kind": "payment", "text": "Confirm the payment"]]]])
        XCTAssertFalse(handed.text.contains("approval"), handed.text)
        XCTAssertNotNil(core.handoff, handed.text)
    }

    /// A tap in Phone can ring a contact whatever it reads, so a tap on a point with nothing readable
    /// under it asks too.
    func testATapOnNothingReadableInPhoneAsks() async {
        let wda = FakeWDA()
        wda.source([("Button", "Keypad")], app: "Phone")
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.mobilephone", "name": "Phone"]]) }
        let (core, _, _) = makeCore(wda)
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": [200, 600]]]])
        XCTAssertTrue(result.text.contains("approval_required"), result.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    /// The actions after a launch land in the launched app, on a screen not read yet: they are checked
    /// against that app, the way `landsInPoki` follows launches, not against the app of the last read.
    func testActionsAfterALaunchAreCheckedAgainstTheLaunchedApp() async {
        for (bundle, reason) in [("com.apple.mobilephone", "a call"), ("com.apple.MobileSMS", "sending a message"), ("com.apple.Passbook", "input in")] {
            let (core, wda, _) = makeCore()
            _ = await core.call("look", [:])
            let result = await core.call("do", ["actions": [["launch": .string(bundle)], ["wait": 300], ["tap": [350, 790]]]])
            XCTAssertTrue(result.text.contains("approval_required"), "\(bundle): \(result.text)")
            XCTAssertTrue(core.pendingApproval?.reason.hasPrefix(reason) == true, "\(bundle): \(core.pendingApproval?.reason ?? "no request")")
            XCTAssertEqual(wda.bodies("POST /wda/apps/activate").count, 1, "the launch before it goes first")
            XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty, "\(bundle): the tap was sent")
        }
    }

    private func store(routine name: String, app: String, steps: [JSON]) -> RoutineStore {
        let store = RoutineStore(url: nil)
        store.save(Routine(name: name, description: "", app: app, steps: steps.map { RoutineStep(action: $0, target: nil, app: app, secret: nil) }, params: [:], expect: [], read: [],
                           runs: 0, ok: 0, failuresInARow: 0, lastStop: nil, lastMs: nil, savedBy: "test", created: Date(), updated: Date()))
        return store
    }

    /// A routine run in Wallet is input in Wallet: its point tap (recorded without an element) is not
    /// sent before the owner approves, whether Wallet is in front or the run launches it.
    func testARoutineRunInWalletAsksBeforeItsPointTap() async {
        for front in ["com.apple.Passbook", "com.apple.Preferences"] {
            let wda = wallet()
            wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": .string(front), "name": "X"]]) }
            let (core, _, _) = makeCore(wda) { $0.memory = self.store(routine: "card", app: "com.apple.Passbook", steps: [["tap": [200, 400]]]) }
            _ = await core.call("look", [:])
            let result = await core.call("do", ["actions": [["run": "card"]]])
            XCTAssertTrue(result.text.contains("approval_required"), "\(front): \(result.text)")
            XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty, "\(front): the routine's tap was sent")
        }
    }

    /// The same rules hold inside a run: a routine's point tap in Phone rings whatever is there, so the
    /// run stops before it; the same routine in Settings taps.
    func testARoutinesPointTapInPhoneIsNotSentWithoutTheOwner() async {
        for (bundle, name, sends) in [("com.apple.mobilephone", "Phone", false), ("com.apple.Preferences", "Settings", true)] {
            let wda = FakeWDA()
            wda.source([("Button", "Keypad")], app: name)
            wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": .string(bundle), "name": .string(name)]]) }
            let (core, _, _) = makeCore(wda) { $0.memory = self.store(routine: "ring", app: bundle, steps: [["tap": [200, 600]]]) }
            _ = await core.call("look", [:])
            let result = await core.call("do", ["actions": [["run": "ring"]]])
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, sends ? 1 : 0, "\(name): \(result.text)")
            if !sends { XCTAssertTrue(result.text.contains("approval"), result.text) }
        }
    }

    private func messages(_ bundle: String = "com.apple.MobileSMS", rows: [(String, String)]) -> FakeWDA { messages(bundle, rows) }
    private func messages(_ bundle: String = "com.apple.MobileSMS", _ rows: [(String, String)] = [("Cell", "Mom"), ("Cell", "Work")]) -> FakeWDA {
        let wda = FakeWDA()
        wda.source(rows, app: "Messages")
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": .string(bundle), "name": "Messages"]]) }
        return wda
    }

    /// An approval says whether turning asking off (Never Ask) would stop every step it covers from asking,
    /// which is when the owner is offered Don't Ask Again: not where a payment, a deletion, Wallet or a
    /// tap pressed blind would still ask. A message, a call, a batch of them, and a tap in a chat
    /// app after an earlier tap changed the screen (judged as sending until the screen is read) all stop.
    func testAnApprovalSaysWhetherNeverAskWouldStopIt() async {
        let send = ("Button", "Send"), pay = ("Button", "Pay"), mom = ("Cell", "Mom"), work = ("Cell", "Work")
        let phone = FakeWDA()
        phone.source([("Cell", "Mom")], app: "Phone")
        phone.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.mobilephone", "name": "Phone"]]) }
        let shop = FakeWDA()
        shop.tree([
            Node("Alert", nil, [16, 80, 358, 120], [
                Node("Button", "Delete Photo", [16, 100, 358, 44]),
            ]),
            Node("Button", "Pay", [16, 144, 358, 44]),
        ], app: "Shop")
        let cases: [(label: String, wda: FakeWDA, actions: [JSON], stops: Bool)] = [
            ("a message", messages(rows: [send]), [["tap": 1]], true),
            ("two messages in one batch", messages(rows: [send, send]), [["tap": 1], ["tap": 2]], true),
            ("a tap in a chat app after a tap that changed the screen", messages(rows: [mom, work]), [["tap": 1], ["tap": 2]], true),
            ("a call", phone, [["tap": 1]], true),
            ("a payment", shop, [["tap": 2]], false),
            ("a deletion", shop, [["tap": 1]], false),
            ("a message and a payment in one batch", messages(rows: [send, pay]), [["tap": 1], ["tap": 2]], false),
            ("a tap in Wallet", wallet(), [["tap": 1]], false),
            // Under Never Ask the tap is judged on the launched screen when it is sent, so nothing else asks.
            ("a tap in a chat app on a screen not read yet after a launch", messages(rows: [mom]), [["launch": "com.apple.MobileSMS"], ["tap": [350, 790]]], true),
        ]
        for (label, wda, actions, stops) in cases {
            let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
            _ = await core.call("look", [:])
            _ = await core.call("do", ["actions": .array(actions)])
            let pending = core.pendingApproval
            XCTAssertNotNil(pending, "\(label): no request")
            XCTAssertEqual(pending?.stopsWhenOff, stops, "\(label): \(pending?.reason ?? "no request")")
        }
    }

    /// A point after a tap that changed the screen is not refused up front: the screen it lands on is
    /// read again. Something that needs the owner there holds it with that reason; another element
    /// than the one the point was aimed at holds it as a changed screen. Either way nothing is tapped
    /// blind, nothing asks for approval, and the same point sent again on its own goes or asks.
    func testAPointAfterATapIsJudgedOnTheScreenItLandsOn() async {
        for (label, bundle, asks) in [
            ("查询", "test.travel", false), ("搜索", "test.travel", false),
            ("筛选", "test.travel", false), ("选日期", "test.travel", false),
            ("付款", "test.travel", true), ("删除", "test.photos", true),
            ("发送", "com.apple.MobileSMS", true), ("拨打", "test.contacts", true)
        ] {
            let wda = messages(bundle, [("Button", "popClose")])
            let (core, _, _) = makeCore(wda)
            _ = await core.call("look", [:])
            wda.set("POST /wda/tap") { _ in
                if label == "删除" {
                    wda.tree([
                        Node("Alert", nil, [16, 80, 358, 120], [
                            Node("Button", label, [16, 100, 358, 44]),
                        ]),
                    ], app: "Settings")
                } else {
                    wda.source([("Button", label)])
                }
                return (200, ["value": .null])
            }
            let result = await core.call("do", ["actions": [["tap": 1], ["tap": [100, 120]]]])
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "\(label): \(result.text)")
            // In a chat app a tap on a screen not read yet still asks up front: Send sits where the list had nothing.
            if bundle == "com.apple.MobileSMS" {
                XCTAssertTrue(core.pendingApproval?.reason.hasPrefix("sending a message") == true, result.text)
                continue
            }
            XCTAssertNil(core.pendingApproval, label)
            XCTAssertTrue(result.text.contains("action 2 was not sent"), result.text)
            XCTAssertTrue(result.text.contains(asks ? "needs the owner's approval" : "it was aimed at Button \"popClose\""), result.text)
            XCTAssertTrue(result.text.contains(label), result.text)
            let retry = await core.call("do", ["actions": [["tap": [100, 120]]]])
            XCTAssertEqual(core.pendingApproval != nil, asks, "\(label): \(retry.text)")
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, asks ? 1 : 2, label)
        }
    }

    /// A press after a launch waits for the launched screen and is judged there. It never asks "Allow
    /// this step?" for a screen not read yet: a point aimed at the screen before is held as such, and
    /// a Delete under it as needing the owner.
    func testATapAfterALaunchIsJudgedOnTheLaunchedScreen() async {
        // Main's rules (Nov 2026) guard deletes only inside menus and confirmation dialogs, so a plain
        // Delete All button after a launch is held as aimed elsewhere, not as needing the owner.
        for (label, why) in [("General", "it was aimed at"), ("Delete All", "it was aimed at")] {
            let wda = FakeWDA()
            wda.source([("Button", "Home")], app: "Settings")
            wda.set("POST /wda/apps/activate") { _ in
                wda.source([("Button", label)], app: "Photos")
                return (200, ["value": .null])
            }
            let (core, _, _) = makeCore(wda)
            _ = await core.call("look", [:])
            let result = await core.call("do", ["actions": [["launch": "com.apple.mobileslideshow"], ["tap": [100, 120]]]])
            XCTAssertNil(core.pendingApproval, "\(label): \(core.pendingApproval?.reason ?? "")")
            XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty, "\(label): \(result.text)")
            XCTAssertTrue(result.text.contains(why), result.text)
        }
    }

    /// Seen on the phone (Nov 20 2026): in Photos, dragging the AssistiveTouch button out of the way
    /// and tapping Back asked "Allow payment?", because the photo on screen had 付款 in its description.
    /// A drag presses only what holds both its ends, a photo that fills the screen is content, and a
    /// long description that mentions 付款 is not a Pay button.
    func testADragAndABackInPhotosAskNothing() async {
        let wda = FakeWDA()
        let photo: JSON = ["type": "XCUIElementTypeImage", "label": "截屏，11月20日 09:41，文字：允许付款吗？请在 Poki 中批准这次付款，剩余 0:58",
                           "rect": ["x": 0, "y": 90, "width": 390, "height": 660]]
        let back: JSON = ["type": "XCUIElementTypeButton", "label": "返回", "rect": ["x": 8, "y": 50, "width": 60, "height": 40]]
        let delete: JSON = ["type": "XCUIElementTypeButton", "label": "删除", "rect": ["x": 330, "y": 780, "width": 44, "height": 44]]
        let root: JSON = ["type": "XCUIElementTypeApplication", "label": "照片", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [back, photo, delete]]
        wda.set("GET /source") { _ in (200, ["value": root]) }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.mobileslideshow", "name": "照片"]]) }
        let (core, _, _) = makeCore(wda)
        let look = await core.call("look", [:])
        let backRef = look.text.split(separator: "\n").first { $0.contains("返回") }.flatMap { Int($0.trimmingCharacters(in: .whitespaces).prefix { $0.isNumber }) }
        XCTAssertNotNil(backRef, look.text)
        let result = await core.call("do", ["actions": [["drag": ["from": [350, 800], "to": [24, 450], "ms": 400]], ["wait": 300], ["tap": .number(Double(backRef ?? 1))]]])
        XCTAssertNil(core.pendingApproval, core.pendingApproval?.reason ?? "")
        XCTAssertFalse(result.text.contains("approval"), result.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, result.text)
        let swipe = await core.call("do", ["actions": [["swipe": "left"], ["swipe": "right"]]])
        XCTAssertNil(core.pendingApproval, swipe.text)
    }

    /// Return sends in a messaging app: typed text is not sent by a return key, or a newline in the
    /// text, before the owner approves.
    func testInAMessagingAppReturnAfterTypingAsks() async {
        let composer = [("TextView", "Message")], list = [("SearchField", "Search"), ("Cell", "Mom")]
        // A tap on a conversation opens it: the search field's number belongs to the list read before,
        // and the text goes to the composer. Typing by that number taps the old point first, on a
        // screen not read yet, which asks as a tap there does.
        for (rows, actions): ([(String, String)], [JSON]) in [(composer, [["tap": 1], ["type": "on my way"], ["key": "return"]]), (composer, [["tap": 1], ["type": "on my way\n"]]),
                                                             (list, [["tap": 2], ["type": "on my way", "ref": 1], ["key": "return"]]), (list, [["tap": 2], ["type": "on my way\n", "ref": 1]])] {
            let (core, wda, _) = makeCore(messages("com.tencent.xin", rows))
            _ = await core.call("look", [:])
            let result = await core.call("do", ["actions": .array(actions)])
            XCTAssertTrue(result.text.contains("approval_required"), "\(actions): \(result.text)")
            XCTAssertTrue(core.pendingApproval?.reason.contains("sending a message") == true, core.pendingApproval?.reason ?? "no request")
            XCTAssertFalse(wda.bodies("POST /wda/keys").contains { $0.serialized().contains("\\n") }, "\(actions): a return went out")
        }
        // Return in the app's search field searches: nothing is sent to anyone, whether the field was
        // tapped first or typed into by its number.
        for actions: [JSON] in [[["tap": 1], ["type": "Mom"], ["key": "return"]], [["type": "Mom", "ref": 1], ["key": "return"]]] {
            let (core, wda, _) = makeCore(messages("com.tencent.xin", [("SearchField", "Search")]))
            _ = await core.call("look", [:])
            let searched = await core.call("do", ["actions": .array(actions)])
            XCTAssertFalse(searched.text.contains("approval"), "\(actions): \(searched.text)")
            XCTAssertTrue(wda.bodies("POST /wda/keys").contains { $0.serialized().contains("\\n") }, "\(actions): the return was not sent")
        }
    }

    /// A routine's typing step recorded on an element (type with ref) is held by the same return rule:
    /// in a messaging app a newline in its text sends the message, so the run stops before it; typed
    /// into the search field it runs.
    func testARoutinesTypedReturnInAMessagingAppIsNotSentWithoutTheOwner() async {
        for (field, sends) in [(("TextView", "Message"), false), (("SearchField", "Search"), true)] {
            let element = Element(type: field.0, label: field.1, value: nil, identifier: nil, frame: Rect(x: 16, y: 100, width: 358, height: 44), depth: 1)
            let store = RoutineStore(url: nil)
            store.save(Routine(name: "say", description: "", app: "com.tencent.xin", steps: [RoutineStep(action: ["type": "{{text_1}}", "ref": "@"], target: RoutineTarget(element), app: "com.tencent.xin", secret: nil)],
                               params: ["text_1": "hi"], expect: [], read: [], runs: 0, ok: 0, failuresInARow: 0, lastStop: nil, lastMs: nil, savedBy: "test", created: Date(), updated: Date()))
            let wda = messages("com.tencent.xin", [field])
            // The fake focuses no field, so the type waits out its 2 s for one: the step gets the time for that.
            let (core, _, _) = makeCore(wda) { $0.memory = store; $0.actionCap = 6; $0.toolDeadline = 12 }
            _ = await core.call("look", [:])
            let result = await core.call("do", ["actions": [["run": ["name": "say", "with": ["text_1": "on my way\n"]]]]])
            XCTAssertEqual(wda.bodies("POST /wda/keys").contains { $0.serialized().contains("\\n") }, sends, "\(field.1): \(result.text)")
            if !sends { XCTAssertTrue(result.text.contains("sending a message"), result.text) }
        }
    }

    /// After a launch the screen is the launched app's: a tap there is judged on a read of that screen
    /// once it settles, not asked up front. Here the launched screen holds nothing where the tap goes,
    /// as the read before did, so it is sent with no approval (a Delete there is held:
    /// `testATapAfterALaunchIsJudgedOnTheLaunchedScreen`).
    func testATapAfterALaunchIsNotAskedUpFront() async {
        let (core, wda, _) = makeCore()
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["launch": "com.apple.mobileslideshow"], ["wait": 300], ["tap": [200, 790]]]])
        XCTAssertFalse(result.text.contains("approval_required"), result.text)
        XCTAssertNil(core.pendingApproval)
        XCTAssertEqual(wda.bodies("POST /wda/apps/activate").count, 1, "the launch before it goes first")
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, result.text)
    }

    func testPasswordsNeedApproval() async {
        let wda = FakeWDA()
        wda.source([("TextField", "Email"), ("SecureTextField", "Password")])
        let (core, _, _) = makeCore(wda)
        _ = await core.call("look", [:])
        let typed = await core.call("do", ["actions": [["type": "hunter2", "ref": 2]]])
        XCTAssertTrue(typed.text.contains("password field"), typed.text)
        XCTAssertFalse(core.pendingApproval!.summary.contains("hunter2"), "the summary hides the text")
        let email = await core.call("do", ["actions": [["type": "a@b.c", "ref": 1]]])
        XCTAssertFalse(email.isError, email.text)
    }

    func testApprovedGrantDoesNotCarryAcrossScreensOrOtherActions() async throws {
        let wda = screenWithDelete()
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["tap": 1]]])
        let firstApproval = try XCTUnwrap(core.pendingApproval)
        core.resolveApproval(id: firstApproval.id, approved: true)

        wda.source([("Button", "Pay"), ("Button", "Cancel")], app: "Shop")
        _ = await core.call("look", [:])
        let onNewScreen = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(onNewScreen.isError, onNewScreen.text)
        XCTAssertTrue(onNewScreen.text.contains("approval_required"), onNewScreen.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty, "stale grant pressed Pay on another screen")

        let secondApproval = try XCTUnwrap(core.pendingApproval)
        core.resolveApproval(id: secondApproval.id, approved: true)
        _ = await core.call("do", ["actions": [["tap": 2]]])
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)

        let afterOtherAction = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(afterOtherAction.isError, afterOtherAction.text)
        XCTAssertTrue(afterOtherAction.text.contains("approval_required"), afterOtherAction.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "intervening action left the earlier grant active")
    }

    func testEndingAStandardTaskReleasesAnUnfinishedOwnerHandoff() async throws {
        let wda = FakeWDA()
        wda.source([("Button", "Continue")], app: "Shop")
        let (core, _, _) = makeCore(wda)
        let events = LockedBox<[CoreEvent]>([])
        Task { for await e in core.events { events.update { $0.append(e) } } }
        _ = await core.call("look", [:])
        let handed = await core.call("do", ["actions": [["handoff": ["kind": "password", "text": "Enter account password"]]]])
        XCTAssertFalse(handed.isError, handed.text)
        let id = try XCTUnwrap(core.handoff?.id)

        _ = await core.finishTask(switching: false)
        XCTAssertNil(core.handoff, "task end left the unfinished handoff active")
        let ended = await eventually { events.value.contains(.handoffEnded(id: id, how: "taskEnded")) }
        XCTAssertTrue(ended, "no handoffEnded event when the task ended")

        let nextTask = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertFalse(nextTask.isError, nextTask.text)
        XCTAssertFalse(nextTask.text.contains("not_sent: a step is handed to the owner"), nextTask.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
    }

    func testOnDeviceVoiceOpensTheRequestedAppAfterUnlocking() async {
        for ownerMustAuthorize in [false, true] {
            let (core, wda, host) = makeCore {
                $0.toolDeadline = 25
                $0.runnerWait = 0
            }
            let locked = LockedBox(true)
            let authorized = LockedBox(!ownerMustAuthorize)
            if ownerMustAuthorize {
                let runnerState = host.state
                let ready = RunnerState.automationReady(revision: 1)
                runnerState.value = .awaitingAutomationAuthorization("waiting for the owner to allow automation")
                host.readRunnerState.value = {
                    authorized.value = true
                    runnerState.value = ready
                    return ready
                }
            }
            wda.set("GET /wda/locked") { _ in (200, ["value": .bool(locked.value)]) }
            host.unlock.value = { time in
                guard authorized.value, time >= 11 else { return .failed }
                locked.value = false
                return .unlocked
            }
            wda.set("POST /wda/apps/activate") { [weak wda] body in
                guard authorized.value, !locked.value, body?["bundleId"]?.string == "com.apple.mobiletimer" else {
                    return (500, ["value": ["error": "the app could not open"]])
                }
                wda?.set("GET /wda/activeAppInfo") { _ in
                    (200, ["value": ["bundleId": "com.apple.mobiletimer", "name": "Clock"]])
                }
                wda?.source([("Button", "Timer")], app: "Clock")
                return (200, ["value": nil])
            }
            wda.set("POST /wda/tap") { [weak wda] _ in
                wda?.source([("Button", "Start countdown")], app: "Clock")
                return (200, ["value": nil])
            }

            if !ownerMustAuthorize {
                let external = await core.call("look", [:])
                XCTAssertTrue(external.text.contains("screen: locked"), external.text)
            }
            let result = await core.tool("do", arguments: #"{"actions":[{"launch":{"bundle":"com.apple.mobiletimer"}}]}"#)

            XCTAssertFalse(result.isError, result.text)
            XCTAssertFalse(result.waitingForOwner, result.text)
            XCTAssertFalse(result.text.contains("screen: locked"), result.text)
            XCTAssertFalse(result.text.localizedCaseInsensitiveContains("owner has to unlock"), result.text)
            XCTAssertTrue(result.text.contains("Timer"), result.text)
            guard !result.isError, result.text.contains("Timer") else { continue }

            let timer = await core.tool("do", arguments: #"{"actions":[{"tap":1}]}"#)

            XCTAssertFalse(timer.isError, timer.text)
            XCTAssertFalse(timer.waitingForOwner, timer.text)
            XCTAssertTrue(timer.text.contains("Start countdown"), timer.text)
        }
    }

    func testOwnerLaunchUnlocksBeforeWaitingForAnInProcessSession() async {
        let (core, wda, host) = makeCore { $0.runnerWait = 0 }
        wda.reportsLockBeforeSession = true
        let locked = LockedBox(true)
        host.state.value = .starting("the iPhone is locked before the session is ready")
        wda.set("GET /wda/locked") { _ in (200, ["value": .bool(locked.value)]) }
        let state = host.state
        host.unlock.value = { _ in
            guard locked.value else { return .failed }
            locked.value = false
            state.value = .automationReady(revision: 1)
            return .unlocked
        }
        wda.set("POST /wda/apps/activate") { [weak wda] body in
            guard !locked.value, body?["bundleId"]?.string == "com.apple.mobiletimer" else {
                return (500, ["value": ["error": "the app could not open"]])
            }
            wda?.set("GET /wda/activeAppInfo") { _ in
                (200, ["value": ["bundleId": "com.apple.mobiletimer", "name": "Clock"]])
            }
            wda?.source([("Button", "Timer")], app: "Clock")
            return (200, ["value": nil])
        }

        let external = await core.call("look", [:])
        XCTAssertTrue(external.waitingForOwner, external.text)
        XCTAssertTrue(locked.value, "An outside agent must not unlock the iPhone")

        let result = await core.callTool("do", arguments: #"{"actions":[{"launch":{"bundle":"com.apple.mobiletimer"}}]}"#, localTask: "open-clock")

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("Timer"), result.text)
    }

    func testStoppedUnlockCannotWakeAutomationWhenItReturnsLate() async {
        let (core, wda, host) = makeCore { $0.runnerWait = 0 }
        wda.reportsLockBeforeSession = true
        host.state.value = .starting("standing by")
        wda.set("GET /wda/locked") { _ in (200, ["value": true]) }
        let pending = LockedBox<CheckedContinuation<AutoUnlockOutcome, Never>?>(nil)
        let entered = expectation(description: "The task requested unlock")
        host.waitForUnlock.value = {
            await withCheckedContinuation {
                pending.value = $0
                entered.fulfill()
            }
        }
        let automationRunning = LockedBox(false)
        host.onRunnerState.value = { automationRunning.value = true }
        let operation = PhoneOperationCancellation()
        let task = Task {
            await PhoneOperationCancellation.$current.withValue(operation) {
                await core.callTool("do", arguments: #"{"actions":[{"launch":{"bundle":"com.apple.mobiletimer"}}]}"#, localTask: "stopped-task")
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        operation.cancel()
        pending.update { continuation in
            continuation?.resume(returning: .unlocked)
            continuation = nil
        }
        let result = await task.value
        XCTAssertFalse(automationRunning.value, "A stopped task cannot start automation after unlocking returns")
        XCTAssertTrue(result.text.contains("Task stopped"), result.text)
        XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty)
    }

    func testEarlyUnlockTimeoutEndsTheOperationWithoutRetryOrInput() async {
        for tool in ["look", "do"] {
            for stillLocked in [true, false] {
                let (core, wda, host) = makeCore()
                wda.reportsLockBeforeSession = true
                host.state.value = .starting("waiting to open automation")
                let locked = LockedBox(true)
                let attempts = LockedBox(0)
                let state = host.state
                wda.set("GET /wda/locked") { _ in (200, ["value": .bool(locked.value)]) }
                host.unlock.value = { _ in
                    attempts.update { $0 += 1 }
                    state.value = .running
                    locked.value = stillLocked
                    return .failed
                }
                let args = tool == "do" ? #"{"actions":[{"launch":{"bundle":"com.apple.mobiletimer"}}]}"# : "{}"
                let result = await core.callTool(tool, arguments: args, localTask: "owner-task")

                XCTAssertEqual(attempts.value, 1, "Unlock gets one attempt per operation")
                XCTAssertTrue(result.isError, result.text)
                XCTAssertTrue(result.manualUnlockRequired, result.text)
                XCTAssertTrue(result.text.contains("unlock the iPhone manually"), result.text)
                XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty)
                XCTAssertFalse(wda.sent.contains("GET /source"), "The failed operation must end before reading the screen")
            }
        }
    }

    func testUnconfirmedAutoUnlockOnAReadySessionAsksForManualUnlock() async {
        for tool in ["do", "look"] {
            for remainsLocked in [false, true] {
                let (core, wda, host) = makeCore()
                let attempted = LockedBox(false)
                wda.set("GET /wda/locked") { _ in (200, ["value": .bool(!attempted.value || remainsLocked)]) }
                host.unlock.value = { _ in
                    attempted.value = true
                    return .failed
                }

                let arguments = tool == "do" ? #"{"actions":[{"launch":{"bundle":"com.apple.mobiletimer"}}]}"# : "{}"
                let result = await core.tool(tool, arguments: arguments)

                XCTAssertTrue(result.isError, result.text)
                XCTAssertTrue(result.manualUnlockRequired, result.text)
                XCTAssertTrue(result.text.contains("unlock the iPhone manually"), result.text)
                XCTAssertNil(result.jpeg)
                XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty, result.text)
            }
        }
    }

    func testLockedLocalTaskWithoutAutoUnlockReportsLockedScreenInsteadOfPasscodeError() async {
        for reportsBeforeSession in [false, true] {
            for tool in ["look", "do"] {
                let (core, wda, _) = makeCore()
                wda.reportsLockBeforeSession = reportsBeforeSession
                wda.set("GET /wda/locked") { _ in (200, ["value": true]) }
                let args = tool == "do" ? #"{"actions":[{"launch":{"bundle":"com.apple.mobiletimer"}}]}"# : "{}"
                let result = await core.callTool(tool, arguments: args, localTask: "owner-task")

                XCTAssertTrue(result.waitingForOwner, "reportsBeforeSession=\(reportsBeforeSession) \(tool): \(result.text)")
                XCTAssertFalse(result.manualUnlockRequired, "reportsBeforeSession=\(reportsBeforeSession) \(tool): \(result.text)")
                XCTAssertTrue(result.text.contains("screen: locked"), "reportsBeforeSession=\(reportsBeforeSession) \(tool): \(result.text)")
                XCTAssertFalse(result.text.contains("Automatic unlock could not be confirmed"), result.text)
                XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty)
            }
        }
    }

    func testTheVoiceTabStillTapsWhileAStepIsHandedToTheOwner() async throws {
        let wda = FakeWDA()
        wda.source([("Button", "Continue")], app: "Shop")
        let (core, _, _) = makeCore(wda)
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["handoff": ["kind": "password", "text": "Enter account password"]]]])
        let id = try XCTUnwrap(core.handoff?.id)

        // Voice through the Mac's bridge: Poki only clears the tap.
        let bridged = await core.clearTap(on: "Continue", inApp: "com.example.shop", named: "Shop", waiting: 0.2)
        XCTAssertTrue(bridged.mayTap, "\(bridged)")
        // Live Voice on the phone: its own look and do.
        _ = await core.tool("look", arguments: "{}")
        let spoken = await core.tool("do", arguments: #"{"actions":[{"tap":1}]}"#)
        XCTAssertFalse(spoken.isError, spoken.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "the voice tap was held back by the handoff")

        // The agent itself still waits for the owner.
        let agent = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(agent.text.contains("not_sent: a step is handed to the owner"), agent.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
        XCTAssertEqual(core.handoff?.id, id, "a voice tap ended the handoff")
    }

    func testAGrantIsVoidOnceAnotherAppIsInFront() async throws {
        let wda = screenWithDelete()
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["tap": 1]]])
        let approval = try XCTUnwrap(core.pendingApproval)
        core.resolveApproval(id: approval.id, approved: true)

        // The same screen, the same button and number, but another app in front.
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.example.files", "name": "Files"]]) }
        _ = await core.call("look", [:])
        let elsewhere = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(elsewhere.text.contains("approval_required"), elsewhere.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty, "the grant from one app pressed Delete in another")
    }

    func testEndingATaskReleasesItsPendingAndGrantedApprovals() async throws {
        let wda = screenWithDelete()
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        let events = LockedBox<[CoreEvent]>([])
        Task { for await e in core.events { events.update { $0.append(e) } } }
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["tap": 1]]])
        let stale = try XCTUnwrap(core.pendingApproval)

        _ = await core.finishTask(switching: false)
        XCTAssertNil(core.pendingApproval, "the ended task left its request waiting")
        let ended = await eventually { events.value.contains(.approvalEnded(id: stale.id, approved: nil)) }
        XCTAssertTrue(ended, "no approvalEnded for the request of the ended task")

        // The next task asks afresh; a grant it does not use ends with it too.
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["tap": 1]]])
        let fresh = try XCTUnwrap(core.pendingApproval)
        XCTAssertNotEqual(fresh.id, stale.id)
        core.resolveApproval(id: fresh.id, approved: true)
        _ = await core.finishTask()

        _ = await core.call("look", [:])
        let later = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(later.text.contains("approval_required"), later.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty, "a grant from an ended task pressed Delete")
    }

    func testANewHandoffReplacesTheOneStillWaiting() async throws {
        let wda = FakeWDA()
        wda.source([("Button", "Continue")], app: "Shop")
        let (core, _, _) = makeCore(wda)
        let events = LockedBox<[CoreEvent]>([])
        Task { for await e in core.events { events.update { $0.append(e) } } }
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["handoff": ["kind": "password", "text": "Enter account password"]]]])
        let first = try XCTUnwrap(core.handoff?.id)
        _ = await core.call("do", ["actions": [["handoff": ["kind": "verification", "text": "Enter the code from SMS"]]]])
        let second = try XCTUnwrap(core.handoff?.id)
        XCTAssertNotEqual(first, second)

        let replaced = await eventually { events.value.contains(.handoffEnded(id: first, how: "replaced")) }
        XCTAssertTrue(replaced, "the first handoff never ended, so its Live Activity stays")
        core.handoffDone(id: first)  // a late Done on the old card does not end the new step
        XCTAssertEqual(core.handoff?.id, second)
    }

    func testAVoiceTapLeavesTheAgentsUnusedGrant() async throws {
        let wda = screenWithDelete()
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["tap": 1]]])
        let approval = try XCTUnwrap(core.pendingApproval)
        core.resolveApproval(id: approval.id, approved: true)

        let voice = await core.clearTap(on: "Display & Brightness", inApp: "com.apple.Preferences", named: "Settings", waiting: 0.2)
        XCTAssertEqual(voice, .clear)
        let run = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertFalse(run.isError, run.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "the voice tap withdrew the owner's approval")
    }

    func testAnApprovalOutlivesACountdownInTheLabel() async throws {
        let wda = FakeWDA()
        wda.source([("Button", "Pay $5.00, offer ends in 0:59"), ("Button", "Cancel")], app: "Shop")
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["tap": 1]]])
        let asked = try XCTUnwrap(core.pendingApproval)

        wda.source([("Button", "Pay $5.00, offer ends in 0:58"), ("Button", "Cancel")], app: "Shop")
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertEqual(core.pendingApproval?.id, asked.id, "the card was withdrawn and asked again when the countdown ticked")
        core.resolveApproval(id: asked.id, approved: true)

        wda.source([("Button", "Pay $5.00, offer ends in 0:57"), ("Button", "Cancel")], app: "Shop")
        _ = await core.call("look", [:])
        let paid = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertFalse(paid.isError, paid.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "the grant was lost when the countdown ticked")
    }

    /// The owner approves a tap on `approved`; the same place then reads `shown`, and the agent taps
    /// the number the read gives it. Returns the answer and the taps sent.
    private func grantThenTap(approved: String, shown: String) async throws -> (text: String, taps: Int) {
        let wda = FakeWDA()
        wda.tree([
            Node("Alert", nil, [16, 80, 358, 120], [
                Node("Button", approved, [16, 100, 358, 44]),
                Node("Button", "Cancel", [16, 144, 358, 44]),
            ]),
        ], app: "Shop")
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["tap": 1]]])
        let approval = try XCTUnwrap(core.pendingApproval, approved)
        core.resolveApproval(id: approval.id, approved: true)

        wda.tree([
            Node("Alert", nil, [16, 80, 358, 120], [
                Node("Button", shown, [16, 100, 358, 44]),
                Node("Button", "Cancel", [16, 144, 358, 44]),
            ]),
        ], app: "Shop")
        let read = await core.call("look", [:])
        // The number the read gives the new label (a new number when it is another control).
        let line = try XCTUnwrap(read.text.split(separator: "\n").first { $0.contains("Button \"\(shown)\"") }, read.text)
        let ref = try XCTUnwrap(Int(line.drop { !$0.isNumber }.prefix { $0.isNumber }), String(line))
        let run = await core.call("do", ["actions": [["tap": .number(Double(ref))]]])
        return (run.text, wda.bodies("POST /wda/tap").count)
    }

    /// An approval covers the count, the amount, the account and the time of day it showed. Only a
    /// countdown may run on, by the time that passed (here a second, read at once).
    func testAGrantCoversAChangedLabelOnlyWhenACountdownRanOn() async throws {
        let cases: [(approved: String, shown: String, covered: Bool)] = [
            ("Delete 3 Photos", "Delete 300 Photos", false),
            ("Pay $5", "Pay $500", false),
            ("Pay $12.30", "Pay $12.31", false),
            ("Transfer $10 to account 1234", "Transfer $10 to account 5678", false),
            ("Pay $20 for the 10:30 table", "Pay $20 for the 14:30 table", false),
            ("支付 20 元 预订 10:30", "支付 20 元 预订 14:30", false),
            ("Pay $5, offer ends in 0:59", "Pay $5, offer ends in 0:58", true),
            ("Pay $5 (1:00 left)", "Pay $5 (0:59 left)", true),
            ("支付 5 元，剩余 0:59", "支付 5 元，剩余 0:58", true),
            ("支付 5 元，59秒后失效", "支付 5 元，58秒后失效", true),
            ("Confirm payment 04:59", "Confirm payment 04:58", true),
        ]
        // Collected and asserted once: XCTest dropped failures from later turns of a loop here.
        var wrong: [String] = []
        for c in cases {
            let (text, taps) = try await grantThenTap(approved: c.approved, shown: c.shown)
            let ran = taps == 1 && !text.contains("approval_required")
            let asked = taps == 0 && text.contains("approval_required")
            if c.covered ? !ran : !asked { wrong.append("\(c.approved) -> \(c.shown): \(c.covered ? "grant lost" : "grant pressed it")") }
        }
        XCTAssertEqual(wrong, [])
    }

    /// Words such as "left" or 剩余 next to another number, or "check in" and 后 next to a time of
    /// day, do not make a time of day a countdown.
    func testATimeOfDayNextToCountdownWordsStillAsksAgain() async throws {
        let cases = [
            ("支付 20 元 预订 10:30 场，剩余 3 张", "支付 20 元 预订 14:30 场，剩余 3 张"),
            ("支付 20 元 预订 10:30 场，还剩 3 张", "支付 20 元 预订 14:30 场，还剩 3 张"),
            ("Pay $20 for the 10:30 show, 5 seats left", "Pay $20 for the 14:30 show, 5 seats left"),
            ("Pay $20 for the 10:30 show (3 remaining)", "Pay $20 for the 14:30 show (3 remaining)"),
            ("Pay $20, check in 10:30", "Pay $20, check in 14:30"),
            ("支付 20 元，10:30后入场", "支付 20 元，14:30后入场"),
            ("支付 20 元，剩余 0:59，10:30 场", "支付 20 元，剩余 0:58，14:30 场"),
        ]
        var pressed: [String] = []
        for (approved, shown) in cases {
            let (text, taps) = try await grantThenTap(approved: approved, shown: shown)
            if taps != 0 || !text.contains("approval_required") { pressed.append("\(approved) -> \(shown)") }
        }
        XCTAssertEqual(pressed, [], "the grant pressed a time of day that moved")
    }

    /// A reading that went up, even by a second or two read at once, is not a countdown.
    func testAReadingThatGoesUpAsksAgain() async throws {
        var pressed: [String] = []
        for (approved, shown) in [("Confirm payment 04:59", "Confirm payment 05:00"),
                                  ("Pay $20 for the 10:30 table", "Pay $20 for the 10:31 table")] {
            let (text, taps) = try await grantThenTap(approved: approved, shown: shown)
            if taps != 0 || !text.contains("approval_required") { pressed.append("\(approved) -> \(shown)") }
        }
        XCTAssertEqual(pressed, [], "the grant pressed a control whose time reading went up")
    }

    /// A button whose text ends in a countdown that runs on the real clock from 4:59.
    private func runningCountdown(_ wda: FakeWDA, _ text: String) {
        let start = Date()
        wda.set("GET /source") { _ in
            let left = max(0, 299 - Int(Date().timeIntervalSince(start)))
            let rows = [("Button", String(format: "%@ %02d:%02d", text, left / 60, left % 60)), ("Button", "Cancel")]
            let children: [JSON] = rows.enumerated().map { index, row in
                ["type": .string("XCUIElementType\(row.0)"), "label": .string(row.1), "rect": ["x": 16, "y": .number(Double(100 + index * 44)), "width": 358, "height": 44]]
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
        }
    }

    /// The agent thinks 5 s between its read and its do. The countdown ran 5 s by then: the card
    /// stays when the do is sent again, and the approval runs it. Real time, because the code
    /// before this fix measured it on the system clock.
    func testAnUnmarkedCountdownKeepsItsCardAndGrantWhileTheAgentThinks() async throws {
        let wda = FakeWDA()
        runningCountdown(wda, "Confirm payment")
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        _ = await core.call("look", [:])
        try await Task.sleep(nanoseconds: 5_000_000_000)
        _ = await core.call("do", ["actions": [["tap": 1]]])
        let card = try XCTUnwrap(core.pendingApproval)

        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertEqual(core.pendingApproval?.id, card.id, "the waiting card was replaced although only the countdown ran on")

        core.resolveApproval(id: card.id, approved: true)
        _ = await core.call("look", [:])
        let run = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertFalse(run.isError, run.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "a countdown that ran at real speed lost its grant")
    }

    /// The do waits 20 s for the owner while the booked time moves back ten minutes: as m:ss that is
    /// 10 s in 20 s, not a countdown, so the grant for 10:30 does not pay for 10:20.
    func testATimeOfDayThatMovesBackDuringTheApprovalWaitAsksAgain() async throws {
        let wda = FakeWDA()
        wda.source([("Button", "Pay $20 for the 10:30 table"), ("Button", "Cancel")], app: "Shop")
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 20; $0.toolDeadline = 40 }
        _ = await core.call("look", [:])
        wda.source([("Button", "Pay $20 for the 10:20 table"), ("Button", "Cancel")], app: "Shop")  // changes while the owner is asked
        let first = await core.call("do", ["actions": [["tap": 1]]])
        let approval = try XCTUnwrap(core.pendingApproval, first.text)
        core.resolveApproval(id: approval.id, approved: true)

        let read = await core.call("look", [:])
        let line = try XCTUnwrap(read.text.split(separator: "\n").first { $0.contains("10:20 table") }, read.text)
        let ref = try XCTUnwrap(Int(line.drop { !$0.isNumber }.prefix { $0.isNumber }), String(line))
        let run = await core.call("do", ["actions": [["tap": .number(Double(ref))]]])
        XCTAssertTrue(run.text.contains("approval_required"), run.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 0, "the grant for \(approval.summary) paid for the 10:20 table")
    }

    func testAVoiceResendKeepsItsWaitingCard() async throws {
        let wda = screenWithDelete()
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        let events = LockedBox<[CoreEvent]>([])
        Task { for await e in core.events { events.update { $0.append(e) } } }
        _ = await core.tool("look", arguments: "{}")
        _ = await core.tool("do", arguments: #"{"actions":[{"tap":1}]}"#)
        let card = try XCTUnwrap(core.pendingApproval)

        _ = await core.tool("do", arguments: #"{"actions":[{"tap":1}]}"#)
        XCTAssertEqual(core.pendingApproval?.id, card.id, "the voice resend withdrew its own card and asked again")
        let ended = await eventually(0.5) { events.value.contains(.approvalEnded(id: card.id, approved: nil)) }
        XCTAssertFalse(ended, "the waiting card ended on the voice resend")
    }

    /// Next opens another screen before the gated tap: the grant for Delete Photo must not press what
    /// the same number names there.
    func testAGrantAfterASafeActionDoesNotPressAnotherControl() async throws {
        let wda = FakeWDA()
        wda.tree([
            Node("Button", "Next", [16, 100, 358, 44]),
            Node("Alert", nil, [16, 130, 358, 80], [
                Node("Button", "Delete Photo", [16, 144, 358, 44]),
            ]),
        ], app: "Shop")
        let (core, _, _) = makeCore(wda) { $0.approvalWait = 0 }
        _ = await core.call("look", [:])
        wda.source([("Button", "Back"), ("Button", "Pay $500")], app: "Shop")  // the screen Next opens
        _ = await core.call("do", ["actions": [["tap": 1], ["tap": 2]]])
        if let card = core.pendingApproval { core.resolveApproval(id: card.id, approved: true) }

        let again = await core.call("do", ["actions": [["tap": 2]]])
        XCTAssertTrue(again.text.contains("approval_required"), again.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "the grant for Delete Photo pressed Pay $500")
    }
}

final class MCPTests: XCTestCase {
    func post(_ core: PokiCore, _ body: JSON, session: String? = nil) async -> RelayResponse {
        await core.handle(RelayRequest(id: "r", method: "POST", headers: session.map { ["mcp-session-id": $0] } ?? [:], body: body.serialized()))
    }

    func testInitializeListAndCall() async throws {
        let (core, _, _) = makeCore()
        let initialized = await post(core, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
        XCTAssertEqual(initialized.status, 200)
        let session = try XCTUnwrap(initialized.headers["mcp-session-id"])
        XCTAssertEqual(try JSON.parse(initialized.body)["result"]?["protocolVersion"], "2025-06-18")
        let note = await post(core, ["jsonrpc": "2.0", "method": "notifications/initialized"], session: session)
        XCTAssertEqual(note.status, 202)
        let list = try JSON.parse(await post(core, ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], session: session).body)
        XCTAssertEqual(list["result"]?["tools"]?.array?.compactMap { $0["name"]?.string }, ["look", "do", "skills", "status"])
        let call = try JSON.parse(await post(core, ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "look", "arguments": .object([:])]], session: session).body)
        XCTAssertEqual(call["result"]?["content"]?[1]?["type"], "image")
        XCTAssertEqual(call["result"]?["isError"], false)
    }

    func testFailedActionReturnsErrorAndRecoveryImageOverMCP() async throws {
        let (core, wda, _) = makeCore()
        let initialized = await post(core, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
        let session = try XCTUnwrap(initialized.headers["mcp-session-id"])
        _ = await post(core, ["jsonrpc": "2.0", "method": "notifications/initialized"], session: session)
        let response = await post(core, ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": [
            "name": "do", "arguments": ["actions": [["tap": 9999]]],
        ]], session: session)
        XCTAssertEqual(response.status, 200)
        let result = try JSON.parse(response.body)["result"]
        XCTAssertEqual(result?["isError"], true)
        XCTAssertEqual(result?["content"]?[1]?["type"], "image")
        XCTAssertTrue(result?["content"]?[0]?["text"]?.string?.contains("nothing was sent") == true)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    /// The app opens its session when an agent connects, so the first look does not pay for it.
    func testInitializeWarmsTheHostUp() async {
        let (core, _, host) = makeCore()
        _ = await post(core, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]])
        XCTAssertEqual(host.warmUps.value, 1)
    }

    /// The app hears about each client's session (its name from clientInfo) and adds its own tools to
    /// the catalog; an app tool runs with the caller's session and the gate left free for its own calls.
    func testSessionsAreReportedAndHostToolsListedAndCalled() async throws {
        let (core, _, _) = makeCore()
        let signals = LockedBox<[SessionSignal]>([])
        core.onSession { signal in signals.update { $0.append(signal) } }
        let seen = LockedBox<String?>(nil)
        core.setHostTools([HostTool(name: "ask_poki", description: "Hand a task to Poki.", schemaJSON: #"{"type":"object","properties":{"task":{"type":"string"}},"required":["task"]}"#) { [core] arguments, session, _ in
            seen.value = session
            let inner = await core.callTool("look", arguments: "{}")
            return PokiCore.ToolAnswer(text: "done: \(arguments) · inner \(inner.isError ? "failed" : "ok")", jpeg: nil, isError: false)
        }])
        let initialized = await post(core, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18", "clientInfo": ["name": "claude-ai", "version": "1.2"]]])
        let session = try XCTUnwrap(initialized.headers["mcp-session-id"])
        XCTAssertEqual(signals.value, [.started(id: session, client: "claude-ai", version: "1.2")])
        let list = try JSON.parse(await post(core, ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], session: session).body)
        XCTAssertEqual(list["result"]?["tools"]?.array?.compactMap { $0["name"]?.string }, ["look", "do", "skills", "status", "ask_poki"])
        XCTAssertEqual(list["result"]?["tools"]?[4]?["inputSchema"]?["required"]?[0], "task")
        let call = try JSON.parse(await post(core, ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "ask_poki", "arguments": ["task": "read the time"]]], session: session).body)
        let text = call["result"]?["content"]?[0]?["text"]?.string ?? ""
        XCTAssertTrue(text.contains("read the time") && text.contains("inner ok"), text)
        XCTAssertEqual(seen.value, session)
        _ = await core.handle(RelayRequest(id: "d", method: "DELETE", headers: ["mcp-session-id": session], body: ""))
        XCTAssertEqual(signals.value.last, .ended(id: session))
        XCTAssertNil(core.clientNames.value[session])
        // An app tool cannot take a built-in's name.
        core.setHostTools([HostTool(name: "look", description: "", schemaJSON: "{}") { _, _, _ in PokiCore.ToolAnswer(text: "shadow", jpeg: nil, isError: false) }])
        let look = await core.callTool("look", arguments: "{}")
        XCTAssertNotEqual(look.text, "shadow")
        core.setHostTools([])
        let after = try JSON.parse(await post(core, ["jsonrpc": "2.0", "id": 4, "method": "tools/list"]).body)
        XCTAssertEqual(after["result"]?["tools"]?.array?.count, 4)
    }

    /// Each tool event carries the session that made the call, so the app can show it in that session.
    func testToolEventsCarryTheCallersSession() async throws {
        let (core, _, _) = makeCore()
        let started = LockedBox<[String?]>([])
        let listen = Task { for await event in core.events { if case .toolStarted(let a) = event { started.update { $0.append(a.session) } } } }
        defer { listen.cancel() }
        _ = await core.call("look", [:], session: "s1")
        _ = await core.callTool("look", arguments: "{}")
        for _ in 0..<50 where started.value.count < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(started.value, ["s1", nil])
    }

    func testCaptureToolUsesTheCurrentMCPTaskAndKeepsOwnerDecisionsVisible() async throws {
        let wda = FakeWDA()
        // A confirmation dialog, rather than an ordinary toolbar button.
        wda.tree([
            Node("Alert", nil, [16, 80, 358, 120], [
                Node("Button", "Delete Photo", [16, 100, 358, 44]),
            ]),
        ], app: "Photos")
        let (core, _, host) = makeCore(wda) { $0.approvalWait = 0 }
        let hiddenFor = LockedBox<[String]>([])
        core.setHostTools([HostTool(name: "hide_live_activity", description: "Hide for capture.", schemaJSON: #"{"type":"object"}"#,
                                    requiresCurrentTask: true) { _, session, _ in
            hiddenFor.update { $0.append(session ?? "") }
            return .init(text: "hidden", jpeg: nil, isError: false)
        }])

        let request: JSON = ["jsonrpc": "2.0", "id": 1, "method": "initialize"]
        let initialized = await post(core, request)
        let session = try XCTUnwrap(initialized.headers["mcp-session-id"])
        let peerInitialized = await post(core, request)
        let peer = try XCTUnwrap(peerInitialized.headers["mcp-session-id"])
        func call(_ name: String, _ arguments: JSON = [:], from caller: String? = nil) async throws -> JSON {
            let response = await post(core, ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                             "params": ["name": .string(name), "arguments": arguments]], session: caller ?? session)
            return try XCTUnwrap(JSON.parse(response.body)["result"])
        }
        let premature = try await call("hide_live_activity")
        XCTAssertEqual(premature["isError"], true)
        _ = try await call("look")
        let foreign = try await call("hide_live_activity", from: peer)
        XCTAssertEqual(foreign["isError"], true)

        _ = try await call("do", ["actions": [["tap": 1]]])
        let approval = try XCTUnwrap(core.pendingApproval)
        let blockedApproval = try await call("hide_live_activity")
        XCTAssertEqual(blockedApproval["isError"], true)
        XCTAssertTrue(blockedApproval["content"]?[0]?["text"]?.string?.contains("pending approval") == true)
        core.resolveApproval(id: approval.id, approved: false)
        _ = try await call("do", ["actions": [["handoff": ["kind": "other", "text": "Capture QA"]]]])
        let handoff = try XCTUnwrap(core.handoff)
        let blockedHandoff = try await call("hide_live_activity")
        XCTAssertEqual(blockedHandoff["isError"], true)
        XCTAssertTrue(hiddenFor.value.isEmpty)
        core.handoffDone(id: handoff.id)

        let hidden = try await call("hide_live_activity")
        XCTAssertEqual(hidden["isError"], false)
        XCTAssertEqual(hiddenFor.value, [session])
        _ = await core.handle(RelayRequest(id: "d", method: "DELETE", headers: ["mcp-session-id": peer], body: ""))
        XCTAssertTrue(host.finishedExternalTasks.value.isEmpty)
        let finish = try await call("do", ["actions": [], "finish": true])
        XCTAssertEqual(finish["isError"], false)
        XCTAssertEqual(host.finishedExternalTasks.value, [session])
        XCTAssertEqual(host.externalTaskLifecycle.value, ["returning \(session)", "finished \(session)"])
        let betweenTasks = try await call("hide_live_activity")
        XCTAssertEqual(betweenTasks["isError"], true)

        _ = try await call("look")
        _ = try await call("hide_live_activity")
        _ = await core.handle(RelayRequest(id: "d", method: "DELETE", headers: ["mcp-session-id": session], body: ""))
        XCTAssertEqual(host.finishedExternalTasks.value, [session, session])
        XCTAssertEqual(host.externalTaskLifecycle.value,
                       ["returning \(session)", "finished \(session)", "returning \(session)", "finished \(session)"])
    }

    func testGetIsNotAllowed() async {
        let (core, _, _) = makeCore()
        let r = await core.handle(RelayRequest(id: "r", method: "GET", headers: [:], body: ""))
        XCTAssertEqual(r.status, 405)
    }
}

final class RelayTests: XCTestCase {
    func testHandshakeRequestsAndKeepalive() async throws {
        let (core, _, _) = makeCore { $0.relayAppVersion = "0.4.2 (1505)" }
        let sockets = FakeSockets()
        let events = LockedBox<[CoreEvent]>([])
        Task { for await e in core.events { events.update { $0.append(e) } } }
        core.start(relay: testRelay, socketFactory: sockets)
        core.relay?.pingEvery = 0.1
        do { let ok = await eventually { !sockets.sockets.value.isEmpty }; XCTAssertTrue(ok) }
        let socket = sockets.sockets.value[0]
        let label = base32(FakeKey().publicKey)
        XCTAssertEqual(sockets.urls.value[0].absoluteString, "wss://relay.example.com/v1/\(label)/connect")

        let nonce = Data(repeating: 7, count: 32)
        socket.push((["t": "challenge", "nonce": .string(nonce.base64EncodedString())] as JSON).serialized())
        do { let ok = await eventually { !socket.sent.isEmpty }; XCTAssertTrue(ok) }
        let hello = try JSON.parse(socket.sent[0])
        XCTAssertEqual(hello["t"], "hello")
        XCTAssertEqual(hello["app"], "0.4.2 (1505)")
        XCTAssertEqual(hello["v"], 1)
        XCTAssertEqual(hello["access"], ["abc123"])
        var signed = Data("poki-relay-v1:\(label):".utf8)
        signed.append(nonce)
        XCTAssertEqual(hello["sig"]?.string, try FakeKey().sign(signed).base64EncodedString())

        socket.push((["t": "ready", "max_body": 4_194_304] as JSON).serialized())
        do { let ok = await eventually { events.value.contains(.relay(.ready(url: "wss://relay.example.com/v1/\(label)"))) }; XCTAssertTrue(ok) }
        do { let ok = await eventually { socket.sent.contains("ping") }; XCTAssertTrue(ok) }

        let body = (["jsonrpc": "2.0", "id": 1, "method": "tools/list"] as JSON).serialized()
        socket.push((["t": "req", "id": "q1", "method": "POST", "headers": ["Content-Type": "application/json"], "body": .string(body)] as JSON).serialized())
        do { let ok = await eventually { socket.sent.contains { $0.contains("\"t\":\"res\"") } }; XCTAssertTrue(ok) }
        let res = try JSON.parse(socket.sent.first { $0.contains("\"t\":\"res\"") }!)
        XCTAssertEqual(res["id"], "q1")
        XCTAssertEqual(res["status"], 200)
        XCTAssertNotNil(try JSON.parse(res["body"]!.string!)["result"]?["tools"])
        core.stop()
    }

    func testTheRelayAddressThePersonEntersDecidesWhereThePhoneDials() {
        let entered: [(String, String?, String?)] = [
            ("poki-relay.you.workers.dev", "wss://poki-relay.you.workers.dev/v1", "https://poki-relay.you.workers.dev/v1"),
            (" https://Relay.Example.com/v1/ ", "wss://relay.example.com/v1", "https://relay.example.com/v1"),
            ("http://127.0.0.1:8787", "ws://127.0.0.1:8787/v1", "http://127.0.0.1:8787/v1"),
            ("https://relay.example.com/other", nil, nil),
            ("ftp://relay.example.com", nil, nil),
            ("", nil, nil),
        ]
        for (text, phone, connector) in entered {
            let address = RelayAddress(text)
            XCTAssertEqual(address?.phoneURL.absoluteString, phone, text)
            XCTAssertEqual(address?.connectorBase.absoluteString, connector, text)
        }
    }

    /// A three-action do answered "what was sent is unknown" when the relay reset mid-call: the
    /// call now runs to its end and its answer comes with the next call.
    func testAnAnswerReadyAfterTheConnectionDroppedComesWithTheNextCall() async throws {
        let (core, wda, _) = makeCore()
        wda.delay("GET /source", 0.7)
        let sockets = FakeSockets()
        core.start(relay: testRelay, socketFactory: sockets)
        core.relay?.maxBackoff = 0.05
        func ready(_ socket: FakeSocket) async {
            socket.push((["t": "challenge", "nonce": .string(Data(repeating: 7, count: 32).base64EncodedString())] as JSON).serialized())
            _ = await eventually { !socket.sent.isEmpty }
            socket.push((["t": "ready", "max_body": 4_194_304] as JSON).serialized())
        }
        func call(_ socket: FakeSocket, _ id: String) {
            let body = (["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "look", "arguments": [:]]] as JSON).serialized()
            socket.push((["t": "req", "id": .string(id), "method": "POST", "headers": ["Content-Type": "application/json"], "body": .string(body)] as JSON).serialized())
        }
        do { let ok = await eventually { !sockets.sockets.value.isEmpty }; XCTAssertTrue(ok) }
        let first = sockets.sockets.value[0]
        await ready(first)
        call(first, "q1")
        try await Task.sleep(nanoseconds: 200_000_000)
        first.close(code: 1006, reason: "reset")
        do { let ok = await eventually(5) { sockets.sockets.value.count >= 2 }; XCTAssertTrue(ok) }
        let second = sockets.sockets.value[1]
        await ready(second)
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertFalse(first.sent.contains { $0.contains("\"t\":\"res\"") }, "nothing goes to the dropped connection")
        call(second, "q2")
        do { let ok = await eventually(5) { second.sent.contains { $0.contains("\"t\":\"res\"") } }; XCTAssertTrue(ok) }
        let res = try JSON.parse(second.sent.first { $0.contains("\"t\":\"res\"") }!)
        XCTAssertEqual(res["id"], "q2")
        let text = try JSON.parse(res["body"]!.string!)["result"]?["content"]?[0]?["text"]?.string ?? ""
        XCTAssertTrue(text.hasPrefix("earlier, never delivered to you: the look call whose connection dropped (finished at "), text)
        XCTAssertTrue(text.contains("\n\nnow:\napp: Settings"), text)
        core.stop()
    }

    func testTheRelayIsDialedAgainAfterADrop() async {
        let (core, _, _) = makeCore()
        let sockets = FakeSockets()
        core.start(relay: testRelay, socketFactory: sockets)
        core.relay?.maxBackoff = 0.05
        do { let ok = await eventually { !sockets.sockets.value.isEmpty }; XCTAssertTrue(ok) }
        sockets.sockets.value[0].close(code: 1006, reason: "gone")
        do { let ok = await eventually(5) { sockets.sockets.value.count >= 2 }; XCTAssertTrue(ok) }
        core.stop()
    }
}

final class EventTests: XCTestCase {
    func testAFinishedCallCarriesTheAppAndAThumbnail() async {
        let (core, _, _) = makeCore()
        let events = LockedBox<[CoreEvent]>([])
        Task { for await e in core.events { events.update { $0.append(e) } } }
        _ = await core.call("look", [:])
        let finished = await eventually { events.value.contains { if case .toolFinished = $0 { return true }; return false } }
        XCTAssertTrue(finished)
        guard case .toolFinished(_, .done, let facts)? = events.value.last else { return XCTFail("\(events.value)") }
        XCTAssertEqual(facts.app, "Settings")
        XCTAssertNotNil(facts.thumbnail)
    }

    /// The app logs each call's summary. What was typed stays out of the log, after the first step too.
    func testTheSummariesTheAppLogsKeepNoTypedText() async {
        let wda = FakeWDA()
        wda.source([("SearchField", "Search")])
        let (core, _, _) = makeCore(wda)
        let events = LockedBox<[CoreEvent]>([])
        Task { for await e in core.events { events.update { $0.append(e) } } }
        _ = await core.call("do", ["actions": [["type": "door code 4412"]]])
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["tap": 1], ["type": "meet at 5, door code 4412"]]])
        _ = await core.call("do", ["actions": [["type": "他说“好的”就在4412"]]])
        let summaries = { events.value.compactMap { e -> String? in if case .toolStarted(let a) = e, a.name == "do" { return a.summary }; return nil } }
        let started = await eventually { summaries().count == 3 }
        XCTAssertTrue(started)
        XCTAssertEqual(summaries().map(StepLabels.withoutTypedText), ["Type “…”", "Tap “Search”, then type “…”", "Type “…”"])
    }
}

final class DDITests: XCTestCase {
    final class Mirror: HTTPTransport, @unchecked Sendable {
        var files: [String: Data] = [:]
        func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
            files[url.lastPathComponent].map { (200, $0) } ?? (404, Data())
        }
    }

    func testDownloadsIntoPlaceAndKeepsAVerifiedCopy() async throws {
        let mirror = Mirror()
        var manifestEntries: [String: Any] = [:]
        for (key, path) in zip(DeveloperDiskImage.payloadKeys, ["Image.dmg", "Image.dmg.trustcache", "Image.dmg.cryptex_info", "Image.dmg.root_hash"]) {
            #if canImport(CryptoKit)
            let digest = Data(SHA384.hash(data: Data(path.utf8)))
            #else
            let digest = Data([1])
            #endif
            manifestEntries[key] = ["Info": ["Path": path], "Digest": digest]
            mirror.files[path] = Data(path.utf8)
        }
        let manifest: [String: Any] = ["ProductBuildVersion": "22A1", "BuildIdentities": [["Manifest": manifestEntries]]]
        mirror.files["BuildManifest.plist"] = try PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ddi-\(UUID().uuidString)")
        let build = try await DeveloperDiskImage.ensure(in: dir, from: URL(string: "https://mirror.invalid/x")!, transport: mirror)
        XCTAssertEqual(build, "22A1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Image.dmg").path))
        mirror.files = [:]  // a verified copy is not downloaded again
        let again = try await DeveloperDiskImage.ensure(in: dir, from: URL(string: "https://mirror.invalid/x")!, transport: mirror)
        XCTAssertEqual(again, "22A1")
        try? FileManager.default.removeItem(at: dir)
    }

    /// Issue 124: iOS before 26.4 has no cryptex install, so it takes the personalized image.
    func testTheImageKindFollowsTheIOSVersion() {
        for (major, minor) in [(17, 4), (18, 0), (18, 7), (26, 0), (26, 3)] {
            XCTAssertEqual(DeveloperDiskImage.Kind.forSystem(major: major, minor: minor), .personalized, "\(major).\(minor)")
        }
        for (major, minor) in [(26, 4), (27, 0), (27, 3)] {
            XCTAssertEqual(DeveloperDiskImage.Kind.forSystem(major: major, minor: minor), .cryptex, "\(major).\(minor)")
        }
        XCTAssertEqual(DeveloperDiskImage.Kind.personalized.files, ["BuildManifest.plist", "Image.dmg", "Image.dmg.trustcache"])
        XCTAssertTrue(DeveloperDiskImage.Kind.personalized.mirror.absoluteString.hasSuffix("/Xcode_iOS_DDI_Personalized"))
        XCTAssertEqual(DeveloperDiskImage.Kind.cryptex.mirror, DeveloperDiskImage.mirror)
    }

    /// The personalized manifest names one file with different digests for different chips: the
    /// files are good when one identity matches whole. A cryptex left in place is replaced.
    func testThePersonalizedImageDownloadsAndReplacesACryptex() async throws {
        #if canImport(CryptoKit)
        let mirror = Mirror()
        func identity(image: String, trustCache: String) -> [String: Any] {
            let dmg: [String: Any] = ["Info": ["Path": "Image.dmg"], "Digest": Data(SHA384.hash(data: Data(image.utf8)))]
            let cache: [String: Any] = ["Info": ["Path": "Image.dmg.trustcache"], "Digest": Data(SHA384.hash(data: Data(trustCache.utf8)))]
            let entries: [String: Any] = ["PersonalizedDMG": dmg, "LoadableTrustCache": cache]
            return ["Manifest": entries]
        }
        let cryptexEntries: [String: Any] = ["Cryptex1,GenericDmg": ["Info": ["Path": "Image.dmg"]]]
        let cryptexOnly: [String: Any] = ["Manifest": cryptexEntries]
        let identities: [[String: Any]] = [cryptexOnly, identity(image: "another chip", trustCache: "another chip"), identity(image: "image", trustCache: "trust")]
        let manifest: [String: Any] = ["ProductBuildVersion": "27B52", "BuildIdentities": identities]
        mirror.files["BuildManifest.plist"] = try PropertyListSerialization.data(fromPropertyList: manifest, format: .xml, options: 0)
        mirror.files["Image.dmg"] = Data("image".utf8)
        mirror.files["Image.dmg.trustcache"] = Data("trust".utf8)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ddi-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: dir.appendingPathComponent("Image.dmg.cryptex_info"))
        let build = try await DeveloperDiskImage.ensure(in: dir, kind: .personalized, from: URL(string: "https://mirror.invalid/x")!, transport: mirror)
        XCTAssertEqual(build, "27B52")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("Image.dmg.cryptex_info").path))
        XCTAssertEqual(try DeveloperDiskImage.verify(dir, kind: .personalized), "27B52")
        // The same files are not a cryptex.
        XCTAssertThrowsError(try DeveloperDiskImage.verify(dir, kind: .cryptex))
        // A changed image matches no identity.
        try Data("tampered".utf8).write(to: dir.appendingPathComponent("Image.dmg"))
        XCTAssertThrowsError(try DeveloperDiskImage.verify(dir, kind: .personalized))
        try? FileManager.default.removeItem(at: dir)
        #endif
    }

    func testURLSessionTransportPreservesSystemProxyForDiskImageAndBypassesForPhoneServices() {
        let transport = URLSessionTransport()

        let publicURLs = [
            DeveloperDiskImage.Kind.cryptex.mirror.appendingPathComponent("BuildManifest.plist"),
            DeveloperDiskImage.Kind.personalized.mirror.appendingPathComponent("Image.dmg"),
            URL(string: "https://raw.githubusercontent.com/apple/swift/main/README.md")!,
            URL(string: "https://api.openai.com/v1/responses")!,
            URL(string: "https://example.com/resource")!,
            URL(string: "https://127.example.com/resource")!,
            URL(string: "https://localhost.example.com/resource")!,
            URL(string: "https://local.example.com/resource")!,
            URL(string: "https://fd00.example.com/resource")!,
            URL(string: "https://fe80.example.com/resource")!,
            URL(string: "http://[::ffff:8.8.8.8]:8100/status")!,
            URL(string: "http://[fec0::1]:8100/status")!,
            URL(string: "http://[2001:db8::1]:8100/status")!,
        ]
        for url in publicURLs {
            let proxy = transport.session(for: url).configuration.connectionProxyDictionary
            XCTAssertNil(proxy, "public request \(url.absoluteString) should keep the system proxy configuration")
            let request = transport.request(method: "GET", url: url, body: nil, timeout: 10)
            XCTAssertNil(request.value(forHTTPHeaderField: "Connection"), "public request \(url.absoluteString) should not force Connection: close")
        }

        let localPhoneURLs = [
            // Loopback and 10.7.0.1 phone tunnel
            URL(string: "http://127.0.0.1:8100/status")!,
            URL(string: "http://127.0.0.2:8100/status")!,
            URL(string: "http://localhost:8100/status")!,
            URL(string: "http://sub.localhost:8100/status")!,
            URL(string: "http://[::1]:8100/status")!,
            URL(string: "http://[0000::1]:8100/status")!,
            URL(string: "http://10.7.0.1:8100/status")!,
            // IPv6 ULA tunnels (fc00::/7, including fd00::/8)
            URL(string: "http://[fd00::1]:8100/status")!,
            URL(string: "http://[fd12:3456:789a::1]:8100/status")!,
            URL(string: "http://[fc00::1]:8100/status")!,
            // Link-local IPv6 (fe80::/10), with and without zone ID
            URL(string: "http://[fe80::1]:8100/status")!,
            URL(string: "http://[febf::1]:8100/status")!,
            URL(string: "http://[fe80::1%utun3]:8100/status")!,
            URL(string: "http://[fe80::1%25en0]:8100/status")!,
            // IPv4-mapped IPv6
            URL(string: "http://[::ffff:127.0.0.1]:8100/status")!,
            URL(string: "http://[::ffff:7f00:1]:8100/status")!,
            URL(string: "http://[::ffff:10.7.0.1]:8100/status")!,
            // Bonjour .local hostnames
            URL(string: "http://iphone.local:8100/status")!,
            URL(string: "http://my-phone.local.:8100/status")!,
        ]
        for url in localPhoneURLs {
            let proxy = transport.session(for: url).configuration.connectionProxyDictionary
            XCTAssertEqual(proxy?.isEmpty, true, "local phone service \(url.absoluteString) must bypass system proxies")
            let request = transport.request(method: "GET", url: url, body: nil, timeout: 10)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Connection"), "close", "local phone service \(url.absoluteString) must send Connection: close")
        }
    }
}

/// ESP-176: the owner asks in one app (Grok Bot, or Poki's own chat), Poki works in others, and when
/// the task ends the phone is back where the owner asked, showing the reply.
final class ReturnToOriginTests: XCTestCase {
    /// The app in front as WDA reports it, moved by launch, activate and Home like on the phone.
    func phone(_ wda: FakeWDA, front: String) -> LockedBox<String> {
        let box = LockedBox(front)
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": .string(box.value), "name": .string(box.value)]]) }
        for key in ["POST /wda/apps/activate", "POST /wda/apps/launch"] {
            wda.set(key) { body in box.value = body?["bundleId"]?.string ?? box.value; return (200, ["value": .null]) }
        }
        wda.set("POST /wda/homescreen") { _ in box.value = "com.apple.springboard"; return (200, ["value": .null]) }
        return box
    }

    func testStoppedVoiceDoesNotReturnHomeOrActivateAnAppAtIdle() async {
        for start in ["com.apple.springboard", "com.example.shop"] {
            let (core, wda, _) = makeCore()
            let front = phone(wda, front: start)
            let began = now()
            let answer = await core.tool("do", arguments: #"{"actions":[{"launch":"com.apple.weather"}]}"#)
            XCTAssertFalse(answer.isError, answer.text)
            XCTAssertEqual(front.value, "com.apple.weather")
            let sent = wda.sent.count
            core.discardVoiceOrigin(startedAt: began)
            _ = await core.finishTask(ifNoLocalWorkspace: true)
            XCTAssertEqual(front.value, "com.apple.weather")
            XCTAssertFalse(wda.sent.dropFirst(sent).contains { $0 == "POST /wda/homescreen" || $0 == "POST /wda/apps/activate" })
        }
    }

    func testVoiceStopDuringLaunchDoesNotEraseTheNextTurnsReturnTarget() async {
        let (core, wda, _) = makeCore()
        let front = phone(wda, front: "com.apple.springboard")
        let began = now()
        for path in ["POST /wda/apps/activate", "POST /wda/apps/launch"] {
            wda.set(path) { [weak core] body in
                let wasHome = front.value == "com.apple.springboard"
                front.value = body?["bundleId"]?.string ?? front.value
                if wasHome { core?.discardVoiceOrigin(startedAt: began) }
                return (200, ["value": .null])
            }
        }
        _ = await core.tool("do", arguments: #"{"actions":[{"launch":"com.apple.weather"}]}"#)
        XCTAssertEqual(front.value, "com.apple.weather")
        _ = await core.tool("do", arguments: #"{"actions":[{"launch":"com.example.shop"}]}"#)
        XCTAssertEqual(front.value, "com.example.shop")
        _ = await core.finishTask(ifNoLocalWorkspace: true)
        XCTAssertEqual(front.value, "com.apple.weather", "Normal completion returns to the new turn's origin")
        XCTAssertFalse(wda.sent.contains("POST /wda/homescreen"))
    }

    func testVoiceStopPreservesAnEarlierCompletedTurnAndAnUnrelatedTask() async {
        for priorVoice in [true, false] {
            let (core, wda, _) = makeCore()
            let front = phone(wda, front: "com.example.shop")
            let request = #"{"actions":[{"launch":"com.apple.weather"}]}"#
            let began = now()
            if priorVoice {
                _ = await core.tool("do", arguments: request)
            } else {
                _ = await core.callTool("do", arguments: request, localTask: "chat")
            }
            XCTAssertEqual(front.value, "com.apple.weather")
            core.discardVoiceOrigin(startedAt: priorVoice ? now() : began)
            _ = await core.finishTask(ifNoLocalWorkspace: true)
            XCTAssertEqual(front.value, "com.example.shop")
        }
    }

    func testFinishGoesBackToTheAppTheTaskBeganIn() async {
        for (origin, startsWithLook) in [("ai.x.grok", true), ("ai.x.grok", false), ("nz.zheha.poki", true), ("com.apple.springboard", true)] {
            let (core, wda, _) = makeCore()
            let front = phone(wda, front: origin)
            if startsWithLook { _ = await core.call("look", [:]) }
            _ = await core.call("do", ["actions": [["launch": "com.apple.weather"]]])
            _ = await core.call("look", [:])
            XCTAssertEqual(front.value, "com.apple.weather", "between calls the phone stays where the work is (\(origin))")
            let done = await core.call("do", ["actions": [], "finish": true])
            XCTAssertFalse(done.isError, done.text)
            XCTAssertTrue(done.text.hasPrefix("app: com.apple.weather"), "the answer still shows the work's last screen: \(done.text)")
            XCTAssertEqual(front.value, origin, "\(origin), look first: \(startsWithLook): \(done.text)")
        }
    }

    /// One do that launches an app and finishes the task: the launched app is slow to come to the
    /// front, so the read is made again until it is (cdebb5d), and only then does the phone go back
    /// to the app the task began in (ESP-176). The answer shows the work's screen, not the origin's.
    func testALaunchThatFinishesReadsTheLaunchedAppBeforeGoingBack() async {
        let (core, wda, _) = makeCore { $0.quickRead = { false } }  // the fixed pause: the reads of a quick read would already see the app arrive
        let front = LockedBox("ai.x.grok"), pending = LockedBox<String?>(nil), lagging = LockedBox(0)
        wda.set("GET /wda/activeAppInfo") { _ in
            if let target = pending.value {
                if lagging.update({ $0 += 1; return $0 }) > 2 { front.value = target; pending.value = nil }
            }
            return (200, ["value": ["bundleId": .string(front.value), "name": .string(front.value)]])
        }
        for key in ["POST /wda/apps/activate", "POST /wda/apps/launch"] {
            wda.set(key) { body in
                let bundle = body?["bundleId"]?.string ?? front.value
                if bundle == "ai.x.grok" { front.value = bundle } else { pending.value = bundle; lagging.value = 0 }
                return (200, ["value": .null])
            }
        }
        _ = await core.call("look", [:])
        let done = await core.call("do", ["actions": [["launch": "com.apple.weather"]], "finish": true])
        XCTAssertFalse(done.isError, done.text)
        XCTAssertTrue(done.text.hasPrefix("app: com.apple.weather"), "the answer shows the launched app's screen: \(done.text)")
        XCTAssertTrue(done.text.contains("was not in front yet"), done.text)
        XCTAssertTrue(done.text.contains("finish: back in"), done.text)
        XCTAssertEqual(front.value, "ai.x.grok", "the phone ends where the task began")
    }

    func testFinishWhereTheTaskBeganSendsNothing() async {
        let (core, wda, _) = makeCore()
        _ = phone(wda, front: "ai.x.grok")
        _ = await core.call("look", [:])
        let done = await core.call("do", ["actions": [], "finish": true])
        XCTAssertFalse(done.isError, done.text)
        XCTAssertEqual(wda.bodies("POST /wda/apps/activate").count, 0)
        XCTAssertEqual(wda.sent.filter { $0 == "POST /wda/homescreen" }.count, 0)
    }

    /// Seen on the simulator: activate answers while the switch animates, and a look right after
    /// still finds the App Switcher. "back in" is said only once the app is in front.
    func testFinishSaysSoWhenTheAppDoesNotComeToTheFront() async {
        let (core, wda, _) = makeCore()
        let front = phone(wda, front: "ai.x.grok")
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["launch": "com.apple.weather"]]])
        wda.set("POST /wda/apps/activate") { _ in (200, ["value": .null]) }
        let done = await core.call("do", ["actions": [], "finish": true])
        XCTAssertEqual(front.value, "com.apple.weather")
        XCTAssertFalse(done.text.contains("finish: back in"), done.text)
        XCTAssertTrue(done.text.contains("is not in front"), done.text)
    }

    func testTheClientEndingItsSessionEndsTheTask() async throws {
        let (core, wda, _) = makeCore()
        let front = phone(wda, front: "ai.x.grok")
        func post(_ body: JSON, _ session: String?) async -> RelayResponse {
            await core.handle(RelayRequest(id: "r", method: "POST", headers: session.map { ["mcp-session-id": $0] } ?? [:], body: body.serialized()))
        }
        func delete(_ session: String) async { _ = await core.handle(RelayRequest(id: "d", method: "DELETE", headers: ["mcp-session-id": session], body: "")) }
        let initialized = await post(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]], nil)
        let session = try XCTUnwrap(initialized.headers["mcp-session-id"])
        _ = await post(["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "look", "arguments": .object([:])]], session)
        _ = await post(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "do", "arguments": ["actions": [["launch": "com.apple.weather"]]]]], session)
        await delete("another-client")
        XCTAssertEqual(front.value, "com.apple.weather", "another client's session is not this task")
        await delete(session)
        XCTAssertEqual(front.value, "ai.x.grok")
    }

    /// The app calls this before it stops an idle runner.
    func testFinishingFromTheAppGoesBackOnce() async {
        let (core, wda, _) = makeCore()
        let front = phone(wda, front: "ai.x.grok")
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["launch": "com.apple.weather"]]])
        _ = await core.finishTask()
        XCTAssertEqual(front.value, "ai.x.grok")
        front.value = "com.apple.weather"
        _ = await core.finishTask()
        XCTAssertEqual(front.value, "com.apple.weather", "the task is over: a second finish moves nothing")
    }

    /// The owner stopped the runner: a client's DELETE afterwards must not send requests to the
    /// stopped runner, whose misses would start it again.
    func testATaskDroppedWithoutSwitchingSendsNothingLater() async throws {
        let (core, wda, _) = makeCore()
        let front = phone(wda, front: "ai.x.grok")
        let initialized = await core.handle(RelayRequest(id: "i", method: "POST", headers: [:], body: (["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]] as JSON).serialized()))
        let session = try XCTUnwrap(initialized.headers["mcp-session-id"])
        _ = await core.call("do", ["actions": [["launch": "com.apple.weather"]]], session: session)
        _ = await core.finishTask(switching: false)
        let before = wda.sent.count
        _ = await core.handle(RelayRequest(id: "d", method: "DELETE", headers: ["mcp-session-id": session], body: ""))
        XCTAssertEqual(wda.sent.count, before, "\(wda.sent.suffix(3))")
        XCTAssertEqual(front.value, "com.apple.weather")
    }

    /// A task never finished (no finish, idle stop off) does not send a later task's phone back to it.
    func testACallAfterTheTaskGapStartsANewTask() async {
        let (core, wda, _) = makeCore { $0.taskGap = 0 }
        let front = phone(wda, front: "ai.x.grok")
        _ = await core.call("look", [:])
        front.value = "com.apple.weather"
        _ = await core.call("do", ["actions": [], "finish": true])
        XCTAssertEqual(front.value, "com.apple.weather")
    }
}

/// ESP-221: WeChat came to the front, but its element tree could not be read (on the phone, in-process:
/// "Error getting main window kAXError"). The runner still says which app is in front, so that app is
/// the one in front: the launch answer names it, and a tap in it is sent. Before, the failed read kept
/// Poki as the app in front, the launch was read again six times as "not in front yet", and every tap
/// was refused as a tap inside Poki, so the voice model kept saying WeChat was still opening.
final class UnreadableTreeTests: XCTestCase {
    func testAnAppWhoseTreeCannotBeReadIsStillTheAppInFront() async {
        let (core, wda, _) = makeCore()
        let front = LockedBox("nz.zheha.poki")
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": .string(front.value), "name": ""]]) }
        for key in ["POST /wda/apps/activate", "POST /wda/apps/launch"] {
            wda.set(key) { body in front.value = body?["bundleId"]?.string ?? front.value; return (200, ["value": .null]) }
        }
        let poki: JSON = ["type": "XCUIElementTypeApplication", "label": "Poki", "rect": ["x": 0, "y": 0, "width": 390, "height": 844],
                          "children": [["type": "XCUIElementTypeButton", "label": "Talk", "rect": ["x": 16, "y": 700, "width": 358, "height": 44]]]]
        wda.set("GET /source") { _ in
            front.value == "com.tencent.xin"
                ? (500, ["value": ["error": "unknown error", "message": "no element tree: Error getting main window kAXError"]])
                : (200, ["value": poki])
        }
        _ = await core.call("look", [:])

        let opened = await core.call("do", ["actions": [["launch": "com.tencent.xin"]]])
        XCTAssertTrue(opened.text.hasPrefix("app: com.tencent.xin"), opened.text)
        XCTAssertFalse(opened.text.contains("was not in front yet"), opened.text)
        XCTAssertNotNil(opened.jpeg, "the picture is the screen to go by")

        let tapped = await core.call("do", ["actions": [["tap": [200, 300]]]])
        XCTAssertFalse(tapped.text.contains(CoreConfig.ownAppRefusal), tapped.text)
        XCTAssertEqual(wda.sent.filter { $0.hasSuffix("/wda/tap") }.count, 1, tapped.text)
    }
}

/// ESP-229: on the phone, WeChat's tree failed with "Error getting main window kAXErrorServerNotFound"
/// for half an hour (no accessibility server in its process), while Settings and Poki read fine; the
/// same WeChat process read fine later. A call that opened the app and then finds no accessibility
/// server in it opens the app once more from a fresh start and reads again; a look, which opened
/// nothing, never ends an app.
final class AccessibilityServerMissingTests: XCTestCase {
    func testAnAppOpenedWithoutAnAccessibilityServerIsOpenedAgainFreshAndRead() async {
        let (core, wda, _) = makeCore()
        let front = LockedBox("nz.zheha.poki")
        let restarted = LockedBox(false)
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": .string(front.value), "name": ""]]) }
        for key in ["POST /wda/apps/activate", "POST /wda/apps/launch"] {
            wda.set(key) { body in front.value = body?["bundleId"]?.string ?? front.value; return (200, ["value": .null]) }
        }
        wda.set("POST /wda/apps/terminate") { _ in restarted.value = true; front.value = "com.apple.springboard"; return (200, ["value": .null]) }
        let rect: JSON = ["x": 0, "y": 0, "width": 390, "height": 844]
        let poki: JSON = ["type": "XCUIElementTypeApplication", "label": "Poki", "rect": rect,
                          "children": [["type": "XCUIElementTypeButton", "label": "Talk", "rect": ["x": 16, "y": 700, "width": 358, "height": 44]]]]
        let wechat: JSON = ["type": "XCUIElementTypeApplication", "label": "WeChat", "rect": rect,
                            "children": [["type": "XCUIElementTypeButton", "label": "Chats", "rect": ["x": 16, "y": 790, "width": 80, "height": 44]]]]
        wda.set("GET /source") { _ in
            guard front.value == "com.tencent.xin" else { return (200, ["value": poki]) }
            return restarted.value ? (200, ["value": wechat])
                : (500, ["value": ["error": "unknown error", "message": "no element tree: Error getting main window kAXErrorServerNotFound"]])
        }
        _ = await core.call("look", [:])

        let opened = await core.call("do", ["actions": [["launch": "com.tencent.xin"]]])
        XCTAssertTrue(opened.text.contains("\"Chats\""), opened.text)
        XCTAssertTrue(opened.text.contains("opened again from a fresh start"), opened.text)
        XCTAssertEqual(wda.sent.filter { $0.hasSuffix("/wda/apps/terminate") }.count, 1, opened.text)

        restarted.value = false
        let looked = await core.call("look", [:])
        XCTAssertTrue(looked.text.contains("kAXErrorServerNotFound"), looked.text)
        XCTAssertEqual(wda.sent.filter { $0.hasSuffix("/wda/apps/terminate") }.count, 1, "a look ends no app: \(looked.text)")
    }
}

final class LiveActivityReturnCoreTests: XCTestCase {
    func testBringBackTargetAppRefusesWhenCoreHandoffIsWaitingBeforeShellConsumesEvent() async {
        let (core, wda, _) = makeCore { $0.busyWait = 0.05 }
        let read = await core.call("look", [:])
        XCTAssertFalse(read.isError, read.text)

        let keysHold = LockedBox<(entered: Bool, continuation: CheckedContinuation<Void, Never>?)>((false, nil))
        wda.set("POST /wda/keys") { _ in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                keysHold.value = (true, continuation)
            }
            return (200, ["value": .null])
        }

        let handoffCall = Task {
            await core.call("do", ["actions": [["key": "return"], ["handoff": ["kind": "password", "text": "Sign in"]]]])
        }
        let enteredDeadline = ContinuousClock.now + .seconds(5)
        while !keysHold.value.entered || keysHold.value.continuation == nil, ContinuousClock.now < enteredDeadline {
            await Task.yield()
        }
        XCTAssertTrue(keysHold.value.entered && keysHold.value.continuation != nil)

        // Simulate the shell still having handoffText == nil and inFront == true when the step
        // transitions into handoff and releases the gate.
        let returnTask = Task {
            await core.bringBackTargetApp(why: "from the Live Activity", shouldRun: { true })
        }

        keysHold.update { state -> CheckedContinuation<Void, Never>? in
            defer { state.continuation = nil }
            return state.continuation
        }?.resume()

        let handoffResult = await handoffCall.value
        XCTAssertFalse(handoffResult.isError, handoffResult.text)
        let note = await returnTask.value
        XCTAssertNil(note, "core must refuse Live Activity return once core handoff is waiting, even before shell consumes the event")
        XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty,
                      "must not activate target app while core handoff is waiting")
    }

    func testBringBackTargetAppWaitsPastControllableBusyWaitWhenStillNeeded() async {
        let (core, wda, _) = makeCore { $0.busyWait = 0.05 }
        let initial = await core.call("look", [:])
        XCTAssertFalse(initial.isError, initial.text)

        let sourceHold = LockedBox<(shouldHold: Bool, entered: Bool, continuation: CheckedContinuation<Void, Never>?)>((true, false, nil))
        let defaultSource: JSON = ["type": "XCUIElementTypeApplication", "label": "Settings",
                                   "rect": ["x": 0, "y": 0, "width": 390, "height": 844],
                                   "children": [["type": "XCUIElementTypeButton", "label": "General",
                                                 "rect": ["x": 16, "y": 100, "width": 358, "height": 44]]]]
        wda.set("GET /source") { _ in
            let hold = sourceHold.update { state -> Bool in
                guard state.shouldHold else { return false }
                state.shouldHold = false
                return true
            }
            if hold {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    sourceHold.update { state in
                        state.entered = true
                        state.continuation = continuation
                    }
                }
            }
            return (200, ["value": defaultSource])
        }

        let slowRead = Task { await core.call("look", [:]) }
        let enteredDeadline = ContinuousClock.now + .seconds(5)
        while !sourceHold.value.entered || sourceHold.value.continuation == nil, ContinuousClock.now < enteredDeadline {
            await Task.yield()
        }
        XCTAssertTrue(sourceHold.value.entered && sourceHold.value.continuation != nil)

        let returnTask = Task {
            await core.bringBackTargetApp(why: "from the Live Activity", shouldRun: { true })
        }

        // A concurrent look proves config.busyWait (50 ms) elapsed while slowRead still holds the gate.
        let busy = await core.call("look", [:])
        XCTAssertTrue(busy.text.contains("busy:"), busy.text)

        sourceHold.update { state -> CheckedContinuation<Void, Never>? in
            defer { state.continuation = nil }
            return state.continuation
        }?.resume()
        let readResult = await slowRead.value
        XCTAssertFalse(readResult.isError, readResult.text)

        let note = await returnTask.value
        XCTAssertNotNil(note)
        XCTAssertEqual(wda.bodies("POST /wda/apps/activate").compactMap { $0["bundleId"]?.string }, ["com.apple.Preferences"])
    }
}
