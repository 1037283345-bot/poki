import XCTest

final class VoiceSettingsUITests: XCTestCase {
    private func openSettings() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-pokiScreen", "details", "-pokiDetailsSample", "YES",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let settings = app.buttons["details.voice"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        if !settings.isHittable { app.swipeUp() }
        settings.tap()
        XCTAssertTrue(app.buttons["voice.mode.fast"].waitForExistence(timeout: 5))
        return app
    }

    func testModeCardsSwitchTheAvailableModelControls() {
        let app = openSettings()
        let fast = app.buttons["voice.mode.fast"]
        let standard = app.buttons["voice.mode.standard"]
        let startedFast = fast.isSelected
        fast.tap()
        let execution = app.buttons["voice.executionModel"]
        XCTAssertTrue(execution.waitForExistence(timeout: 5))
        XCTAssertTrue(fast.isSelected)
        XCTAssertFalse(standard.isSelected)
        execution.tap()
        XCTAssertTrue(app.navigationBars["Execution Model"].waitForExistence(timeout: 5))
        app.navigationBars["Execution Model"].buttons["Done"].tap()

        standard.tap()
        XCTAssertTrue(app.buttons["voice.liveModel"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["voice.speaker"].exists)
        XCTAssertTrue(standard.isSelected)
        XCTAssertFalse(fast.isSelected)
        XCTAssertFalse(execution.exists)
        if startedFast { fast.tap() }
    }

    func testChangingTranscriptionServiceClearsTheUnsavedKey() {
        let app = openSettings()
        let fast = app.buttons["voice.mode.fast"]
        let startedFast = fast.isSelected
        fast.tap()
        let provider = app.buttons["voice.fast.transcriptionProvider"]
        let soniox = app.buttons["voice.fast.provider.soniox"]
        let bailian = app.buttons["voice.fast.provider.bailian"]
        let system = app.buttons["voice.fast.provider.system"]
        provider.tap()
        XCTAssertTrue(soniox.waitForExistence(timeout: 5))
        let original = [soniox, bailian, system].first { $0.isSelected }
        XCTAssertNotNil(original)
        soniox.tap()

        let field = app.secureTextFields["voice.sonioxKey.field"]
        let edit = app.buttons["voice.sonioxKey.edit"]
        if edit.exists { edit.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("draft")
        XCTAssertTrue(app.buttons["voice.sonioxKey.save"].isEnabled)
        provider.tap()
        bailian.tap()
        XCTAssertTrue(app.textFields["voice.fast.bailian.workspaceField"].waitForExistence(timeout: 5))
        let change = app.buttons["voice.fast.bailian.editKey"]
        if change.exists { change.tap() }
        XCTAssertFalse(app.buttons["voice.fast.bailian.saveKey"].isEnabled)
        provider.tap()
        soniox.tap()
        if edit.exists { edit.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["voice.sonioxKey.save"].isEnabled)
        provider.tap()
        original?.tap()
        if !startedFast { app.buttons["voice.mode.standard"].tap() }
    }
}
