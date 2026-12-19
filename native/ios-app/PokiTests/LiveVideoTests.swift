import XCTest
@testable import Poki

@MainActor
final class LiveVideoTests: XCTestCase {
    func testOnlyAcceptedInboundH264VideoEnablesSharing() {
        let audio = "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=sendrecv\r\n"
        let video = "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=rtpmap:96 H264/90000\r\na=recvonly\r\n"
        XCTAssertTrue(LiveVideo.acceptsVideo(audio + video))
        XCTAssertFalse(LiveVideo.acceptsVideo(audio))
        XCTAssertFalse(LiveVideo.acceptsVideo(audio + video.replacingOccurrences(of: "video 9", with: "video 0")))
        XCTAssertFalse(LiveVideo.acceptsVideo(audio + video.replacingOccurrences(of: "recvonly", with: "inactive")))
        XCTAssertFalse(LiveVideo.acceptsVideo(audio + video.replacingOccurrences(of: "H264", with: "VP8")))
    }

    func testUnavailableVideoNeverStartsAndStoppingInvalidatesPendingFrames() async {
        let video = LiveVideo()
        let generation = video.generation
        await video.start(.screen)
        XCTAssertNil(video.sharing)
        video.stop()
        XCTAssertNotEqual(generation, video.generation)
    }
}
