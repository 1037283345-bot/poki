import XCTest
@testable import PokiCore

/// The elements of a screen that is still animating can already be final (a page sliding in lists its
/// rows at their resting frames from the first read), so two reads that agree do not say the screen
/// is at rest. The picture has to hold still as well.
final class SettleStillnessTests: XCTestCase {
    private static let before = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 600, width: 360, height: 120)) }
    private static let settled = PictureSketchTests.png {
        $0.fill(CGRect(x: 20, y: 100, width: 360, height: 120))
        $0.fill(CGRect(x: 20, y: 300, width: 200, height: 60))
    }
    /// Frames of a transition: each differs from the one before it and from both ends.
    private static let moving: [Data] = [80, 240, 400].map { x in
        PictureSketchTests.png { $0.fill(CGRect(x: x, y: 380, width: 300, height: 300)) }
    }

    private func app(_ rows: [String]) -> JSON {
        let children: [JSON] = rows.enumerated().map { index, row in
            ["type": "XCUIElementTypeButton", "label": .string(row), "rect": ["x": 16, "y": .number(Double(100 + index * 60)), "width": 358, "height": 44], "children": []]
        }
        return ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]
    }

    /// The screen moves for `seconds` after the latest tap; `shots` counts the pictures taken.
    private func pictures(_ wda: FakeWDA, tapAt: LockedBox<Date?>, moves seconds: Double) {
        let shots = LockedBox(0)
        wda.set("GET /screenshot") { _ in
            guard let tapped = tapAt.value else { return (200, ["value": .string(Self.before.base64EncodedString())]) }
            guard Date().timeIntervalSince(tapped) < seconds else { return (200, ["value": .string(Self.settled.base64EncodedString())]) }
            let n = shots.update { $0 += 1; return $0 }
            return (200, ["value": .string(Self.moving[n % Self.moving.count].base64EncodedString())])
        }
    }

    func testATapIsNotAnsweredWithAPictureOfTheScreenStillMoving() async {
        XCTAssertFalse(Self.moving.map(\.count).contains(Self.settled.count))
        let (core, wda, _) = makeCore()
        let tapAt = LockedBox<Date?>(nil)
        let rows = app(["General", "Privacy"]), pushed = app(["About", "Software Update"])
        wda.set("GET /source") { _ in (200, ["value": tapAt.value == nil ? rows : pushed]) }
        pictures(wda, tapAt: tapAt, moves: 0.15)
        wda.set("POST /wda/tap") { _ in
            tapAt.value = Date()
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["tap": 1]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("Button \"About\""), result.text)
        XCTAssertTrue(result.text.contains("read after"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(Self.settled.count)".utf8), result.text)
    }

    func testTheNextTapOfABatchWaitsForTheScreenToHoldStill() async {
        let (core, wda, _) = makeCore()
        let tapAt = LockedBox<Date?>(nil)
        let sentWhileMoving = LockedBox(false)
        let taps = LockedBox(0)
        let rows = app(["Show alert", "Cancel"]), shown = app(["Show alert", "Cancel", "Pick one"])
        wda.set("GET /source") { _ in (200, ["value": tapAt.value == nil ? rows : shown]) }
        pictures(wda, tapAt: tapAt, moves: 0.3)
        wda.set("POST /wda/tap") { _ in
            let n = taps.update { $0 += 1; return $0 }
            if n == 1 {
                tapAt.value = Date()
            } else if let first = tapAt.value, Date().timeIntervalSince(first) < 0.3 {
                sentWhileMoving.value = true
            }
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["tap": 1], ["tap": 2]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(taps.value, 2, result.text)
        XCTAssertFalse(sentWhileMoving.value, "the second tap went out while the first one's screen was still moving: \(result.text)")
    }

    func testALaunchWithASlowTreeSettlesOnOneReadWhenThePictureHeldStillUnderIt() async {
        let (core, wda, _) = makeCore()
        let launched = LockedBox(false)
        let sourcesAfterLaunch = LockedBox(0)
        let rows = app(["General", "Privacy"])
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.Preferences", "name": "Settings"]]) }
        wda.set("POST /wda/apps/activate") { _ in
            launched.value = true
            return (200, ["value": .null])
        }
        wda.set("GET /source") { _ in
            if launched.value {
                sourcesAfterLaunch.update { $0 += 1 }
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            return (200, ["value": rows])
        }
        wda.set("GET /screenshot") { _ in (200, ["value": .string(Self.settled.base64EncodedString())]) }

        let result = await core.call("do", ["actions": [["launch": "com.apple.Preferences"]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("Button \"General\""), result.text)
        XCTAssertFalse(result.text.contains("paused"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(Self.settled.count)".utf8), result.text)
        XCTAssertEqual(sourcesAfterLaunch.value, 1, "a read the picture held still under is not taken again: \(result.text)")
    }
}
