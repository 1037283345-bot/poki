import XCTest
@testable import Poki

@MainActor
final class BackgroundKeeperTests: XCTestCase {
    func testKeepAliveWaitsUntilForegroundHandoffIsClaimedOrCancelled() async throws {
        let keeper = BackgroundKeeper()
        let entry = PokiEntry.shared
        defer { entry.cancelTalkRecovery() }
        var restarts = 0
        for claim in [true, false] {
            keeper.beginRecordingIntent()
            try await entry.requestTalkRecovery {}
            keeper.endRecordingIntent()
            guard case .recoverTalk(let id) = entry.take() else { return XCTFail("Missing handoff") }
            await keeper.scheduleAudioRecovery(wait: {}, recover: { restarts += 1 }).value
            XCTAssertEqual(restarts, 0)
            if claim { XCTAssertTrue(entry.claimTalkRecovery(id)) }
            else { XCTAssertTrue(entry.cancelTalkRecovery()) }
            await keeper.scheduleAudioRecovery(wait: {}, recover: { restarts += 1 }).value
            XCTAssertEqual(restarts, 1)
            restarts = 0
        }
    }

    func testOverlappingRecordingIntentsBlockPlaybackRecoveryUntilBothReturn() async {
        let keeper = BackgroundKeeper()
        var restarted = false
        keeper.beginRecordingIntent()
        keeper.beginRecordingIntent()
        keeper.pauseAudio()
        keeper.resumeAudio()
        keeper.endRecordingIntent()
        await keeper.scheduleAudioRecovery(wait: {}, recover: { restarted = true }).value
        XCTAssertFalse(restarted)
        keeper.endRecordingIntent()
        await keeper.scheduleAudioRecovery(wait: {}, recover: { restarted = true }).value
        XCTAssertTrue(restarted)
    }

    func testPausingAudioDuringRecoveryPreventsRestart() async {
        let keeper = BackgroundKeeper()
        var restarted = false
        let recovery = keeper.scheduleAudioRecovery(wait: {
            keeper.pauseAudio()
        }, recover: {
            restarted = true
        })

        await recovery.value
        XCTAssertFalse(restarted)
    }

    func testStoppingWithoutOtherHoldersCancelsRecovery() async {
        let keeper = BackgroundKeeper()
        var restarted = false
        let recovery = keeper.scheduleAudioRecovery(wait: {
            keeper.stop()
        }, recover: {
            restarted = true
        })

        await recovery.value
        XCTAssertFalse(restarted)
    }

    func testRecoveryRunsWhenAudioIsNotPaused() async {
        let keeper = BackgroundKeeper()
        var restarted = false
        let recovery = keeper.scheduleAudioRecovery(wait: {}, recover: {
            restarted = true
        })

        await recovery.value
        XCTAssertTrue(restarted)
    }
}
