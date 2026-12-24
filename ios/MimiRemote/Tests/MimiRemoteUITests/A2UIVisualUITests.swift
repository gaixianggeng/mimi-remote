import XCTest

final class A2UIVisualUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchGallery() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN",
            "--debug-intelligent-ui-samples",
        ]
        app.launch()
        XCTAssertTrue(app.segmentedControls["demo.samples"].waitForExistence(timeout: 12))
        return app
    }

    func testNativeMountainTimerPresetsStartPauseAndAppendDraft() {
        let app = launchGallery()
        XCTAssertTrue(app.otherElements["conversation.visual.canvas"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["conversation.visual.toggle.clock"].exists)

        let planB = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "方案 B")).firstMatch
        XCTAssertTrue(planB.waitForExistence(timeout: 5))
        planB.tap()

        let preset15 = app.buttons["conversation.visual.preset.quick.0"]
        XCTAssertTrue(preset15.waitForExistence(timeout: 5))
        preset15.tap()

        let toggle = app.buttons["conversation.visual.toggle.clock"]
        toggle.tap()
        XCTAssertTrue(app.buttons["conversation.visual.toggle.clock"].label.contains("暂停"))
        retainScreenshot(app, as: "a2ui-visual-mountain-timer")
        toggle.tap()
        XCTAssertTrue(app.buttons["conversation.visual.toggle.clock"].label.contains("继续"))

        let review = app.buttons["a2ui.card.review.0"]
        XCTAssertTrue(review.waitForExistence(timeout: 5))
        review.tap()
        XCTAssertTrue(app.staticTexts["a2ui.review.summary"].waitForExistence(timeout: 5))
        app.buttons["a2ui.review.append"].tap()

        let draft = app.staticTexts["demo.draftPreview"]
        XCTAssertTrue(draft.waitForExistence(timeout: 5))
        XCTAssertTrue(draft.label.contains("方案 B"))
    }

    func testProgressTabPresetUpdatesProgressRing() {
        let app = launchGallery()
        let progressTab = app.segmentedControls["demo.samples"].buttons["进度"]
        XCTAssertTrue(progressTab.waitForExistence(timeout: 5))
        progressTab.tap()

        let preset20 = app.buttons["conversation.visual.preset.targets.1"]
        XCTAssertTrue(preset20.waitForExistence(timeout: 8))
        preset20.tap()

        let ring = app.otherElements["conversation.visual.ring.indicator"]
        XCTAssertTrue(ring.waitForExistence(timeout: 5))
        XCTAssertTrue((ring.value as? String)?.contains("50") == true)
        retainScreenshot(app, as: "a2ui-visual-progress-ring")
    }

    func testGallerySwitchesAcrossFormAndHTMLTabs() {
        let app = launchGallery()
        let segments = app.segmentedControls["demo.samples"]

        segments.buttons["表单"].tap()
        XCTAssertTrue(app.buttons["a2ui.card.review.0"].waitForExistence(timeout: 8))

        segments.buttons["HTML"].tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
    }

    private func retainScreenshot(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
