import SwiftUI
import XCTest
@testable import MimiRemote

/// 与加载圆环、电脑平台图标一起验证切换电脑时的状态展示。
extension HostStatusStoreTests {
    func testInkReachesStemBeforeDotPeaksAndResetsSeamlessly() {
        func phase(_ seconds: Double) -> ConnectionLoop.Phase {
            ConnectionLoop.Phase(elapsed: seconds)
        }
        XCTAssertEqual(phase(0).intensity, 0)
        XCTAssertEqual(phase(0.72).front, 0.5, accuracy: 0.001)
        XCTAssertEqual(phase(0.72).dot, 0)
        XCTAssertEqual(phase(1.44).front, 1, accuracy: 0.001)
        XCTAssertEqual(phase(1.575).dot, 1, accuracy: 0.001)
        XCTAssertLessThan(phase(1.799).dot, 0.001)
        XCTAssertLessThan(phase(1.799).intensity, 0.001)
        XCTAssertEqual(phase(1.8).front, 0)
        XCTAssertEqual(phase(1.8).dot, 0)
        XCTAssertEqual(phase(2.52).front, phase(0.72).front, accuracy: 0.001)
    }

    func testTemplateHasTransparentCornersAndDetachedDot() throws {
        let mark = try XCTUnwrap(UIImage(named: "LiveActivityAppIcon"))
        XCTAssertEqual(mark.size.width / mark.size.height, 5.0 / 3, accuracy: 0.001)
        let sample = try sampler(for: mark)
        XCTAssertEqual(sample(0, 0).alpha, 0)
        XCTAssertEqual(sample(0.99, 0.99).alpha, 0)
        XCTAssertGreaterThan(sample(0.925, 0.125).alpha, 240)
        XCTAssertEqual(sample(0.925, 0.25).alpha, 0)
    }

    func testHighlightMovesFromFirstStrokeToDotInsideTemplate() throws {
        func sampleFrame(_ elapsed: Double) throws -> Sampler {
            let renderer = ImageRenderer(content: ConnectionLoop.StrokeFrame(elapsed: elapsed).environment(\.colorScheme, .dark))
            renderer.scale = 3
            return try sampler(for: XCTUnwrap(renderer.uiImage))
        }
        let start = try sampleFrame(0.22)
        let finish = try sampleFrame(1.575)
        // 深色外观下笔尖比底色亮。检查左侧上行笔、独立圆点和二者之间的透明留白。
        XCTAssertGreaterThan(start(0.107, 0.57).red, finish(0.107, 0.57).red + 30)
        XCTAssertGreaterThan(finish(0.925, 0.125).red, start(0.925, 0.125).red + 30)
        XCTAssertEqual(finish(0.925, 0.25).alpha, 0)
    }

    private typealias Sampler = (Double, Double) -> (red: Int, alpha: Int)

    func testLaunchHighlightFollowsEnlargedMarkWithoutFillingGaps() throws {
        func frame(_ elapsed: Double) throws -> Sampler {
            let renderer = ImageRenderer(content:
                ConnectionLoop.StrokeFrame(elapsed: elapsed, launchWidth: 180).environment(\.colorScheme, .light)
            )
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size, CGSize(width: 180, height: 108))
            return try sampler(for: image)
        }
        let start = try frame(0.22)
        let finish = try frame(1.575)
        XCTAssertGreaterThan(start(0.107, 0.57).red, finish(0.107, 0.57).red + 30)
        XCTAssertGreaterThan(finish(0.925, 0.125).red, start(0.925, 0.125).red + 30)
        XCTAssertEqual(finish(0.925, 0.25).alpha, 0)
    }

    func testLaunchHighlightRemainsVisibleInDarkIncreasedContrast() throws {
        let (track, ink) = ConnectionLoop.StrokeFrame.colors(scheme: .dark, contrast: .increased, isLaunch: true)
        let traits = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: .dark),
            UITraitCollection(accessibilityContrast: .high)
        ])
        var trackRed: CGFloat = 0, trackGreen: CGFloat = 0, trackBlue: CGFloat = 0, trackAlpha: CGFloat = 0
        var inkRed: CGFloat = 0, inkGreen: CGFloat = 0, inkBlue: CGFloat = 0, inkAlpha: CGFloat = 0
        XCTAssertTrue(UIColor(track).resolvedColor(with: traits).getRed(&trackRed, green: &trackGreen, blue: &trackBlue, alpha: &trackAlpha))
        XCTAssertTrue(UIColor(ink).resolvedColor(with: traits).getRed(&inkRed, green: &inkGreen, blue: &inkBlue, alpha: &inkAlpha))
        XCTAssertGreaterThan(inkRed - trackRed, 0.1)
        XCTAssertGreaterThan(inkGreen - trackGreen, 0.3)
        XCTAssertGreaterThan(inkBlue - trackBlue, 0.3)
    }

    private func sampler(for source: UIImage) throws -> Sampler {
        let image = try XCTUnwrap(source.cgImage)
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return { x, y in
            let offset = (Int(y * Double(h)) * w + Int(x * Double(w))) * 4
            return (Int(pixels[offset]), Int(pixels[offset + 3]))
        }
    }

    func testLightAndDarkStrokeFramesAndWidgetSizes() throws {
        let suite = "ConnectionLoopTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let presentation = MimiTurnActivityPresentation(
            title: "整理项目文档", hasSessionTitle: true, subtitle: "示例项目", runtime: nil,
            status: .completed, statusText: "已完成", summaryText: nil, startDate: .distantPast, deepLink: nil
        )
        for scheme in [ColorScheme.light, .dark] {
            let sample = VStack(spacing: 24) {
                LoadingStateView(
                    title: L10n.formatTemplate(L10n.text("ui.connecting_to_value", language: .simplifiedChinese), arguments: ["Mac"]),
                    message: L10n.text("ui.a_secure_channel_is_being_established_content_appears", language: .simplifiedChinese),
                    indicator: .connection
                )
                .environmentObject(theme)
                .environment(\.scenePhase, .inactive)
                .frame(height: 220)
                HStack(spacing: 20) {
                    ForEach([0.22, 0.66, 1.15, 1.575], id: \.self) { seconds in
                        ConnectionLoop.StrokeFrame(elapsed: seconds)
                    }
                }
                MimiTurnActivityLockScreenView(presentation: presentation, isStale: false, staleText: "")
                MimiLoopMark(width: 25)
            }
            .padding(24)
            .frame(width: 390)
            .background(theme.tokens(for: scheme).workbenchCanvasBackground)
            .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: sample)
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.uiImage)
            let attachment = XCTAttachment(image: image)
            attachment.name = scheme == .dark ? "mi-loop-dark" : "mi-loop-light"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
