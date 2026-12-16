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

    func testDesktopConversationOffersSendWithoutLockOrBranchAndKeepsRejectedText() {
        app.launch()
        let send = app.buttons["desktopQueue.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 15))
        XCTAssertTrue(send.isEnabled && send.isHittable)
        let status = app.staticTexts["desktopQueue.status"]
        let model = app.staticTexts["desktopQueue.model"]
        let permission = app.staticTexts["desktopQueue.access"]
        XCTAssertTrue(model.waitForExistence(timeout: 4))
        XCTAssertTrue(model.label.contains("GPT-6 · Medium"))
        XCTAssertEqual(permission.label, "完全文件访问")
        XCTAssertFalse(app.buttons["desktopQueue.model"].exists)
        XCTAssertFalse(app.buttons["desktopQueue.access"].exists)
        XCTAssertLessThan(model.frame.maxX, permission.frame.minX)
        XCTAssertEqual(permission.frame.midY, send.frame.midY, accuracy: 4)
        XCTAssertFalse(app.buttons["desktopQueue.retry"].exists)
        XCTAssertFalse(app.staticTexts["暂时无法发送消息，请检查与电脑的连接后重试。"].exists)
        assertNoConflictActions()

        send.tap()
        let rejected = NSPredicate(format: "label CONTAINS %@", "未发送")
        expectation(for: rejected, evaluatedWith: status)
        waitForExpectations(timeout: 5)
        let input = app.descendants(matching: .any)["desktopQueue.input"].firstMatch
        XCTAssertEqual(input.value as? String, "Review the changes")
        XCTAssertTrue(send.isEnabled)
    }

    func testLandscapeKeyboardReturnsToBottomWithDraft() throws {
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        expectation(for: NSPredicate { _, _ in self.app.frame.width > self.app.frame.height }, evaluatedWith: nil)
        waitForExpectations(timeout: 10)
        let input = app.descendants(matching: .any)["desktopQueue.input"].firstMatch
        let send = app.buttons["desktopQueue.send"]
        let collapse = app.buttons["desktopQueue.collapse"]
        let expand = app.buttons["desktopQueue.expand"]
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(collapse.waitForExistence(timeout: 15))
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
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
