import SwiftUI

/// Spotify 质感半高毛玻璃「我的」弹窗共用的半透明卡片表面与描边度量。
enum CompactMeSheetSurfaceStyle {
    static let heroCornerRadius: CGFloat = 22
    static let groupCornerRadius: CGFloat = 18
    static let quotaTileCornerRadius: CGFloat = 13
    static let quotaTrackHeight: CGFloat = 4.5
    static let horizontalInset: CGFloat = 16
    static let sectionSpacing: CGFloat = 14
    static let groupTitleBottomSpacing: CGFloat = 6

    static func cardFill(
        colorScheme: ColorScheme,
        reduceTransparency: Bool,
        increasedContrast: Bool,
        tokens: ThemeTokens
    ) -> Color {
        if reduceTransparency || increasedContrast {
            return tokens.settingsGroupBackground
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.085)
            : Color.white.opacity(0.66)
    }

    static func cardBorder(
        colorScheme: ColorScheme,
        reduceTransparency: Bool,
        increasedContrast: Bool,
        tokens: ThemeTokens
    ) -> Color {
        if reduceTransparency || increasedContrast {
            return tokens.settingsRowSeparator
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.13)
            : Color.white.opacity(0.82)
    }

    static func cardShadowColor(
        colorScheme: ColorScheme,
        reduceTransparency: Bool
    ) -> Color {
        guard !reduceTransparency else { return .clear }
        return colorScheme == .dark
            ? Color.black.opacity(0.28)
            : Color(red: 28.0 / 255.0, green: 18.0 / 255.0, blue: 34.0 / 255.0).opacity(0.05)
    }

    static func dividerColor(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.09)
            : Color(red: 24.0 / 255.0, green: 23.0 / 255.0, blue: 28.0 / 255.0).opacity(0.075)
    }

    static func quotaTileFill(
        colorScheme: ColorScheme,
        reduceTransparency: Bool
    ) -> Color {
        if colorScheme == .dark {
            return Color.white.opacity(reduceTransparency ? 0.10 : 0.055)
        }
        return Color(red: 128.0 / 255.0, green: 128.0 / 255.0, blue: 140.0 / 255.0)
            .opacity(reduceTransparency ? 0.12 : 0.07)
    }

    static func quotaTrackFill(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.11)
            : Color(red: 24.0 / 255.0, green: 23.0 / 255.0, blue: 28.0 / 255.0).opacity(0.08)
    }
}

struct CompactMeGlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @EnvironmentObject private var themeStore: ThemeStore

    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        content
            .background(
                shape.fill(
                    CompactMeSheetSurfaceStyle.cardFill(
                        colorScheme: colorScheme,
                        reduceTransparency: reduceTransparency,
                        increasedContrast: increasedContrast,
                        tokens: tokens
                    )
                )
            )
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    CompactMeSheetSurfaceStyle.cardBorder(
                        colorScheme: colorScheme,
                        reduceTransparency: reduceTransparency,
                        increasedContrast: increasedContrast,
                        tokens: tokens
                    ),
                    lineWidth: 0.5
                )
                .allowsHitTesting(false)
            }
            .shadow(
                color: CompactMeSheetSurfaceStyle.cardShadowColor(
                    colorScheme: colorScheme,
                    reduceTransparency: reduceTransparency
                ),
                radius: colorScheme == .dark ? 10 : 8,
                x: 0,
                y: colorScheme == .dark ? 5 : 3
            )
    }
}

extension View {
    func compactMeGlassCard(cornerRadius: CGFloat = CompactMeSheetSurfaceStyle.groupCornerRadius) -> some View {
        modifier(CompactMeGlassCardModifier(cornerRadius: cornerRadius))
    }
}

/// 紧凑「我的」半高弹窗根页顶部轻头部：左粗体「我的」+ 右圆形半透明玻璃关闭键，
/// 避免全高系统导航栏抢占半高视口空间；push 进入二级页后由系统恢复原生导航栏。
struct CompactMeSheetHeaderBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @EnvironmentObject private var themeStore: ThemeStore

    let onClose: () -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let increasedContrast = colorSchemeContrast == .increased

        HStack(alignment: .center, spacing: 12) {
            Text(L10n.text("ui.me"))
                .font(themeStore.uiFont(size: 19, weight: .bold))
                .foregroundStyle(tokens.primaryText)
                .lineLimit(1)

            Spacer(minLength: 0)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tokens.secondaryText)
                    .frame(width: 30, height: 30)
                    .background(
                        Circle().fill(
                            CompactMeSheetSurfaceStyle.cardFill(
                                colorScheme: colorScheme,
                                reduceTransparency: reduceTransparency,
                                increasedContrast: increasedContrast,
                                tokens: tokens
                            )
                        )
                    )
                    .overlay {
                        Circle().strokeBorder(
                            CompactMeSheetSurfaceStyle.cardBorder(
                                colorScheme: colorScheme,
                                reduceTransparency: reduceTransparency,
                                increasedContrast: increasedContrast,
                                tokens: tokens
                            ),
                            lineWidth: 0.5
                        )
                    }
                    .frame(width: 44, height: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -7)
            .accessibilityLabel(L10n.text("ui.close_settings"))
            .accessibilityIdentifier("settings.close")
        }
        .padding(.horizontal, 18)
        .padding(.top, 18)
        .padding(.bottom, 8)
    }
}

/// 合体英雄卡顶部状态/线路小胶囊的纯规则解析，便于单测覆盖在线、连接中与断线态。
enum CompactMeHeroBadgeState: Equatable {
    case online(String)
    case connecting(String)
    case warning(String)

    var text: String {
        switch self {
        case let .online(label), let .connecting(label), let .warning(label):
            return label
        }
    }

    static func resolve(
        connectionStatus: ConnectionStatus,
        isEstablishingConnection: Bool,
        isNetworkUnavailable: Bool,
        terminationTitle: String?,
        requiresRePairing: Bool,
        routeTitle: String?
    ) -> Self {
        if let terminationTitle, !terminationTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .warning(terminationTitle)
        }
        if isNetworkUnavailable {
            return .warning(L10n.text("ui.network_is_unavailable"))
        }
        if requiresRePairing {
            return .warning(L10n.text("ui.connection_interrupted"))
        }
        if isEstablishingConnection || connectionStatus == .testing {
            return .connecting(L10n.text("ui.connecting"))
        }
        switch connectionStatus {
        case .connected:
            let trimmedRoute = routeTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .online(trimmedRoute.isEmpty ? L10n.text("ui.connected") : trimmedRoute)
        case .failed:
            return .warning(L10n.text("ui.connection_interrupted"))
        case .testing:
            return .connecting(L10n.text("ui.connecting"))
        case .idle:
            let trimmedRoute = routeTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .connecting(trimmedRoute.isEmpty ? connectionStatus.title : trimmedRoute)
        }
    }
}

/// 紧凑「我的」半高毛玻璃弹窗顶部的「设备 + 剩余额度」合体英雄卡（样式 A · 三列紧凑进度条）。
///
/// 不改动既有 `SettingsConnectionCard` 与 `AccountTokenUsageCard`，确保现有宽屏「我的」页及快照测试零变化。
struct CompactMeHeroCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.pixelLength) private var pixelLength
    @EnvironmentObject private var themeStore: ThemeStore

    let isUnpaired: Bool
    let deviceName: String
    let statusText: String
    let savedDeviceCount: Int
    let statusTint: Color
    let badge: CompactMeHeroBadgeState
    let warningText: String?
    let hostPlatform: HostPlatformIconKind
    let codexDisplay: CodexUsageWindowsDisplay
    let claudeDisplay: CodexUsageWindowsDisplay
    let includesCodex: Bool
    let includesClaude: Bool
    let agyDisplay: CodexUsageWindowsDisplay
    let includesAgy: Bool
    let isRefreshingQuota: Bool
    let onOpenDevices: () -> Void
    let onRefreshQuota: () async -> Void

    private var usageItems: [CombinedUsageItem] {
        CombinedUsageItem.make(
            codexDisplay: codexDisplay,
            claudeDisplay: claudeDisplay,
            includesCodex: includesCodex,
            includesClaude: includesClaude,
            agyDisplay: agyDisplay,
            includesAgy: includesAgy,
            colorScheme: colorScheme
        )
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        if isUnpaired {
            unpairedHeroCard(tokens: tokens)
        } else {
            VStack(spacing: 0) {
                pairedHostHeader(tokens: tokens)

                Rectangle()
                    .fill(CompactMeSheetSurfaceStyle.dividerColor(colorScheme: colorScheme))
                    .frame(height: pixelLength)
                    .padding(.horizontal, CompactMeSheetSurfaceStyle.horizontalInset)

                quotaSection(tokens: tokens)
            }
            .compactMeGlassCard(cornerRadius: CompactMeSheetSurfaceStyle.heroCornerRadius)
        }
    }

    private func unpairedHeroCard(tokens: ThemeTokens) -> some View {
        NavigationLink(value: SettingsDestination.connection) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 7) {
                        Circle()
                            .fill(tokens.warning)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)

                        Text(L10n.text("ui.connect_computer"))
                            .font(themeStore.uiFont(size: 18, weight: .bold))
                            .foregroundStyle(tokens.primaryText)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    }

                    Text(L10n.text("ui.not_connected_to_mac_yet"))
                        .font(themeStore.uiFont(size: 12.5))
                        .foregroundStyle(tokens.secondaryText)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 22, weight: .regular))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(tokens.warning)
                        .accessibilityHidden(true)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tokens.tertiaryText)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, CompactMeSheetSurfaceStyle.horizontalInset)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .compactMeGlassCard(cornerRadius: CompactMeSheetSurfaceStyle.heroCornerRadius)
        .accessibilityIdentifier("settings.deviceCard.unpaired")
    }

    private func pairedHostHeader(tokens: ThemeTokens) -> some View {
        let subtitle: String
        if let warningText, !warningText.isEmpty {
            subtitle = warningText
        } else {
            let saved = L10n.plural("ui.saved_macs_count", count: max(savedDeviceCount, 1))
            subtitle = "\(statusText) · \(saved)"
        }

        return Button(action: onOpenDevices) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .center, spacing: 7) {
                        Text(deviceName)
                            .font(themeStore.uiFont(size: 18, weight: .bold))
                            .foregroundStyle(tokens.primaryText)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                            .truncationMode(.tail)

                        badgePill(tokens: tokens)
                            .layoutPriority(1)
                    }

                    HStack(alignment: .center, spacing: 5) {
                        Circle()
                            .fill(statusTint)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)

                        Text(subtitle)
                            .font(themeStore.uiFont(size: 12.5))
                            .foregroundStyle(warningText != nil ? tokens.warning : tokens.secondaryText)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    HostPlatformGlyph(kind: hostPlatform, size: 28)
                        .accessibilityHidden(true)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tokens.tertiaryText)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, CompactMeSheetSurfaceStyle.horizontalInset)
            .padding(.top, 12)
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.deviceCard")
    }

    private func badgePill(tokens: ThemeTokens) -> some View {
        let foreground: Color
        let background: Color
        switch badge {
        case .online:
            foreground = tokens.success
            background = tokens.success.opacity(colorScheme == .dark ? 0.18 : 0.14)
        case .connecting:
            foreground = tokens.secondaryText
            background = tokens.tertiaryText.opacity(colorScheme == .dark ? 0.18 : 0.12)
        case .warning:
            foreground = tokens.warning
            background = tokens.warning.opacity(colorScheme == .dark ? 0.20 : 0.16)
        }

        return Text(badge.text)
            .font(themeStore.uiFont(size: 10.5, weight: .semibold))
            .foregroundStyle(foreground)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(background)
            )
    }

    private func quotaSection(tokens: ThemeTokens) -> some View {
        let items = usageItems

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(L10n.text("ui.remaining_quota"))
                    .font(themeStore.uiFont(size: 11.5, weight: .medium))
                    .foregroundStyle(tokens.tertiaryText)

                Spacer(minLength: 0)

                quotaRefreshButton(tokens: tokens)
            }

            Group {
                if items.isEmpty {
                    Text(emptyQuotaText)
                        .font(themeStore.uiFont(.footnote))
                        .foregroundStyle(tokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(items) { item in
                            quotaTile(item, tokens: tokens)
                        }
                    }
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(items) { item in
                            quotaTile(item, tokens: tokens)
                        }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings.tokenUsage.quota")
        }
        .padding(.horizontal, CompactMeSheetSurfaceStyle.horizontalInset)
        .padding(.top, 9)
        .padding(.bottom, 11)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.tokenUsage")
    }

    private func quotaRefreshButton(tokens: ThemeTokens) -> some View {
        Button {
            Task { await onRefreshQuota() }
        } label: {
            HStack(spacing: 4) {
                if isRefreshingQuota {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                Text(L10n.text("ui.refresh"))
                    .font(themeStore.uiFont(size: 11.5, weight: .medium))
            }
            .foregroundStyle(tokens.secondaryText)
            .padding(.leading, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -6)
        .disabled(isRefreshingQuota)
        .accessibilityLabel(
            isRefreshingQuota
                ? L10n.format("ui.refreshing_value_usage", "Token")
                : L10n.format("ui.refresh_value_usage", "Token")
        )
        .accessibilityIdentifier("settings.tokenUsage.refresh")
    }

    private func quotaTile(_ item: CombinedUsageItem, tokens: ThemeTokens) -> some View {
        let progress = min(max(item.window.remainingProgress ?? 0, 0), 1)
        let resetText = item.window.resetText.isEmpty ? "—" : item.window.resetText

        return VStack(alignment: .leading, spacing: 0) {
            Text("\(item.providerName) · \(item.window.label)")
                .font(themeStore.uiFont(size: 11, weight: .medium))
                .foregroundStyle(tokens.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.84)

            Text(item.window.remainingPercentText ?? "—")
                .font(themeStore.uiFont(size: 16, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(item.window.remainingProgress == nil ? tokens.secondaryText : tokens.primaryText)
                .lineLimit(1)
                .padding(.top, 2)
                .padding(.bottom, 5)

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(CompactMeSheetSurfaceStyle.quotaTrackFill(colorScheme: colorScheme))

                    Capsule()
                        .fill(item.tint)
                        .frame(
                            width: max(
                                proxy.size.width * progress,
                                progress > 0 ? CompactMeSheetSurfaceStyle.quotaTrackHeight : 0
                            )
                        )
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 1),
                            value: progress
                        )
                }
            }
            .frame(height: CompactMeSheetSurfaceStyle.quotaTrackHeight)
            .padding(.bottom, 4)

            Text(resetText)
                .font(themeStore.uiFont(size: 10))
                .monospacedDigit()
                .foregroundStyle(tokens.tertiaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(
                cornerRadius: CompactMeSheetSurfaceStyle.quotaTileCornerRadius,
                style: .continuous
            )
            .fill(
                CompactMeSheetSurfaceStyle.quotaTileFill(
                    colorScheme: colorScheme,
                    reduceTransparency: reduceTransparency
                )
            )
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.window.accessibilityName)
        .accessibilityValue(
            L10n.format(
                "ui.usage_window_accessibility_value",
                item.window.remainingText,
                item.window.resetText
            )
        )
    }

    private var emptyQuotaText: String {
        if includesCodex, !codexDisplay.creditText.isEmpty {
            return codexDisplay.creditText
        }
        if includesClaude, !claudeDisplay.creditText.isEmpty {
            return claudeDisplay.creditText
        }
        if includesAgy, !agyDisplay.creditText.isEmpty {
            return agyDisplay.creditText
        }
        return L10n.text("ui.account_usage_has_not_been_obtained_yet")
    }
}
