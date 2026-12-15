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
        showFooter(app, "Off by default. Quit and reopen Poki", "01 Computer Preparation")
        showFooter(app, "Off by default. ask_poki", "02 Agents")
        showFooter(app, "On by default. Apps by Name", "03 Speed")

        let quick = app.switches["Quick Requests"]
        reveal(app, quick)
        XCTAssertEqual(quick.value as? String, "0")
        showFooter(app, "Off by default. In text chat", "04 Quick Requests")
        showFooter(app, "Taps and types directly from Poki", "05 In-process automation")
        showFooter(app, "Tap Start, leave the app", "06 Background Hold")
        showFooter(app, "1. Turn Wi-Fi off and tap Start", "07 Cellular Connection Test")

        app.terminate()
        app.launch()
        XCTAssertTrue(prepared.waitForExistence(timeout: 10))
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
        showFooter(app, "Show Poki a task in one app.", "08 Let Poki learn off")

        let teachingControl = teach.switches.firstMatch
        XCTAssertTrue(teachingControl.isHittable)
        teachingControl.tap()
        XCTAssertEqual(teach.value as? String, "1")
        showFooter(app, "Open the chosen app for up to 30 seconds.", "09 Short demonstration")
        let longer = app.buttons["10 minutes"]
        reveal(app, longer)
        longer.tap()
        showFooter(app, "Poki checks the chosen app every 15 seconds", "10 Longer learning")
    }

    private func showFooter(_ app: XCUIApplication, _ prefix: String, _ name: String) {
        let text = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
        reveal(app, text)
        record(app, name)
    }

    private func reveal(_ app: XCUIApplication, _ element: XCUIElement) {
        let bounds = app.frame
        func inView() -> Bool {
            guard element.exists, element.isHittable else { return false }
            let frame = element.frame
            return frame.minY > bounds.minY + 110 && frame.maxY < bounds.maxY - 18
        }
        for attempt in 0..<24 where !inView() {
            let towardTop = element.exists ? element.frame.minY <= bounds.minY + 110 : attempt >= 16
            let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.51))
            let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.69))
            let (start, end) = towardTop ? (upper, lower) : (lower, upper)
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        XCTAssertTrue(inView(), "Not fully visible: \(element)")
    }

    private func record(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
