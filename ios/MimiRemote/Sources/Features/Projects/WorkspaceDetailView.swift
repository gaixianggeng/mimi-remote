import Combine
import SwiftUI

private struct WorkspaceOpenAllSessionsKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// 紧凑导航没有侧栏，首帧可直接借用工作台已知的容器宽度。
    @Entry var compactWorkspaceWidth: CGFloat? = nil
    @Entry var workspaceSessionRowsCovered = false

    var workspaceOpenAllSessions: (() -> Void)? {
        get { self[WorkspaceOpenAllSessionsKey.self] }
        set { self[WorkspaceOpenAllSessionsKey.self] = newValue }
    }
}

enum WorkspaceSessionLoadState: Equatable {
    case idle
    case loading
    case loaded
    case failed(String)

    var isLoading: Bool {
        self == .loading
    }
}

enum WorkspaceDetailRowDensityPolicy {
    /// 仅在容器宽度为正时解析是否满足宽表阈值，避免 0 宽首帧或微小抖动反复写回 `@State`。
    static func measuredPrefersTable(forContainerWidth width: CGFloat) -> Bool? {
        guard width > 0 else { return nil }
        return width >= SessionIndexRowDensity.tableWidthThreshold
    }

    static func resolved(
        measuredPrefersTable: Bool?,
        initialWidth: CGFloat? = nil,
        hasCompactTabBar: Bool,
        dynamicTypeSize: DynamicTypeSize
    ) -> SessionIndexRowDensity {
        let initialTable = initialWidth.flatMap { Self.measuredPrefersTable(forContainerWidth: $0) }
        return SessionIndexRowDensity.resolved(
            prefersTable: measuredPrefersTable ?? initialTable ?? !hasCompactTabBar,
            dynamicTypeSize: dynamicTypeSize
        )
    }
}

/// 工作区详情页 12 小时分界与失败会话到期日历桶：
/// 按 `(calendar, timeZone)` 捕捉日历/时区变化与当前 12h 半日桶，并配合精确到期边界区间，
/// 确保跨过任意 12h 边界时精准失效，窗口内直接复用缓存分组结果。
struct WorkspaceDetailTimeBucket: Hashable {
    let calendarIdentifier: Calendar.Identifier
    let timeZoneIdentifier: String
    let timeZoneSecondsFromGMT: Int
    let halfDayIndex: Int64

    init(date: Date, calendar: Calendar, timeZone: TimeZone) {
        self.calendarIdentifier = calendar.identifier
        self.timeZoneIdentifier = timeZone.identifier
        self.timeZoneSecondsFromGMT = timeZone.secondsFromGMT(for: date)
        let localSeconds = date.timeIntervalSince1970 + TimeInterval(self.timeZoneSecondsFromGMT)
        self.halfDayIndex = Int64(floor(localSeconds / WorkspaceSessionAgeBoundary.staleInterval))
    }
}

struct WorkspaceDetailGroupingSnapshot {
    // 缓存命中沿用同一版。跨过 12 小时边界、成员归属或未读变化都会重建快照。
    let revision = UUID()
    let sections: [SessionFamilySection<WorkspaceSessionGroup>]
    let sectionCountsByGroup: [WorkspaceSessionGroup: Int]
    let identityFallback: SessionIndexRowIdentityFallback
    let recentFirstStaleIndex: Int?
    let nextAttentionExpiry: Date?
}

/// 工作区详情页分组、派生家族、身份回退列与 12h 分界线缓存。
@MainActor
final class WorkspaceDetailGroupingCache {
    private struct TimeValidityWindow {
        let exactDate: Date?
        let lowerExclusive: Date?
        let upperExclusive: Date?

        func contains(_ date: Date) -> Bool {
            if let exactDate {
                return date == exactDate
            }
            if let lowerExclusive, date <= lowerExclusive {
                return false
            }
            if let upperExclusive, date >= upperExclusive {
                return false
            }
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

    private struct Entry {
        let sessions: [AgentSession]
        let sessionsBaseAddress: UnsafeRawPointer?
        let members: MemberActivityGroups
        let pinnedSessionIDs: Set<SessionID>
        let unreadHistorySessionIDs: Set<SessionID>
        let attentionTimeBucket: WorkspaceDetailTimeBucket
        let boundaryTimeBucket: WorkspaceDetailTimeBucket
        let attentionValidityWindow: TimeValidityWindow
        let boundaryValidityWindow: TimeValidityWindow
        let snapshot: WorkspaceDetailGroupingSnapshot
    }

    private var cachedEntry: Entry?
    private(set) var hitCount = 0
    private(set) var missCount = 0

    func nextAttentionExpiry(
        for recentSessions: [AgentSession],
        now: Date,
        calendar: Calendar,
        timeZone: TimeZone
    ) -> Date? {
        let currentAddress = Self.bufferAddress(of: recentSessions)
        let bucket = WorkspaceDetailTimeBucket(date: now, calendar: calendar, timeZone: timeZone)
        if let entry = cachedEntry,
           entry.attentionTimeBucket == bucket,
           entry.attentionValidityWindow.contains(now),
           Self.sessionsMatch(
               current: recentSessions,
               currentAddress: currentAddress,
               cached: entry.sessions,
               cachedAddress: entry.sessionsBaseAddress
           ) {
            return entry.snapshot.nextAttentionExpiry
        }
        return SessionAttentionPolicy.nextExpiry(in: recentSessions, now: now)
    }

    func snapshot(
        recentSessions: [AgentSession],
        pinnedSessionIDs: Set<SessionID>,
        unreadHistorySessionIDs: Set<SessionID>,
        attentionNow: Date,
        boundaryNow: Date,
        calendar: Calendar,
        timeZone: TimeZone,
        members: MemberActivityGroups = .init()
    ) -> WorkspaceDetailGroupingSnapshot {
        let attentionBucket = WorkspaceDetailTimeBucket(
            date: attentionNow,
            calendar: calendar,
            timeZone: timeZone
        )
        let boundaryBucket = WorkspaceDetailTimeBucket(
            date: boundaryNow,
            calendar: calendar,
            timeZone: timeZone
        )
        let currentAddress = Self.bufferAddress(of: recentSessions)

        if let entry = cachedEntry,
           entry.attentionTimeBucket == attentionBucket,
           entry.members == members,
           entry.boundaryTimeBucket == boundaryBucket,
           entry.attentionValidityWindow.contains(attentionNow),
           entry.boundaryValidityWindow.contains(boundaryNow),
           entry.pinnedSessionIDs == pinnedSessionIDs,
           entry.unreadHistorySessionIDs == unreadHistorySessionIDs,
           Self.sessionsMatch(
               current: recentSessions,
               currentAddress: currentAddress,
               cached: entry.sessions,
               cachedAddress: entry.sessionsBaseAddress
           ) {
            hitCount &+= 1
            return entry.snapshot
        }

        missCount &+= 1
        let grouped = Dictionary(grouping: recentSessions) { session in
            WorkspaceSessionGroup.of(session, now: attentionNow, members: members)
        }
        let sections = SessionHierarchy.sectionedFamilies(
            WorkspaceSessionGroup.orderedPopulatedGroups(from: Set(grouped.keys))
                .map { (key: $0, sessions: grouped[$0] ?? []) }
        )
        var sectionCountsByGroup: [WorkspaceSessionGroup: Int] = [:]
        sectionCountsByGroup.reserveCapacity(sections.count)
        for section in sections {
            let group = section.key
            sectionCountsByGroup[group] = section.families
                .flatMap(\.members)
                .filter { WorkspaceSessionGroup.of($0, now: attentionNow, members: members) == group }
                .count
        }
        let identityFallback = SessionListPresentation.workspaceIdentityFallback(among: recentSessions)
        let recentFamilies = sections.first(where: { $0.key == .recent })?.families ?? []
        let recentFirstStaleIndex = WorkspaceSessionAgeBoundary.firstStaleIndex(
            in: recentFamilies.map(\.leader),
            excludingSessionIDs: pinnedSessionIDs,
            now: boundaryNow
        )
        let nextAttentionExpiry = SessionAttentionPolicy.nextExpiry(
            in: recentSessions,
            now: attentionNow
        )

        let failedTransitionDates: [Date] = recentSessions.compactMap { session in
            guard session.activityState == .failed else { return nil }
            return SessionIndexStore.orderingDate(for: session)
                .addingTimeInterval(SessionAttentionPolicy.failedAttentionWindow)
        }
        let staleTransitionDates: [Date] = recentFamilies.compactMap { family in
            guard !pinnedSessionIDs.contains(family.leader.id) else { return nil }
            return SessionIndexStore.orderingDate(for: family.leader)
                .addingTimeInterval(WorkspaceSessionAgeBoundary.staleInterval)
        }

        let snapshot = WorkspaceDetailGroupingSnapshot(
            sections: sections,
            sectionCountsByGroup: sectionCountsByGroup,
            identityFallback: identityFallback,
            recentFirstStaleIndex: recentFirstStaleIndex,
            nextAttentionExpiry: nextAttentionExpiry
        )
        let retainedSessions = recentSessions
        cachedEntry = Entry(
            sessions: retainedSessions,
            sessionsBaseAddress: Self.bufferAddress(of: retainedSessions),
            members: members,
            pinnedSessionIDs: pinnedSessionIDs,
            unreadHistorySessionIDs: unreadHistorySessionIDs,
            attentionTimeBucket: attentionBucket,
            boundaryTimeBucket: boundaryBucket,
            attentionValidityWindow: TimeValidityWindow.around(
                attentionNow,
                transitionDates: failedTransitionDates
            ),
            boundaryValidityWindow: TimeValidityWindow.around(
                boundaryNow,
                transitionDates: staleTransitionDates
            ),
            snapshot: snapshot
        )
        return snapshot
    }

    private static func bufferAddress(of sessions: [AgentSession]) -> UnsafeRawPointer? {
        guard !sessions.isEmpty else { return nil }
        return sessions.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
    }

    private static func sessionsMatch(
        current: [AgentSession],
        currentAddress: UnsafeRawPointer?,
        cached: [AgentSession],
        cachedAddress: UnsafeRawPointer?
    ) -> Bool {
        guard current.count == cached.count else { return false }
        if current.isEmpty || currentAddress == cachedAddress {
            return true
        }
        return current == cached
    }
}

/// 翻页时父级的选择、请求状态和工具栏可以连续变化。列表只依赖分组、布局与页内状态；
/// 直接观察 Store，置顶、归档、前台活动与菜单即使不改变分组也会更新。
private struct WorkspaceSessionSections<Content: View>: View, Equatable {
    struct Input: Equatable {
        let revision: UUID
        let storeID: ObjectIdentifier
        let host: HostScope
        let scope: WorkspaceSessionBrowseScope
        let density: SessionIndexRowDensity
        let tokens: ThemeTokens
        let actionFontSize: CGFloat
        let calendar: Calendar
        let locale: Locale
        let timeZone: TimeZone
        let canLoadMore: Bool
        let isLoadingMore: Bool
        let isWorkspaceSearchActive: Bool
        let searchQuery: String
        let remoteSearchRevision: UInt64
    }

    @Environment(\.workspaceSessionRowsCovered) private var covered
    @ObservedObject var store: SessionStore
    @ObservedObject var appStore: AppStore
    @ObservedObject var themeStore: ThemeStore
    let input: Input
    @ViewBuilder let content: () -> Content

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.input == rhs.input
    }

    var body: some View {
        // Store 的独立发布也要遵循详情覆盖时冻结列表、返回时恢复刷新的规则。
        SessionListRenderBoundary(store: store, scope: input.host, covered: covered, content: content)
            .equatable()
    }
}

private enum WorkspaceSessionListAction {
    case open(AgentSession)
    case loadMore
}

struct WorkspaceDetailView<StatusLine: View>: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @Environment(\.workbenchBottomChromeClearance) private var bottomChromeClearance
    @Environment(\.workbenchHasCompactTabBar) private var hasCompactTabBar
    @Environment(\.compactWorkspaceWidth) private var compactWorkspaceWidth
    @Environment(\.workspaceSessionFabInsets) private var fabInsets
    @Environment(\.workbenchHasBottomTabBar) private var hasBottomTabBar
    @Environment(\.workspaceSessionRowsCovered) private var workspaceSessionRowsCovered
    @Environment(\.workspaceOpenAllSessions) private var openAllSessions
    @Environment(\.compactSingleCanvasEmbedded) private var isCompactSingleCanvasEmbedded
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
    private var enabledRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
    @ScaledMetric(relativeTo: .footnote) private var compactActionFontSize: CGFloat = 13
    @State private var isLoadingMoreSessions = false
    @StateObject private var sessionActionPresenter = SessionActionSheetPresenter()
    /// 容器有实测值后优先使用，跨过 600pt 阈值才更新。
    @State private var measuredPrefersTableDensity: Bool?
    @State private var groupingCache = WorkspaceDetailGroupingCache()
    // 复用分组视图时，由外层页面用当前的导航和分页回调处理点击。
    @State private var listActions = PassthroughSubject<WorkspaceSessionListAction, Never>()

    let statusLine: StatusLine
    let showsStatusLine: Bool
    /// 宽屏下 Runtime 筛选器由胶囊行承载，这里整条内容头部都不画。
    let showsInlineRuntimePicker: Bool
    let recentSessions: [AgentSession]
    let unreadHistorySessionIDs: Set<SessionID>
    let sessionLoadState: WorkspaceSessionLoadState
    let hasInitialSessionContent: Bool
    let canLoadMoreSessions: Bool
    @Binding var browseScope: WorkspaceSessionBrowseScope
    var preferredRuntime: WorkspaceSessionRuntimeChoice = .codex
    let confirmedRuntimeProviders: Set<String>
    var runtimeDiagnostic: RuntimeChannelDiagnostic? = nil
    var mergedCompleteness: WorkspaceMergedCompleteness? = nil
    var mergedPartialNotice: WorkspaceMergedPartialNotice? = nil
    var hasAttemptedLoad: Bool = false
    let onRetryUnavailable: (WorkspaceSessionRuntimeChoice) async -> Bool
    let currentDate: () -> Date
    let onRefreshSessions: () -> Void
    let onLoadMoreSessions: () async -> Void
    let onStartSession: (WorkspaceSessionRuntimeChoice) -> Void
    let onOpenSession: (AgentSession) -> Void
    var bottomContentMargin: CGFloat? = nil
    var workspaceID: String? = nil

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    /// 紧凑单画布单项目页仅在 `sessionStore.isSessionSearchActive == true` 时接入统一搜索通道，
    /// 常态严格短路走 `recentSessions` 与既有 `WorkspaceDetailGroupingCache`。
    private var isWorkspaceSearchActive: Bool {
        isCompactSingleCanvasEmbedded && workspaceID != nil && sessionStore.isSessionSearchActive
    }

    static func workspaceSearchSessions(
        allWorkspaceSessions: [AgentSession],
        browseScope: WorkspaceSessionBrowseScope
    ) -> [AgentSession] {
        switch browseScope {
        case .all:
            return allWorkspaceSessions
        case let .single(choice):
            return allWorkspaceSessions.filter {
                SessionStore.normalizedRuntimeProvider($0.runtimeProvider ?? $0.source) == choice.runtimeProvider
            }
        }
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        // 与会话页使用同一条可用宽度规则；工作区不能再按页面身份选择另一套行密度。
        // 阈值由 SessionIndexRowDensity 单独持有，并通过 `.onGeometryChange` 仅在跨阈值时更新，
        // 移除外层冗余 `GeometryReader` 避免分页容器引入额外布局通道。
        let rowDensity = WorkspaceDetailRowDensityPolicy.resolved(
            measuredPrefersTable: measuredPrefersTableDensity,
            initialWidth: measuredPrefersTableDensity == nil ? compactWorkspaceWidth : nil,
            hasCompactTabBar: hasCompactTabBar,
            dynamicTypeSize: dynamicTypeSize
        )

        // 方案 B 紧凑单画布由底部三段浮栏统一承载新建入口，彻底隐藏旧右下角浮起 `+` 按钮。
        let showsFloatingNewSessionButton = !hasBottomTabBar && !isCompactSingleCanvasEmbedded
        let fabClearance = WorkspaceSessionFabMetrics.viewportInset(
            isFloating: showsFloatingNewSessionButton,
            density: rowDensity,
            insets: fabInsets
        )
        let resolvedBottomContentMargin = WorkspaceBottomContentMarginPolicy.resolvedMargin(
            explicitMargin: bottomContentMargin,
            hasCompactTabBar: hasCompactTabBar,
            hasBottomTabBar: hasBottomTabBar,
            environmentClearance: bottomChromeClearance,
            includesFloatingActionButtonAllowance: showsFloatingNewSessionButton && fabClearance == 0
        )

        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // 详情覆盖时保留滚动容器与上次呈现。返回时用最新的分组、未读和分页状态重建。
                SessionListRenderBoundary(
                    store: sessionStore,
                    scope: sessionStore.appStore.activeHostScope,
                    covered: workspaceSessionRowsCovered
                ) {
                    recentSessionsSection(rowDensity: rowDensity, tokens: tokens)
                }
                .equatable()
            }
            .padding(
                .horizontal,
                hasCompactTabBar
                    ? WorkbenchPageLayout.compactPadding
                    : WorkbenchPageLayout.regularPadding
            )
            // 手机顶部项目条与 Runtime 筛选器属于同一组，紧凑单画布在移除旧顶栏后留出 10pt 呼吸间距确保零裁切。
            // 宽屏没有第二条筛选行，仍保留原来的内容起始留白。
            .padding(.top, isCompactSingleCanvasEmbedded ? 10 : (hasCompactTabBar ? 8 : 16))
            .frame(maxWidth: WorkspaceStripLayout.maxContentWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scrollDismissesKeyboard(.interactively)
        .onGeometryChange(for: Bool?.self) { proxy in
            WorkspaceDetailRowDensityPolicy.measuredPrefersTable(forContainerWidth: proxy.size.width)
        } action: { newPrefersTable in
            guard let newPrefersTable, measuredPrefersTableDensity != newPrefersTable else { return }
            measuredPrefersTableDensity = newPrefersTable
        }
        // 与会话页、设置页共用同一套 scrollContent 底部留白规则（#1108）：
        // 紧凑单画布由外层 `.safeAreaInset(edge: .bottom)` 承接三段浮栏，此处只留常规呼吸边距。
        .contentMargins(.bottom, resolvedBottomContentMargin, for: .scrollContent)
        .scrollIndicators(.hidden)
        .padding(.bottom, fabClearance)
        .background(
            tokens.workbenchCanvasBackground.ignoresSafeArea(
                edges: isCompactSingleCanvasEmbedded ? .bottom : .all
            )
        )
        // 底部浮起的按钮与三段玻璃浮栏自己就是玻璃，关掉全宽柔化边缘避免雾带；
        // 紧凑单画布同步关掉顶部自动 edge effect，防止首行助手筛选条顶部被遮挡裁切。
        .workbenchCompactSingleCanvasScrollEdges(isEmbedded: isCompactSingleCanvasEmbedded)
        // 叠在 ScrollView 之外，否则会跟着内容一起滚走。
        // 宽屏 iPad 保留右下角浮起新建按钮；紧凑单画布已收拢到底部三段浮栏。
        .overlay(alignment: .bottomTrailing) {
            if showsFloatingNewSessionButton {
                newSessionButton(tokens: tokens)
                    .padding(fabInsets)
            }
        }
        .onReceive(listActions) { action in
            switch action {
            case .open(let session):
                if isCompactSingleCanvasEmbedded {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder),
                        to: nil,
                        from: nil,
                        for: nil
                    )
                }
                onOpenSession(session)
            case .loadMore:
                guard !isLoadingMoreSessions else { return }
                isLoadingMoreSessions = true
                Task {
                    await onLoadMoreSessions()
                    isLoadingMoreSessions = false
                }
            }
        }
        .sessionActionSheets(
            presentation: $sessionActionPresenter.presentation,
            appStore: sessionStore.appStore
        )
    }

    /// 失败会话在「待你处理」里只留 12 小时；页面一直开着时，在最早到期的那一刻重算一次分组，
    /// 不做每分钟刷新（#546 评审）。
    private func recentSessionsSection(
        rowDensity: SessionIndexRowDensity,
        tokens: ThemeTokens
    ) -> some View {
        let isSearchingWorkspace = isWorkspaceSearchActive
        let displayedSessions: [AgentSession]
        if isSearchingWorkspace, let workspaceID {
            displayedSessions = Self.workspaceSearchSessions(
                allWorkspaceSessions: sessionStore.sessionLibrarySessions(workspaceID: workspaceID),
                browseScope: browseScope
            )
        } else {
            displayedSessions = recentSessions
        }
        let refreshDates = groupingCache.nextAttentionExpiry(
            for: displayedSessions,
            now: Date(),
            calendar: calendar,
            timeZone: timeZone
        )
        .map { [$0.addingTimeInterval(1)] } ?? []
        return TimelineView(.explicit(refreshDates)) { _ in
            recentSessionsSectionContent(
                displayedSessions: displayedSessions,
                isSearchingWorkspace: isSearchingWorkspace,
                rowDensity: rowDensity,
                tokens: tokens,
                now: Date()
            )
        }
    }

    private func recentSessionsSectionContent(
        displayedSessions: [AgentSession],
        isSearchingWorkspace: Bool,
        rowDensity: SessionIndexRowDensity,
        tokens: ThemeTokens,
        now: Date
    ) -> some View {
        // 分组、派生家族、身份回退与 12h 分界统一经页面级缓存计算；
        // 输入未变化时直接命中缓存，避免每次 body 重算重复遍历与排序。
        let groupToken = WorkspaceSwipeSignpost.beginDetailGrouping(count: displayedSessions.count)
        let grouping = groupingCache.snapshot(
            recentSessions: displayedSessions,
            pinnedSessionIDs: sessionStore.pinnedSessionIDs,
            unreadHistorySessionIDs: unreadHistorySessionIDs,
            attentionNow: now,
            boundaryNow: currentDate(),
            calendar: calendar,
            timeZone: timeZone,
            members: sessionStore.appStore.memberIndex.groups
        )
        let sections = grouping.sections
        WorkspaceSwipeSignpost.endDetailGrouping(groupToken, sections: sections.count)

        return VStack(alignment: .leading, spacing: 8) {
            if !showsInlineRuntimePicker {
                recentSessionsHeader(tokens: tokens)
                    .padding(.leading, rowDensity.horizontalPadding - SessionIndexRowDensity.compact.horizontalPadding)
            }

            // 工作区状态紧贴第一条会话行，与列表共用左右内边距：
            // 它是这个列表的说明文字，夹在筛选行上方会重新读成悬空的元数据。
            if showsStatusLine {
                statusLine
                    .padding(.bottom, 2)
            }

            if CompactSingleCanvasPolicy.showsDirectoryScopeRow(
                isCodexSingleRuntime: browseScope.singleRuntimeChoice == .codex,
                hasOpenAllSessionsAction: openAllSessions != nil,
                isCompactSingleCanvasEmbedded: isCompactSingleCanvasEmbedded
            ), let openAllSessions {
                WorkspaceDirectoryScopeRow(isPad: isPad, openAllSessions: openAllSessions)
                    .padding(.horizontal, isPad ? rowDensity.horizontalPadding : 0)
            }

            if !isSearchingWorkspace {
                if browseScope.isAll, let mergedPartialNotice, !mergedPartialNotice.isEmpty, !recentSessions.isEmpty {
                    mergedPartialNoticeBanner(mergedPartialNotice, tokens: tokens)
                } else if !browseScope.isAll, let runtimeDiagnostic, !recentSessions.isEmpty {
                    runtimeDiagnosticBanner(runtimeDiagnostic, tokens: tokens)
                }
            }

            if isSearchingWorkspace {
                if displayedSessions.isEmpty {
                    if sessionStore.isSearchingRemoteSessionResults {
                        LoadingStateView(message: L10n.text("ui.searching_historical_conversations"))
                            .frame(maxWidth: .infinity, minHeight: 150)
                            .accessibilityIdentifier("workspace.search.initialLoading")
                    } else {
                        ContentUnavailableView {
                            Label(L10n.text("ui.no_matching_session"), systemImage: "magnifyingglass")
                        } description: {
                            Text(L10n.text("ui.try_changing_keywords_or_filter_conditions"))
                        }
                        .frame(maxWidth: .infinity, minHeight: 150)
                        .accessibilityIdentifier("workspace.search.noMatches")
                    }
                } else {
                    let remoteSearchRevision = sessionStore
                        .sessionLibraryProjectionRevisionSnapshot()
                        .remoteSessionSearchResultsRevision
                    WorkspaceSessionSections(
                        store: sessionStore,
                        appStore: sessionStore.appStore,
                        themeStore: themeStore,
                        input: .init(
                            revision: grouping.revision,
                            storeID: ObjectIdentifier(sessionStore),
                            host: sessionStore.appStore.activeHostScope,
                            scope: browseScope,
                            density: rowDensity,
                            tokens: tokens,
                            actionFontSize: compactActionFontSize,
                            calendar: calendar,
                            locale: locale,
                            timeZone: timeZone,
                            canLoadMore: false,
                            isLoadingMore: false,
                            isWorkspaceSearchActive: true,
                            searchQuery: sessionStore.sessionSearchQuery,
                            remoteSearchRevision: remoteSearchRevision
                        )
                    ) {
                        groupedSessionSections(
                            grouping: grouping,
                            isSearchingWorkspace: true,
                            rowDensity: rowDensity,
                            tokens: tokens
                        )
                    }
                    .equatable()
                }

                if let notice = sessionStore.remoteSessionSearchNotice {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(tokens.secondaryText)
                        .padding(.horizontal, rowDensity.horizontalPadding)
                        .padding(.top, 4)
                        .accessibilityIdentifier("workspace.search.partialFailure")
                }

                if sessionStore.sessionSearchHasMore {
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
                            Text(
                                sessionStore.isLoadingMoreSessionSearchResults
                                    ? L10n.text("ui.searching_continues")
                                    : L10n.text("ui.continue_searching")
                            )
                        }
                        .font(themeStore.uiFont(.footnote, weight: .medium))
                        .foregroundStyle(tokens.secondaryText)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(sessionStore.isLoadingMoreSessionSearchResults)
                    .accessibilityIdentifier("workspace.search.loadMore")
                }
            } else if sessionLoadState.isLoading, !hasInitialSessionContent {
                // 首屏窗口还没凑满：稳定显示骨架屏，避免切换时先渲染欠填的半截列表再逐批变多。
                recentSessionPlaceholders(rowDensity: rowDensity, tokens: tokens)
            } else if browseScope.isAll, recentSessions.isEmpty, mergedCompleteness == .allUnavailable {
                ContentUnavailableView {
                    Label(
                        L10n.text("ui.workspace_merged_all_unavailable_title"),
                        systemImage: "exclamationmark.triangle"
                    )
                } description: {
                    Text(L10n.text("ui.workspace_merged_all_unavailable_message"))
                } actions: {
                    Button(L10n.text("ui.reload"), action: onRefreshSessions)
                }
                .frame(maxWidth: .infinity, minHeight: 150)
                .accessibilityIdentifier("workspace.mergedAllUnavailable")
            } else if browseScope.isAll, recentSessions.isEmpty, mergedCompleteness == .cachedPreview {
                if hasAttemptedLoad {
                    ContentUnavailableView {
                        Label(
                            L10n.text("ui.unable_to_load_session"),
                            systemImage: "arrow.clockwise"
                        )
                    } actions: {
                        Button(L10n.text("ui.reload"), action: onRefreshSessions)
                    }
                    .frame(maxWidth: .infinity, minHeight: 150)
                    .accessibilityIdentifier("workspace.mergedCachedPreviewRetry")
                } else {
                    recentSessionPlaceholders(rowDensity: rowDensity, tokens: tokens)
                }
            } else if browseScope.isAll,
                      recentSessions.isEmpty,
                      mergedCompleteness != .completeExhausted,
                      let mergedPartialNotice,
                      !mergedPartialNotice.isEmpty {
                // M10 空态铁律：存在真实不可用或降级通道时绝不误显「暂无会话」，展示明确诊断与重试入口。
                ContentUnavailableView {
                    Label(
                        L10n.text("ui.workspace_merged_partial_empty_title"),
                        systemImage: "exclamationmark.triangle"
                    )
                } description: {
                    Text(mergedPartialNotice.localizedMessage)
                } actions: {
                    Button(L10n.text("ui.reload"), action: onRefreshSessions)
                }
                .frame(maxWidth: .infinity, minHeight: 150)
                .accessibilityIdentifier("workspace.mergedPartialEmpty")
            } else if !browseScope.isAll, recentSessions.isEmpty, let runtimeDiagnostic {
                ContentUnavailableView {
                    Label(runtimeDiagnostic.localizedTitle, systemImage: "exclamationmark.triangle")
                } description: {
                    Text(runtimeDiagnostic.localizedMessage)
                } actions: {
                    Button(L10n.text("ui.reload"), action: onRefreshSessions)
                }
                .frame(maxWidth: .infinity, minHeight: 150)
                .accessibilityIdentifier("workspace.runtimeDiagnostic")
            } else if recentSessions.isEmpty, case .failed(let message) = sessionLoadState {
                ContentUnavailableView {
                    Label(L10n.text("ui.unable_to_load_session"), systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button(L10n.text("ui.reload"), action: onRefreshSessions)
                }
                // 空态是这段列表的替身，不是另一个模块；列表已经不套卡，它也不该套。
                .frame(maxWidth: .infinity, minHeight: 150)
            } else if recentSessions.isEmpty {
                ContentUnavailableView(L10n.text("ui.no_sessions_yet"), systemImage: "bubble.left.and.bubble.right", description: Text(L10n.text("ui.after_a_new_session_is_created_in_this")))
                    .frame(maxWidth: .infinity, minHeight: 150)
            } else {
                WorkspaceSessionSections(
                    store: sessionStore,
                    appStore: sessionStore.appStore,
                    themeStore: themeStore,
                    input: .init(
                        revision: grouping.revision,
                        storeID: ObjectIdentifier(sessionStore),
                        host: sessionStore.appStore.activeHostScope,
                        scope: browseScope,
                        density: rowDensity,
                        tokens: tokens,
                        actionFontSize: compactActionFontSize,
                        calendar: calendar,
                        locale: locale,
                        timeZone: timeZone,
                        canLoadMore: canLoadMoreSessions,
                        isLoadingMore: isLoadingMoreSessions,
                        isWorkspaceSearchActive: false,
                        searchQuery: "",
                        remoteSearchRevision: 0
                    )
                ) {
                    groupedSessionSections(
                        grouping: grouping,
                        isSearchingWorkspace: false,
                        rowDensity: rowDensity,
                        tokens: tokens
                    )
                }
                .equatable()
            }
        }
    }

    /// iPad 通过行尾日期区分会话时间，保留状态分组，近期会话连续排列。
    /// 分段本身取代了原来那条“运行中 · 刚刚活跃”摘要——它只描述第一条，却读起来像在描述整个列表。
    @ViewBuilder
    private func groupedSessionSections(
        grouping: WorkspaceDetailGroupingSnapshot,
        isSearchingWorkspace: Bool,
        rowDensity: SessionIndexRowDensity,
        tokens: ThemeTokens
    ) -> some View {
        let sections = grouping.sections
        // 给唯一的一个分组加标题是纯噪声：窄屏由筛选行充当它的标题，宽屏由胶囊行承担身份。
        // 出现「需要处理 / 正在运行」等多个分段时，标题才真正在区分内容。
        let showsSectionHeaders = sections.count > 1
        let identityFallback = grouping.identityFallback
        let firstSectionKey = sections.first?.key
        let lastSectionKey = sections.last?.key

        // 使用单一扁平 `LazyVStack(spacing: 0)` 承载所有分段标题、12h 分界线、会话行与加载更多入口，
        // 避免嵌套懒加载容器引发滚动高度跳变，同时按需 materialize 视口内会话行。
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(sections) { section in
                let group = section.key
                if showsSectionHeaders {
                    // 计数只由 VoiceOver 朗读，随家族一起带进来的父子不计入。
                    let count = grouping.sectionCountsByGroup[group] ?? 0
                    sectionHeader(group.title, rowDensity: rowDensity, isFirst: group == firstSectionKey)
                        .accessibilityLabel(sessionCountAccessibilityLabel(for: group, count: count))
                }
                sessionGroupBody(
                    group,
                    families: section.families,
                    firstStaleIndex: group == .recent ? grouping.recentFirstStaleIndex : nil,
                    identityFallback: identityFallback,
                    showsLoadMore: !isSearchingWorkspace && group == lastSectionKey,
                    isSearchingWorkspace: isSearchingWorkspace,
                    rowDensity: rowDensity,
                    tokens: tokens
                )
            }
        }
    }

    private func sectionHeader(
        _ title: String,
        rowDensity: SessionIndexRowDensity,
        isFirst: Bool = false
    ) -> some View {
        Text(title)
            .pageSectionHeaderStyle()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(WorkspaceSessionRowMetrics.sectionHeaderInsets(
                rowDensity: rowDensity,
                showsRuntime: browseScope.isAll,
                isPhone: UIDevice.current.userInterfaceIdiom == .phone,
                isFirst: isFirst
            ))
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func sessionGroupBody(
        _ group: WorkspaceSessionGroup,
        families: [SessionFamily],
        firstStaleIndex: Int?,
        identityFallback: SessionIndexRowIdentityFallback,
        showsLoadMore: Bool,
        isSearchingWorkspace: Bool,
        rowDensity: SessionIndexRowDensity,
        tokens: ThemeTokens
    ) -> some View {
        // 分界线的意义是「上面是新的、下面是旧的」。最新一条就已超过 12 小时时上半边是空的，
        // 它会退化成悬在列表顶部的标题，被读成整段列表的名字；此时不再分界。
        if !isPad, let firstStaleIndex,
           WorkspaceSessionAgeBoundary.showsBoundary(firstStaleIndex: firstStaleIndex) {
            let currentFamilies = Array(families.prefix(firstStaleIndex))
            let staleFamilies = Array(families.dropFirst(firstStaleIndex))

            // 12 小时是和「正在运行 / 最近会话」同级的信息分组边界，因此就用同一种小节标题。
            //
            // 它曾经是悬在两张卡片之间的一枚挖空标签——那个形态完全是卡片布局逼出来的：
            // 有了卡，时间标签既不能切进白面，又没有别的地方可去，只好悬空并伪装底色
            // （伪装色还错了一版）。列表扁平之后这些问题一起消失，标签回到它本来的身份。
            if !currentFamilies.isEmpty {
                sessionRowsContent(
                    families: currentFamilies,
                    identityFallback: identityFallback,
                    showsLoadMore: false,
                    isSearchingWorkspace: isSearchingWorkspace,
                    rowDensity: rowDensity,
                    tokens: tokens
                )
            }

            sectionHeader(L10n.text("ui.twelve_hours_ago"), rowDensity: rowDensity)

            sessionRowsContent(
                families: staleFamilies,
                identityFallback: identityFallback,
                showsLoadMore: showsLoadMore,
                isSearchingWorkspace: isSearchingWorkspace,
                rowDensity: rowDensity,
                tokens: tokens
            )
        } else {
            sessionRowsContent(
                families: families,
                identityFallback: identityFallback,
                showsLoadMore: showsLoadMore,
                isSearchingWorkspace: isSearchingWorkspace,
                rowDensity: rowDensity,
                tokens: tokens
            )
        }
    }

    /// 会话行直接落在工作台画布上，不再套一张白卡。
    ///
    /// 工作区身份已在胶囊行出现，会话总览只留标题、状态和一条次要信息。
    /// 分组由小节标题和留白承担，不用卡片或逐行分隔线争夺注意力。
    @ViewBuilder
    private func sessionRowsContent(
        families: [SessionFamily],
        identityFallback: SessionIndexRowIdentityFallback,
        showsLoadMore: Bool,
        isSearchingWorkspace: Bool,
        rowDensity: SessionIndexRowDensity,
        tokens: ThemeTokens
    ) -> some View {
        let hierarchyGuideX = browseScope.isAll
            ? rowDensity.horizontalPadding + rowDensity.stateGutterWidth / 2
            : rowDensity.horizontalPadding + 4
        let hierarchyContentInset = browseScope.isAll
            ? rowDensity.horizontalPadding + SessionIndexRowDensity.runtimeIconInset
            : rowDensity.horizontalPadding

        // 行与行之间不再画分隔线，只靠留白分开——逐行横线会把列表读成一张表格。
        // 线只保留在分组边界（小节标题上方的留白）和"显示更多"入口之前。
        SessionHierarchyForEach(families: families, expansion: sessionStore.sessionHierarchyExpansion) { row, _ in
            let session = row.session
            let foregroundActivity = sessionStore.foregroundActivity(for: session.id)
            let isUnread = unreadHistorySessionIDs.contains(session.id)
            let actionState = SessionRowActionState(session: session, sessionStore: sessionStore)

            Button {
                listActions.send(.open(session))
            } label: {
                // 单运行时筛选时隐藏重复的来源图标，「全部」视图保留每条会话的来源。
                SessionIndexRow(
                    session: session,
                    foregroundActivity: foregroundActivity,
                    isSelected: session.id == sessionStore.selectedSessionID,
                    isPinned: actionState.isPinned,
                    isArchived: actionState.isArchived,
                    reminder: actionState.reminder,
                    isObserving: actionState.isObserving,
                    isUnread: isUnread,
                    density: rowDensity,
                    searchSnippet: isSearchingWorkspace ? sessionStore.sessionSearchSnippet(for: session.id) : nil,
                    identityFallback: identityFallback,
                    leadingSlot: browseScope.isAll ? .runtimeIcon : .none,
                    showsSessionPreview: isPad && rowDensity == .table,
                    showsWorkspacePin: true,
                    currentDate: currentDate,
                    calendar: calendar,
                    locale: locale,
                    timeZone: timeZone,
                    memberSlot: sessionStore.appStore.memberIndex.presentationSlot(for: session)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(SessionIndexRowButtonStyle(pressedFill: tokens.selectionFill))
            .hoverEffect(.highlight)
            .accessibilityElement(children: .combine)
            .accessibilityValue(
                sessionAccessibilityValue(
                    for: session,
                    foregroundActivity: foregroundActivity,
                    isUnread: isUnread,
                    identityFallback: identityFallback
                )
            )
            .sessionRowActions(
                state: actionState,
                hostScope: sessionStore.appStore.activeHostScope,
                onAction: handleSessionRowAction
            )
            .accessibilityIdentifier("workspace.session.\(session.id)")
            .sessionHierarchyRow(
                row,
                expansion: sessionStore.sessionHierarchyExpansion,
                guideX: hierarchyGuideX,
                contentInset: hierarchyContentInset - (isUnread && !browseScope.isAll ? SessionIndexRowDensity.unreadInset : 0)
            )
        }

        // 加载入口只跟在最后一段的末尾；12 小时边界存在时自然落在旧会话那一段底部。
        if showsLoadMore, canLoadMoreSessions || isLoadingMoreSessions {
            Divider()
                .overlay(tokens.border.opacity(0.62))
                .padding(.horizontal, rowDensity.horizontalPadding)

            loadMoreButton(tokens: tokens)
        }
    }

    private func handleSessionRowAction(_ action: SessionRowAction) {
        SessionRowActionDispatcher.perform(action, in: sessionStore) { destination in
            sessionActionPresenter.presentation = destination
        }
    }

    private func loadMoreButton(tokens: ThemeTokens) -> some View {
        Button {
            listActions.send(.loadMore)
        } label: {
            HStack(spacing: 7) {
                if isLoadingMoreSessions {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "chevron.down")
                        .font(themeStore.uiFont(size: compactActionFontSize, weight: .semibold))
                }
                Text(isLoadingMoreSessions ? L10n.text("ui.loading") : L10n.text("ui.show_more"))
            }
            .font(themeStore.uiFont(size: compactActionFontSize, weight: .semibold))
            .foregroundStyle(tokens.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isLoadingMoreSessions)
        .accessibilityLabel(
            isLoadingMoreSessions
                ? L10n.text("ui.loading")
                : L10n.text("ui.show_more")
        )
        .accessibilityIdentifier("workspace.sessions.loadMore")
    }

    /// 筛选器固定在列表左侧，紧接它所过滤的结果，与会话行共用同一条左边线。
    /// 页面已经通过筛选器说明 Runtime，卡片不再重复渲染品牌或 Runtime 文案。
    ///
    /// 新建按钮下沉右下之后这一行只剩筛选器，不再有两个元素争抢宽度，`ViewThatFits` 也就不需要了。
    /// 窄屏把 Runtime 降级成菜单：分段控件是这一屏第二颗灰胶囊，而多数人一天只用一个 Runtime。
    private func recentSessionsHeader(tokens: ThemeTokens) -> some View {
        HStack(spacing: 12) {
            WorkspaceRuntimePopoverPicker(
                browseScope: $browseScope,
                availableRuntimeProviders: confirmedRuntimeProviders,
                onRetryUnavailable: onRetryUnavailable
            )

            Spacer(minLength: 8)

            // 底部被浮动 Tab 栏占住时，新建按钮回到这一行的右端。
            // 这行本来就被菜单的 44pt 命中区撑满，多放一颗按钮不增加任何高度。
            // 计数只是当前已展开窗口的数量，省去它避免把筛选行读成仪表盘。
            if hasBottomTabBar {
                newSessionButton(tokens: tokens)
            }
        }
    }

    private func sessionAccessibilityValue(
        for session: AgentSession,
        foregroundActivity: SessionForegroundActivity?,
        isUnread: Bool,
        identityFallback: SessionIndexRowIdentityFallback
    ) -> String {
        let identity: String? = SessionListPresentation.normalizedBranch(session.gitBranchName).map {
            "\(L10n.text("ui.branch")) \($0)"
        } ?? SessionIndexRow.identityFallbackAccessibilityLabel(for: session, fallback: identityFallback)
        return SessionIndexRow.accessibilityValue(
            status: session.displayStatus(foregroundActivity: foregroundActivity),
            sessionStatus: session.status,
            isUnread: isUnread,
            showsNeutralHistoryStatus: false,
            runtime: browseScope.isAll ? SessionRuntimePresentation.listAccessibilityTitle(for: session) : nil,
            identity: identity
        )
    }

    private func sessionCountAccessibilityLabel(
        for group: WorkspaceSessionGroup,
        count: Int
    ) -> String {
        L10n.format(
            "ui.counts_joined",
            group.title,
            L10n.plural("ui.sessions_count", count: count)
        )
    }

    private var orderedAvailableCreationRuntimes: [WorkspaceSessionRuntimeChoice] {
        let enabledSet = WorkspaceSessionRuntimeChoice.enabledRuntimeSet(from: enabledRuntimesRawValue)
        let available = WorkspaceSessionRuntimeChoice.confirmedAvailable(
            runtimeProviders: confirmedRuntimeProviders,
            enabledRuntimes: enabledSet
        )
        guard available.contains(preferredRuntime) else { return available }
        return [preferredRuntime] + available.filter { $0 != preferredRuntime }
    }

    @ViewBuilder
    private func newSessionButtonVisual(isFloating: Bool, diameter: CGFloat, tokens: ThemeTokens) -> some View {
        if isFloating {
            Image(systemName: "plus")
                .font(.system(size: 24, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tokens.primaryActionForeground)
                .frame(width: diameter, height: diameter)
                .background(tokens.primaryAction, in: Circle())
                .frame(
                    minWidth: WorkbenchChromeIconMetrics.minimumHitTarget,
                    minHeight: WorkbenchChromeIconMetrics.minimumHitTarget
                )
                .contentShape(Circle())
        } else {
            // 手机上与会话 tab 顶栏的新建按钮同一种写法：磨砂圆 + 正文色加号（#563）。
            // 过去这里是一颗紫色实心圆，同一个动作在两页长成两样。
            WorkbenchChromeIcon(systemName: "plus")
                .foregroundStyle(tokens.primaryText)
                .workbenchChromeCircle(tokens: tokens)
        }
    }

    /// 浮在列表右下角（或窄屏行内右端）：
    /// - 单运行时模式：一键直建当前所选运行时会话；
    /// - 「全部」模式（M9）：仅 1 个可用运行时直接创建；多个可用运行时弹出菜单让用户选择（优先项置顶）。
    @ViewBuilder
    private func newSessionButton(tokens: ThemeTokens) -> some View {
        let isFloating = !hasBottomTabBar
        let diameter = WorkspaceSessionFabMetrics.diameter
        let enabledSet = WorkspaceSessionRuntimeChoice.enabledRuntimeSet(from: enabledRuntimesRawValue)

        switch browseScope {
        case let .single(selectedRuntime):
            Button {
                onStartSession(selectedRuntime)
            } label: {
                newSessionButtonVisual(isFloating: isFloating, diameter: diameter, tokens: tokens)
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .disabled(!enabledSet.contains(selectedRuntime) || !confirmedRuntimeProviders.contains(selectedRuntime.runtimeProvider))
            .shadow(
                color: isFloating ? tokens.primaryActionShadow : .clear,
                radius: isFloating ? 12 : 0,
                y: isFloating ? 5 : 0
            )
            .accessibilityLabel(L10n.text("ui.new_session_3da224c4"))
            .accessibilityValue(selectedRuntime.title)
            .accessibilityIdentifier("workspace.sessions.newSession")

        case .all:
            let choices = orderedAvailableCreationRuntimes
            if choices.count == 1, let singleChoice = choices.first {
                Button {
                    onStartSession(singleChoice)
                } label: {
                    newSessionButtonVisual(isFloating: isFloating, diameter: diameter, tokens: tokens)
                }
                .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
                .shadow(
                    color: isFloating ? tokens.primaryActionShadow : .clear,
                    radius: isFloating ? 12 : 0,
                    y: isFloating ? 5 : 0
                )
                .accessibilityLabel(L10n.text("ui.new_session_3da224c4"))
                .accessibilityValue(singleChoice.title)
                .accessibilityIdentifier("workspace.sessions.newSession")
            } else if choices.count > 1 {
                Menu {
                    ForEach(choices) { choice in
                        Button {
                            onStartSession(choice)
                        } label: {
                            Label(choice.listTitle, systemImage: choice.actionSystemImage)
                        }
                        .accessibilityIdentifier("workspace.sessions.newSession.\(choice.rawValue)")
                    }
                } label: {
                    newSessionButtonVisual(isFloating: isFloating, diameter: diameter, tokens: tokens)
                }
                .buttonStyle(.plain)
                .shadow(
                    color: isFloating ? tokens.primaryActionShadow : .clear,
                    radius: isFloating ? 12 : 0,
                    y: isFloating ? 5 : 0
                )
                .accessibilityLabel(L10n.text("ui.new_session_3da224c4"))
                .accessibilityValue(L10n.text("ui.workspace_runtime_all"))
                .accessibilityIdentifier("workspace.sessions.newSession")
            } else {
                Button {} label: {
                    newSessionButtonVisual(isFloating: isFloating, diameter: diameter, tokens: tokens)
                }
                .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
                .disabled(true)
                .shadow(
                    color: isFloating ? tokens.primaryActionShadow : .clear,
                    radius: isFloating ? 12 : 0,
                    y: isFloating ? 5 : 0
                )
                .accessibilityLabel(L10n.text("ui.new_session_3da224c4"))
                .accessibilityIdentifier("workspace.sessions.newSession")
            }
        }
    }

    private func recentSessionPlaceholders(
        rowDensity: SessionIndexRowDensity,
        tokens: ThemeTokens
    ) -> some View {
        VStack(spacing: 0) {
            ForEach(0..<3, id: \.self) { _ in
                // 与单行会话行同形：一条标题占位，右端一小段时间占位。
                HStack {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(tokens.elevatedSurface)
                        .frame(maxWidth: 210)
                        .frame(height: ConversationMetrics.bodySize)
                    Spacer(minLength: 8)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(tokens.elevatedSurface)
                        .frame(width: 36, height: ConversationMetrics.metadataSize)
                }
                .padding(.horizontal, rowDensity.horizontalPadding)
                .frame(minHeight: SessionIndexRow.libraryRowMinimumHeight)
            }
        }
        .redacted(reason: .placeholder)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("ui.loading_recent_conversations"))
    }

    private func mergedPartialNoticeBanner(
        _ notice: WorkspaceMergedPartialNotice,
        tokens: ThemeTokens
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(themeStore.uiFont(.footnote, weight: .semibold))
                .foregroundStyle(tokens.warning)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.localizedTitle)
                    .font(themeStore.uiFont(.footnote, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                Text(notice.localizedMessage)
                    .font(themeStore.uiFont(.caption))
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(L10n.text("ui.reload"), action: onRefreshSessions)
                .font(themeStore.uiFont(.caption, weight: .semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tokens.warning.opacity(0.35), lineWidth: 1)
        }
        .accessibilityIdentifier("workspace.mergedPartialNoticeBanner")
    }

    private func runtimeDiagnosticBanner(
        _ diagnostic: RuntimeChannelDiagnostic,
        tokens: ThemeTokens
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(themeStore.uiFont(.footnote, weight: .semibold))
                .foregroundStyle(tokens.warning)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(diagnostic.localizedTitle)
                    .font(themeStore.uiFont(.footnote, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                Text(diagnostic.localizedMessage)
                    .font(themeStore.uiFont(.caption))
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(L10n.text("ui.reload"), action: onRefreshSessions)
                .font(themeStore.uiFont(.caption, weight: .semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(tokens.warning.opacity(0.35), lineWidth: 1)
        }
        .accessibilityIdentifier("workspace.runtimeDiagnosticBanner")
    }
}

private struct WorkspaceDirectoryScopeRow: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .caption) private var captionSize: CGFloat = 12

    let isPad: Bool
    let openAllSessions: () -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let scope = Text(isPad
            ? L10n.text("ui.workspace_current_directory_inline")
            : L10n.text("ui.workspace_current_directory_sessions"))
            .foregroundStyle(tokens.secondaryText)
            .accessibilityIdentifier("workspace.currentDirectorySessions")
        let link = Button(action: openAllSessions) {
            HStack(spacing: 3) {
                Text(L10n.text("ui.view_all_sessions"))
                if isPad {
                    Image(systemName: "chevron.forward")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                }
            }
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(tokens.accent)
        .accessibilityIdentifier("workspace.viewAllSessions")

        ViewThatFits(in: .horizontal) {
            if isPad {
                HStack(spacing: 8) {
                    scope
                    Text(verbatim: "·")
                        .foregroundStyle(tokens.secondaryText)
                        .accessibilityHidden(true)
                    link
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 0) {
                scope
                link
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(isPad ? themeStore.uiFont(size: captionSize) : themeStore.uiFont(.caption))
    }
}

/// 胶囊收缩后，工作区不可用状态仍集中在这一行，保留导航恢复线索。
/// 根工作区的 Git 摘要不在这里展示：它描述的是 project.path，不能代表各会话 worktree。
struct WorkspaceUnavailableStatusLine: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    let isUnavailable: Bool

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        Group {
            if isUnavailable {
                Label(L10n.text("ui.need_to_retry"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(tokens.warning)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .font(themeStore.uiFont(.caption))
        .foregroundStyle(tokens.secondaryText)
        // 状态行现在渲染在会话列表容器内部，那层已经有横向内边距了；
        // 这里再加一次会比筛选行和会话行多缩进一截。
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("workspace.statusLine")
    }
}

/// 工作区「全部」汇总详情页：仅订阅当前 `mergedKey` 对应的逐页观察槽与 `SessionStore`，
/// 避免单页刷新时令 `WorkspaceRootView` 或其他已挂载的合并页连带重算。
struct WorkspaceMergedDetailPageView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    let mergedCoordinator: WorkspaceMergedSessionCoordinator
    @State private var didObserveLoading = false

    let project: AgentProject
    let mergedKey: WorkspaceMergedPresentationKey
    let showsStatusLine: Bool
    let showsInlineRuntimePicker: Bool
    @Binding var browseScope: WorkspaceSessionBrowseScope
    let preferredRuntime: WorkspaceSessionRuntimeChoice
    let currentDate: () -> Date
    let onStartSession: (AgentProject, WorkspaceSessionRuntimeChoice) -> Void
    let onOpenSession: (AgentSession) -> Void
    let bottomContentMargin: CGFloat?

    var body: some View {
        let observationSlot = mergedCoordinator.observationSlot(for: mergedKey)
        let _ = observationSlot.revision
        let projection: WorkspaceMergedProjection = {
            let token = WorkspaceSwipeSignpost.beginDetailProjection(
                workspaceID: mergedKey.workspaceID,
                mode: .all
            )
            let value = mergedCoordinator.projection(for: mergedKey, sessionStore: sessionStore)
            WorkspaceSwipeSignpost.endDetailProjection(
                token,
                rawCount: value.totalLoadedListableCount,
                visibleCount: value.visibleSessions.count
            )
            return value
        }()
        let loadState = mergedCoordinator.loadState(for: mergedKey)
        WorkspaceDetailView(
            statusLine: WorkspaceUnavailableStatusLine(isUnavailable: showsStatusLine),
            showsStatusLine: showsStatusLine,
            showsInlineRuntimePicker: showsInlineRuntimePicker,
            recentSessions: projection.visibleSessions,
            unreadHistorySessionIDs: sessionStore.unreadHistorySessionIDs,
            sessionLoadState: loadState,
            hasInitialSessionContent: projection.hasInitialContent,
            canLoadMoreSessions: projection.canLoadMore,
            browseScope: $browseScope,
            preferredRuntime: preferredRuntime,
            confirmedRuntimeProviders: sessionStore.confirmedRuntimeProviders,
            mergedCompleteness: projection.completeness,
            mergedPartialNotice: projection.partialNotice,
            hasAttemptedLoad: didObserveLoading,
            onRetryUnavailable: { choice in
                await sessionStore.retryRuntimeAvailability(choice.runtimeProvider)
            },
            currentDate: currentDate,
            onRefreshSessions: {
                Task {
                    await mergedCoordinator.refresh(
                        project: project,
                        key: mergedKey,
                        sessionStore: sessionStore,
                        restartFromFirst: true,
                        reason: .manual
                    )
                }
            },
            onLoadMoreSessions: {
                await mergedCoordinator.loadMore(
                    project: project,
                    key: mergedKey,
                    sessionStore: sessionStore
                )
            },
            onStartSession: { runtimeChoice in
                onStartSession(project, runtimeChoice)
            },
            onOpenSession: onOpenSession,
            bottomContentMargin: bottomContentMargin,
            workspaceID: project.id
        )
        .onAppear {
            if loadState.isLoading {
                didObserveLoading = true
            }
        }
        .onChange(of: loadState) { _, newState in
            if newState.isLoading {
                didObserveLoading = true
            }
        }
        .onChange(of: mergedKey) { _, newKey in
            didObserveLoading = mergedCoordinator.loadState(for: newKey).isLoading
        }
    }
}
