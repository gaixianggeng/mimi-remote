import SwiftUI
import UIKit

/// 顶部「当前电脑」大卡中左侧「延迟」格的纯值展示模型，便于单测覆盖在线、连接中与失败态。
struct ConnectionHeroLatencyDisplay: Equatable {
    enum Tone: Equatable {
        case good
        case warning
        case neutral
    }

    let text: String
    let tone: Tone

    static func resolve(
        connectionStatus: ConnectionStatus,
        isConnecting: Bool,
        belongsToActiveProfile: Bool,
        usesTailcatExperiment: Bool,
        tailcatProbe: TailcatPathDiagnostic?,
        fallbackProbe: FallbackRouteProbe?
    ) -> Self {
        if isConnecting {
            return Self(text: "—", tone: .neutral)
        }

        if belongsToActiveProfile {
            if usesTailcatExperiment, let diagnostic = tailcatProbe {
                if ConnectionRouteFormatting.isFailure(diagnostic) {
                    return Self(text: L10n.text("ui.route_probe_failed"), tone: .warning)
                }
                if let millis = diagnostic.latencyMillis ?? diagnostic.requestLatencyMillis {
                    return Self(text: ConnectionRouteFormatting.latencyText(millis), tone: .good)
                }
                return Self(
                    text: ConnectionRouteFormatting.briefPathText(diagnostic.path),
                    tone: connectionStatus.isConnected ? .good : .neutral
                )
            }

            if !usesTailcatExperiment, let probe = fallbackProbe {
                if !probe.succeeded {
                    return Self(text: L10n.text("ui.route_probe_failed"), tone: .warning)
                }
                if let millis = probe.httpMillis {
                    return Self(text: ConnectionRouteFormatting.latencyText(millis), tone: .good)
                }
                if let pathText = ConnectionRouteFormatting.briefPathText(probe.pathKind) {
                    return Self(text: pathText, tone: connectionStatus.isConnected ? .good : .neutral)
                }
            }
        }

        switch connectionStatus {
        case .connected:
            return Self(text: "—", tone: .neutral)
        case .failed:
            return Self(text: "—", tone: .warning)
        case .testing, .idle:
            return Self(text: "—", tone: .neutral)
        }
    }
}

/// 顶部「当前电脑」大卡中右侧「电脑端版本」格的纯值展示模型。
struct ConnectionHeroVersionDisplay: Equatable {
    let displayText: String
    let copyableVersion: String?

    static func resolve(isConnected: Bool, version: String?) -> Self {
        guard isConnected,
              let trimmed = version?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return Self(displayText: "—", copyableVersion: nil)
        }
        return Self(displayText: trimmed, copyableVersion: trimmed)
    }
}

/// 电脑连接页顶部「当前电脑」大卡：
/// 上半区为平台圆角图标格 + 主机名 + 单行状态 + 圆形 `···` 菜单；
/// 下半区为「延迟（含原地重测按钮）」与「电脑端版本」双信息格，与「我的」弹窗额度格保持同一视觉体系。
struct ConnectionHeroStatusCard<MoreMenuContent: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @EnvironmentObject private var themeStore: ThemeStore

    let profileID: String
    let deviceName: String
    let hostPlatform: HostPlatform
    let statusTitle: String
    let statusTone: ConnectionStatus
    let isConnecting: Bool
    let latencyDisplay: ConnectionHeroLatencyDisplay
    let isProbingLatency: Bool
    let isRefreshLatencyEnabled: Bool
    let versionDisplay: ConnectionHeroVersionDisplay
    let isMoreMenuDisabled: Bool
    let onRefreshLatency: () -> Void
    let moreMenuContent: () -> MoreMenuContent

    @State private var didCopyVersion = false
    @State private var copyResetTask: Task<Void, Never>?

    init(
        profileID: String,
        deviceName: String,
        hostPlatform: HostPlatform,
        statusTitle: String,
        statusTone: ConnectionStatus,
        isConnecting: Bool,
        latencyDisplay: ConnectionHeroLatencyDisplay,
        isProbingLatency: Bool,
        isRefreshLatencyEnabled: Bool,
        versionDisplay: ConnectionHeroVersionDisplay,
        isMoreMenuDisabled: Bool,
        onRefreshLatency: @escaping () -> Void,
        @ViewBuilder moreMenuContent: @escaping () -> MoreMenuContent
    ) {
        self.profileID = profileID
        self.deviceName = deviceName
        self.hostPlatform = hostPlatform
        self.statusTitle = statusTitle
        self.statusTone = statusTone
        self.isConnecting = isConnecting
        self.latencyDisplay = latencyDisplay
        self.isProbingLatency = isProbingLatency
        self.isRefreshLatencyEnabled = isRefreshLatencyEnabled
        self.versionDisplay = versionDisplay
        self.isMoreMenuDisabled = isMoreMenuDisabled
        self.onRefreshLatency = onRefreshLatency
        self.moreMenuContent = moreMenuContent
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let tileFill = SettingsSurfaceStyle.tileFill(
            colorScheme: colorScheme,
            reduceTransparency: reduceTransparency
        )

        VStack(alignment: .leading, spacing: 14) {
            HStack(
                alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center,
                spacing: 13
            ) {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(tileFill)
                    .frame(width: 50, height: 50)
                    .overlay {
                        HostPlatformGlyph(kind: hostPlatform.iconKind, size: 28)
                            .foregroundStyle(tokens.settingsIconTint)
                    }
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(deviceName)
                        .settingsFont(size: 20, relativeTo: .title3, weight: .bold)
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .truncationMode(.middle)

                    HStack(spacing: 6) {
                        Circle()
                            .fill(statusDotColor(tokens: tokens))
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)

                        Text(statusSubtitle)
                            .settingsFont(size: 13, relativeTo: .footnote)
                            .foregroundStyle(statusTextColor(tokens: tokens))
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            .truncationMode(.tail)

                        if isConnecting {
                            ProgressView()
                                .controlSize(.mini)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Menu {
                    moreMenuContent()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(tokens.secondaryText)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(tileFill))
                        .frame(width: 44, height: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isMoreMenuDisabled)
                .accessibilityLabel(L10n.format("ui.manage_value", deviceName))
            }

            statTiles(tokens: tokens, tileFill: tileFill)
        }
        .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
        .padding(.top, 16)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.profile.\(profileID)")
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    @ViewBuilder
    private func statTiles(tokens: ThemeTokens, tileFill: Color) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 8))

        layout {
            latencyTile(tokens: tokens, tileFill: tileFill)
            versionTile(tokens: tokens, tileFill: tileFill)
        }
    }

    private func latencyTile(tokens: ThemeTokens, tileFill: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 4) {
                Text(L10n.text("ui.connection_stat_latency"))
                    .settingsFont(size: 11.5, relativeTo: .caption, weight: .medium)
                    .foregroundStyle(tokens.secondaryText)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

                Spacer(minLength: 4)

                Button(action: onRefreshLatency) {
                    Group {
                        if isProbingLatency {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(tokens.tertiaryText)
                        }
                    }
                    .frame(width: 22, height: 22, alignment: .trailing)
                    .padding(11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(-11)
                .opacity(isRefreshLatencyEnabled || isProbingLatency ? 1 : 0.45)
                .disabled(!isRefreshLatencyEnabled || isProbingLatency)
                .accessibilityLabel(
                    isProbingLatency
                        ? L10n.text("ui.refreshing_connection_route")
                        : L10n.text("ui.refresh_connection_route")
                )
                .accessibilityIdentifier("settings.connection.refreshRoute")
            }

            Text(latencyDisplay.text)
                .settingsDetailFont(weight: .semibold)
                .monospacedDigit()
                .foregroundStyle(latencyValueColor(tokens: tokens))
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(tileFill)
        )
        .accessibilityElement(children: .contain)
    }

    private func versionTile(tokens: ThemeTokens, tileFill: Color) -> some View {
        let base = VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 4) {
                Text(L10n.text("ui.connection_stat_computer_version"))
                    .settingsFont(size: 11.5, relativeTo: .caption, weight: .medium)
                    .foregroundStyle(tokens.secondaryText)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

                Spacer(minLength: 4)

                if didCopyVersion {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(tokens.success)
                        .frame(height: 22)
                        .accessibilityHidden(true)
                } else {
                    Color.clear
                        .frame(width: 1, height: 22)
                        .accessibilityHidden(true)
                }
            }

            Text(versionDisplay.displayText)
                .settingsDetailFont(weight: .semibold)
                .monospacedDigit()
                .foregroundStyle(versionDisplay.copyableVersion != nil ? tokens.primaryText : tokens.secondaryText)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(tileFill)
        )

        return Group {
            if let copyableVersion = versionDisplay.copyableVersion {
                base
                    .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    .onTapGesture {
                        copyComputerVersion(copyableVersion)
                    }
                    .contextMenu {
                        Button {
                            copyComputerVersion(copyableVersion)
                        } label: {
                            Label(L10n.text("ui.copy"), systemImage: "doc.on.doc")
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel(L10n.text("ui.connection_stat_computer_version"))
                    .accessibilityValue(didCopyVersion ? L10n.text("ui.managed_transfer_copied") : copyableVersion)
                    .accessibilityAction(named: Text(L10n.text("ui.copy"))) {
                        copyComputerVersion(copyableVersion)
                    }
                    .accessibilityIdentifier("settings.connection.computerVersion")
            } else {
                base
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(L10n.text("ui.connection_stat_computer_version"))
                    .accessibilityValue(versionDisplay.displayText)
            }
        }
    }

    private func copyComputerVersion(_ version: String) {
        UIPasteboard.general.string = version
        didCopyVersion = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            didCopyVersion = false
        }
    }

    private var statusSubtitle: String {
        if let platformName = hostPlatform.displayName {
            return "\(platformName) · \(statusTitle)"
        }
        return statusTitle
    }

    private func statusDotColor(tokens: ThemeTokens) -> Color {
        if isConnecting {
            return tokens.warning
        }
        switch statusTone {
        case .connected:
            return tokens.success
        case .failed:
            return tokens.warning
        case .testing:
            return tokens.warning
        case .idle:
            return tokens.tertiaryText
        }
    }

    private func statusTextColor(tokens: ThemeTokens) -> Color {
        if isConnecting {
            return tokens.secondaryText
        }
        switch statusTone {
        case .failed:
            return tokens.warning
        case .connected, .testing, .idle:
            return tokens.secondaryText
        }
    }

    private func latencyValueColor(tokens: ThemeTokens) -> Color {
        switch latencyDisplay.tone {
        case .good:
            return tokens.success
        case .warning:
            return tokens.warning
        case .neutral:
            return tokens.secondaryText
        }
    }
}

/// 严格单行设置行（常规字号下单行省略不折行；辅助功能字号下自动回退纵向排版）。
struct ConnectionSingleLineRowLabel: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var themeStore: ThemeStore

    let title: String
    var value: String? = nil
    let systemImage: String
    var valueTint: Color? = nil
    var titleTint: Color? = nil
    var iconTint: Color? = nil

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        HStack(
            alignment: dynamicTypeSize.isAccessibilitySize ? .firstTextBaseline : .center,
            spacing: SettingsLayoutMetrics.iconSpacing
        ) {
            Image(systemName: systemImage)
                .font(.system(size: SettingsLayoutMetrics.symbolPointSize, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(iconTint ?? tokens.settingsIconTint)
                .frame(width: SettingsLayoutMetrics.iconSlot, height: SettingsLayoutMetrics.iconSlot)
                .accessibilityHidden(true)

            if let value, !value.isEmpty {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .settingsTitleFont()
                            .foregroundStyle(titleTint ?? tokens.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(value)
                            .settingsDetailFont()
                            .monospacedDigit()
                            .foregroundStyle(valueTint ?? tokens.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        Text(title)
                            .settingsTitleFont()
                            .foregroundStyle(titleTint ?? tokens.primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(1)

                        Spacer(minLength: 12)

                        Text(value)
                            .settingsDetailFont()
                            .monospacedDigit()
                            .foregroundStyle(valueTint ?? tokens.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .multilineTextAlignment(.trailing)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text(title)
                    .settingsTitleFont()
                    .foregroundStyle(titleTint ?? tokens.primaryText)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 10)
        .frame(
            maxWidth: .infinity,
            minHeight: dynamicTypeSize.isAccessibilitySize
                ? SettingsLayoutMetrics.accessibilityRowHeight
                : SettingsLayoutMetrics.standardRowHeight,
            alignment: .leading
        )
        .contentShape(Rectangle())
        .alignmentGuide(.listRowSeparatorLeading) { _ in
            SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing
        }
        .accessibilityElement(children: .combine)
    }
}

/// 「其他电脑」单行条目：彩色平台图标 + 电脑名 + 右侧轻量胶囊「切换」；
/// 重命名、复制连接信息与删除收进长按上下文菜单及 VoiceOver 自定义动作，去掉行尾冗余 `···`。
struct ConnectionOtherComputerRow<ContextMenuContent: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var themeStore: ThemeStore

    let item: ConnectionProfileSettingsItem
    let isVerifying: Bool
    let isSwitchDisabled: Bool
    let onSwitch: () -> Void
    let onCopyConnectionInfo: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    let contextMenuContent: () -> ContextMenuContent

    init(
        item: ConnectionProfileSettingsItem,
        isVerifying: Bool,
        isSwitchDisabled: Bool,
        onSwitch: @escaping () -> Void,
        onCopyConnectionInfo: @escaping () -> Void,
        onRename: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        @ViewBuilder contextMenuContent: @escaping () -> ContextMenuContent
    ) {
        self.item = item
        self.isVerifying = isVerifying
        self.isSwitchDisabled = isSwitchDisabled
        self.onSwitch = onSwitch
        self.onCopyConnectionInfo = onCopyConnectionInfo
        self.onRename = onRename
        self.onDelete = onDelete
        self.contextMenuContent = contextMenuContent
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 10))

        layout {
            HStack(
                alignment: dynamicTypeSize.isAccessibilitySize ? .firstTextBaseline : .center,
                spacing: SettingsLayoutMetrics.iconSpacing
            ) {
                HostPlatformGlyph(
                    kind: item.profile.hostPlatform.iconKind,
                    size: SettingsLayoutMetrics.symbolPointSize
                )
                .foregroundStyle(tokens.settingsIconTint)
                .frame(width: SettingsLayoutMetrics.iconSlot, height: SettingsLayoutMetrics.iconSlot)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.displayName)
                        .settingsTitleFont()
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .truncationMode(.middle)
                    if let method = item.methodTitle {
                        Text(method)
                            .settingsFont(size: 13, relativeTo: .footnote)
                            .foregroundStyle(tokens.secondaryText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if isVerifying {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.text("ui.verifying_connection"))
                        .settingsFont(size: 14, relativeTo: .subheadline)
                        .foregroundStyle(tokens.secondaryText)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(minHeight: 44)
                .padding(.leading, dynamicTypeSize.isAccessibilitySize ? SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing : 0)
            } else {
                Button(action: onSwitch) {
                    Text(L10n.text("ui.switch_computer"))
                        .settingsFont(size: 14, relativeTo: .subheadline, weight: .semibold)
                        .foregroundStyle(tokens.accent)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(tokens.accent.opacity(colorScheme == .dark ? 0.20 : 0.11))
                        )
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isSwitchDisabled ? 0.45 : 1)
                .disabled(isSwitchDisabled)
                .accessibilityLabel(L10n.format("ui.host_switch_direct", item.displayName))
                .accessibilityValue(item.methodTitle ?? "")
                .accessibilityIdentifier("settings.profile.switch.\(item.id)")
                .padding(.leading, dynamicTypeSize.isAccessibilitySize ? SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing : 0)
            }
        }
        .padding(.vertical, 4)
        .frame(
            maxWidth: .infinity,
            minHeight: dynamicTypeSize.isAccessibilitySize
                ? SettingsLayoutMetrics.accessibilityRowHeight
                : SettingsLayoutMetrics.standardRowHeight,
            alignment: .leading
        )
        .contentShape(Rectangle())
        .alignmentGuide(.listRowSeparatorLeading) { _ in
            SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing
        }
        .contextMenu {
            contextMenuContent()
        }
        .accessibilityActions {
            Button(L10n.text("ui.copy_connection_info"), action: onCopyConnectionInfo)
            Button(L10n.text("ui.rename"), action: onRename)
            Button(L10n.text("ui.delete"), role: .destructive, action: onDelete)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.profile.\(item.id)")
    }
}
