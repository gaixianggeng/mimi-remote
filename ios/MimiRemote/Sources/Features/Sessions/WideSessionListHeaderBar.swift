import SwiftUI

/// 宽屏 iPad 统一会话列表顶部栏配置：由 `UnifiedWorkbenchShell` 注入当前工作区上下文与助手筛选范围。
/// 使用引用类型避免撑大 `SessionListView` 值结构触及 `WorkbenchShellMetadataBudgetTests` 1024B 栈预算。
final class WideSessionListContext {
    let selectedWorkspaceID: String
    let selectedProject: AgentProject?
    let projectIcon: WorkspaceProjectIconContent?
    let browseScope: Binding<WorkspaceSessionBrowseScope>
    let enabledRuntimes: [WorkspaceSessionRuntimeChoice]
    let onOpenGitChanges: ((AgentProject) -> Void)?
    let onCustomizeWorkspaceIcon: ((AgentProject) -> Void)?
    let onRemoveWorkspace: ((AgentProject) -> Void)?
    let onSelectWorkspace: (String) -> Void

    init(
        selectedWorkspaceID: String,
        selectedProject: AgentProject?,
        projectIcon: WorkspaceProjectIconContent?,
        browseScope: Binding<WorkspaceSessionBrowseScope>,
        enabledRuntimes: [WorkspaceSessionRuntimeChoice],
        onOpenGitChanges: ((AgentProject) -> Void)?,
        onCustomizeWorkspaceIcon: ((AgentProject) -> Void)?,
        onRemoveWorkspace: ((AgentProject) -> Void)?,
        onSelectWorkspace: @escaping (String) -> Void
    ) {
        self.selectedWorkspaceID = selectedWorkspaceID
        self.selectedProject = selectedProject
        self.projectIcon = projectIcon
        self.browseScope = browseScope
        self.enabledRuntimes = enabledRuntimes
        self.onOpenGitChanges = onOpenGitChanges
        self.onCustomizeWorkspaceIcon = onCustomizeWorkspaceIcon
        self.onRemoveWorkspace = onRemoveWorkspace
        self.onSelectWorkspace = onSelectWorkspace
    }

    var isAllWorkspaces: Bool {
        selectedWorkspaceID == "all" || selectedProject == nil
    }

    /// 工作区目录页与展示投影共用相同的助手集合。全库的历史浏览不受工作区偏好限制。
    var directoryRuntimes: [WorkspaceSessionRuntimeChoice]? {
        guard !isAllWorkspaces else { return nil }
        if let choice = browseScope.wrappedValue.singleRuntimeChoice {
            return enabledRuntimes.contains(choice) ? [choice] : []
        }
        return enabledRuntimes
    }

    func directoryKey(hostScope: HostScope) -> WorkspaceMergedPresentationKey? {
        guard let selectedProject, selectedProject.id == selectedWorkspaceID,
              let directoryRuntimes, !directoryRuntimes.isEmpty else { return nil }
        return WorkspaceMergedPresentationKey(
            hostScope: hostScope,
            workspaceID: selectedWorkspaceID,
            workspacePath: selectedProject.path,
            enabledRuntimes: directoryRuntimes
        )
    }

    var scopeTitle: String {
        selectedProject?.name ?? L10n.text("ui.workspace_runtime_all")
    }
}

extension WorkspaceSessionRuntimeChoice {
    /// 宽屏顶栏分段胶囊用的精简短名，保证 3–4 个助手在 iPad 横屏顶栏一行舒适排下。
    var compactFilterTitle: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .agy: "Agy"
        case .deepseek: "DeepSeek"
        }
    }

    /// 语义微点色，与深浅色主题的几何线框和运行时品牌调性保持克制呼应。
    func filterAccentColor(colorScheme: ColorScheme) -> Color {
        let isDark = colorScheme == .dark
        switch self {
        case .codex:
            return isDark ? Color(red: 0.66, green: 0.74, blue: 1.0) : Color(red: 0.24, green: 0.44, blue: 0.86)
        case .claude:
            return isDark ? Color(red: 0.89, green: 0.65, blue: 0.44) : Color(red: 0.74, green: 0.42, blue: 0.16)
        case .agy:
            return isDark ? Color(red: 0.94, green: 0.54, blue: 0.42) : Color(red: 0.82, green: 0.34, blue: 0.24)
        case .deepseek:
            return isDark ? Color(red: 0.46, green: 0.76, blue: 0.96) : Color(red: 0.14, green: 0.48, blue: 0.78)
        }
    }

    func matches(_ session: AgentSession) -> Bool {
        guard let presentation = SessionRuntimePresentation.listPresentation(for: session) else {
            return false
        }
        switch (self, presentation.kind) {
        case (.codex, .codex), (.claude, .claude), (.agy, .antigravity), (.deepseek, .deepSeek):
            return true
        default:
            return false
        }
    }
}

/// 宽屏自适应助手筛选控件：
/// 1. 仅启用 1 个助手时自动隐身，不占顶栏空间；
/// 2. 水平空间充足时直出自然宽度的一体式 Liquid Glass 分段胶囊，一次点击切换；
/// 3. 启用多个助手或空间较紧（如 iPad mini 横屏）时保留分段胶囊并支持内部左右滑动，同时自动滚动选中项入视野；
/// 4. 极窄分屏下（不足最小滑动宽度）经 `ViewThatFits(in: .horizontal)` 无抖动退回紧凑下拉胶囊。
struct AdaptiveRuntimeFilterControl: View {
    static let minimumScrollableWidth: CGFloat = 132

    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Binding var browseScope: WorkspaceSessionBrowseScope
    let enabledRuntimes: [WorkspaceSessionRuntimeChoice]
    let tokens: ThemeTokens

    private var selectedSegmentID: String {
        browseScope.singleRuntimeChoice?.rawValue ?? "all"
    }

    var body: some View {
        if enabledRuntimes.count > 1 {
            ViewThatFits(in: .horizontal) {
                segmentedControl
                scrollableSegmentedControl
                compactDropdownMenu
            }
            .accessibilityElement(children: .contain)
        }
    }

    private var segmentButtonsRow: some View {
        HStack(spacing: 2) {
            segmentButton(
                title: L10n.text("ui.workspace_runtime_all"),
                accentDot: nil,
                isSelected: browseScope.isAll,
                identifier: "sessions.runtimeFilter.all"
            ) {
                setScope(.all)
            }
            .id("all")

            ForEach(enabledRuntimes) { choice in
                segmentButton(
                    title: choice.compactFilterTitle,
                    accentDot: choice.filterAccentColor(colorScheme: colorScheme),
                    isSelected: browseScope == .single(choice),
                    identifier: "sessions.runtimeFilter.\(choice.rawValue)"
                ) {
                    setScope(.single(choice))
                }
                .id(choice.rawValue)
            }
        }
    }

    private var segmentedControl: some View {
        segmentButtonsRow
            .padding(3)
            .background(capsuleBackground)
            .overlay(capsuleBorder)
            .fixedSize(horizontal: true, vertical: false)
    }

    private var scrollableSegmentedControl: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                segmentButtonsRow
                    .padding(3)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: 0.03),
                        .init(color: .black, location: 0.92),
                        .init(color: .clear, location: 1.0),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .onAppear {
                if !browseScope.isAll {
                    proxy.scrollTo(selectedSegmentID, anchor: .center)
                }
            }
            .onChange(of: selectedSegmentID) { _, newID in
                if reduceMotion {
                    proxy.scrollTo(newID, anchor: .center)
                } else {
                    withAnimation(.snappy(duration: 0.22, extraBounce: 0.02)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
        .frame(height: 34)
        .background(capsuleBackground)
        .clipShape(Capsule(style: .continuous))
        .overlay(capsuleBorder)
        .frame(minWidth: Self.minimumScrollableWidth, idealWidth: Self.minimumScrollableWidth, maxWidth: .infinity)
        .accessibilityIdentifier("sessions.runtimeFilter.scrollable")
    }

    private var capsuleBackground: some View {
        Capsule(style: .continuous)
            .fill(tokens.elevatedSurface.opacity(colorScheme == .dark ? 0.65 : 0.85))
    }

    private var capsuleBorder: some View {
        Capsule(style: .continuous)
            .stroke(tokens.border.opacity(colorScheme == .dark ? 0.85 : 0.75), lineWidth: 1)
    }

    private func segmentButton(
        title: String,
        accentDot: Color?,
        isSelected: Bool,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let accentDot {
                    Circle()
                        .fill(accentDot)
                        .frame(width: 6, height: 6)
                        .opacity(isSelected ? 1 : 0.8)
                }
                Text(title)
                    .font(themeStore.uiFont(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? tokens.primaryText : tokens.secondaryText)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(tokens.selectionFill)
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(tokens.primaryText.opacity(colorScheme == .dark ? 0.14 : 0.10), lineWidth: 1)
                        )
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    private var compactDropdownMenu: some View {
        let isFiltered = !browseScope.isAll
        let title = browseScope.singleRuntimeChoice?.compactFilterTitle
            ?? L10n.text("ui.workspace_runtime_all")
        return Menu {
            Button {
                setScope(.all)
            } label: {
                Label(
                    L10n.text("ui.workspace_runtime_all"),
                    systemImage: browseScope.isAll ? "checkmark" : "square.grid.2x2"
                )
            }
            ForEach(enabledRuntimes) { choice in
                Button {
                    setScope(.single(choice))
                } label: {
                    Label(
                        choice.compactFilterTitle,
                        systemImage: browseScope == .single(choice) ? "checkmark" : choice.actionSystemImage
                    )
                }
            }
        } label: {
            HStack(spacing: 5) {
                if let activeChoice = browseScope.singleRuntimeChoice {
                    Circle()
                        .fill(activeChoice.filterAccentColor(colorScheme: colorScheme))
                        .frame(width: 6, height: 6)
                } else {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tokens.secondaryText)
                }
                Text(title)
                    .font(themeStore.uiFont(size: 13, weight: isFiltered ? .semibold : .medium))
                    .foregroundStyle(isFiltered ? tokens.primaryText : tokens.secondaryText)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tokens.tertiaryText)
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(
                Capsule(style: .continuous)
                    .fill(isFiltered ? tokens.selectionFill : tokens.elevatedSurface.opacity(0.75))
            )
            .overlay(
                Capsule(style: .continuous)
                    .stroke(
                        isFiltered ? tokens.primaryText.opacity(0.18) : tokens.border.opacity(0.85),
                        lineWidth: 1
                    )
            )
            .contentShape(Capsule())
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityIdentifier("sessions.runtimeFilter.dropdown")
    }

    private func setScope(_ scope: WorkspaceSessionBrowseScope) {
        guard browseScope != scope else { return }
        if reduceMotion {
            browseScope = scope
        } else {
            withAnimation(.snappy(duration: 0.22, extraBounce: 0.04)) {
                browseScope = scope
            }
        }
    }
}

/// 宽屏 iPad 统一顶栏：工作区、助手筛选、搜索、新建和更多菜单。
struct WideSessionListHeaderBar<MoreMenu: View>: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let context: WideSessionListContext
    let visibleCount: Int
    @Binding var searchQuery: String
    let tokens: ThemeTokens
    let newSessionPresentationNamespace: Namespace.ID?
    let onClearSearch: () -> Void
    let onSubmitSearch: () -> Void
    let onNewSession: (NewSessionPresentationSource?) -> Void
    @ViewBuilder let moreMenu: () -> MoreMenu

    var body: some View {
        HStack(spacing: 10) {
            scopeTitleGroup
                .layoutPriority(2)

            AdaptiveRuntimeFilterControl(
                browseScope: context.browseScope,
                enabledRuntimes: context.enabledRuntimes,
                tokens: tokens
            )
            .layoutPriority(1)

            Spacer(minLength: 6)

            searchField
                .frame(minWidth: 128, idealWidth: 156, maxWidth: 184)
                .layoutPriority(1.5)

            newSessionButton
                .layoutPriority(2)

            moreMenu()
                .layoutPriority(2)
        }
        .padding(.horizontal, WorkbenchPageLayout.regularPadding)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(tokens.border.opacity(0.55))
                .frame(height: 1)
                .padding(.horizontal, WorkbenchPageLayout.regularPadding)
        }
    }

    private var scopeTitleGroup: some View {
        HStack(spacing: 8) {
            if let projectIcon = context.projectIcon, !context.isAllWorkspaces {
                WorkspaceProjectIconTile(content: projectIcon, size: 28, tokens: tokens)
            }

            Text(context.scopeTitle)
                .font(themeStore.uiFont(size: 21, weight: .semibold))
                .foregroundStyle(tokens.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)

            if visibleCount > 0 && !dynamicTypeSize.isAccessibilitySize {
                Text("\(visibleCount)")
                    .font(themeStore.uiFont(size: 12, weight: .medium))
                    .foregroundStyle(tokens.tertiaryText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(tokens.elevatedSurface.opacity(0.75))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(tokens.border.opacity(0.7), lineWidth: 1)
                    )
                    .fixedSize()
            }
        }
    }

    static func searchPlaceholder(isAllWorkspaces: Bool, scopeTitle: String) -> String {
        isAllWorkspaces
            ? L10n.text("ui.search_session")
            : L10n.format("ui.search_query", scopeTitle)
    }

    private var searchField: some View {
        let placeholder = Self.searchPlaceholder(
            isAllWorkspaces: context.isAllWorkspaces,
            scopeTitle: context.scopeTitle
        )
        return HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(tokens.tertiaryText)
                .accessibilityHidden(true)

            TextField(
                placeholder,
                text: $searchQuery,
                prompt: Text(placeholder).foregroundColor(tokens.tertiaryText)
            )
            .font(themeStore.uiFont(size: 13.5))
            .foregroundStyle(tokens.primaryText)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)
            .onSubmit(onSubmitSearch)
            .accessibilityIdentifier("sessions.search")

            if !searchQuery.isEmpty {
                Button(action: onClearSearch) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(tokens.tertiaryText)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("ui.clear_search"))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(
            Capsule(style: .continuous)
                .fill(tokens.elevatedSurface.opacity(colorScheme == .dark ? 0.65 : 0.85))
        )
        .overlay(
            Capsule(style: .continuous)
                .stroke(tokens.border.opacity(0.85), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var newSessionButton: some View {
        if let newSessionPresentationNamespace, #available(iOS 26.0, *) {
            newSessionButton(source: .sessionsToolbar(hasNamespace: true))
                .matchedTransitionSource(
                    id: NewSessionPresentationSource.sessionsToolbarNewSession.transitionSourceID,
                    in: newSessionPresentationNamespace
                )
        } else {
            newSessionButton(source: .sessionsToolbar(hasNamespace: false))
        }
    }

    private func newSessionButton(source: NewSessionPresentationSource?) -> some View {
        Button {
            onNewSession(source)
        } label: {
            WorkbenchChromeIcon(systemName: "plus")
                .foregroundStyle(tokens.primaryText)
                .workbenchChromeCircle(tokens: tokens)
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .fixedSize()
        .accessibilityLabel(L10n.text("ui.new_session_3da224c4"))
        .accessibilityIdentifier("sessions.newSession")
    }
}

/// 搜索使用独立的远端搜索游标。仅浏览目录时显示工作区翻页入口，即使当前状态筛选下没有命中也允许继续。
struct WideWorkspacePageFooter: View {
    @EnvironmentObject private var sessionStore: SessionStore
    let pages: WideWorkspaceSessionPages
    let key: WorkspaceMergedPresentationKey
    let hasAgyNotice: Bool

    var body: some View {
        let status = pages.status(for: key)
        if status.isBusy {
            ProgressView()
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("workspace.sessions.loading")
        } else {
            if let message = pages.failure(for: key, in: sessionStore, excludingAgy: hasAgyNotice) {
                VStack(spacing: 8) {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button(L10n.text("ui.reload")) {
                        Task { await pages.reload(key, in: sessionStore) }
                    }
                    .buttonStyle(.borderless)
                }
                .frame(maxWidth: .infinity)
            }
            if status.hasMore {
                Button(L10n.text("ui.show_more")) {
                    Task { await pages.loadMore(key, in: sessionStore) }
                }
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("workspace.sessions.loadMore")
            }
        }
    }
}

extension WideSessionListContext {
    /// 区分助手不可用和目录筛选没有命中。断网、认证失效等整机故障仍由原有连接入口处理。
    @MainActor
    func agyListNotice(
        store: SessionStore,
        pages: WideWorkspaceSessionPages,
        directory: WorkspaceMergedPresentationKey?
    ) -> WorkspaceRuntimeListNotice? {
        let scope = browseScope.wrappedValue
        let app = store.appStore
        guard scope.isAll || scope == .single(.agy), enabledRuntimes.contains(.agy),
              app.connectionStatus.isConnected, !app.hasNoConfiguredHost, !app.requiresRePairing,
              app.connectionTermination == nil, store.connectionTermination == nil,
              store.canCheckRuntimeAvailability, !store.isNetworkUnavailable,
              !store.isSessionSearchActive else { return nil }
        let diagnostic = store.runtimeChannelDiagnosticsByProvider["agy"]
        // “全部”只报告确实尝试启动过的通道，避免未启用的助手长期占据列表。
        if scope.isAll, app.currentAgyListError == nil { return nil }
        var message = app.currentAgyListError
        if message == nil, let directory, directory.enabledRuntimes == [.agy] {
            message = pages.failure(for: directory, in: store)
        }
        return WorkspaceRuntimeListNotice.resolve(
            scope: .single(.agy), state: message.map(WorkspaceSessionLoadState.failed) ?? .idle,
            diagnostic: diagnostic
        )
    }

    @MainActor
    func retryAgyList(
        store: SessionStore,
        pages: WideWorkspaceSessionPages,
        directory: WorkspaceMergedPresentationKey?
    ) async {
        let selection = browseScope.wrappedValue
        let scope = ConnectionProbeScope(store.appStore)
        guard selection == .all || selection == .single(.agy),
              agyListNotice(store: store, pages: pages, directory: directory) != nil,
              pages.activeKey == directory else { return }
        if let directory {
            // 保留同一目录中其他助手的首屏和游标，避免全库刷新使整个目录失效。
            await pages.retry(.agy, for: directory, in: store)
            return
        }
        guard await store.retryRuntimeAvailability("agy"), scope.canVerify(store.appStore),
              selection == browseScope.wrappedValue, pages.activeKey == directory,
              !store.isSessionSearchActive, !store.isNetworkUnavailable else { return }
        await store.refreshSessionLibraryIndex(authoritative: true, onlyRuntime: "agy")
    }
}

struct WideAgyListNoticeRow: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var retrying = false

    let notice: WorkspaceRuntimeListNotice
    let context: WideSessionListContext
    let pages: WideWorkspaceSessionPages
    let directory: WorkspaceMergedPresentationKey?
    let hasContent: Bool

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        if hasContent {
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
            layout {
                explanation(tokens: tokens)
                    .frame(maxWidth: .infinity, alignment: .leading)
                retryButton
                    .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tokens.warning.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("sessions.agy.notice")
        } else {
            ContentUnavailableView {
                Label(notice.title, systemImage: "exclamationmark.triangle")
            } description: {
                Text(notice.message)
            } actions: {
                retryButton
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("sessions.agy.failure")
        }
    }

    private func explanation(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(notice.title, systemImage: "exclamationmark.triangle")
                .font(themeStore.uiFont(.footnote, weight: .semibold))
                .foregroundStyle(tokens.primaryText)
            Text(notice.message)
                .font(themeStore.uiFont(.footnote))
                .foregroundStyle(tokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var retryButton: some View {
        Button {
            guard !retrying else { return }
            retrying = true
            Task { @MainActor in
                defer { retrying = false }
                await context.retryAgyList(store: sessionStore, pages: pages, directory: directory)
            }
        } label: {
            HStack(spacing: 6) {
                if retrying { ProgressView().controlSize(.small) }
                Text(L10n.text("ui.workspace_agy_retry"))
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(retrying || directory.map { pages.status(for: $0).isBusy } == true)
        .accessibilityIdentifier("sessions.agy.retry")
    }
}
