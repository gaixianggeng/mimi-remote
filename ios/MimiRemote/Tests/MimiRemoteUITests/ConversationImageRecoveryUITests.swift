import XCTest

/// 点击真实 SwiftUI 图片卡；不靠数组断言或重建视图掩盖失败后的死路。
final class ConversationImageRecoveryUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--debug-image-recovery-fixture", "--debug-seed-store-ui", "-app.language", "zh-Hans"]
        if name.contains("PreviouslyAuthorized") {
            app.launchArguments.append("--debug-image-recovery-revoke-after-thumbnail")
        } else if name.contains("Denied") {
            app.launchArguments.append("--debug-image-recovery-denied")
        }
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
        waitForDismissal(viewer)
        XCTAssertTrue(preview.waitForExistence(timeout: 5), "关闭全屏预览后应返回详情页")
        preview.tap()
        XCTAssertTrue(viewer.images["预览图片"].waitForExistence(timeout: 8))
        pullDownToDismiss(viewer)
        XCTAssertTrue(preview.waitForExistence(timeout: 5), "单图下拉后应返回详情页")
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

    func testPreviouslyAuthorizedImageCannotOpenAfterAccessIsDenied() {
        waitForReadCount(1)
        let preview = app.buttons["预览图片"]
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        XCTAssertTrue(preview.isEnabled)
        preview.tap()

        let viewer = app.otherElements["conversation.imageGallery.viewer"]
        XCTAssertTrue(viewer.waitForExistence(timeout: 6))
        // 只有对原路径再次发出带凭据的 POST，fixture 才返回这条 403。
        XCTAssertTrue(viewer.staticTexts["该文件不在授权范围内或不可访问。"].waitForExistence(timeout: 8))
        XCTAssertTrue(viewer.buttons["重试"].exists)
        XCTAssertFalse(viewer.images["预览图片"].exists)
        let share = app.buttons["conversation.imageGallery.share"]
        XCTAssertTrue(share.exists)
        XCTAssertFalse(share.isEnabled)
        app.buttons["conversation.imageGallery.close"].tap()
        waitForDismissal(viewer)
        let reads = app.staticTexts["image.fixture.reads"]
        let repeated = NSPredicate { _, _ in (Int(reads.label) ?? 0) >= 2 }
        expectation(for: repeated, evaluatedWith: reads)
        waitForExpectations(timeout: 5)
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

        let image = viewer.images["第二张"]
        XCTAssertTrue(image.waitForExistence(timeout: 8))
        let fittedFrame = image.frame
        XCTAssertGreaterThan(fittedFrame.width, 0)
        XCTAssertGreaterThan(fittedFrame.height, 0)
        viewer.pinch(withScale: 2.5, velocity: 2)
        let enlarged = image.frame
        XCTAssertTrue(enlarged.width > fittedFrame.width * 1.1 || enlarged.height > fittedFrame.height * 1.1)

        let center = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: 160)))
        XCTAssertTrue(viewer.exists)
        XCTAssertEqual(counter.label, "2 / 3")
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -180, dy: 0)))
        XCTAssertTrue(viewer.exists)
        XCTAssertEqual(counter.label, "2 / 3")

        viewer.pinch(withScale: 0.2, velocity: -2)
        assertImage(image, returnedTo: fittedFrame)
        center.press(forDuration: 0.1, thenDragTo: center.withOffset(CGVector(dx: 0, dy: 55)),
                     withVelocity: .slow, thenHoldForDuration: 0.3)
        assertImage(image, returnedTo: fittedFrame)
        XCTAssertEqual(counter.label, "2 / 3")

        viewer.swipeLeft()
        waitForLabel(counter, expected: "3 / 3")

        viewer.swipeRight()
        waitForLabel(counter, expected: "2 / 3")

        viewer.swipeRight()
        waitForLabel(counter, expected: "1 / 3")

        pullDownToDismiss(viewer)
        XCTAssertTrue(secondPreview.waitForExistence(timeout: 5), "下拉关闭画廊后应返回消息详情页")
    }

    private func assertImage(_ image: XCUIElement, returnedTo frame: CGRect) {
        let atRest = NSPredicate { _, _ in
            guard image.exists else { return false }
            let current = image.frame
            return abs(current.minX - frame.minX) < 2 && abs(current.minY - frame.minY) < 2
                && abs(current.width - frame.width) < 2 && abs(current.height - frame.height) < 2
        }
        expectation(for: atRest, evaluatedWith: image)
        waitForExpectations(timeout: 5)
    }

    private func pullDownToDismiss(_ viewer: XCUIElement) {
        let start = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let end = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        start.press(forDuration: 0.05, thenDragTo: end)
        waitForDismissal(viewer)
    }

    private func waitForDismissal(_ viewer: XCUIElement) {
        let dismissed = NSPredicate(format: "exists == false")
        expectation(for: dismissed, evaluatedWith: viewer)
        waitForExpectations(timeout: 6)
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
