import XCTest

final class A2UIP0GalleryUITests: XCTestCase {
    func testFormTouchTargetsReviewAppendCancelAndConflictFlows() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--debug-a2ui-p0-gallery",
            "--debug-a2ui-existing-draft",
            "-app.language", "en",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-appearance.theme.mode", "light",
        ]
        app.launch()
        defer { app.terminate() }

        let primaryCard = app.descendants(matching: .any)["a2ui.card.0"].firstMatch
        XCTAssertTrue(primaryCard.waitForExistence(timeout: 12))

        // 验证单选 chip、多选 checkbox 与主操作按钮的命中区均 ≥ 44×44pt（修正上游 59×34pt 问题）。
        let deviceChip = primaryCard.buttons["Physical iPad"].firstMatch
        let unitRow = primaryCard.buttons["Unit tests"].firstMatch
        let uiRow = primaryCard.buttons["UI smoke"].firstMatch
        let reviewButton = primaryCard.buttons["a2ui.card.review.0"].firstMatch
        XCTAssertTrue(deviceChip.waitForExistence(timeout: 6))
        XCTAssertTrue(unitRow.waitForExistence(timeout: 6))
        XCTAssertTrue(reviewButton.waitForExistence(timeout: 6))
        XCTAssertGreaterThanOrEqual(deviceChip.frame.width, 44)
        XCTAssertGreaterThanOrEqual(deviceChip.frame.height, 44)
        XCTAssertGreaterThanOrEqual(unitRow.frame.width, 44)
        XCTAssertGreaterThanOrEqual(unitRow.frame.height, 44)
        XCTAssertGreaterThanOrEqual(reviewButton.frame.height, 44)

        retainScreenshot(app, as: "a2ui-p0-gallery-light")

        // 1. 修改单选并清空多选（验证多选允许为空）。
        deviceChip.tap()
        unitRow.tap()
        uiRow.tap()

        // 2. 打开预览检查文本/JSON 视图，取消必须保持原草稿与附件不变。
        scrollUntilHittable(reviewButton, in: app)
        reviewButton.tap()

        let summary = app.staticTexts["a2ui.review.summary"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 6))
        XCTAssertTrue(summary.label.contains("Target runtime: Physical iPad"))
        XCTAssertTrue(summary.label.contains("Verification checks: None selected"))

        let jsonSegment = app.segmentedControls["a2ui.review.format"].buttons["JSON"].firstMatch
        XCTAssertTrue(jsonSegment.waitForExistence(timeout: 4))
        jsonSegment.tap()
        XCTAssertTrue(summary.label.contains("\"frameworkPicker\": \"device\""))
        XCTAssertTrue(summary.label.contains("\"featuresPicker\": []"))

        app.buttons["a2ui.review.cancel"].firstMatch.tap()
        XCTAssertTrue(summary.waitForNonExistence(timeout: 6))

        let draftText = app.staticTexts["a2ui.debug.draftText"].firstMatch
        let attachmentCount = app.staticTexts["a2ui.debug.attachmentCount"].firstMatch
        scrollToTop(in: app)
        XCTAssertEqual(draftText.label, "Keep existing reply draft")
        XCTAssertEqual(attachmentCount.label, "1 attachment")

        // 3. 重新打开预览，追加备注并确认加入草稿，保留既有草稿文本与附件。
        scrollUntilHittable(reviewButton, in: app)
        reviewButton.tap()
        XCTAssertTrue(summary.waitForExistence(timeout: 6))
        let noteField = app.descendants(matching: .any)["a2ui.review.comment"].firstMatch
        XCTAssertTrue(noteField.waitForExistence(timeout: 4))
        noteField.tap()
        noteField.typeText("Proceed with iPad.")
        app.buttons["a2ui.review.append"].firstMatch.tap()
        XCTAssertTrue(summary.waitForNonExistence(timeout: 6))

        scrollToTop(in: app)
        XCTAssertTrue(draftText.label.contains("Keep existing reply draft"))
        XCTAssertTrue(draftText.label.contains("Target runtime: Physical iPad"))
        XCTAssertTrue(draftText.label.contains("Proceed with iPad."))
        XCTAssertEqual(attachmentCount.label, "1 attachment")

        // 4. 选项重排无冲突保留用户选择。
        let reorderButton = app.buttons["a2ui.debug.scenario.reorder"].firstMatch
        scrollUntilHittable(reorderButton, in: app)
        reorderButton.tap()
        XCTAssertFalse(app.descendants(matching: .any)["a2ui.conflict.frameworkPicker"].exists)
        scrollUntilHittable(deviceChip, in: app)
        XCTAssertTrue(deviceChip.isSelected)

        // 5. 默认值冲突阻止预览，选择 Keep mine 解决冲突后恢复可预览。
        let defaultConflictButton = app.buttons["a2ui.debug.scenario.defaultConflict"].firstMatch
        scrollUntilHittable(defaultConflictButton, in: app)
        defaultConflictButton.tap()

        let keepMine = app.buttons["a2ui.conflict.keep.frameworkPicker"].firstMatch
        scrollUntilHittable(keepMine, in: app)
        XCTAssertFalse(reviewButton.isEnabled)
        XCTAssertFalse(deviceChip.isEnabled)
        keepMine.tap()
        XCTAssertTrue(keepMine.waitForNonExistence(timeout: 5))
        XCTAssertTrue(reviewButton.isEnabled)
        XCTAssertTrue(deviceChip.isEnabled)

        // 6. 相同 surfaceId 两张卡完全隔离，互不串态。
        let cardA = app.descendants(matching: .any)["a2ui.card.1"].firstMatch
        let cardB = app.descendants(matching: .any)["a2ui.card.2"].firstMatch
        let cardAProd = cardA.buttons["Production"].firstMatch
        let cardBStaging = cardB.buttons["Staging"].firstMatch
        let cardBProd = cardB.buttons["Production"].firstMatch
        scrollUntilHittable(cardAProd, in: app)
        cardAProd.tap()
        XCTAssertTrue(cardAProd.isSelected)
        scrollUntilHittable(cardBStaging, in: app)
        XCTAssertTrue(cardBStaging.isSelected)
        XCTAssertFalse(cardBProd.isSelected)

        // 7. 畸形载荷安全降级展示。
        let fallbackCard = app.descendants(matching: .any)["a2ui.card.fallback.3"].firstMatch
        scrollUntilExists(fallbackCard, in: app)
        XCTAssertTrue(fallbackCard.exists)
    }

    func testDarkAppearanceGalleryScreenshot() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--debug-a2ui-p0-gallery",
            "--debug-a2ui-existing-draft",
            "-app.language", "en",
            "-AppleLanguages", "(en)",
            "-AppleLocale", "en_US",
            "-appearance.theme.mode", "dark",
        ]
        app.launch()
        defer { app.terminate() }

        let primaryCard = app.descendants(matching: .any)["a2ui.card.0"].firstMatch
        XCTAssertTrue(primaryCard.waitForExistence(timeout: 12))
        retainScreenshot(app, as: "a2ui-p0-gallery-dark")
    }

    private func scrollUntilHittable(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<8 {
            if element.exists && element.isHittable {
                return
            }
            app.swipeUp()
        }
        for _ in 0..<8 {
            if element.exists && element.isHittable {
                return
            }
            app.swipeDown()
        }
        XCTAssertTrue(element.waitForExistence(timeout: 4), "Expected element to appear: \(element)")
    }

    private func scrollUntilExists(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<10 {
            if element.exists {
                return
            }
            app.swipeUp()
        }
        XCTAssertTrue(element.waitForExistence(timeout: 4), "Expected element to appear: \(element)")
    }

    private func scrollToTop(in app: XCUIApplication) {
        for _ in 0..<6 {
            if app.staticTexts["a2ui.debug.draftText"].isHittable {
                return
            }
            app.swipeDown()
        }
    }

    private func retainScreenshot(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
