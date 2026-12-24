import A2UICore
import A2UISwiftUI
import SwiftUI

extension EnvironmentValues {
    @Entry var a2uiCardRuntime: A2UICardRuntime? = nil
    @Entry var a2uiAccent: A2UISceneAccent? = nil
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

/// 注册 `urn:mimi:visuals:1` 的 5 个官方 SwiftUI `ComponentImplementation`。
@MainActor
enum A2UIMimiVisualCatalog {
    static let catalog: Catalog<ComponentImplementation> = Catalog(
        id: A2UIVisualSchema.catalogID,
        protocolVersion: .v10,
        components: [
            ComponentImplementation(api: A2UIVisualSchema.illustrationAPI) { node in
                A2UIIllustrationNodeView(node: node)
            },
            ComponentImplementation(api: A2UIVisualSchema.progressRingAPI) { node in
                A2UIProgressRingNodeView(node: node)
            },
            ComponentImplementation(api: A2UIVisualSchema.countdownAPI) { node in
                A2UICountdownNodeView(node: node)
            },
            ComponentImplementation(api: A2UIVisualSchema.presetsAPI) { node in
                A2UIPresetsNodeView(node: node)
            },
            ComponentImplementation(api: A2UIVisualSchema.conditionalAPI) { node in
                A2UIConditionalNodeView(node: node)
            },
        ],
        functions: []
    )
}

extension Color {
    fileprivate init(illustration rgb: UInt32) {
        self.init(.sRGB, red: Double(rgb >> 16) / 255,
                  green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

// MARK: - Illustration & Artwork

private struct A2UIIllustrationNodeView: View {
    let node: Node
    @Environment(\.a2uiCardRuntime) private var runtime

    var body: some View {
        if let runtime, let image = runtime.document.visuals.illustrations[node.id] {
            // 隔离官方 ComponentNodeView 外层 `a2ui-<id>` 标识，保留画布与内嵌进度环各自的无障碍标识。
            A2UIIllustrationView(image: image, runtime: runtime, childNode: node.child(for: "child"))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityElement(children: .contain)
        }
    }
}

/// Coordinates in a 1000 by 1000 viewBox stretch with the host. A circle
/// radius and stroke width are fractions of the shorter side.
struct A2UIIllustrationView: View {
    let image: A2UIIllustration
    @ObservedObject var runtime: A2UICardRuntime
    let childNode: Node?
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
                if let childNode, let ring = runtime.document.visuals.rings[childNode.id] {
                    GeometryReader { proxy in
                        let height = proxy.size.height
                        let ratio: CGFloat = typeSize.isAccessibilitySize ? 0.82 : 0.7
                        A2UIRingView(id: childNode.id, ring: ring, runtime: runtime, live: live)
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
    let layers: [A2UIIllustration.Layer]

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

    private func path(_ layer: A2UIIllustration.Layer, in size: CGSize) -> Path {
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

// MARK: - ProgressRing

private struct A2UIProgressRingNodeView: View {
    let node: Node
    @Environment(\.a2uiCardRuntime) private var runtime
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let runtime, let ring = runtime.document.visuals.rings[node.id] {
            // 独立放入 Column/Row/Conditional 时显式提供可读高度，避免 GeometryReader 在滚动容器内退化为 10pt。
            let diameter: CGFloat = typeSize.isAccessibilitySize ? 196 : 168
            A2UIRingView(id: node.id, ring: ring, runtime: runtime)
                .frame(minWidth: 120, idealWidth: diameter, maxWidth: .infinity)
                .frame(height: diameter)
                .accessibilityElement(children: .contain)
        }
    }
}

struct A2UIRingView: View {
    let id: String
    let ring: A2UIProgressRing
    @ObservedObject var runtime: A2UICardRuntime
    var live = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var captionSize: CGFloat = 14

    var body: some View {
        if case .field(let source) = ring.input, let clock = runtime.countdown(for: source) {
            A2UIClockReader(clock: clock, live: live) { reading in
                dial(reading.fraction, text: reading.time, spoken: reading.description)
            }
        } else if let value = runtime.fraction(for: ring) {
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

// MARK: - Countdown & Clock Reader

/// Only the small numeric readout and playback controls tick. Neither the
/// conversation store nor the editable form changes when a second elapses.
struct A2UIClockReader<Content: View>: View {
    let clock: A2UICountdown
    var live = true
    var phaseOnly = false
    @ViewBuilder var content: (A2UICountdown.Reading) -> Content
    @Environment(\.scenePhase) private var phase
    @State private var visible = false
    @State private var now = A2UICountdown.Instant.now

    private struct Schedule: Equatable {
        let clock: A2UICountdown
        let phaseOnly: Bool
    }

    var body: some View {
        let active = live && visible && phase == .active
        content(clock.reading(at: live ? max(now, .now) : now))
            .onAppear { visible = true }
            .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
            .onDisappear { visible = false }
            .task(id: active ? Schedule(clock: clock, phaseOnly: phaseOnly) : nil) {
                guard active else { return }
                now = .now
                while let next = clock.nextChange(after: now, phaseOnly: phaseOnly) {
                    do { try await ContinuousClock().sleep(until: next) } catch { return }
                    guard !Task.isCancelled else { return }
                    now = .now
                }
            }
    }
}

private struct A2UICountdownNodeView: View {
    let node: Node
    @Environment(\.a2uiCardRuntime) private var runtime

    var body: some View {
        if let runtime, let field = runtime.document.fieldByID[node.id] {
            A2UITimingControls(field: field, runtime: runtime)
                .accessibilityElement(children: .contain)
        }
    }
}

struct A2UITimingControls: View {
    let field: A2UIFieldDescriptor
    @ObservedObject var runtime: A2UICardRuntime
    @Environment(\.a2uiAccent) private var accent
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.colorScheme) private var scheme

    private var colors: ThemeTokens { theme.tokens(for: scheme) }

    var body: some View {
        if let clock = runtime.countdown(for: field.id) {
            A2UIClockReader(clock: clock, phaseOnly: runtime.hasVisibleRing(for: field.id)) { reading in
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        detail(reading).fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 2)
                        actions(reading).fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        detail(reading)
                        actions(reading).frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
        }
    }

    private func detail(_ reading: A2UICountdown.Reading) -> some View {
        let paired = runtime.hasVisibleRing(for: field.id)
        let currentValue = runtime.valuesByFieldID[field.id] ?? field.defaultValue
        let formatted = currentValue.formattedText(for: field.kind, emptySelectionLabel: "")
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: field.label + " · " + formatted)
                .font(theme.uiFont(.subheadline, weight: .semibold))
                .foregroundStyle(colors.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            if !paired || reading.phase != .ready {
                Text(verbatim: paired ? reading.phase.description : reading.description)
                    .font(theme.uiFont(paired ? .footnote : .body))
                    .monospacedDigit()
                    .foregroundStyle(paired ? colors.secondaryText : colors.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("conversation.visual.state.\(field.id)")
            }
        }
    }

    private func actions(_ reading: A2UICountdown.Reading) -> some View {
        HStack(spacing: 8) {
            Button {
                runtime.resetClock(field.id)
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(theme.uiFont(.body, weight: .medium))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(reading.phase == .ready)
            .foregroundStyle(colors.secondaryText)
            .accessibilityLabel(L10n.text("ui.a2ui_clock_reset"))
            .accessibilityIdentifier("conversation.visual.reset.\(field.id)")

            Button {
                runtime.toggleClock(field.id, expecting: reading.phase)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: reading.phase == .running ? "pause.fill" : "play.fill")
                        .accessibilityHidden(true)
                    Text(verbatim: reading.phase.action)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(theme.uiFont(.subheadline, weight: .semibold))
                .padding(.horizontal, 18).padding(.vertical, 5)
                .frame(minWidth: 94, minHeight: 44)
                .contentShape(Capsule())
                .background(accent?.fill ?? colors.primaryAction, in: Capsule())
                .foregroundStyle(accent?.text ?? colors.primaryActionForeground)
            }
            .disabled(runtime.hasUnresolvedConflicts)
            .accessibilityLabel(Text(verbatim: reading.phase.action))
            .accessibilityIdentifier("conversation.visual.toggle.\(field.id)")
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Presets & Conditional

private struct A2UIPresetsNodeView: View {
    let node: Node
    @Environment(\.a2uiCardRuntime) private var runtime

    var body: some View {
        if let runtime, let presets = runtime.document.visuals.presets[node.id] {
            A2UIPresetsView(id: node.id, presets: presets, runtime: runtime)
                .accessibilityElement(children: .contain)
        }
    }
}

struct A2UIPresetsView: View {
    let id: String
    let presets: A2UIPresets
    @ObservedObject var runtime: A2UICardRuntime
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let field = runtime.document.fieldByID[presets.target] {
            VStack(alignment: .leading, spacing: 6) {
                if let label = presets.label {
                    Text(verbatim: label)
                        .font(theme.uiFont(.footnote, weight: .medium))
                        .foregroundStyle(theme.tokens(for: scheme).secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let clock = runtime.countdown(for: field.id) {
                    A2UIClockReader(clock: clock, phaseOnly: true) { reading in
                        choices(field).disabled(reading.phase == .running)
                    }
                } else {
                    choices(field)
                }
            }
        }
    }

    private func choices(_ field: A2UIFieldDescriptor) -> some View {
        let current = runtime.valuesByFieldID[field.id] ?? field.defaultValue
        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 94), spacing: 8)],
            alignment: .leading,
            spacing: 8
        ) {
            ForEach(Array(presets.values.enumerated()), id: \.element) { index, number in
                let value = A2UIFieldValue.number(number)
                let title = value.formattedText(for: field.kind, emptySelectionLabel: "")
                let selected = A2UIFieldValue.semanticallyEqual(current, value)
                A2UIChip(title: title, selected: selected) {
                    runtime.applyPreset(number, for: field.id)
                }
                .accessibilityIdentifier("conversation.visual.preset.\(id).\(index)")
            }
        }
    }
}

private struct A2UIChip: View {
    let title: String
    let selected: Bool
    let activate: () -> Void
    @Environment(\.a2uiAccent) private var accent
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let colors = theme.tokens(for: scheme)
        Button(action: activate) {
            HStack(spacing: 6) {
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                Text(verbatim: title)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.center)
            }
            .font(theme.uiFont(.subheadline, weight: selected ? .semibold : .medium))
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(selected ? (accent?.text ?? colors.primaryActionForeground) : colors.primaryText)
            .background(selected ? (accent?.fill ?? colors.primaryAction) : colors.surface, in: Capsule())
            .overlay { Capsule().strokeBorder(colors.border) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct A2UIConditionalNodeView: View {
    let node: Node
    @Environment(\.a2uiCardRuntime) private var runtime

    var body: some View {
        if let runtime, let branch = runtime.document.visuals.conditionals[node.id] {
            // 通过独立子视图以 @ObservedObject 订阅 runtime，确保单选切换时条件分支实时刷新。
            A2UIConditionalView(node: node, branch: branch, runtime: runtime)
                .accessibilityElement(children: .contain)
        }
    }
}

private struct A2UIConditionalView: View {
    let node: Node
    let branch: A2UIConditional
    @ObservedObject var runtime: A2UICardRuntime

    var body: some View {
        if let targetID = runtime.activeChildID(for: branch) {
            if let child = node.child(for: "child"), child.id == targetID {
                ComponentNodeView(node: child)
            } else if let otherwise = node.child(for: "otherwise"), otherwise.id == targetID {
                ComponentNodeView(node: otherwise)
            }
        }
    }
}
