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
        let rawSearchQuery: String
        let appLanguage: AppLanguage
        let selectedWorkspaceID: String
        let selectedStatus: SessionLibraryStatusFilter
        let runtimeFilter: WorkspaceSessionBrowseScope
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
            appLanguage: AppLanguage.stored(),
            selectedWorkspaceID: selectedWorkspaceID,
            selectedStatus: selectedStatus,
            runtimeFilter: runtimeFilter,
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
        if case .single(let runtimeChoice) = runtimeFilter {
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
        let disambiguationSubtitles = SessionListPresentation.sessionLibraryDisambiguationSubtitles(
            visibleSessions: visibleSessions,
            workspaces: sessionStore.recentWorkspaces,
            selectedWorkspaceID: selectedWorkspaceID,
            usesWideIPadRow: usesWideIPadRow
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
            disambiguationSubtitles: disambiguationSubtitles,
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

