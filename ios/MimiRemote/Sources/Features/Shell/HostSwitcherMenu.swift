import SwiftUI

enum HostSwitcherPresentation {
    case sidebar
    case toolbar
}

/// 顶栏空间很小，健康连接不再占用一枚“成功”圆点；只有进行中或异常状态才显示徽标。
/// 视觉形态与连接状态分开解析，便于测试每种状态而不依赖 SwiftUI 视图检查。
enum HostToolbarConnectionBadge: Equatable {
    case hidden
    case progress
    case offline
    case failed
    case unknown

    /// - Parameter pageShowsConnectionProgress: 正文此刻自己就在讲"正在连接/正在加载"。
    ///   同一件事说两遍会让用户读成"两处都在转"，因此这种页面上只保留结论型徽标
    ///   （离线、失败、未知），进行中交给正文那一处表达。
    static func resolve(
        isSwitching: Bool,
        isNetworkUnavailable: Bool,
        connectionStatus: ConnectionStatus,
        pageShowsConnectionProgress: Bool = false
    ) -> HostToolbarConnectionBadge {
        if isSwitching {
            return pageShowsConnectionProgress ? .hidden : .progress
        }
        if isNetworkUnavailable {
            return .offline
        }
        switch connectionStatus {
        case .connected:
            return .hidden
        case .testing:
            return pageShowsConnectionProgress ? .hidden : .progress
        case .failed:
            return .failed
        case .idle:
            return .unknown
        }
    }
}

struct HostSwitcherMenu: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var hostStatusStore: HostStatusStore
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var managedConnectionEntitlementStore: ManagedConnectionEntitlementStore
    @Environment(\.colorScheme) private var colorScheme

    let presentation: HostSwitcherPresentation
    let usesCondensedSidebarMetrics: Bool
    /// 所在页面的正文已经在表达"正在连接/正在加载"。设备入口此时不再叠一枚转圈。
    let suppressesProgressBadge: Bool
    let manageConnections: () -> Void

    init(
        presentation: HostSwitcherPresentation,
        usesCondensedSidebarMetrics: Bool = false,
        suppressesProgressBadge: Bool = false,
        manageConnections: @escaping () -> Void
    ) {
        self.presentation = presentation
        self.usesCondensedSidebarMetrics = usesCondensedSidebarMetrics
        self.suppressesProgressBadge = suppressesProgressBadge
        self.manageConnections = manageConnections
    }

    @State private var switchFailure: HostSwitchFailure?

    var body: some View {
        styledMenu
            // 原生 Menu 没有 onOpen；同步手势只启动独立的一次性探测，菜单展示绝不等待网络。
            .simultaneousGesture(TapGesture().onEnded {
                hostStatusStore.refreshIfNeeded(appStore: appStore, sessionStore: sessionStore)
            })
            .task(id: platformRefreshTrigger) {
                guard Self.needsPlatformRefresh(appStore.connectionProfiles) else {
                    return
                }
                hostStatusStore.refreshIfNeeded(appStore: appStore, sessionStore: sessionStore)
            }
            .accessibilityIdentifier(accessibilityIdentifier)
            .hostSwitchFailureAlert(
                switchFailure?.resolvingDisplayNames(in: appStore.connectionProfiles), isPresented: errorPresentation,
                retry: { switchToProfile($0.targetProfileID) }, manageConnections: manageConnections
            )
    }

    @ViewBuilder
    private var styledMenu: some View {
        switch presentation {
        case .sidebar:
            switcherMenu
        case .toolbar:
            switcherMenu
        }
    }

    private var switcherMenu: some View {
        // 菜单沿用最近切换的电脑排在末尾的顺序，显示序号始终从原保存顺序取。
        let profiles = appStore.connectionProfiles
        let menuProfiles = profiles.sorted { ($0.lastSuccessfulAt ?? .distantPast) < ($1.lastSuccessfulAt ?? .distantPast) }
        return Menu {
            ForEach(menuProfiles) { profile in
                Button {
                    switchToProfile(profile.id)
                } label: {
                    Text(profiles.computerDisplayName(for: profile))
                    Text(HostSwitchConnectionMethod.forHostSwitch(profile: profile).displayTitle)
                    Image(systemName: menuSystemImage(for: profile))
                }
                // 一台电脑握手慢时仍可改选其他电脑（#801）；只禁用当前电脑和正在切过去的那台。
                .disabled(
                    profile.id == appStore.activeConnectionProfileID ||
                        profile.id == sessionStore.connectionSwitchTargetProfileID
                )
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

            Button {
                hostStatusStore.refreshIfNeeded(appStore: appStore, sessionStore: sessionStore)
            } label: {
                Label(L10n.text("ui.check_host_status"), systemImage: "arrow.clockwise")
            }
            .disabled(sessionStore.isConnectionSwitchInProgress || sessionStore.isNetworkUnavailable)

            Button(action: manageConnections) {
                Label(L10n.text("ui.manage_connections"), systemImage: "gearshape")
            }
        } label: {
            switcherLabel
        }
    }

    @ViewBuilder
    private var switcherLabel: some View {
        let profileName = appStore.connectionProfiles.computerDisplayName(for: appStore.activeConnectionProfileID)
            ?? L10n.text("ui.current_mac")
        // 状态行跟随预热窗口，而不是单看 connectionStatus：冷启动的首个 preflight 在隧道
        // 建好之前几乎必然失败，让状态行先亮红点等于把过程说成结论。菜单项的禁用仍只跟
        // 真正的切换操作走，普通冷启动不该锁住换电脑入口。
        let isSwitching = sessionStore.isEstablishingConnection

        switch presentation {
        case .sidebar:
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
                    // 连接中也只画一枚静止圆点，不再转圈：动效统一由正文正中的加载圆环表达，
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
        case .toolbar:
            // 顶栏始终使用服务端真实平台增强辨识度；只有未知平台继续使用通用电脑，
            // 避免根据名称或地址猜测系统。
            ZStack(alignment: .bottomTrailing) {
                // 圆形按钮的触控范围保持不变，只放大品牌图形的光学占比。
                HostPlatformGlyph(kind: currentHostIconKind, size: 22)
                    .frame(width: 22, height: 22)

                toolbarConnectionBadge(
                    HostToolbarConnectionBadge.resolve(
                        isSwitching: isSwitching,
                        isNetworkUnavailable: sessionStore.isNetworkUnavailable,
                        connectionStatus: appStore.connectionStatus,
                        pageShowsConnectionProgress: suppressesProgressBadge
                    )
                )
            }
            // 健康连接是页面正常工作的基线，不再叠一枚容易与任务状态混淆的绿点。
            .foregroundStyle(themeStore.tokens(for: colorScheme).accentText)
            // 磨砂圆交给调用方：放在导航栏里必须用不参与布局的
            // `workbenchToolbarChromeCircle`，放在自由浮层里才能用带真实尺寸的
            // `workbenchChromeCircle`。这里统一画会让导航栏那一路撑坏安全区。
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(switcherAccessibilityLabel(
                profileName: profileName,
                connectionText: isSwitching ? L10n.text("ui.connecting") : currentConnectionText
            )))
        }
    }

    @ViewBuilder
    private func toolbarConnectionBadge(_ badge: HostToolbarConnectionBadge) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)

        switch badge {
        case .hidden:
            EmptyView()
        case .progress:
            ProgressView()
                .controlSize(.mini)
                .tint(tokens.accentText)
                .frame(width: 14, height: 14)
                .background(tokens.background, in: Circle())
                .offset(x: 5, y: 5)
                .accessibilityHidden(true)
        case .offline:
            toolbarStatusSymbol("wifi.slash", color: tokens.warning, tokens: tokens)
        case .failed:
            toolbarStatusSymbol("exclamationmark.circle.fill", color: .red, tokens: tokens)
        case .unknown:
            toolbarStatusSymbol("questionmark.circle", color: .secondary, tokens: tokens)
        }
    }

    private func toolbarStatusSymbol(
        _ systemName: String,
        color: Color,
        tokens: ThemeTokens
    ) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(color)
            .frame(width: 14, height: 14)
            .background(tokens.background, in: Circle())
            // 徽标外移，避免覆盖平台图形；触控范围仍由外层 44pt 按钮提供。
            .offset(x: 5, y: 5)
            .accessibilityHidden(true)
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

    private var accessibilityIdentifier: String {
        switch presentation {
        case .sidebar:
            return "hostSwitcher.sidebar.menu"
        case .toolbar:
            return "hostSwitcher.toolbar.menu"
        }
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

    private func menuSystemImage(for profile: ConnectionProfile) -> String {
        if profile.id == appStore.activeConnectionProfileID {
            return "checkmark.circle.fill"
        }
        if sessionStore.connectionSwitchTargetProfileID == profile.id {
            return "clock"
        }
        switch hostStatusStore.status(for: profile).state {
        case .available:
            return "circle.fill"
        case .checking:
            return "clock"
        case .unavailable:
            return "wifi.slash"
        case .authenticationRequired:
            return "key.slash"
        case .identityMismatch:
            return "exclamationmark.shield"
        case .upgradeRequired:
            return "arrow.up.circle"
        case .unknown:
            return "circle"
        }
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
        let targetName = appStore.connectionProfiles.computerDisplayName(for: profileID) ?? L10n.text("ui.this_mac")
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

extension View {
    func hostSwitchFailureAlert(
        _ failure: HostSwitchFailure?, isPresented: Binding<Bool>,
        retry: @escaping (HostSwitchFailure) -> Void, manageConnections: @escaping () -> Void
    ) -> some View {
        alert(
            failure?.title ?? L10n.text("ui.switch_failed"), isPresented: isPresented, presenting: failure
        ) { failure in
            Button(L10n.text("ui.retry")) { retry(failure) }
            Button(L10n.text("ui.manage_connections"), action: manageConnections)
            Button(L10n.text("ui.got_it"), role: .cancel) {}
        } message: { failure in
            Text(failure.alertMessage)
        }
    }
}

/// URL 可以从任意页面进入。只有前台呈现宿主弹菜单的 Alert；设备首页直接显示同一份错误。
struct PairingLinkSwitchFeedback: ViewModifier {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var entitlementStore: ManagedConnectionEntitlementStore
    var isActive = true
    var showsInline = false
    let manageConnections: () -> Void

    func body(content: Content) -> some View {
        let pending = sessionStore.pairingSwitchFailure
        content.hostSwitchFailureAlert(
            pending?.failure.resolvingDisplayNames(in: appStore.connectionProfiles),
            isPresented: Binding(
                get: { isActive && !showsInline && pending?.retryURL != nil },
                set: { if !$0 { consumeLink(pending) } }
            ),
            retry: { _ in
                guard let url = pending?.retryURL else { return }
                Task { await sessionStore.openPairingLink(url, hasActiveMimiEntitlement: entitlementStore.hasActiveEntitlement) }
            },
            manageConnections: manageConnections
        )
        .onChange(of: isActive && showsInline ? pending?.id : nil, initial: true) { _, id in
            if id != nil { consumeLink(pending) }
        }
    }

    private func consumeLink(_ pending: PairingSwitchFailure?) {
        guard let pending, sessionStore.pairingSwitchFailure?.id == pending.id, pending.retryURL != nil else { return }
        sessionStore.pairingSwitchFailure?.retryURL = nil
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
