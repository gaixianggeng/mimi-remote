import XCTest

/// 点击真实 SwiftUI 图片卡；不靠数组断言或重建视图掩盖失败后的死路。
final class ConversationImageRecoveryUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--debug-image-recovery-fixture", "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        if name.contains("Denied") { app.launchArguments.append("--debug-image-recovery-denied") }
        if name.contains("MultiImageGallery") { app.launchArguments.append("--debug-image-gallery-multi") }
        app.launch()
    }

    override func tearDownWithError() throws {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        app.terminate()
    }

    func testLocalImageRetriesAndOpensPreviewWithoutRecreatingView() {
        waitForReadCount(1)
        let retry = app.buttons["重试"]
        tapRetry(retry)
        waitForReadCount(2)
        let preview = app.buttons["预览图片"]
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        XCTAssertTrue(preview.isEnabled)
        XCTAssertFalse(retry.exists)
        preview.tap()
        let viewer = app.otherElements["conversation.imageGallery.viewer"]
        XCTAssertTrue(viewer.waitForExistence(timeout: 8), "成功后的入口必须实际打开全屏图片画廊")
        XCTAssertGreaterThan(viewer.frame.width, 0)
        let closeButton = app.buttons["conversation.imageGallery.close"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 4))
        closeButton.tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 5), "关闭全屏预览后应返回详情页")
    }

    func testLocalImageRetryStillRespectsDeniedFileAccess() {
        waitForReadCount(1)
        let retry = app.buttons["重试"]
        tapRetry(retry)
        waitForReadCount(2)
        XCTAssertTrue(retry.waitForExistence(timeout: 8), "授权拒绝后应保留错误和重试入口")
        XCTAssertFalse(app.buttons["预览图片"].exists)
        tapRetry(retry)
        waitForReadCount(3)
        XCTAssertTrue(retry.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["预览图片"].exists)
    }

    func testMultiImageGallerySwipesLeftRightAndPullsDownToDismiss() {
        let previews = app.buttons.matching(identifier: "预览图片")
        let secondPreview = previews.element(boundBy: 1)
        XCTAssertTrue(secondPreview.waitForExistence(timeout: 8), "多图消息应渲染三张可点击图片")
        XCTAssertEqual(previews.count, 3)

        secondPreview.tap()

        let viewer = app.otherElements["conversation.imageGallery.viewer"]
        XCTAssertTrue(viewer.waitForExistence(timeout: 6), "点击第二张图应打开全屏画廊")

        let counter = app.staticTexts["conversation.imageGallery.counter"]
        XCTAssertTrue(counter.waitForExistence(timeout: 4))
        XCTAssertEqual(counter.label, "2 / 3", "点击第二张图时应直接定位到 2 / 3")

        viewer.swipeLeft()
        waitForLabel(counter, expected: "3 / 3")

        viewer.swipeRight()
        waitForLabel(counter, expected: "2 / 3")

        viewer.swipeRight()
        waitForLabel(counter, expected: "1 / 3")

        // 从画面中上部垂直向下拖拽，验证未放大状态支持下拉返回详情页。
        let start = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let end = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        start.press(forDuration: 0.05, thenDragTo: end)

        let dismissed = NSPredicate(format: "exists == false")
        expectation(for: dismissed, evaluatedWith: viewer)
        waitForExpectations(timeout: 6)
        XCTAssertTrue(secondPreview.waitForExistence(timeout: 5), "下拉关闭画廊后应返回消息详情页")
    }

    private func waitForLabel(_ element: XCUIElement, expected: String) {
        let predicate = NSPredicate(format: "label == %@", expected)
        expectation(for: predicate, evaluatedWith: element)
        waitForExpectations(timeout: 5)
    }

    private func tapRetry(_ retry: XCUIElement) {
        let hittable = NSPredicate(format: "hittable == true")
        expectation(for: hittable, evaluatedWith: retry)
        waitForExpectations(timeout: 5)
        // 默认命中点在 CI 上曾偏离图片错误卡，直接点当前按钮中心。
        retry.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    private func waitForReadCount(_ count: Int) {
        let label = app.staticTexts["image.fixture.reads"]
        let predicate = NSPredicate(format: "label == %@", String(count))
        expectation(for: predicate, evaluatedWith: label)
        waitForExpectations(timeout: 10)
    }
}
