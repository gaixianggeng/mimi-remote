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

    func testLinkedAccentsStayLocalWhenSelectionAndTintChange() {
        for mode in ["light", "dark"] {
            let app = XCUIApplication()
            app.launchArguments = [
                "--debug-a2ui-p0-gallery", "--debug-a2ui-accents",
                "-app.language", "en", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                "-appearance.theme.mode", mode, "-appearance.theme.preset", "codex",
            ]
            app.launch()
            defer { app.terminate() }
            let first = app.descendants(matching: .any)["a2ui.card.1"].firstMatch
            let second = app.descendants(matching: .any)["a2ui.card.2"].firstMatch
            // 官方组件容器会覆盖选项标识，按卡片范围和用户能读到的标签查找。
            let choice = first.buttons["75%"].firstMatch
            let task = first.buttons["Design"].firstMatch
            let ring = first.otherElements["conversation.visual.ring.dial"].firstMatch
            let checklist = first.otherElements["conversation.visual.ring.items"].firstMatch
            XCTAssertTrue(choice.waitForExistence(timeout: 12))
            XCTAssertGreaterThanOrEqual(choice.frame.height, 44)
            XCTAssertGreaterThanOrEqual(task.frame.height, 44)
            XCTAssertEqual(ring.label, "progress")
            XCTAssertEqual(checklist.label, "tasks")
            choice.tap()
            choice.tap()
            XCTAssertTrue(choice.isSelected)
            XCTAssertTrue((ring.value as? String)?.contains("75") == true)
            XCTAssertTrue(second.buttons["25%"].firstMatch.isSelected)
            task.tap()
            XCTAssertFalse(task.isSelected)
            XCTAssertEqual(checklist.value as? String, "0%")
            XCTAssertTrue(second.buttons["Design"].firstMatch.isSelected)
            task.tap()
            XCTAssertTrue(task.isSelected)
            XCTAssertEqual(checklist.value as? String, "50%")
            retainScreenshot(app, as: "a2ui-local-accents-\(mode)")

            let restore = app.buttons["a2ui.debug.accent.theme"]
            XCTAssertGreaterThanOrEqual(restore.frame.height, 44)
            // 点文字上方的留白，验证整个标签区域都能触发恢复主题。
            restore.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
            XCTAssertTrue(choice.waitForExistence(timeout: 5))
            XCTAssertTrue(choice.isSelected)
            XCTAssertTrue((ring.value as? String)?.contains("75") == true)
            XCTAssertTrue(second.buttons["25%"].firstMatch.isSelected)
            retainScreenshot(app, as: "a2ui-restored-theme-\(mode)")
            first.buttons["a2ui.card.review.1"].firstMatch.tap()
            let summary = app.staticTexts["a2ui.review.summary"]
            XCTAssertTrue(summary.waitForExistence(timeout: 5))
            XCTAssertTrue(summary.label.contains("75%"))
            XCTAssertFalse(summary.label.contains("#B3583B"))
            retainScreenshot(app, as: "a2ui-review-\(mode)")
            app.buttons["a2ui.review.cancel"].tap()
            XCTAssertTrue(summary.waitForNonExistence(timeout: 5))
            XCTAssertTrue(choice.isSelected)
        }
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
