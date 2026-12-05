import Foundation
import SwiftUI

struct WorkspaceSessionPresentationKey: Hashable {
    let hostScope: HostScope
    let workspaceID: String
    let workspacePath: String
    let runtimeProvider: String
}

/// 页面拥有列表刷新；SwiftUI 更新 refreshable/task 环境时取消等待者，不能取消有效请求。
/// 真正离开页面、切主机或挂起凭据时由页面显式取消；同 key 的新请求撤销旧 owner。
@MainActor
final class WorkspaceSessionRefreshOwner {
    private var tasks: [WorkspaceSessionPresentationKey: (id: UUID, task: Task<Void, Never>)] = [:]
    private(set) var isActive = true

    func isRefreshing(_ key: WorkspaceSessionPresentationKey) -> Bool { tasks[key] != nil }

    func activate() { isActive = true }

    func deactivate() {
        isActive = false
        cancelAll()
    }

    func refresh(
        key: WorkspaceSessionPresentationKey,
        allowsCancelledWaiter: Bool = false,
        operation: @escaping @MainActor () async -> Void
    ) async {
        guard isActive, allowsCancelledWaiter || !Task.isCancelled else { return }
        tasks[key]?.task.cancel()
        let id = UUID()
        let task = Task { @MainActor in await operation() }
        tasks[key] = (id, task)
        await task.value
        guard tasks[key]?.id == id else { return }
        tasks[key] = nil
    }

    func cancelAll() {
        tasks.values.forEach { $0.task.cancel() }
        tasks.removeAll()
    }
}

struct WorkspaceRuntimeSessionPageState: Equatable {
    var sessions: [AgentSession] = []
    var nextCursor: String?
    var hasMore = false
    var hasLoadedFirstPage = false
    private var canonicalSessionIDsBeforeFirstPage: Set<SessionID> = []

    mutating func replace(
        with page: SessionsPage,
        canonicalSessionIDsBeforeLoad: Set<SessionID>
    ) {
        sessions = Self.mergedSessions([], page.sessions)
        nextCursor = page.nextCursor
        hasMore = page.hasMore
        hasLoadedFirstPage = true
        canonicalSessionIDsBeforeFirstPage = canonicalSessionIDsBeforeLoad
    }

    mutating func append(_ page: SessionsPage) {
        sessions = Self.mergedSessions(sessions, page.sessions)
        nextCursor = page.nextCursor
        hasMore = page.hasMore
        hasLoadedFirstPage = true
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
    static func loadState(
        _ state: WorkspaceSessionLoadState?, page: WorkspaceRuntimeSessionPageState?
    ) -> WorkspaceSessionLoadState {
        state ?? (page?.hasLoadedFirstPage == true ? .loaded : .loading)
    }

    static func stateAfterFailure(
        _ error: Error, previous: WorkspaceSessionLoadState?, hasCachedContent: Bool
    ) -> WorkspaceSessionLoadState? {
        switch workspaceSessionLoadFailureDisposition(error) {
        case .cancelled:
            guard !Task.isCancelled else { return nil }
            // 页面仍在，配置换代不能让首屏永久等待。已有页面恢复原内容，否则保留重载入口。
            if hasCachedContent { return .loaded }
            if case .failed = previous { return previous }
            return .failed(nil)
        case .failed(let message):
            return .failed(message)
        }
    }

    /// nil 表示电脑已确认没有当前通道。只有实际取回的空页才是「暂无会话」。
    @MainActor
    static func firstPage(
        for key: WorkspaceSessionPresentationKey,
        in store: SessionStore,
        restartFromFirst: Bool
    ) async throws -> SessionsPage? {
        if restartFromFirst || !store.isRuntimeAvailable(key.runtimeProvider) {
            let providers = try await store.refreshCreationRuntimeAvailability(enabledProviders: [key.runtimeProvider])
            try Task.checkCancellation()
            guard key.hostScope == store.appStore.activeHostScope,
                  store.sidebarProjects.contains(where: { $0.id == key.workspaceID && $0.path == key.workspacePath })
            else { throw CancellationError() }
            guard providers.contains(key.runtimeProvider) else { return nil }
        }
        return try await store.workspaceRuntimeSessionsPage(
            projectID: key.workspaceID, runtimeProvider: key.runtimeProvider, cursor: nil,
            limit: SessionStore.initialSessionPageLimit, restartFromFirst: restartFromFirst
        )
    }

    static func needsFirstPagePrefetch(
        cachedPageState: WorkspaceRuntimeSessionPageState?
    ) -> Bool {
        // 调用方先用完整 presentation key 取页；nil 代表这个 Runtime 从未完成首屏。
        cachedPageState?.hasLoadedFirstPage != true
    }

    static func visibleSessions(_ sessions: [AgentSession], limit: Int) -> [AgentSession] {
        Array(sessions.prefix(max(1, limit)))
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

/// 工作区只保留自己的分组节奏；会话行几何直接使用 `SessionIndexRowDensity`。
enum WorkspaceSessionRowMetrics {
    /// 小节标题与上一段最后一行之间的留白。它必须明显大于行内间距，
    /// 因为扁平列表里分组边界完全由这段留白表达，没有卡片边缘可依。
    static let sectionBoundarySpacing: CGFloat = 18
    /// 小节标题到它所辖第一行之间的留白，明显小于 `sectionBoundarySpacing`，
    /// 标题才会被读成"属于下面这段"而不是浮在两段中间。
    static let sectionHeaderBottomSpacing: CGFloat = 6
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

    static func of(_ session: AgentSession, now: Date = Date()) -> WorkspaceSessionGroup {
        let state = session.activityState
        // 「待你处理」与侧栏同一判定（SessionAttentionPolicy）：等待你的会话，加上
        // 12 小时内失败的会话；草稿与进行中同组。
        if SessionAttentionPolicy.needsAttention(session, now: now) {
            return .needsAttention
        }
        if state.isRunning || state == .draft {
            return .running
        }
        return .recent
    }

    static func orderedPopulatedGroups(from groups: Set<Self>) -> [Self] {
        allCases.filter(groups.contains)
    }
}
