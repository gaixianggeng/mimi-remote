import SwiftUI

/// 「我的」原生玻璃弹窗顶部英雄卡与内嵌微格共用的色彩与尺寸度量。
enum CompactMeSheetSurfaceStyle {
    static let hostGlyphTileSize: CGFloat = 42
    static let hostGlyphCornerRadius: CGFloat = 13
    static let quotaTileCornerRadius: CGFloat = 15
    static let quotaTrackHeight: CGFloat = 4

    static func dividerColor(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.09)
            : Color(red: 24.0 / 255.0, green: 23.0 / 255.0, blue: 28.0 / 255.0).opacity(0.08)
    }

    static func tileFill(
        colorScheme: ColorScheme,
        reduceTransparency: Bool
    ) -> Color {
        SettingsSurfaceStyle.tileFill(
            colorScheme: colorScheme,
            reduceTransparency: reduceTransparency
        )
    }

    static func quotaTrackFill(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.12)
            : Color(red: 24.0 / 255.0, green: 23.0 / 255.0, blue: 28.0 / 255.0).opacity(0.09)
    }
}

/// 英雄卡主机名下方单行状态的纯规则解析：
/// 状态只写一处，彻底消除「正在连接…」在胶囊和副标题里重复出现两遍的问题。
struct CompactMeHeroStatusSummary: Equatable {
    let text: String
    let isWarning: Bool
    let isConnecting: Bool
    var shortText: String?

    @MainActor
    static func resolve(
        sessionStore: SessionStore, presentation: DeviceConnectionPresentation, probeDetail: String?
    ) -> Self {
        let appStore = sessionStore.appStore
        let current = appStore.connectionProfileSettingsModel.current
        // 名字已经带线路时，紧凑卡片仍保留测速详情，避免再拼一次线路名。
        let showsRouteInName = current?.standaloneName != current?.displayName
        return resolve(
            connectionStatus: presentation.status,
            isNetworkUnavailable: sessionStore.isNetworkUnavailable,
            terminationTitle: (appStore.connectionTermination ?? sessionStore.connectionTermination)?.title,
            requiresRePairing: appStore.requiresRePairing,
            probeDetail: probeDetail,
            routeTitle: showsRouteInName ? nil : appStore.activeConnectionProfile?.connectionRoute.title
        )
    }

    static func resolve(
        connectionStatus: ConnectionStatus,
        isNetworkUnavailable: Bool,
        terminationTitle: String?,
        requiresRePairing: Bool,
        probeDetail: String?,
        routeTitle: String?
    ) -> Self {
        if let terminationTitle {
            let trimmed = terminationTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return Self(text: trimmed, isWarning: true, isConnecting: false)
            }
        }
        if isNetworkUnavailable {
            return Self(text: L10n.text("ui.network_is_unavailable"), isWarning: true, isConnecting: false)
        }
        if requiresRePairing {
            return Self(text: L10n.text("ui.connection_interrupted"), isWarning: true, isConnecting: false)
        }
        switch connectionStatus {
        case .connected:
            let connected = L10n.text("ui.connected")
            if let probeDetail {
                let trimmed = probeDetail.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return Self(text: "\(connected) · \(trimmed)", isWarning: false, isConnecting: false, shortText: connected)
                }
            }
            if let routeTitle {
                let trimmed = routeTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return Self(text: "\(connected) · \(trimmed)", isWarning: false, isConnecting: false, shortText: connected)
                }
            }
            return Self(text: connected, isWarning: false, isConnecting: false)
        case .failed:
            return Self(text: L10n.text("ui.connection_interrupted"), isWarning: true, isConnecting: false)
        case .testing:
            return Self(text: L10n.text("ui.connecting"), isWarning: false, isConnecting: true)
        case .idle:
            if let routeTitle {
                let trimmed = routeTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return Self(text: trimmed, isWarning: false, isConnecting: false)
                }
            }
            return Self(text: connectionStatus.title, isWarning: false, isConnecting: false)
        }
    }
}

/// 紧凑「我的」原生玻璃弹窗顶部的「设备 + 剩余额度」合体英雄卡（v4 · 左侧 42×42 彩色图标格 + 样式 A 三列进度条）。
///
/// 嵌入系统原生 `Form` 的首组 `Section`（经 `.settingsGroupRowStyle()` 统一原生玻璃分组卡），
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
    let statusSummary: CompactMeHeroStatusSummary
    let statusTint: Color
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
    var showsHostSwitcher = false
    var switchingToName: String?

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
            unpairedHeroRow(tokens: tokens)
        } else {
            VStack(spacing: 0) {
                pairedHostHeader(tokens: tokens)

                Rectangle()
                    .fill(CompactMeSheetSurfaceStyle.dividerColor(colorScheme: colorScheme))
                    .frame(height: pixelLength)
                    .padding(.horizontal, SettingsLayoutMetrics.rowHorizontalInset)

                quotaSection(tokens: tokens)
            }
        }
    }

    private func unpairedHeroRow(tokens: ThemeTokens) -> some View {
        NavigationLink(value: SettingsDestination.connection) {
            HStack(alignment: .center, spacing: 12) {
                RoundedRectangle(
                    cornerRadius: CompactMeSheetSurfaceStyle.hostGlyphCornerRadius,
                    style: .continuous
                )
                .fill(
                    CompactMeSheetSurfaceStyle.tileFill(
                        colorScheme: colorScheme,
                        reduceTransparency: reduceTransparency
                    )
                )
                .frame(
                    width: CompactMeSheetSurfaceStyle.hostGlyphTileSize,
                    height: CompactMeSheetSurfaceStyle.hostGlyphTileSize
                )
                .overlay {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 20, weight: .regular))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(tokens.warning)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("ui.connect_computer"))
                        .settingsTitleFont(weight: .semibold)
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

                    HStack(alignment: .center, spacing: 6) {
                        Circle()
                            .fill(tokens.warning)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)

                        Text(L10n.text("ui.not_connected_to_mac_yet"))
                            .settingsFont(size: 13, relativeTo: .footnote)
                            .foregroundStyle(tokens.secondaryText)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .accessibilityIdentifier("settings.deviceCard.unpaired")
    }

    private func pairedHostHeader(tokens: ThemeTokens) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 8))
        return VStack(alignment: .leading, spacing: 4) {
            layout {
                deviceDetailsButton(tokens: tokens)
                if showsHostSwitcher {
                    CompactHostSwitchLabel(title: L10n.text("ui.switch_computer"), symbol: "chevron.down")
                        .modifier(HostSwitchMenuModifier(placement: .compactSheet, manageConnections: onOpenDevices))
                }
            }
            if let switchingToName {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.format("ui.host_switch_pending", switchingToName))
                        .settingsFont(size: 13, relativeTo: .footnote)
                        .foregroundStyle(tokens.secondaryText)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                        .truncationMode(.middle)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.deviceCard.switching")
            }
        }
        .padding(.horizontal, SettingsLayoutMetrics.rowHorizontalInset)
        .padding(.top, 13)
        .padding(.bottom, 11)
    }

    private func deviceDetailsButton(tokens: ThemeTokens) -> some View {
        Button(action: onOpenDevices) {
            HStack(alignment: .center, spacing: 12) {
                RoundedRectangle(
                    cornerRadius: CompactMeSheetSurfaceStyle.hostGlyphCornerRadius,
                    style: .continuous
                )
                .fill(
                    CompactMeSheetSurfaceStyle.tileFill(
                        colorScheme: colorScheme,
                        reduceTransparency: reduceTransparency
                    )
                )
                .frame(
                    width: CompactMeSheetSurfaceStyle.hostGlyphTileSize,
                    height: CompactMeSheetSurfaceStyle.hostGlyphTileSize
                )
                .overlay {
                    HostPlatformGlyph(kind: hostPlatform, size: 26)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(deviceName)
                            .settingsTitleFont(weight: .semibold)
                            .foregroundStyle(tokens.primaryText)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            .truncationMode(.middle)
                        if showsHostSwitcher { detailsChevron(tokens: tokens) }
                    }

                    HStack(alignment: .center, spacing: 6) {
                        Circle()
                            .fill(statusTint)
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)

                        ViewThatFits(in: .horizontal) {
                            Text(statusSummary.text)
                            if showsHostSwitcher, !dynamicTypeSize.isAccessibilitySize, let shortText = statusSummary.shortText {
                                Text(shortText)
                            }
                        }
                        .settingsFont(size: 13, relativeTo: .footnote)
                        .foregroundStyle(statusSummary.isWarning ? tokens.warning : tokens.secondaryText)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !showsHostSwitcher { detailsChevron(tokens: tokens) }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings.deviceCard")
    }

    private func detailsChevron(tokens: ThemeTokens) -> some View {
        Image(systemName: "chevron.right")
            .font(.system(size: showsHostSwitcher ? 11 : 13, weight: .semibold))
            .foregroundStyle(tokens.tertiaryText)
            .accessibilityHidden(true)
    }

    private func quotaSection(tokens: ThemeTokens) -> some View {
        let items = usageItems

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(L10n.text("ui.remaining_quota"))
                    .settingsFont(size: 12.5, relativeTo: .caption, weight: .medium)
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("settings.tokenUsage.title")

                quotaRefreshButton(tokens: tokens).fixedSize()
            }

            Group {
                if items.isEmpty {
                    Text(emptyQuotaText)
                        .settingsFont(size: 13, relativeTo: .footnote)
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
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings.tokenUsage.quota")
        }
        .padding(.horizontal, SettingsLayoutMetrics.rowHorizontalInset)
        .padding(.top, 10)
        .padding(.bottom, 13)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.tokenUsage")
    }

    private func quotaRefreshButton(tokens: ThemeTokens) -> some View {
        Button {
            Task { await onRefreshQuota() }
        } label: {
            Image(systemName: "arrow.clockwise")
                .settingsFont(size: 12, relativeTo: .caption, weight: .semibold)
                .foregroundStyle(tokens.tertiaryText)
                .opacity(isRefreshingQuota ? 0 : 1)
                .overlay {
                    if isRefreshingQuota {
                        ProgressView().controlSize(dynamicTypeSize.isAccessibilitySize ? .small : .mini)
                    }
                }
                // 系统半高浮层会整体缩小。给触控区留出缩放余量，图标仍与右边缘对齐。
                .frame(minWidth: 48, minHeight: 48, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // 普通字号保留半高浮层原有的紧凑行距，辅助字号给刷新控件完整的行高。
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 0 : -16)
        .disabled(isRefreshingQuota)
        .accessibilityLabel(
            isRefreshingQuota
                ? L10n.format("ui.refreshing_value_usage", "Token")
                : L10n.format("ui.refresh_value_usage", "Token")
        )
        .accessibilityIdentifier("settings.tokenUsage.refresh")
    }

    @ViewBuilder
    private func quotaResetLabel(_ text: String) -> some View {
        let suffix = L10n.format("ui.value_reset", "").trimmingCharacters(in: .whitespaces)
        if dynamicTypeSize.isAccessibilitySize, !suffix.isEmpty, text.hasSuffix(suffix) {
            // 一行放不下时把重置说明整体移到下一行，避免末字单独成行。
            let time = text.dropLast(suffix.count).trimmingCharacters(in: .whitespaces)
            ViewThatFits(in: .horizontal) {
                Text(text).fixedSize()
                Text(time + "\n" + suffix)
            }
        } else {
            Text(text)
        }
    }

    private func quotaTile(_ item: CombinedUsageItem, tokens: ThemeTokens) -> some View {
        let progress = min(max(item.window.remainingProgress ?? 0, 0), 1)
        let resetText = item.window.resetText.isEmpty ? "—" : item.window.resetText

        return VStack(alignment: .leading, spacing: 0) {
            Text("\(item.providerName) · \(item.window.label)")
                .settingsFont(size: 11.5, relativeTo: .caption2, weight: .medium)
                .foregroundStyle(tokens.secondaryText)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.84)
                .fixedSize(horizontal: false, vertical: true)

            Text(item.window.remainingPercentText ?? "—")
                .settingsTitleFont(weight: .bold)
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

            quotaResetLabel(resetText)
                .settingsFont(size: 10.5, relativeTo: .caption2)
                .monospacedDigit()
                .foregroundStyle(tokens.tertiaryText)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: dynamicTypeSize.isAccessibilitySize ? nil : .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(
                cornerRadius: CompactMeSheetSurfaceStyle.quotaTileCornerRadius,
                style: .continuous
            )
            .fill(
                CompactMeSheetSurfaceStyle.tileFill(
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

/// 只有能完整展示唯一目标时才允许一键切换。用实际排版宽度处理不同语言和字体。
struct CompactHostSwitchControl<MenuButton: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let model: ConnectionProfileSettingsModel
    let switchingID: String?
    let switchToProfile: (String) -> Void
    let cancel: () -> Void
    @ViewBuilder let menu: () -> MenuButton

    var body: some View {
        if let current = model.current, let other = model.others.first {
            if model.others.count == 1 && switchingID == other.id {
                Button(action: cancel) {
                    CompactHostSwitchLabel(title: L10n.text("ui.cancel"))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("ui.cancel_computer_switch"))
                .accessibilityIdentifier("settings.deviceCard.cancelSwitch")
            } else if !dynamicTypeSize.isAccessibilitySize, switchingID == nil,
                      model.others.count == 1,
                      let name = directTargetName(current: current.profile, other: other.profile) {
                CompactHostSwitchLayout {
                    ViewThatFits(in: .horizontal) {
                        Button {
                            switchToProfile(other.id)
                        } label: {
                            CompactHostSwitchLabel(
                                title: L10n.format("ui.host_switch_direct", name),
                                symbol: "arrow.left.arrow.right"
                            )
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.deviceCard.switchDirect")
                        menu()
                    }
                }
            } else {
                menu()
            }
        }
    }

    private func directTargetName(current: ConnectionProfile, other: ConnectionProfile) -> String? {
        let name = other.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentName = current.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains(where: \.isNewline),
              name.localizedCaseInsensitiveCompare(currentName) != .orderedSame else { return nil }
        return name
    }
}

/// 只限制传给 ViewThatFits 的可用宽度。直接设置 frame(maxWidth:) 会在退回
/// 短菜单时仍占满 152 pt，让旁边原本能放下的当前电脑名提前截断。
private struct CompactHostSwitchLayout: Layout {
    private let maximumWidth: CGFloat = 152

    private func limited(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(proposal.width ?? maximumWidth, maximumWidth), height: proposal.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(limited(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: limited(proposal))
    }
}

struct CompactHostSwitchLabel: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    var symbol: String?

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        HStack(spacing: 5) {
            if let symbol, symbol != "chevron.down" {
                Image(systemName: symbol).accessibilityHidden(true)
            }
            Text(title)
            if symbol == "chevron.down" {
                Image(systemName: "chevron.down").font(.caption2.bold()).accessibilityHidden(true)
            }
        }
        .settingsFont(size: 13, relativeTo: .subheadline, weight: .semibold)
        .foregroundStyle(tokens.accentText)
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(minHeight: 34)
        .background(tokens.accent.opacity(0.09), in: Capsule())
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
}
