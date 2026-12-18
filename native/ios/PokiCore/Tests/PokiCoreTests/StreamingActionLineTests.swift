import XCTest
@testable import PokiCore

final class StreamingActionLineTests: XCTestCase {
    func testStreamTextGuardDeduplicatesReordersResumesAndDetectsDivergence() {
        var guardState = StreamTextGuard()
        // Out-of-order chunk waits for earlier offset, then drains in order.
        XCTAssertEqual(guardState.feed(StreamDelta(text: " 33\n", offset: 3, attempt: 0)), "")
        XCTAssertEqual(guardState.reordered, 1)
        XCTAssertEqual(guardState.missingCount, 1)
        XCTAssertEqual(guardState.feed(StreamDelta(text: "tap", offset: 0, attempt: 0)), "tap 33\n")
        XCTAssertEqual(guardState.missingCount, 0)
        // Duplicate chunk dropped.
        XCTAssertEqual(guardState.feed(StreamDelta(text: "tap", offset: 0, attempt: 0)), "")
        XCTAssertEqual(guardState.repeats, 1)
        // Retry (attempt 1) with matching prefix emits only the new tail.
        XCTAssertEqual(guardState.feed(StreamDelta(text: "tap 33\nback\n", offset: 0, attempt: 1)), "back\n")
        XCTAssertEqual(guardState.restarts, 1)
        XCTAssertNil(guardState.diverged)

        // Retry (attempt 2) with conflicting lines flags divergence and emits nothing.
        XCTAssertEqual(guardState.feed(StreamDelta(text: "tap 99\n", offset: 0, attempt: 2)), "")
        XCTAssertNotNil(guardState.diverged)
        // Further chunks after divergence are ignored.
        XCTAssertEqual(guardState.feed(StreamDelta(text: "back\n", offset: 7, attempt: 2)), "")
    }

    func testSingleLineParserStreamsIncrementallyIgnoresPostDoneAndRejectsMalformedLines() {
        var parser = SingleLineActionParser()
        // Partial line produces nothing until newline arrives.
        XCTAssertEqual(parser.feed("tap "), [])
        let first = parser.feed("33\nswipe up short\n")
        XCTAssertEqual(first.count, 2)
        guard first.count == 2 else { return }
        if case .action(_, let act1, let desc1) = first[0] {
            XCTAssertEqual(act1["tap"]?.int, 33)
            XCTAssertNil(desc1)
        } else {
            XCTFail("Expected tap 33 action")
        }
        if case .action(_, let act2, _) = first[1] {
            XCTAssertEqual(act2["swipe"]?["direction"]?.string, "up")
            XCTAssertEqual(act2["swipe"]?["distance"]?.string, "short")
        } else {
            XCTFail("Expected swipe up short action")
        }

        // Target description syntax (@"...") is captured for LocalTreeMatcher resolution,
        // and `scroll down` maps to finger swipe `"up"`.
        let named = parser.feed("tap @\"Continue button\"\nscroll down\n")
        XCTAssertEqual(named.count, 2)
        if named.count == 2 {
            if case .action(_, _, let desc) = named[0] {
                XCTAssertEqual(desc, "Continue button")
            } else {
                XCTFail("Expected target description action")
            }
            if case .action(_, let scrollAct, _) = named[1] {
                XCTAssertEqual(scrollAct["swipe"]?["direction"]?.string, "up")
                XCTAssertEqual(scrollAct["swipe"]?["distance"]?.string, "scroll")
            } else {
                XCTFail("Expected scroll down -> swipe up action")
            }
        }

        // Malformed line is rejected rather than guessed.
        let bad = parser.feed("teleport 999\n")
        XCTAssertEqual(bad.count, 1)
        if case .rejected = bad[0] {
            // expected
        } else {
            XCTFail("Unknown verb must be rejected")
        }

        // `done` ends the turn; any lines after `done` are ignored.
        let tail = parser.feed("done \"Opened General\"\ntap 44\n")
        XCTAssertEqual(tail.count, 1)
        XCTAssertTrue(parser.doneSeen)
        if case .done(_, let summary) = tail[0] {
            XCTAssertEqual(summary, "Opened General")
        } else {
            XCTFail("Expected done line")
        }
        XCTAssertEqual(parser.flush(), [])
    }
}
