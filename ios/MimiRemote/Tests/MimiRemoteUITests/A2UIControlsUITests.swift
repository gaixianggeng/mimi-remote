import XCTest

final class A2UIControlsUITests: XCTestCase {
    private func launch(_ flags: [String], dark: Bool = false, large: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-seed-store-ui", "--debug-html-existing-draft",
                               "-app.language", "zh-Hans", "-appearance.theme.mode", dark ? "dark" : "light"] + flags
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

    private func input(_ app: XCUIApplication) -> String {
        let composer = app.descendants(matching: .any)["composer.textInput"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        return composer.value as? String ?? ""
    }

    private func tap(_ app: XCUIApplication, _ suffix: String, line: UInt = #line) {
        let button = app.buttons["conversation.controls." + suffix].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10), "Missing control \(suffix)", line: line)
        button.tap()
    }

    private func tapNearTopEdge(_ app: XCUIApplication, _ suffix: String, line: UInt = #line) {
        let button = app.buttons["conversation.controls." + suffix].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 8), line: line)
        XCTAssertGreaterThanOrEqual(button.frame.height, 44, line: line)
        XCTAssertGreaterThanOrEqual(button.frame.width, 44, line: line)
        button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
    }

    func testCodexSelectAdjustRefreshCompareAndQuoteInPlace() {
        let app = launch(["--debug-html-codex", "--debug-inline-controls"])
        XCTAssertTrue(app.descendants(matching: .any)["composer.textInput"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["conversation.controls.open"].waitForExistence(timeout: 6))
        XCTAssertEqual(input(app), "保留原草稿")
        let slider = app.sliders["conversation.controls.slider.duration"].firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 8))
        XCTAssertFalse(app.webViews.firstMatch.exists)
        capture(app, "02-inline")
        tap(app, "option.plan.1")
        slider.adjust(toNormalizedSliderPosition: 2.0 / 11.0)
        let value = app.staticTexts["conversation.controls.value.duration"].firstMatch
        XCTAssertEqual(value.label, "15")
        XCTAssertEqual(input(app), "保留原草稿")
        capture(app, "03-edited")
        tap(app, "open")
        XCTAssertTrue(slider.waitForNonExistence(timeout: 3))
        capture(app, "01-collapsed")
        tap(app, "open")
        XCTAssertTrue(slider.waitForExistence(timeout: 3))
        XCTAssertEqual(value.label, "15")
        tap(app, "refresh")
        tapNearTopEdge(app, "compare")
        XCTAssertTrue(app.buttons["conversation.versions.done"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["B · 快捷切换时长"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["B · 快捷切换和暂停"].firstMatch.exists)
        capture(app, "04-comparison")
        app.buttons["conversation.versions.done"].tap()
        tap(app, "refresh")
        let keep = app.buttons["conversation.controls.keep.duration"].firstMatch
        XCTAssertTrue(keep.waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["conversation.controls.review"].firstMatch.isEnabled)
        capture(app, "05-conflict")
        keep.tap()
        tap(app, "review")
        let summary = app.staticTexts["conversation.controls.summary"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 4))
        XCTAssertTrue(summary.label.contains("方案 B"))
        XCTAssertTrue(summary.label.contains("15"))
        capture(app, "06-review")
        app.buttons["JSON"].firstMatch.tap()
        XCTAssertTrue(summary.label.contains(#""value":["方案 B"]"#))
        capture(app, "07-json")
        let comment = app.descendants(matching: .any)["conversation.controls.comment"].firstMatch
        XCTAssertTrue(comment.waitForExistence(timeout: 4))
        comment.tap()
        comment.typeText("Keep the timer visible.")
        tap(app, "append")
        XCTAssertTrue(summary.waitForNonExistence(timeout: 4))
        let draft = input(app)
        XCTAssertTrue(draft.hasPrefix("保留原草稿\n"))
        XCTAssertTrue(draft.contains(#""value":["方案 B"]"#))
        XCTAssertTrue(draft.contains(#""value":15"#))
        XCTAssertTrue(draft.hasSuffix("\nKeep the timer visible."))
        XCTAssertFalse(draft.contains("surfaceId"))
        capture(app, "08-draft")
    }

    func testClaudeDarkPanelCancelAndResetDoNotEditDraft() {
        let app = launch(["--debug-html-claude", "--debug-inline-controls"], dark: true, large: true)
        tap(app, "option.plan.1")
        capture(app, "09-claude-dark")
        tap(app, "review")
        tap(app, "cancel")
        XCTAssertEqual(input(app), "保留原草稿")
        tapNearTopEdge(app, "reset")
        tap(app, "review")
        let summary = app.staticTexts["conversation.controls.summary"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 4))
        XCTAssertTrue(summary.label.contains("方案 A"))
        tap(app, "append")
        XCTAssertTrue(summary.waitForNonExistence(timeout: 5))
        XCTAssertTrue(input(app).contains("选择方案 · 方案 A"))
    }

    func testAgyShortcutIsVisibleEditableAndSeparateFromSelection() {
        let app = launch(["--debug-inline-controls"])
        tap(app, "option.plan.1")
        XCTAssertEqual(input(app), "保留原草稿")
        app.buttons["composer.addContent"].firstMatch.tap()
        let shortcuts = app.buttons["composer.shortcuts"].firstMatch
        XCTAssertTrue(shortcuts.waitForExistence(timeout: 5))
        shortcuts.tap()
        let prompt = app.buttons["composer.controls.prompt"].firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        capture(app, "10-shortcut")
        prompt.tap()
        let draft = input(app)
        XCTAssertTrue(draft.hasPrefix("保留原草稿\n"))
        XCTAssertTrue(draft.contains("options.a2ui.jsonl"))
        XCTAssertTrue(draft.contains("createSurface"))
        capture(app, "11-prompt")
    }

    func testInlineStateSurvivesRotationAndScrollingIntoEarlierHistory() {
        let app = launch(["--debug-html-codex", "--debug-inline-controls", "--debug-html-long-history"])
        tap(app, "option.plan.1")
        let slider = app.sliders["conversation.controls.slider.duration"].firstMatch
        XCTAssertTrue(slider.wait(for: \.isHittable, toEqual: true, timeout: 6))
        let value = app.staticTexts["conversation.controls.value.duration"].firstMatch
        XCTAssertEqual(value.label, "25")
        // Drag horizontally inside the long, vertically scrolling timeline.
        // The sample has 11 divisions from 5 to 60 minutes.
        let start = slider.coordinate(withNormalizedOffset: CGVector(dx: 4.0 / 11.0, dy: 0.5))
        let end = slider.coordinate(withNormalizedOffset: CGVector(dx: 2.0 / 11.0, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        XCTAssertTrue(value.wait(for: \.label, toEqual: "15", timeout: 3))
        let device = XCUIDevice.shared
        let orientation = device.orientation
        defer { device.orientation = orientation.isLandscape ? orientation : .portrait }
        device.orientation = .landscapeLeft
        let landscape = NSPredicate { _, _ in app.frame.width > app.frame.height }
        let rotated = XCTNSPredicateExpectation(predicate: landscape, object: app)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 6), .completed)
        XCTAssertEqual(value.label, "15")
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: 0.20))
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: 0.70))
        for _ in 0..<4 where slider.exists && slider.isHittable {
            upper.press(forDuration: 0.05, thenDragTo: lower)
        }
        XCTAssertFalse(slider.exists && slider.isHittable)
        let tail = app.buttons["conversation.returnToTail"].firstMatch
        XCTAssertTrue(tail.waitForExistence(timeout: 5))
        tail.tap()
        XCTAssertTrue(tail.waitForNonExistence(timeout: 6))
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        XCTAssertEqual(value.label, "15")
        tap(app, "review")
        let summary = app.staticTexts["conversation.controls.summary"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 4))
        XCTAssertTrue(summary.label.contains("方案 B"))
        XCTAssertTrue(summary.label.contains("15"))
    }

    func testInvalidPanelDoesNotExposeRawDataOrOfferToQuote() {
        let app = launch(["--debug-inline-controls", "--debug-controls-invalid"])
        XCTAssertTrue(app.staticTexts["conversation.controls.problem"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["conversation.controls.review"].exists)
        XCTAssertFalse(app.webViews.firstMatch.exists)
        XCTAssertEqual(input(app), "保留原草稿")
        capture(app, "12-invalid")
    }

    func testChangedHTMLFileCanCompareStaticVersions() {
        let app = launch(["--debug-html-claude", "--debug-html-revision"])
        let web = app.webViews["conversation.html.inline.web"].firstMatch
        XCTAssertTrue(web.staticTexts["25:00"].firstMatch.waitForExistence(timeout: 15))
        let menu = app.buttons["conversation.html.inline.more"].firstMatch
        menu.tap()
        let compare = app.buttons["conversation.html.inline.compare"].firstMatch
        XCTAssertFalse(compare.exists)
        app.buttons["conversation.html.inline.refresh"].firstMatch.tap()
        XCTAssertTrue(web.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 8))
        menu.tap()
        XCTAssertTrue(compare.waitForExistence(timeout: 5))
        compare.tap()
        let done = app.buttons["conversation.versions.done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 6))
        let picker = app.segmentedControls["conversation.versions.mode"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 4))
        let previous = app.buttons["conversation.versions.previous"].firstMatch
        let current = app.buttons["conversation.versions.current"].firstMatch
        XCTAssertTrue(previous.isHittable && current.isHittable)
        capture(app, "13-html-comparison")
        previous.tap()
        let focus = app.images["conversation.versions.focus"].firstMatch
        XCTAssertTrue(focus.waitForExistence(timeout: 3))
        XCTAssertEqual(focus.label, "上次查看")
        picker.buttons["当前画面"].tap()
        XCTAssertEqual(focus.label, "当前画面")
        picker.buttons["并排"].tap()
        XCTAssertTrue(current.waitForExistence(timeout: 3))
        done.tap()
        XCTAssertTrue(web.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["conversation.agyHTML.close"].exists)
        XCTAssertEqual(input(app), "保留原草稿")
    }
}
