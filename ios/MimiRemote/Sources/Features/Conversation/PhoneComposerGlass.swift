import SwiftUI

/// 按住是持续状态，输入和提交是一次性动效。每次切换都沿用上一段在此刻的间距。
@MainActor
@Observable
final class PhoneComposerPulse {
    enum Kind { case entry, submit }
    enum Phase: Equatable { case held, release, pulse(Kind) }

    struct Motion {
        static let resting = CompactBottomDockMetrics.interItemSpacing
        static let held: CGFloat = 1.6
        static let fusionDistance: CGFloat = 8.5
        let id: UInt
        let phase: Phase
        let start: TimeInterval
        let timeline: KeyframeTimeline<CGFloat>

        var end: TimeInterval { start + timeline.duration }

        func gap(at time: TimeInterval) -> CGFloat {
            guard time < end else { return phase == .held ? Self.held : Self.resting }
            return timeline.value(time: max(0, time - start))
        }

        init(id: UInt, phase: Phase, start: TimeInterval, from: CGFloat) {
            self.id = id
            self.phase = phase
            self.start = start
            let rest = Self.resting
            switch phase {
            case .held:
                timeline = KeyframeTimeline(initialValue: from) {
                    CubicKeyframe(Self.held, duration: 0.078, startVelocity: (Self.held - from) * 19, endVelocity: 0)
                }
            case .release:
                timeline = KeyframeTimeline(initialValue: from) {
                    CubicKeyframe(rest, duration: 0.15, startVelocity: 0, endVelocity: 0)
                }
            case .pulse(let kind):
                let sending = kind == .submit
                let contact: CGFloat = sending ? 0 : 0.55
                timeline = KeyframeTimeline(initialValue: from) {
                    CubicKeyframe(contact, duration: 0.056, startVelocity: (contact - from) * 27, endVelocity: 0)
                    CubicKeyframe(sending ? 0.55 : 1.1, duration: sending ? 0.166 : 0.108, startVelocity: 0, endVelocity: 0)
                    CubicKeyframe(rest + (sending ? 3.8 : 3.1), duration: 0.098, startVelocity: 0, endVelocity: 0)
                    // 二次回摆与融合阈值保留 1pt 间距，避免回程重新粘住。
                    CubicKeyframe(rest - 0.5, duration: 0.080, startVelocity: 0, endVelocity: 0)
                    CubicKeyframe(rest, duration: 0.060, startVelocity: 0, endVelocity: 0)
                }
            }
        }
    }

    private(set) var motion: Motion?

    func beginPress(at time: TimeInterval = CACurrentMediaTime()) -> UInt {
        transition(to: .held, at: time)
    }

    func endPress(_ id: UInt, at time: TimeInterval = CACurrentMediaTime()) {
        // action 可以先于 isPressed=false。旧按钮移除也不能取消后来的按压。
        guard motion?.id == id, motion?.phase == .held else { return }
        transition(to: .release, at: time)
    }

    func trigger(_ kind: Kind, at time: TimeInterval = CACurrentMediaTime()) {
        // 若系统已先送达松手事件，接管刚开始的 release，不跳回静止间距。
        transition(to: .pulse(kind), at: time)
    }

    @discardableResult
    private func transition(to phase: Phase, at time: TimeInterval) -> UInt {
        let from = motion?.gap(at: time) ?? Motion.resting
        let id = (motion?.id ?? 0) &+ 1
        motion = Motion(id: id, phase: phase, start: time, from: from)
        return id
    }
}

private struct PhonePressFeedback: ViewModifier {
    let pulse: PhoneComposerPulse
    let pressed: Bool
    @State private var pressID: UInt?

    func body(content: Content) -> some View {
        content
            .onChange(of: pressed) { _, pressed in
                if pressed { pressID = pulse.beginPress() } else { release() }
            }
            .onDisappear { release() }
    }

    private func release() {
        guard let pressID else { return }
        self.pressID = nil
        pulse.endPress(pressID)
    }
}

/// 系统 Button 负责点击和滑出取消，仅提交成功路径触发发送回弹。
struct ComposerSubmitButtonStyle: ButtonStyle {
    let reduceMotion: Bool
    let pulse: PhoneComposerPulse?

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        let label = MimiPressButtonStyle(reduceMotion: reduceMotion).makeBody(configuration: configuration)
        if let pulse {
            label.modifier(PhonePressFeedback(pulse: pulse, pressed: configuration.isPressed))
        } else {
            label
        }
    }
}

/// 两侧圆始终对齐前景的命中区。只有中片改变宽度，输入框与菜单锚点不参与逐帧布局。
private struct PhoneGlassLayout: Layout {
    let diameter: CGFloat
    let gap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: diameter * 3, height: diameter))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let side = ProposedViewSize(width: diameter, height: diameter)
        let centerWidth = max(0, bounds.width - 2 * (diameter + gap))
        let y = bounds.maxY - diameter
        subviews[0].place(at: CGPoint(x: bounds.minX, y: y), proposal: side)
        subviews[1].place(
            at: CGPoint(x: bounds.minX + diameter + gap, y: bounds.minY),
            proposal: ProposedViewSize(width: centerWidth, height: bounds.height)
        )
        subviews[2].place(at: CGPoint(x: bounds.maxX - diameter, y: y), proposal: side)
    }
}

@available(iOS 26.0, *)
private struct PhoneComposerGlass: View, Equatable {
    @Environment(\.pixelLength) private var pixelLength
    let diameter: CGFloat
    let pulse: PhoneComposerPulse
    let reduceMotion: Bool
    let tint: Color?
    let border: Color?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pulse === rhs.pulse && lhs.diameter == rhs.diameter && lhs.reduceMotion == rhs.reduceMotion
            && lhs.tint == rhs.tint && lhs.border == rhs.border
    }

    private func surface<S: InsettableShape>(_ shape: S) -> some View {
        Color.clear.glassEffect(.regular.tint(tint), in: shape)
            .overlay {
                if let border {
                    shape.strokeBorder(border, lineWidth: pixelLength)
                        .allowsHitTesting(false)
                }
            }
    }

    var body: some View {
        let button = surface(Circle())
        let field = surface(RoundedRectangle(cornerRadius: diameter / 2, style: .continuous))
        GlassEffectContainer(spacing: PhoneComposerPulse.Motion.fusionDistance) {
            PhoneGlassAnimation(pulse: pulse, reduceMotion: reduceMotion) { spacing in
                PhoneGlassLayout(diameter: diameter, gap: spacing) {
                    button
                    field
                    button
                }
            }
        }
    }
}

/// 只有本层订阅按压和回弹。按住抵达终点后停表，直到下一次操作。
private struct PhoneGlassAnimation<Content: View>: View {
    let pulse: PhoneComposerPulse
    let reduceMotion: Bool
    let content: (CGFloat) -> Content
    @State private var finishedID: UInt?

    var body: some View {
        let motion = reduceMotion ? nil : pulse.motion
        let finished = finishedID == motion?.id
        TimelineView(.animation(paused: motion == nil || finished)) { _ in
            let now = CACurrentMediaTime()
            let spacing = motion.map { $0.gap(at: finished ? $0.end : now) } ?? PhoneComposerPulse.Motion.resting
            content(spacing)
        }
        .task(id: motion?.id) {
            guard let motion else { return }
            let remaining = motion.end - CACurrentMediaTime()
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            guard !Task.isCancelled else { return }
            finishedID = motion.id
        }
    }
}

private enum PhoneRunningStrip {
    static let height = ComposerStatusTrayPlacement.embedded.visualHeight
    static let actionHeight: CGFloat = 26
    static let actionSpacing: CGFloat = 6
    static let gap = (ConversationMetrics.hitTarget - height) / 2
}

struct PhoneRunningActionLabel: View {
    enum Action { case delivery, stop }

    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let title: String
    let action: Action

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let delivery = action == .delivery
        let tint = delivery ? tokens.accentText : tokens.conversationPrimaryText
        HStack(spacing: 4) {
            if !delivery {
                Image(systemName: "stop.fill").imageScale(.small).accessibilityHidden(true)
            }
            Text(title).fixedSize(horizontal: false, vertical: true)
            if delivery {
                Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(minHeight: PhoneRunningStrip.actionHeight)
        .background(tint.opacity(delivery ? 0.09 : 0.055), in: Capsule())
        .opacity(isEnabled ? 1 : 0.5)
        .frame(minWidth: ConversationMetrics.hitTarget, minHeight: ConversationMetrics.hitTarget)
        .contentShape(Rectangle())
    }
}

extension ComposerView {
    var usesPhoneGlassDock: Bool {
        usesIntegratedPhoneComposer && themeStore.interfaceStyle == .glass
    }

    var phoneDockSurface: ComposerCardResolvedSurface {
        ComposerCardResolvedSurface.resolve(
            usesFloatingGlass: composerUsesFloatingGlassSurface,
            interfaceStyle: themeStore.interfaceStyle,
            reduceTransparency: reduceTransparency,
            increasedContrast: colorSchemeContrast == .increased
        )
    }

    var animatesPhoneGlass: Bool {
        usesPhoneGlassDock && !reduceMotion && phoneDockSurface == .liquidGlass
    }

    func pulsePhoneGlass(_ kind: PhoneComposerPulse.Kind) {
        guard animatesPhoneGlass else { return }
        phoneComposerPulse.trigger(kind)
    }

    @ViewBuilder
    private func phoneDockBackground(tokens: ThemeTokens) -> some View {
        let diameter = collapsedPhoneCardHeight
        if #available(iOS 26.0, *), phoneDockSurface == .liquidGlass {
            let colors = tokens.glassChromeColors
            PhoneComposerGlass(
                diameter: diameter,
                pulse: phoneComposerPulse,
                reduceMotion: reduceMotion,
                tint: colors?.tint,
                border: colors?.border
            )
            .equatable()
        } else {
            let button = Color.clear
                .frame(width: diameter, height: diameter)
                .modifier(composerCardSurfaceModifier(shape: Circle(), tokens: tokens, ignoresVoiceAccentBorder: true))
            HStack(alignment: .bottom, spacing: CompactBottomDockMetrics.interItemSpacing) {
                button
                Color.clear.modifier(composerCardSurfaceModifier(
                    shape: RoundedRectangle(cornerRadius: diameter / 2), tokens: tokens, ignoresVoiceAccentBorder: true
                ))
                button
            }
        }
    }

    @inline(never)
    func glassPhoneComposerBox(tokens: ThemeTokens, idle: Bool) -> AnyView {
        let diameter = collapsedPhoneCardHeight
        let showsOptions = !idle || showsCollapsedPermissionWarning || showsModelGridPicker
            || composerState.isGoalModeSelected || composerState.isPlanModeSelected
        let row = HStack(alignment: .bottom, spacing: CompactBottomDockMetrics.interItemSpacing) {
            addContentControlBox(standalone: true)
            HStack(alignment: .bottom, spacing: 2) {
                integratedPhoneEditorBox(tokens: tokens, singleLine: idle)
                if showsOptions {
                    phoneOptionsBox()
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, showsOptions ? 6 : 14)
            .padding(.vertical, PhoneComposerPresentation.verticalInset)
            .frame(maxWidth: .infinity, minHeight: diameter)
            .overlay {
                if let accent = composerActiveVoiceBorderColor(tokens) {
                    RoundedRectangle(cornerRadius: diameter / 2)
                        .strokeBorder(accent, lineWidth: composerCardBorderWidth)
                        .allowsHitTesting(false)
                }
            }
            phoneTrailingActionBox(standalone: true)
                .frame(width: diameter, height: diameter)
        }
        .background { phoneDockBackground(tokens: tokens).allowsHitTesting(false) }
        let running = showsRunningControlRow
        let notices = hasPhoneStatusNotices
        let showsTray = idle ? running && phoneTurnPresentation == .statusRow : running || notices
        let controlsOnly = showsTray && !notices && primaryComposerAction != .stopCurrentReply
        return AnyView(VStack(spacing: controlsOnly ? PhoneRunningStrip.gap : 6) {
            if controlsOnly {
                phoneRunningControlBox(tokens: tokens)
            } else if showsTray {
                phoneStatusBox(tokens: tokens)
            }
            row
        })
    }

    private var hasPhoneStatusNotices: Bool {
        phoneComposerNeedsAttention || sessionStore.selectedOwnershipNotice != nil
            || selectedVisibleThreadGoal != nil || selectedComposerUsageNotice != nil
            || composerTurnSettingsPolicy == .unavailable || composerState.voiceDraftNeedsReview
    }

    @inline(never)
    private func phoneRunningControlBox(tokens: ThemeTokens) -> AnyView {
        let status = runningControlStatus
        let label = HStack(spacing: 4) {
            Image(systemName: status.symbol).accessibilityHidden(true)
            Text(status.title).fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(tokens.conversationSecondaryText)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("composer.controllable")
        let actions = HStack(spacing: PhoneRunningStrip.actionSpacing) {
            runningControlButtons(compact: true)
        }
        let strip = ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                label.padding(.leading, 8)
                actions
            }
            .fixedSize()
            // 只收紧玻璃表面，44pt 热区上下各借 4pt，止于下方输入栏的上沿。
            .padding(.vertical, -PhoneRunningStrip.gap)
            VStack(spacing: 4) {
                label
                ViewThatFits(in: .horizontal) {
                    actions.fixedSize()
                    VStack(spacing: 4) { runningControlButtons(compact: true) }
                }
            }
            .padding(.vertical, 6)
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .padding(.horizontal, 5)
        .modifier(composerCardSurfaceModifier(
            shape: RoundedRectangle(cornerRadius: PhoneRunningStrip.height / 2, style: .continuous),
            tokens: tokens,
            ignoresVoiceAccentBorder: true
        ))
        return AnyView(strip)
    }

    @inline(never)
    private func phoneStatusBox(tokens: ThemeTokens) -> AnyView {
        let tray = VStack(alignment: .leading, spacing: 4) {
            composerStatusHeaderBox()
            if composerTurnSettingsPolicy == .unavailable {
                modelControlBox(showsTitle: true)
            }
            voiceReviewNotice
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(composerCardSurfaceModifier(
            shape: RoundedRectangle(cornerRadius: 20), tokens: tokens, ignoresVoiceAccentBorder: true
        ))
        return AnyView(tray)
    }
}
