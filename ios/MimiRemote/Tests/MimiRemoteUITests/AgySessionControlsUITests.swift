import XCTest

final class AgySessionControlsUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        continueAfterFailure = false
        app.launchArguments = [
            "--debug-skip-pairing", "--debug-seed-store-ui", "--debug-seed-ui", "--debug-open-conversation",
            "--debug-seed-agy-cli", "-app.language", "zh-Hans"
        ]
    }

    override func tearDownWithError() throws {
        if app.state == .runningForeground { capture("Final") }
        app.terminate()
    }

    private func capture(_ title: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = title
        shot.lifetime = .keepAlways
        add(shot)
    }

    // iOS 26 在菜单展开和输入卡布局时可能已暴露按钮，却还没有有效的触点。
    private func tapWhenReady(_ button: XCUIElement) {
        var previous: CGRect?
        let ready = NSPredicate { _, _ in
            guard button.exists, button.isHittable else { return false }
            let frame = button.frame
            defer { previous = frame }
            return !frame.isEmpty && frame == previous
        }
        expectation(for: ready, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
        button.tap()
    }

    private func launchAndInspectModelGrid(_ inspect: () -> Void) {
        app.launch()
        let model = app.descendants(matching: .any)["composer.model"].firstMatch
        XCTAssertTrue(model.waitForExistence(timeout: 15))
        model.tap()
        let panel = app.descendants(matching: .any)["composer.modelPicker"].firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 5))
        capture("Model grid")
        inspect()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.4)).tap()
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
    }

    func testCLIModelGridShowsSixLevelsAndDuplicateIsAvailable() {
        app.launchArguments += ["-appearance.theme.mode", "light"]
        launchAndInspectModelGrid {
            let off = app.buttons["Gemini Carbon, None"].firstMatch
            let highest = app.buttons["Gemini Carbon, Max"].firstMatch
            XCTAssertTrue(highest.waitForExistence(timeout: 5))
            XCTAssertTrue(highest.isSelected)
            XCTAssertFalse(app.buttons["Gemini Hydrogen, Max"].firstMatch.isEnabled)
            off.tap()
            XCTAssertTrue(off.isSelected)
            highest.tap()
            XCTAssertTrue(highest.isSelected)
        }
        openManagementActions()
        let copy = app.buttons["复制会话"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        XCTAssertTrue(copy.isEnabled)
    }

    func testLegacyChannelOmitsDuplicate() {
        app.launchArguments += ["--debug-agy-legacy", "-appearance.theme.mode", "dark"]
        launchAndInspectModelGrid {
            // 无复制能力的主机仍支持现有的模型选择。
            let supported = app.buttons["Gemini Hydrogen, Low"].firstMatch
            XCTAssertTrue(supported.waitForExistence(timeout: 5))
            supported.tap()
            XCTAssertTrue(supported.isSelected)
        }
        openManagementActions()
        XCTAssertFalse(app.buttons["复制会话"].firstMatch.exists)
    }

    private func openManagementActions() {
        let row = app.buttons["sidebar.session.debug-session-layout"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.press(forDuration: 0.9)
        let more = app.buttons["更多操作"].firstMatch
        tapWhenReady(more)
        XCTAssertTrue(app.buttons["提醒"].firstMatch.waitForExistence(timeout: 5))
    }

    func testFormHasSeparateCancelAndDeclineAndValidatesSelections() throws {
        app.launchArguments += ["--debug-agy-question", "-appearance.theme.mode", "light"]
        app.launch()
        XCTAssertTrue(app.buttons["提交"].firstMatch.waitForExistence(timeout: 15))
        // iPad 可能同时保留浮层和下方的内联卡。只操作前台的一份，关闭浮层后需要保留答案。
        func visible(_ label: String) throws -> XCUIElement {
            let buttons = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", label))
            return try XCTUnwrap(buttons.allElementsBoundByIndex.first(where: \.isHittable), label)
        }
        let submit = app.buttons["提交"].firstMatch
        XCTAssertFalse(submit.isEnabled)
        XCTAssertTrue(try visible("取消").isEnabled)
        XCTAssertTrue(try visible("拒绝").isEnabled)
        for value in ["Installation", "Privacy", "Examples"] {
            let option = try visible(value)
            tapWhenReady(option)
            XCTAssertTrue(option.wait(for: \.isSelected, toEqual: true, timeout: 3))
            let close = app.navigationBars["补充信息"].buttons["关闭"].firstMatch
            if value == "Installation", close.exists {
                capture("Question sheet")
                tapWhenReady(close)
                XCTAssertTrue(close.waitForNonExistence(timeout: 5))
                XCTAssertTrue(try visible(value).isSelected)
            }
            XCTAssertTrue(submit.wait(for: \.isEnabled, toEqual: value != "Examples", timeout: 3))
            if value == "Privacy" { capture("Two choices") }
        }
        let last = try visible("Examples")
        tapWhenReady(last)
        XCTAssertTrue(last.wait(for: \.isSelected, toEqual: false, timeout: 3))
        XCTAssertTrue(submit.wait(for: \.isEnabled, toEqual: true, timeout: 3))
    }
}
