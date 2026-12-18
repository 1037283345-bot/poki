import XCTest
@testable import PokiCore

/// A tap on a switch goes to where the switch is drawn, which is not always its frame's centre.
final class SwitchTapTests: XCTestCase {
    private func ref(_ text: String, _ name: String) -> Int? {
        let pattern = #"(?m)^\s*(\d+) Switch ""# + NSRegularExpression.escapedPattern(for: name)
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return Int(text[range])
    }

    private func tapped(_ wda: FakeWDA) -> (x: Double, y: Double)? {
        guard let body = wda.bodies("POST /wda/tap").last, let x = body["x"]?.double, let y = body["y"]?.double else { return nil }
        return (x, y)
    }

    /// A SwiftUI Toggle in a List, as the simulator lists it: a Switch the size of the row holding
    /// the Switch that is drawn at its trailing end. The row's centre toggles nothing.
    func testASwiftUIToggleRowIsTappedOnTheSwitchInsideIt() async throws {
        let (core, wda, _) = makeCore()
        wda.tree([
            Node("Button", "SUIButton", [16, 97, 370, 52]),
            Node("Switch", "SUIToggle", [16, 149, 370, 52], [Node("Switch", nil, [305, 161, 63, 28], value: "0")], value: "0"),
        ])
        let look = await core.call("look", [:])
        let row = try XCTUnwrap(ref(look.text, "SUIToggle"), look.text)
        let result = await core.call("do", ["actions": [["tap": .number(Double(row))]]])
        XCTAssertFalse(result.isError, result.text)
        let p = try XCTUnwrap(tapped(wda), result.text)
        XCTAssertEqual(p.x, 336.5, accuracy: 0.6, result.text)
        XCTAssertEqual(p.y, 175, accuracy: 0.6, result.text)
        XCTAssertTrue(result.text.contains("(where the switch is drawn inside its frame)"), result.text)
    }

    /// A UISwitch stretched by a stack view: its frame is the row's width, and it draws at its own
    /// size at the leading end (the fixture's "Switch", whose centre tap did nothing).
    func testAStretchedSwitchIsTappedAtItsLeadingEnd() async throws {
        let (core, wda, _) = makeCore()
        wda.tree([
            Node("Button", "Push level 2", [16, 241, 358, 30]),
            Node("Switch", "Switch", [16, 275, 358, 28], value: "0"),
        ])
        let look = await core.call("look", [:])
        let stretched = try XCTUnwrap(ref(look.text, "Switch"), look.text)
        let result = await core.call("do", ["actions": [["tap": .number(Double(stretched))]]])
        XCTAssertFalse(result.isError, result.text)
        let p = try XCTUnwrap(tapped(wda), result.text)
        XCTAssertTrue(p.x > 16 && p.x < 16 + 51, "tapped at x \(p.x): \(result.text)")
        XCTAssertEqual(p.y, 289, accuracy: 0.6, result.text)
    }

    /// A switch listed at its own size keeps its centre, and the answer has nothing to add.
    func testASwitchOfItsOwnSizeIsTappedAtItsCentre() async throws {
        let (core, wda, _) = makeCore()
        wda.tree([
            Node("StaticText", "Airplane Mode", [16, 161, 200, 28]),
            Node("Switch", "Airplane Mode", [305, 161, 63, 28], value: "0"),
        ])
        let look = await core.call("look", [:])
        let own = try XCTUnwrap(ref(look.text, "Airplane Mode"), look.text)
        let result = await core.call("do", ["actions": [["tap": .number(Double(own))]]])
        XCTAssertFalse(result.isError, result.text)
        let p = try XCTUnwrap(tapped(wda), result.text)
        XCTAssertEqual(p.x, 336.5, accuracy: 0.6, result.text)
        XCTAssertEqual(p.y, 175, accuracy: 0.6, result.text)
        XCTAssertFalse(result.text.contains("where the switch is drawn"), result.text)
    }
}
