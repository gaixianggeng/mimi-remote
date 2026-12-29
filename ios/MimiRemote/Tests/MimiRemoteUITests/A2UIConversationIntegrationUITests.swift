import XCTest

final class A2UIConversationIntegrationUITests: XCTestCase {
    func testEndToEndConversationInlineA2UILightModeAndComposerShortcut() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--debug-a2ui-conversation",
            "--debug-a2ui-existing-draft",
            "-app.language", "en",
            "-appearance.theme.mode", "light",
        ]
        app.launch()
        defer { app.terminate() }

        // 1. 原始助手正文完整保留，且自动展开服务端授权的内联 A2UI 卡片。
        let formCard = app.descendants(matching: .any)["a2ui.card.0"].firstMatch
        XCTAssertTrue(formCard.waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["rollout.a2ui.jsonl"].exists)

        let deviceChip = formCard.buttons["Physical iPad"].firstMatch
        let reviewButton = formCard.buttons["a2ui.card.review.0"].firstMatch
        let refreshButton = app.buttons["conversation.a2ui.refresh.0"].firstMatch
        let collapseButton = app.buttons["conversation.a2ui.collapse.0"].firstMatch
        XCTAssertTrue(deviceChip.waitForExistence(timeout: 6))
        XCTAssertTrue(reviewButton.waitForExistence(timeout: 6))
        XCTAssertTrue(refreshButton.waitForExistence(timeout: 6))
        XCTAssertTrue(collapseButton.waitForExistence(timeout: 6))
        XCTAssertGreaterThanOrEqual(deviceChip.frame.height, 44)
        XCTAssertGreaterThanOrEqual(refreshButton.frame.width, 44)
        XCTAssertGreaterThanOrEqual(refreshButton.frame.height, 44)
        XCTAssertGreaterThanOrEqual(collapseButton.frame.width, 44)
        XCTAssertGreaterThanOrEqual(collapseButton.frame.height, 44)

        retainScreenshot(app, as: "a2ui-conversation-light")

        // 2. 编辑选项后点击刷新（204 No Content），验证本地修改完好保留。
        deviceChip.tap()
        XCTAssertTrue(deviceChip.isSelected)
        refreshButton.tap()
        XCTAssertTrue(deviceChip.isSelected)

        // 3. 打开冻结预览表，确认追加到真实 Composer 草稿（不自动发送、保留既有草稿文本与附件）。
        reviewButton.tap()
        let summary = app.staticTexts["a2ui.review.summary"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 6))
        XCTAssertTrue(summary.label.contains("Target runtime: Physical iPad"))

        app.buttons["a2ui.review.append"].firstMatch.tap()
        XCTAssertTrue(summary.waitForNonExistence(timeout: 6))

        let composerInput = app.textViews["composer.textInput"].firstMatch
        XCTAssertTrue(composerInput.waitForExistence(timeout: 6))
        let draftValue = (composerInput.value as? String) ?? ""
        XCTAssertTrue(draftValue.contains("Keep existing reply draft"))
        XCTAssertTrue(draftValue.contains("Target runtime: Physical iPad"))
        XCTAssertTrue(app.buttons["composer.attachment.remove"].exists)

        // 4. 折叠卡片恢复紧凑态。
        collapseButton.tap()
        let expandButton = app.buttons["conversation.a2ui.expand.0"].firstMatch
        XCTAssertTrue(expandButton.waitForExistence(timeout: 6))

        // 5. 验证 Composer 可见 P0 快捷提示词入口（+ -> Shortcut phrase -> Interactive options）。
        openShortcuts(in: app)
        let a2uiShortcut = app.buttons["composer.a2ui.prompt"].firstMatch
        XCTAssertTrue(a2uiShortcut.waitForExistence(timeout: 6))
        a2uiShortcut.tap()

        let updatedDraft = (composerInput.value as? String) ?? ""
        XCTAssertTrue(updatedDraft.contains("createSurface"))
    }

    func testEndToEndConversationInlineA2UIDarkModeOnClaudeRuntime() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--debug-a2ui-conversation",
            "--debug-a2ui-runtime=claude",
            "--debug-a2ui-existing-draft",
            "-app.language", "en",
            "-appearance.theme.mode", "dark",
        ]
        app.launch()
        defer { app.terminate() }

        let formCard = app.descendants(matching: .any)["a2ui.card.0"].firstMatch
        XCTAssertTrue(formCard.waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["rollout.a2ui.jsonl"].exists)
        retainScreenshot(app, as: "a2ui-conversation-dark")
    }

    func testUnnegotiatedHostAndMissingFileErrorStatesPreserveProse() {
        continueAfterFailure = false

        // 未协商主机：仅保留正文，绝不展示 A2UI 卡片。
        let unnegotiatedApp = XCUIApplication()
        unnegotiatedApp.launchArguments = [
            "--debug-a2ui-conversation",
            "--debug-a2ui-unnegotiated",
            "-app.language", "en",
            "-appearance.theme.mode", "light",
        ]
        unnegotiatedApp.launch()
        let assistantBubble = unnegotiatedApp.descendants(matching: .any)["conversation.message.assistant"].firstMatch
        XCTAssertTrue(assistantBubble.waitForExistence(timeout: 10))
        XCTAssertFalse(unnegotiatedApp.descendants(matching: .any)["a2ui.card.0"].waitForExistence(timeout: 2))
        XCTAssertFalse(unnegotiatedApp.buttons["conversation.a2ui.expand.0"].exists)
        openShortcuts(in: unnegotiatedApp, tapCenter: true)
        XCTAssertTrue(unnegotiatedApp.staticTexts["Click to insert input box"].waitForExistence(timeout: 6))
        XCTAssertFalse(unnegotiatedApp.buttons["composer.a2ui.prompt"].exists)
        XCTAssertFalse(unnegotiatedApp.buttons["composer.controls.generate"].exists)
        XCTAssertFalse(unnegotiatedApp.buttons["composer.controls.visualPrompt"].exists)
        unnegotiatedApp.terminate()

        // 404 file_not_found：展示独立缺失文件错误卡与重试按钮，原始正文保持可用。
        let missingApp = XCUIApplication()
        missingApp.launchArguments = [
            "--debug-a2ui-conversation",
            "--debug-a2ui-error=404_missing",
            "-app.language", "en",
            "-appearance.theme.mode", "light",
        ]
        missingApp.launch()
        defer { missingApp.terminate() }

        let errorMessage = missingApp.staticTexts["conversation.a2ui.errorMessage.0"].firstMatch
        XCTAssertTrue(errorMessage.waitForExistence(timeout: 12))
        XCTAssertTrue(errorMessage.label.contains("not found"))
        XCTAssertTrue(missingApp.buttons["conversation.a2ui.retry.0"].waitForExistence(timeout: 6))
        XCTAssertFalse(missingApp.buttons["conversation.a2ui.redoHTML.0"].exists)
    }

    func testGenerateInteractiveShortcutPreservesDraftAndKeepsExistingPreset() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--debug-a2ui-conversation",
            "--debug-a2ui-existing-draft",
            "-app.language", "zh-Hans",
            "-appearance.theme.mode", "light",
        ]
        app.launch()
        defer { app.terminate() }

        let composerInput = app.textViews["composer.textInput"].firstMatch
        XCTAssertTrue(composerInput.waitForExistence(timeout: 10))
        let initialDraft = (composerInput.value as? String) ?? ""
        XCTAssertTrue(initialDraft.contains("保留原回复草稿"))

        openShortcuts(in: app)
        let generate = app.buttons["composer.controls.generate"].firstMatch
        let existingPreset = app.buttons["composer.a2ui.prompt"].firstMatch
        let visualPreset = app.buttons["composer.controls.visualPrompt"].firstMatch
        XCTAssertTrue(generate.waitForExistence(timeout: 6))
        XCTAssertTrue(existingPreset.waitForExistence(timeout: 6))
        XCTAssertTrue(visualPreset.waitForExistence(timeout: 6))
        XCTAssertGreaterThanOrEqual(generate.frame.height, 44)
        retainScreenshot(app, as: "a2ui-generate-shortcut-zh")

        generate.tap()
        let updatedDraft = (composerInput.value as? String) ?? ""
        XCTAssertTrue(updatedDraft.hasPrefix(initialDraft + "\n"))
        XCTAssertTrue(updatedDraft.contains("A2UI 1.0"))
        XCTAssertTrue(updatedDraft.contains(".a2ui.jsonl"))
        XCTAssertTrue(updatedDraft.contains(".html"))
        XCTAssertTrue(updatedDraft.contains("首屏"))
        XCTAssertTrue(updatedDraft.hasSuffix("我的需求："))
        XCTAssertTrue(updatedDraft.contains("Markdown"))
        XCTAssertTrue(updatedDraft.contains("createSurface"))
        XCTAssertTrue(composerInput.isEnabled)
        composerInput.tap()
        composerInput.typeText("Desktop only")
        XCTAssertTrue((composerInput.value as? String)?.contains("Desktop only") == true)
        retainScreenshot(app, as: "a2ui-generate-draft-zh")
    }

    func testMalformedA2UICardOffersRedoHTMLReviewCancelAndAppend() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--debug-a2ui-conversation",
            "--debug-a2ui-error=malformed",
            "--debug-a2ui-existing-draft",
            "-app.language", "en",
            "-appearance.theme.mode", "dark",
        ]
        app.launch()
        defer { app.terminate() }

        let fallback = app.descendants(matching: .any)["a2ui.card.fallback.0"].firstMatch
        let redo = app.buttons["conversation.a2ui.redoHTML.0"].firstMatch
        XCTAssertTrue(fallback.waitForExistence(timeout: 12))
        XCTAssertTrue(redo.waitForExistence(timeout: 6))
        XCTAssertGreaterThanOrEqual(redo.frame.height, 44)
        XCTAssertFalse(app.webViews.firstMatch.exists)

        let composerInput = app.textViews["composer.textInput"].firstMatch
        XCTAssertTrue(composerInput.waitForExistence(timeout: 6))
        let initialDraft = (composerInput.value as? String) ?? ""
        XCTAssertTrue(initialDraft.contains("Keep existing reply draft"))
        retainScreenshot(app, as: "a2ui-malformed-redo-button-dark")

        redo.tap()
        let summary = app.staticTexts["a2ui.review.summary"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 6))
        XCTAssertFalse(app.segmentedControls["a2ui.review.format"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["a2ui.review.comment"].firstMatch.exists)
        XCTAssertTrue(summary.label.contains(".html"))
        XCTAssertTrue(summary.label.contains("UTF-8"))
        XCTAssertTrue(summary.label.contains("light and dark"))
        XCTAssertTrue(summary.label.contains("1 MiB"))
        retainScreenshot(app, as: "a2ui-malformed-redo-review-dark")

        app.buttons["a2ui.review.cancel"].firstMatch.tap()
        XCTAssertTrue(summary.waitForNonExistence(timeout: 6))
        XCTAssertEqual((composerInput.value as? String) ?? "", initialDraft)

        redo.tap()
        XCTAssertTrue(summary.waitForExistence(timeout: 6))
        let reviewed = summary.label
        app.buttons["a2ui.review.append"].firstMatch.tap()
        XCTAssertTrue(summary.waitForNonExistence(timeout: 6))

        let updatedDraft = (composerInput.value as? String) ?? ""
        XCTAssertEqual(updatedDraft, initialDraft + "\n\n" + reviewed)
        XCTAssertFalse(updatedDraft.contains("/tmp/"))
        XCTAssertFalse(updatedDraft.contains("rollout.a2ui.jsonl"))
        XCTAssertTrue(app.buttons["composer.attachment.remove"].exists)
    }

    private func openShortcuts(in app: XCUIApplication, tapCenter: Bool = false) {
        let add = app.descendants(matching: .any)["composer.addContent"].firstMatch
        XCTAssertTrue(add.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertGreaterThanOrEqual(add.frame.height, 44)
        XCTAssertGreaterThanOrEqual(add.frame.width, 44)
        if tapCenter {
            add.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else {
            add.tap()
        }
        let shortcuts = app.descendants(matching: .any)["composer.addContent.shortcuts"].firstMatch
        XCTAssertTrue(shortcuts.wait(for: \.isHittable, toEqual: true, timeout: 6))
        shortcuts.tap()
    }

    private func retainScreenshot(_ app: XCUIApplication, as name: String) {
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
