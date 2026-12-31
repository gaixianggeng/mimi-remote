import Foundation
import SwiftUI

struct WorkspaceSessionPresentationKey: Hashable {
    let hostScope: HostScope
    let workspaceID: String
    let workspacePath: String
    let runtimeProvider: String
}

/// 页面拥有列表刷新；SwiftUI 更新 refreshable/task 环境时取消等待者，不能取消有效请求。
/// 真正离开页面、切主机或挂起凭据时由页面显式取消；切页时显式区分「当前选中页刷新」与「独立邻页预取」：
/// - 上一选中页的在途刷新必须取消，不得按 `[index-1, index+1]` 距离保留；
/// - 独立邻页预取按新选中页的保留窗口继续在途，越界预取立即取消；
/// - 同 key 非强刷任务复用在途任务而非互相取消，手动强刷（`reuseInFlight: false`）仍撤销旧 owner。
@MainActor
final class WorkspaceSessionRefreshOwner {
    enum RefreshKind: Equatable {
        case selectedPage
        case neighborPrefetch
    }

    private struct Entry {
        let id: UUID
        let task: Task<Void, Never>
        var kind: RefreshKind
    }

    private var tasks: [WorkspaceSessionPresentationKey: Entry] = [:]
    private(set) var isActive = true

    func activate() { isActive = true }

    func deactivate() {
        isActive = false
        cancelAll(cause: .disappear)
    }

    func refresh(
        key: WorkspaceSessionPresentationKey,
        kind: RefreshKind = .selectedPage,
        reuseInFlight: Bool = false,
        allowsCancelledWaiter: Bool = false,
        operation: @escaping @MainActor () async -> Void
    ) async {
        guard isActive, allowsCancelledWaiter || !Task.isCancelled else { return }
        if var existing = tasks[key] {
            if reuseInFlight {
                // 当独立邻页预取被滑入的新选中页复用时，升级为 `.selectedPage`，
                // 确保用户若再次离开该页，该在途任务仍会按上一选中页语义被取消。
                if kind == .selectedPage, existing.kind != .selectedPage {
                    existing.kind = .selectedPage
                    tasks[key] = existing
                }
                await existing.task.value
                return
            }
            existing.task.cancel()
            WorkspaceSwipeSignpost.recordCancel(
                layer: .pageTask,
                mode: .single,
                workspaceID: key.workspaceID,
                runtime: key.runtimeProvider,
                cause: .sameKeyReplaced
            )
        }
        let id = UUID()
        let task = Task { @MainActor in await operation() }
        tasks[key] = Entry(id: id, task: task, kind: kind)
        await task.value
        guard tasks[key]?.id == id else { return }
        tasks[key] = nil
    }

    /// 切页时的定向取消：
    /// - 所有 `.selectedPage` 在途任务一律取消（严禁因仍在 `[index-1, index+1]` 邻域内而保留上一页刷新）；
    /// - 仅保留命中 `retainingPrefetchKeys`（且不属于 `previousWorkspaceID`）的独立 `.neighborPrefetch` 任务。
    @discardableResult
    func cancelForSelectionChange(
        previousWorkspaceID: String?,
        retainingPrefetchKeys: Set<WorkspaceSessionPresentationKey>,
        cause: WorkspaceSwipeSignpost.CancelCause = .scopeChange
    ) -> [WorkspaceSessionPresentationKey] {
        var cancelledKeys: [WorkspaceSessionPresentationKey] = []
        for (key, entry) in tasks {
            let shouldRetain = entry.kind == .neighborPrefetch
                && key.workspaceID != previousWorkspaceID
                && retainingPrefetchKeys.contains(key)
            if shouldRetain {
                continue
            }
            entry.task.cancel()
            tasks[key] = nil
            cancelledKeys.append(key)
            WorkspaceSwipeSignpost.recordCancel(
                layer: .pageTask,
                mode: .single,
                workspaceID: key.workspaceID,
                runtime: key.runtimeProvider,
                cause: cause
            )
        }
        return cancelledKeys
    }

    func cancelAll(cause: WorkspaceSwipeSignpost.CancelCause = .scopeChange) {
        for (key, entry) in tasks {
            entry.task.cancel()
            WorkspaceSwipeSignpost.recordCancel(
                layer: .pageTask,
                mode: .single,
                workspaceID: key.workspaceID,
                runtime: key.runtimeProvider,
                cause: cause
            )
        }
        tasks.removeAll()
    }
}

struct WorkspaceRuntimeSessionPageState: Equatable {
    var sessions: [AgentSession] = []
    var nextCursor: String?
    var hasMore = false
    var hasLoadedFirstPage = false
    /// 仅观测：下一次单运行时「显示更多」的起始页索引（同页重试不递增，不参与业务判等）。
    var observedNextPageIndex = 0
    private var canonicalSessionIDsBeforeFirstPage: Set<SessionID> = []

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessions == rhs.sessions
            && lhs.nextCursor == rhs.nextCursor
            && lhs.hasMore == rhs.hasMore
            && lhs.hasLoadedFirstPage == rhs.hasLoadedFirstPage
            && lhs.canonicalSessionIDsBeforeFirstPage == rhs.canonicalSessionIDsBeforeFirstPage
    }

    mutating func replace(
        with page: SessionsPage,
        canonicalSessionIDsBeforeLoad: Set<SessionID>,
        retainingCachedPreviewIDs: Set<SessionID> = []
    ) {
        sessions = Self.mergedSessions([], page.sessions)
        nextCursor = page.nextCursor
        hasMore = page.hasMore
        hasLoadedFirstPage = true
        // 未被联机页确认的预览仍由 Store 持有，续页超时也要保留。
        canonicalSessionIDsBeforeFirstPage = canonicalSessionIDsBeforeLoad.subtracting(retainingCachedPreviewIDs)
        observedNextPageIndex = Self.advancedPageDelta(for: page)
    }

    mutating func append(_ page: SessionsPage) {
        sessions = Self.mergedSessions(sessions, page.sessions)
        nextCursor = page.nextCursor
        hasMore = page.hasMore
        hasLoadedFirstPage = true
        observedNextPageIndex &+= Self.advancedPageDelta(for: page)
    }

    /// 优先使用聚合分页循环带回的实际推进页数（同页重试不计入，但保留此前已推进页数）；
    /// 原始单页响应（`observedAdvancedPageCount == nil`）回退按 `listMeta` 推导。
    private static func advancedPageDelta(for page: SessionsPage) -> Int {
        page.resolvedObservedAdvancedPageCount
    }

    func reconciledSessions(with canonicalSessions: [AgentSession]) -> [AgentSession] {
        let canonicalByID = Dictionary(uniqueKeysWithValues: canonicalSessions.map { ($0.id, $0) })
        let cachedSessionIDs = Set(sessions.map(\.id))
        // canonical 投影已经应用本地归档可见性；缺失成员不能继续由页面缓存复活。
        // 当前选中或仍在运行的归档会话会由 Store 保留，因此仍能通过这里的过滤。
        let refreshedPageMembers = sessions.compactMap { canonicalByID[$0.id] }
        let newlyObserved = canonicalSessions.filter { session in
            !canonicalSessionIDsBeforeFirstPage.contains(session.id)
                && !cachedSessionIDs.contains(session.id)
        }
        // cursor 与既有分页成员仍由 page state 持有；渲染时只用 canonical Store 刷新字段，
        // 并补入首屏请求之后新观察到的会话，避免 WebSocket 更新被页面副本遮住。
        return Self.mergedSessions(refreshedPageMembers, newlyObserved)
    }

    private static func mergedSessions(
        _ existing: [AgentSession],
        _ incoming: [AgentSession]
    ) -> [AgentSession] {
        var byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        // 分页边界允许重复 ID；新页字段更新优先，最终只在当前 Runtime 内按时间排序。
        incoming.forEach { byID[$0.id] = $0 }
        return SessionIndexStore.sortedSessions(Array(byID.values))
    }
}

enum WorkspaceSessionPresentation {
    static func needsFirstPagePrefetch(
        cachedPageState: WorkspaceRuntimeSessionPageState?
    ) -> Bool {
        // 调用方先用完整 presentation key 取页；nil 代表这个 Runtime 从未完成首屏。
        cachedPageState?.hasLoadedFirstPage != true
    }

    /// 分组发生在截取窗口之后。为已加载的进行中和等待用户响应的会话留出名额。
    /// 只影响展示，不改变分页游标、计数或各组内的时间顺序。
    static func visibleSessions(_ sessions: some Collection<AgentSession>, limit: Int) -> [AgentSession] {
        let capacity = max(1, limit)
        guard sessions.count > capacity else { return Array(sessions) }
        var active: [AgentSession] = []
        var recent: [AgentSession] = []
        for session in sessions {
            let state = session.activityState
            if state.isRunning || state.needsYou {
                active.append(session)
                if active.count == capacity { break }
            } else if recent.count < capacity {
                recent.append(session)
            }
        }
        return active + recent.prefix(capacity - active.count)
    }

    static func canLoadMore(
        loadedCount: Int,
        visibleLimit: Int,
        remoteHasMore: Bool
    ) -> Bool {
        loadedCount > visibleLimit || remoteHasMore
    }

    static func nextVisibleLimit(current: Int, pageSize: Int) -> Int {
        max(1, current) + max(1, pageSize)
    }

    static func shouldRequestRemotePage(
        loadedCount: Int,
        targetVisibleLimit: Int,
        remoteHasMore: Bool
    ) -> Bool {
        remoteHasMore && loadedCount < targetVisibleLimit
    }

    static func committedVisibleLimit(current: Int, target: Int, loadedCount: Int) -> Int {
        // 请求失败或远端短页时只提交真实可见数量，避免每次重试都把窗口额度空涨 20。
        max(max(1, current), min(max(1, target), max(0, loadedCount)))
    }
}

/// 工作区的状态分组和时间分界共用一套标题布局。
enum WorkspaceSessionRowMetrics {
    static let sectionBoundarySpacing = ConversationMetrics.sectionSpacing
    static let sectionHeaderBottomSpacing: CGFloat = 6

    static func sectionHeaderInsets(
        rowDensity: SessionIndexRowDensity,
        showsRuntime: Bool,
        isPhone: Bool,
        isFirst: Bool
    ) -> EdgeInsets {
        // iPhone 对齐会话行第一个可见元素。图标在前导槽内居中，单通道筛选时没有这个槽。
        let leading = isPhone && showsRuntime
            ? rowDensity.horizontalPadding + SessionIndexRowDensity.runtimeIconInset
            : rowDensity.titleInset(showsRuntime: showsRuntime)
        let spacing: CGFloat = isPhone ? 16 : sectionBoundarySpacing
        return EdgeInsets(
            top: isFirst ? 0 : spacing,
            leading: leading,
            bottom: isPhone ? 2 : sectionHeaderBottomSpacing,
            trailing: rowDensity.horizontalPadding
        )
    }
}

/// 新建会话按钮浮在列表右下角。它不再与筛选器并排，因此可以画得比原来的 36pt 更实体；
/// 54pt 同时把命中区带到 44pt 之上，不需要再叠一层透明 frame。
enum WorkspaceSessionFabMetrics {
    static let diameter: CGFloat = 54
    // 回到筛选行里的形态不再单独定尺寸：它与会话 tab 顶栏的新建按钮同为 44pt 磨砂圆（#563）。
    static let edgeInset: CGFloat = 20

    /// 紧凑 iPad 的新建按钮与原生底栏并排，右侧仍沿用页面边距。
    static func overlayInsets(tabletTabBarDrop: CGFloat?) -> EdgeInsets {
        let bottom = tabletTabBarDrop.map { 12 - $0 } ?? edgeInset
        return EdgeInsets(top: 0, leading: 0, bottom: bottom, trailing: edgeInset)
    }

    /// 列表底部要额外让出的高度，保证最后一行能滚到浮起按钮**之上**被读到，
    /// 而不是永远压在按钮底下。柔化边缘只负责让它淡出，让不让得开是另一回事。
    static var contentBottomAllowance: CGFloat { diameter + edgeInset * 2 }

    /// 分屏窄列和辅助字号下把按钮放在滚动视口之外，避免遮盖状态和摘要。
    static func viewportInset(isFloating: Bool, density: SessionIndexRowDensity, insets: EdgeInsets) -> CGFloat {
        guard isFloating, density == .compact else { return 0 }
        return max(0, diameter + insets.bottom + 8)
    }
}

extension EnvironmentValues {
    @Entry var workspaceSessionFabInsets = WorkspaceSessionFabMetrics.overlayInsets(tabletTabBarDrop: nil)
}

/// 会话按「现在要不要你」分三段。三段共用标题与留白节奏，状态差异由
/// 复用的会话行表达，避免把分组背景误读成会话状态。
///
/// 分组与侧栏「待你处理 / 进行中 / 最近」用同一套词（#546、#683）：同一个会话在侧栏和
/// 工作区读到的是同一个名字，归类也都来自 `SessionActivityState`。
enum WorkspaceSessionGroup: String, CaseIterable {
    case needsAttention
    case running
    case recent

    var title: String {
        switch self {
        case .needsAttention:
            return L10n.text("ui.needs_you")
        case .running:
            return L10n.text("ui.in_progress")
        case .recent:
            return L10n.text("ui.recently")
        }
    }

    static func of(
        _ session: AgentSession, now: Date = Date(), members: MemberActivityGroups = .init()
    ) -> WorkspaceSessionGroup {
        let state = session.activityState
        // 「待你处理」与侧栏同一判定（SessionAttentionPolicy）：等待你的会话，加上
        // 12 小时内失败的会话；草稿与进行中同组。
        if SessionAttentionPolicy.needsAttention(session, now: now, members: members) {
            return .needsAttention
        }
        if state.isRunning
            || state == .draft
            || members[session] == .working {
            return .running
        }
        return .recent
    }

    static func orderedPopulatedGroups(from groups: Set<Self>) -> [Self] {
        allCases.filter(groups.contains)
    }
}
