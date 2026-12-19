import XCTest
@testable import Poki

@MainActor
final class VoiceSignalGateTests: XCTestCase {
    private func input(_ text: String) -> VoiceSignalGate.Input {
        .init(transcript: text, task: "Book a table", recent: "Poki: When?")
    }

    func testPartialNoiseCanBecomeARequest() async {
        let gate = VoiceSignalGate { $0.transcript == "今晚新闻" ? 0.99 : 0.1 }
        let partial = await gate.observe(input("今晚新闻"), final: false).shouldDrop()
        XCTAssertTrue(partial)
        let final = await gate.observe(input("今晚新闻帮我录一下"), final: true).shouldDrop()
        XCTAssertFalse(final)
    }

    func testRepeatRecoversAndSealedDecisionsRemainIndependent() async {
        let gate = VoiceSignalGate { _ in 0.95 }
        let first = gate.observe(input("Order two"), final: true)
        let rejected = await first.shouldDrop()
        XCTAssertTrue(rejected)
        gate.boundary()
        let repeated = await gate.observe(input("order TWO!"), final: true).shouldDrop()
        XCTAssertFalse(repeated)
        XCTAssertEqual(first.dropped, true)
    }

    func testUncertainInvalidAndDelayedScoresFailOpen() async {
        for score: Double? in [nil, -1, .nan, 1.1, 0.94] {
            let gate = VoiceSignalGate { _ in score }
            let drop = await gate.observe(input("For six"), final: true).shouldDrop()
            XCTAssertFalse(drop)
        }
        let gate = VoiceSignalGate { _ in
            try? await Task.sleep(for: .seconds(2))
            return 1
        }
        let first = gate.observe(input("For"), final: false)
        let final = gate.observe(input("For six"), final: true)
        XCTAssertEqual(first.dropped, false)
        let drop = await final.shouldDrop()
        XCTAssertFalse(drop)
        gate.boundary()
        XCTAssertNil(gate.current)
    }
}
