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
            return session.isRunning || members[session] != nil
        case .needsAttention:
            // 失败是否算「待你处理」与侧栏、工作区页同一判定（12 小时窗口，#546）。
            return session.status == SessionStatus.waitingForApproval.rawValue ||
                session.status == SessionStatus.waitingForInput.rawValue ||
                session.pendingApproval != nil ||
                session.pendingUserInput != nil ||
                SessionAttentionPolicy.needsAttention(session, now: now, members: members)
        case .history:
            return !session.isRunning && members[session] == nil
        }
    }
}

/// 会话生命周期是列表的第一层信息。保持输入顺序，只负责把仍在进行的任务和历史记录分开。
struct SessionListPartition: Equatable {
    let active: [AgentSession]
    let pinned: [AgentSession]
    let history: [AgentSession]

    init(active: [AgentSession], pinned: [AgentSession] = [], history: [AgentSession]) {
        self.active = active
        self.pinned = pinned
        self.history = history
    }

    init(sessions: [AgentSession]) {
        active = sessions.filter(\.isRunning)
        pinned = []
        history = sessions.filter { !$0.isRunning }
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

    /// 正文此刻自己就在表达"进行中"。设备入口据此让位，同一屏不出现两处转圈。
    /// 结论型状态（离线、失败、运行时不可用）不在其中——正文不表达它们。
    var showsInPlaceConnectionProgress: Bool {
        switch self {
        case .connecting, .loading:
            return true
        case .noHostConfigured, .content, .searching, .needsWorkspace, .noSessions, .noMatches,
             .networkUnavailable, .runtimeUnavailable, .loadFailed:
            return false
        }
    }

    /// 正文在等内容到达：用整页居中的加载圆环表达，而不是塞进列表第一行。
    /// 它和 `showsInPlaceConnectionProgress` 不是一回事——搜索中同样要居中等待，
    /// 但搜索不是连接进度，顶栏设备徽标照常出现。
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
struct SessionListCalendarDayBucket: Hashable {
    let calendarIdentifier: Calendar.Identifier
    let firstWeekday: Int
    let minimumDaysInFirstWeek: Int
    let timeZoneIdentifier: String
    let timeZoneSecondsFromGMT: Int
    let startOfDay: Date

    init(date: Date, calendar: Calendar) {
        let tz = calendar.timeZone
        self.calendarIdentifier = calendar.identifier
        self.firstWeekday = calendar.firstWeekday
        self.minimumDaysInFirstWeek = calendar.minimumDaysInFirstWeek
        self.timeZoneIdentifier = tz.identifier
        self.timeZoneSecondsFromGMT = tz.secondsFromGMT(for: date)
        // 日界线使用日历自己的绝对时刻，农历平月与闰月的同一日号也会落在不同日。
        self.startOfDay = calendar.startOfDay(for: date)
    }
}

struct SessionListProjectionSnapshot {
    let visibleSessions: [AgentSession]
    let projectLabels: [String: String]
    let familyPartition: SessionListFamilyPartition
    let displayedMembership: SessionListMembership
    let lifecycleInput: SessionListLifecycleInput
    /// 仅在 `lifecycleInput` 真实发生变化时单调递增，避免 `.onChange(of:)` 逐帧整数组 `Equatable` 比对。
    let lifecycleRevision: UInt64
}

/// 页面级引用型会话列表投影缓存：
/// - 保持引用类型存入 `@State`，避免撑大 `SessionListView` 值结构触及 `WorkbenchShellMetadataBudgetTests` 1024B 预算；
/// - 完整覆盖 Store 修订、主机范围、搜索词、工作区/状态筛选、未读/置顶、日历日桶、12h 失败到期窗与滚动期冻结 membership，
///   在无变更重算时 O(1) 复用 `visibleSessions`、`projectLabels`、`SessionListFamilyPartition` 与 `SessionListLifecycleInput`。
@MainActor
final class SessionListProjectionCache {
    private struct AttentionValidityWindow {
        let exactDate: Date?
        let lowerExclusive: Date?
        let upperExclusive: Date?

        func contains(_ date: Date) -> Bool {
            if let exactDate { return date == exactDate }
            if let lowerExclusive, date <= lowerExclusive { return false }
            if let upperExclusive, date >= upperExclusive { return false }
            return true
        }

        static func around(_ date: Date, transitionDates: [Date]) -> Self {
            var lower: Date?
            var upper: Date?
            for transition in transitionDates {
                if transition == date {
                    return Self(exactDate: date, lowerExclusive: nil, upperExclusive: nil)
                } else if transition < date {
                    if let currentLower = lower {
                        if transition > currentLower { lower = transition }
                    } else {
                        lower = transition
                    }
                } else {
                    if let currentUpper = upper {
                        if transition < currentUpper { upper = transition }
                    } else {
                        upper = transition
                    }
                }
            }
            return Self(exactDate: nil, lowerExclusive: lower, upperExclusive: upper)
        }
    }

    private struct CacheKey: Hashable {
        let sessionStoreID: ObjectIdentifier
        let members: MemberActivityGroups
        let storeRevisions: SessionLibraryProjectionRevisionSnapshot
        let rawSearchQuery: String
        let searchLanguage: AppLanguage?
        let selectedWorkspaceID: String
        let selectedStatus: SessionLibraryStatusFilter
        let usesWideIPadRow: Bool
        let visibleSessionID: SessionID?
        let dayBucket: SessionListCalendarDayBucket
    }

    private struct Entry {
        let key: CacheKey
        let coordinatorMembership: SessionListMembership?
        let attentionValidityWindow: AttentionValidityWindow
        let snapshot: SessionListProjectionSnapshot
    }

    private var cachedEntry: Entry?
    private var lastLifecycleInput: SessionListLifecycleInput?
    private var lifecycleRevision: UInt64 = 0
    private(set) var hitCount = 0
    private(set) var missCount = 0

    func snapshot(
        sessionStore: SessionStore,
        selectedWorkspaceID: String,
        selectedStatus: SessionLibraryStatusFilter,
        usesWideIPadRow: Bool,
        visibleSessionID: SessionID?,
        coordinatorMembership: SessionListMembership?,
        now: Date,
        calendar: Calendar
    ) -> SessionListProjectionSnapshot {
        let storeRevisions = sessionStore.sessionLibraryProjectionRevisionSnapshot()
        let dayBucket = SessionListCalendarDayBucket(date: now, calendar: calendar)
        let members = sessionStore.appStore.memberIndex.groups
        let key = CacheKey(
            sessionStoreID: ObjectIdentifier(sessionStore),
            members: members,
            storeRevisions: storeRevisions,
            rawSearchQuery: sessionStore.sessionSearchQuery,
            searchLanguage: storeRevisions.normalizedSearchQuery.isEmpty ? nil : AppLanguage.stored(),
            selectedWorkspaceID: selectedWorkspaceID,
            selectedStatus: selectedStatus,
            usesWideIPadRow: usesWideIPadRow,
            visibleSessionID: visibleSessionID,
            dayBucket: dayBucket
        )

        if let entry = cachedEntry,
           entry.key == key,
           entry.coordinatorMembership == coordinatorMembership,
           entry.attentionValidityWindow.contains(now) {
            hitCount &+= 1
            return entry.snapshot
        }

        missCount &+= 1
        let workspaceScoped = sessionStore.sessionLibrarySessions(workspaceID: selectedWorkspaceID)
        let visibleSessions: [AgentSession]
        let attentionValidityWindow: AttentionValidityWindow
        if selectedStatus == .all {
            visibleSessions = workspaceScoped
            attentionValidityWindow = AttentionValidityWindow(
                exactDate: nil,
                lowerExclusive: nil,
                upperExclusive: nil
            )
        } else {
            visibleSessions = workspaceScoped.filter { selectedStatus.includes($0, now: now, members: members) }
            if selectedStatus == .needsAttention {
                let failedTransitionDates: [Date] = workspaceScoped.compactMap { session in
                    guard session.activityState == .failed else { return nil }
                    return SessionIndexStore.orderingDate(for: session)
                        .addingTimeInterval(SessionAttentionPolicy.failedAttentionWindow)
                }
                attentionValidityWindow = AttentionValidityWindow.around(
                    now,
                    transitionDates: failedTransitionDates
                )
            } else {
                attentionValidityWindow = AttentionValidityWindow(
                    exactDate: nil,
                    lowerExclusive: nil,
                    upperExclusive: nil
                )
            }
        }

        let projectLabels = SessionListPresentation.sessionLibraryProjectLabels(
            visibleSessions: visibleSessions,
            workspaces: sessionStore.recentWorkspaces,
            selectedWorkspaceID: selectedWorkspaceID,
            usesWideIPadRow: usesWideIPadRow
        )

        let latestMembership = SessionListMembership(
            activeIDs: visibleSessions.filter { $0.isRunning || members[$0] != nil }.map(\.id),
            historyIDs: visibleSessions.filter { !$0.isRunning && members[$0] == nil }.map(\.id)
        )
        let membership = coordinatorMembership ?? latestMembership
        var latestByID: [SessionID: AgentSession] = [:]
        latestByID.reserveCapacity(visibleSessions.count)
        for session in visibleSessions {
            latestByID[session.id] = session
        }
        let history = membership.historyIDs.compactMap { latestByID[$0] }
        let pinned = history.filter { sessionStore.isSessionPinned($0.id) }
        let sessionPartition = SessionListPartition(
            active: membership.activeIDs.compactMap { latestByID[$0] },
            pinned: pinned,
            history: history.filter { !sessionStore.isSessionPinned($0.id) }
        )
        let familyPartition = SessionListFamilyPartition(
            sessionPartition,
            now: now,
            calendar: calendar
        )

        let lifecycleInput = SessionListLifecycleInput(
            membership: latestMembership,
            // Haptic 不跟随搜索和筛选结果裁剪，否则切换筛选会把同一终态误当成新事件。
            feedbackObservations: sessionStore.sessions.map { session in
                SessionLifecycleObservation(
                    session: session,
                    foregroundActivity: sessionStore.foregroundActivity(for: session.id),
                    isVisible: session.id == visibleSessionID
                )
            },
            context: SessionListLifecycleContext(
                profileID: storeRevisions.hostScope.profileID,
                workspaceID: selectedWorkspaceID,
                statusFilterID: selectedStatus.id,
                searchQuery: sessionStore.sessionSearchQuery
            )
        )
        if lastLifecycleInput != lifecycleInput {
            lastLifecycleInput = lifecycleInput
            lifecycleRevision &+= 1
        }

        let snapshot = SessionListProjectionSnapshot(
            visibleSessions: visibleSessions,
            projectLabels: projectLabels,
            familyPartition: familyPartition,
            displayedMembership: membership,
            lifecycleInput: lifecycleInput,
            lifecycleRevision: lifecycleRevision
        )
        cachedEntry = Entry(
            key: key,
            coordinatorMembership: coordinatorMembership,
            attentionValidityWindow: attentionValidityWindow,
            snapshot: snapshot
        )
        return snapshot
    }
}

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
    var manageConnections: (() -> Void)?
    var onConnectComputer: (() -> Void)?
    var prefersTableDensity = false
    var usesCompactNavigation = false
    /// 用户此刻停在详情里的会话。紧凑布局下列表仍在 Tab 里常驻，电脑端的一轮在这个会话结束时照常震动（#905）。
    var visibleSessionID: SessionID?
    var bottomContentMargin: CGFloat = 16
    var newSessionPresentationNamespace: Namespace.ID?

    init(
        allSessionsRequestID: Binding<UUID?> = .constant(nil),
        onNewSession: ((NewSessionPresentationSource?) -> Void)? = nil,
        onSelectSession: ((AgentSession) -> Void)? = nil,
        onOpenWorkspaces: (() -> Void)? = nil,
        manageConnections: (() -> Void)? = nil,
        onConnectComputer: (() -> Void)? = nil,
        prefersTableDensity: Bool = false,
        usesCompactNavigation: Bool = false,
        visibleSessionID: SessionID? = nil,
        bottomContentMargin: CGFloat = 16,
        newSessionPresentationNamespace: Namespace.ID? = nil
    ) {
        _allSessionsRequestID = allSessionsRequestID
        self.onNewSession = onNewSession
        self.onSelectSession = onSelectSession
        self.onOpenWorkspaces = onOpenWorkspaces
        self.manageConnections = manageConnections
        self.onConnectComputer = onConnectComputer
        self.prefersTableDensity = prefersTableDensity
        self.usesCompactNavigation = usesCompactNavigation
        self.visibleSessionID = visibleSessionID
        self.bottomContentMargin = bottomContentMargin
        self.newSessionPresentationNamespace = newSessionPresentationNamespace
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        // 同一轮 body 与无变更重算均复用页面级引用型投影缓存，避免每次切 Tab 或无关发布
        // 触发全库 filter / sort / 日期分桶与生命周期观测数组重建。
        let projection = resolvedProjection(now: Date())
        let visibleSessions = projection.visibleSessions
        let projectLabels = projection.projectLabels
        let familyPartition = projection.familyPartition
        let lifecycleInput = projection.lifecycleInput
        let presentationState = makePresentationState(hasVisibleSessions: !visibleSessions.isEmpty)
        let showsSessionChrome = presentationState != .noHostConfigured
        let fabClearance = WorkspaceSessionFabMetrics.viewportInset(
            isFloating: showsSessionChrome && !hasBottomTabBar,
            density: usesCompactNavigation ? .compact : rowDensity,
            insets: fabInsets
        )
        let showsToolbarSearchField = showsSessionChrome && !usesCompactNavigation && !dynamicTypeSize.isAccessibilitySize
        // 紧凑 iPad 在独立设备 Tab 管理连接。即便不传设备入口，搜索和筛选也能共用一行。
        let usesTabletHeader = showsSessionChrome && usesCompactNavigation && !hasBottomTabBar
            && !dynamicTypeSize.isAccessibilitySize
        let usesPhoneSingleRowHeader = showsSessionChrome && SessionListTopChromeLayout.usesPhoneSingleRowHeader(
            usesCompactNavigation: usesCompactNavigation,
            hasBottomTabBar: hasBottomTabBar,
            hasHostSwitcher: manageConnections != nil,
            isAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize
        )

        let usesSingleRowHeader = usesPhoneSingleRowHeader || usesTabletHeader
        VStack(spacing: 0) {
            // 紧凑 iPad 与工作区一样让顶栏参与首帧排版。列表从搜索栏下方开始，
            // 切回 Tab 时无需先从窗口顶端绘制，再靠滚动视图补齐顶部 inset。
            if usesTabletHeader {
                sessionSingleRowHeader(tokens: tokens, presentationState: presentationState)
            }
            if presentationState == .noHostConfigured {
                UnpairedHostEmptyStateView(
                    context: .sessions,
                    bottomContentMargin: bottomContentMargin,
                    onConnectComputer: onConnectComputer ?? manageConnections
                )
            } else {
                SessionListRenderBoundary(
                    store: sessionStore,
                    scope: appStore.activeHostScope,
                    covered: usesCompactNavigation && UIDevice.current.userInterfaceIdiom == .phone
                        && visibleSessionID != nil
                ) {
                    List {
                        if hasActiveFilters {
                            activeFilterChip(tokens: tokens)
                                .sessionListReadingWidth()
                                .listRowInsets(.init(top: 4, leading: 20, bottom: 8, trailing: 20))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                        }

                        if presentationState == .content {
                            if !familyPartition.active.isEmpty {
                                sessionSection(
                                    title: L10n.text("ui.in_progress"),
                                    families: familyPartition.active,
                                    tokens: tokens,
                                    projectLabels: projectLabels
                                )
                            }

                            if !familyPartition.pinned.isEmpty {
                                sessionSection(
                                    title: L10n.text("ui.pinned"),
                                    families: familyPartition.pinned,
                                    tokens: tokens,
                                    projectLabels: projectLabels
                                )
                            }

                            ForEach(familyPartition.historyGroups) { group in
                                sessionSection(
                                    title: dateBucketTitle(group.bucket),
                                    families: group.families,
                                    tokens: tokens,
                                    projectLabels: projectLabels
                                )
                            }
                        } else if !presentationState.showsCenteredLoading {
                            sessionListUnavailableContent(state: presentationState, tokens: tokens)
                                .frame(maxWidth: .infinity)
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }

                        if sessionStore.isSessionSearchActive, let notice = sessionStore.remoteSessionSearchNotice {
                            Text(notice)
                                .font(.caption)
                                .foregroundStyle(tokens.secondaryText)
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                                .accessibilityIdentifier("sessions.search.partialFailure")
                        }

                        // Gateway 过滤后当前页可能没有可见结果但仍给出 nextCursor，入口必须独立于空态展示。
                        if sessionStore.isSessionSearchActive && sessionStore.sessionSearchHasMore {
                            Button {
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
                            .listRowInsets(.init(top: 4, leading: 20, bottom: 8, trailing: 20))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                        }
                    }
                }
                .equatable()
                .listStyle(.plain)
                .listSectionSpacing(ConversationMetrics.sectionSpacing)
                // 最新设计把日期恢复成轻量粘性标题，正文保持完全扁平；行距与分隔线由行组件统一控制。
                .listRowSpacing(0)
                .scrollContentBackground(.hidden)
                // 与侧栏 gutter、会话画布同底，宽屏下三块相邻面不出现同亮度色差。
                .workbenchClearBottomScrollEdge()
                // 只有按钮真的浮在内容之上时才多让一段，最后一条会话才能滚到按钮之上被读到。
                .contentMargins(
                    .bottom,
                    bottomContentMargin
                        + (hasBottomTabBar || fabClearance > 0 ? 0 : WorkspaceSessionFabMetrics.contentBottomAllowance),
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
                .focusable()
                .focused($hasListKeyboardFocus)
                .onKeyPress(keys: [.upArrow, .downArrow, .return]) { keyPress in
                    handleListKeyPress(keyPress)
                }
                .onScrollPhaseChange { _, newPhase in
                    lifecycleCoordinator.setScrollPhase(
                        newPhase,
                        latestMembership: lifecycleInput.membership
                    )
                }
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
        .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
        // 与工作区页共用浮层边距；bottomContentMargin 仅给可滚动内容留位。
        .overlay(alignment: .bottomTrailing) {
            if showsSessionChrome && !hasBottomTabBar {
                newSessionFab(tokens: tokens)
                    .padding(fabInsets)
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(usesSingleRowHeader ? .hidden : .automatic, for: .navigationBar)
        // iPhone 常规字号合为单行三件式悬浮栏（设备 + 搜索胶囊 + 新建），与工作区页、详情页同高对齐；
        // 其余紧凑/大字号场景保留独立搜索行。iOS 26 玻璃态下外层保持透明，让滚过的会话自然折射。
        .safeAreaInset(edge: .top, spacing: 0) {
            if usesPhoneSingleRowHeader {
                let usesLiquidGlassInset = WorkbenchGlassChromeStyle.resolve(
                    interfaceStyle: interfaceStyle,
                    reduceTransparency: reduceTransparency,
                    increasedContrast: colorSchemeContrast == .increased,
                    supportsLiquidGlass: WorkbenchGlassChromeStyle.supportsSystemLiquidGlass
                ) == .liquidGlass
                sessionSingleRowHeader(
                    tokens: tokens,
                    presentationState: presentationState
                )
                .background(usesLiquidGlassInset ? Color.clear : tokens.workbenchCanvasBackground)
            } else if showsSessionChrome && !usesTabletHeader && !showsToolbarSearchField {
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
            sessionListCenteredLoading(state: presentationState)
        }
        .toolbar {
            if !usesSingleRowHeader {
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
                if let manageConnections {
                    workbenchChromeToolbarItem(placement: .topBarLeading) {
                        HostSwitcherMenu(
                            presentation: .toolbar,
                            // 列表正文已经在讲"正在连接/正在加载"，顶栏不再叠第二枚转圈。
                            suppressesProgressBadge: presentationState.showsInPlaceConnectionProgress,
                            manageConnections: manageConnections
                        )
                        .workbenchToolbarChromeCircle(tokens: tokens)
                        .simultaneousGesture(
                            TapGesture().onEnded { dismissSessionSearchKeyboard() }
                        )
                    }
                    // 顶栏按钮各自独立，用固定间隔把磨砂圆之间的距离钉死。
                    if #available(iOS 26.0, *) {
                        ToolbarSpacer(.fixed, placement: .topBarLeading)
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
                sessionStore.updateNativeHarnessDirectoryVisibility(
                    isListVisible: true,
                    isForeground: scenePhase == .active
                )
            }
        }
        .onDisappear {
            nativeDirectoryVisibility.isVisible = false
            sessionStore.updateNativeHarnessDirectoryVisibility(
                isListVisible: false,
                isForeground: false
            )
        }
        .onChange(of: allSessionsRequestID, initial: true) { _, requestID in
            guard requestID != nil else { return }
            selectedWorkspaceID = "all"
            selectedStatus = .all
            sessionStore.sessionSearchQuery = ""
            // 请求只消费一次；宽屏返回列表重建时，不能再次清除用户后续设置的筛选。
            allSessionsRequestID = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if appStore.hasNoConfiguredHost {
                sessionStore.stopNativeHarnessDirectory()
            } else {
                let isListVisible = nativeDirectoryVisibility.isVisible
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
            } else if nativeDirectoryVisibility.isVisible {
                sessionStore.updateNativeHarnessDirectoryVisibility(
                    isListVisible: true,
                    isForeground: scenePhase == .active
                )
            }
        }
        .onChange(of: projection.lifecycleRevision) { _, _ in
            synchronizeLifecycle(lifecycleInput)
        }
    }

    /// 单行顶栏共用设备切换和搜索。右侧按平台保留新建或筛选。
    private func sessionSingleRowHeader(
        tokens: ThemeTokens,
        presentationState: SessionListPresentationState
    ) -> some View {
        HStack(spacing: SessionListTopChromeLayout.phoneHeaderSpacing) {
            if let manageConnections {
                HostSwitcherMenu(
                    presentation: .toolbar,
                    suppressesProgressBadge: presentationState.showsInPlaceConnectionProgress,
                    manageConnections: manageConnections
                )
                .workbenchChromeCircle(tokens: tokens)
                .simultaneousGesture(
                    TapGesture().onEnded { dismissSessionSearchKeyboard() }
                )
            }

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
        .frame(height: SessionListTopChromeLayout.phoneHeaderHeight)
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

    /// 会话搜索框。宽屏放在顶栏（定宽），紧凑布局铺满列表上方或嵌在单行三件式顶栏中间（`fillsWidth`）。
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

    private func resolvedProjection(now: Date) -> SessionListProjectionSnapshot {
        projectionCache.snapshot(
            sessionStore: sessionStore,
            selectedWorkspaceID: selectedWorkspaceID,
            selectedStatus: selectedStatus,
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
            isLoading: sessionStore.isLoading,
            isSearching: sessionStore.isSessionSearchActive && sessionStore.isSearchingRemoteSessionResults,
            isFiltering: sessionStore.isSessionSearchActive || selectedWorkspaceID != "all" || selectedStatus != .all,
            isNetworkUnavailable: sessionStore.isNetworkUnavailable,
            errorMessage: sessionStore.userFacingErrorMessage,
            connectionStatus: appStore.connectionStatus,
            hasLoadedWorkspaceCatalog: sessionStore.loadedWorkspaceCatalogScope == appStore.activeHostScope,
            isEstablishingConnection: sessionStore.isEstablishingConnection,
            awaitsInitialSessionLibrary: selectedWorkspaceID == "all"
                && !skipsInitialLibraryGate
                && !sessionStore.recentWorkspaces.isEmpty
                && !sessionStore.settledInitialSessionLibraryProfileIDs.contains(appStore.activeHostScope.profileID)
        )
    }

    /// 整页居中的等待态。铺在列表与顶部搜索框之上（而不是列表行里），
    /// 圆环中心才对准屏幕正中，并与工作区页的连接过渡落在同一点。
    @ViewBuilder
    private func sessionListCenteredLoading(state: SessionListPresentationState) -> some View {
        switch state {
        case .connecting:
            ConnectionWarmUpView()
        case .loading:
            LoadingStateView(message: L10n.text("ui.loading_sessions"))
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
                onConnectComputer: onConnectComputer ?? manageConnections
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
        case .networkUnavailable:
            sessionFailureContent(
                title: L10n.text("ui.network_is_unavailable"),
                message: L10n.text("ui.the_network_is_unavailable_and_synchronization_has_been"),
                systemImage: "wifi.slash",
                tokens: tokens
            )
        case .runtimeUnavailable(let message):
            sessionFailureContent(
                title: L10n.text("ui.session_runtime_unavailable"),
                message: message,
                systemImage: "exclamationmark.triangle",
                tokens: tokens
            )
        case .loadFailed(let message):
            sessionFailureContent(
                title: L10n.text("ui.session_loading_failed"),
                message: message,
                systemImage: "exclamationmark.triangle",
                tokens: tokens
            )
        }
    }

    private func sessionFailureContent(
        title: String,
        message: String,
        systemImage: String,
        tokens: ThemeTokens
    ) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            Text(message)
        } actions: {
            Button(L10n.text("ui.try_again"), action: retrySessionList)
                .buttonStyle(.borderedProminent)
                .foregroundStyle(tokens.primaryActionForeground)
                .controlSize(.large)
                .tint(tokens.primaryAction)
                .accessibilityIdentifier("sessions.empty.retry")
        }
        .accessibilityIdentifier("sessions.empty.failure")
    }

    private func retrySessionList() {
        guard !appStore.hasNoConfiguredHost else { return }
        Task {
            await appStore.preflightConnection()
            await sessionStore.refreshSelectedProjectSessions(showLoading: false)
            await sessionStore.refreshSessionLibraryIndex(authoritative: true)
        }
    }

    @ViewBuilder
    private func sessionSection(
        title: String,
        families: [SessionFamily],
        tokens: ThemeTokens,
        projectLabels: [String: String]
    ) -> some View {
        Section {
            sessionRows(
                families,
                tokens: tokens,
                projectLabels: projectLabels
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

    @ViewBuilder
    private func sessionRows(
        _ families: [SessionFamily],
        tokens: ThemeTokens,
        projectLabels: [String: String]
    ) -> some View {
        let isSearching = sessionStore.isSessionSearchActive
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

            Button {
                dismissSessionSearchKeyboard()
                keyboardSelectionID = nil
                select(session)
            } label: {
                SessionIndexRow(
                    session: session,
                    foregroundActivity: foregroundActivity,
                    isSelected: isSelected,
                    isPinned: actionState.isPinned,
                    isArchived: actionState.isArchived,
                    reminder: actionState.reminder,
                    isObserving: actionState.isObserving,
                    isUnread: isUnread,
                    density: rowDensity,
                    searchSnippet: sessionStore.sessionSearchSnippet(for: session.id),
                    projectIdentity: showsProject ? projectLabel : nil,
                    leadingSlot: .runtimeIcon,
                    // iPad 宽列保留普通摘要；窄屏只在搜索命中时显示第二行。
                    showsSessionPreview: usesWideIPadRow,
                    memberSlot: sessionStore.appStore.memberIndex.presentationSlot(for: session)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(SessionIndexRowButtonStyle(pressedFill: tokens.selectionFill))
            .hoverEffect(.highlight)
            .accessibilityElement(children: .combine)
            .accessibilityValue(
                SessionIndexRow.accessibilityValue(
                    status: session.displayStatus(foregroundActivity: foregroundActivity),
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
            .sessionHierarchyRow(
                row,
                expansion: sessionStore.sessionHierarchyExpansion,
                guideX: rowDensity.horizontalPadding + rowDensity.stateGutterWidth / 2,
                contentInset: rowDensity.horizontalPadding + SessionIndexRowDensity.runtimeIconInset
            )
            .sessionListReadingWidth()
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
        let projection = resolvedProjection(now: Date())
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
        selectedWorkspaceID != "all" || selectedStatus != .all
    }

    private var activeFilterTitle: String {
        var parts: [String] = []
        if selectedWorkspaceID != "all",
           let project = sessionStore.sidebarProjects.first(where: { $0.id == selectedWorkspaceID }) {
            parts.append(project.name)
        }
        if selectedStatus != .all {
            parts.append(selectedStatus.title)
        }
        return parts.joined(separator: " · ")
    }

    private func activeFilterChip(tokens: ThemeTokens) -> some View {
        HStack(spacing: 8) {
            Text(activeFilterTitle)
                .font(themeStore.uiFont(.caption, weight: .semibold))
                .lineLimit(1)

            Button {
                selectedWorkspaceID = "all"
                selectedStatus = .all
            } label: {
                Image(systemName: "xmark")
                    .font(themeStore.uiFont(size: 9, weight: .bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("ui.clear"))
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
            Button {
                guard !appStore.hasNoConfiguredHost else { return }
                Task {
                    // 先刷新用户当前上下文，让可见运行态尽快收敛；跨工作区全局发现随后继续。
                    // 后者可能包含多 Runtime / 多页扫描，不应成为“点刷新后看见变化”的首个门槛。
                    await sessionStore.refreshSelectedProjectSessions(showLoading: false)
                    await sessionStore.refreshSessionLibraryIndex(authoritative: true)
                }
            } label: {
                Label(L10n.text("ui.refresh_session_library"), systemImage: "arrow.clockwise")
            }

            Section(L10n.text("ui.workspace")) {
                Button {
                    selectedWorkspaceID = "all"
                } label: {
                    Label(L10n.text("ui.all_workspaces"), systemImage: selectedWorkspaceID == "all" ? "checkmark" : "folder")
                }
                ForEach(sessionStore.sidebarProjects) { project in
                    Button {
                        selectedWorkspaceID = project.id
                    } label: {
                        Label(project.name, systemImage: selectedWorkspaceID == project.id ? "checkmark" : "folder")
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

private enum SessionReviewScope: String, CaseIterable, Identifiable {
    case uncommittedChanges
    case baseBranch
    case commit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .uncommittedChanges: return L10n.text("ui.changes_not_committed")
        case .baseBranch: return L10n.text("ui.relative_base_branch")
        case .commit: return L10n.text("ui.specify_submission")
        }
    }

    var systemImage: String {
        switch self {
        case .uncommittedChanges: return "pencil.and.list.clipboard"
        case .baseBranch: return "arrow.triangle.branch"
        case .commit: return "point.topleft.down.to.point.bottomright.curvepath"
        }
    }
}

struct SessionReviewSheet: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let session: AgentSession
    let hostScope: HostScope
    @State private var scope: SessionReviewScope = .uncommittedChanges
    @State private var baseBranch = ""
    @State private var commitSHA = ""
    @State private var isSubmitting = false
    @State private var submissionError: String?

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        NavigationStack {
            Form {
                Section(L10n.text("ui.review_goals")) {
                    Picker(L10n.text("ui.target_type"), selection: $scope) {
                        ForEach(SessionReviewScope.allCases) { option in
                            Label(option.title, systemImage: option.systemImage)
                                .tag(option)
                        }
                    }
                    .pickerStyle(.inline)
                }

                switch scope {
                case .uncommittedChanges:
                    Section {
                        Label(L10n.text("ui.review_all_uncommitted_changes_in_the_current_workspace"), systemImage: "info.circle")
                            .foregroundStyle(tokens.secondaryText)
                    }
                case .baseBranch:
                    Section {
                        TextField(L10n.text("ui.for_example_main"), text: $baseBranch)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .onSubmit(submit)
                            .accessibilityIdentifier("sessions.review.baseBranch")
                    } header: {
                        Text(L10n.text("ui.base_branch"))
                    } footer: {
                        Text(normalizedBaseBranch.isEmpty ? L10n.text("ui.please_enter_a_non_empty_branch_name") : L10n.format("ui.the_current_branch_will_be_reviewed_for_differences", normalizedBaseBranch))
                            .foregroundStyle(normalizedBaseBranch.isEmpty ? tokens.warning : tokens.tertiaryText)
                    }
                case .commit:
                    Section {
                        TextField(L10n.text("ui.commit_sha"), text: $commitSHA)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .onSubmit(submit)
                            .accessibilityIdentifier("sessions.review.commit")
                    } header: {
                        Text(L10n.text("ui.submit"))
                    } footer: {
                        Text(normalizedCommitSHA.isEmpty ? L10n.text("ui.please_enter_a_non_empty_commit_sha") : L10n.format("ui.only_submission_value_will_be_reviewed", normalizedCommitSHA))
                            .foregroundStyle(normalizedCommitSHA.isEmpty ? tokens.warning : tokens.tertiaryText)
                    }
                }

                Section {
                    Label(L10n.text("ui.review_is_always_executed_within_the_current_session"), systemImage: "lock.shield")
                        .foregroundStyle(tokens.tertiaryText)
                }

                if let submissionError {
                    Section {
                        Label(submissionError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(tokens.warning)
                    }
                }
            }
            .font(themeStore.uiFont(.body))
            .scrollContentBackground(.hidden)
            .background(tokens.background)
            .navigationTitle(L10n.text("ui.start_code_review"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.cancel")) { dismiss() }
                        .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: submit) {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text(L10n.text("ui.start"))
                        }
                    }
                    .disabled(isSubmitting || session.isRunning || normalizedTarget == nil)
                    .accessibilityIdentifier("sessions.review.submit")
                }
            }
        }
        .tint(tokens.primaryAction)
        .interactiveDismissDisabled(isSubmitting)
        .presentationDetents([.medium, .large])
    }

    private var normalizedBaseBranch: String {
        baseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedCommitSHA: String {
        commitSHA.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedTarget: CodexAppServerReviewTarget? {
        switch scope {
        case .uncommittedChanges:
            return .uncommittedChanges
        case .baseBranch:
            guard !normalizedBaseBranch.isEmpty else { return nil }
            return .baseBranch(normalizedBaseBranch)
        case .commit:
            guard !normalizedCommitSHA.isEmpty else { return nil }
            return .commit(sha: normalizedCommitSHA)
        }
    }

    private func submit() {
        guard !isSubmitting, !session.isRunning, let target = normalizedTarget,
              sessionStore.isSessionActionHostCurrent(hostScope) else { return }
        isSubmitting = true
        submissionError = nil
        Task {
            let didStart = await sessionStore.startReview(session, target: target, hostScope: hostScope)
            guard sessionStore.isSessionActionHostCurrent(hostScope) else { return }
            isSubmitting = false
            if didStart {
                dismiss()
            } else {
                submissionError = sessionStore.statusMessage ?? L10n.text("ui.review_failed_to_start_please_try_again_later")
                // 失败原因已在弹窗内展示，收起顶部同一条提示，关掉弹窗后不再重复出现。
                sessionStore.dismissOperationFeedback()
            }
        }
    }
}

struct SessionRenameSheet: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @Environment(\.dismiss) private var dismiss

    let session: AgentSession
    let hostScope: HostScope
    @State private var name: String
    @State private var isSaving = false
    /// 最近一次保存失败的原因。就地展示并保留输入，「保存」即重试入口（#508）。
    @State private var failure: OperationFeedback?

    init(session: AgentSession, hostScope: HostScope) {
        self.session = session
        self.hostScope = hostScope
        _name = State(initialValue: session.title)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(L10n.text("ui.enter_name"), text: $name)
                        .textInputAutocapitalization(.sentences)
                        .submitLabel(.done)
                        .onSubmit(save)
                } header: {
                    Text(L10n.text("ui.session_name"))
                } footer: {
                    if let failure {
                        OperationFailureFootnote(feedback: failure)
                    }
                }
            }
            .onChange(of: name) { _, _ in
                failure = nil
            }
            .navigationTitle(L10n.text("ui.rename_session"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.cancel")) { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? L10n.text("ui.saving_6644f061") : L10n.text("ui.save"), action: save)
                        .disabled(isSaving || normalizedName.isEmpty || normalizedName == session.title)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var normalizedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save() {
        let name = normalizedName
        guard !isSaving, !name.isEmpty, sessionStore.isSessionActionHostCurrent(hostScope) else { return }
        isSaving = true
        Task {
            let outcome = await sessionStore.renameSessionOutcome(session, name: name, hostScope: hostScope)
            guard sessionStore.isSessionActionHostCurrent(hostScope) else { return }
            isSaving = false
            switch outcome {
            case .renamed:
                dismiss()
            case .cancelled:
                break
            case .failed(let failure):
                // 弹窗挡住了顶部提示：原因改在输入框下方展示，并收起被遮住的那一条，避免关闭后重复弹出。
                self.failure = failure
                sessionStore.dismissOperationFeedback(id: failure.id)
                AccessibilityNotification.Announcement(failure.message).post()
            }
        }
    }
}

enum SessionListTopChromeLayout {
    static let phoneHeaderHorizontalPadding: CGFloat = 16
    static let phoneHeaderSpacing: CGFloat = 8
    static let phoneHeaderHeight: CGFloat = WorkspaceStripLayout.stripHeight
    static let phoneSearchFieldHeight: CGFloat = WorkbenchChromeIconMetrics.minimumHitTarget

    /// iPhone 常规字号下将顶栏与搜索合为极简单行三件式（设备 + 搜索胶囊 + 新建），
    /// 去除空导航栏与右上角筛选按钮；iPad / 宽屏与 AX 超大字号保持原布局。
    static func usesPhoneSingleRowHeader(
        usesCompactNavigation: Bool,
        hasBottomTabBar: Bool,
        hasHostSwitcher: Bool,
        isAccessibilityTextSize: Bool
    ) -> Bool {
        usesCompactNavigation && hasBottomTabBar && hasHostSwitcher && !isAccessibilityTextSize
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
