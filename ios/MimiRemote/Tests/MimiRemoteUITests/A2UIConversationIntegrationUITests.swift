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
        openShortcuts(in: unnegotiatedApp)
        XCTAssertTrue(unnegotiatedApp.staticTexts["Click to insert input box"].waitForExistence(timeout: 6))
        XCTAssertFalse(unnegotiatedApp.buttons["composer.a2ui.prompt"].exists)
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
    }

    private func openShortcuts(in app: XCUIApplication) {
        let add = app.descendants(matching: .any)["composer.addContent"].firstMatch
        XCTAssertTrue(add.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertGreaterThanOrEqual(add.frame.height, 44)
        XCTAssertGreaterThanOrEqual(add.frame.width, 44)
        // iPadOS 26.2 模拟器上精确中心点击未弹出菜单，仍在同一 44pt 按钮内单击并验证真实弹层。
        #if targetEnvironment(simulator)
        let os = ProcessInfo.processInfo.operatingSystemVersion
        if os.majorVersion == 26 && os.minorVersion == 2 {
            add.coordinate(withNormalizedOffset: CGVector(dx: 0.52, dy: 0.57)).tap()
        } else {
            add.tap()
        }
        #else
        add.tap()
        #endif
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
