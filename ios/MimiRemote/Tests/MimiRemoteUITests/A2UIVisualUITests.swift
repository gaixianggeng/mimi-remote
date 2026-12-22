import XCTest

final class A2UIVisualUITests: XCTestCase {
    private func launch(_ flags: [String], large: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-seed-store-ui", "--debug-html-existing-draft",
                               "-app.language", "zh-Hans", "-appearance.theme.mode", large ? "dark" : "light"] + flags
        if large { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"] }
        app.launch()
        addTeardownBlock { app.terminate() }
        return app
    }

    private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func element(_ app: XCUIApplication, _ id: String, line: UInt = #line) -> XCUIElement {
        let target = app.descendants(matching: .any)[id].firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 10), "Missing \(id)", line: line)
        return target
    }

    private func tap(_ app: XCUIApplication, _ id: String, line: UInt = #line) {
        let target = element(app, id, line: line)
        XCTAssertTrue(target.isHittable, id, line: line)
        XCTAssertGreaterThanOrEqual(target.frame.height, 43.5, id, line: line)
        target.tap()
    }

    private func waitForValue(_ element: XCUIElement, _ text: String, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            (element.value as? String)?.contains(text) == true
        }, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 6), .completed, text, line: line)
    }

    private let ring = "conversation.visual.ring.dial"
    private let toggle = "conversation.visual.toggle.clock"
    private let short = "conversation.visual.preset.quick.0"
    private let planB = "conversation.controls.option.plan.1"

    func testCodexClockTicksPausesResumesAndQuotesOnlyReviewedValues() {
        let app = launch(["--debug-agy-html-preview-fixture", "--debug-html-codex", "--debug-a2ui-focus"])
        let dial = element(app, ring)
        waitForValue(dial, "25:00")
        XCTAssertFalse(app.webViews.firstMatch.exists)
        XCTAssertFalse(app.buttons[short].exists)
        capture(app, "01-initial")
        tap(app, planB)
        tap(app, short)
        waitForValue(dial, "15:00")
        capture(app, "02-presets")
        tap(app, toggle)
        waitForValue(dial, "14:")
        XCTAssertFalse(app.buttons[short].firstMatch.isEnabled)
        capture(app, "03-running")
        tap(app, toggle)
        waitForValue(dial, "已暂停")
        let stopped = dial.value as? String
        XCTAssertTrue(stopped?.contains("14:") == true)
        tap(app, "conversation.controls.open")
        XCTAssertTrue(dial.waitForNonExistence(timeout: 4))
        tap(app, "conversation.controls.open")
        XCTAssertTrue(dial.waitForExistence(timeout: 5))
        XCTAssertEqual(dial.value as? String, stopped)
        tap(app, "conversation.controls.refresh")
        XCTAssertTrue(app.buttons["conversation.controls.compare"].waitForExistence(timeout: 6))
        XCTAssertEqual(dial.value as? String, stopped)
        tap(app, "conversation.controls.compare")
        _ = element(app, "conversation.versions.done")
        capture(app, "04-versions")
        app.buttons["conversation.versions.done"].tap()
        tap(app, "conversation.controls.review")
        let summary = element(app, "conversation.controls.summary").label
        XCTAssertTrue(summary.contains("方案 B"))
        XCTAssertTrue(summary.contains("15 分钟"))
        XCTAssertTrue(summary.contains("已暂停"))
        XCTAssertFalse(summary.contains("urn:mimi"))
        capture(app, "05-review")
        app.buttons["conversation.controls.append"].tap()
        XCTAssertTrue(app.buttons["conversation.controls.append"].waitForNonExistence(timeout: 5))
        let draft = element(app, "composer.textInput").value as? String
        XCTAssertTrue(draft?.hasPrefix("保留原草稿") == true)
        XCTAssertTrue(draft?.contains(summary) == true)
        capture(app, "06-draft")
        tap(app, toggle)
        waitForValue(dial, "计时中")
        let beforeCollapse = dial.value as? String
        tap(app, "conversation.controls.open")
        XCTAssertTrue(dial.waitForNonExistence(timeout: 4))
        tap(app, "conversation.controls.open")
        waitForValue(dial, "计时中")
        let advanced = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let value = dial.value as? String else { return false }
            return value.contains("计时中") && value != beforeCollapse
        }, object: dial)
        XCTAssertEqual(XCTWaiter.wait(for: [advanced], timeout: 5), .completed)
        tap(app, "conversation.visual.reset.clock")
        waitForValue(dial, "15:00")
        tap(app, "conversation.controls.reset")
        waitForValue(dial, "25:00")
    }

    func testProgressUsesTheSameGraphicComponentsWithASliderAndNoTimer() {
        let app = launch(["--debug-agy-html-preview-fixture", "--debug-html-claude", "--debug-a2ui-progress"])
        let indicator = element(app, "conversation.visual.ring.indicator")
        waitForValue(indicator, "70%")
        XCTAssertFalse(app.buttons[toggle].exists)
        XCTAssertFalse(app.webViews.firstMatch.exists)
        capture(app, "07-progress")
        tap(app, "conversation.visual.preset.targets.3")
        waitForValue(indicator, "100%")
        let slider = element(app, "conversation.controls.slider.checks")
        slider.adjust(toNormalizedSliderPosition: 0.5)
        waitForValue(indicator, "50%")
        XCTAssertEqual(element(app, "conversation.controls.value.checks").label, "20")
        capture(app, "08-progress-adjusted")
        tap(app, "conversation.controls.review")
        XCTAssertTrue(element(app, "conversation.controls.summary").label.contains("20"))
    }

    func testGalleryKeepsTheHTMLExampleAndDoesNotReuseItsWebViewForNative() {
        let app = launch(["--debug-intelligent-ui-samples"])
        let dial = element(app, ring)
        XCTAssertFalse(app.webViews.firstMatch.exists)
        capture(app, "09-gallery-native")
        app.buttons["HTML"].firstMatch.tap()
        let web = app.webViews["conversation.html.inline.web"].firstMatch
        XCTAssertTrue(web.staticTexts["25:00"].firstMatch.waitForExistence(timeout: 16))
        XCTAssertFalse(dial.exists)
        web.descendants(matching: .any)["方案 B"].firstMatch.tap()
        web.descendants(matching: .any)["15 分钟"].firstMatch.tap()
        XCTAssertTrue(web.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 5))
        capture(app, "10-gallery-html")
        app.buttons["原生"].firstMatch.tap()
        XCTAssertTrue(dial.waitForExistence(timeout: 10))
        XCTAssertTrue(web.waitForNonExistence(timeout: 5))
    }

    func testAgyDarkLargeTypeAndVisibleShortcut() {
        let app = launch(["--debug-agy-html-preview-fixture", "--debug-a2ui-focus"], large: true)
        tap(app, planB)
        tap(app, short)
        waitForValue(element(app, ring), "15:00")
        capture(app, "11-dark")
        app.buttons["composer.addContent"].firstMatch.tap()
        element(app, "composer.shortcuts").tap()
        element(app, "composer.controls.visualPrompt").tap()
        let draft = element(app, "composer.textInput").value as? String
        XCTAssertTrue(draft?.hasPrefix("保留原草稿") == true)
        XCTAssertTrue(draft?.contains("scene.a2ui.jsonl") == true)
        XCTAssertTrue(draft?.contains("urn:mimi:visuals:1") == true)
        XCTAssertTrue(draft?.contains("Countdown") == true)
    }
}
