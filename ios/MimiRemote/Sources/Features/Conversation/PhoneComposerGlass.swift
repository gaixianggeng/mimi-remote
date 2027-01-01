import SwiftUI

/// 只让玻璃背景订阅事件，避免按压和关键帧使编辑器及会话重新布局。
@Observable
final class PhoneComposerPulse {
    enum Kind { case entry, press, submit, cancel }

    struct Event: Equatable {
        let kind: Kind
        let followsPress: Bool
        fileprivate let sequence: UInt

        static let heldGap: CGFloat = 1.6

        func initialGap(current: CGFloat, resting: CGFloat) -> CGFloat {
            // 已结束的长按会重置到初值，需续上贴合位置。中断动画则沿用当前帧，避免快点时跳变。
            guard current == resting else { return current }
            return followsPress ? Self.heldGap : resting - 1.6
        }
    }

    private(set) var event = Event(kind: .cancel, followsPress: false, sequence: 0)

    func trigger(_ kind: Kind) {
        if kind == .cancel && event.kind != .press { return }
        event = Event(kind: kind, followsPress: event.kind == .press, sequence: event.sequence &+ 1)
    }
}

/// 让系统 Button 继续判定点击和滑出取消。按下只给轮廓反馈，实际提交仍由原来的 action 处理。
struct ComposerSubmitButtonStyle: ButtonStyle {
    let reduceMotion: Bool
    let pulse: PhoneComposerPulse?

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        let label = MimiPressButtonStyle(reduceMotion: reduceMotion).makeBody(configuration: configuration)
        if let pulse {
            label
                .onChange(of: configuration.isPressed) { _, pressed in
                    pulse.trigger(pressed ? .press : .cancel)
                }
                .onDisappear { pulse.trigger(.cancel) }
        } else {
            label
        }
    }
}

/// 背景直接使用输入栏已确定的尺寸。动画只改变三片玻璃的位置与中片宽度，
/// 不逐帧测量子视图，也不改变上层编辑器、菜单锚点和命中区。
private struct PhoneGlassLayout: Layout {
    let diameter: CGFloat
    let gap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: diameter * 3, height: diameter))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let inset = (CompactBottomDockMetrics.interItemSpacing - gap) * 0.22
        let side = ProposedViewSize(width: diameter, height: diameter)
        let centerWidth = max(0, bounds.width - 2 * (inset + diameter + gap))
        let x = bounds.minX + inset
        let y = bounds.maxY - diameter
        subviews[0].place(at: CGPoint(x: x, y: y), proposal: side)
        subviews[1].place(
            at: CGPoint(x: x + diameter + gap, y: bounds.minY),
            proposal: ProposedViewSize(width: centerWidth, height: bounds.height)
        )
        subviews[2].place(at: CGPoint(x: bounds.maxX - inset - diameter, y: y), proposal: side)
    }
}

@available(iOS 26.0, *)
private struct PhoneComposerGlass: View {
    @Environment(\.colorScheme) private var scheme
    let diameter: CGFloat
    let pulse: PhoneComposerPulse
    let reduceMotion: Bool

    private var gap: CGFloat { CompactBottomDockMetrics.interItemSpacing }

    var body: some View {
        let glass = Glass.regular.tint(scheme == .dark ? Color.white.opacity(0.08) : nil)
        let button = Color.clear.glassEffect(glass, in: Circle())
        let field = Color.clear.glassEffect(glass, in: .rect(cornerRadius: diameter / 2))
        GlassEffectContainer(spacing: 8.5) {
            if reduceMotion {
                PhoneGlassLayout(diameter: diameter, gap: gap) {
                    button
                    field
                    button
                }
            } else {
                let event = pulse.event
                KeyframeAnimator(initialValue: gap, trigger: event) { spacing in
                    PhoneGlassLayout(diameter: diameter, gap: spacing) {
                        button
                        field
                        button
                    }
                } keyframes: { current in
                    let held = PhoneComposerPulse.Event.heldGap
                    let start = event.initialGap(current: current, resting: gap)
                    MoveKeyframe(start)
                    if event.kind == .cancel {
                        CubicKeyframe(gap, duration: 0.16, startVelocity: 0, endVelocity: 0)
                    } else if event.kind == .press {
                        CubicKeyframe(held, duration: 0.078, startVelocity: (held - start) * 19, endVelocity: 0)
                    } else {
                        let sending = event.kind == .submit
                        let contact: CGFloat = sending ? 0 : 0.55
                        // 先直接向内，在贴合区停留，再用逐次收小的位移回弹。二次回摆仍高于融合阈值。
                        CubicKeyframe(contact, duration: 0.072, startVelocity: (contact - start) * 21, endVelocity: 0)
                        CubicKeyframe(sending ? 0.55 : 1.1, duration: sending ? 0.183 : 0.114, startVelocity: 0, endVelocity: 0)
                        CubicKeyframe(gap + (sending ? 4.8 : 3.4), duration: sending ? 0.118 : 0.105, endVelocity: 0)
                        CubicKeyframe(gap - (sending ? 1.35 : 1.0), duration: 0.100, endVelocity: 0)
                        CubicKeyframe(gap + (sending ? 0.55 : 0.3), duration: 0.088, endVelocity: 0)
                        CubicKeyframe(gap, duration: 0.090, endVelocity: 0)
                    }
                }
            }
        }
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
            PhoneComposerGlass(
                diameter: diameter,
                pulse: phoneComposerPulse,
                reduceMotion: reduceMotion
            )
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
        return AnyView(VStack(alignment: .leading, spacing: 6) {
            if !idle && showsPhoneStatusTray {
                phoneStatusBox(tokens: tokens)
            }
            row
        })
    }

    private var showsPhoneStatusTray: Bool {
        phoneComposerNeedsAttention || sessionStore.selectedOwnershipNotice != nil
            || selectedVisibleThreadGoal != nil || selectedComposerUsageNotice != nil
            || showsRunningControlRow
            || composerTurnSettingsPolicy == .unavailable || composerState.voiceDraftNeedsReview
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
