import XCTest

final class AgyHTMLPreviewUITests: XCTestCase {
    func testAgyCardOpensStyledInteractivePageAndOrdinaryHTMLStillUsesQuickLook() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        app.launch()
        defer { app.terminate() }

        let card = app.buttons["预览 preview.html"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        let visibleText = app.textViews.allElementsBoundByIndex.flatMap { [$0.label, $0.value as? String ?? ""] }
        XCTAssertTrue(visibleText.contains { $0.contains("下面可以直接切换方案对比") })
        XCTAssertFalse(visibleText.contains { $0.contains("<agent-embed") })
        retainScreenshot(app, as: "01-message-file-card")

        card.tap()
        let preview = app.webViews["conversation.agyHTML.web"].firstMatch
        let planA = preview.staticTexts["Plan A visible"].firstMatch
        XCTAssertTrue(planA.waitForExistence(timeout: 20))
        XCTAssertTrue(preview.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Theme: ")).allElementsBoundByIndex
            .contains { ["Theme: light", "Theme: dark"].contains($0.label) })
        XCTAssertTrue(preview.staticTexts["Tailwind: applied"].firstMatch.waitForExistence(timeout: 8))
        retainScreenshot(app, as: "02-styled-artifact")

        preview.buttons["Switch to B"].firstMatch.tap()
        let planB = preview.staticTexts["Plan B visible"].firstMatch
        XCTAssertTrue(planB.waitForExistence(timeout: 4))
        preview.links["Leave preview"].firstMatch.tap()
        XCTAssertTrue(planB.exists)
        retainScreenshot(app, as: "03-plan-b-after-tap")

        app.buttons["conversation.agyHTML.close"].tap()
        XCTAssertTrue(card.isHittable)
        app.buttons["预览 ordinary.html"].tap()
        let quickLook = app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"]
        XCTAssertTrue(quickLook.waitForExistence(timeout: 6))
        XCTAssertFalse(preview.exists)
        quickLook.tap()
    }

    func testAgyPreviewUsesDarkThemeWithInlineInteraction() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--debug-agy-html-preview-fixture", "--debug-agy-html-inline-only", "--debug-seed-store-ui",
            "-app.language", "zh-Hans", "-appearance.theme.mode", "dark"
        ]
        app.launch()
        defer { app.terminate() }
        let card = app.buttons["预览 preview.html"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        card.tap()
        let preview = app.webViews["conversation.agyHTML.web"].firstMatch
        XCTAssertTrue(preview.staticTexts["Theme: dark"].firstMatch.waitForExistence(timeout: 10))
        preview.buttons["Switch to B"].firstMatch.tap()
        XCTAssertTrue(preview.staticTexts["Plan B visible"].firstMatch.waitForExistence(timeout: 4))
        retainScreenshot(app, as: "04-dark-artifact")
    }

    private func retainScreenshot(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
