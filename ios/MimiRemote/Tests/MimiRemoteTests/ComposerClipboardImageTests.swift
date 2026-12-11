import PencilKit
import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class ComposerClipboardImageTests: XCTestCase {
    // MARK: - 剪贴板提示

    func testNoticeAppearsOnlyForImagesThatWereNotDismissed() {
        var state = ComposerClipboardImageState(dismissStore: ComposerClipboardImageDismissStore())
        state.refresh(hasImages: true, changeCount: 7, acceptsImages: true)
        XCTAssertTrue(state.isVisible)

        state.dismissCurrent()
        XCTAssertFalse(state.isVisible)
        state.refresh(hasImages: true, changeCount: 7, acceptsImages: true)
        XCTAssertFalse(state.isVisible, "同一份剪贴板内容关闭或用过后不再出现")

        state.refresh(hasImages: true, changeCount: 8, acceptsImages: true)
        XCTAssertTrue(state.isVisible, "复制了新图片后再次出现")
    }

    func testNoticeHiddenForTextOrWhenAttachmentsUnsupported() {
        var state = ComposerClipboardImageState(dismissStore: ComposerClipboardImageDismissStore())
        state.refresh(hasImages: false, changeCount: 3, acceptsImages: true)
        XCTAssertFalse(state.isVisible, "只有文字时不出现")
        state.refresh(hasImages: true, changeCount: 4, acceptsImages: false)
        XCTAssertFalse(state.isVisible, "不收附件的通道（DeepSeek）不出现")
    }

    func testDismissPersistsAcrossStateRecreationUntilClipboardChanges() {
        let sharedStore = ComposerClipboardImageDismissStore()

        var initialState = ComposerClipboardImageState(dismissStore: sharedStore)
        initialState.refresh(hasImages: true, changeCount: 7, acceptsImages: true)
        XCTAssertTrue(initialState.isVisible)

        initialState.dismiss(changeCount: 7)
        XCTAssertFalse(initialState.isVisible)

        // 模拟离开会话再重新进入，重建 ComposerView 及其 @State（仍共享同一进程内 store）。
        var recreatedState = ComposerClipboardImageState(dismissStore: sharedStore)
        recreatedState.refresh(hasImages: true, changeCount: 7, acceptsImages: true)
        XCTAssertFalse(recreatedState.isVisible, "重新进入会话后，同一 changeCount 的剪贴板图片不再重复提示")

        recreatedState.refresh(hasImages: true, changeCount: 8, acceptsImages: true)
        XCTAssertTrue(recreatedState.isVisible, "剪贴板内容更新为新 changeCount 后再次显示")
    }

    func testDismissResetsAfterProcessOrDeviceRestartWithMatchingChangeCount() {
        let storeBeforeRestart = ComposerClipboardImageDismissStore()
        var stateBeforeRestart = ComposerClipboardImageState(dismissStore: storeBeforeRestart)
        stateBeforeRestart.refresh(hasImages: true, changeCount: 1, acceptsImages: true)
        stateBeforeRestart.dismiss(changeCount: 1)
        XCTAssertFalse(stateBeforeRestart.isVisible)

        // 模拟设备重启 / 新进程：使用全新应用级共享存储，changeCount 重新从 0/1 开始不再撞号。
        let storeAfterRestart = ComposerClipboardImageDismissStore()
        var stateAfterRestart = ComposerClipboardImageState(dismissStore: storeAfterRestart)
        stateAfterRestart.refresh(hasImages: true, changeCount: 1, acceptsImages: true)
        XCTAssertTrue(stateAfterRestart.isVisible, "重启/新进程后相同 changeCount 的新图片应再次提示")
    }

    func testDismissPersistsZeroChangeCountAndSurvivesRedundantDismiss() {
        let sharedStore = ComposerClipboardImageDismissStore()

        var initialState = ComposerClipboardImageState(dismissStore: sharedStore)
        initialState.refresh(hasImages: true, changeCount: 0, acceptsImages: true)
        XCTAssertTrue(initialState.isVisible)

        initialState.dismissCurrent()
        // 已经关闭后再调一次无参 dismiss，不应抹掉刚记录的 changeCount。
        initialState.dismissCurrent()

        var recreatedState = ComposerClipboardImageState(dismissStore: sharedStore)
        recreatedState.refresh(hasImages: true, changeCount: 0, acceptsImages: true)
        XCTAssertFalse(recreatedState.isVisible, "changeCount 为 0 时也应正确区分未记录与已关闭")

        recreatedState.refresh(hasImages: true, changeCount: 1, acceptsImages: true)
        XCTAssertTrue(recreatedState.isVisible)
    }

    func testDismissWithoutVisibleBannerSuppressesPeerAndRecreatedState() {
        let sharedStore = ComposerClipboardImageDismissStore()

        var stateA = ComposerClipboardImageState(dismissStore: sharedStore)
        var stateB = ComposerClipboardImageState(dismissStore: sharedStore)
        XCTAssertNil(stateA.availableChangeCount)

        // 保留 availableChangeCount == nil 的路径：未显示横幅时通过 ⌘V 粘贴直接记录当前 changeCount。
        stateA.dismiss(changeCount: 12)

        stateB.refresh(hasImages: true, changeCount: 12, acceptsImages: true)
        XCTAssertFalse(stateB.isVisible, "共享存储中的已有实例刷新时也应感知已关闭状态")

        var recreatedState = ComposerClipboardImageState(dismissStore: sharedStore)
        recreatedState.refresh(hasImages: true, changeCount: 12, acceptsImages: true)
        XCTAssertFalse(recreatedState.isVisible)
        recreatedState.refresh(hasImages: true, changeCount: 13, acceptsImages: true)
        XCTAssertTrue(recreatedState.isVisible)
    }

    func testConcurrentStatesSyncDismissImmediatelyWithoutWaitingForPeerRefresh() {
        let sharedStore = ComposerClipboardImageDismissStore()
        var stateA = ComposerClipboardImageState(dismissStore: sharedStore)
        var stateB = ComposerClipboardImageState(dismissStore: sharedStore)

        stateA.refresh(hasImages: true, changeCount: 7, acceptsImages: true)
        stateB.refresh(hasImages: true, changeCount: 7, acceptsImages: true)
        XCTAssertTrue(stateA.isVisible)
        XCTAssertTrue(stateB.isVisible)

        stateA.dismiss(changeCount: 7)
        XCTAssertFalse(stateA.isVisible)
        XCTAssertFalse(stateB.isVisible, "并存实例无需等待手动刷新即可同步收起旧横幅")

        stateB.refresh(hasImages: true, changeCount: 8, acceptsImages: true)
        XCTAssertTrue(stateB.isVisible)
    }

    func testExplicitPasteChangeCountRecordsNewerCountEvenWhenBannerCachedOlderCount() {
        let sharedStore = ComposerClipboardImageDismissStore()
        var state = ComposerClipboardImageState(dismissStore: sharedStore)

        // 横幅仍缓存 7，但键盘实际粘贴了计数 8 的图片。
        state.refresh(hasImages: true, changeCount: 7, acceptsImages: true)
        XCTAssertEqual(state.visibleChangeCount, 7)

        state.dismiss(changeCount: 8)
        XCTAssertEqual(state.dismissedChangeCount, 8)
        XCTAssertFalse(state.isVisible, "粘贴更新的计数后旧横幅同步收起")

        state.refresh(hasImages: true, changeCount: 8, acceptsImages: true)
        XCTAssertFalse(state.isVisible, "已粘贴的 8 不应再次弹出")

        state.refresh(hasImages: true, changeCount: 9, acceptsImages: true)
        XCTAssertTrue(state.isVisible, "新图片 9 仍会正常提示")
    }

    func testStaleBannerPasteAndStaleDismissDoNotHideNewerDisplayedContent() {
        let sharedStore = ComposerClipboardImageDismissStore()
        var state = ComposerClipboardImageState(dismissStore: sharedStore)

        state.refresh(hasImages: true, changeCount: 7, acceptsImages: true)
        // 在旧 provider 到达前，界面已经刷新到 8。
        state.refresh(hasImages: true, changeCount: 8, acceptsImages: true)
        XCTAssertEqual(state.visibleChangeCount, 8)

        let confirmed = state.dismissForBannerPaste(
            displayedChangeCount: 7,
            currentPasteboardChangeCount: 8
        )
        XCTAssertFalse(confirmed, "旧 provider 到达时已显示 8，不应确认关闭")
        XCTAssertNil(state.dismissedChangeCount)
        XCTAssertEqual(state.visibleChangeCount, 8)
        XCTAssertTrue(state.isVisible, "不应把 7 的旧回调覆盖成隐藏 8")

        // 即使旧横幅 7 的关闭按钮事件滞后到达，也不得隐藏当前正在显示的 8。
        state.dismiss(changeCount: 7)
        XCTAssertEqual(state.dismissedChangeCount, 7)
        XCTAssertEqual(state.visibleChangeCount, 8)
        XCTAssertTrue(state.isVisible)

        state.refresh(hasImages: true, changeCount: 8, acceptsImages: true)
        XCTAssertTrue(state.isVisible)

        // 8 被关闭后，再到达过期的 7 关闭事件不得把记录回退覆盖为 7。
        state.dismiss(changeCount: 8)
        XCTAssertEqual(state.dismissedChangeCount, 8)
        XCTAssertFalse(state.isVisible)

        state.dismiss(changeCount: 7)
        XCTAssertEqual(state.dismissedChangeCount, 8)
        state.refresh(hasImages: true, changeCount: 8, acceptsImages: true)
        XCTAssertFalse(state.isVisible, "过期关闭事件不得覆盖更新的关闭记录")
    }

    func testBannerPasteConfirmSucceedsWhenMatchingAndPreservesPromptWhenAmbiguous() {
        let sharedStore = ComposerClipboardImageDismissStore()
        var state = ComposerClipboardImageState(dismissStore: sharedStore)

        // 横幅仍显示 7，但 PasteButton 回调瞬间剪贴板已变成 8：存在歧义，保留新内容提示。
        state.refresh(hasImages: true, changeCount: 7, acceptsImages: true)
        let ambiguous = state.dismissForBannerPaste(
            displayedChangeCount: 7,
            currentPasteboardChangeCount: 8
        )
        XCTAssertFalse(ambiguous)
        XCTAssertNil(state.dismissedChangeCount)

        state.refresh(hasImages: true, changeCount: 8, acceptsImages: true)
        XCTAssertEqual(state.visibleChangeCount, 8)

        // 计数完全一致时同步确认并关闭。
        let confirmed = state.dismissForBannerPaste(
            displayedChangeCount: 8,
            currentPasteboardChangeCount: 8
        )
        XCTAssertTrue(confirmed)
        XCTAssertEqual(state.dismissedChangeCount, 8)
        XCTAssertFalse(state.isVisible)

        var recreatedState = ComposerClipboardImageState(dismissStore: sharedStore)
        recreatedState.refresh(hasImages: true, changeCount: 8, acceptsImages: true)
        XCTAssertFalse(recreatedState.isVisible)
    }

    func testCommandSubmitTextViewPasteCapturesChangeCountAtReadTime() {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }

        pasteboard.image = solidImage(size: CGSize(width: 24, height: 24), scale: 1)
        let staleCount = pasteboard.changeCount

        let sharedStore = ComposerClipboardImageDismissStore()
        var state = ComposerClipboardImageState(dismissStore: sharedStore)
        state.refresh(hasImages: true, changeCount: staleCount, acceptsImages: true)
        XCTAssertEqual(state.visibleChangeCount, staleCount)

        // 剪贴板写入新图片后横幅尚未刷新（仍缓存旧计数），直接触发键盘粘贴。
        pasteboard.image = solidImage(size: CGSize(width: 32, height: 32), scale: 1)
        let pastedCount = pasteboard.changeCount
        XCTAssertGreaterThan(pastedCount, staleCount)

        let textView = CommandSubmitTextView()
        textView.pasteboardProvider = { pasteboard }
        var capturedImageCount = 0
        var capturedChangeCount: Int?
        textView.onPasteImages = { images, changeCount in
            capturedImageCount = images.count
            capturedChangeCount = changeCount
            if let changeCount {
                state.dismiss(changeCount: changeCount)
            }
        }

        textView.paste(nil)

        XCTAssertEqual(capturedImageCount, 1)
        XCTAssertEqual(capturedChangeCount, pastedCount)
        XCTAssertEqual(state.dismissedChangeCount, pastedCount)
        XCTAssertFalse(state.isVisible)

        state.refresh(hasImages: true, changeCount: pastedCount, acceptsImages: true)
        XCTAssertFalse(state.isVisible, "键盘粘贴捕获读取瞬间的 changeCount 后，不应再提示同一图片")
    }

    func testCommandSubmitTextViewPasteSkipsDismissAndRefreshesWhenChangeCountAdvancesDuringRead() {
        let pasteboard = AdvancingImagePasteboard(
            initialChangeCount: 7,
            images: [solidImage(size: CGSize(width: 24, height: 24), scale: 1)],
            advanceChangeCountOnImageRead: 1
        )
        let sharedStore = ComposerClipboardImageDismissStore(dismissedChangeCount: 6)
        var state = ComposerClipboardImageState(dismissStore: sharedStore)
        state.refresh(hasImages: true, changeCount: 7, acceptsImages: true)
        XCTAssertEqual(state.visibleChangeCount, 7)

        let textView = CommandSubmitTextView()
        textView.pasteboardProvider = { pasteboard }

        var addedImages: [Data] = []
        var receivedChangeCount: Int??
        var didRefreshNotice = false
        var pasteReadSequence: [String] = []
        textView.onPasteImages = { images, changeCount in
            pasteReadSequence = pasteboard.accessLog
            receivedChangeCount = .some(changeCount)
            if let changeCount {
                state.dismiss(changeCount: changeCount)
            } else {
                didRefreshNotice = true
                state.refresh(
                    hasImages: pasteboard.hasImages,
                    changeCount: pasteboard.changeCount,
                    acceptsImages: true
                )
            }
            addedImages.append(contentsOf: images)
        }

        // 探测可否粘贴时只检查元数据，不得读取剪贴板图片内容。
        XCTAssertTrue(
            textView.canPerformAction(
                #selector(UIResponderStandardEditActions.paste(_:)),
                withSender: nil
            )
        )
        XCTAssertEqual(pasteboard.imagesReadCount, 0)

        textView.paste(nil)

        XCTAssertEqual(pasteReadSequence, ["changeCount:7", "images", "changeCount:8"])
        XCTAssertEqual(addedImages.count, 1, "取图期间剪贴板更新时仍应添加已读到的图片")
        XCTAssertFalse(addedImages[0].isEmpty)
        XCTAssertEqual(receivedChangeCount, .some(nil), "取图前后 changeCount 不一致时应传入 nil 跳过关闭")
        XCTAssertTrue(didRefreshNotice, "跳过关闭时应刷新剪贴板提示")
        XCTAssertEqual(sharedStore.dismissedChangeCount, 6, "共享关闭记录应保持原值，不被写成取图前的旧计数 7 或新计数 8")
        XCTAssertEqual(state.dismissedChangeCount, 6)
        XCTAssertEqual(state.visibleChangeCount, 8, "刷新后横幅应更新到最新剪贴板计数 8")
        XCTAssertTrue(state.isVisible)
    }

    func testPreparingCountIsScopedAndBalanced() {
        var state = ComposerClipboardImageState(dismissStore: ComposerClipboardImageDismissStore())
        let scopeA = ComposerDraftScopeKey.none
        state.beginPreparing(scopeA)
        state.beginPreparing(scopeA)
        XCTAssertTrue(state.isPreparing(scopeA))
        state.endPreparing(scopeA)
        XCTAssertTrue(state.isPreparing(scopeA), "两项处理只结束了一项，仍要挡住发送")
        state.endPreparing(scopeA)
        XCTAssertFalse(state.isPreparing(scopeA))
        state.endPreparing(scopeA)
        XCTAssertFalse(state.isPreparing(scopeA), "多结束一次不会变成负数")
        XCTAssertTrue(state.preparingCountByScope.isEmpty)
    }

    func testAnnotationReplacesTheOpenedCopyWhenTheSameImageIsAttachedTwice() {
        let image = CodexAppServerUserInput.image(url: "data:image/png;base64,AAAA", detail: .auto)
        let other = CodexAppServerUserInput.image(url: "data:image/png;base64,BBBB", detail: .auto)
        let attachments = [image, other, image]
        XCTAssertEqual(ComposerView.annotationReplacementIndex(in: attachments, original: image, preferredIndex: 2), 2)
        XCTAssertEqual(ComposerView.annotationReplacementIndex(in: attachments, original: image, preferredIndex: 1), 0, "位置已对不上时退回第一份同内容附件")
        XCTAssertEqual(ComposerView.annotationReplacementIndex(in: attachments, original: image, preferredIndex: 9), 0)
        XCTAssertNil(ComposerView.annotationReplacementIndex(in: [other], original: image, preferredIndex: 0), "原附件已删除时不替换")
    }

    // MARK: - 标注与裁剪

    func testFittedSizeKeepsAspectRatioInsidePadding() {
        let fitted = ImageAnnotationGeometry.fittedSize(CGSize(width: 2000, height: 1000), in: CGSize(width: 432, height: 800), padding: 16)
        XCTAssertEqual(fitted.width, 400)
        XCTAssertEqual(fitted.height, 200)
        XCTAssertEqual(
            ImageAnnotationGeometry.fittedSize(CGSize(width: 100, height: 100), in: CGSize(width: 20, height: 20), padding: 16),
            .zero
        )
    }

    func testPixelCropRectClampsToImage() {
        let pixels = CGSize(width: 1000, height: 500)
        XCTAssertEqual(
            ImageAnnotationGeometry.pixelCropRect(normalized: CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.5), pixelSize: pixels),
            CGRect(x: 100, y: 100, width: 500, height: 250)
        )
        XCTAssertEqual(
            ImageAnnotationGeometry.pixelCropRect(normalized: CGRect(x: 0.8, y: 0.8, width: 0.5, height: 0.5), pixelSize: pixels),
            CGRect(x: 800, y: 400, width: 200, height: 100),
            "超出图片的部分被裁掉"
        )
        XCTAssertEqual(
            ImageAnnotationGeometry.pixelCropRect(normalized: CGRect(x: 2, y: 2, width: 1, height: 1), pixelSize: pixels),
            CGRect(origin: .zero, size: pixels),
            "完全越界时退回整图"
        )
    }

    func testRenderWithoutStrokesOrCropKeepsOriginalPixelSize() throws {
        let image = solidImage(size: CGSize(width: 300, height: 200), scale: 2)
        let rendered = ImageAnnotationGeometry.render(
            image: image,
            drawing: PKDrawing(),
            canvasSize: CGSize(width: 150, height: 100),
            normalizedCrop: CGRect(x: 0, y: 0, width: 1, height: 1)
        )
        let cgImage = try XCTUnwrap(rendered.cgImage)
        XCTAssertEqual(cgImage.width, 600)
        XCTAssertEqual(cgImage.height, 400)
    }

    func testRenderAppliesCropInPixels() throws {
        let image = solidImage(size: CGSize(width: 300, height: 200), scale: 2)
        let rendered = ImageAnnotationGeometry.render(
            image: image,
            drawing: PKDrawing(),
            canvasSize: CGSize(width: 150, height: 100),
            normalizedCrop: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
        )
        let cgImage = try XCTUnwrap(rendered.cgImage)
        XCTAssertEqual(cgImage.width, 300)
        XCTAssertEqual(cgImage.height, 200)
    }

    func testMountedAnnotationPreservesStrokeAlignmentWhenViewportResizes() async throws {
        let original = solidImage(size: CGSize(width: 400, height: 200), scale: 2)
        let themeSuite = "AnnotationEditorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: themeSuite))
        defer { defaults.removePersistentDomain(forName: themeSuite) }
        let host = UIHostingController(rootView:
            ImageAnnotationEditor(image: original, onCancel: {}, onDone: { _ in })
                .environmentObject(ThemeStore(defaults: defaults))
        )
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let previousWindow = scene?.keyWindow
        let wide = CGSize(width: 650, height: 420)
        let narrow = CGSize(width: 300, height: 650)
        let bounds = CGRect(origin: .zero, size: wide)
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: bounds)
        window.frame = bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        func resize(to size: CGSize) {
            window.frame = CGRect(origin: .zero, size: size)
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
        }

        func annotationCanvas() -> PKCanvasView? {
            func search(_ view: UIView) -> PKCanvasView? {
                (view as? PKCanvasView) ?? view.subviews.lazy.compactMap(search).first
            }
            return search(host.view)
        }

        func waitForLayout(_ condition: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                window.layoutIfNeeded()
                host.view.layoutIfNeeded()
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            return false
        }

        let crop = CGRect(x: 0.5, y: 0.15, width: 0.4, height: 0.5)
        let anchor = CGPoint(x: 0.68, y: 0.3)
        func pointInCrop(_ point: CGPoint) -> CGPoint {
            CGPoint(x: (point.x - crop.minX) / crop.width, y: (point.y - crop.minY) / crop.height)
        }
        let croppedAnchor = pointInCrop(anchor)
        func export(_ canvas: PKCanvasView) -> UIImage {
            ImageAnnotationGeometry.render(
                image: original, drawing: canvas.drawing, canvasSize: canvas.bounds.size, normalizedCrop: crop
            )
        }

        resize(to: wide)
        let ready = try await waitForLayout { (annotationCanvas()?.bounds.width ?? 0) > narrow.width }
        XCTAssertTrue(ready, "The actual PencilKit canvas must be mounted at the larger fit")
        let canvas = try XCTUnwrap(annotationCanvas())
        let documentSize = canvas.bounds.size
        let visibleWidth = canvas.convert(canvas.bounds, to: host.view).width
        XCTAssertEqual(visibleWidth, documentSize.width, accuracy: 0.1, "The initial fit keeps native brush points at their original size")
        let firstPoint = CGPoint(x: anchor.x * documentSize.width, y: anchor.y * documentSize.height)
        canvas.drawing = PKDrawing(strokes: [
            annotationStroke(center: firstPoint, length: documentSize.width * 0.26, color: .red),
        ])
        let firstDrawing = canvas.drawing
        let undoReady = try await waitForLayout { canvas.undoManager != nil }
        XCTAssertTrue(undoReady)
        let undoManager = try XCTUnwrap(canvas.undoManager)
        let groupedByEvent = undoManager.groupsByEvent
        undoManager.groupsByEvent = false
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: canvas) { canvas in canvas.drawing = PKDrawing() }
        undoManager.endUndoGrouping()
        defer {
            undoManager.removeAllActions(withTarget: canvas)
            undoManager.groupsByEvent = groupedByEvent
        }
        let before = export(canvas)
        XCTAssertEqual(before.cgImage?.width, 320)
        XCTAssertEqual(before.cgImage?.height, 200)
        XCTAssertTrue(try isRedAnnotationPixel(in: before, normalizedPoint: croppedAnchor), "The reference stroke must be visible before resize")

        resize(to: narrow)
        let narrowed = try await waitForLayout {
            canvas.convert(canvas.bounds, to: host.view).width < visibleWidth - 100
        }
        XCTAssertTrue(narrowed, "The presentation must genuinely shrink while the editor remains mounted")
        XCTAssertTrue(annotationCanvas() === canvas)
        XCTAssertEqual(canvas.bounds.size, documentSize, "A resize must not change the native drawing coordinates")
        XCTAssertEqual(canvas.drawing.dataRepresentation(), firstDrawing.dataRepresentation())
        let displayedCanvas = canvas.convert(canvas.bounds, to: host.view)
        let displayedAnchor = canvas.convert(firstPoint, to: host.view)
        let hit = host.view.hitTest(displayedAnchor, with: nil)
        XCTAssertTrue(hit === canvas || hit?.isDescendant(of: canvas) == true)
        XCTAssertEqual((displayedAnchor.x - displayedCanvas.minX) / displayedCanvas.width, anchor.x, accuracy: 0.01)
        XCTAssertEqual((displayedAnchor.y - displayedCanvas.minY) / displayedCanvas.height, anchor.y, accuracy: 0.01)
        let after = export(canvas)
        XCTAssertTrue(try isRedAnnotationPixel(in: after, normalizedPoint: croppedAnchor), "The cropped export must still contain the stroke at the same pixel position")
        XCTAssertEqual(after.cgImage?.width, before.cgImage?.width)
        XCTAssertEqual(after.cgImage?.height, before.cgImage?.height)

        let secondAnchor = CGPoint(x: 0.79, y: 0.52)
        let secondDisplayedPoint = CGPoint(
            x: displayedCanvas.minX + secondAnchor.x * displayedCanvas.width,
            y: displayedCanvas.minY + secondAnchor.y * displayedCanvas.height
        )
        let secondPoint = canvas.convert(secondDisplayedPoint, from: host.view)
        XCTAssertEqual(secondPoint.x / documentSize.width, secondAnchor.x, accuracy: 0.01)
        XCTAssertEqual(secondPoint.y / documentSize.height, secondAnchor.y, accuracy: 0.01)
        let secondStroke = annotationStroke(center: secondPoint, length: documentSize.width * 0.14, color: .green)
        canvas.drawing = PKDrawing(strokes: firstDrawing.strokes + [secondStroke])
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: canvas) { canvas in canvas.drawing = firstDrawing }
        undoManager.endUndoGrouping()

        let both = export(canvas)
        XCTAssertTrue(try isRedAnnotationPixel(in: both, normalizedPoint: croppedAnchor))
        let secondInCrop = pointInCrop(secondAnchor)
        let greenPixel = try annotationPixel(in: both, normalizedPoint: secondInCrop)
        XCTAssertGreaterThan(greenPixel.green, 160)
        XCTAssertLessThan(greenPixel.red, 100)
        XCTAssertLessThan(greenPixel.blue, 100)

        XCTAssertTrue(canvas.undoManager === undoManager)
        undoManager.undo()
        XCTAssertEqual(canvas.drawing.dataRepresentation(), firstDrawing.dataRepresentation())
        let afterSecondUndo = export(canvas)
        XCTAssertTrue(try isRedAnnotationPixel(in: afterSecondUndo, normalizedPoint: croppedAnchor))
        let background = try annotationPixel(in: after, normalizedPoint: secondInCrop)
        XCTAssertTrue(try annotationPixel(in: afterSecondUndo, normalizedPoint: secondInCrop) == background)

        resize(to: wide)
        let widened = try await waitForLayout {
            abs(canvas.convert(canvas.bounds, to: host.view).width - visibleWidth) < 1
        }
        XCTAssertTrue(widened)
        XCTAssertEqual(canvas.bounds.size, documentSize)
        let roundTrip = export(canvas)
        XCTAssertTrue(try isRedAnnotationPixel(in: roundTrip, normalizedPoint: croppedAnchor))
        XCTAssertTrue(try annotationPixel(in: roundTrip, normalizedPoint: secondInCrop) == background)
        XCTAssertTrue(canvas.undoManager === undoManager)
        XCTAssertTrue(undoManager.canUndo)
        undoManager.undo()
        XCTAssertTrue(canvas.drawing.strokes.isEmpty)
    }

    private func annotationStroke(center: CGPoint, length: CGFloat, color: UIColor) -> PKStroke {
        let points = (0..<6).map { index in
            PKStrokePoint(
                location: CGPoint(x: center.x + length * (CGFloat(index) / 5 - 0.5), y: center.y),
                timeOffset: Double(index) * 0.01,
                size: CGSize(width: 12, height: 12),
                opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2
            )
        }
        let path = PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: 0))
        return PKStroke(ink: PKInk(.pen, color: color), path: path, randomSeed: 1371)
    }

    private func isRedAnnotationPixel(in image: UIImage, normalizedPoint: CGPoint) throws -> Bool {
        let pixel = try annotationPixel(in: image, normalizedPoint: normalizedPoint)
        return pixel.red > 160 && pixel.blue < 100
    }

    private func annotationPixel(
        in image: UIImage, normalizedPoint: CGPoint
    ) throws -> (red: UInt8, green: UInt8, blue: UInt8) {
        let source = try XCTUnwrap(image.cgImage)
        let patch = try XCTUnwrap(source.cropping(to: CGRect(
            x: Int(CGFloat(source.width) * normalizedPoint.x),
            y: Int(CGFloat(source.height) * normalizedPoint.y),
            width: 1, height: 1
        )))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixel = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return withExtendedLifetime(context) { (pixel[0], pixel[1], pixel[2]) }
    }

    private func solidImage(size: CGSize, scale: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    private final class AdvancingImagePasteboard: ComposerImagePasteboard {
        var hasImages: Bool
        var hasStrings: Bool
        private var currentChangeCount: Int
        private let storedImages: [UIImage]
        private let advanceChangeCountOnImageRead: Int
        private(set) var imagesReadCount = 0
        private(set) var accessLog: [String] = []

        init(
            hasImages: Bool = true,
            hasStrings: Bool = false,
            initialChangeCount: Int,
            images: [UIImage],
            advanceChangeCountOnImageRead: Int = 0
        ) {
            self.hasImages = hasImages
            self.hasStrings = hasStrings
            self.currentChangeCount = initialChangeCount
            self.storedImages = images
            self.advanceChangeCountOnImageRead = advanceChangeCountOnImageRead
        }

        var changeCount: Int {
            accessLog.append("changeCount:\(currentChangeCount)")
            return currentChangeCount
        }

        var images: [UIImage]? {
            imagesReadCount += 1
            accessLog.append("images")
            currentChangeCount += advanceChangeCountOnImageRead
            return storedImages
        }
    }
}
