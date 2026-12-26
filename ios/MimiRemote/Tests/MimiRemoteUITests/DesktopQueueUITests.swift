import XCTest

final class DesktopQueueUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--debug-desktop-queue-fixture", "--debug-seed-store-ui", "-app.language", "zh-Hans"]
    }

    override func tearDownWithError() throws {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        XCUIDevice.shared.orientation = .portrait
        app.terminate()
    }

    // UI 门禁按方法名核对结果，不能让只测平板的旧测试包代签手机场景。
    func testDesktopSendAndForkKeepRejectedTextOnPadAndPhone() {
        assertDesktopSendAndDetails(phone: false)
        app.terminate()
        app.launchArguments.append("--debug-desktop-phone")
        assertDesktopSendAndDetails(phone: true)
    }

    private func assertDesktopSendAndDetails(phone: Bool) {
        app.launch()
        let send = app.buttons["desktopQueue.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 15))
        XCTAssertTrue(send.isEnabled && send.isHittable)
        let status = app.staticTexts["desktopQueue.status"]
        let destination = app.descendants(matching: .any)["desktopQueue.computer"].firstMatch
        XCTAssertTrue(destination.waitForExistence(timeout: 4))
        if phone {
            XCTAssertTrue(destination.label.contains("处理中"))
            XCTAssertEqual(send.label, "排到下一轮")
            waitUntilHittable(destination)
            destination.tap()
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            let details = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined()
            XCTAssertTrue(details.contains("停止本轮请在电脑上操作"))
            XCTAssertTrue(details.contains("只发送文字"))
            alert.buttons["完成"].tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        } else {
            XCTAssertTrue(destination.label.contains("发到"))
            XCTAssertTrue(destination.label.contains("仅文字"))
        }
        let model = app.buttons["desktopQueue.model"]
        let permission = app.buttons["desktopQueue.access"]
        XCTAssertTrue(model.waitForExistence(timeout: 4))
        XCTAssertTrue(model.label.contains("GPT-6 · Medium"))
        if phone {
            XCTAssertTrue(permission.label.contains("完全文件访问"))
            XCTAssertTrue(permission.label.contains("免审批"))
        } else {
            XCTAssertEqual(permission.label, "完全文件访问")
        }
        XCTAssertLessThan(model.frame.maxX, permission.frame.minX)
        XCTAssertLessThanOrEqual(permission.frame.maxX, send.frame.minX)
        for control in [model, permission, send] {
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            XCTAssertEqual(control.frame.midY, send.frame.midY, accuracy: 4)
        }
        XCTAssertFalse(app.buttons["desktopQueue.retry"].exists)
        XCTAssertFalse(app.staticTexts["暂时无法发送消息，请检查与电脑的连接后重试。"].exists)
        assertNoConflictActions()
        assertReadOnlyDesktopSettingsPreserveDraft(model: model, permission: permission, phone: phone)

        send.tap()
        let rejected = NSPredicate(format: "label CONTAINS %@", "未发送")
        expectation(for: rejected, evaluatedWith: status)
        waitForExpectations(timeout: 5)
        let input = app.descendants(matching: .any)["desktopQueue.input"].firstMatch
        XCTAssertEqual(input.value as? String, "Review the changes")
        XCTAssertTrue(send.isEnabled)
    }

    private func assertReadOnlyDesktopSettingsPreserveDraft(model: XCUIElement, permission: XCUIElement, phone: Bool) {
        for control in [model, permission] {
            waitUntilHittable(control)
            control.tap()
            let alert = app.alerts.firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 4))
            let details = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined()
            XCTAssertTrue(details.contains("GPT-6 · Medium"))
            XCTAssertTrue(details.contains("完全文件访问"))
            XCTAssertTrue(details.contains("沿用电脑当前设置"))
            if phone {
                XCTAssertTrue(details.contains("免审批"))
                XCTAssertTrue(details.contains("如需更改模型或权限，请在电脑上操作"))
            }
            XCTAssertEqual(alert.buttons.count, 1)
            alert.buttons["完成"].tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 4))
        }
        let input = app.descendants(matching: .any)["desktopQueue.input"].firstMatch
        XCTAssertEqual(input.value as? String, "Review the changes")
    }

    private func waitUntilHittable(_ element: XCUIElement, stabilizeFrame: Bool = false) {
        var previous: CGRect?
        let ready = NSPredicate { _, _ in
            guard element.exists, element.isHittable else { return false }
            guard stabilizeFrame else { return true }
            let frame = element.frame
            defer { previous = frame }
            return !frame.isEmpty && frame == previous
        }
        expectation(for: ready, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
    }

    func testForkShowsReasonAndSuggestedTitleAndCancelPreservesDraft() throws {
        app.launch()
        let fork = app.buttons["desktopQueue.fork"]
        XCTAssertTrue(fork.waitForExistence(timeout: 15))
        XCTAssertTrue(fork.isHittable)
        fork.tap()
        XCTAssertTrue(app.buttons["desktopFork.confirm"].waitForExistence(timeout: 5))
        let title = app.textFields["desktopFork.title"]
        XCTAssertEqual(title.value as? String, "mimi · Desktop Queue")
        let move = app.switches["desktopFork.includeDraft"].firstMatch
        XCTAssertTrue(move.waitForExistence(timeout: 5))
        move.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "ChatGPT")).firstMatch.exists)
        let sheet = XCTAttachment(screenshot: app.screenshot())
        sheet.name = "DesktopFork"
        sheet.lifetime = .keepAlways
        add(sheet)
        app.buttons["desktopHandoff.cancel"].tap()
        XCTAssertTrue(fork.waitForExistence(timeout: 5))
        let input = app.descendants(matching: .any)["desktopQueue.input"].firstMatch
        XCTAssertEqual(input.value as? String, "Review the changes")
        XCTAssertFalse(app.buttons["desktopFork.confirm"].exists)
    }

    func testQueuedRowHasTrailingForkAndCancelKeepsOriginalSubmission() throws {
        app.launchArguments.append("--debug-desktop-pending")
        app.launch()
        let pending = app.descendants(matching: .any)["desktopQueue.pending"].firstMatch
        XCTAssertTrue(pending.waitForExistence(timeout: 15))
        let more = app.buttons["desktopQueue.more"]
        let fork = app.buttons["desktopQueue.fork"]
        XCTAssertTrue(pending.label.contains("什么进度"))
        XCTAssertTrue(app.staticTexts["desktopQueue.owner"].exists ||
                      app.descendants(matching: .any)["desktopQueue.owner"].firstMatch.exists)
        XCTAssertTrue(app.buttons["desktopQueue.check"].exists)
        XCTAssertLessThanOrEqual(more.frame.maxY, pending.frame.minY + 2)
        XCTAssertLessThanOrEqual(more.frame.maxX, fork.frame.minX)
        XCTAssertFalse(app.buttons["queuedTurn.steer"].exists)
        fork.tap()
        let title = app.textFields["desktopFork.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "排队消息留在原处")).firstMatch.exists)
        title.tap()
        title.typeText("!")
        XCTAssertTrue((title.value as? String)?.contains("!") == true)
        app.buttons["desktopFork.directory"].tap()
        let worktree = app.buttons["独立工作树"]
        XCTAssertTrue(worktree.waitForExistence(timeout: 4))
        worktree.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        let hint = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "不含未提交的改动")).firstMatch
        XCTAssertTrue(hint.waitForExistence(timeout: 4))
        XCTAssertLessThan(hint.frame.maxY, app.buttons["desktopFork.confirm"].frame.minY)
        XCTAssertTrue((title.value as? String)?.contains("!") == true)
        app.buttons["desktopHandoff.cancel"].tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5))
        XCTAssertTrue(pending.waitForExistence(timeout: 5))
        XCTAssertTrue(pending.label.contains("什么进度"))
        let input = app.descendants(matching: .any)["desktopQueue.input"].firstMatch
        // 和横屏用例一样，点在占位文字上，等表单退出、编辑器获得焦点后再键入。
        input.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.5)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        input.typeText("next")
        XCTAssertTrue(app.buttons["desktopQueue.send"].isEnabled)
        XCTAssertTrue(pending.label.contains("什么进度"))
        pending.tap()
        XCTAssertTrue(app.staticTexts["本机提交记录"].waitForExistence(timeout: 5))
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["本机提交记录"].waitForNonExistence(timeout: 5))
        waitUntilHittable(more, stabilizeFrame: true)
        XCTAssertTrue((input.value as? String)?.contains("next") == true)
        more.tap()
        // 系统菜单在部分 iOS 版本只导出 SF Symbol 名称，按用户实际看到的文字验收。
        let preview = app.buttons["退出 Mac 上的 ChatGPT…"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        // iPad 菜单在展开过程中就会出现在元素树中。等入口可以点按且位置稳定再触发。
        waitUntilHittable(preview, stabilizeFrame: true)
        XCTAssertFalse(app.buttons["等待电脑释放"].exists)
        XCTAssertFalse(app.buttons["desktopHandoff.quit"].exists)
        let menu = XCTAttachment(screenshot: app.screenshot())
        menu.name = "DesktopControlOptions"
        menu.lifetime = .keepAlways
        add(menu)
        preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let cancel = app.buttons["desktopHandoff.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        XCTAssertTrue(pending.label.contains("什么进度"))
        XCTAssertEqual(input.value as? String, "next")
    }

    func testRecoveryStartsSelectedAllowsQueueChoiceAndCanBePostponed() throws {
        app.launchArguments.append("--debug-desktop-recovery")
        app.launch()
        let recovery = app.buttons["desktopRecovery.reopen"]
        XCTAssertTrue(recovery.waitForExistence(timeout: 15))
        recovery.tap()
        let confirm = app.buttons["desktopRecovery.confirm"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(confirm.label.contains("3"))
        let step = app.descendants(matching: .any)["desktopHandoff.step"].firstMatch
        XCTAssertTrue(step.label.contains("选择会话"))
        let later = app.buttons["desktopHandoff.cancel"]
        XCTAssertEqual(later.label, "暂不继续")
        XCTAssertLessThan(later.frame.midX, confirm.frame.midX)
        XCTAssertFalse(app.buttons["desktopHandoff.done"].exists)
        let rows = app.buttons.matching(identifier: "desktopRecovery.row")
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.element(boundBy: 1).isSelected)
        let sheet = XCTAttachment(screenshot: app.screenshot())
        sheet.name = "DesktopRecovery"
        sheet.lifetime = .keepAlways
        add(sheet)
        app.buttons["desktopRecovery.all"].tap()
        XCTAssertFalse(confirm.isEnabled)
        rows.element(boundBy: 0).tap()
        XCTAssertTrue(confirm.isEnabled)
        XCTAssertTrue(confirm.label.contains("1"))
        app.buttons["desktopRecovery.mode"].tap()
        let prioritize = app.buttons["先处理排队消息"]
        XCTAssertTrue(prioritize.waitForExistence(timeout: 3))
        prioritize.tap()
        XCTAssertTrue(app.staticTexts["先处理排队消息时，不会另外发送续做指令。"].waitForExistence(timeout: 4))
        app.buttons["desktopHandoff.cancel"].tap()
        XCTAssertTrue(recovery.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["desktopQueue.send"].exists)
        recovery.tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertTrue(confirm.label.contains("1"))
        XCTAssertTrue(rows.element(boundBy: 0).isSelected)
        XCTAssertFalse(rows.element(boundBy: 1).isSelected)

        // The offline fixture rejects the request. Review must still show a
        // distinct result step, keep retry available, and dismiss on the right.
        confirm.tap()
        let done = app.buttons["desktopHandoff.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        XCTAssertEqual(done.label, "完成")
        XCTAssertFalse(later.exists)
        XCTAssertTrue(step.label.contains("接回结果"))
        XCTAssertTrue(app.staticTexts["1 个会话需核对"].exists)
        XCTAssertTrue(confirm.isEnabled)
        XCTAssertTrue(confirm.label.contains("重试"))
        XCTAssertGreaterThan(done.frame.midX, confirm.frame.midX)
        let result = XCTAttachment(screenshot: app.screenshot())
        result.name = "DesktopRecoveryResult"
        result.lifetime = .keepAlways
        add(result)
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(recovery.waitForExistence(timeout: 5))

        app.launchArguments.append("--debug-desktop-recovery-result")
        app.launch()
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        let summary = app.staticTexts["已接回 3 个会话"]
        XCTAssertTrue(summary.exists)
        XCTAssertGreaterThan(done.frame.midX, summary.frame.midX)
        XCTAssertFalse(later.exists)
        XCTAssertFalse(confirm.exists)
        XCTAssertEqual(rows.count, 0)
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))

        // With one short row the form must shrink instead of leaving a large
        // empty region between the session and the confirmation button.
        app.launchArguments.removeAll { $0.hasPrefix("--debug-desktop-recovery") }
        app.launchArguments.append("--debug-desktop-recovery-single")
        app.launch()
        XCTAssertTrue(confirm.waitForExistence(timeout: 15))
        XCTAssertEqual(rows.count, 1)
        let row = rows.element(boundBy: 0)
        XCTAssertTrue(row.isSelected && confirm.isHittable)
        let gap = confirm.frame.minY - row.frame.maxY
        XCTAssertGreaterThan(gap, 0)
        XCTAssertLessThan(gap, 64)
        let single = XCTAttachment(screenshot: app.screenshot())
        single.name = "DesktopRecoverySingle"
        single.lifetime = .keepAlways
        add(single)
    }

    func testLandscapeKeyboardReturnsToBottomWithDraft() throws {
        app.launch()
        let input = app.descendants(matching: .any)["desktopQueue.input"].firstMatch
        let send = app.buttons["desktopQueue.send"]
        let collapse = app.buttons["desktopQueue.collapse"]
        let expand = app.buttons["desktopQueue.expand"]
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(collapse.waitForExistence(timeout: 15))
        // 等待应用窗口就绪再旋转。系统忽略首次请求时，从另一方向进入横屏。
        for orientation in [UIDeviceOrientation.landscapeLeft, .landscapeRight] {
            XCUIDevice.shared.orientation = orientation
            let rotated = NSPredicate { _, _ in
                let frame = self.app.frame
                return frame.width > frame.height && send.isHittable && collapse.isHittable
            }
            let ready = XCTNSPredicateExpectation(predicate: rotated, object: app)
            if XCTWaiter.wait(for: [ready], timeout: 5) == .completed { break }
        }
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        XCTAssertTrue(send.isHittable && collapse.isHittable)
        let bottom = send.frame.maxY
        XCTAssertLessThan(app.frame.maxY - bottom, 72)
        input.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.25)).tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        XCTAssertEqual(send.frame.maxY, bottom, accuracy: 8)
        XCTAssertEqual(input.value as? String, "Review the changes")
        input.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        for _ in 0..<2 {
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
            let visible = NSPredicate { _, _ in send.frame.maxY <= keyboard.frame.minY + 2 }
            expectation(for: visible, evaluatedWith: nil)
            waitForExpectations(timeout: 4)
            input.typeText("!")
            let draft = try XCTUnwrap(input.value as? String)
            XCTAssertTrue(draft.contains("!"))
            collapse.tap()
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
            XCTAssertTrue(expand.waitForExistence(timeout: 4))
            XCTAssertEqual(expand.frame.maxY, bottom, accuracy: 8)
            XCTAssertEqual(expand.value as? String, draft)
            expand.tap()
            XCTAssertTrue(input.waitForExistence(timeout: 4))
            XCTAssertEqual(input.value as? String, draft)
        }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        send.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["desktopQueue.status"].waitForExistence(timeout: 5))
        XCTAssertEqual(send.frame.maxY, bottom, accuracy: 8)
        XCTAssertTrue((input.value as? String)?.contains("!") == true)
    }

    func testProbeFailureOffersRetryWithoutBranch() {
        app.launchArguments.append("--debug-desktop-queue-probe-failure")
        app.launch()
        let retry = app.buttons["desktopQueue.retry"].firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["desktopQueue.send"].exists)
        assertNoConflictActions()
        retry.tap()
        XCTAssertTrue(app.buttons["重试完整历史"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(retry.isEnabled)
    }

    private func assertNoConflictActions() {
        XCTAssertFalse(app.buttons["desktopQueue.options"].exists)
        XCTAssertFalse(app.buttons["writerConflict.sharedGuideButton"].exists)
        XCTAssertFalse(app.buttons["writerConflict.primaryButton"].exists)
        XCTAssertFalse(app.staticTexts["已在电脑上的 Codex 中打开"].exists)
    }
}
