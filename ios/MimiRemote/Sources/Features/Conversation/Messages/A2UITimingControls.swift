import SwiftUI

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

struct A2UITimingControls: View {
    let field: A2UISurface.Field
    let panel: A2UIPanel
    @Environment(\.a2uiAccent) private var accent
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.colorScheme) private var scheme
    var typography = A2UITypography()

    private var colors: ThemeTokens { theme.tokens(for: scheme) }

    var body: some View {
        if let form = panel.form, let clock = form.countdown(field.id) {
            A2UIClockReader(clock: clock, phaseOnly: form.hasVisibleRing(for: field.id)) { reading in
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        detail(form, reading).fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 2)
                        actions(reading).fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        detail(form, reading)
                        actions(reading).frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
        }
    }

    private func detail(_ form: A2UIForm, _ reading: A2UICountdown.Reading) -> some View {
        let paired = form.hasVisibleRing(for: field.id)
        return VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: field.label + " · " + field.display(form.value(for: field)))
                .font(theme.uiFont(size: typography.subheadline, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            if !paired || reading.phase != .ready {
                Text(verbatim: paired ? reading.phase.description : reading.description)
                    .font(theme.uiFont(size: paired ? typography.footnote : typography.body))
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
                panel.form?.resetClock(field.id)
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: min(typography.body, 26), weight: .medium))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(reading.phase == .ready)
            .foregroundStyle(colors.secondaryText)
            .accessibilityLabel(L10n.text("ui.a2ui_clock_reset"))
            .accessibilityIdentifier("conversation.visual.reset.\(field.id)")

            Button {
                panel.form?.toggleClock(field.id, expecting: reading.phase)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: reading.phase == .running ? "pause.fill" : "play.fill")
                        .accessibilityHidden(true)
                    Text(verbatim: reading.phase.action)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(theme.uiFont(size: typography.subheadline, weight: .semibold))
                .padding(.horizontal, 18).padding(.vertical, 5)
                .frame(minWidth: 94, minHeight: 44)
                .contentShape(Capsule())
                .background(accent?.fill ?? colors.primaryAction, in: Capsule())
                .foregroundStyle(accent?.text ?? colors.primaryActionForeground)
            }
            .disabled(panel.form?.conflicts[field.id] != nil)
            .accessibilityLabel(Text(verbatim: reading.phase.action))
            .accessibilityIdentifier("conversation.visual.toggle.\(field.id)")
        }
        .buttonStyle(.plain)
    }
}

struct A2UIPresetsView: View {
    let id: String
    let presets: A2UISurface.Presets
    let panel: A2UIPanel
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.colorScheme) private var scheme
    var typography = A2UITypography()
    @ScaledMetric(relativeTo: .subheadline) private var minimum: CGFloat = 94
    @ScaledMetric(relativeTo: .subheadline) private var compact: CGFloat = 68

    var body: some View {
        if let form = panel.form, case .field(let field) = form.surface.nodes[presets.target] {
            VStack(alignment: .leading, spacing: 6) {
                if let label = presets.label {
                    Text(verbatim: label)
                        .font(theme.uiFont(size: typography.footnote, weight: .medium))
                        .foregroundStyle(theme.tokens(for: scheme).secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let clock = form.countdown(field.id) {
                    A2UIClockReader(clock: clock, phaseOnly: true) { reading in
                        choices(form, field)
                            .disabled(reading.phase == .running)
                    }
                } else {
                    choices(form, field)
                }
            }
        }
    }

    private func choices(_ form: A2UIForm, _ field: A2UISurface.Field) -> some View {
        let short = presets.values.allSatisfy { field.display(.number($0)).count <= 2 }
        return A2UIColumns(minimum: theme.scaledFontSize(short ? compact : minimum), spacing: 8, wraps: true) {
            ForEach(Array(presets.values.enumerated()), id: \.element) { index, number in
                let value = A2UISurface.Value.number(number)
                A2UIChip(title: field.display(value), selected: field.equivalent(form.value(for: field), value)) {
                    guard panel.form?.countdown(field.id)?.reading(at: .now).phase != .running else { return }
                    panel.form?.set(value, for: field)
                }
                .accessibilityIdentifier("conversation.visual.preset.\(id).\(index)")
            }
        }
    }
}

struct A2UIChip: View {
    let title: String
    let selected: Bool
    let activate: () -> Void
    @Environment(\.a2uiAccent) private var accent
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.colorScheme) private var scheme
    var typography = A2UITypography()

    var body: some View {
        let colors = theme.tokens(for: scheme)
        Button(action: activate) {
            HStack(spacing: 6) {
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                Text(verbatim: title)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.center)
            }
            .font(theme.uiFont(size: typography.subheadline, weight: selected ? .semibold : .medium))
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
