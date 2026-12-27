import SwiftUI

struct HostSwitcherMenu: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var hostStatusStore: HostStatusStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    let usesCondensedSidebarMetrics: Bool
    let manageConnections: () -> Void

    var body: some View {
        switcherLabel
            .modifier(HostSwitchMenuModifier(placement: .sidebar, manageConnections: manageConnections))
            .task(id: platformRefreshTrigger) {
                guard Self.needsPlatformRefresh(appStore.connectionProfiles) else {
                    return
                }
                hostStatusStore.refreshIfNeeded(appStore: appStore, sessionStore: sessionStore)
            }
            .accessibilityIdentifier("hostSwitcher.sidebar.menu")
    }

    @ViewBuilder
    private var switcherLabel: some View {
        let profileName = ConnectionProfileDisplayNames(appStore.connectionProfiles)
            .standaloneName(for: appStore.activeConnectionProfileID)
            ?? L10n.text("ui.current_mac")
        // 状态行跟随预热窗口，而不是单看 connectionStatus：冷启动的首个 preflight 在隧道
        // 建好之前几乎必然失败，让状态行先亮红点等于把过程说成结论。菜单项的禁用仍只跟
        // 真正的切换操作走，普通冷启动不该锁住换电脑入口。
        let isSwitching = sessionStore.isEstablishingConnection

        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: usesCondensedSidebarMetrics ? 4 : 6) {
                Text(profileName)
                    .font(
                        usesCondensedSidebarMetrics
                            ? .subheadline.weight(.semibold)
                            : .headline.weight(.semibold)
                    )
                    // 设备名称是导航标识，不是主题操作：Menu 标签默认继承全局 tint，
                    // 会被染成主题色；这里固定回正文色，任何预设下都保持中性可读。
                    .foregroundStyle(themeStore.tokens(for: colorScheme).primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 5) {
                if appStore.connectionProfiles.count > 1 {
                    // 侧栏把平台降为状态行的小型辅助信息，避免与额度入口和主机名称争抢视觉。
                    HostPlatformGlyph(kind: currentHostIconKind, size: 11)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                // 连接中也只画一枚静止圆点，动效统一由正文正中的连接指示器表达，
                // 侧栏是状态行，文字"正在连接…"已经说清楚（#624）。橙色与 `.testing` 同义。
                Circle()
                    .fill(isSwitching ? Color.orange : currentConnectionColor)
                    .frame(width: 6, height: 6)
                Text(isSwitching ? L10n.text("ui.connecting") : currentConnectionText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(
            maxWidth: usesCondensedSidebarMetrics ? 136 : 150,
            minHeight: WorkbenchChromeIconMetrics.minimumHitTarget,
            alignment: .leading
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(switcherAccessibilityLabel(
            profileName: profileName,
            connectionText: isSwitching ? L10n.text("ui.connecting") : currentConnectionText
        )))
    }

    private var currentHostIconKind: HostPlatformIconKind {
        Self.iconKind(for: appStore.activeConnectionProfile)
    }

    static func iconKind(for profile: ConnectionProfile?) -> HostPlatformIconKind {
        profile?.hostPlatform.iconKind ?? .genericComputer
    }

    static func needsPlatformRefresh(_ profiles: [ConnectionProfile]) -> Bool {
        profiles.contains(where: { $0.hostPlatform == .unknown })
    }

    private var platformRefreshTrigger: String {
        let profiles = appStore.connectionProfiles.map {
            "\($0.id):\($0.revision):\($0.hostPlatform.rawValue)"
        }.joined(separator: "|")
        return [
            profiles,
            String(sessionStore.isLoading),
            String(sessionStore.isNetworkUnavailable),
            String(sessionStore.isAppInBackground)
        ].joined(separator: ":")
    }

    private func switcherAccessibilityLabel(
        profileName: String,
        connectionText: String
    ) -> String {
        var components = [profileName]
        if let platformName = appStore.activeConnectionProfile?.hostPlatform.displayName {
            components.append(platformName)
        }
        components.append(connectionText)
        return components.joined(separator: ", ")
    }

    private var currentConnectionColor: Color {
        if sessionStore.isNetworkUnavailable {
            return .orange
        }
        switch appStore.connectionStatus {
        case .connected:
            return .green
        case .testing:
            return .orange
        case .failed:
            return .red
        case .idle:
            return .secondary
        }
    }

    private var currentConnectionText: String {
        if sessionStore.isNetworkUnavailable {
            return L10n.text("ui.offline")
        }
        switch appStore.connectionStatus {
        case .connected:
            return L10n.text("ui.connected")
        case .testing:
            return L10n.text("ui.connecting")
        case .failed:
            return L10n.text("ui.connection_failed")
        case .idle:
            return L10n.text("ui.connection_status")
        }
    }
}

/// 侧栏、底部「我的」长按菜单和弹窗快捷按钮共用同一条切换、取消和失败恢复路径。
struct HostSwitchMenuModifier: ViewModifier {
    enum Placement {
        case sidebar
        case compactDock
        case compactSheet
    }

    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var hostStatusStore: HostStatusStore
    @EnvironmentObject private var managedConnectionEntitlementStore: ManagedConnectionEntitlementStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var switchFailure: HostSwitchFailure?

    let placement: Placement
    let manageConnections: () -> Void

    func body(content: Content) -> some View {
        let failure = switchFailure?.resolvingDisplayNames(in: appStore.connectionProfiles)
        control(content)
            .alert(
                failure?.title ?? L10n.text("ui.switch_failed"),
                isPresented: errorPresentation,
                presenting: failure
            ) { failure in
                Button(L10n.text("ui.retry")) {
                    switchToProfile(failure.targetProfileID)
                }
                Button(L10n.text("ui.manage_connections")) {
                    manageConnections()
                }
                Button(L10n.text("ui.got_it"), role: .cancel) {}
            } message: { failure in
                Text(failure.alertMessage)
            }
    }

    @ViewBuilder
    private func control(_ content: Content) -> some View {
        // 原生菜单不等待网络；沿用已有的按需探测和缓存，轻点「我的」不触发探测。
        switch placement {
        case .sidebar:
            hostMenu(content)
        case .compactSheet:
            CompactHostSwitchControl(
                model: appStore.connectionProfileSettingsModel,
                switchingID: sessionStore.connectionSwitchTargetProfileID,
                switchToProfile: switchToProfile,
                cancel: sessionStore.cancelConnectionSwitch
            ) {
                hostMenu(content)
                    .menuOrder(.fixed)
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings.deviceCard.switchMenu")
            }
        case .compactDock:
            content
                .contentShape(.contextMenuPreview, Circle())
                .contextMenu { menuItems }
                .simultaneousGesture(LongPressGesture(minimumDuration: 0.3).onEnded { _ in
                    hostStatusStore.refreshIfNeeded(appStore: appStore, sessionStore: sessionStore)
                })
                .accessibilityHint(L10n.text("ui.dock_switch_computer_hint"))
        }
    }

    private func hostMenu(_ content: Content) -> some View {
        Menu {
            menuItems
        } label: {
            content
        }
        .simultaneousGesture(TapGesture().onEnded {
            hostStatusStore.refreshIfNeeded(appStore: appStore, sessionStore: sessionStore)
        })
    }

    // 辅助功能字号下系统菜单会隐藏图标，保留完整的「当前」文字和线路供阅读、朗读。
    private var usesCompactMenu: Bool {
        placement == .compactSheet && !dynamicTypeSize.isAccessibilitySize && !voiceOverEnabled
    }

    @ViewBuilder
    private var menuItems: some View {
        let compact = usesCompactMenu
        let profiles = appStore.connectionProfiles
        let names = ConnectionProfileDisplayNames(profiles)
        let showsMethod = !compact || HostSwitchMenuOption.hasDifferentMethods(profiles)
        ForEach(HostSwitchMenuOption.menuProfiles(profiles)) { profile in
            let option = HostSwitchMenuOption(
                isCurrent: profile.id == appStore.activeConnectionProfileID,
                isSwitching: profile.id == sessionStore.connectionSwitchTargetProfileID,
                networkUnavailable: sessionStore.isNetworkUnavailable,
                probe: hostStatusStore.status(for: profile).state
            )
            let method = showsMethod
                ? names.methodTitle(for: profile.id) ?? HostSwitchConnectionMethod.forHostSwitch(profile: profile).displayTitle
                : nil
            let detail = option.menuDetail(compact: compact, method: method)
            Button {
                switchToProfile(profile.id)
            } label: {
                Text(names[profile.id] ?? profile.displayName)
                if let subtitle = detail.subtitle {
                    Text(subtitle)
                }
                if let symbol = detail.symbol {
                    Image(systemName: symbol)
                }
            }
            // 一台电脑握手慢时仍可改选其他电脑（#801）；只禁用当前电脑和正在切过去的那台。
            .disabled(option.isDisabled)
            .accessibilityAddTraits(option.isCurrent ? .isSelected : [])
            .accessibilityIdentifier("hostSwitcher.profile.\(profile.id)")
        }

        if !appStore.connectionProfiles.isEmpty {
            Divider()
        }

        if sessionStore.isConnectionSwitchInProgress {
            Button {
                sessionStore.cancelConnectionSwitch()
            } label: {
                Label(L10n.text("ui.cancel_computer_switch"), systemImage: "xmark.circle")
            }
        }

        if compact {
            ControlGroup {
                connectionActions
            }
            .controlGroupStyle(.menu)
        } else {
            connectionActions
        }
    }

    @ViewBuilder
    private var connectionActions: some View {
        Button {
            hostStatusStore.refreshIfNeeded(appStore: appStore, sessionStore: sessionStore)
        } label: {
            Label(
                usesCompactMenu ? L10n.text("ui.refresh_status") : L10n.text("ui.check_host_status"),
                systemImage: "arrow.clockwise"
            )
        }
        .disabled(sessionStore.isConnectionSwitchInProgress || sessionStore.isNetworkUnavailable)

        Button(action: manageConnections) {
            Label(
                usesCompactMenu ? L10n.text("ui.host_switch_manage") : L10n.text("ui.manage_connections"),
                systemImage: "gearshape"
            )
        }
    }

    private var errorPresentation: Binding<Bool> {
        Binding(
            get: { switchFailure != nil },
            set: { isPresented in
                if !isPresented {
                    switchFailure = nil
                }
            }
        )
    }

    private func switchToProfile(_ profileID: String) {
        guard profileID != appStore.activeConnectionProfileID,
              profileID != sessionStore.connectionSwitchTargetProfileID else {
            return
        }
        hostStatusStore.cancel()
        switchFailure = nil
        let targetProfile = appStore.connectionProfiles.first { $0.id == profileID }
        let targetRoute = targetProfile?.routeForHostSwitch
        let targetMethod = HostSwitchConnectionMethod.forHostSwitch(profile: targetProfile)
        let targetName = targetProfile?.displayName ?? L10n.text("ui.this_mac")
        Task {
            var previousHost: HostSwitchPreviousHost?
            do {
                _ = try await sessionStore.switchConnectionProfile(id: profileID) { previousHost = $0 }
                if await sessionStore.refreshAfterConnectionCommit(maxWait: 10) {
                    HostSwitchSignpost.event("session_index_visible")
                }
            } catch is CancellationError {
                // 退后台、用户取消或被新的选择取代时保留原 Mac，不弹失败。
            } catch {
                let stillConnected = sessionStore.isPreviousHostStillConnected(
                    previous: previousHost,
                    attemptedTargetRoute: targetRoute
                )
                switchFailure = HostSwitchFailure.make(
                    targetProfileID: profileID,
                    targetName: targetName,
                    targetRoute: targetRoute,
                    targetMethod: targetMethod,
                    error: error,
                    previous: previousHost,
                    previousStillConnected: stillConnected,
                    hasActiveMimiEntitlement: managedConnectionEntitlementStore.hasActiveEntitlement
                )
            }
        }
    }
}

struct HostSwitchMenuOption {
    let isCurrent: Bool
    let isSwitching: Bool
    let networkUnavailable: Bool
    let probe: HostProbeState

    var isDisabled: Bool { isCurrent || isSwitching }

    // 无网时不把上次探测到的「可用」当成当前可达，也不把未知展示成离线。
    private var display: (icon: String, status: String?) {
        if isCurrent { return ("checkmark.circle.fill", L10n.text("ui.current_label")) }
        if isSwitching { return ("clock", L10n.text("ui.connecting")) }
        if networkUnavailable { return ("wifi.slash", L10n.text("ui.offline")) }
        switch probe {
        case .available: return ("circle.fill", L10n.text("ui.available"))
        case .checking: return ("clock", L10n.text("ui.under_inspection"))
        case .unavailable: return ("wifi.slash", L10n.text("ui.connection_check_detail_unreachable"))
        case .authenticationRequired: return ("key.slash", nil)
        case .identityMismatch: return ("exclamationmark.shield", nil)
        case .upgradeRequired: return ("arrow.up.circle", nil)
        case .unknown: return ("circle", nil)
        }
    }

    var systemImage: String { display.icon }

    /// 菜单保留最近连接的电脑在末尾的顺序，显示序号始终来自原始档案数组。
    static func menuProfiles(_ profiles: [ConnectionProfile]) -> [ConnectionProfile] {
        profiles.sorted { ($0.lastSuccessfulAt ?? .distantPast) < ($1.lastSuccessfulAt ?? .distantPast) }
    }

    static func hasDifferentMethods(_ profiles: [ConnectionProfile]) -> Bool {
        guard let first = profiles.first else { return false }
        let method = HostSwitchConnectionMethod.forHostSwitch(profile: first)
        return profiles.dropFirst().contains { HostSwitchConnectionMethod.forHostSwitch(profile: $0) != method }
    }

    func menuDetail(compact: Bool, method: String?) -> (symbol: String?, subtitle: String?) {
        if compact && isCurrent { return ("checkmark", method) }
        if compact && !networkUnavailable && !isSwitching && probe == .unknown { return (nil, method) }
        return (systemImage, method.map(subtitle) ?? display.status)
    }

    func subtitle(method: String) -> String {
        [display.status, method].compactMap { $0 }.joined(separator: " · ")
    }
}

/// 三个平台图标保持相同的视觉盒，连接状态由调用方独立表达。
/// 默认使用品牌色；设置行可切成单色并继承调用方前景色，但继续复用相同轮廓和比例。
struct HostPlatformGlyph: View {
    let kind: HostPlatformIconKind
    let size: CGFloat
    let monochrome: Bool

    init(kind: HostPlatformIconKind, size: CGFloat = 18, monochrome: Bool = false) {
        self.kind = kind
        self.size = size
        self.monochrome = monochrome
    }

    @ViewBuilder
    private var glyph: some View {
        if monochrome {
            monochromeGlyph
        } else {
            brandedGlyph
        }
    }

    @ViewBuilder
    private var brandedGlyph: some View {
        switch kind {
        case .apple:
            AppleRainbowMark(size: size * 8 / 9)
        case .windows11:
            Windows11Mark(spacing: size / 12)
                .frame(width: size * 5 / 6, height: size * 5 / 6)
        case .linuxTux:
            LinuxTuxMark(size: size)
        case .genericComputer:
            Image(systemName: "desktopcomputer")
                .font(.system(size: size * 8 / 9, weight: size < 14 ? .medium : .semibold))
                .symbolRenderingMode(.hierarchical)
        }
    }

    @ViewBuilder
    private var monochromeGlyph: some View {
        switch kind {
        case .apple:
            Image(systemName: "apple.logo")
                .resizable()
                .scaledToFit()
                .frame(width: size * 8 / 9, height: size * 8 / 9)
        case .windows11:
            Rectangle()
                .mask {
                    Windows11Mark(spacing: size / 12)
                }
                .frame(width: size * 5 / 6, height: size * 5 / 6)
        case .linuxTux:
            Image("LinuxTux")
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
                .frame(width: size * 17 / 18, height: size)
        case .genericComputer:
            Image(systemName: "desktopcomputer")
                .font(.system(size: size * 8 / 9, weight: size < 14 ? .medium : .semibold))
                .symbolRenderingMode(.monochrome)
        }
    }

    var body: some View {
        glyph
            .frame(width: size, height: size)
    }
}

/// 1977 彩虹苹果从上到下依次为绿、黄、橙、红、紫、蓝。
/// 直接用系统 Apple 轮廓做遮罩，既保留经典咬口，也无需维护另一份轮廓资源。
private struct AppleRainbowMark: View {
    @Environment(\.colorScheme) private var colorScheme

    let size: CGFloat

    private let colors: [Color] = [
        Color(red: 0.38, green: 0.73, blue: 0.27),
        Color(red: 0.99, green: 0.72, blue: 0.15),
        Color(red: 0.96, green: 0.51, blue: 0.12),
        Color(red: 0.88, green: 0.23, blue: 0.24),
        Color(red: 0.59, green: 0.24, blue: 0.59),
        Color(red: 0.00, green: 0.62, blue: 0.86)
    ]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(colors.indices, id: \.self) { index in
                colors[index]
            }
        }
        .frame(width: size, height: size)
        .mask {
            Image(systemName: "apple.logo")
                .resizable()
                .scaledToFit()
        }
        // 黄色条在浅色背景、黑色轮廓在深色背景都需要一层极轻的边缘分离。
        .shadow(
            color: colorScheme == .dark ? .white.opacity(0.24) : .black.opacity(0.18),
            radius: max(0.35, size / 36)
        )
    }
}

private struct Windows11Mark: View {
    let spacing: CGFloat

    var body: some View {
        VStack(spacing: spacing) {
            HStack(spacing: spacing) {
                tile
                tile
            }
            HStack(spacing: spacing) {
                tile
                tile
            }
        }
    }

    private var tile: some View {
        Rectangle()
            .fill(Color(red: 0.00, green: 0.47, blue: 0.83))
    }
}

/// 在现有可缩放 Tux 轮廓内叠加经典黑白、橙黄配色。
/// 彩色色块保持在透明负空间内，整体裁到统一视觉盒，避免缩小时污染状态圆点。
private struct LinuxTuxMark: View {
    @Environment(\.colorScheme) private var colorScheme

    let size: CGFloat

    private var width: CGFloat { size * 17 / 18 }
    private var outline: Color {
        colorScheme == .dark ? .white.opacity(0.34) : .black.opacity(0.12)
    }

    var body: some View {
        ZStack {
            // 原 SVG 的眼睛、肚皮和脚掌本身就是透明负空间，不能再把它当最终遮罩。
            // 先绘制黑色模板，再把经典配色填回这些区域，深色背景下才不会被透穿。
            Image("LinuxTux")
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
                .foregroundStyle(Color(red: 0.08, green: 0.09, blue: 0.10))

            Ellipse()
                .fill(Color(red: 0.95, green: 0.95, blue: 0.92))
                .frame(width: width * 0.58, height: size * 0.55)
                .offset(y: size * 0.14)

            eye(xOffset: -width * 0.09)
            eye(xOffset: width * 0.09)

            TuxBeakShape()
                .fill(Color(red: 0.98, green: 0.66, blue: 0.08))
                .frame(width: width * 0.28, height: size * 0.14)
                .offset(y: -size * 0.13)

            foot(xOffset: -width * 0.20)
            foot(xOffset: width * 0.20)
        }
        .frame(width: width, height: size)
        .clipped()
        .shadow(color: outline, radius: max(0.45, size / 24))
    }

    private func eye(xOffset: CGFloat) -> some View {
        ZStack {
            Ellipse()
                .fill(Color.white)
                .frame(width: width * 0.19, height: size * 0.22)
            Circle()
                .fill(Color.black)
                .frame(width: max(1, width * 0.065), height: max(1, width * 0.065))
                .offset(y: size * 0.015)
        }
        .offset(x: xOffset, y: -size * 0.28)
    }

    private func foot(xOffset: CGFloat) -> some View {
        Ellipse()
            .fill(Color(red: 0.96, green: 0.57, blue: 0.06))
            .frame(width: width * 0.44, height: size * 0.18)
            .offset(x: xOffset, y: size * 0.43)
    }
}

private struct TuxBeakShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
        path.closeSubpath()
        return path
    }
}
