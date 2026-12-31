import XCTest

final class AgyHTMLPreviewUITests: XCTestCase {
    func testFailedCommandReviewsOnlyVisibleOutputAndReturnsToExistingDraft() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-html-failed-command",
                               "--debug-html-existing-draft", "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        app.launch()
        defer { app.terminate() }
        let button = app.buttons["引用失败输出"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 12))
        button.tap()
        let editor = app.textViews["conversation.output.excerpt"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        XCTAssertTrue((editor.value as? String)?.contains("Expected 15 minutes") == true)
        retainScreenshot(app, as: "40-quote-output")
        app.buttons["conversation.output.append"].tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 6))
        let composer = app.descendants(matching: .any)["composer.textInput"].firstMatch
        let text = try XCTUnwrap(composer.value as? String)
        XCTAssertTrue(text.contains("保留原草稿") && text.contains("7") && text.contains("Expected 15 minutes"))
        XCTAssertFalse(app.buttons["composer.attachment.remove"].exists)
    }

    func testLargePreviewRendersItsLastScriptAndKeepsSelectionWhenEnlarged() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-html-codex",
                               "--debug-html-bytes", "1336509", "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        app.launch()
        defer { app.terminate() }
        let inline = app.webViews["conversation.html.inline.web"].firstMatch
        let plan = inline.descendants(matching: .any)["方案 B"].firstMatch
        XCTAssertTrue(plan.waitForExistence(timeout: 15))
        plan.tap()
        inline.descendants(matching: .any)["15 分钟"].firstMatch.tap()
        app.buttons["conversation.html.inline.expand"].tap()
        let enlarged = app.webViews["conversation.agyHTML.web"].firstMatch
        XCTAssertTrue(enlarged.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 6))
        app.buttons["conversation.agyHTML.close"].tap()
        XCTAssertTrue(inline.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 6))
    }

    func testReadingModeLeavesWebButtonsUsableAndRestoresToolsWithoutReloading() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-html-codex",
                               "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        app.launch()
        defer { app.terminate() }
        let expand = app.buttons["conversation.html.inline.expand"]
        XCTAssertTrue(expand.waitForExistence(timeout: 15))
        expand.tap()
        let web = app.webViews["conversation.agyHTML.web"].firstMatch
        let close = app.buttons["conversation.agyHTML.close"]
        let hide = app.buttons["conversation.html.hideTools"]
        let show = app.buttons["conversation.html.showTools"]
        let quote = app.buttons["conversation.html.quote"]
        XCTAssertTrue(web.staticTexts["25:00"].firstMatch.waitForExistence(timeout: 6))
        let withTools = web.frame.height
        hide.tap()
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        XCTAssertFalse(quote.exists)
        XCTAssertTrue(close.isHittable && show.isHittable)
        XCTAssertLessThanOrEqual(show.frame.maxY, web.frame.minY + 1)
        XCTAssertGreaterThan(web.frame.height, withTools)
        web.descendants(matching: .any)["方案 B"].firstMatch.tap()
        web.descendants(matching: .any)["15 分钟"].firstMatch.tap()
        XCTAssertTrue(web.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 4))
        show.tap()
        XCTAssertTrue(quote.waitForExistence(timeout: 5) && quote.isHittable)
        XCTAssertTrue(app.buttons["conversation.html.annotate"].isHittable)
        XCTAssertTrue(web.staticTexts["15:00"].firstMatch.exists)
        hide.tap()
        XCTAssertTrue(show.waitForExistence(timeout: 5))
        close.tap()
        let inline = app.webViews["conversation.html.inline.web"].firstMatch
        XCTAssertTrue(inline.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 6))
    }

    func testSizeLimitsHideRetryButTemporaryFailureCanRecover() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let base = ["--debug-agy-html-preview-fixture", "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        defer { app.terminate() }
        for provider in ["--debug-html-codex", "--debug-html-claude"] {
            app.launchArguments = base + [provider, "--debug-html-bytes", "2097153"]
            app.launch()
            XCTAssertTrue(app.staticTexts["交互预览最多支持 2 MiB。请让助手缩小文件，或在电脑上打开。"].waitForExistence(timeout: 15))
            XCTAssertFalse(app.buttons["conversation.html.inline.retry"].exists)
            XCTAssertFalse(app.webViews.firstMatch.exists)
            app.buttons["conversation.html.inline.more"].tap()
            XCTAssertTrue(app.buttons["conversation.html.inline.collapse"].waitForExistence(timeout: 4))
            XCTAssertFalse(app.buttons["conversation.html.inline.refresh"].exists)
            app.terminate()
        }
        app.launchArguments = base + ["--debug-html-codex", "--debug-html-legacy-limit"]
        app.launch()
        XCTAssertTrue(app.staticTexts["文件超过电脑端的预览上限。旧版最多支持 1 MiB，请更新电脑端 Mimi 或在电脑上打开。"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["conversation.html.inline.retry"].exists)
        app.terminate()
        app.launchArguments = base + ["--debug-html-codex", "--debug-html-offline-once"]
        app.launch()
        let retry = app.buttons["conversation.html.inline.retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 15))
        retry.tap()
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["25:00"].firstMatch.waitForExistence(timeout: 12))
    }

    func testMissingModuleExplainsTheLimitationAndLeavesTheDraftAlone() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-html-claude",
                               "--debug-html-missing-module", "--debug-html-existing-draft",
                               "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["页面依赖外部资源或桌面组件，请在电脑上打开。"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.webViews.firstMatch.exists)
        XCTAssertFalse(app.buttons["conversation.html.quote"].exists)
        XCTAssertTrue(app.buttons["conversation.html.inline.retry"].exists)
        XCTAssertFalse(app.buttons["conversation.agyHTML.close"].exists)
        let composer = app.descendants(matching: .any)["composer.textInput"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "保留原草稿")
    }

    func testClaudeLocalLinkQuotesTheInteractiveScreenAndKeepsSystemPreview() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-html-claude",
                               "--debug-seed-store-ui", "-app.language", "zh-Hans", "-appearance.theme.mode", "light"]
        app.launch()
        defer { app.terminate() }
        let web = app.webViews["conversation.html.inline.web"].firstMatch
        XCTAssertTrue(web.descendants(matching: .any)["方案 B"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["预览 timer.html"].firstMatch.exists)
        XCTAssertFalse(app.buttons["conversation.agyHTML.close"].exists)
        retainScreenshot(app, as: "20-claude-file")
        web.descendants(matching: .any)["方案 B"].firstMatch.tap()
        web.descendants(matching: .any)["15 分钟"].firstMatch.tap()
        XCTAssertTrue(web.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 3))
        retainScreenshot(app, as: "21-claude-preview")
        app.buttons["conversation.html.inline.expand"].tap()
        let large = app.webViews["conversation.agyHTML.web"].firstMatch
        XCTAssertTrue(large.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["conversation.agyHTML.close"].tap()
        XCTAssertTrue(web.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 6))
        app.buttons["conversation.html.inline.quote"].tap()
        XCTAssertTrue(app.buttons["conversation.html.append"].waitForExistence(timeout: 6))
        app.buttons["conversation.html.append"].tap()
        XCTAssertTrue(web.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["composer.attachment.remove"].waitForExistence(timeout: 4))
        let composer = app.descendants(matching: .any)["composer.textInput"].firstMatch
        XCTAssertTrue((composer.value as? String)?.contains("timer.html") == true)
        retainScreenshot(app, as: "22-claude-draft")
    }

    func testCodexHistoryCarouselControlsAndStateSurviveReopeningBeforeAnnotation() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-html-codex",
                               "--debug-seed-store-ui", "-app.language", "zh-Hans", "-appearance.theme.mode", "light"]
        app.launch()
        defer { app.terminate() }
        let card = app.buttons["conversation.html.inline.expand"].firstMatch
        let inline = app.webViews["conversation.html.inline.web"].firstMatch
        XCTAssertTrue(inline.staticTexts["25:00"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["conversation.agyHTML.close"].exists)
        let timerHeight = inline.frame.height
        retainScreenshot(app, as: "30-codex-inline")
        app.buttons["conversation.html.inline.next"].tap()
        XCTAssertTrue(inline.staticTexts["起身走走"].firstMatch.waitForExistence(timeout: 4))
        let fitsReminder = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            inline.exists && inline.frame.height > 60 && inline.frame.height < timerHeight - 90
        }, object: inline)
        XCTAssertEqual(XCTWaiter.wait(for: [fitsReminder], timeout: 5), .completed)
        retainScreenshot(app, as: "38-codex-rest")
        app.buttons["conversation.html.inline.previous"].tap()
        inline.descendants(matching: .any)["方案 B"].firstMatch.tap()
        inline.descendants(matching: .any)["15 分钟"].firstMatch.tap()
        XCTAssertTrue(inline.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 5))
        let adjustInline = app.buttons["conversation.html.inline.adjust"].firstMatch
        let beforeAdjust = inline.frame
        adjustInline.tap()
        let inlineSlider = app.sliders["数字字号"].firstMatch
        XCTAssertTrue(inlineSlider.waitForExistence(timeout: 5))
        XCTAssertEqual(inline.frame.minY, beforeAdjust.minY, accuracy: 4)
        inlineSlider.adjust(toNormalizedSliderPosition: 0.6)
        let inlineValue = try XCTUnwrap(inlineSlider.value as? String)
        XCTAssertNotEqual(inlineValue, "42px")
        retainScreenshot(app, as: "37-codex-parameters")
        adjustInline.tap()
        card.tap()
        let web = app.webViews["conversation.agyHTML.web"].firstMatch
        XCTAssertTrue(web.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 8))
        let adjust = app.buttons["conversation.html.adjust"].firstMatch
        XCTAssertTrue(adjust.waitForExistence(timeout: 3))
        app.buttons["conversation.html.next"].tap()
        XCTAssertTrue(web.staticTexts["起身走走"].waitForExistence(timeout: 3))
        XCTAssertTrue(adjust.waitForNonExistence(timeout: 3))
        app.buttons["conversation.html.previous"].tap()
        XCTAssertTrue(web.descendants(matching: .any)["方案 B"].firstMatch.waitForExistence(timeout: 3))
        web.descendants(matching: .any)["方案 B"].firstMatch.tap()
        web.descendants(matching: .any)["15 分钟"].firstMatch.tap()
        XCTAssertTrue(web.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 3))
        adjust.tap()
        let slider = app.sliders["数字字号"].firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        XCTAssertEqual(slider.value as? String, inlineValue)
        slider.adjust(toNormalizedSliderPosition: 0.25)
        let adjusted = try XCTUnwrap(slider.value as? String)
        XCTAssertNotEqual(adjusted, "42px")
        retainScreenshot(app, as: "31-codex-adjust")
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertEqual(adjust.label, "完成")
            adjust.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.76)).tap()
        }
        XCTAssertTrue(slider.waitForNonExistence(timeout: 4))
        app.buttons["conversation.agyHTML.close"].tap()
        XCTAssertTrue(web.waitForNonExistence(timeout: 7))
        XCTAssertTrue(inline.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["conversation.html.inline.more"].tap()
        app.buttons["conversation.html.inline.collapse"].tap()
        let last = app.buttons["上次查看"].firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 4))
        retainScreenshot(app, as: "32-codex-last-view")
        last.tap()
        XCTAssertTrue(inline.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 10))
        card.tap()
        XCTAssertTrue(web.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 10))
        retainScreenshot(app, as: "33-codex-restored")
        app.buttons["conversation.html.annotate"].tap()
        let done = app.buttons["annotation.done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.27, dy: 0.388))
        start.press(forDuration: 0.15, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.388)))
        retainScreenshot(app, as: "34-codex-markup")
        done.tap()
        let append = app.buttons["conversation.html.append"].firstMatch
        XCTAssertTrue(append.waitForExistence(timeout: 6))
        let comment = app.descendants(matching: .any)["conversation.html.comment"].firstMatch
        XCTAssertTrue(comment.waitForExistence(timeout: 5))
        comment.tap()
        comment.typeText("Make this smaller.")
        retainScreenshot(app, as: "35-codex-review")
        append.tap()
        XCTAssertTrue(web.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.buttons["composer.attachment.remove"].waitForExistence(timeout: 5))
        let text = try XCTUnwrap(app.descendants(matching: .any)["composer.textInput"].firstMatch.value as? String)
        XCTAssertTrue(text.contains("专注计时器") && text.contains(adjusted) && text.hasSuffix("\nMake this smaller."))
        XCTAssertTrue(text.contains("方案 B") && text.contains("15 分钟"))
        XCTAssertFalse(text.contains("方案 A") || text.contains("25 分钟"))
        XCTAssertFalse(text.contains("private fixture") || text.contains("mimi-visualization"))
        retainScreenshot(app, as: "36-codex-draft")
    }

    func testCodexSelectionSurvivesRotationAndLeavingTheVisibleHistory() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-html-codex", "--debug-html-long-history",
                               "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        app.launch()
        defer {
            device.orientation = original.isLandscape ? original : .portrait
            app.terminate()
        }
        let card = app.buttons["conversation.html.inline.expand"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        XCTAssertTrue(app.webViews["conversation.html.inline.web"].firstMatch.exists)
        card.tap()
        let web = app.webViews["conversation.agyHTML.web"].firstMatch
        let b = web.descendants(matching: .any)["方案 B"].firstMatch
        XCTAssertTrue(b.waitForExistence(timeout: 10))
        b.tap()
        web.descendants(matching: .any)["15 分钟"].firstMatch.tap()
        let selection = web.staticTexts["15:00"].firstMatch
        XCTAssertTrue(selection.waitForExistence(timeout: 5))
        let close = app.buttons["conversation.agyHTML.close"].firstMatch
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            device.orientation = orientation
            let rotated = NSPredicate { _, _ in (app.frame.width > app.frame.height) == orientation.isLandscape }
            let changed = XCTNSPredicateExpectation(predicate: rotated, object: app)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 6), .completed)
            XCTAssertTrue(selection.exists)
            XCTAssertTrue(close.isHittable)
            XCTAssertTrue(app.buttons["conversation.html.quote"].isHittable)
            retainScreenshot(app, as: orientation.isLandscape ? "41-landscape" : "42-portrait")
        }
        close.tap()
        XCTAssertTrue(web.waitForNonExistence(timeout: 8))
        let thumbnail = app.buttons["conversation.html.inline.expand"].firstMatch
        XCTAssertTrue(thumbnail.waitForExistence(timeout: 5))
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.26))
        let lower = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.70))
        func isVisible() -> Bool { thumbnail.exists && thumbnail.isHittable }
        // One flick can leave the edge of the preview visible on larger screens.
        for _ in 0..<4 where isVisible() { upper.press(forDuration: 0.05, thenDragTo: lower) }
        retainScreenshot(app, as: "43-earlier-rows")
        XCTAssertFalse(isVisible())
        // XCUI can mark a sliver behind the floating composer as hittable.
        let returnToTail = app.buttons["conversation.returnToTail"].firstMatch
        XCTAssertTrue(returnToTail.waitForExistence(timeout: 4))
        returnToTail.tap()
        XCTAssertTrue(returnToTail.waitForNonExistence(timeout: 6))
        XCTAssertTrue(thumbnail.waitForExistence(timeout: 5))
        let composer = app.descendants(matching: .any)["composer.textInput"].firstMatch
        XCTAssertLessThan(thumbnail.frame.maxY, composer.frame.minY)
        retainScreenshot(app, as: "44-return-to-row")
        XCTAssertTrue(isVisible())
        XCTAssertFalse(web.exists)
        let inline = app.webViews["conversation.html.inline.web"].firstMatch
        XCTAssertTrue(inline.staticTexts["15:00"].firstMatch.waitForExistence(timeout: 3))
        thumbnail.tap()
        XCTAssertTrue(selection.waitForExistence(timeout: 10))
        close.tap()
        XCTAssertTrue(web.waitForNonExistence(timeout: 6))
    }

    func testAnnotationAndCaptionReturnTogetherToExistingDraftWithoutSending() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-agy-html-inline-only",
                               "--debug-html-existing-draft", "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        app.launch()
        defer { app.terminate() }
        let composer = app.descendants(matching: .any)["composer.textInput"].firstMatch
        let card = app.buttons["conversation.html.inline.expand"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        XCTAssertTrue((composer.value as? String)?.contains("保留原草稿") == true)
        let inline = app.webViews["conversation.html.inline.web"].firstMatch
        let preview = app.webViews["conversation.agyHTML.web"].firstMatch
        XCTAssertTrue(inline.buttons["Switch to B"].waitForExistence(timeout: 12))
        retainScreenshot(app, as: "10-inline-entry")
        inline.buttons["Switch to B"].tap()
        XCTAssertTrue(inline.staticTexts["Plan B visible"].waitForExistence(timeout: 4))
        retainScreenshot(app, as: "11-preview")
        XCTAssertFalse(preview.exists)
        app.buttons["conversation.html.inline.more"].tap()
        let annotate = app.buttons["conversation.html.inline.annotate"].firstMatch
        XCTAssertTrue(annotate.waitForExistence(timeout: 5))
        annotate.tap()
        let done = app.buttons["annotation.done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.42))
        start.press(forDuration: 0.15, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.64, dy: 0.54)))
        retainScreenshot(app, as: "12-markup")
        done.tap()
        let append = app.buttons["conversation.html.append"].firstMatch
        XCTAssertTrue(append.waitForExistence(timeout: 8))
        retainScreenshot(app, as: "13-review")
        append.tap()
        XCTAssertTrue(append.waitForNonExistence(timeout: 8))
        XCTAssertFalse(preview.exists)
        let remove = app.buttons["composer.attachment.remove"]
        XCTAssertTrue(remove.waitForExistence(timeout: 6))
        XCTAssertEqual(app.buttons.matching(identifier: "composer.attachment.remove").count, 1)
        let draft = try XCTUnwrap(composer.value as? String)
        XCTAssertTrue(draft.contains("保留原草稿") && draft.contains("preview.html"))
        XCTAssertTrue(inline.staticTexts["Plan B visible"].firstMatch.waitForExistence(timeout: 6))
        app.buttons["conversation.html.inline.more"].tap()
        app.buttons["conversation.html.inline.collapse"].tap()
        let lastView = app.buttons["上次查看"].firstMatch
        XCTAssertTrue(lastView.waitForExistence(timeout: 4))
        XCTAssertLessThanOrEqual(lastView.frame.height, UIDevice.current.userInterfaceIdiom == .phone ? 261 : 165)
        retainScreenshot(app, as: "14-draft")
        lastView.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        card.tap()
        let quote = app.buttons["conversation.html.quote"]
        XCTAssertTrue(quote.waitForExistence(timeout: 10))
        quote.tap()
        XCTAssertTrue(app.buttons["conversation.html.cancel"].waitForExistence(timeout: 6))
        app.buttons["conversation.html.cancel"].tap()
        app.buttons["conversation.agyHTML.close"].tap()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        XCTAssertEqual(composer.value as? String, draft)
        XCTAssertEqual(app.buttons.matching(identifier: "composer.attachment.remove").count, 1)
    }

    func testAgyCardOpensStyledInteractivePageAndOrdinaryHTMLStillUsesQuickLook() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        app.launch()
        defer { app.terminate() }

        let card = app.buttons["conversation.html.inline.expand"].firstMatch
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
        XCTAssertTrue(card.waitForExistence(timeout: 6) && card.isHittable)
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
        let preview = app.webViews["conversation.html.inline.web"].firstMatch
        XCTAssertTrue(preview.staticTexts["Theme: dark"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["conversation.agyHTML.close"].exists)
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

        let card = app.buttons["conversation.html.inline.expand"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        card.tap()
        let preview = app.webViews["conversation.agyHTML.web"].firstMatch
        let close = app.buttons["conversation.agyHTML.close"]
        let probe = preview.textFields["Preview zoom"].firstMatch
        let initial = try XCTUnwrap(waitForZoom(probe) { abs($0 - 1) < 0.05 }, "初次打开应显示实际网页缩放")
        let switchPlan = preview.buttons["Switch to B"].firstMatch
        let originalWidth = switchPlan.frame.width
        XCTAssertGreaterThan(originalWidth, 0)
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
        XCTAssertTrue(card.waitForExistence(timeout: 6) && card.isHittable)
        let inlineProbe = app.webViews["conversation.html.inline.web"].textFields["Preview zoom"].firstMatch
        XCTAssertNotNil(waitForZoom(inlineProbe) { abs($0 - initial) < 0.05 })
        retainScreenshot(app, as: "04-returned-to-same-conversation")
        card.tap()
        XCTAssertNotNil(waitForZoom(probe) { abs($0 - initial) < 0.05 })
        XCTAssertTrue(close.isHittable)
        XCTAssertTrue(switchPlan.waitForExistence(timeout: 5))
        switchPlan.tap()
        XCTAssertTrue(preview.staticTexts["Plan B visible"].firstMatch.waitForExistence(timeout: 5))
        retainScreenshot(app, as: "05-reopened-and-switched")
        XCTAssertEqual(switchPlan.frame.width, originalWidth, accuracy: 2)
        XCTAssertNotNil(pinch(preview, probe: probe, scale: 2.5, velocity: 1) { $0 > initial + 0.15 })
        close.tap()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 5))
        XCTAssertTrue(card.waitForExistence(timeout: 6) && card.isHittable)
        XCTAssertNotNil(waitForZoom(inlineProbe) { abs($0 - initial) < 0.05 })
        XCTAssertTrue(app.webViews["conversation.html.inline.web"].staticTexts["Plan B visible"].exists)
    }

    func testChangedHTMLFileCanCompareStaticVersions() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--debug-agy-html-preview-fixture", "--debug-html-claude",
                               "--debug-html-revision", "--debug-html-existing-draft",
                               "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        app.launch()
        defer { app.terminate() }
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
        retainScreenshot(app, as: "13-html-comparison")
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
        let composer = app.descendants(matching: .any)["composer.textInput"].firstMatch
        XCTAssertEqual(composer.value as? String, "保留原草稿")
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
        // 模拟器横屏时 app.screenshot() 可能仍按竖屏窗口裁剪。真机只采集本 App。
        #if targetEnvironment(simulator)
        let frame = app.frame
        let screenshot = frame.width > frame.height ? XCUIScreen.main.screenshot() : app.screenshot()
        #else
        let screenshot = app.screenshot()
        #endif
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
