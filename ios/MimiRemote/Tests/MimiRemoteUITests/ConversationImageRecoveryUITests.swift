import Vision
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
        if name.contains("MixedFileReferences") { app.launchArguments.append("--debug-mixed-file-references") }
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

    func testMultiImageGallerySwipesLeftRightAndPullsDownToDismiss() throws {
        let previews = app.buttons.matching(identifier: "预览图片")
        let secondPreview = previews.element(boundBy: 1)
        let previewsReady = NSPredicate { _, _ in
            let buttons = previews.allElementsBoundByIndex
            return buttons.count == 3 && buttons.allSatisfy { $0.isEnabled } && secondPreview.isHittable
        }
        expectation(for: previewsReady, evaluatedWith: previews)
        waitForExpectations(timeout: 8)
        secondPreview.tap()

        let viewer = app.otherElements["conversation.imageGallery.viewer"]
        XCTAssertTrue(viewer.waitForExistence(timeout: 6), "点击第二张图应打开全屏画廊")

        let counter = app.staticTexts["conversation.imageGallery.counter"]
        XCTAssertTrue(counter.waitForExistence(timeout: 4))
        waitForLabel(counter, expected: "2 / 3")

        let image = viewer.images["第二张"]
        let fitted = try waitForFittedImage(image, in: viewer, aspectRatio: 1)
        let fittedFrame = image.frame
        // 模拟器合成捏合的幅度会波动，先验证真实比例变化，再用双击取得足够的平移空间。
        try waitForGestureState(of: image, "双指张开应放大第二张图片", pinches: [
            { image.pinch(withScale: 2.5, velocity: 2) },
            { image.pinch(withScale: 2.5, velocity: 0.5) }
        ]) {
            $0.zoomScale > fitted.zoomScale + 0.02 && counter.label == "2 / 3"
        }
        try waitForGestureState(of: image, "双指合拢应将第二张图片缩回适配比例", pinches: Array(repeating: {
            viewer.pinch(withScale: 0.2, velocity: -0.5)
        }, count: 3)) {
            $0.zoomScale == 1 && counter.label == "2 / 3"
        }
        assertImage(image, returnedTo: fittedFrame)

        let center = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let viewport = viewer.frame
        center.doubleTap()
        let zoomed = try waitForGestureState(of: image, "双击应放大第二张图片，使其宽高均超过画廊视口") {
            let frame = image.frame
            return abs($0.zoomScale - 2.5) < 0.05 && frame.width > viewport.width
                && frame.height > viewport.height && counter.label == "2 / 3"
        }
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: 160)),
                     withVelocity: .slow, thenHoldForDuration: 0.3)
        let panned = try waitForGestureState(of: image, "下拖应纵向平移放大的图片并停在第 2 页") {
            $0.zoomScale > 1.1 && zoomed.offsetY - $0.offsetY > 10 && counter.label == "2 / 3"
                && $0.maxDismissProgress == 0 && $0.endDismissProgress == nil
        }
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: -180, dy: 0)),
                     withVelocity: .slow, thenHoldForDuration: 0.3)
        try waitForGestureState(of: image, "左拖应横向平移放大的图片并停在第 2 页") {
            $0.zoomScale > 1.1 && $0.offsetX - panned.offsetX > 10 && counter.label == "2 / 3"
                && $0.maxDismissProgress == 0 && $0.endDismissProgress == nil
        }

        center.doubleTap()
        try waitForGestureState(of: image, "再次双击应将第二张图片缩回适配比例") {
            $0.zoomScale == 1 && counter.label == "2 / 3" && $0.maxDismissProgress == 0 && $0.endDismissProgress == nil
        }
        assertImage(image, returnedTo: fittedFrame)
        center.press(forDuration: 0.1, thenDragTo: center.withOffset(CGVector(dx: 0, dy: 55)),
                     withVelocity: .slow, thenHoldForDuration: 0.3)
        try waitForGestureState(of: image, "短拖应产生正进度，松手后应归零") {
            $0.maxDismissProgress > 0 && $0.endDismissProgress == 0
        }
        assertImage(image, returnedTo: fittedFrame)
        XCTAssertEqual(counter.label, "2 / 3")

        viewer.swipeLeft()
        waitForLabel(counter, expected: "3 / 3")
        try waitForFittedImage(viewer.images["第三张"], in: viewer, aspectRatio: 0.5)

        viewer.swipeRight()
        waitForLabel(counter, expected: "2 / 3")
        try waitForFittedImage(image, in: viewer, aspectRatio: 1)

        viewer.swipeRight()
        waitForLabel(counter, expected: "1 / 3")
        try waitForFittedImage(viewer.images["第一张"], in: viewer, aspectRatio: 2)

        pullDownToDismiss(viewer)
        XCTAssertTrue(secondPreview.waitForExistence(timeout: 5), "下拉关闭画廊后应返回消息详情页")
    }

    func testMultiImageGalleryFromMixedFileReferences() throws {
        let document = app.buttons.matching(NSPredicate(format: "label == %@", "预览 reading-notes.md")).firstMatch
        let previews = app.buttons.matching(NSPredicate(format: "label == %@", "预览图片"))
        let ready = NSPredicate { _, _ in
            let buttons = previews.allElementsBoundByIndex
            return document.isHittable && buttons.count == 2 && buttons.allSatisfy { $0.isEnabled && $0.isHittable }
        }
        expectation(for: ready, evaluatedWith: previews)
        waitForExpectations(timeout: 10)

        let ordered = previews.allElementsBoundByIndex.sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertLessThanOrEqual(document.frame.maxY, ordered[0].frame.minY + 1)
        XCTAssertLessThanOrEqual(ordered[0].frame.maxX, ordered[1].frame.minX + 1, "两张连续 PNG 应在同一行并排")
        XCTAssertLessThan(abs(ordered[0].frame.minY - ordered[1].frame.minY), 3)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@", "预览 trend.png")).firstMatch.isHittable)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@", "预览 layout.png")).firstMatch.isHittable)
        let fixture = app.scrollViews["image.fixture.mixedFiles"]
        XCTAssertEqual(fixture.value as? String, "0", "展示缩略图不应后台请求 Markdown 文档")

        let mixed = XCTAttachment(screenshot: app.screenshot())
        mixed.name = "混合文件引用－文档与图片缩略图"
        mixed.lifetime = .keepAlways
        add(mixed)

        ordered[1].tap()
        let viewer = app.otherElements["conversation.imageGallery.viewer"]
        XCTAssertTrue(viewer.waitForExistence(timeout: 6))
        let counter = app.staticTexts["conversation.imageGallery.counter"]
        waitForLabel(counter, expected: "2 / 2")
        try waitForFittedImage(viewer.images["layout.png"], in: viewer, aspectRatio: 0.5)
        swipeToFirstImage(in: viewer, counter: counter)
        try waitForFittedImage(viewer.images["trend.png"], in: viewer, aspectRatio: 2)
        pullDownToDismiss(viewer)
        XCTAssertTrue(document.isHittable)
        XCTAssertEqual(fixture.value as? String, "0", "打开和翻动图片也不应预取文档")

        document.tap()
        // QuickLook 可能按系统版本展示文件名（带本地内容摘要）或 Markdown 正文。
        let title = NSPredicate(format: "label CONTAINS[c] %@ OR identifier CONTAINS[c] %@", "reading-notes", "reading-notes")
        let titledBar = app.navigationBars.matching(title).firstMatch
        let titledItem = app.navigationBars.descendants(matching: .any).matching(title).firstMatch
        let content = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", "Export reading notes")).firstMatch
        let opened = NSPredicate { _, _ in titledBar.exists || titledItem.exists || content.exists }
        let preview = XCTNSPredicateExpectation(predicate: opened, object: app)
        if XCTWaiter.wait(for: [preview], timeout: 10) != .completed {
            // QuickLook 独立绘制时，宿主树可能只剩根节点，第一帧也可能还没有正文。
            // 每次都从当前屏幕重新识别，仍要求同一帧包含完整的样例句子。
            let bodyVisible = NSPredicate { _, _ in
                autoreleasepool {
                    guard let screen = XCUIScreen.main.screenshot().image.cgImage else { return false }
                    let request = VNRecognizeTextRequest()
                    request.recognitionLanguages = ["en-US"]
                    do {
                        try VNImageRequestHandler(cgImage: screen).perform([request])
                    } catch {
                        XCTFail("无法识别系统预览正文")
                        return false
                    }
                    let text = (request.results ?? [])
                        .compactMap { $0.topCandidates(1).first?.string }
                        .joined(separator: " ")
                    return text.contains("The two images show a trend and a layout")
                }
            }
            let body = XCTNSPredicateExpectation(predicate: bodyVisible, object: app)
            XCTAssertEqual(XCTWaiter.wait(for: [body], timeout: 5), .completed,
                           "系统预览应显示 reading-notes.md 的正文")
        }
        XCTAssertFalse(viewer.exists)
    }

    private func swipeToFirstImage(in viewer: XCUIElement, counter: XCUIElement) {
        // M5 上默认右滑只有 200 pt，低速松手时分页器会回弹。一次拖过半页，让翻页不依赖惯性。
        let start = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        let end = viewer.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        let frame = viewer.frame
        let before = app.state
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: 1000, thenHoldForDuration: 0)
        let after = app.state

        let expected = NSPredicate(format: "label == %@", "1 / 2")
        let page = XCTNSPredicateExpectation(predicate: expected, object: counter)
        if XCTWaiter.wait(for: [page], timeout: 5) != .completed {
            // 在 tearDown 终止应用之前记录状态，离开前台后不再查询可能过期的无障碍树。
            let state = app.state
            let label = state == .runningForeground && counter.exists ? counter.label : "不可读"
            let states = [before, after, state].map { state in
                switch state {
                case .runningForeground: "前台"
                case .runningBackground: "后台"
                case .runningBackgroundSuspended: "后台挂起"
                case .notRunning: "未运行"
                default: "未知"
                }
            }
            XCTFail("右滑后未显示 1 / 2，页码 \(label)，画廊视口 \(frame)，滑动前、后、等待结束时应用状态 \(states)")
        }
    }

    private struct GestureState: Decodable {
        let imageAspectRatio: CGFloat
        let zoomScale: CGFloat
        let offsetX: CGFloat
        let offsetY: CGFloat
        let maxDismissProgress: CGFloat
        let endDismissProgress: CGFloat?
    }

    @discardableResult
    private func waitForFittedImage(_ image: XCUIElement, in viewer: XCUIElement, aspectRatio: CGFloat) throws -> GestureState {
        let viewport = viewer.frame
        let center = CGPoint(x: viewport.midX, y: viewport.midY)
        // 预加载的邻页也可能有图片，只接受位于画廊中央的那张。
        return try waitForGestureState(of: image, "画廊中央应显示宽高比为 \(aspectRatio) 的适配图片") {
            let frame = image.frame
            return $0.imageAspectRatio == aspectRatio && $0.zoomScale == 1 && !frame.isEmpty && frame.contains(center)
        }
    }

    @discardableResult
    private func waitForGestureState(
        of image: XCUIElement, _ description: String, pinches: [() -> Void] = [],
        file: StaticString = #filePath, line: UInt = #line,
        matching: @escaping (GestureState) -> Bool
    ) throws -> GestureState {
        var matched: GestureState?
        var lastValue = "未读到图片手势状态"
        let ready = NSPredicate { _, _ in
            guard image.exists, let value = image.value as? String else { return false }
            lastValue = value
            guard let state = try? JSONDecoder().decode(GestureState.self, from: Data(value.utf8)),
                  matching(state) else { return false }
            matched = state
            return true
        }
        func observation() -> XCTNSPredicateExpectation {
            let observed = XCTNSPredicateExpectation(predicate: ready, object: image)
            observed.expectationDescription = description
            return observed
        }
        if pinches.isEmpty {
            wait(for: [observation()], timeout: 8)
        } else {
            for (index, pinch) in pinches.enumerated() {
                pinch()
                let result = XCTWaiter.wait(for: [observation()], timeout: 2)
                if result == .timedOut && index + 1 < pinches.count { continue }
                XCTAssertEqual(result, .completed, "\(description)，最后观测：\(lastValue)", file: file, line: line)
                break
            }
        }
        return try XCTUnwrap(matched, "\(description)，最后观测：\(lastValue)", file: file, line: line)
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
