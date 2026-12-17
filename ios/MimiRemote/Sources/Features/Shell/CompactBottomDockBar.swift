import SwiftUI
import UIKit

/// 紧凑单画布底部三段浮栏（`👤` / 搜索胶囊 / `+`）的视觉与触控度量。
enum CompactBottomDockMetrics {
    static let controlSize: CGFloat = 48
    static let horizontalPadding: CGFloat = PhoneSessionFloatingCapsuleMetrics.horizontalScreenMargin
    static let interItemSpacing: CGFloat = 10
    static let topPadding: CGFloat = 8
    static let bottomPadding: CGFloat = 8
    static let meIconSize: CGFloat = 20
    static let plusIconSize: CGFloat = 22
    static let warningDotSize: CGFloat = 8
    static let scopePillHeight: CGFloat = 32
    static let scopePillBottomSpacing: CGFloat = 6
    static let dockClearanceExtra: CGFloat = 72

    /// 供 `workbenchBottomChromeClearance` 环境值使用，确保列表末行能完整滚到三段浮栏上方。
    static func bottomChromeClearance(bottomSafeAreaInset: CGFloat) -> CGFloat {
        max(bottomSafeAreaInset, 16) + dockClearanceExtra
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
        requiresRePairing: Bool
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
        if case .failed = connectionStatus {
            return true
        }
        return false
    }
}

/// 紧凑单画布底栏文案与控件显隐纯规则，便于单测直接覆盖所有状态组合。
enum CompactDockLayoutPolicy {
    static func searchPlaceholder(
        mode: CompactCanvasMode,
        currentProjectName: String?
    ) -> String {
        if mode == .workspace,
           let trimmed = currentProjectName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !trimmed.isEmpty {
            return L10n.format("ui.search_workspace_placeholder", trimmed)
        }
        return L10n.text("ui.search_session")
    }

    static func showsFilterMenu(
        mode: CompactCanvasMode,
        isSearchFocused: Bool
    ) -> Bool {
        mode == .all && !isSearchFocused
    }

    static func showsWorkspaceScopeToggle(
        mode: CompactCanvasMode,
        isSearchFocused: Bool,
        isSearchActive: Bool,
        currentProjectName: String?
    ) -> Bool {
        guard mode == .workspace,
              isSearchFocused || isSearchActive,
              let trimmed = currentProjectName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return false
        }
        return true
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

/// 紧凑单画布底部三段浮栏（方案 B）：
/// - 未配对态：隐藏搜索与 `+`，仅左下保留带警告微点的 `👤` 玻璃圆钮；
/// - 已配对常态：左 `👤` 玻璃圆钮 + 中弹性搜索玻璃胶囊（`.all` 内嵌筛选菜单）+ 右品牌主色 `+` 圆钮；
/// - 搜索聚焦态：收起左右两钮、右侧露出「取消」，单项目态在上方露出轻量作用域切换胶囊（`仅 <项目>` ↔ `全部项目`）。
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

    let mode: CompactCanvasMode
    let tokens: ThemeTokens
    let bridge: CompactSingleCanvasBridge
    let fallbackWorkspaceID: () -> String?
    let onOpenMe: () -> Void
    let onOpenDevicesForReconnect: () -> Void
    let onCreateDraftSession: () -> Void

    private var showsMeWarningDot: Bool {
        CompactDockMeAttentionPolicy.showsWarningDot(
            hasNoConfiguredHost: appStore.hasNoConfiguredHost,
            connectionStatus: appStore.connectionStatus,
            isEstablishingConnection: sessionStore.isEstablishingConnection,
            isNetworkUnavailable: sessionStore.isNetworkUnavailable,
            hasConnectionTermination: appStore.connectionTermination != nil
                || sessionStore.connectionTermination != nil,
            requiresRePairing: appStore.requiresRePairing
        )
    }

    private var resolvedCurrentProjectName: String? {
        guard mode == .workspace, !appStore.hasNoConfiguredHost else { return nil }
        let candidateID = WorkspaceBrowseSelectionState.resolvedWorkspaceID(
            current: bridge.activeWorkspaceID,
            retainedCurrent: nil,
            remembered: fallbackWorkspaceID(),
            activeProjectID: sessionStore.selectedProjectID,
            projectIDs: sessionStore.sidebarProjects.map(\.id)
        )
        guard let candidateID else { return nil }
        let name = (sessionStore.sidebarProjectsByID[candidateID]?.name
            ?? sessionStore.projectsByID[candidateID]?.name)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (name?.isEmpty == false) ? name : nil
    }

    private var dockAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.22)
    }

    var body: some View {
        VStack(spacing: CompactBottomDockMetrics.scopePillBottomSpacing) {
            if !appStore.hasNoConfiguredHost,
               CompactDockLayoutPolicy.showsWorkspaceScopeToggle(
                   mode: mode,
                   isSearchFocused: bridge.isSearchFocused,
                   isSearchActive: sessionStore.isSessionSearchActive,
                   currentProjectName: resolvedCurrentProjectName
               ),
               let projectName = resolvedCurrentProjectName {
                workspaceSearchScopeToggle(projectName: projectName)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            dockRowContainer
        }
        .padding(.horizontal, CompactBottomDockMetrics.horizontalPadding)
        .padding(.top, CompactBottomDockMetrics.topPadding)
        .padding(.bottom, CompactBottomDockMetrics.bottomPadding)
        .animation(dockAnimation, value: bridge.isSearchFocused)
        .onChange(of: isSearchFieldFocused) { _, focused in
            if bridge.isSearchFocused != focused {
                bridge.isSearchFocused = focused
            }
        }
        .onChange(of: bridge.isSearchFocused) { _, focused in
            if isSearchFieldFocused != focused {
                isSearchFieldFocused = focused
            }
        }
        .onChange(of: mode) { _, nextMode in
            if nextMode == .all, bridge.searchScope != .currentWorkspace {
                bridge.searchScope = .currentWorkspace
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

                searchCapsule

                if bridge.isSearchFocused {
                    cancelSearchButton
                } else {
                    newSessionButton
                }
            }
        }
    }

    private var meButton: some View {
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

    private var searchCapsule: some View {
        let placeholder = CompactDockLayoutPolicy.searchPlaceholder(
            mode: mode,
            currentProjectName: resolvedCurrentProjectName
        )
        let showsFilter = CompactDockLayoutPolicy.showsFilterMenu(
            mode: mode,
            isSearchFocused: bridge.isSearchFocused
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

    private var allSessionsFilterMenu: some View {
        let hasActiveFilters = bridge.hasActiveAllSessionsFilters

        return Menu {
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
            bridge.searchScope = .currentWorkspace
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

    private func workspaceSearchScopeToggle(projectName: String) -> some View {
        HStack(spacing: 2) {
            scopeSegmentButton(
                title: L10n.format("ui.search_scope_current_project", projectName),
                isSelected: bridge.searchScope == .currentWorkspace,
                identifier: "compact.dock.scope.current"
            ) {
                bridge.searchScope = .currentWorkspace
            }

            scopeSegmentButton(
                title: L10n.text("ui.search_scope_all_projects"),
                isSelected: bridge.searchScope == .allWorkspaces,
                identifier: "compact.dock.scope.all"
            ) {
                bridge.searchScope = .allWorkspaces
            }
        }
        .padding(3)
        .workbenchGlassSurface(shape: Capsule(), tokens: tokens, interactive: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compact.dock.scope")
    }

    private func scopeSegmentButton(
        title: String,
        isSelected: Bool,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(themeStore.uiFont(.footnote, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? tokens.primaryText : tokens.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 12)
                .frame(height: CompactBottomDockMetrics.scopePillHeight)
                .background {
                    if isSelected {
                        Capsule()
                            .fill(
                                WorkbenchChromeMaterial<Capsule>.selectionTint(
                                    tokens: tokens,
                                    reduceTransparency: reduceTransparency
                                )
                            )
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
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
