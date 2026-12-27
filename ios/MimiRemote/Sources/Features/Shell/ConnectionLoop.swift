import SwiftUI

/// 冷启动和页内连接共用同一条轨迹。调用方决定何时退出，不等待动画播完。
struct ConnectionLoop: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var start = Date()
    var launchWidth: CGFloat?

    static let width: CGFloat = 64
    static let duration: TimeInterval = 1.8

    private static func mark(launchWidth: CGFloat?) -> MimiLoopMark {
        if let launchWidth {
            return MimiLoopMark(width: launchWidth, template: "LaunchLoop")
        }
        return MimiLoopMark(width: width)
    }

    var body: some View {
        if reduceMotion || scenePhase != .active {
            Self.mark(launchWidth: launchWidth)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 60)) { context in
                StrokeFrame(elapsed: context.date.timeIntervalSince(start), launchWidth: launchWidth)
            }
            .accessibilityHidden(true)
        }
    }

    /// 时间只控制笔尖和亮度，不代表网络完成百分比。
    struct Phase {
        let front: CGFloat
        let intensity: Double
        let dot: Double

        init(elapsed: TimeInterval) {
            let t = (max(0, elapsed) / ConnectionLoop.duration).truncatingRemainder(dividingBy: 1)
            front = t / 0.80
            intensity = Self.ease(t / 0.05) * (1 - Self.ease((t - 0.80) / 0.20))
            dot = Self.ease((t - 0.765) / 0.11) * (1 - Self.ease((t - 0.88) / 0.12))
        }

        private static func ease(_ value: Double) -> Double {
            let t = min(max(value, 0), 1)
            return t * t * (3 - 2 * t)
        }
    }

    struct StrokeFrame: View {
        @Environment(\.colorScheme) private var scheme
        @Environment(\.colorSchemeContrast) private var contrast
        let elapsed: TimeInterval
        var launchWidth: CGFloat?

        static func colors(scheme: ColorScheme, contrast: ColorSchemeContrast, isLaunch: Bool) -> (track: Color, ink: Color) {
            let brand = contrast == .increased ? Color.primary : MimiLoopMark.ink(for: scheme)
            let muted = scheme == .dark
                ? Color(red: 124 / 255, green: 99 / 255, blue: 107 / 255)
                : Color(red: 151 / 255, green: 135 / 255, blue: 141 / 255)
            // 开屏从完整的品牌色起笔，避免动画第一帧出现灰色字标。
            // 深色增强对比度下品牌玫瑰色对深底已有高对比度，且能与白色扫光区分。
            let launchTrack = (scheme == .dark && contrast == .increased) ? MimiLoopMark.ink(for: .dark) : brand
            let track = isLaunch ? launchTrack : muted
            let ink = isLaunch ? (scheme == .dark ? .white : MimiLoopMark.ink(for: .dark)) : brand
            return (track, ink)
        }

        var body: some View {
            let phase = Phase(elapsed: elapsed)
            let width = launchWidth ?? ConnectionLoop.width
            let (track, ink) = Self.colors(scheme: scheme, contrast: contrast, isLaunch: launchWidth != nil)
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(track))
                let scale = width / ConnectionLoop.width
                context.scaleBy(x: scale, y: scale)
                // 逐层缩短亮段，让笔尾淡出。扫过回环交叉处时沿书写顺序推进。
                for step in stride(from: 18, through: 1, by: -1) {
                    let length = 0.37 * CGFloat(step) / 18
                    let alpha = 0.27 * (1 - Double(step) / 19)
                    Self.trace(&context, front: phase.front, length: length, ink: ink.opacity(alpha * phase.intensity))
                }
                Self.trace(&context, front: phase.front, length: 0.063, ink: ink.opacity(0.92 * phase.intensity))
                context.fill(Path(Self.dotBounds), with: .color(ink.opacity(phase.dot)))
            }
            .frame(width: width, height: width * 3 / 5)
            .mask { ConnectionLoop.mark(launchWidth: launchWidth) }
        }

        private static func trace(_ context: inout GraphicsContext, front: CGFloat, length: CGFloat, ink: Color) {
            let start = max(0, front - length)
            let end = min(front, 1)
            guard end > start else { return }
            context.stroke(
                guide.trimmedPath(from: start, to: end),
                with: .color(ink),
                style: StrokeStyle(lineWidth: 88 * transform.a, lineCap: .round)
            )
        }

        // artifacts/designs/mi-loop/mimi-b.json 中的 7 段中心线，先倾斜再按弧长裁切。
        // 只用它定位亮色；变宽的弯钩、圆帽和 i 的点都由母版模板精确裁出。
        private static let transform: CGAffineTransform = {
            let scale = ConnectionLoop.width / 776
            let unit = scale * 1.025
            return CGAffineTransform(
                a: unit, b: 0, c: -0.19 * unit, d: unit,
                tx: (505 - 116.885) * scale, ty: (511 - 272.2) * scale
            )
        }()
        private static let dotBounds = CGRect(x: 228, y: -238, width: 120, height: 120).applying(transform)
        private static let guide: Path = {
            var line = Path()
            line.move(to: CGPoint(x: -311, y: 157))
            line.addCurve(to: CGPoint(x: -116, y: -177), control1: CGPoint(x: -309, y: -95), control2: CGPoint(x: -187, y: -177))
            line.addCurve(to: CGPoint(x: -68, y: 78), control1: CGPoint(x: -21, y: -177), control2: CGPoint(x: -31, y: -33))
            line.addCurve(to: CGPoint(x: -167, y: 19), control1: CGPoint(x: -139, y: 276), control2: CGPoint(x: -238, y: 164))
            line.addCurve(to: CGPoint(x: 96, y: -176), control1: CGPoint(x: -120, y: -80), control2: CGPoint(x: 3, y: -176))
            line.addCurve(to: CGPoint(x: 111, y: 89), control1: CGPoint(x: 198, y: -176), control2: CGPoint(x: 111, y: 31))
            line.addCurve(to: CGPoint(x: 288, y: 27), control1: CGPoint(x: 111, y: 210.5), control2: CGPoint(x: 288, y: 191.5))
            line.addLine(to: CGPoint(x: 288, y: -38))
            return line.applying(transform)
        }()
    }
}
