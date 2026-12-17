import SwiftUI

/// 紧凑单画布顶栏的视觉与触控度量。
/// 高度紧凑、零冗余大标题，左右边距与会话详情悬浮顶栏保持一致。
enum CompactSingleCanvasTopBarMetrics {
    static let controlVisualHeight: CGFloat = WorkbenchChromeIconMetrics.toolbarCircleDiameter
    static let hitTargetHeight: CGFloat = WorkbenchChromeIconMetrics.minimumHitTarget
    static let horizontalPadding: CGFloat = PhoneSessionFloatingCapsuleMetrics.horizontalScreenMargin
    static let topPadding: CGFloat = PhoneSessionFloatingCapsuleMetrics.topPadding
    static let bottomPadding: CGFloat = 4
    static let interItemSpacing: CGFloat = PhoneSessionFloatingCapsuleMetrics.interItemSpacing
    static let iconSize: CGFloat = WorkbenchChromeIconMetrics.symbolFrame
    static let platformGlyphSize: CGFloat = 15
    static let capsuleHorizontalPadding: CGFloat = 12
    static let capsuleItemSpacing: CGFloat = 6
    static let capsuleStatusDotSize: CGFloat = 6
    static let circleStatusDotSize: CGFloat = 7
    static let multiHostMaxWidth: CGFloat = 180
}

/// 紧凑单画布顶栏右侧「设备」按钮的展示态单一事实源。
enum CompactTopBarDeviceState: Equatable {
    case unpaired
    case disconnected(hostName: String?)
    case connecting(hostName: String?, platform: HostPlatformIconKind, isMultiHost: Bool)
    case multiHostOnline(hostName: String, platform: HostPlatformIconKind, isConnected: Bool)
    case singleHostOnline(hostName: String?, isConnected: Bool)

    static func resolve(
        hasNoConfiguredHost: Bool,
        savedHostCount: Int,
        activeProfileName: String?,
        activeHostPlatform: HostPlatformIconKind,
        connectionStatus: ConnectionStatus,
        isEstablishingConnection: Bool,
        isNetworkUnavailable: Bool,
        hasConnectionTermination: Bool,
        requiresRePairing: Bool
    ) -> Self {
        if hasNoConfiguredHost {
            return .unpaired
        }
        let trimmedName = activeProfileName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHostName = (trimmedName?.isEmpty == false) ? trimmedName : nil

        // 终态断线优先于预热窗口，避免无网或凭据失效时误报“正在连接”。
        if isNetworkUnavailable || hasConnectionTermination || requiresRePairing {
            return .disconnected(hostName: resolvedHostName)
        }
        if isEstablishingConnection || connectionStatus == .testing {
            return .connecting(
                hostName: resolvedHostName,
                platform: activeHostPlatform,
                isMultiHost: savedHostCount > 1
            )
        }
        if case .failed = connectionStatus {
            return .disconnected(hostName: resolvedHostName)
        }
        if savedHostCount > 1 {
            return .multiHostOnline(
                hostName: resolvedHostName ?? L10n.text("ui.current_mac"),
                platform: activeHostPlatform,
                isConnected: connectionStatus.isConnected
            )
        }
        return .singleHostOnline(
            hostName: resolvedHostName,
            isConnected: connectionStatus.isConnected
        )
    }

    var accessibilityValue: String {
        let separator = L10n.text("ui.list_separator")
        switch self {
        case .unpaired:
            return L10n.text("ui.not_connected")
        case .disconnected(let hostName):
            let status = L10n.text("ui.connection_interrupted")
            return hostName.map { "\($0)\(separator)\(status)" } ?? status
        case .connecting(let hostName, _, _):
            let status = L10n.text("ui.connecting")
            return hostName.map { "\($0)\(separator)\(status)" } ?? status
        case .multiHostOnline(let hostName, _, let isConnected):
            let status = isConnected ? L10n.text("ui.connected") : L10n.text("ui.not_connected")
            return "\(hostName)\(separator)\(status)"
        case .singleHostOnline(let hostName, let isConnected):
            let status = isConnected ? L10n.text("ui.connected") : L10n.text("ui.not_connected")
            return hostName.map { "\($0)\(separator)\(status)" } ?? status
        }
    }
}

/// 紧凑单画布停在具体工作区时，检测其他工作区是否存在「待你处理」会话，
/// 用于给项目条左侧固定「全部」胶囊亮轻量提醒点。
enum CompactCrossProjectAttentionPolicy {
    static func hasCrossProjectAttention(
        mode: CompactCanvasMode,
        hasNoConfiguredHost: Bool,
        currentWorkspaceID: String?,
        sessions: [AgentSession],
        isListable: (AgentSession) -> Bool = { !$0.isSubagentThread },
        now: Date = Date(),
        members: MemberActivityGroups = .init()
    ) -> Bool {
        guard mode == .workspace, !hasNoConfiguredHost else { return false }
        let normalizedCurrentID = currentWorkspaceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        return sessions.contains { session in
            guard isListable(session),
                  SessionAttentionPolicy.needsAttention(session, now: now, members: members) else {
                return false
            }
            guard let normalizedCurrentID, !normalizedCurrentID.isEmpty else {
                return true
            }
            return session.projectID != normalizedCurrentID
        }
    }
}

/// 紧凑单画布顶栏：左侧单色个人圆形入口（弹出「我的」Sheet），右侧设备状态入口（弹出「设备」Sheet）。
struct CompactSingleCanvasTopBar: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.themeInterfaceStyle) private var interfaceStyle

    let deviceState: CompactTopBarDeviceState
    let tokens: ThemeTokens
    let onOpenMe: () -> Void
    let onOpenDevices: () -> Void

    var body: some View {
        barRowContainer
            .padding(.horizontal, CompactSingleCanvasTopBarMetrics.horizontalPadding)
            .padding(.top, CompactSingleCanvasTopBarMetrics.topPadding)
            .padding(.bottom, CompactSingleCanvasTopBarMetrics.bottomPadding)
            .inAppNoticeProtectedRegion()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("compact.topBar")
    }

    @ViewBuilder
    private var barRowContainer: some View {
        if !reduceTransparency, interfaceStyle != .classic, #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 0) {
                barRow
            }
        } else {
            barRow
        }
    }

    private var barRow: some View {
        HStack(alignment: .center, spacing: CompactSingleCanvasTopBarMetrics.interItemSpacing) {
            meButton
                .avoidingWindowControls()

            Spacer(minLength: CompactSingleCanvasTopBarMetrics.interItemSpacing)

            deviceButton
        }
    }

    private var meButton: some View {
        Button(action: onOpenMe) {
            WorkbenchNavigationIcon.me.navigationImage()
                .resizable()
                .scaledToFit()
                .frame(
                    width: CompactSingleCanvasTopBarMetrics.iconSize,
                    height: CompactSingleCanvasTopBarMetrics.iconSize
                )
                .foregroundStyle(tokens.primaryText.opacity(0.88))
                .frame(
                    width: CompactSingleCanvasTopBarMetrics.controlVisualHeight,
                    height: CompactSingleCanvasTopBarMetrics.controlVisualHeight
                )
                .workbenchGlassSurface(shape: Circle(), tokens: tokens, interactive: true)
                .frame(
                    minWidth: CompactSingleCanvasTopBarMetrics.hitTargetHeight,
                    minHeight: CompactSingleCanvasTopBarMetrics.hitTargetHeight
                )
                .contentShape(Circle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .fixedSize()
        .layoutPriority(1)
        .accessibilityLabel(L10n.text("ui.me"))
        .accessibilityIdentifier("compact.topBar.me")
    }

    private var deviceButton: some View {
        Button(action: onOpenDevices) {
            deviceButtonLabel
                .frame(
                    minWidth: CompactSingleCanvasTopBarMetrics.hitTargetHeight,
                    minHeight: CompactSingleCanvasTopBarMetrics.hitTargetHeight
                )
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.devices"))
        .accessibilityValue(deviceState.accessibilityValue)
        .accessibilityIdentifier("compact.topBar.devices")
    }

    @ViewBuilder
    private var deviceButtonLabel: some View {
        switch deviceState {
        case .unpaired:
            lightStatusCapsule(
                dotColor: tokens.tertiaryText,
                title: L10n.text("ui.not_connected"),
                titleColor: tokens.secondaryText
            )

        case .disconnected:
            disconnectedWarningCapsule

        case .connecting(let hostName, let platform, let isMultiHost):
            if isMultiHost, let hostName {
                multiHostCapsule(
                    hostName: hostName,
                    platform: platform,
                    dotColor: tokens.warning
                )
            } else {
                quietComputerCircle(dotColor: tokens.warning)
            }

        case .multiHostOnline(let hostName, let platform, let isConnected):
            multiHostCapsule(
                hostName: hostName,
                platform: platform,
                dotColor: isConnected ? tokens.success : tokens.tertiaryText
            )

        case .singleHostOnline(_, let isConnected):
            quietComputerCircle(dotColor: isConnected ? tokens.success : tokens.tertiaryText)
        }
    }

    private func lightStatusCapsule(
        dotColor: Color,
        title: String,
        titleColor: Color
    ) -> some View {
        HStack(spacing: CompactSingleCanvasTopBarMetrics.capsuleItemSpacing) {
            Circle()
                .fill(dotColor)
                .frame(
                    width: CompactSingleCanvasTopBarMetrics.capsuleStatusDotSize,
                    height: CompactSingleCanvasTopBarMetrics.capsuleStatusDotSize
                )
                .accessibilityHidden(true)
            Text(title)
                .font(themeStore.uiFont(.subheadline, weight: .medium))
                .foregroundStyle(titleColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, CompactSingleCanvasTopBarMetrics.capsuleHorizontalPadding)
        .frame(minHeight: CompactSingleCanvasTopBarMetrics.controlVisualHeight)
        .workbenchGlassSurface(shape: Capsule(), tokens: tokens, interactive: true)
        .contentShape(Capsule())
    }

    private var disconnectedWarningCapsule: some View {
        let usesHighContrast = reduceTransparency || colorSchemeContrast == .increased
        return HStack(spacing: CompactSingleCanvasTopBarMetrics.capsuleItemSpacing) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tokens.warning)
                .accessibilityHidden(true)

            Text(L10n.text("ui.connection_interrupted"))
                .font(themeStore.uiFont(.subheadline, weight: .semibold))
                .foregroundStyle(tokens.warning)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, CompactSingleCanvasTopBarMetrics.capsuleHorizontalPadding)
        .frame(minHeight: CompactSingleCanvasTopBarMetrics.controlVisualHeight)
        .workbenchGlassSurface(shape: Capsule(), tokens: tokens, interactive: true)
        .overlay {
            Capsule()
                .fill(tokens.warning.opacity(usesHighContrast ? 0.16 : 0.10))
                .allowsHitTesting(false)
        }
        .overlay {
            Capsule()
                .strokeBorder(
                    tokens.warning.opacity(usesHighContrast ? 0.65 : 0.35),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        }
        .contentShape(Capsule())
    }

    private func multiHostCapsule(
        hostName: String,
        platform: HostPlatformIconKind,
        dotColor: Color
    ) -> some View {
        HStack(spacing: CompactSingleCanvasTopBarMetrics.capsuleItemSpacing) {
            HostPlatformGlyph(
                kind: platform,
                size: CompactSingleCanvasTopBarMetrics.platformGlyphSize
            )
            .accessibilityHidden(true)

            Text(hostName)
                .font(themeStore.uiFont(.subheadline, weight: .medium))
                .foregroundStyle(tokens.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)

            Circle()
                .fill(dotColor)
                .frame(
                    width: CompactSingleCanvasTopBarMetrics.capsuleStatusDotSize,
                    height: CompactSingleCanvasTopBarMetrics.capsuleStatusDotSize
                )
                .accessibilityHidden(true)
        }
        .padding(.horizontal, CompactSingleCanvasTopBarMetrics.capsuleHorizontalPadding)
        .frame(minHeight: CompactSingleCanvasTopBarMetrics.controlVisualHeight)
        .workbenchGlassSurface(shape: Capsule(), tokens: tokens, interactive: true)
        .contentShape(Capsule())
        .frame(maxWidth: CompactSingleCanvasTopBarMetrics.multiHostMaxWidth, alignment: .trailing)
    }

    private func quietComputerCircle(dotColor: Color) -> some View {
        WorkbenchNavigationIcon.devices.navigationImage()
            .resizable()
            .scaledToFit()
            .frame(
                width: CompactSingleCanvasTopBarMetrics.iconSize,
                height: CompactSingleCanvasTopBarMetrics.iconSize
            )
            .foregroundStyle(tokens.primaryText.opacity(0.88))
            .frame(
                width: CompactSingleCanvasTopBarMetrics.controlVisualHeight,
                height: CompactSingleCanvasTopBarMetrics.controlVisualHeight
            )
            .workbenchGlassSurface(shape: Circle(), tokens: tokens, interactive: true)
            .overlay(alignment: .bottomTrailing) {
                Circle()
                    .fill(dotColor)
                    .frame(
                        width: CompactSingleCanvasTopBarMetrics.circleStatusDotSize,
                        height: CompactSingleCanvasTopBarMetrics.circleStatusDotSize
                    )
                    .overlay {
                        Circle()
                            .stroke(tokens.workbenchCanvasBackground, lineWidth: 1.5)
                    }
                    .padding(.trailing, 5)
                    .padding(.bottom, 5)
            }
            .contentShape(Circle())
    }
}
