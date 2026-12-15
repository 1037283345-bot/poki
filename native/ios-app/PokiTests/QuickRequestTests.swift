import PokiCore
import XCTest
@testable import Poki

final class QuickRequestTests: XCTestCase {
    func testOnlyAnExactAppNameOrVersionQuestionMatches() {
        XCTAssertEqual(QuickRequest.match("Open Photos"), .open("com.apple.mobileslideshow"))
        XCTAssertEqual(QuickRequest.match("打开设置"), .open("com.apple.Preferences"))
        XCTAssertEqual(QuickRequest.match("打開行事曆"), .open("com.apple.mobilecal"))
        XCTAssertEqual(QuickRequest.match("What's my iOS version?"), .version)
        XCTAssertEqual(QuickRequest.match("查看系統版本"), .version)
        for text in ["Open", "Launch unknown app", "Open Settings and go to General", "Open Photos?",
                     "Don’t open Photos", "Open Messages and reply OK", "Open com.apple.Preferences",
                     "Open Photos\nActually stop", "Find my iOS version and send it", "Open About in Settings"] {
            XCTAssertNil(QuickRequest.match(text), text)
        }
    }

    func testOnlyFreshForegroundEvidenceCanConfirmAnOpen() {
        let bundle = "com.apple.Preferences"
        func verified(_ app: String?, failed: Bool = false, waiting: Bool = false, denied: Bool = false, locked: Bool = false) -> Bool {
            QuickRequest.verified(bundle, after: .init(text: "Opened Settings.", jpeg: nil, isError: failed,
                                                    waitingForOwner: waiting, automationAuthorizationDeclined: denied,
                                                    manualUnlockRequired: locked, readApp: app))
        }
        XCTAssertTrue(verified(bundle))
        XCTAssertFalse(verified(nil))
        XCTAssertFalse(verified("com.apple.springboard"))
        XCTAssertFalse(verified(bundle, failed: true))
        XCTAssertFalse(verified(bundle, waiting: true))
        XCTAssertFalse(verified(bundle, denied: true))
        XCTAssertFalse(verified(bundle, locked: true))
    }
}
