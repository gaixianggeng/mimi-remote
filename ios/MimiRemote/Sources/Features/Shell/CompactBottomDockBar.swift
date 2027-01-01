import SwiftUI
import UIKit

/// 紧凑单画布底部三段浮栏（`👤` / 搜索胶囊 / `+`）的视觉与触控度量。
enum CompactBottomDockMetrics {
    static let controlSize: CGFloat = 48
    static let horizontalPadding: CGFloat = PhoneSessionFloatingCapsuleMetrics.horizontalScreenMargin
    static let interItemSpacing: CGFloat = 10
    static let topPadding: CGFloat = 8
    static let bottomPadding: CGFloat = 8
    static let keyboardBottomPadding: CGFloat = 8
    static let minimumBottomScreenMargin: CGFloat = 28
    static let maxSafeAreaBorrow: CGFloat = 6
    static let safeAreaBorrowThreshold: CGFloat = 64
    static let meIconSize: CGFloat = 20
    static let plusIconSize: CGFloat = 22
    static let warningDotSize: CGFloat = 8
    static let dockClearanceExtra: CGFloat = 72

    /// 供 `workbenchBottomChromeClearance` 环境值使用，确保列表末行能完整滚到三段浮栏上方。
    static func bottomChromeClearance(bottomSafeAreaInset: CGFloat) -> CGFloat {
        max(bottomSafeAreaInset, 16) + dockClearanceExtra
    }

    /// 紧凑单画布底部三段浮栏在安全区上方的实际底边距（与会话详情输入栏解耦）：
    /// - 常规 Face ID / 灵动岛安全区（如 34pt）轻度借用 6pt 安全区上沿，使浮栏底边距物理屏底约 28pt
    ///   （贴合 iOS 26 原生底部工具栏 `.bottomBar` 与机身下圆角的同心高度，避免列表页悬空偏高）；
    /// - iPad 紧凑分屏（20pt 安全区）、搜索聚焦弹出键盘、无底部安全区或存在较大底部遮挡（> 64pt）时保持完整 8pt 正间距。
    static func resolvedBottomPadding(
        bottomSafeAreaInset: CGFloat,
        isSearchFocused: Bool
    ) -> CGFloat {
        guard !isSearchFocused else { return keyboardBottomPadding }
        guard bottomSafeAreaInset > 0, bottomSafeAreaInset <= safeAreaBorrowThreshold else {
            return bottomPadding
        }
        let targetPadding = minimumBottomScreenMargin - bottomSafeAreaInset
        return max(-maxSafeAreaBorrow, min(bottomPadding, targetPadding))
    }
}

/// 紧凑单画布左下「我的」圆钮警告微点判定单一事实源。
enum CompactDockMeAttentionPolicy {
    static func showsWarningDot(
        hasNoConfiguredHost: Bool,
        connectionStatus: ConnectionStatus,
        isEstablishingConnection: Bool,
        isNetworkUnavailable: Bool,
        hasConnectionTermination: Bool,
        requiresRePairing: Bool,
        isMissingTailcatEndpoint: Bool = false
    ) -> Bool {
        if hasNoConfiguredHost {
            return true
        }
        // 终态断线优先于预热窗口，避免无网或凭据失效时隐藏提醒点。
        if isNetworkUnavailable || hasConnectionTermination || requiresRePairing {
            return true
        }
        if isEstablishingConnection || connectionStatus == .testing {
            return false
        }
        if isMissingTailcatEndpoint {
            return true
        }
        if case .failed = connectionStatus {
            return true
        }
        return false
    }
}

/// 紧凑单画布底栏文案与控件显隐纯规则，便于单测直接覆盖所有状态组合。
enum CompactDockLayoutPolicy {
    /// 收起键盘后保留已有查询，直到用户清空搜索。
    static func showsDot(isSearchFocused: Bool, hasQuery: Bool) -> Bool {
        !isSearchFocused && !hasQuery
    }

    /// 全局唯一搜索：无论停在「全部」还是任意项目，搜索框统一展示「搜索会话」。
    static func searchPlaceholder(mode _: CompactCanvasMode) -> String {
        L10n.text("ui.search_session")
    }

    static func showsFilterMenu(
        mode: CompactCanvasMode,
        isSearchFocused: Bool,
        dotEnabled: Bool = false
    ) -> Bool {
        mode == .all && !isSearchFocused && !dotEnabled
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

/// 紧凑单画布底部三段浮栏：
/// - 未配对态：隐藏搜索与 `+`，仅左下保留带警告微点的 `👤` 玻璃圆钮；
/// - 已配对常态：左 `👤` 玻璃圆钮 + 中间优先进入 Dot，保留全局搜索（「全部」页长按放大镜筛选）+ 右品牌主色 `+` 圆钮；
/// - 搜索聚焦态：收起左右两钮、右侧露出「取消」，不弹多余作用域浮条，直接全局搜索会话。
///
/// 对 `sessionStore.sessionSearchQuery`、`bridge` 和 `@FocusState` 的读取全部收敛在本视图内部，
/// 避免搜索打字、键盘起落或筛选切换触发外层 `UnifiedWorkbenchShell.body` 重绘。
struct CompactBottomDockBar: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.themeInterfaceStyle) private var interfaceStyle
    @ScaledMetric(relativeTo: .subheadline) private var searchFieldTextSize: CGFloat = 15
    @ScaledMetric(relativeTo: .subheadline) private var searchFieldGlyphSize: CGFloat = 14
    @FocusState private var isSearchFieldFocused: Bool

    /// 显式模式仅用于单测直接构造；正式壳层传 `nil`，由 `@Observable` 的 `bridge.activeCanvasMode` 细粒度驱动。
    var mode: CompactCanvasMode? = nil
    let tokens: ThemeTokens
    let bridge: CompactSingleCanvasBridge
    var bottomSafeAreaInset: CGFloat = 0
    let onOpenMe: () -> Void
    let onOpenDevicesForReconnect: () -> Void
    let onCreateDraftSession: () -> Void

    private var effectiveMode: CompactCanvasMode {
        mode ?? bridge.activeCanvasMode
    }

    private var showsMeWarningDot: Bool {
        CompactDockMeAttentionPolicy.showsWarningDot(
            hasNoConfiguredHost: appStore.hasNoConfiguredHost,
            connectionStatus: appStore.connectionStatus,
            isEstablishingConnection: sessionStore.isEstablishingConnection,
            isNetworkUnavailable: sessionStore.isNetworkUnavailable,
            hasConnectionTermination: appStore.connectionTermination != nil
                || sessionStore.connectionTermination != nil,
            requiresRePairing: appStore.requiresRePairing,
            isMissingTailcatEndpoint: sessionStore.isMissingTailcatEndpoint
        )
    }

    private var dockAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.22)
    }

    var body: some View {
        dockRowContainer
            .padding(.horizontal, CompactBottomDockMetrics.horizontalPadding)
            .padding(.top, CompactBottomDockMetrics.topPadding)
            .padding(
                .bottom,
                CompactBottomDockMetrics.resolvedBottomPadding(
                    bottomSafeAreaInset: bottomSafeAreaInset,
                    isSearchFocused: bridge.isSearchFocused
                )
            )
            .animation(dockAnimation, value: bridge.isSearchFocused)
            .onChange(of: isSearchFieldFocused) { _, focused in
                if bridge.isSearchFocused != focused {
                    bridge.isSearchFocused = focused
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("compact.dock")
    }

    @ViewBuilder
    private var dockRowContainer: some View {
        if !reduceTransparency, colorSchemeContrast != .increased, interfaceStyle != .classic, #available(iOS 26.0, *) {
            // spacing: 0 让左下圆钮与搜索胶囊共享同一 Liquid Glass 采样通道，同时保持分离形态不粘连。
            GlassEffectContainer(spacing: 0) {
                dockRow
            }
        } else {
            dockRow
        }
    }

    @ViewBuilder
    private var dockRow: some View {
        if appStore.hasNoConfiguredHost {
            HStack(spacing: 0) {
                meButton
                Spacer(minLength: 0)
            }
        } else {
            HStack(alignment: .center, spacing: CompactBottomDockMetrics.interItemSpacing) {
                if !bridge.isSearchFocused {
                    meButton
                }

                if appStore.isConfigured && !appStore.requiresRePairing {
                    DotConversationLauncher { shortcut in
                        if let shortcut, CompactDockLayoutPolicy.showsDot(
                            isSearchFocused: bridge.isSearchFocused,
                            hasQuery: sessionStore.isSessionSearchActive
                        ) {
                            dotCapsule(shortcut)
                        } else {
                            searchCapsule(dotEnabled: shortcut != nil)
                        }
                    }
                    .id(appStore.activeHostScope)
                } else {
                    searchCapsule(dotEnabled: false)
                }

                if bridge.isSearchFocused {
                    cancelSearchButton
                } else {
                    newSessionButton
                }
            }
        }
    }

    @ViewBuilder
    private var meButton: some View {
        if !appStore.hasNoConfiguredHost, appStore.connectionProfiles.count > 1 {
            openMeButton
                .modifier(HostSwitchMenuModifier(
                    placement: .compactDock,
                    manageConnections: onOpenDevicesForReconnect
                ))
        } else {
            openMeButton
        }
    }

    private var openMeButton: some View {
        Button {
            dismissSearchKeyboard()
            onOpenMe()
        } label: {
            WorkbenchNavigationIcon.me.navigationImage()
                .resizable()
                .scaledToFit()
                .frame(
                    width: CompactBottomDockMetrics.meIconSize,
                    height: CompactBottomDockMetrics.meIconSize
                )
                .foregroundStyle(tokens.primaryText.opacity(0.88))
                .frame(
                    width: CompactBottomDockMetrics.controlSize,
                    height: CompactBottomDockMetrics.controlSize
                )
                .workbenchGlassSurface(shape: Circle(), tokens: tokens, interactive: true)
                .overlay(alignment: .topTrailing) {
                    if showsMeWarningDot {
                        Circle()
                            .fill(tokens.warning)
                            .frame(
                                width: CompactBottomDockMetrics.warningDotSize,
                                height: CompactBottomDockMetrics.warningDotSize
                            )
                            .overlay {
                                Circle()
                                    .stroke(tokens.workbenchCanvasBackground, lineWidth: 1.5)
                            }
                            .padding(.top, 5)
                            .padding(.trailing, 5)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .fixedSize()
        .accessibilityLabel(L10n.text("ui.me"))
        .accessibilityValue(
            showsMeWarningDot
                ? (appStore.hasNoConfiguredHost
                    ? L10n.text("ui.not_connected")
                    : L10n.text("ui.connection_interrupted"))
                : ""
        )
        .accessibilityIdentifier("compact.dock.me")
    }

    private func dotCapsule(_ shortcut: DotConversationShortcut) -> some View {
        HStack(spacing: 0) {
            Button(action: shortcut.open) {
                HStack(spacing: 8) {
                    DotMark(size: 24)
                        .foregroundStyle(tokens.accentText)
                    ViewThatFits(in: .horizontal) {
                        Text(L10n.text("ui.dot_chat")).fixedSize()
                        Text(L10n.text("ui.dot_title"))
                    }
                    .font(themeStore.uiFont(size: searchFieldTextSize, weight: .medium))
                    .lineLimit(1)
                    .foregroundStyle(tokens.primaryText)
                    if shortcut.hasNewReply {
                        Circle()
                            .fill(tokens.accentText)
                            .frame(width: 7, height: 7)
                    }
                }
                .padding(.leading, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: CompactBottomDockMetrics.controlSize)
                .contentShape(Rectangle())
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .accessibilityLabel(L10n.text("ui.dot_chat"))
            .accessibilityValue(shortcut.hasNewReply ? L10n.text("ui.dot_new_reply") : "")
            .accessibilityIdentifier("dot.open")

            Button {
                bridge.isSearchFocused = true
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(themeStore.uiFont(size: 16, weight: .medium))
                    .foregroundStyle(effectiveMode == .all && bridge.hasActiveAllSessionsFilters
                        ? tokens.accentText : tokens.conversationSecondaryText)
                    .frame(width: 44, height: CompactBottomDockMetrics.controlSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .contentShape(.contextMenuPreview, Circle())
            .contextMenu {
                if effectiveMode == .all { allSessionsFilterItems }
            }
            .accessibilityLabel(L10n.text("ui.search_session"))
            .accessibilityHint(effectiveMode == .all ? L10n.text("ui.dot_filter_hint") : "")
            .accessibilityIdentifier("compact.dock.openSearch")
        }
        .padding(.trailing, 4)
        .workbenchGlassSurface(shape: Capsule(), tokens: tokens, interactive: true)
    }

    private func searchCapsule(dotEnabled: Bool) -> some View {
        let currentMode = effectiveMode
        let placeholder = CompactDockLayoutPolicy.searchPlaceholder(mode: currentMode)
        let showsFilter = CompactDockLayoutPolicy.showsFilterMenu(
            mode: currentMode,
            isSearchFocused: bridge.isSearchFocused,
            dotEnabled: dotEnabled
        )

        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(themeStore.uiFont(size: searchFieldGlyphSize, weight: .medium))
                .foregroundStyle(tokens.conversationSecondaryText)
                .accessibilityHidden(true)

            TextField(
                placeholder,
                text: $sessionStore.sessionSearchQuery,
                prompt: Text(placeholder).foregroundColor(tokens.secondaryText)
            )
            .font(themeStore.uiFont(size: searchFieldTextSize))
            .foregroundStyle(tokens.primaryText)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)
            .focused($isSearchFieldFocused)
            // 放大镜切换时输入框才加入视图层级。等挂载完成再请求焦点，避免首次点击只展开底栏。
            .task(id: bridge.isSearchFocused) {
                if bridge.isSearchFocused { await Task.yield() }
                guard !Task.isCancelled else { return }
                if isSearchFieldFocused != bridge.isSearchFocused {
                    isSearchFieldFocused = bridge.isSearchFocused
                }
            }
            .onSubmit { dismissSearchKeyboard() }
            .lineLimit(1)
            .accessibilityIdentifier("compact.dock.search")

            HStack(spacing: 0) {
                if sessionStore.isSessionSearchActive {
                    Button {
                        sessionStore.sessionSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(themeStore.uiFont(size: searchFieldGlyphSize, weight: .semibold))
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: 40, height: CompactBottomDockMetrics.controlSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(tokens.conversationSecondaryText)
                    .accessibilityLabel(L10n.text("ui.clear_search"))
                    .accessibilityIdentifier("compact.dock.searchClear")
                }

                if showsFilter {
                    allSessionsFilterMenu
                }
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, (showsFilter || sessionStore.isSessionSearchActive) ? 4 : 14)
        .frame(height: CompactBottomDockMetrics.controlSize)
        .frame(maxWidth: .infinity)
        .workbenchGlassSurface(shape: Capsule(), tokens: tokens, interactive: true)
        .contentShape(Capsule())
    }

    @ViewBuilder
    private var allSessionsFilterItems: some View {
        Button {
            guard !appStore.hasNoConfiguredHost else { return }
            bridge.refreshRequestToken = UUID()
        } label: {
            Label(L10n.text("ui.refresh_session_library"), systemImage: "arrow.clockwise")
        }

        Section(L10n.text("ui.workspace")) {
            Button {
                bridge.workspaceFilterID = "all"
            } label: {
                Label(
                    L10n.text("ui.all_workspaces"),
                    systemImage: bridge.workspaceFilterID == "all" ? "checkmark" : "folder"
                )
            }
            ForEach(sessionStore.sidebarProjects) { project in
                Button {
                    bridge.workspaceFilterID = project.id
                } label: {
                    Label(
                        project.name,
                        systemImage: bridge.workspaceFilterID == project.id ? "checkmark" : "folder"
                    )
                }
            }
        }

        Section(L10n.text("ui.status")) {
            ForEach(SessionLibraryStatusFilter.allCases) { filter in
                Button {
                    bridge.statusFilterRawValue = filter.rawValue
                } label: {
                    Label(
                        filter.title,
                        systemImage: bridge.statusFilterRawValue == filter.rawValue
                            ? "checkmark"
                            : "line.3.horizontal.decrease.circle"
                    )
                }
            }
        }
    }

    private var allSessionsFilterMenu: some View {
        let hasActiveFilters = bridge.hasActiveAllSessionsFilters

        return Menu {
            allSessionsFilterItems
        } label: {
            Image(systemName: hasActiveFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                .font(themeStore.uiFont(size: 16, weight: .medium))
                .foregroundStyle(hasActiveFilters ? tokens.accentText : tokens.conversationSecondaryText)
                .frame(width: 40, height: CompactBottomDockMetrics.controlSize)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.text("ui.filter_sessions"))
        .accessibilityIdentifier("compact.dock.filter")
    }

    private var cancelSearchButton: some View {
        Button {
            sessionStore.sessionSearchQuery = ""
            dismissSearchKeyboard()
        } label: {
            Text(L10n.text("ui.cancel"))
                .font(themeStore.uiFont(.subheadline, weight: .medium))
                .foregroundStyle(tokens.primaryText)
                .lineLimit(1)
                .padding(.horizontal, 14)
                .frame(height: CompactBottomDockMetrics.controlSize)
                .workbenchGlassSurface(shape: Capsule(), tokens: tokens, interactive: true)
                .contentShape(Capsule())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .fixedSize()
        .accessibilityIdentifier("compact.dock.searchCancel")
    }

    private var newSessionButton: some View {
        let isDisconnected = sessionStore.isHostDisconnectedForSending

        return Button {
            dismissSearchKeyboard()
            if isDisconnected {
                onOpenDevicesForReconnect()
            } else {
                onCreateDraftSession()
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: CompactBottomDockMetrics.plusIconSize, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(
                    isDisconnected
                        ? tokens.secondaryText
                        : tokens.primaryActionForeground
                )
                .frame(
                    width: CompactBottomDockMetrics.controlSize,
                    height: CompactBottomDockMetrics.controlSize
                )
                .background {
                    if isDisconnected {
                        Circle()
                            .fill(tokens.tertiaryText.opacity(colorSchemeContrast == .increased ? 0.34 : 0.22))
                    } else {
                        Circle()
                            .fill(tokens.primaryAction)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .shadow(
            color: isDisconnected ? .clear : tokens.primaryActionShadow,
            radius: 10,
            y: 4
        )
        .fixedSize()
        .accessibilityLabel(L10n.text("ui.new_session_3da224c4"))
        .accessibilityValue(isDisconnected ? L10n.text("ui.connection_interrupted") : "")
        .accessibilityIdentifier("compact.dock.newSession")
    }

    private func dismissSearchKeyboard() {
        isSearchFieldFocused = false
        bridge.isSearchFocused = false
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}
