import PencilKit
import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class ComposerClipboardImageTests: XCTestCase {
    func testThumbnailIDsStayAlignedWhenEditingDuplicateImages() {
        var composer = ComposerState()
        let a = CodexAppServerUserInput.image(url: "data:image/png;base64,QUJD")
        let b = CodexAppServerUserInput.localImage(path: "/tmp/fixture.png")
        composer.attachments = [a, .skill(name: "demo", path: "demo"), a]
        let ids = composer.attachmentIDs
        composer.draft = "输入正文"
        XCTAssertEqual(composer.attachmentIDs, ids)
        XCTAssertEqual(ids, composer.attachments.map(\.id))
        let snapshot = composer
        composer.attachments[2] = b
        composer.attachments.removeFirst()
        XCTAssertEqual(composer.attachmentIDs, composer.attachments.map(\.id))
        XCTAssertEqual(snapshot.attachmentIDs, ids)
        composer.attachments.removeAll()
        XCTAssertTrue(composer.attachmentIDs.isEmpty)
    }

    func testUserImageCaptionSourcesAndPathFallback() {
        func images(_ inputs: [CodexAppServerUserInput], role: ConversationMessage.Role = .user)
            -> ConversationMessageContent.UserImages? {
            let message = ConversationMessage(
                role: role, content: "正文 /tmp/fallback.png", turnPayload: .init(input: inputs)
            )
            return ConversationMessageContent(
                message: message, layout: ConversationLayout(containerWidth: 500, horizontalSizeClass: .compact),
                skills: [], retry: { _ in }, stop: {}, previewFile: { _ in throw CancellationError() }
            ).userImages
        }
        let a = CodexAppServerUserInput.image(url: "data:image/png;base64,QUJD")
        let b = CodexAppServerUserInput.localImage(path: "/tmp/second.png")
        let image = images([a, .text(" caption "), b, a])
        XCTAssertEqual(image?.text, "caption")
        XCTAssertEqual(image?.sources, [a, b, a].compactMap(ConversationImageSource.input))
        XCTAssertEqual(images([a])?.text, "")
        XCTAssertNil(images([a], role: .assistant))
        let fallback = images([.text("caption")])
        XCTAssertEqual(fallback?.sources, [.localPath("/tmp/fallback.png")])
        XCTAssertEqual(fallback?.text, "正文")
    }

    // MARK: - 主动粘贴图片

    func testPasteUsesCurrentClipboardImageAsAttachment() throws {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        pasteboard.image = solidImage(size: CGSize(width: 24, height: 24), scale: 1)

        let textView = CommandSubmitTextView()
        textView.pasteboardProvider = { pasteboard }
        var addedImages: [Data] = []
        textView.onPasteImages = { addedImages.append(contentsOf: $0) }
        let currentSize = CGSize(width: 32, height: 32)
        pasteboard.image = solidImage(size: currentSize, scale: 1)
        textView.paste(nil)

        XCTAssertEqual(addedImages.count, 1)
        let data = try XCTUnwrap(addedImages.first)
        XCTAssertEqual(UIImage(data: data)?.size, currentSize)
    }

    func testCheckingPasteAvailabilityDoesNotReadImages() {
        let pasteboard = TrackingImagePasteboard()
        let textView = CommandSubmitTextView()
        textView.pasteboardProvider = { pasteboard }
        textView.onPasteImages = { _ in XCTFail("检查粘贴菜单时不应添加附件") }

        XCTAssertTrue(textView.canPerformAction(
            #selector(UIResponderStandardEditActions.paste(_:)),
            withSender: nil
        ))
        XCTAssertFalse(pasteboard.didReadImages)
    }

    func testPreparingCountIsScopedAndBalanced() {
        var state = ComposerClipboardImageState()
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

    private final class TrackingImagePasteboard: ComposerImagePasteboard {
        let hasImages = true
        let hasStrings = false
        private(set) var didReadImages = false

        var images: [UIImage]? {
            didReadImages = true
            return nil
        }
    }
}
