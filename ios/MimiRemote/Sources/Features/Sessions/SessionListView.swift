import SwiftUI

enum SessionLibraryStatusFilter: String, CaseIterable, Identifiable {
    case all
    case active
    case needsAttention
    case history

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return L10n.text("ui.all_status")
        case .active: return L10n.text("ui.running")
        case .needsAttention: return L10n.text("ui.need_to_be_processed")
        case .history: return L10n.text("ui.history")
        }
    }

    func includes(_ session: AgentSession, now: Date = Date(), members: MemberActivityGroups = .init()) -> Bool {
        switch self {
        case .all:
            return true
        case .active:
            return session.isRunning || session.activityState.isRunning || members[session] != nil
        case .needsAttention:
            // 失败是否算「待你处理」与侧栏、工作区页同一判定（12 小时窗口，#546）。
            return session.status == SessionStatus.waitingForApproval.rawValue ||
                session.status == SessionStatus.waitingForInput.rawValue ||
                session.pendingApproval != nil ||
                session.pendingUserInput != nil ||
                SessionAttentionPolicy.needsAttention(session, now: now, members: members)
        case .history:
            return !session.isRunning && !session.activityState.isRunning && members[session] == nil
        }
    }
}

/// 会话生命周期是列表的第一层信息。保持输入顺序，按「待你处理 → 进行中 → 已置顶 → 历史」分层并保证每条会话只出现一次。
struct SessionListPartition: Equatable {
    let attention: [AgentSession]
    let active: [AgentSession]
    let pinned: [AgentSession]
    let history: [AgentSession]

    init(
        attention: [AgentSession] = [],
        active: [AgentSession],
        pinned: [AgentSession] = [],
        history: [AgentSession]
    ) {
        // 按分区优先级去重，确保同一会话不会被重复渲染到两个分区。
        var seenKeys: Set<String> = []
        func unique(_ sessions: [AgentSession]) -> [AgentSession] {
            sessions.filter { seenKeys.insert(SessionHierarchy.compositeKey($0)).inserted }
        }
        self.attention = unique(attention)
        self.active = unique(active)
        self.pinned = unique(pinned)
        self.history = unique(history)
    }

    init(
        sessions: [AgentSession],
        pinnedIDs: Set<SessionID> = [],
        now: Date = Date(),
        members: MemberActivityGroups = .init()
    ) {
        var attentionList: [AgentSession] = []
        var activeList: [AgentSession] = []
        var pinnedList: [AgentSession] = []
        var historyList: [AgentSession] = []
        var seenKeys: Set<String> = []

        for session in sessions where seenKeys.insert(SessionHierarchy.compositeKey(session)).inserted {
            if SessionAttentionPolicy.needsAttention(session, now: now, members: members) {
                attentionList.append(session)
            } else {
                let state = session.activityState
                if state.isRunning
                    || state == .draft
                    || members[session] == .working {
                    activeList.append(session)
                } else if pinnedIDs.contains(session.id) {
                    pinnedList.append(session)
                } else {
                    historyList.append(session)
                }
            }
        }

        attention = attentionList
        active = activeList
        pinned = pinnedList
        history = historyList
    }
}

/// 会话页空态必须依赖“已打开工作区”与连接状态，不能用会话数量反推目录是否存在。
/// 这里集中定义优先级，避免加载或错误被首次使用引导覆盖。
enum SessionListPresentationState: Equatable {
    /// 本地无已配对电脑且不存在待恢复凭据路径时的显式空态，优先级高于加载/连接/错误态。
    case noHostConfigured
    case content
    case loading
    /// 首次连接这台电脑的预热窗口。与 `.loading` 分开：它要压过错误态，并且展示的是
    /// 连接过渡而不是"正在加载会话"。
    case connecting
    case searching
    case needsWorkspace
    case noSessions
    case noMatches
    case networkUnavailable
    case runtimeUnavailable(String)
    case loadFailed(String)

    /// 当前页没有命中时仍可翻页或重试目录请求。整页错误态已有恢复入口，不叠加目录错误。
    func showsWideWorkspacePageFooter(hasMore: Bool, hasFailure: @autoclosure () -> Bool) -> Bool {
        switch self {
        case .content:
            return true
        case .noMatches, .noSessions:
            return hasMore || hasFailure()
        default:
            return false
        }
    }

    /// 连接字标、会话加载和搜索的圆环都在整页居中显示。
    var showsCenteredLoading: Bool {
        switch self {
        case .connecting, .loading, .searching:
            return true
        case .noHostConfigured, .content, .needsWorkspace, .noSessions, .noMatches,
             .networkUnavailable, .runtimeUnavailable, .loadFailed:
            return false
        }
    }

    static func resolve(
        hasNoConfiguredHost: Bool = false,
        hasVisibleSessions: Bool,
        hasOpenedWorkspace: Bool,
        isLoading: Bool,
        isSearching: Bool,
        isFiltering: Bool,
        isNetworkUnavailable: Bool,
        errorMessage: String?,
        connectionStatus: ConnectionStatus,
        hasLoadedWorkspaceCatalog: Bool = false,
        isEstablishingConnection: Bool = false,
        awaitsInitialSessionLibrary: Bool = false
    ) -> Self {
        if hasNoConfiguredHost {
            return .noHostConfigured
        }
        // 首次连接主渠道往往先到；短暂等待其余目录首屏，计时器保证三秒内放行。
        if awaitsInitialSessionLibrary, case .connected = connectionStatus,
           !isFiltering, !isNetworkUnavailable,
           (errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            return .loading
        }
        guard !hasVisibleSessions else { return .content }

        // 预热窗口内的 preflight 失败与列表失败都只是本轮尝试的结果，不是给用户的结论。
        // 但设备本身没有网络是明确结论：否则关掉 Wi-Fi 的用户会看到一段永远不会成功的
        // "正在连接"。窗口结束后 isEstablishingConnection 变回 false，下面原有的错误态
        // 和重试入口原样接管。
        if isEstablishingConnection, !isNetworkUnavailable {
            return .connecting
        }
        if case .failed(let message) = connectionStatus {
            return .runtimeUnavailable(UserFacingError(rawMessage: message).message)
        }
        if isNetworkUnavailable {
            return .networkUnavailable
        }
        if let message = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
           !message.isEmpty {
            return .loadFailed(message)
        }
        if isLoading {
            return .loading
        }
        switch connectionStatus {
        case .idle:
            // 未打开目录时不会触发会话连接；目录已加载即可显示空态，不能等待连接检测。
            if !hasLoadedWorkspaceCatalog { return .loading }
        case .testing:
            return .loading
        case .connected, .failed:
            break
        }
        if isSearching {
            return .searching
        }
        if isFiltering {
            return .noMatches
        }
        if !hasOpenedWorkspace {
            return .needsWorkspace
        }
        return .noSessions
    }
}

/// 非发布可见性盒子：仅由生命周期回调读写，切入/切离会话 Tab 不触发整表 `SessionListView.body` 重算。
@MainActor
final class SessionListNativeDirectoryVisibilityBox {
    var isVisible = false
}

/// 会话页日期分桶（今天/昨天/本周/本月/更早）的日历与本地日签名。
/// 完整会话库只展示轻量索引；消息历史仍在用户选中会话后按需加载。
struct SessionListView: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.themeInterfaceStyle) private var interfaceStyle
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .callout) private var emptyActionSize: CGFloat = 16
    /// 搜索框文字与图标先跟随系统字号，再交给 ThemeStore 叠应用内比例；
    /// 紧凑布局在辅助功能字号下也用这一枚自绘搜索框，不能写死字号。
    @ScaledMetric(relativeTo: .subheadline) private var searchFieldTextSize: CGFloat = 15
    @ScaledMetric(relativeTo: .subheadline) private var searchFieldGlyphSize: CGFloat = 14
    /// 底部浮着 Tab 栏时新建留在顶栏，否则改用右下角浮起按钮。
    @Environment(\.workspaceSessionFabInsets) private var fabInsets
    @Environment(\.workbenchHasBottomTabBar) private var hasBottomTabBar
    @Environment(\.compactSingleCanvasEmbedded) private var isCompactSingleCanvasEmbedded
    @Environment(\.sessionListRenderCovered) private var externalRenderCovered
    @Environment(\.compactSearchOverridesAllWorkspaces) private var overridesAllWorkspacesForSearch
    @Environment(\.compactSingleCanvasBridge) private var compactSingleCanvasBridge
    @Environment(\.sessionConnectionAutoRecovery) private var connectionAutoRecovery
    @AppStorage(WorkspaceSessionRuntimeChoice.preferenceKey)
    private var preferredRuntimeRawValue = WorkspaceSessionRuntimeChoice.codex.rawValue
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
    private var enabledRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
    @StateObject private var lifecycleCoordinator = SessionListLifecycleCoordinator()
    @State private var selectedWorkspaceID = "all"
    @State private var selectedStatus: SessionLibraryStatusFilter = .all
    @State private var keyboardSelectionID: SessionID?
    @State private var nativeDirectoryVisibility = SessionListNativeDirectoryVisibilityBox()
    @State private var projectionCache = SessionListProjectionCache()
    @State private var workspacePages = WideWorkspaceSessionPages()
    @StateObject private var sessionActionPresenter = SessionActionSheetPresenter()
    /// 空态「打开其他文件夹…」直接在会话页弹出目录浏览，不先跳去工作区页（#554）。
    @StateObject private var openWorkspacePresenter = OpenWorkspaceSheetPresenter()
    /// 列表实际可用宽度。nil 表示还没测到，此时暂用 Shell 注入的页面身份作为种子。
    @State private var measuredContentWidth: CGFloat?
    @FocusState private var hasListKeyboardFocus: Bool

    @Binding var allSessionsRequestID: UUID?
    var onNewSession: ((NewSessionPresentationSource?) -> Void)?
    var onSelectSession: ((AgentSession) -> Void)?
    var onOpenWorkspaces: (() -> Void)?
    var onConnectComputer: (() -> Void)?
    let isPhone: Bool
    var prefersTableDensity = false
    var usesCompactNavigation = false
    /// 用户此刻停在详情里的会话。紧凑布局下列表仍在 Tab 里常驻，电脑端的一轮在这个会话结束时照常震动（#905）。
    var visibleSessionID: SessionID?
    var bottomContentMargin: CGFloat = 16
    var newSessionPresentationNamespace: Namespace.ID?
    var wideContext: WideSessionListContext? = nil

    init(
        allSessionsRequestID: Binding<UUID?> = .constant(nil),
        onNewSession: ((NewSessionPresentationSource?) -> Void)? = nil,
        onSelectSession: ((AgentSession) -> Void)? = nil,
        onOpenWorkspaces: (() -> Void)? = nil,
        onConnectComputer: (() -> Void)? = nil,
        isPhone: Bool = false,
        prefersTableDensity: Bool = false,
        usesCompactNavigation: Bool = false,
        visibleSessionID: SessionID? = nil,
        bottomContentMargin: CGFloat = 16,
        newSessionPresentationNamespace: Namespace.ID? = nil,
        wideContext: WideSessionListContext? = nil
    ) {
        _allSessionsRequestID = allSessionsRequestID
        self.onNewSession = onNewSession
        self.onSelectSession = onSelectSession
        self.onOpenWorkspaces = onOpenWorkspaces
        self.onConnectComputer = onConnectComputer
        self.isPhone = isPhone
        self.prefersTableDensity = prefersTableDensity
        self.usesCompactNavigation = usesCompactNavigation
        self.visibleSessionID = visibleSessionID
        self.bottomContentMargin = bottomContentMargin
        self.newSessionPresentationNamespace = newSessionPresentationNamespace
        self.wideContext = wideContext
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        // 读取 12h 失败到期信号；同一轮 body 与无变更重算均复用页面级引用型投影缓存，避免每次切 Tab 或无关发布
        // 触发全库 filter / sort / 日期分桶与生命周期观测数组重建。
        let _ = lifecycleCoordinator.attentionExpiryTick
        let projection = resolvedProjection(now: sessionStore.sessionListNow())
        let visibleSessions = projection.visibleSessions
        let lifecycleInput = projection.lifecycleInput
        let directoryKey = wideDirectoryKey
        let runtimeCheck = sessionStore.isNetworkUnavailable ? nil : wideWorkspaceScope
        let agyNotice = wideContext?.agyListNotice(
            store: sessionStore, pages: workspacePages, directory: directoryKey
        )
        let presentationState = makePresentationState(hasVisibleSessions: !visibleSessions.isEmpty)
        let showsReconnectBanner = shouldShowReconnectBanner(presentationState: presentationState)
        let showsSessionChrome = presentationState != .noHostConfigured
        let usesWideUnifiedHeader = showsSessionChrome && !isCompactSingleCanvasEmbedded
            && !usesCompactNavigation && wideContext != nil && !dynamicTypeSize.isAccessibilitySize
        // 方案 B 紧凑单画布与 v4 宽屏统一顶栏均已将新建收归顶/底栏，不再渲染右下角遮挡列表的纯白 FAB。
        let showsFloatingNewSessionFab = showsSessionChrome && !hasBottomTabBar && !isCompactSingleCanvasEmbedded && !usesWideUnifiedHeader
        let fabClearance = WorkspaceSessionFabMetrics.viewportInset(
            isFloating: showsFloatingNewSessionFab,
            density: usesCompactNavigation ? .compact : rowDensity,
            insets: fabInsets
        )
        let showsToolbarSearchField = showsSessionChrome && !usesCompactNavigation && !usesWideUnifiedHeader && !dynamicTypeSize.isAccessibilitySize
        let usesTabletHeader = showsSessionChrome && !isCompactSingleCanvasEmbedded
            && usesCompactNavigation && !hasBottomTabBar && !dynamicTypeSize.isAccessibilitySize
        let usesPhoneSingleRowHeader = showsSessionChrome && !isCompactSingleCanvasEmbedded
            && SessionListTopChromeLayout.usesPhoneSingleRowHeader(
                usesCompactNavigation: usesCompactNavigation,
                hasBottomTabBar: hasBottomTabBar,
                isPhone: isPhone,
                isAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize
            )

        let usesSingleRowHeader = usesPhoneSingleRowHeader || usesTabletHeader
        let hidesNavigationBar = usesSingleRowHeader || isCompactSingleCanvasEmbedded || usesWideUnifiedHeader
        let isRenderCovered = externalRenderCovered || (usesCompactNavigation && visibleSessionID != nil)
        VStack(spacing: 0) {
            if usesWideUnifiedHeader, let wideContext {
                wideUnifiedHeader(context: wideContext, visibleCount: visibleSessions.count, tokens: tokens)
            } else if usesTabletHeader {
                sessionSingleRowHeader(tokens: tokens)
            }
            if presentationState == .noHostConfigured {
                UnpairedHostEmptyStateView(
                    context: .sessions,
                    bottomContentMargin: bottomContentMargin,
                    onConnectComputer: onConnectComputer
                )
            } else {
                SessionListRenderBoundary(
                    store: sessionStore,
                    scope: appStore.activeHostScope,
                    covered: isRenderCovered
                ) {
                    if isCompactSingleCanvasEmbedded {
                        // 方案 A：紧凑单画布第 0 页与项目页统一采用纯 SwiftUI `ScrollView + LazyVStack`，
                        // 彻底摆脱 UIKit `List`（`UICollectionView`）解冻重绘与手势仲裁开销。
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                sessionListItems(
                                    presentationState: presentationState,
                                    showsReconnectBanner: showsReconnectBanner,
                                    projection: projection,
                                    tokens: tokens,
                                    isEmbeddedCompactScroll: true
                                )
                            }
                            .padding(.top, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .scrollIndicators(.hidden)
                        .refreshable {
                            await performLibraryRefresh()
                        }
                    } else {
                        List {
                            if let agyNotice, let wideContext {
                                WideAgyListNoticeRow(
                                    notice: agyNotice,
                                    context: wideContext,
                                    pages: workspacePages,
                                    directory: directoryKey,
                                    hasContent: !visibleSessions.isEmpty
                                )
                                .listRowInsets(.init(top: 6, leading: 20, bottom: 6, trailing: 20))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                            }
                            sessionListItems(
                                presentationState: presentationState,
                                showsReconnectBanner: showsReconnectBanner,
                                projection: projection,
                                tokens: tokens,
                                isEmbeddedCompactScroll: false,
                                showsEmptyState: agyNotice == nil
                            )
                            if let directoryKey, presentationState.showsWideWorkspacePageFooter(
                                hasMore: workspacePages.status(for: directoryKey).hasMore,
                                hasFailure: workspacePages.failure(for: directoryKey, in: sessionStore) != nil
                            ) {
                                WideWorkspacePageFooter(
                                    pages: workspacePages, key: directoryKey, hasAgyNotice: agyNotice != nil,
                                    showsFailure: !showsReconnectBanner && !sessionStore.isEstablishingConnection
                                        && appStore.connectionStatus != .testing
                                )
                                    .listRowBackground(Color.clear)
                                    .listRowSeparator(.hidden)
                            }
                        }
                        .refreshable { await performLibraryRefresh() }
                    }
                }
                .equatable()
                .listStyle(.plain)
                .listSectionSpacing(ConversationMetrics.sectionSpacing)
                // 最新设计把日期恢复成轻量粘性标题，正文保持完全扁平；行距与分隔线由行组件统一控制。
                .listRowSpacing(0)
                .scrollContentBackground(.hidden)
                // 与侧栏 gutter、会话画布同底，宽屏下三块相邻面不出现同亮度色差。
                .workbenchCompactSingleCanvasScrollEdges(isEmbedded: isCompactSingleCanvasEmbedded)
                // 只有旧右下角按钮真的浮在内容之上时才多让一段；紧凑单画布底部三段浮栏由 `.safeAreaInset` 让位。
                .contentMargins(
                    .bottom,
                    bottomContentMargin
                        + (showsFloatingNewSessionFab && fabClearance == 0 ? WorkspaceSessionFabMetrics.contentBottomAllowance : 0),
                    for: .scrollContent
                )
                .scrollDismissesKeyboard(.interactively)
                .simultaneousGesture(
                    TapGesture().onEnded {
                        // 紧凑布局的顶部搜索条和宽屏顶栏搜索都位于 List 外；列表内任意点击
                        // 都可以安全结束第一响应者，同时不清空查询词或改变当前搜索结果。
                        dismissSessionSearchKeyboard()
                    }
                )
                .focusable(!externalRenderCovered)
                .focused($hasListKeyboardFocus)
                .onKeyPress(keys: [.upArrow, .downArrow, .return]) { keyPress in
                    handleListKeyPress(keyPress)
                }
                .modifier(SessionListScrollModifier(
                    store: sessionStore,
                    isCompact: isCompactSingleCanvasEmbedded,
                    isVisible: !isRenderCovered
                ) { phase in
                    lifecycleCoordinator.setScrollPhase(phase, latestMembership: lifecycleInput.membership)
                })
                // 首次 observe 只登记已显示的分组，不让初始布局跟着空分组到真实分组的动画移动。
                .animation(sessionRegroupAnimation, value: projection.displayedMembership)
                .sessionActionSheets(
                    presentation: $sessionActionPresenter.presentation,
                    appStore: sessionStore.appStore
                )
            }
        }
        .sheet(item: $openWorkspacePresenter.presentation) { presentation in
            OpenWorkspaceSheet(model: presentation.model)
        }
        // 与工作区共用同一条宽度判据；量到之后 rowDensity 就不再依赖页面身份。
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.width
        } action: { newWidth in
            guard newWidth > 0 else { return }
            measuredContentWidth = newWidth
        }
        .padding(.bottom, fabClearance)
        .background(
            tokens.workbenchCanvasBackground.ignoresSafeArea(
                edges: isCompactSingleCanvasEmbedded ? .bottom : .all
            )
        )
        .background {
            if isCompactSingleCanvasEmbedded, let bridge = compactSingleCanvasBridge {
                CompactSessionListBridgeSyncView(
                    bridge: bridge,
                    selectedStatus: $selectedStatus,
                    selectedWorkspaceID: $selectedWorkspaceID,
                    onRefreshRequested: triggerLibraryRefresh
                )
            }
            if let connectionAutoRecovery {
                SessionListAutoRecoveryWorkspaceSync(coordinator: connectionAutoRecovery) {
                    guard let key = wideDirectoryKey else { return }
                    let scope = ConnectionProbeScope(appStore)
                    Task {
                        guard scope.canVerifyAfterRouteChange(appStore),
                              !sessionStore.isConnectionChangeInProgress else { return }
                        await workspacePages.reload(key, in: sessionStore)
                    }
                }
            }
        }
        // 与工作区页共用浮层边距；紧凑单画布由底部三段浮栏统一提供新建入口。
        .overlay(alignment: .bottomTrailing) {
            if showsFloatingNewSessionFab {
                newSessionFab(tokens: tokens)
                    .padding(fabInsets)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(hidesNavigationBar ? .hidden : .automatic, for: .navigationBar)
        // iPhone 常规字号合为单行悬浮栏（搜索胶囊 + 新建），与工作区页、详情页同高对齐；
        // 方案 B 紧凑单画布彻底移除旧顶部搜索条；其余紧凑/大字号场景保留独立搜索行。
        .safeAreaInset(edge: .top, spacing: 0) {
            if usesPhoneSingleRowHeader {
                let usesLiquidGlassInset = WorkbenchGlassChromeStyle.resolve(
                    interfaceStyle: interfaceStyle,
                    reduceTransparency: reduceTransparency,
                    increasedContrast: colorSchemeContrast == .increased,
                    supportsLiquidGlass: WorkbenchGlassChromeStyle.supportsSystemLiquidGlass
                ) == .liquidGlass
                sessionSingleRowHeader(tokens: tokens)
                    .background(usesLiquidGlassInset ? Color.clear : tokens.workbenchCanvasBackground)
            } else if showsSessionChrome && !usesTabletHeader && !showsToolbarSearchField && !isCompactSingleCanvasEmbedded && !usesWideUnifiedHeader {
                let usesLiquidGlassInset = WorkbenchGlassChromeStyle.resolve(
                    interfaceStyle: interfaceStyle,
                    reduceTransparency: reduceTransparency,
                    increasedContrast: colorSchemeContrast == .increased,
                    supportsLiquidGlass: WorkbenchGlassChromeStyle.supportsSystemLiquidGlass
                ) == .liquidGlass
                sessionSearchField(tokens: tokens, fillsWidth: true)
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
                    .padding(.bottom, 8)
                    .background(usesLiquidGlassInset ? Color.clear : tokens.workbenchCanvasBackground)
            }
        }
        // 挂在 safeAreaInset 之后：居中范围包含顶部搜索框，与工作区页（含胶囊行）同一块区域。
        .overlay {
            if agyNotice == nil { sessionListCenteredLoading(state: presentationState) }
        }
        .toolbar {
            if !hidesNavigationBar {
                if showsToolbarSearchField {
                    if #available(iOS 26.0, *) {
                        ToolbarItem(placement: .topBarLeading) {
                            sessionSearchField(tokens: tokens)
                        }
                        // 自定义搜索框已经自带表面，隐藏系统共享玻璃，避免深色模式叠出白色底板。
                        .sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItem(placement: .topBarLeading) {
                            sessionSearchField(tokens: tokens)
                        }
                    }
                }
                if showsSessionChrome {
                    // 筛选、刷新合入同一个菜单。
                    workbenchChromeToolbarItem(placement: .topBarTrailing) {
                        filterMenu(tokens: tokens)
                            .simultaneousGesture(
                                TapGesture().onEnded { dismissSessionSearchKeyboard() }
                            )
                    }
                    // 底部浮着 Tab 栏时新建留在顶栏——那个角上不该叠第二层浮动材质；
                    // Tab 栏在顶部（iPadOS 26）时右下角是空的，改用浮起按钮。
                    if hasBottomTabBar {
                        newSessionToolbarItem(tokens: tokens)
                    }
                }
            }
        }
        .onChange(of: directoryKey) { previousKey, _ in
            workspacePages.deactivate(previousKey)
        }
        .task(id: runtimeCheck) {
            // 搜索会暂停目录分页，但重连时仍要确认可用助手，才能恢复用户选中的筛选。
            guard let host = runtimeCheck?.hostScope else { return }
            await sessionStore.refreshWorkspaceRuntimeAvailability(expectedHostScope: host, now: sessionStore.sessionListNow())
        }
        .task(id: workspacePages.selectionID(for: directoryKey, in: sessionStore)) {
            await workspacePages.select(directoryKey, in: sessionStore)
        }
        .task(id: directoryKey.map { _ in sessionStore.availableRuntimeProviders }) {
            if let directoryKey {
                await workspacePages.reconcile(directoryKey, in: sessionStore)
            }
        }
        .onReceive(appStore.piThreadListChanges) { cwd in
            guard nativeDirectoryVisibility.isVisible, !isRenderCovered, !appStore.hasNoConfiguredHost,
                  effectiveRuntimeFilter.isAll || effectiveRuntimeFilter == .single(.pi),
                  wideContext?.directoryRuntimes?.contains(.pi) != false else { return }
            let workspaceID = effectiveSelectedWorkspaceID
            let host = appStore.activeHostScope
            Task {
                await sessionStore.refreshDiscoveredPiSessions(cwd: cwd, workspaceID: workspaceID, host: host)
            }
        }
        .task(id: SessionListRefreshTaskID(hostScope: appStore.activeHostScope, hasNoConfiguredHost: appStore.hasNoConfiguredHost)) {
            guard !appStore.hasNoConfiguredHost else { return }
            // 切 Tab 回来也会触发；索引在轮询间隔内刷新过就不再重拉。Host 切换会清空
            // 刷新时间，下拉和菜单刷新仍走强制的权威刷新。
            await sessionStore.refreshSessionLibraryIndexIfStale()
        }
        .onAppear {
            synchronizeLifecycle(lifecycleInput)
            nativeDirectoryVisibility.isVisible = true
            if appStore.hasNoConfiguredHost {
                sessionStore.stopNativeHarnessDirectory()
            } else {
                let isEffectivelyVisible = !externalRenderCovered
                sessionStore.updateNativeHarnessDirectoryVisibility(
                    isListVisible: isEffectivelyVisible,
                    isForeground: isEffectivelyVisible && scenePhase == .active
                )
            }
        }
        .onDisappear {
            workspacePages.deactivate(directoryKey)
            nativeDirectoryVisibility.isVisible = false
            sessionStore.updateNativeHarnessDirectoryVisibility(
                isListVisible: false,
                isForeground: false
            )
        }
        .onChange(of: externalRenderCovered) { _, isCovered in
            if isCovered {
                // 方案 B 紧凑单画布的搜索框位于外层共享底栏：在单项目态切换「仅当前项目 / 全部项目」
                // 会切换全库层遮盖态，此时不能主动收起共享底栏键盘。
                if !isCompactSingleCanvasEmbedded {
                    dismissSessionSearchKeyboard()
                }
                sessionStore.updateNativeHarnessDirectoryVisibility(
                    isListVisible: false,
                    isForeground: false
                )
            } else if !appStore.hasNoConfiguredHost && nativeDirectoryVisibility.isVisible {
                sessionStore.updateNativeHarnessDirectoryVisibility(
                    isListVisible: true,
                    isForeground: scenePhase == .active
                )
            }
        }
        .onChange(of: allSessionsRequestID, initial: true) { _, requestID in
            guard requestID != nil else { return }
            clearLibraryFilters()
            sessionStore.sessionSearchQuery = ""
            // 请求只消费一次；宽屏返回列表重建时，不能再次清除用户后续设置的筛选。
            allSessionsRequestID = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if appStore.hasNoConfiguredHost {
                sessionStore.stopNativeHarnessDirectory()
            } else {
                let isListVisible = nativeDirectoryVisibility.isVisible && !externalRenderCovered
                sessionStore.updateNativeHarnessDirectoryVisibility(
                    isListVisible: isListVisible,
                    isForeground: isListVisible && phase == .active
                )
            }
        }
        .onChange(of: appStore.hasNoConfiguredHost) { _, hasNoHost in
            if hasNoHost {
                sessionStore.updateNativeHarnessDirectoryVisibility(
                    isListVisible: false,
                    isForeground: false
                )
                sessionStore.stopNativeHarnessDirectory()
            } else if nativeDirectoryVisibility.isVisible && !externalRenderCovered {
                sessionStore.updateNativeHarnessDirectoryVisibility(
                    isListVisible: true,
                    isForeground: scenePhase == .active
                )
            }
        }
        .onChange(of: projection.lifecycleRevision) { _, _ in
            synchronizeLifecycle(lifecycleInput)
        }
        // 页面常驻时在最早到期的失败会话跨过 12h 边界后安排一次单次刷新，准时将其移出「待你处理」。
        .task(id: projection.nextAttentionExpiry) {
            guard let expiry = projection.nextAttentionExpiry else { return }
            while !Task.isCancelled {
                let remaining = expiry.timeIntervalSince(sessionStore.sessionListNow()) + 1
                if remaining <= 0 { break }
                do {
                    try await Task.sleep(for: .seconds(remaining))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            lifecycleCoordinator.bumpAttentionExpiryTick()
        }
    }

    private func wideUnifiedHeader(
        context: WideSessionListContext,
        visibleCount: Int,
        tokens: ThemeTokens
    ) -> some View {
        WideSessionListHeaderBar(
            context: context,
            visibleCount: visibleCount,
            searchQuery: $sessionStore.sessionSearchQuery,
            tokens: tokens,
            newSessionPresentationNamespace: newSessionPresentationNamespace,
            onClearSearch: { sessionStore.sessionSearchQuery = "" },
            onSubmitSearch: { dismissSessionSearchKeyboard() },
            onNewSession: { source in presentNewSession(source: source) }
        ) {
            filterMenu(tokens: tokens, placement: .besideSearch)
                .simultaneousGesture(TapGesture().onEnded { dismissSessionSearchKeyboard() })
        }
    }

    /// 单行顶栏将剩余宽度留给搜索，右侧按平台保留新建或筛选。
    private func sessionSingleRowHeader(tokens: ThemeTokens) -> some View {
        HStack(spacing: SessionListTopChromeLayout.phoneHeaderSpacing) {
            sessionSearchField(
                tokens: tokens,
                fillsWidth: true,
                minimumHeight: SessionListTopChromeLayout.phoneSearchFieldHeight,
                includesFilters: hasBottomTabBar
            )

            if hasBottomTabBar {
                phoneInlineNewSessionButton(tokens: tokens)
            } else {
                filterMenu(tokens: tokens, placement: .besideSearch)
                    .simultaneousGesture(TapGesture().onEnded { dismissSessionSearchKeyboard() })
            }
        }
        .padding(.horizontal, SessionListTopChromeLayout.phoneHeaderHorizontalPadding)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 6 : 0)
        .frame(
            minHeight: SessionListTopChromeLayout.phoneHeaderHeight,
            maxHeight: dynamicTypeSize.isAccessibilitySize ? nil : SessionListTopChromeLayout.phoneHeaderHeight
        )
    }

    @ViewBuilder
    private func phoneInlineNewSessionButton(tokens: ThemeTokens) -> some View {
        if let newSessionPresentationNamespace, #available(iOS 26.0, *) {
            phoneInlineNewSessionButtonContent(
                tokens: tokens,
                source: .sessionsToolbar(hasNamespace: true)
            )
            .matchedTransitionSource(
                id: NewSessionPresentationSource
                    .sessionsToolbarNewSession
                    .transitionSourceID,
                in: newSessionPresentationNamespace
            )
        } else {
            // iOS 18–25 保留新建入口，但不注册仅新系统支持的 zoom 来源，回退到系统 sheet。
            phoneInlineNewSessionButtonContent(
                tokens: tokens,
                source: .sessionsToolbar(hasNamespace: false)
            )
        }
    }

    private func phoneInlineNewSessionButtonContent(
        tokens: ThemeTokens,
        source: NewSessionPresentationSource?
    ) -> some View {
        Button {
            presentNewSession(source: source)
        } label: {
            WorkbenchChromeIcon(systemName: "plus")
                .foregroundStyle(tokens.primaryText)
                .workbenchChromeCircle(tokens: tokens)
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.new_session_3da224c4"))
        .accessibilityIdentifier("sessions.newSession")
    }

    /// 会话搜索框。宽屏放在顶栏（定宽），紧凑布局铺满列表上方或嵌在单行顶栏左侧（`fillsWidth`）。
    private func sessionSearchField(
        tokens: ThemeTokens,
        fillsWidth: Bool = false,
        minimumHeight: CGFloat? = nil,
        includesFilters: Bool = false
    ) -> some View {
        let resolvedMinHeight = minimumHeight ?? (interfaceStyle == .glass ? 38 : 36)
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(themeStore.uiFont(size: searchFieldGlyphSize, weight: .medium))
                .foregroundStyle(tokens.secondaryText)

            TextField(
                L10n.text("ui.search_session"),
                text: $sessionStore.sessionSearchQuery,
                prompt: Text(L10n.text("ui.search_session")).foregroundColor(tokens.secondaryText)
            )
                .font(themeStore.uiFont(size: searchFieldTextSize))
                .foregroundStyle(tokens.primaryText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { dismissSessionSearchKeyboard() }
                .lineLimit(1)
                .accessibilityIdentifier("sessions.search")

            // 搜索时仍能改变工作区与状态筛选。清除键出现在筛选键内侧，入口保持原位。
            HStack(spacing: 0) {
                if sessionStore.isSessionSearchActive {
                    Button {
                        sessionStore.sessionSearchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(themeStore.uiFont(size: searchFieldGlyphSize, weight: .semibold))
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(tokens.conversationSecondaryText)
                    .accessibilityLabel(L10n.text("ui.clear_search"))
                }
                if includesFilters {
                    filterMenu(tokens: tokens, placement: .inSearch)
                        .simultaneousGesture(TapGesture().onEnded { dismissSessionSearchKeyboard() })
                }
            }
        }
        .padding(.leading, interfaceStyle == .glass ? 14 : 12)
        .padding(.trailing, includesFilters || sessionStore.isSessionSearchActive ? 2 : 12)
        .frame(minHeight: resolvedMinHeight)
        .frame(
            minWidth: fillsWidth ? nil : 260,
            idealWidth: fillsWidth ? nil : 360,
            maxWidth: fillsWidth ? .infinity : 420
        )
        .modifier(SessionSearchFieldChromeModifier(interfaceStyle: interfaceStyle, tokens: tokens))
    }

    @ToolbarContentBuilder
    private func newSessionToolbarItem(tokens: ThemeTokens) -> some ToolbarContent {
        if let newSessionPresentationNamespace, #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarTrailing) {
                newSessionToolbarButton(
                    tokens: tokens,
                    source: .sessionsToolbar(hasNamespace: true)
                )
            }
            // ToolbarContent source 只包住加号，不能把刷新或筛选一起作为返回锚点。
            .matchedTransitionSource(
                id: NewSessionPresentationSource
                    .sessionsToolbarNewSession
                    .transitionSourceID,
                in: newSessionPresentationNamespace
            )
            // 按钮自带磨砂圆，系统共享玻璃必须关掉，否则是两层背景。
            .sharedBackgroundVisibility(.hidden)
        } else {
            // iOS 18–25 保留新建入口，但不注册仅新系统支持的 Toolbar zoom 来源。
            workbenchChromeToolbarItem(placement: .topBarTrailing) {
                newSessionToolbarButton(
                    tokens: tokens,
                    source: .sessionsToolbar(hasNamespace: false)
                )
            }
        }
    }

    private func newSessionToolbarButton(
        tokens: ThemeTokens,
        source: NewSessionPresentationSource?
    ) -> some View {
        sessionListToolbarButton(
            systemImage: "plus",
            accessibilityLabel: L10n.text("ui.new_session_3da224c4"),
            tokens: tokens,
            isPrimary: true,
            action: {
                presentNewSession(source: source)
            }
        )
        .accessibilityIdentifier("sessions.newSession")
    }

    /// Tab 栏在顶部时新建改成右下角浮起按钮，与工作区页同款同尺寸。
    /// zoom 过渡的锚点跟着一起走——`matchedTransitionSource` 本来就作用于普通 View，
    /// 不是 ToolbarContent 专属，返回时会缩回这颗按钮而不是原来的顶栏位置。
    @ViewBuilder
    private func newSessionFab(tokens: ThemeTokens) -> some View {
        if let newSessionPresentationNamespace, #available(iOS 26.0, *) {
            newSessionFabButton(
                tokens: tokens,
                source: .sessionsToolbar(hasNamespace: true)
            )
            .matchedTransitionSource(
                id: NewSessionPresentationSource
                    .sessionsToolbarNewSession
                    .transitionSourceID,
                in: newSessionPresentationNamespace
            )
        } else {
            // iOS 18–25 保留新建入口，但不注册仅新系统支持的 zoom 来源。
            newSessionFabButton(
                tokens: tokens,
                source: .sessionsToolbar(hasNamespace: false)
            )
        }
    }

    private func newSessionFabButton(
        tokens: ThemeTokens,
        source: NewSessionPresentationSource?
    ) -> some View {
        Button {
            dismissSessionSearchKeyboard()
            presentNewSession(source: source)
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 24, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tokens.primaryActionForeground)
                .frame(
                    width: WorkspaceSessionFabMetrics.diameter,
                    height: WorkspaceSessionFabMetrics.diameter
                )
                .background(tokens.primaryAction, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .shadow(
            color: tokens.primaryActionShadow,
            radius: 12,
            y: 5
        )
        .accessibilityLabel(L10n.text("ui.new_session_3da224c4"))
        .accessibilityIdentifier("sessions.newSession")
    }

    /// 使用系统工具栏按钮，让不同系统版本自行处理材质、按下反馈和命中区域。
    private func sessionListToolbarButton(
        systemImage: String,
        accessibilityLabel: String,
        tokens: ThemeTokens,
        isPrimary: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            // 磨砂圆只作为背景，不参与布局；外层 ToolbarItem 负责关掉
            // iOS 26 的系统共享玻璃底板。
            WorkbenchChromeIcon(systemName: systemImage)
                .workbenchToolbarChromeCircle(tokens: tokens)
        }
        // 顶部导航保留品牌紫；工具栏仅靠明度区分主次，避免刷新与新建重复着色。
        .foregroundStyle(isPrimary ? tokens.primaryText : tokens.secondaryText)
        .tint(tokens.secondaryText)
        .accessibilityLabel(accessibilityLabel)
    }

    private var wideWorkspaceScope: WideWorkspaceScope? {
        guard let wideContext, !wideContext.isAllWorkspaces, !appStore.hasNoConfiguredHost,
              WorkspaceMergedSessionRefreshScope.canLoadPages(in: sessionStore) else { return nil }
#if DEBUG
        guard !sessionStore.isDebugWorkbenchUISeedActive else { return nil }
#endif
        return WideWorkspaceScope(hostScope: appStore.activeHostScope, workspaceID: wideContext.selectedWorkspaceID)
    }

    private var wideDirectoryKey: WorkspaceMergedPresentationKey? {
        guard !sessionStore.isSessionSearchActive, let scope = wideWorkspaceScope else { return nil }
        return wideContext?.directoryKey(hostScope: scope.hostScope)
    }

    func selectWorkspaceFilter(_ id: String) {
        if let wideContext {
            wideContext.onSelectWorkspace(id)
        } else {
            selectedWorkspaceID = id
        }
    }

    private var effectiveSelectedWorkspaceID: String {
        if let wideContext {
            return wideContext.selectedWorkspaceID
        }
        return overridesAllWorkspacesForSearch ? "all" : selectedWorkspaceID
    }

    private var effectiveSelectedStatus: SessionLibraryStatusFilter {
        overridesAllWorkspacesForSearch ? .all : selectedStatus
    }

    private var effectiveRuntimeFilter: WorkspaceSessionBrowseScope {
        wideContext?.browseScope.wrappedValue ?? .all
    }

    private func resolvedProjection(now: Date) -> SessionListProjectionSnapshot {
        projectionCache.snapshot(
            sessionStore: sessionStore,
            selectedWorkspaceID: effectiveSelectedWorkspaceID,
            selectedStatus: effectiveSelectedStatus,
            runtimeFilter: effectiveRuntimeFilter,
            directoryRuntimes: wideContext?.directoryRuntimes,
            usesWideIPadRow: usesWideIPadRow,
            visibleSessionID: visibleSessionID,
            coordinatorMembership: lifecycleCoordinator.hasObservedInput ? lifecycleCoordinator.membership : nil,
            now: now,
            calendar: .autoupdatingCurrent
        )
    }

    /// 密度以实测宽度为准，与工作区使用同一条规则。
    ///
    /// `prefersTableDensity` 由 Shell 按页面身份注入，只作为首帧测量出来之前的种子值：
    /// 两个 tab 各用一套判据时，同一个窗口宽度可能得到两个不同的答案，Split View
    /// 拖动过程中会看到两页的行密度不一致。
    private var rowDensity: SessionIndexRowDensity {
        if let measuredContentWidth {
            return SessionIndexRowDensity.resolved(
                availableWidth: measuredContentWidth,
                dynamicTypeSize: dynamicTypeSize
            )
        }
        return SessionIndexRowDensity.resolved(
            prefersTable: prefersTableDensity,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    private var usesWideIPadRow: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && rowDensity == .table
    }

    private var sessionRegroupAnimation: Animation? {
        guard !reduceMotion, !lifecycleCoordinator.isUserScrolling else {
            return nil
        }
        return MimiMotion.stateTransition.animation(reduceMotion: false)
    }

    private func synchronizeLifecycle(_ input: SessionListLifecycleInput) {
        if let feedback = lifecycleCoordinator.observe(input) {
            MimiHaptics.fire(feedback)
        }
    }

    private func makePresentationState(hasVisibleSessions: Bool) -> SessionListPresentationState {
#if DEBUG
        let skipsInitialLibraryGate = sessionStore.isDebugWorkbenchUISeedActive
#else
        let skipsInitialLibraryGate = false
#endif
        return SessionListPresentationState.resolve(
            hasNoConfiguredHost: appStore.hasNoConfiguredHost,
            hasVisibleSessions: hasVisibleSessions,
            // sidebarProjects 只包含 rememberWorkspace 记录的已打开目录，不包含后端候选项目。
            hasOpenedWorkspace: !sessionStore.sidebarProjects.isEmpty,
            isLoading: sessionStore.isLoading || (wideDirectoryKey.map { workspacePages.status(for: $0).isBusy } ?? false),
            isSearching: sessionStore.isSessionSearchActive && sessionStore.isSearchingRemoteSessionResults,
            isFiltering: sessionStore.isSessionSearchActive
                || effectiveSelectedWorkspaceID != "all"
                || effectiveSelectedStatus != .all
                || !effectiveRuntimeFilter.isAll,
            isNetworkUnavailable: sessionStore.isNetworkUnavailable,
            errorMessage: sessionStore.userFacingErrorMessage,
            connectionStatus: appStore.connectionStatus,
            hasLoadedWorkspaceCatalog: sessionStore.loadedWorkspaceCatalogScope == appStore.activeHostScope,
            isEstablishingConnection: sessionStore.isEstablishingConnection,
            awaitsInitialSessionLibrary: effectiveSelectedWorkspaceID == "all"
                && !skipsInitialLibraryGate
                && !sessionStore.recentWorkspaces.isEmpty
                && !sessionStore.settledInitialSessionLibraryProfileIDs.contains(appStore.activeHostScope.profileID)
        )
    }

    /// 等待态铺在列表与顶部搜索框之上，连接字标与工作区页对齐。
    @ViewBuilder
    private func sessionListCenteredLoading(state: SessionListPresentationState) -> some View {
        switch state {
        case .connecting:
            ConnectionWarmUpView()
        case .loading:
            LoadingStateView(message: L10n.text("ui.loading_sessions"), indicator: .connection)
                .accessibilityIdentifier("sessions.loading")
        case .searching:
            LoadingStateView(message: L10n.text("ui.searching_historical_conversations"))
                .accessibilityIdentifier("sessions.search.initialLoading")
        case .noHostConfigured, .content, .needsWorkspace, .noSessions, .noMatches,
             .networkUnavailable, .runtimeUnavailable, .loadFailed:
            EmptyView()
        }
    }

    @ViewBuilder
    private func sessionListUnavailableContent(
        state: SessionListPresentationState,
        tokens: ThemeTokens
    ) -> some View {
        switch state {
        case .noHostConfigured:
            UnpairedHostEmptyStateView(
                context: .sessions,
                bottomContentMargin: bottomContentMargin,
                onConnectComputer: onConnectComputer
            )
        case .content, .connecting, .loading, .searching:
            // 等待态由 `sessionListCenteredLoading` 铺在整页上表达。
            EmptyView()
        case .needsWorkspace where !sessionStore.projects.isEmpty:
            // 新配对必然一个工作区都没打开；电脑端已经给出候选项目时直接列出来，
            // 点一下就打开并加载它的会话，不再先跳去工作区页。
            WorkspaceSuggestionsView(
                projects: sessionStore.projects,
                onOpen: { project in
                    await sessionStore.openWorkspaceOutcome(path: project.path)
                },
                onBrowseOther: {
                    openWorkspacePresenter.present()
                }
            )
            .padding(.vertical, 16)
            .accessibilityIdentifier("sessions.empty.workspaceSuggestions")
        case .needsWorkspace:
            ContentUnavailableView {
                Label(L10n.text("ui.no_workspace_has_been_opened_yet"), systemImage: "folder.badge.plus")
                    .accessibilityIdentifier("sessions.empty.needsWorkspace")
            } description: {
                Text(L10n.text("ui.open_a_workspace_to_load_its_sessions"))
                    .fixedSize(horizontal: false, vertical: true)
            } actions: {
                VStack(spacing: 12) {
                    Button {
                        openWorkspacePresenter.present()
                    } label: {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                Image(systemName: "folder.badge.plus")
                                    .accessibilityHidden(true)
                                Text(L10n.text("ui.open_directory"))
                                    .fixedSize(horizontal: true, vertical: true)
                            }
                            VStack(spacing: 4) {
                                Image(systemName: "folder.badge.plus")
                                    .accessibilityHidden(true)
                                Text(L10n.text("ui.open_directory"))
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .font(themeStore.uiFont(size: emptyActionSize, weight: .semibold))
                        .foregroundStyle(tokens.primaryActionForeground)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 11)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(
                            tokens.primaryAction,
                            in: RoundedRectangle(
                                cornerRadius: dynamicTypeSize.isAccessibilitySize ? 12 : 22,
                                style: .continuous
                            )
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
                    .accessibilityIdentifier("sessions.empty.openDirectory")

                    if let onOpenWorkspaces {
                        Button {
                            onOpenWorkspaces()
                        } label: {
                            Text(L10n.text("ui.go_to_work_area"))
                                .font(themeStore.uiFont(size: emptyActionSize, weight: .medium))
                                .foregroundStyle(tokens.accentText)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("sessions.empty.openWorkspaces")
                    }
                }
            }
        case .noSessions:
            ContentUnavailableView {
                Label(L10n.text("ui.no_sessions_yet"), systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text(L10n.text("ui.new_sessions_created_from_a_workspace_appear_here"))
            } actions: {
                Button(L10n.text("ui.new_session")) {
                    presentNewSession(source: nil)
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(tokens.primaryActionForeground)
                .controlSize(.large)
                .tint(tokens.primaryAction)
            }
            .accessibilityIdentifier("sessions.empty.noSessions")
        case .noMatches:
            ContentUnavailableView {
                Label(L10n.text("ui.no_matching_session"), systemImage: "magnifyingglass")
            } description: {
                Text(L10n.text("ui.try_changing_keywords_or_filter_conditions"))
            }
            .accessibilityIdentifier("sessions.empty.noMatches")
        case .networkUnavailable, .runtimeUnavailable, .loadFailed:
            SessionListFailureUnavailableView(
                state: state,
                tokens: tokens,
                onRetry: retrySessionList,
                onOpenConnection: onConnectComputer
            )
        }
    }

    private func retrySessionList() {
        guard !appStore.hasNoConfiguredHost else { return }
        let scope = ConnectionProbeScope(appStore)
        let directoryKey = wideDirectoryKey
        let refreshWideWorkspace: (@MainActor () async -> Void)? = directoryKey.map { key in
            { await workspacePages.reload(key, in: sessionStore) }
        }
        Task {
            guard scope.canVerifyAfterRouteChange(appStore),
                  !sessionStore.isConnectionChangeInProgress else { return }
            if let connectionAutoRecovery {
                await connectionAutoRecovery.performManualRetry(
                    appStore: appStore,
                    sessionStore: sessionStore,
                    tailcatController: sessionStore.tailcatExperimentController,
                    refreshActiveWorkspace: refreshWideWorkspace
                )
            } else {
                await SessionConnectionAutoRecovery.performUnifiedRecovery(
                    mode: .manual,
                    appStore: appStore,
                    sessionStore: sessionStore,
                    tailcatController: sessionStore.tailcatExperimentController,
                    refreshActiveWorkspace: refreshWideWorkspace
                )
            }
        }
    }

    private func shouldShowReconnectBanner(presentationState: SessionListPresentationState) -> Bool {
        let tailcat = sessionStore.tailcatExperimentController
        return SessionListReconnectBannerState.resolve(
            presentationState: presentationState,
            hasNoConfiguredHost: appStore.hasNoConfiguredHost,
            isEstablishingConnection: sessionStore.isEstablishingConnection,
            connectionStatus: appStore.connectionStatus,
            isMissingTailcatEndpoint: sessionStore.isMissingTailcatEndpoint,
            isNetworkUnavailable: sessionStore.isNetworkUnavailable,
            appTermination: appStore.connectionTermination,
            sessionTermination: sessionStore.connectionTermination,
            requiresRePairing: appStore.requiresRePairing,
            sessionErrorCategory: sessionStore.errorPresentation?.category,
            latestTailcatFailure: tailcat?.activeFailure(for: appStore.activeConnectionProfileID),
            networkEnvironment: tailcat?.currentNetworkEnvironment
        ) != nil
    }

    @ViewBuilder
    private func sessionListItems(
        presentationState: SessionListPresentationState,
        showsReconnectBanner: Bool,
        projection: SessionListProjectionSnapshot,
        tokens: ThemeTokens,
        isEmbeddedCompactScroll: Bool,
        showsEmptyState: Bool = true
    ) -> some View {
        if showsReconnectBanner {
            let banner = SessionListReconnectBannerContainer(
                presentationState: presentationState,
                tokens: tokens,
                onRetry: retrySessionList,
                onOpenConnection: onConnectComputer
            )
            if isEmbeddedCompactScroll {
                banner
                    .padding(.horizontal, 20)
                    .padding(.top, 2)
                    .padding(.bottom, 10)
            } else {
                banner
                    .listRowInsets(.init(top: 8, leading: 20, bottom: 4, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }

        if hasActiveFilters {
            let chip = activeFilterChip(tokens: tokens)
                .sessionListReadingWidth()
            if isEmbeddedCompactScroll {
                chip
                    .padding(.horizontal, 20)
                    .padding(.top, 4)
                    .padding(.bottom, ConversationMetrics.sectionSpacing)
            } else {
                chip
                    .listRowInsets(.init(top: 4, leading: 20, bottom: 8, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }

        if presentationState == .content {
            if !sessionStore.cachedPreviewSessionIDs.isEmpty {
                let previews = projection.visibleSessions.filter { sessionStore.isCachedPreviewSession($0.id) }
                if !previews.isEmpty {
                    SessionIndexCacheStatusBannerRow(
                        tokens: tokens,
                        isEmbeddedCompactScroll: isEmbeddedCompactScroll,
                        visiblePreviews: previews,
                        allowsRetry: !showsReconnectBanner && wideDirectoryKey == nil,
                        onRetry: triggerLibraryRefresh
                    )
                }
            }
            let familyPartition = projection.familyPartition
            let hasAttention = !familyPartition.attention.isEmpty
            let hasActive = !familyPartition.active.isEmpty
            let hasPinned = !familyPartition.pinned.isEmpty
            if hasAttention {
                sessionSection(
                    title: L10n.text("ui.needs_you"),
                    families: familyPartition.attention,
                    followsSection: false,
                    tokens: tokens,
                    projection: projection,
                    isEmbeddedCompactScroll: isEmbeddedCompactScroll
                )
            }

            if hasActive {
                sessionSection(
                    title: L10n.text("ui.in_progress"),
                    families: familyPartition.active,
                    followsSection: hasAttention,
                    tokens: tokens,
                    projection: projection,
                    isEmbeddedCompactScroll: isEmbeddedCompactScroll
                )
            }

            if hasPinned {
                sessionSection(
                    title: L10n.text("ui.pinned"),
                    families: familyPartition.pinned,
                    followsSection: hasAttention || hasActive,
                    tokens: tokens,
                    projection: projection,
                    isEmbeddedCompactScroll: isEmbeddedCompactScroll
                )
            }

            ForEach(familyPartition.historyGroups) { group in
                sessionSection(
                    title: dateBucketTitle(group.bucket),
                    families: group.families,
                    followsSection: hasAttention || hasActive || hasPinned || group.id != familyPartition.historyGroups.first?.id,
                    tokens: tokens,
                    projection: projection,
                    isEmbeddedCompactScroll: isEmbeddedCompactScroll
                )
            }
        } else if showsEmptyState, !presentationState.showsCenteredLoading {
            let unavailable = sessionListUnavailableContent(state: presentationState, tokens: tokens)
                .frame(maxWidth: .infinity)
            if isEmbeddedCompactScroll {
                unavailable
                    .padding(.horizontal, 20)
            } else {
                unavailable
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }

        if sessionStore.isSessionSearchActive, let notice = sessionStore.remoteSessionSearchNotice {
            let noticeView = Text(notice)
                .font(.caption)
                .foregroundStyle(tokens.secondaryText)
                .accessibilityIdentifier("sessions.search.partialFailure")
            if isEmbeddedCompactScroll {
                noticeView
                    .padding(.horizontal, 20)
                    .padding(.top, ConversationMetrics.sectionSpacing)
            } else {
                noticeView
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }

        // Gateway 过滤后当前页可能没有可见结果但仍给出 nextCursor，入口必须独立于空态展示。
        if sessionStore.isSessionSearchActive && sessionStore.sessionSearchHasMore {
            let loadMoreButton = Button {
                Task { await sessionStore.loadMoreSessionSearchResults() }
            } label: {
                HStack(spacing: 8) {
                    if sessionStore.isLoadingMoreSessionSearchResults {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "magnifyingglass")
                    }
                    Text(sessionStore.isLoadingMoreSessionSearchResults ? L10n.text("ui.searching_continues") : L10n.text("ui.continue_searching"))
                }
                .font(themeStore.uiFont(.footnote, weight: .medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .foregroundStyle(tokens.secondaryText)
            .disabled(sessionStore.isLoadingMoreSessionSearchResults)
            .accessibilityIdentifier("sessions.search.loadMore")

            if isEmbeddedCompactScroll {
                loadMoreButton
                    .padding(.horizontal, 20)
                    .padding(.top, ConversationMetrics.sectionSpacing)
            } else {
                loadMoreButton
                    .listRowInsets(.init(top: 4, leading: 20, bottom: 8, trailing: 20))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
    }

    @ViewBuilder
    private func sessionSection(
        title: String,
        families: [SessionFamily],
        followsSection: Bool,
        tokens: ThemeTokens,
        projection: SessionListProjectionSnapshot,
        isEmbeddedCompactScroll: Bool = false
    ) -> some View {
        if isEmbeddedCompactScroll {
            // 标题和每一行都是外层 LazyVStack 的子项，跨日期时只构建视口附近的行。
            Text(title)
                .pageSectionHeaderStyle()
                .accessibilityAddTraits(.isHeader)
                .padding(.leading, rowDensity.titleInset(showsRuntime: true))
                .padding(.horizontal, 20)
                .padding(.top, followsSection ? ConversationMetrics.sectionSpacing : 0)
                .padding(.bottom, 4)
                .sessionListReadingWidth()

            sessionRows(
                families,
                tokens: tokens,
                projection: projection,
                isEmbeddedCompactScroll: true
            )
        } else {
            Section {
                sessionRows(
                    families,
                    tokens: tokens,
                    projection: projection,
                    isEmbeddedCompactScroll: false
                )
            } header: {
                Text(title)
                    .pageSectionHeaderStyle()
                    .accessibilityAddTraits(.isHeader)
                    .padding(.leading, rowDensity.titleInset(showsRuntime: true))
                    .sessionListReadingWidth()
                    .listRowInsets(
                        .init(
                            top: 0,
                            leading: 20,
                            bottom: 0,
                            trailing: 20
                        )
                    )
            }
        }
    }

    @ViewBuilder
    private func sessionRows(
        _ families: [SessionFamily],
        tokens: ThemeTokens,
        projection: SessionListProjectionSnapshot,
        isEmbeddedCompactScroll: Bool = false
    ) -> some View {
        let isSearching = sessionStore.isSessionSearchActive
        let projectLabels = projection.projectLabels
        let displayTitles = projection.displayTitles
        let subtitles = projection.disambiguationSubtitles
        SessionHierarchyForEach(families: families, expansion: sessionStore.sessionHierarchyExpansion) { row, previous in
            let session = row.session
            let isSelected = session.id == highlightedSessionID
            let projectLabel = projectLabels[session.projectID]
            // 每节从首行重新标注项目，折叠后按可见顺序判断。选中行和搜索命中始终保留身份。
            let showsProject = isSelected || isSearching
                || SessionListPresentation.startsSidebarProjectGroup(for: session, previousSession: previous)
            let foregroundActivity = sessionStore.foregroundActivity(for: session.id)
            let actionState = SessionRowActionState(session: session, sessionStore: sessionStore)
            let isUnread = actionState.isUnread

            let baseRow = Button {
                dismissSessionSearchKeyboard()
                keyboardSelectionID = nil
                select(session)
            } label: {
                SessionIndexRow(
                    session: session,
                    foregroundActivity: foregroundActivity,
                    isCachedPreview: actionState.isCachedPreview,
                    isSelected: isSelected,
                    isPinned: actionState.isPinned,
                    isArchived: actionState.isArchived,
                    reminder: actionState.reminder,
                    isObserving: actionState.isObserving,
                    isUnread: isUnread,
                    density: rowDensity,
                    searchSnippet: sessionStore.sessionSearchSnippet(for: session.id),
                    projectIdentity: showsProject ? projectLabel : nil,
                    preparedTitle: displayTitles[session.id],
                    disambiguationSubtitle: subtitles[session.id],
                    leadingSlot: .geometricGlyph,
                    showsRuntimeBadge: effectiveRuntimeFilter.isAll,
                    // iPad 宽列保留普通摘要；窄屏仅在搜索命中或同名消歧时显示第二行。
                    showsSessionPreview: usesWideIPadRow,
                    currentDate: sessionStore.sessionListNow,
                    memberSlot: sessionStore.appStore.memberIndex.presentationSlot(for: session)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(SessionIndexRowButtonStyle(pressedFill: tokens.selectionFill))
            .hoverEffect(.highlight)
            .accessibilityElement(children: .combine)
            .accessibilityValue(
                SessionIndexRow.accessibilityValue(
                    status: actionState.displayStatus(foregroundActivity: foregroundActivity),
                    sessionStatus: session.status,
                    isUnread: isUnread,
                    showsNeutralHistoryStatus: false,
                    runtime: SessionRuntimePresentation.listAccessibilityTitle(for: session),
                    identity: "\(L10n.text("ui.project")) \(projectLabel ?? session.project)"
                )
            )
            .accessibilityIdentifier("sessions.row.\(session.id)")
            .sessionRowActions(
                state: actionState,
                hostScope: sessionStore.appStore.activeHostScope,
                onAction: handleSessionRowAction
            )
            .sessionHierarchyRow(row, expansion: sessionStore.sessionHierarchyExpansion, density: rowDensity)
            .sessionListReadingWidth()

            if isEmbeddedCompactScroll {
                baseRow
                    .padding(.horizontal, 20)
            } else {
                baseRow
                    .sessionRowSwipeActions(
                        state: actionState,
                        tokens: tokens,
                        onAction: handleSessionRowAction
                    )
                    .listRowInsets(
                        .init(
                            top: 0,
                            leading: 20,
                            bottom: 0,
                            trailing: 20
                        )
                    )
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
        }
    }

    private func handleSessionRowAction(_ action: SessionRowAction) {
        SessionRowActionDispatcher.perform(action, in: sessionStore) { destination in
            sessionActionPresenter.presentation = destination
        }
    }

    private var highlightedSessionID: SessionID? {
        keyboardSelectionID ?? sessionStore.selectedSessionID
    }

    private var orderedVisibleSessions: [AgentSession] {
        // 键盘事件发生在 body 求值之外，直接复用页面级投影缓存。
        let projection = resolvedProjection(now: sessionStore.sessionListNow())
        // 方向键顺序与屏幕上的行一致：收起的父会话跳过它的子会话。
        return SessionHierarchy.rows(
            projection.familyPartition.orderedFamilies,
            collapsedRootIDs: sessionStore.sessionHierarchyExpansion.collapsedRootIDs
        ).map(\.session)
    }

    private func handleListKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        switch keyPress.key {
        case .upArrow:
            moveKeyboardSelection(by: -1)
            return .handled
        case .downArrow:
            moveKeyboardSelection(by: 1)
            return .handled
        case .return:
            guard let session = keyboardSelectedSession ?? orderedVisibleSessions.first else {
                return .ignored
            }
            select(session)
            return .handled
        default:
            return .ignored
        }
    }

    private var keyboardSelectedSession: AgentSession? {
        guard let highlightedSessionID else { return nil }
        return orderedVisibleSessions.first { $0.id == highlightedSessionID }
    }

    private func moveKeyboardSelection(by offset: Int) {
        guard !orderedVisibleSessions.isEmpty else { return }
        let currentIndex = highlightedSessionID.flatMap { currentID in
            orderedVisibleSessions.firstIndex { $0.id == currentID }
        }
        let nextIndex: Int
        if let currentIndex {
            nextIndex = min(max(currentIndex + offset, 0), orderedVisibleSessions.count - 1)
        } else {
            nextIndex = offset < 0 ? orderedVisibleSessions.count - 1 : 0
        }
        keyboardSelectionID = orderedVisibleSessions[nextIndex].id
    }

    private var hasActiveFilters: Bool {
        if wideContext != nil {
            return effectiveSelectedStatus != .all
        }
        return effectiveSelectedWorkspaceID != "all" || effectiveSelectedStatus != .all
    }

    private var activeFilterTitle: String {
        var parts: [String] = []
        if effectiveSelectedWorkspaceID != "all",
           let project = sessionStore.sidebarProjects.first(where: { $0.id == effectiveSelectedWorkspaceID }) {
            parts.append(project.name)
        }
        if effectiveSelectedStatus != .all {
            parts.append(effectiveSelectedStatus.title)
        }
        return parts.joined(separator: " · ")
    }

    private func clearLibraryFilters() {
        selectedWorkspaceID = "all"
        selectedStatus = .all
        if wideContext?.isAllWorkspaces == true {
            wideContext?.browseScope.wrappedValue = .all
        }
        if compactSingleCanvasBridge?.workspaceFilterID != "all" {
            compactSingleCanvasBridge?.workspaceFilterID = "all"
        }
        if compactSingleCanvasBridge?.statusFilterRawValue != SessionLibraryStatusFilter.all.rawValue {
            compactSingleCanvasBridge?.statusFilterRawValue = SessionLibraryStatusFilter.all.rawValue
        }
    }

    private func triggerLibraryRefresh() {
        guard !appStore.hasNoConfiguredHost else { return }
        Task {
            await performLibraryRefresh()
        }
    }

    private func performLibraryRefresh() async {
        guard !appStore.hasNoConfiguredHost else { return }
        if let directoryKey = wideDirectoryKey {
            await workspacePages.reload(directoryKey, in: sessionStore)
            return
        }
        let workspaceID = effectiveSelectedWorkspaceID == "all" ? nil : effectiveSelectedWorkspaceID
        let runtime = effectiveRuntimeFilter.singleRuntimeChoice?.runtimeProvider
        let scope = appStore.activeHostScope
        let generation = sessionStore.sessionListGeneration
        // 列表重绘可能取消 SwiftUI 的 refreshable 任务。独立等待首屏或超时，仍由 Store 校验主机与代次。
        await Task { @MainActor [sessionStore] in
            guard sessionStore.appStore.activeHostScope == scope,
                  sessionStore.isCurrentSessionListRequest(generation) else { return }
            await sessionStore.refreshVisibleSessionLibrary(workspaceID: workspaceID, runtime: runtime)
        }.value
    }

    private func activeFilterChip(tokens: ThemeTokens) -> some View {
        HStack(spacing: 8) {
            Text(activeFilterTitle)
                .font(themeStore.uiFont(.caption, weight: .semibold))
                .lineLimit(1)

            Button {
                clearLibraryFilters()
            } label: {
                Image(systemName: "xmark")
                    .font(themeStore.uiFont(size: 9, weight: .bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("ui.clear"))
            .accessibilityIdentifier("sessions.filter.clear")
        }
        .foregroundStyle(tokens.secondaryText)
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(tokens.elevatedSurface, in: Capsule())
        .overlay {
            Capsule()
                .stroke(tokens.border.opacity(0.7), lineWidth: 0.5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dateBucketTitle(_ bucket: SessionHistoryDateBucket) -> String {
        switch bucket {
        case .today: L10n.text("ui.today")
        case .yesterday: L10n.text("ui.yesterday")
        case .thisWeek: L10n.text("ui.this_week")
        case .thisMonth: L10n.text("ui.this_month")
        case .earlier: L10n.text("ui.earlier")
        }
    }

    private enum FilterPlacement {
        case toolbar, besideSearch, inSearch
    }

    private func filterMenu(tokens: ThemeTokens, placement: FilterPlacement = .toolbar) -> some View {
        Menu {
            Button(action: triggerLibraryRefresh) {
                Label(L10n.text("ui.refresh_session_library"), systemImage: "arrow.clockwise")
            }

            if let project = wideContext?.selectedProject {
                Section(project.name) {
                    if let onOpenGitChanges = wideContext?.onOpenGitChanges {
                        Button { onOpenGitChanges(project) } label: {
                            Label(L10n.text("ui.git_changes"), systemImage: "doc.text.magnifyingglass")
                        }
                    }
                    if let onCustomize = wideContext?.onCustomizeWorkspaceIcon {
                        Button { onCustomize(project) } label: {
                            Label(L10n.text("ui.workspace_icon"), systemImage: "person.crop.square")
                        }
                    }
                    if let onRemove = wideContext?.onRemoveWorkspace {
                        Button(role: .destructive) { onRemove(project) } label: {
                            Label(L10n.text("ui.remove_directory"), systemImage: "xmark.circle")
                        }
                    }
                }
            }
            Section(L10n.text("ui.workspace")) {
                Button {
                    selectWorkspaceFilter("all")
                } label: {
                    Label(L10n.text("ui.all_workspaces"), systemImage: effectiveSelectedWorkspaceID == "all" ? "checkmark" : "folder")
                }
                ForEach(sessionStore.sidebarProjects) { project in
                    Button {
                        selectWorkspaceFilter(project.id)
                    } label: {
                        Label(project.name, systemImage: effectiveSelectedWorkspaceID == project.id ? "checkmark" : "folder")
                    }
                }
            }
            Section(L10n.text("ui.status")) {
                ForEach(SessionLibraryStatusFilter.allCases) { filter in
                    Button {
                        selectedStatus = filter
                    } label: {
                        Label(filter.title, systemImage: selectedStatus == filter ? "checkmark" : "line.3.horizontal.decrease.circle")
                    }
                }
            }
        } label: {
            let icon = WorkbenchChromeIcon(systemName: hasActiveFilters ? "line.3.horizontal.decrease.circle.fill" : "ellipsis")
                .foregroundStyle(hasActiveFilters ? tokens.accentText : tokens.secondaryText)
            switch placement {
            case .toolbar:
                icon.workbenchToolbarChromeCircle(tokens: tokens)
            case .besideSearch:
                icon.workbenchChromeCircle(tokens: tokens)
            case .inSearch:
                Image(systemName: hasActiveFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                    .font(themeStore.uiFont(size: 16, weight: .medium))
                    .foregroundStyle(hasActiveFilters ? tokens.accentText : tokens.conversationSecondaryText)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .accessibilityLabel(
            hasActiveFilters
                ? L10n.format("ui.value_value", L10n.text("ui.filter_sessions"), activeFilterTitle)
                : L10n.text("ui.filter_sessions")
        )
        .accessibilityIdentifier("sessions.filter")
    }

    private func presentNewSession(source: NewSessionPresentationSource?) {
        dismissSessionSearchKeyboard()
        if let onNewSession {
            onNewSession(source)
        } else {
            let preferred = WorkspaceSessionRuntimeChoice.resolvedPreferred(
                preferredRawValue: preferredRuntimeRawValue,
                enabledRawValue: enabledRuntimesRawValue
            )
            Task { await sessionStore.startNewSession(runtimeProvider: preferred.runtimeProvider) }
        }
    }

    private func select(_ session: AgentSession) {
        if let onSelectSession {
            onSelectSession(session)
        } else {
            Task { await sessionStore.selectSession(session) }
        }
    }

    private func dismissSessionSearchKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }
}

private struct SessionListRefreshTaskID: Equatable {
    let hostScope: HostScope
    let hasNoConfiguredHost: Bool
}

private struct WideWorkspaceScope: Equatable {
    let hostScope: HostScope
    let workspaceID: String
}

enum SessionListTopChromeLayout {
    static let phoneHeaderHorizontalPadding: CGFloat = 16
    static let phoneHeaderSpacing: CGFloat = 8
    static let phoneHeaderHeight: CGFloat = WorkspaceStripLayout.stripHeight
    static let phoneSearchFieldHeight: CGFloat = WorkbenchChromeIconMetrics.minimumHitTarget

    /// 部分旧版 iPadOS 的窄窗口也有系统底栏，只有 iPhone 将搜索和新建并排。
    static func usesPhoneSingleRowHeader(
        usesCompactNavigation: Bool,
        hasBottomTabBar: Bool,
        isPhone: Bool,
        isAccessibilityTextSize: Bool
    ) -> Bool {
        usesCompactNavigation && hasBottomTabBar && isPhone && !isAccessibilityTextSize
    }
}

private struct SessionSearchFieldChromeModifier: ViewModifier {
    let interfaceStyle: ThemeInterfaceStyle
    let tokens: ThemeTokens

    func body(content: Content) -> some View {
        if interfaceStyle == .glass {
            content.background(tokens.selectionFill.opacity(0.55), in: Capsule())
                .workbenchGlassSurface(
                    shape: Capsule(style: .continuous),
                    tokens: tokens,
                    interactive: false
                )
        } else {
            content
                .background(tokens.surface.opacity(0.74), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(tokens.border.opacity(0.52), lineWidth: 1)
                }
        }
    }
}

private extension View {
    /// 标题和行都按自己的可用宽度排版。List 仍铺满窗口，左右留白也能起手滚动。
    func sessionListReadingWidth() -> some View {
        frame(maxWidth: WorkspaceStripLayout.maxContentWidth - 40, alignment: .leading)
            .frame(maxWidth: .infinity)
    }
}

/// 手机详情盖住目录时保留原 List 和滚动位置。事件消费、加载和触感仍由外层处理。
struct SessionListRenderBoundary<Content: View>: View, Equatable {
    private let storeID: ObjectIdentifier
    private let scope: HostScope
    private let liveRevision: UUID?
    private let content: () -> Content

    init(store: SessionStore, scope: HostScope, covered: Bool, @ViewBuilder content: @escaping () -> Content) {
        storeID = ObjectIdentifier(store)
        self.scope = scope
        liveRevision = covered ? nil : UUID()
        self.content = content
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.liveRevision == rhs.liveRevision && lhs.scope == rhs.scope && lhs.storeID == rhs.storeID
    }

    var body: some View { content() }
}
