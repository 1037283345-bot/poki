import XCTest
@testable import PokiCore

/// A tap by text outside a path is refused, and the refusal says where a text target goes.
final class TextTargetHintTests: XCTestCase {
    func testATapByTextOutsideAPathIsToldToUseAPath() async {
        let (core, wda, _) = makeCore()
        _ = await core.call("look", [:])
        for target: JSON in ["General", ["contains": "General"], ["label": "General"]] {
            let result = await core.call("do", ["actions": [["tap": target]]])
            XCTAssertTrue(result.isError, result.text)
            XCTAssertTrue(result.text.contains(#"{"actions":[{"path":{"goal":"Open General settings","steps":[{"tap":"General"}]}}]}"#), result.text)
        }
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 0)
    }

    func testAMalformedTargetKeepsThePlainRefusal() async {
        let (core, wda, _) = makeCore()
        _ = await core.call("look", [:])
        for target: JSON in [["row": 2], ["label": 42], ["contains": 42]] {
            let result = await core.call("do", ["actions": [["tap": target]]])
            XCTAssertTrue(result.isError, result.text)
            XCTAssertTrue(result.text.contains("a target is a number, [x, y], {ref} or {x, y}"), result.text)
            XCTAssertFalse(result.text.contains("Open General settings"), result.text)
        }
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 0)
    }
}
