import SwiftUI

/// 由编辑器的本地提交触发。恢复草稿、会话切换和网络回执都不应重播。
struct PhoneComposerPulse: Equatable {
    enum Kind { case entry, submit }

    private(set) var kind: Kind = .entry
    private var sequence = 0

    mutating func trigger(_ kind: Kind) {
        self.kind = kind
        sequence &+= 1
    }
}

/// 只对三片玻璃做布局动画。上面的编辑器、菜单锚点和命中区使用固定间距。
@available(iOS 26.0, *)
private struct PhoneComposerGlass: View {
    @Environment(\.colorScheme) private var scheme
    let diameter: CGFloat
    let pulse: PhoneComposerPulse
    let reduceMotion: Bool

    private var gap: CGFloat { CompactBottomDockMetrics.interItemSpacing }

    var body: some View {
        GlassEffectContainer(spacing: 8.5) {
            if reduceMotion {
                surfaces(spacing: gap)
            } else {
                KeyframeAnimator(initialValue: gap, trigger: pulse) { spacing in
                    surfaces(spacing: spacing)
                } keyframes: { _ in
                    if pulse.kind == .submit {
                        CubicKeyframe(gap + 3, duration: 0.054)
                        CubicKeyframe(0.6, duration: 0.118)
                        CubicKeyframe(1.2, duration: 0.072)
                        CubicKeyframe(gap + 2, duration: 0.102)
                        CubicKeyframe(gap - 0.55, duration: 0.081)
                        CubicKeyframe(gap, duration: 0.093)
                    } else {
                        CubicKeyframe(1.8, duration: 0.11)
                        CubicKeyframe(gap + 1.35, duration: 0.130)
                        CubicKeyframe(gap, duration: 0.140)
                    }
                }
            }
        }
    }

    private func surfaces(spacing: CGFloat) -> some View {
        let glass = Glass.regular.tint(scheme == .dark ? Color.white.opacity(0.08) : nil)
        let button = Color.clear
            .frame(width: diameter, height: diameter)
            .glassEffect(glass, in: Circle())
        return HStack(alignment: .bottom, spacing: spacing) {
            button
            Color.clear
                .glassEffect(glass, in: .rect(cornerRadius: diameter / 2))
            button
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

    func pulsePhoneGlass(_ kind: PhoneComposerPulse.Kind) {
        guard usesPhoneGlassDock, !reduceMotion, phoneDockSurface == .liquidGlass else { return }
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
