import Foundation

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
    let displayTitles: [SessionID: String]
    let disambiguationSubtitles: [SessionID: String]
    let familyPartition: SessionListFamilyPartition
    let displayedMembership: SessionListMembership
    let nextAttentionExpiry: Date?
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
        let cachedPreviewSessionIDs: Set<SessionID>
        let rawSearchQuery: String
        let appLanguage: AppLanguage
        let selectedWorkspaceID: String
        let selectedStatus: SessionLibraryStatusFilter
        let runtimeFilter: WorkspaceSessionBrowseScope
        let directoryRuntimes: [WorkspaceSessionRuntimeChoice]?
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
        runtimeFilter: WorkspaceSessionBrowseScope = .all,
        directoryRuntimes: [WorkspaceSessionRuntimeChoice]? = nil,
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
            cachedPreviewSessionIDs: sessionStore.cachedPreviewSessionIDs,
            rawSearchQuery: sessionStore.sessionSearchQuery,
            appLanguage: AppLanguage.stored(),
            selectedWorkspaceID: selectedWorkspaceID,
            selectedStatus: selectedStatus,
            runtimeFilter: runtimeFilter,
            directoryRuntimes: directoryRuntimes,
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
        let rawWorkspaceScoped = sessionStore.sessionLibrarySessions(workspaceID: selectedWorkspaceID)
        let workspaceScoped: [AgentSession]
        if let directoryRuntimes, selectedWorkspaceID != "all" {
            let providers = Set(directoryRuntimes.map(\.runtimeProvider))
            workspaceScoped = rawWorkspaceScoped.filter { session in
                guard let runtime = SessionRuntimePresentation.listPresentation(for: session) else { return false }
                return providers.contains(runtime.kind.rawValue)
            }
        } else if case .single(let runtimeChoice) = runtimeFilter {
            workspaceScoped = rawWorkspaceScoped.filter { runtimeChoice.matches($0) }
        } else {
            workspaceScoped = rawWorkspaceScoped
        }
        let visibleSessions: [AgentSession]
        if selectedStatus == .all {
            visibleSessions = workspaceScoped
        } else {
            visibleSessions = workspaceScoped.filter { selectedStatus.includes($0, now: now, members: members) }
        }
        // 会话页顶部「待你处理」分区与 `.needsAttention` 筛选共用 12h 失败窗口；
        // 对所有视图统一记录失败到期时刻，确保窗口内 O(1) 命中缓存、跨界瞬间精准失效。
        let attentionSourceSessions = selectedStatus == .needsAttention ? workspaceScoped : visibleSessions
        let failedTransitionDates: [Date] = attentionSourceSessions.compactMap { session in
            guard session.activityState == .failed else { return nil }
            return SessionIndexStore.orderingDate(for: session)
                .addingTimeInterval(SessionAttentionPolicy.failedAttentionWindow)
        }
        let attentionValidityWindow = AttentionValidityWindow.around(
            now,
            transitionDates: failedTransitionDates
        )

        let projectLabels = SessionListPresentation.sessionLibraryProjectLabels(
            visibleSessions: visibleSessions,
            workspaces: sessionStore.recentWorkspaces,
            selectedWorkspaceID: selectedWorkspaceID,
            usesWideIPadRow: usesWideIPadRow
        )
        let rowTitles = SessionListPresentation.sessionLibraryTitles(
            visibleSessions: visibleSessions,
            workspaces: sessionStore.recentWorkspaces,
            selectedWorkspaceID: selectedWorkspaceID,
            usesWideIPadRow: usesWideIPadRow,
            cachedPreviewSessionIDs: key.cachedPreviewSessionIDs
        )

        let latestMembership = SessionListMembership(
            sessions: visibleSessions,
            now: now,
            members: members
        )
        let membership = coordinatorMembership ?? latestMembership
        var latestByID: [SessionID: AgentSession] = [:]
        latestByID.reserveCapacity(visibleSessions.count)
        for session in visibleSessions {
            latestByID[session.id] = session
        }
        let attention = membership.attentionIDs.compactMap { latestByID[$0] }
        let active = membership.activeIDs.compactMap { latestByID[$0] }
        let historyCandidates = membership.historyIDs.compactMap { latestByID[$0] }
        let pinned = historyCandidates.filter { sessionStore.isSessionPinned($0.id) }
        let sessionPartition = SessionListPartition(
            attention: attention,
            active: active,
            pinned: pinned,
            history: historyCandidates.filter { !sessionStore.isSessionPinned($0.id) }
        )
        let familyPartition = SessionListFamilyPartition(
            sessionPartition,
            now: now,
            calendar: calendar
        )
        let nextAttentionExpiry = SessionAttentionPolicy.nextExpiry(
            in: visibleSessions,
            now: now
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
                searchQuery: sessionStore.sessionSearchQuery,
                runtimeFilter: runtimeFilter,
                directoryRuntimes: directoryRuntimes
            )
        )
        if lastLifecycleInput != lifecycleInput {
            lastLifecycleInput = lifecycleInput
            lifecycleRevision &+= 1
        }

        let snapshot = SessionListProjectionSnapshot(
            visibleSessions: visibleSessions,
            projectLabels: projectLabels,
            displayTitles: rowTitles.titles,
            disambiguationSubtitles: rowTitles.subtitles,
            familyPartition: familyPartition,
            displayedMembership: membership,
            nextAttentionExpiry: nextAttentionExpiry,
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

/// 宽屏只借用工作区协调器的目录请求和游标。各页落入 Store 后仍由会话库完成
/// 已加载历史、置顶、本地草稿、父子会话和状态筛选的统一投影。
@MainActor
final class WideWorkspaceSessionPages {
    struct SelectionID: Equatable {
        let key: WorkspaceMergedPresentationKey
        let directoryResets: [UUID?]
    }

    private let coordinator = WorkspaceMergedSessionCoordinator()
    private var directoryResetsByKey: [WorkspaceMergedPresentationKey: [UUID?]] = [:]
    private(set) var activeKey: WorkspaceMergedPresentationKey?

    func selectionID(for key: WorkspaceMergedPresentationKey?, in store: SessionStore) -> SelectionID? {
        guard let key, let workspace = store.workspacesByID[key.workspaceID] else { return nil }
        let resets = key.enabledRuntimes.map { runtime in
            let scope = store.workspaceDirectoryScopeKey(for: workspace, runtimeProvider: runtime.runtimeProvider)
            return store.sessionLibraryDirectoryResets[scope]?.id
        }
        return SelectionID(key: key, directoryResets: resets)
    }

    func deactivate(_ key: WorkspaceMergedPresentationKey?) {
        guard let key, key == activeKey else { return }
        activeKey = nil
        coordinator.cancelActiveRefresh(for: key)
    }

    func select(_ key: WorkspaceMergedPresentationKey?, in store: SessionStore) async {
        guard !Task.isCancelled else { return }
        if activeKey != key {
            deactivate(activeKey)
            activeKey = key
        }
        guard let key, let project = project(for: key, in: store),
              let selection = selectionID(for: key, in: store) else { return }
        // 全库或前台刷新会把目录归属替换为新首屏。旧游标即使已经耗尽，也不能继续描述新目录。
        let previous = directoryResetsByKey.updateValue(selection.directoryResets, forKey: key)
        let wasReset = previous.map { $0 != selection.directoryResets } ?? false
        if wasReset || coordinator.needsInitialPages(for: key) {
            await coordinator.refresh(
                project: project,
                key: key,
                sessionStore: store,
                // 旧首屏在短缓存中可能仍是已耗尽状态，目录已重置时要重新取游标。
                restartFromFirst: wasReset,
                resumingMissingFirstPages: !wasReset
            )
        }
        await reconcile(key, in: store)
    }

    func reconcile(_ key: WorkspaceMergedPresentationKey, in store: SessionStore) async {
        guard let project = project(for: key, in: store),
              !coordinator.directoryPageStatus(for: key).isBusy else { return }
        await coordinator.reconcileAvailableRuntimeProviders(project: project, key: key, sessionStore: store)
    }

    func reload(_ key: WorkspaceMergedPresentationKey, in store: SessionStore) async {
        guard let project = project(for: key, in: store) else { return }
        await coordinator.refresh(
            project: project, key: key, sessionStore: store, restartFromFirst: true, reason: .manual
        )
    }

    func retry(
        _ runtime: WorkspaceSessionRuntimeChoice,
        for key: WorkspaceMergedPresentationKey,
        in store: SessionStore
    ) async {
        guard let project = project(for: key, in: store) else { return }
        _ = await coordinator.retryUnavailable(runtime: runtime, project: project, key: key, sessionStore: store)
    }

    func loadMore(_ key: WorkspaceMergedPresentationKey, in store: SessionStore) async {
        guard let project = project(for: key, in: store) else { return }
        guard directoryResetsByKey[key] == selectionID(for: key, in: store)?.directoryResets else {
            await select(key, in: store)
            return
        }
        let status = coordinator.directoryPageStatus(for: key)
        guard status.hasMore, !status.isBusy else { return }
        await coordinator.loadMore(project: project, key: key, sessionStore: store, showsAllLoadedRows: true)
    }

    func status(for key: WorkspaceMergedPresentationKey) -> (isBusy: Bool, hasMore: Bool) {
        coordinator.directoryPageStatus(for: key)
    }

    func failure(
        for key: WorkspaceMergedPresentationKey, in store: SessionStore, excludingAgy: Bool = false
    ) -> String? {
        if excludingAgy { return coordinator.otherRuntimeFailure(for: key) }
        if case let .failed(message) = coordinator.loadState(for: key) { return message }
        let projection = coordinator.projection(for: key, sessionStore: store)
        if projection.completeness == .allUnavailable {
            return L10n.text("ui.workspace_merged_all_unavailable_message")
        }
        return projection.partialNotice?.localizedMessage
    }

    private func project(for key: WorkspaceMergedPresentationKey, in store: SessionStore) -> AgentProject? {
        guard !Task.isCancelled, activeKey == key, store.appStore.activeHostScope == key.hostScope,
              !store.isSessionSearchActive, WorkspaceMergedSessionRefreshScope.canLoadPages(in: store) else { return nil }
        return store.sidebarProjects.first { $0.id == key.workspaceID && $0.path == key.workspacePath }
    }
}
