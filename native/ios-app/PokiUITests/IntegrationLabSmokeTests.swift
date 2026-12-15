import XCTest

final class IntegrationLabSmokeTests: XCTestCase {
    func testFreshLabOptionsAndPreparedTeaching() throws {
        try XCTSkipUnless(Bundle.main.bundleIdentifier?.hasPrefix("nz.zheha.poki.lab.") == true)
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "nz.zheha.poki.lab")
        app.launchArguments = ["-pokiScreen", "testing", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let prepared = app.switches["testing.computerPrepared"]
        XCTAssertTrue(prepared.waitForExistence(timeout: 15))
        XCTAssertEqual(prepared.value as? String, "0")
        XCTAssertFalse(app.switches["Let Poki learn"].exists)
        record(app, "Computer Preparation off")

        let quick = app.switches["Quick Requests"]
        for _ in 0..<3 where !quick.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(quick.isHittable)
        XCTAssertEqual(quick.value as? String, "0")
        record(app, "Quick Requests off")

        for _ in 0..<3 where !prepared.isHittable {
            app.swipeDown()
        }
        let control = prepared.switches.firstMatch
        XCTAssertTrue(control.isHittable)
        for _ in 0..<2 where prepared.value as? String == "0" {
            control.tap()
        }
        XCTAssertEqual(prepared.value as? String, "1")
        app.terminate()
        app.launch()
        let teach = app.switches["Let Poki learn"]
        XCTAssertTrue(teach.waitForExistence(timeout: 10))
        XCTAssertEqual(prepared.value as? String, "1")
        XCTAssertEqual(teach.value as? String, "0")
        XCTAssertTrue(app.staticTexts["Show Poki a task in one app. Review the steps before saving a skill or memory."].exists)
        record(app, "Let Poki learn off")
    }

    private func record(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
