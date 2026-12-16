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

    func testAgyPreviewCloseRemainsOutsideWebContentAfterPinchZoom() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--debug-agy-html-preview-fixture", "--debug-agy-html-inline-only", "--debug-agy-html-zoom-probe",
            "--debug-seed-store-ui", "-app.language", "zh-Hans"
        ]
        app.launch()
        defer { app.terminate() }

        let card = app.buttons["预览 preview.html"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        card.tap()
        let preview = app.webViews["conversation.agyHTML.web"].firstMatch
        let close = app.buttons["conversation.agyHTML.close"]
        let probe = preview.textFields["Preview zoom"].firstMatch
        let initial = try XCTUnwrap(waitForZoom(probe) { abs($0 - 1) < 0.05 }, "初次打开应显示实际网页缩放")
        retainScreenshot(app, as: "01-zoom-default")
        XCTAssertTrue(close.isHittable)
        let initialCloseFrame = close.frame
        XCTAssertLessThanOrEqual(initialCloseFrame.maxY, preview.frame.minY)

        let zoomed = try XCTUnwrap(pinch(preview, probe: probe, scale: 2.5, velocity: 1) {
            $0 > initial + 0.15
        }, "需实际放大网页")
        retainScreenshot(app, as: "02-zoom-in")
        XCTAssertTrue(close.isHittable, "放大后仍可点关闭")

        let restored = try XCTUnwrap(pinch(preview, probe: probe, scale: 0.3, velocity: -0.5) {
            $0 < zoomed - 0.15 && abs($0 - initial) < 0.08
        }, "需实际缩回初始缩放")
        print("HTML visual viewport scale: \(initial) → \(zoomed) → \(restored)")
        retainScreenshot(app, as: "03-zoom-restored")
        XCTAssertTrue(close.isHittable, "缩小后仍可点关闭")
        XCTAssertEqual(close.frame.midY, initialCloseFrame.midY, accuracy: 2)
        XCTAssertLessThanOrEqual(close.frame.maxY, preview.frame.minY)
        close.tap()

        XCTAssertTrue(preview.waitForNonExistence(timeout: 5))
        XCTAssertTrue(card.isHittable)
        retainScreenshot(app, as: "04-returned-to-same-conversation")
        card.tap()
        XCTAssertNotNil(waitForZoom(probe) { abs($0 - initial) < 0.05 })
        XCTAssertTrue(close.isHittable)
        let switchPlan = preview.buttons["Switch to B"].firstMatch
        XCTAssertTrue(switchPlan.waitForExistence(timeout: 5))
        switchPlan.tap()
        XCTAssertTrue(preview.staticTexts["Plan B visible"].firstMatch.waitForExistence(timeout: 5))
        retainScreenshot(app, as: "05-reopened-and-switched")
        close.tap()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 5))
        XCTAssertTrue(card.isHittable)
    }

    private func pinch(
        _ preview: XCUIElement, probe: XCUIElement, scale: CGFloat, velocity: CGFloat,
        matching: @escaping (Double) -> Bool
    ) -> Double? {
        for _ in 0..<3 {
            preview.pinch(withScale: scale, velocity: velocity)
            if let zoom = waitForZoom(probe, timeout: 2, matching: matching) {
                return zoom
            }
        }
        return nil
    }

    private func waitForZoom(
        _ probe: XCUIElement, timeout: TimeInterval = 8, matching: @escaping (Double) -> Bool
    ) -> Double? {
        var matched: Double?
        let predicate = NSPredicate { _, _ in
            guard probe.exists, let value = probe.value as? String, let number = Double(value),
                  number.isFinite, matching(number) else { return false }
            matched = number
            return true
        }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: probe)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed ? matched : nil
    }

    private func retainScreenshot(_ app: XCUIApplication, as name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
