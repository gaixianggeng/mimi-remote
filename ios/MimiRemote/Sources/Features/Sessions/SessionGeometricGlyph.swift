import SwiftUI

/// 会话级数学线框几何图形。
/// 与工作区的实体 MeeGo 头像做明确视觉分层：工作区是饱满容器，会话是轻盈通透的几何指纹。
enum SessionGeometricGlyphKind: Int, CaseIterable, Equatable, Sendable {
    case pentagonalPolyhedron = 0
    case geodesicOrb = 1
    case diamondPrism = 2
    case orbitalSphere = 3
    case hexagonalCrystal = 4
    case nestedOctahedron = 5
    case isometricCube = 6
    case stellatedPrism = 7
}

enum SessionGeometricGlyphVisualState: Equatable, Sendable {
    case normal
    case running
    case needsAttention
}

struct SessionGeometricGlyphSpec: Equatable, Sendable {
    let kind: SessionGeometricGlyphKind
    let paletteIndex: Int
    let breathOffset: Double

    func runningOpacity(at time: TimeInterval) -> Double {
        let phase = time / 2.8 + breathOffset
        return 0.75 + 0.25 * cos(2 * .pi * phase)
    }
}

enum SessionGeometricGlyphResolver {
    static let normalPaletteCount = 6

    /// 跨进程、跨重启稳定的 FNV-1a 64 位哈希；不使用随机种子的 `Hasher`。
    static func stableHash64(_ value: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return hash
    }

    static func spec(for sessionID: String) -> SessionGeometricGlyphSpec {
        let hash = stableHash64(sessionID)
        let kindIndex = Int(hash % UInt64(SessionGeometricGlyphKind.allCases.count))
        let paletteIndex = Int((hash >> 8) % UInt64(normalPaletteCount))
        return SessionGeometricGlyphSpec(
            kind: SessionGeometricGlyphKind(rawValue: kindIndex) ?? .diamondPrism,
            paletteIndex: paletteIndex,
            // 同一会话在列表和侧栏同步，不同会话错开呼吸，避免整列同时变暗。
            breathOffset: Double(hash & 0xff) / 256
        )
    }

    static func visualState(
        for session: AgentSession,
        foregroundActivity: SessionForegroundActivity? = nil,
        kind: SessionSidebarSectionKind? = nil
    ) -> SessionGeometricGlyphVisualState {
        if let kind {
            switch kind {
            case .needYou:
                return .needsAttention
            case .running:
                return .running
            case .justCompleted, .pinned, .recent:
                return .normal
            }
        }
        let status = session.displayStatus(foregroundActivity: foregroundActivity)
        switch status.tone {
        case .warning, .danger:
            return .needsAttention
        case .active:
            return .running
        case .complete, .neutral:
            return .normal
        }
    }

    static func strokeColor(
        paletteIndex: Int,
        state: SessionGeometricGlyphVisualState,
        colorScheme: ColorScheme
    ) -> Color {
        let isDark = colorScheme == .dark
        switch state {
        case .needsAttention:
            return isDark ? Color(red: 1.0, green: 0.51, blue: 0.48) : Color(red: 0.84, green: 0.24, blue: 0.24)
        case .running:
            return isDark ? Color(red: 0.42, green: 0.70, blue: 1.0) : Color(red: 0.12, green: 0.44, blue: 0.88)
        case .normal:
            let darkPalette: [Color] = [
                Color(red: 0.84, green: 0.63, blue: 0.36), // 暖赭金
                Color(red: 0.85, green: 0.48, blue: 0.32), // 陶土橙
                Color(red: 0.42, green: 0.76, blue: 0.64), // 青玉绿
                Color(red: 0.62, green: 0.57, blue: 0.91), // 柔薰衣草
                Color(red: 0.48, green: 0.66, blue: 0.91), // 雾霭蓝
                Color(red: 0.85, green: 0.52, blue: 0.60), // 灰玫瑰铜
            ]
            let lightPalette: [Color] = [
                Color(red: 0.64, green: 0.43, blue: 0.14),
                Color(red: 0.69, green: 0.31, blue: 0.16),
                Color(red: 0.16, green: 0.52, blue: 0.40),
                Color(red: 0.40, green: 0.34, blue: 0.72),
                Color(red: 0.20, green: 0.44, blue: 0.74),
                Color(red: 0.68, green: 0.28, blue: 0.38),
            ]
            let palette = isDark ? darkPalette : lightPalette
            let safeIndex = abs(paletteIndex) % palette.count
            return palette[safeIndex]
        }
    }
}

struct SessionGeometricGlyph: View {
    @Environment(\.colorScheme) private var colorScheme

    let sessionID: String
    var state: SessionGeometricGlyphVisualState = .normal
    var size: CGFloat = 20
    var showsStatusPip: Bool = false
    var pipCutoutColor: Color = .clear
    var animatesWhenRunning: Bool = true

    var body: some View {
        let spec = SessionGeometricGlyphResolver.spec(for: sessionID)
        let color = SessionGeometricGlyphResolver.strokeColor(
            paletteIndex: spec.paletteIndex,
            state: state,
            colorScheme: colorScheme
        )

        GeometricGlyphArtwork(spec: spec, color: color, animates: state == .running && animatesWhenRunning)
            .frame(width: size, height: size)
            .overlay(alignment: .topTrailing) {
                if showsStatusPip && state != .normal {
                    Circle()
                        .fill(color)
                        .frame(width: max(6, size * 0.32), height: max(6, size * 0.32))
                        .overlay {
                            Circle()
                                .stroke(pipCutoutColor, lineWidth: 1.4)
                        }
                        .offset(x: 1.5, y: -1.5)
                }
            }
            .accessibilityHidden(true)
    }
}

/// 列表和进度卡共享绘制路径、时钟和减少动态效果的处理。动画只更新图标。
struct GeometricGlyphArtwork: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let spec: SessionGeometricGlyphSpec
    let color: Color
    let animates: Bool
    var rotationPeriod: TimeInterval = 14
    var breathIntensity: Double = 1

    var body: some View {
        if animates && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { context in
                let time = context.date.timeIntervalSinceReferenceDate
                let progress = time.truncatingRemainder(dividingBy: rotationPeriod) / rotationPeriod
                glyphCanvas(kind: spec.kind, color: color)
                    .rotationEffect(.degrees(progress * 360))
                    .opacity(1 - (1 - spec.runningOpacity(at: time)) * breathIntensity)
            }
        } else {
            glyphCanvas(kind: spec.kind, color: color)
        }
    }

    private func glyphCanvas(kind: SessionGeometricGlyphKind, color: Color) -> some View {
        Canvas { context, canvasSize in
            let s = min(canvasSize.width, canvasSize.height)
            let scale = s / 24.0
            let ox = (canvasSize.width - 24.0 * scale) / 2.0
            let oy = (canvasSize.height - 24.0 * scale) / 2.0
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: ox + x * scale, y: oy + y * scale)
            }

            let outerStyle = StrokeStyle(lineWidth: max(1.15, 1.45 * scale), lineCap: .round, lineJoin: .round)
            let innerStyle = StrokeStyle(lineWidth: max(0.85, 1.05 * scale), lineCap: .round, lineJoin: .round)

            var outer = Path()
            var inner = Path()

            switch kind {
            case .pentagonalPolyhedron:
                outer.addLines([pt(12, 3), pt(20, 8.2), pt(16.2, 19.4), pt(7.8, 19.4), pt(4, 8.2), pt(12, 3)])
                inner.move(to: pt(12, 3)); inner.addLine(to: pt(12, 12.6))
                inner.move(to: pt(4, 8.2)); inner.addLine(to: pt(12, 12.6))
                inner.move(to: pt(20, 8.2)); inner.addLine(to: pt(12, 12.6))
                inner.move(to: pt(7.8, 19.4)); inner.addLine(to: pt(12, 12.6))
                inner.move(to: pt(16.2, 19.4)); inner.addLine(to: pt(12, 12.6))

            case .geodesicOrb:
                outer.addEllipse(in: CGRect(x: ox + 3.5 * scale, y: oy + 3.5 * scale, width: 17 * scale, height: 17 * scale))
                let center = pt(12, 12)
                for degrees in [-28.0, 32.0] {
                    var ring = Path()
                    ring.addEllipse(in: CGRect(x: -8.5 * scale, y: -3.7 * scale, width: 17 * scale, height: 7.4 * scale))
                    let t = CGAffineTransform(translationX: center.x, y: center.y)
                        .rotated(by: CGFloat(degrees * .pi / 180))
                    inner.addPath(ring, transform: t)
                }

            case .diamondPrism:
                outer.addLines([pt(12, 3), pt(20, 9.2), pt(12, 21), pt(4, 9.2), pt(12, 3)])
                inner.move(to: pt(4, 9.2)); inner.addLine(to: pt(20, 9.2))
                inner.addLines([pt(12, 3), pt(8.4, 9.2), pt(12, 21), pt(15.6, 9.2), pt(12, 3)])

            case .orbitalSphere:
                outer.addEllipse(in: CGRect(x: ox + 3.6 * scale, y: oy + 3.6 * scale, width: 16.8 * scale, height: 16.8 * scale))
                let center = pt(12, 12)
                var meridian = Path()
                meridian.addEllipse(in: CGRect(x: -4.1 * scale, y: -8.4 * scale, width: 8.2 * scale, height: 16.8 * scale))
                inner.addPath(meridian, transform: CGAffineTransform(translationX: center.x, y: center.y).rotated(by: 0.42))
                var equator = Path()
                equator.addEllipse(in: CGRect(x: -8.4 * scale, y: -4.1 * scale, width: 16.8 * scale, height: 8.2 * scale))
                inner.addPath(equator, transform: CGAffineTransform(translationX: center.x, y: center.y).rotated(by: -0.32))

            case .hexagonalCrystal:
                outer.addLines([pt(12, 3), pt(19.5, 7.3), pt(19.5, 16.7), pt(12, 21), pt(4.5, 16.7), pt(4.5, 7.3), pt(12, 3)])
                inner.move(to: pt(4.5, 7.3)); inner.addLine(to: pt(12, 11.8)); inner.addLine(to: pt(19.5, 7.3))
                inner.move(to: pt(12, 11.8)); inner.addLine(to: pt(12, 21))
                inner.move(to: pt(12, 3)); inner.addLine(to: pt(19.5, 16.7))
                inner.move(to: pt(12, 3)); inner.addLine(to: pt(4.5, 16.7))

            case .nestedOctahedron:
                outer.addLines([pt(12, 3.2), pt(20.2, 12), pt(12, 20.8), pt(3.8, 12), pt(12, 3.2)])
                inner.addLines([pt(12, 6.8), pt(16.8, 12), pt(12, 17.2), pt(7.2, 12), pt(12, 6.8)])
                inner.move(to: pt(12, 3.2)); inner.addLine(to: pt(12, 20.8))
                inner.move(to: pt(3.8, 12)); inner.addLine(to: pt(20.2, 12))

            case .isometricCube:
                outer.addLines([pt(12, 3.2), pt(19.6, 7.6), pt(19.6, 16.4), pt(12, 20.8), pt(4.4, 16.4), pt(4.4, 7.6), pt(12, 3.2)])
                inner.move(to: pt(4.4, 7.6)); inner.addLine(to: pt(12, 12)); inner.addLine(to: pt(19.6, 7.6))
                inner.move(to: pt(12, 12)); inner.addLine(to: pt(12, 20.8))
                inner.move(to: pt(12, 3.2)); inner.addLine(to: pt(12, 12))

            case .stellatedPrism:
                outer.addLines([pt(12, 3), pt(19.6, 16.4), pt(4.4, 16.4), pt(12, 3)])
                inner.addLines([pt(12, 21), pt(19.6, 7.6), pt(4.4, 7.6), pt(12, 21)])
            }

            context.stroke(inner, with: .color(color.opacity(0.62)), style: innerStyle)
            context.stroke(outer, with: .color(color), style: outerStyle)
        }
    }
}
