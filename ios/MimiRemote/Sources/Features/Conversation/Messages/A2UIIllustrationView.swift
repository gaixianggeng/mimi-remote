import SwiftUI

extension Color {
    fileprivate init(illustration rgb: UInt32) {
        self.init(.sRGB, red: Double(rgb >> 16) / 255,
                  green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

/// Keep a scene's accent inside its own controls. In light mode constrain
/// relative luminance to 0.16 for white type, in dark mode raise it to 0.35
/// for black type. Mixing in linear space keeps the contrast predictable.
struct A2UISceneAccent {
    let fill: Color
    let text: Color

    init(_ rgb: UInt32, scheme: ColorScheme) {
        func linear(_ component: UInt32) -> Double {
            let v = Double(component & 255) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let r = linear(rgb >> 16), g = linear(rgb >> 8), b = linear(rgb)
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        func adjusted(_ channel: Double) -> Double {
            if scheme == .light, luminance > 0.16 { return channel * 0.16 / luminance }
            if scheme == .dark, luminance < 0.35 {
                return channel + (1 - channel) * (0.35 - luminance) / (1 - luminance)
            }
            return channel
        }
        fill = Color(.sRGBLinear, red: adjusted(r), green: adjusted(g), blue: adjusted(b))
        text = scheme == .dark ? .black : .white
    }
}

extension EnvironmentValues {
    @Entry var a2uiAccent: A2UISceneAccent?
}

/// Coordinates in a 1000 by 1000 viewBox stretch with the host. A circle
/// radius and stroke width are fractions of the shorter side.
struct A2UIIllustrationView: View {
    let image: A2UISurface.Illustration
    let form: A2UIForm
    var live = true
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let minimum: CGFloat = live ? (typeSize.isAccessibilitySize ? 232 : 166) : 114
        Color.clear
            .aspectRatio(image.aspect, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .frame(minHeight: minimum, maxHeight: live ? 340 : 198)
            .background {
                LinearGradient(colors: image.gradient.map(Color.init(illustration:)),
                               startPoint: .top, endPoint: .bottom)
            }
            .overlay {
                A2UIArtwork(layers: image.layers)
                    .equatable()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: image.label))
                    .accessibilityIdentifier("conversation.visual.canvas")
            }
            .overlay {
                if let id = image.child, case .ring(let ring) = form.surface.nodes[id] {
                    GeometryReader { proxy in
                        let height = proxy.size.height
                        let ratio: CGFloat = typeSize.isAccessibilitySize ? 0.82 : 0.7
                        A2UIRingView(id: id, ring: ring, form: form, live: live)
                            .frame(height: min(height - 14, max(live ? 130 : 84, height * ratio)))
                            .position(x: proxy.size.width / 2, y: height * 0.45)
                    }
                }
            }
            .clipped()
    }
}

/// Geometry does not depend on timer ticks or form edits. Keep the layers
/// as vector paths so the host can reuse them without a separate drawing surface.
private struct A2UIArtwork: View, Equatable {
    let layers: [A2UISurface.Illustration.Layer]

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                ForEach(layers.indices, id: \.self) { index in
                    let layer = layers[index]
                    let shape = path(layer, in: proxy.size)
                    switch layer {
                    case .circle(_, _, _, let ink), .polygon(_, let ink):
                        shape.fill(Color(illustration: ink))
                    case .curve(_, let ink, let width):
                        let unit = min(proxy.size.width, proxy.size.height) / 1_000
                        shape.stroke(Color(illustration: ink),
                                     style: StrokeStyle(lineWidth: width * unit, lineCap: .round, lineJoin: .round))
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }

    private func path(_ layer: A2UISurface.Illustration.Layer, in size: CGSize) -> Path {
        let x = size.width / 1_000
        let y = size.height / 1_000
        func point(_ coords: [Double], _ index: Int) -> CGPoint {
            CGPoint(x: coords[index] * x, y: coords[index + 1] * y)
        }
        switch layer {
        case .circle(let cx, let cy, let r, _):
            let radius = r * min(x, y)
            return Path(ellipseIn: CGRect(x: cx * x - radius, y: cy * y - radius, width: 2 * radius, height: 2 * radius))
        case .polygon(let coordinates, _):
            return Path { path in
                path.move(to: point(coordinates, 0))
                for index in stride(from: 2, to: coordinates.count, by: 2) {
                    path.addLine(to: point(coordinates, index))
                }
                path.closeSubpath()
            }
        case .curve(let coordinates, _, _):
            return Path { path in
                path.move(to: point(coordinates, 0))
                for index in stride(from: 2, to: coordinates.count, by: 4) {
                    path.addQuadCurve(to: point(coordinates, index + 2), control: point(coordinates, index))
                }
            }
        }
    }
}

struct A2UIRingView: View {
    let id: String
    let ring: A2UISurface.Ring
    let form: A2UIForm
    var live = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var captionSize: CGFloat = 14

    var body: some View {
        if case .field(let source) = ring.input, let clock = form.countdown(source) {
            A2UIClockReader(clock: clock, live: live) { reading in
                dial(reading.fraction, text: reading.time, spoken: reading.description)
            }
        } else if let value = form.fraction(for: ring) {
            let text = value.formatted(.percent.precision(.fractionLength(0...1)))
            dial(value, text: text, spoken: text)
        }
    }

    private func dial(_ fraction: Double, text: String, spoken: String) -> some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height, 234)
            let tint = A2UISceneAccent(ring.tint, scheme: .light).fill
            let ink = Color(illustration: 0x173C36)
            ZStack {
                Circle().fill(Color(illustration: 0xFFF6E3))
                    .overlay { Circle().stroke(.white.opacity(0.48), lineWidth: 7) }
                    .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
                Circle().strokeBorder(ink.opacity(0.15), lineWidth: 2)
                Circle().inset(by: 1.5)
                    .trim(from: 0, to: fraction)
                    .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                A2UIRingTicks().stroke(ink.opacity(0.55), lineWidth: 1)
                    .padding(side * 0.044)
                Circle().fill(tint).frame(width: 9, height: 9)
                    .offset(y: -side / 2 + 1.5)
                    .rotationEffect(.degrees(fraction * 360))
                VStack(spacing: side * 0.022) {
                    Text(verbatim: ring.label)
                        .font(.system(size: min(side * 0.11, captionSize), weight: .semibold))
                        .tracking(ring.label.count < 5 ? 1.3 : 0)
                        .minimumScaleFactor(0.75).lineLimit(2).multilineTextAlignment(.center)
                    Text(verbatim: text)
                        .font(.system(size: side * 0.25, weight: .semibold, design: .rounded))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.48)
                        .contentTransition(.identity)
                        .transaction { $0.animation = nil }
                }
                .foregroundStyle(ink)
                .frame(width: side * 0.78)
            }
            .frame(width: side, height: side)
            .animation(reduceMotion || !live ? nil : .easeInOut(duration: 0.22), value: fraction)
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: ring.label))
        .accessibilityValue(Text(verbatim: spoken))
        .accessibilityIdentifier("conversation.visual.ring.\(id)")
    }
}

private struct A2UIRingTicks: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            let radius = min(rect.width, rect.height) / 2
            for i in 0..<60 {
                let angle = Double(i) * .pi / 30
                let dx = cos(angle)
                let dy = sin(angle)
                let inner = radius * (i.isMultiple(of: 5) ? 0.91 : 0.956)
                path.move(to: CGPoint(x: rect.midX + dx * inner, y: rect.midY + dy * inner))
                path.addLine(to: CGPoint(x: rect.midX + dx * radius, y: rect.midY + dy * radius))
            }
        }
    }
}
