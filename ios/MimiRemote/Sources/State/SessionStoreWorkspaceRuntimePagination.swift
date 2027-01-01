import Foundation
import os

/// 共享首屏请求只要还有一个有效消费者便可继续，单个工作区页面切走时可独立失效。
@MainActor
final class SessionListFirstPageTraversalControl {
    private var allowsTraversal = true
    private var hasUnscopedConsumer: Bool
    private var scopedConsumers: [() -> Bool]

    init(isRequestCurrent: (() -> Bool)? = nil) {
        hasUnscopedConsumer = isRequestCurrent == nil
        scopedConsumers = isRequestCurrent.map { [$0] } ?? []
    }

    var shouldContinue: Bool {
        allowsTraversal && (hasUnscopedConsumer || scopedConsumers.contains { $0() })
    }

    func addConsumer(_ isCurrent: (() -> Bool)?) {
        guard !hasUnscopedConsumer else { return }
        if let isCurrent {
            scopedConsumers.append(isCurrent)
        } else {
            hasUnscopedConsumer = true
            scopedConsumers.removeAll()
        }
    }

    func stopAfterCurrentPage() {
        allowsTraversal = false
    }
}

/// SwiftUI 可以随时取消页面等待，但已经进入网关的请求仍占用同目录同通道的配额。
/// 在 Store 中持有物理请求，合并和单通道页面都等待该请求实际完成后再请求同一目录。
@MainActor
final class WorkspaceRuntimePageRequests {
    struct Key: Hashable {
        let hostScope: HostScope
        let generation: SessionListGeneration
        let workspacePath: String
        let runtimeProvider: String
    }

    private struct Request {
        let id = UUID()
        let task: Task<SessionsPage, Error>
    }

    private var requests: [Key: Request] = [:]

    func run(
        key: Key,
        while isCurrent: @escaping () -> Bool,
        fetch: @escaping (@escaping () -> Bool) async throws -> SessionsPage
    ) async throws -> SessionsPage {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            let canContinue = { !cancelled.withLock { $0 } && isCurrent() }
            while let previous = requests[key] {
                guard canContinue() else { throw CancellationError() }
                _ = try? await previous.task.value
                retire(previous, for: key)
            }
            guard canContinue() else { throw CancellationError() }

            // 与页面 Task 解耦。取消只撤销发下一页及提交的权限，保留本次 transport 等待。
            let request = Request(task: Task { try await fetch(canContinue) })
            requests[key] = request
            defer { retire(request, for: key) }
            return try await request.task.value
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private func retire(_ request: Request, for key: Key) {
        if requests[key]?.id == request.id {
            requests.removeValue(forKey: key)
        }
    }
}

struct SessionLibraryDirectoryBatchEntry {
    let workspace: AgentWorkspace
    let runtimeProvider: String
    let page: SessionsPage
    let requestedCursor: String?
    let requestLineage: SessionListRead?
}

enum SessionLibraryDirectorySettlement: Equatable {
    case firstUsablePage
    case completedDirectoryPhase
}

enum DeferredSessionLibraryCommit {
    case selectedProjectPoll(
        workspace: AgentWorkspace,
        result: SessionListFirstPageResult,
        hostScope: HostScope,
        generation: SessionListGeneration,
        token: Int
    )
    case directoryBatch(
        entries: [SessionLibraryDirectoryBatchEntry],
        hostScope: HostScope,
        generation: Int,
        consistency: SessionListConsistency,
        restartsFromFirst: Bool,
        settlement: SessionLibraryDirectorySettlement?
    )
    case controlledGlobal(
        discovered: [SessionsPage],
        ids: Set<SessionID>,
        revokedSessionIDs: Set<SessionID>,
        settledControlledGlobalIDs: Set<SessionID>?,
        hostScope: HostScope,
        generation: Int,
        read: SessionListRead
    )
}

struct DirectoryScopedLibraryRefreshOutcome {
    var coverage: SessionLibraryCoverage
    var fetchedSessionIDs: Set<SessionID> = []
    /// 只有真正取得目录响应才计数；原生 deepseek 协调器不计入。
    var succeededRequestCount = 0
}

/// `SessionStore` 投影输入的轻量版本快照：
/// 借助 Swift 值集合的 CoW 缓冲区身份实现 O(1) 无变更判定，任何真实变更均单调递增版本号。
struct WorkspaceProjectionRevisionSnapshot: Hashable {
    let sessionsRevision: UInt64
    let archivedSessionIDsRevision: UInt64
    let controlledGlobalSessionIDsRevision: UInt64
    let workspaceDirectorySessionIDsRevision: UInt64
    let workspaceCreatedSessionIDsRevision: UInt64
    let unreadHistorySessionIDsRevision: UInt64
    let pinnedSessionIDsRevision: UInt64
    let selectedSessionID: SessionID?
}

struct WorkspaceSingleRuntimeProjection: Equatable {
    let storedSessions: [AgentSession]
    let reconciledSessions: [AgentSession]
    let visibleSessions: [AgentSession]
    let hasInitialContent: Bool
    let canLoadMore: Bool
}

/// 会话库列表页投影输入的轻量版本快照：
/// 在 `WorkspaceProjectionRevisionSnapshot` 基础上补齐远端搜索结果、工作区目录列表与前台活跃态修订，
/// 供 `SessionStore.sessionLibrarySessions` 与 `SessionListView` 的页面级缓存共享 O(1) 无变更判定。
struct SessionLibraryProjectionRevisionSnapshot: Hashable {
    let hostScope: HostScope
    let sessionsRevision: UInt64
    let remoteSessionSearchResultsRevision: UInt64
    let cachedPreviewRevision: UInt64
    let archivedSessionIDsRevision: UInt64
    let pinnedSessionIDsRevision: UInt64
    let unreadHistorySessionIDsRevision: UInt64
    let controlledGlobalSessionIDsRevision: UInt64
    let workspaceDirectorySessionIDsRevision: UInt64
    let recentWorkspacesRevision: UInt64
    let foregroundActivityRevision: UInt64
    let selectedSessionID: SessionID?
    let normalizedSearchQuery: String
}

struct WorkspaceProjectionCacheMetrics: Equatable {
    var singleRuntimeDirectoryHitCount = 0
    var singleRuntimeDirectoryMissCount = 0
    var multiRuntimeUnsortedHitCount = 0
    var multiRuntimeUnsortedMissCount = 0
    var subagentOwnershipHitCount = 0
    var subagentOwnershipMissCount = 0
    var singleRuntimeReconciledHitCount = 0
    var singleRuntimeReconciledMissCount = 0
    var sessionLibraryHitCount = 0
    var sessionLibraryMissCount = 0
    var openedWorkspaceSessionLibraryHitCount = 0
    var openedWorkspaceSessionLibraryMissCount = 0
}

@MainActor
private final class SessionStoreWorkspaceProjectionCache {
    private static let table = NSMapTable<SessionStore, SessionStoreWorkspaceProjectionCache>.weakToStrongObjects()
    private static let maxCachedEntriesPerBucket = 64

    static func cache(for store: SessionStore) -> SessionStoreWorkspaceProjectionCache {
        if let existing = table.object(forKey: store) {
            return existing
        }
        let created = SessionStoreWorkspaceProjectionCache()
        table.setObject(created, forKey: store)
        return created
    }

    struct SingleRuntimeDirectoryKey: Hashable {
        let hostScope: HostScope
        let workspaceID: String
        let workspaceName: String
        let workspacePath: String
        let runtimeProvider: String
        let sessionsRevision: UInt64
        let archivedSessionIDsRevision: UInt64
        let controlledGlobalSessionIDsRevision: UInt64
        let workspaceDirectorySessionIDsRevision: UInt64
        let selectedSessionID: SessionID?
    }

    struct MultiRuntimeDirectoryKey: Hashable {
        let hostScope: HostScope
        let workspaceID: String
        let workspaceName: String
        let workspacePath: String
        let normalizedProviders: [String]
        let sessionsRevision: UInt64
        let archivedSessionIDsRevision: UInt64
        let controlledGlobalSessionIDsRevision: UInt64
        let workspaceDirectorySessionIDsRevision: UInt64
        let selectedSessionID: SessionID?
    }

    struct SubagentOwnershipKey: Hashable {
        let hostScope: HostScope
        let sessionsRevision: UInt64
    }

    struct SingleRuntimeReconciledKey: Hashable {
        let directoryKey: SingleRuntimeDirectoryKey
        let visibleLimit: Int
        let unreadHistorySessionIDsRevision: UInt64
    }

    private struct SingleRuntimeReconciledEntry {
        let pageState: WorkspaceRuntimeSessionPageState?
        let projection: WorkspaceSingleRuntimeProjection
    }

    struct SessionLibraryKey: Hashable {
        let hostScope: HostScope
        let sessionsRevision: UInt64
        let remoteSessionSearchResultsRevision: UInt64
        let cachedPreviewRevision: UInt64
        let archivedSessionIDsRevision: UInt64
        let pinnedSessionIDsRevision: UInt64
        let selectedSessionID: SessionID?
        let normalizedSearchQuery: String
        let searchLanguage: AppLanguage?
    }

    struct OpenedWorkspaceSessionLibraryKey: Hashable {
        let libraryKey: SessionLibraryKey
        let recentWorkspacesRevision: UInt64
        let controlledGlobalSessionIDsRevision: UInt64
        let workspaceDirectorySessionIDsRevision: UInt64
    }

    private var hasInitialized = false
    private var retainedSessions: [AgentSession] = []
    private var retainedSessionsBaseAddress: UnsafeRawPointer?
    private var retainedSessionsCount = 0
    private var sessionsRevision: UInt64 = 0

    private var retainedRemoteSearchResults: [AgentSession] = []
    private var retainedRemoteSearchBaseAddress: UnsafeRawPointer?
    private var retainedRemoteSearchCount = 0
    private var remoteSessionSearchResultsRevision: UInt64 = 0

    private var retainedRecentWorkspaces: [AgentWorkspace] = []
    private var retainedRecentWorkspacesBaseAddress: UnsafeRawPointer?
    private var retainedRecentWorkspacesCount = 0
    private var recentWorkspacesRevision: UInt64 = 0

    private var retainedForegroundActivityBySessionID: [SessionID: SessionForegroundActivity] = [:]
    private var foregroundActivityRevision: UInt64 = 0

    private var retainedArchivedSessionIDs: Set<SessionID> = []
    private var archivedSessionIDsRevision: UInt64 = 0

    private var retainedControlledGlobalSessionIDs: Set<SessionID> = []
    private var controlledGlobalSessionIDsRevision: UInt64 = 0

    private var retainedWorkspaceDirectorySessionIDsByKey: [WorkspaceDirectorySessionScopeKey: Set<SessionID>] = [:]
    private var workspaceDirectorySessionIDsRevision: UInt64 = 0

    private var retainedWorkspaceCreatedSessionIDsByKey: [WorkspaceDirectorySessionScopeKey: Set<SessionID>] = [:]
    private var workspaceCreatedSessionIDsRevision: UInt64 = 0

    private var retainedUnreadHistorySessionIDs: Set<SessionID> = []
    private var unreadHistorySessionIDsRevision: UInt64 = 0

    private var retainedPinnedSessionIDs: Set<SessionID> = []
    private var pinnedSessionIDsRevision: UInt64 = 0

    private var singleRuntimeDirectoryCache: [SingleRuntimeDirectoryKey: [AgentSession]] = [:]
    private var multiRuntimeUnsortedCache: [MultiRuntimeDirectoryKey: [AgentSession]] = [:]
    private var subagentOwnershipCache: [SubagentOwnershipKey: [CanonicalSessionKey: SubagentOwnershipEvidence]] = [:]
    private var singleRuntimeReconciledCache: [SingleRuntimeReconciledKey: SingleRuntimeReconciledEntry] = [:]
    private var sessionLibraryCache: (key: SessionLibraryKey, sessions: [AgentSession])?
    private var openedWorkspaceSessionLibraryCache: (key: OpenedWorkspaceSessionLibraryKey, sessions: [AgentSession])?

    var metrics = WorkspaceProjectionCacheMetrics()

    func revisionSnapshot(for store: SessionStore) -> WorkspaceProjectionRevisionSnapshot {
        var didInvalidateDirectoryCaches = false
        var didInvalidateSessions = false

        let currentSessions = store.sessions
        let currentCount = currentSessions.count
        let currentAddress: UnsafeRawPointer? = currentCount == 0
            ? nil
            : currentSessions.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
        if !hasInitialized || currentCount != retainedSessionsCount || currentAddress != retainedSessionsBaseAddress {
            retainedSessions = currentSessions
            retainedSessionsCount = currentCount
            retainedSessionsBaseAddress = currentCount == 0
                ? nil
                : retainedSessions.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
            sessionsRevision &+= 1
            didInvalidateSessions = true
            didInvalidateDirectoryCaches = true
        }

        if !hasInitialized || retainedArchivedSessionIDs != store.archivedSessionIDs {
            retainedArchivedSessionIDs = store.archivedSessionIDs
            archivedSessionIDsRevision &+= 1
            didInvalidateDirectoryCaches = true
        }

        if !hasInitialized || retainedControlledGlobalSessionIDs != store.controlledGlobalSessionIDs {
            retainedControlledGlobalSessionIDs = store.controlledGlobalSessionIDs
            controlledGlobalSessionIDsRevision &+= 1
            didInvalidateDirectoryCaches = true
        }

        if !hasInitialized || retainedWorkspaceDirectorySessionIDsByKey != store.workspaceDirectorySessionIDsByKey {
            retainedWorkspaceDirectorySessionIDsByKey = store.workspaceDirectorySessionIDsByKey
            workspaceDirectorySessionIDsRevision &+= 1
            didInvalidateDirectoryCaches = true
        }

        if !hasInitialized || retainedWorkspaceCreatedSessionIDsByKey != store.workspaceCreatedSessionIDsByKey {
            retainedWorkspaceCreatedSessionIDsByKey = store.workspaceCreatedSessionIDsByKey
            workspaceCreatedSessionIDsRevision &+= 1
        }

        if !hasInitialized || retainedUnreadHistorySessionIDs != store.unreadHistorySessionIDs {
            retainedUnreadHistorySessionIDs = store.unreadHistorySessionIDs
            unreadHistorySessionIDsRevision &+= 1
        }

        if !hasInitialized || retainedPinnedSessionIDs != store.pinnedSessionIDs {
            retainedPinnedSessionIDs = store.pinnedSessionIDs
            pinnedSessionIDsRevision &+= 1
        }

        let currentRemoteSearch = store.remoteSessionSearchResults
        let currentRemoteSearchCount = currentRemoteSearch.count
        let currentRemoteSearchAddress: UnsafeRawPointer? = currentRemoteSearchCount == 0
            ? nil
            : currentRemoteSearch.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
        if !hasInitialized
            || currentRemoteSearchCount != retainedRemoteSearchCount
            || currentRemoteSearchAddress != retainedRemoteSearchBaseAddress {
            retainedRemoteSearchResults = currentRemoteSearch
            retainedRemoteSearchCount = currentRemoteSearchCount
            retainedRemoteSearchBaseAddress = currentRemoteSearchCount == 0
                ? nil
                : retainedRemoteSearchResults.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
            remoteSessionSearchResultsRevision &+= 1
        }

        let currentWorkspaces = store.recentWorkspaces
        let currentWorkspacesCount = currentWorkspaces.count
        let currentWorkspacesAddress: UnsafeRawPointer? = currentWorkspacesCount == 0
            ? nil
            : currentWorkspaces.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
        if !hasInitialized
            || currentWorkspacesCount != retainedRecentWorkspacesCount
            || currentWorkspacesAddress != retainedRecentWorkspacesBaseAddress {
            retainedRecentWorkspaces = currentWorkspaces
            retainedRecentWorkspacesCount = currentWorkspacesCount
            retainedRecentWorkspacesBaseAddress = currentWorkspacesCount == 0
                ? nil
                : retainedRecentWorkspaces.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
            recentWorkspacesRevision &+= 1
        }

        if !hasInitialized || retainedForegroundActivityBySessionID != store.foregroundActivityBySessionID {
            retainedForegroundActivityBySessionID = store.foregroundActivityBySessionID
            foregroundActivityRevision &+= 1
        }

        hasInitialized = true

        if didInvalidateSessions {
            subagentOwnershipCache.removeAll(keepingCapacity: true)
        }
        if didInvalidateDirectoryCaches {
            singleRuntimeDirectoryCache.removeAll(keepingCapacity: true)
            multiRuntimeUnsortedCache.removeAll(keepingCapacity: true)
            singleRuntimeReconciledCache.removeAll(keepingCapacity: true)
        }

        return WorkspaceProjectionRevisionSnapshot(
            sessionsRevision: sessionsRevision,
            archivedSessionIDsRevision: archivedSessionIDsRevision,
            controlledGlobalSessionIDsRevision: controlledGlobalSessionIDsRevision,
            workspaceDirectorySessionIDsRevision: workspaceDirectorySessionIDsRevision,
            workspaceCreatedSessionIDsRevision: workspaceCreatedSessionIDsRevision,
            unreadHistorySessionIDsRevision: unreadHistorySessionIDsRevision,
            pinnedSessionIDsRevision: pinnedSessionIDsRevision,
            selectedSessionID: store.selectedSessionID
        )
    }

    func singleRuntimeDirectorySessions(
        key: SingleRuntimeDirectoryKey,
        compute: () -> [AgentSession]
    ) -> [AgentSession] {
        if let cached = singleRuntimeDirectoryCache[key] {
            metrics.singleRuntimeDirectoryHitCount &+= 1
            return cached
        }
        metrics.singleRuntimeDirectoryMissCount &+= 1
        let computed = compute()
        if singleRuntimeDirectoryCache.count >= Self.maxCachedEntriesPerBucket {
            singleRuntimeDirectoryCache.removeAll(keepingCapacity: true)
        }
        singleRuntimeDirectoryCache[key] = computed
        return computed
    }

    func multiRuntimeUnsortedSessions(
        key: MultiRuntimeDirectoryKey,
        compute: () -> [AgentSession]
    ) -> [AgentSession] {
        if let cached = multiRuntimeUnsortedCache[key] {
            metrics.multiRuntimeUnsortedHitCount &+= 1
            return cached
        }
        metrics.multiRuntimeUnsortedMissCount &+= 1
        let computed = compute()
        if multiRuntimeUnsortedCache.count >= Self.maxCachedEntriesPerBucket {
            multiRuntimeUnsortedCache.removeAll(keepingCapacity: true)
        }
        multiRuntimeUnsortedCache[key] = computed
        return computed
    }

    func subagentOwnership(
        key: SubagentOwnershipKey,
        compute: () -> [CanonicalSessionKey: SubagentOwnershipEvidence]
    ) -> [CanonicalSessionKey: SubagentOwnershipEvidence] {
        if let cached = subagentOwnershipCache[key] {
            metrics.subagentOwnershipHitCount &+= 1
            return cached
        }
        metrics.subagentOwnershipMissCount &+= 1
        let computed = compute()
        if subagentOwnershipCache.count >= Self.maxCachedEntriesPerBucket {
            subagentOwnershipCache.removeAll(keepingCapacity: true)
        }
        subagentOwnershipCache[key] = computed
        return computed
    }

    func singleRuntimeReconciledProjection(
        key: SingleRuntimeReconciledKey,
        pageState: WorkspaceRuntimeSessionPageState?,
        compute: () -> WorkspaceSingleRuntimeProjection
    ) -> WorkspaceSingleRuntimeProjection {
        if let cached = singleRuntimeReconciledCache[key], cached.pageState == pageState {
            metrics.singleRuntimeReconciledHitCount &+= 1
            return cached.projection
        }
        metrics.singleRuntimeReconciledMissCount &+= 1
        let computed = compute()
        if singleRuntimeReconciledCache.count >= Self.maxCachedEntriesPerBucket {
            singleRuntimeReconciledCache.removeAll(keepingCapacity: true)
        }
        singleRuntimeReconciledCache[key] = SingleRuntimeReconciledEntry(
            pageState: pageState,
            projection: computed
        )
        return computed
    }

    func sessionLibraryRevisionSnapshot(for store: SessionStore) -> SessionLibraryProjectionRevisionSnapshot {
        let base = revisionSnapshot(for: store)
        return SessionLibraryProjectionRevisionSnapshot(
            hostScope: store.appStore.activeHostScope,
            sessionsRevision: base.sessionsRevision,
            remoteSessionSearchResultsRevision: remoteSessionSearchResultsRevision,
            cachedPreviewRevision: store.cachedPreviewRevision,
            archivedSessionIDsRevision: base.archivedSessionIDsRevision,
            pinnedSessionIDsRevision: base.pinnedSessionIDsRevision,
            unreadHistorySessionIDsRevision: base.unreadHistorySessionIDsRevision,
            controlledGlobalSessionIDsRevision: base.controlledGlobalSessionIDsRevision,
            workspaceDirectorySessionIDsRevision: base.workspaceDirectorySessionIDsRevision,
            recentWorkspacesRevision: recentWorkspacesRevision,
            foregroundActivityRevision: foregroundActivityRevision,
            selectedSessionID: base.selectedSessionID,
            normalizedSearchQuery: store.normalizedSessionSearchQuery
        )
    }

    func sessionLibrarySessions(
        for store: SessionStore,
        compute: () -> [AgentSession]
    ) -> [AgentSession] {
        let revisions = sessionLibraryRevisionSnapshot(for: store)
        let key = SessionLibraryKey(
            hostScope: revisions.hostScope,
            sessionsRevision: revisions.sessionsRevision,
            remoteSessionSearchResultsRevision: revisions.remoteSessionSearchResultsRevision,
            cachedPreviewRevision: revisions.normalizedSearchQuery.isEmpty ? 0 : revisions.cachedPreviewRevision,
            archivedSessionIDsRevision: revisions.archivedSessionIDsRevision,
            pinnedSessionIDsRevision: revisions.pinnedSessionIDsRevision,
            selectedSessionID: revisions.selectedSessionID,
            normalizedSearchQuery: revisions.normalizedSearchQuery,
            searchLanguage: revisions.normalizedSearchQuery.isEmpty ? nil : AppLanguage.stored()
        )
        if let cached = sessionLibraryCache, cached.key == key {
            metrics.sessionLibraryHitCount &+= 1
            return cached.sessions
        }
        metrics.sessionLibraryMissCount &+= 1
        let computed = compute()
        sessionLibraryCache = (key: key, sessions: computed)
        return computed
    }

    func openedWorkspaceSessionLibrarySessions(
        for store: SessionStore,
        compute: () -> [AgentSession]
    ) -> [AgentSession] {
        let revisions = sessionLibraryRevisionSnapshot(for: store)
        let libraryKey = SessionLibraryKey(
            hostScope: revisions.hostScope,
            sessionsRevision: revisions.sessionsRevision,
            remoteSessionSearchResultsRevision: revisions.remoteSessionSearchResultsRevision,
            cachedPreviewRevision: revisions.normalizedSearchQuery.isEmpty ? 0 : revisions.cachedPreviewRevision,
            archivedSessionIDsRevision: revisions.archivedSessionIDsRevision,
            pinnedSessionIDsRevision: revisions.pinnedSessionIDsRevision,
            selectedSessionID: revisions.selectedSessionID,
            normalizedSearchQuery: revisions.normalizedSearchQuery,
            searchLanguage: revisions.normalizedSearchQuery.isEmpty ? nil : AppLanguage.stored()
        )
        let key = OpenedWorkspaceSessionLibraryKey(
            libraryKey: libraryKey,
            recentWorkspacesRevision: revisions.recentWorkspacesRevision,
            controlledGlobalSessionIDsRevision: revisions.controlledGlobalSessionIDsRevision,
            workspaceDirectorySessionIDsRevision: revisions.workspaceDirectorySessionIDsRevision
        )
        if let cached = openedWorkspaceSessionLibraryCache, cached.key == key {
            metrics.openedWorkspaceSessionLibraryHitCount &+= 1
            return cached.sessions
        }
        metrics.openedWorkspaceSessionLibraryMissCount &+= 1
        let computed = compute()
        openedWorkspaceSessionLibraryCache = (key: key, sessions: computed)
        return computed
    }
}

extension SessionStore {
    /// “全部”对应 CLI 的 --all；只有具体工作区才需要精确目录成员确认。
    /// 全局条目已由 gateway 裁剪授权，不能再用“是否打开过该目录”将它隐藏。
    func sessionLibrarySessions(workspaceID: String) -> [AgentSession] {
        workspaceID == "all"
            ? sessionLibrarySessions
            : openedWorkspaceSessionLibrarySessions.filter { $0.projectID == workspaceID }
    }

    func availableSessionRuntimeProviders(
        client: any SessionStoreAPIClient
    ) async -> [String] {
        let generation = sessionListGeneration
        var runtimes: [String] = []
        for runtime in RuntimeFeatureSupport.runtimeProviders {
            guard isCurrentSessionListRequest(generation) else { return [] }
            if (try? await client.runtimeChannelAvailable(runtimeProvider: runtime)) == true {
                runtimes.append(runtime)
            }
        }
        return runtimes
    }

    func primarySessionRuntimeProvider(
        client: any SessionStoreAPIClient
    ) async throws -> String {
        let generation = sessionListGeneration
        for runtime in RuntimeFeatureSupport.runtimeProviders {
            guard isCurrentSessionListRequest(generation) else { throw CancellationError() }
            let available = try? await client.runtimeChannelAvailable(runtimeProvider: runtime)
            guard isCurrentSessionListRequest(generation) else { throw CancellationError() }
            if available == true { return runtime }
        }
        throw CodexAppServerSessionRuntimeError.gatewayUnavailable
    }

    func workspaceDirectoryScopeKey(
        for workspace: AgentWorkspace,
        runtimeProvider: String
    ) -> WorkspaceDirectorySessionScopeKey {
        WorkspaceDirectorySessionScopeKey(
            hostScope: appStore.activeHostScope,
            workspaceID: workspace.id,
            workspacePath: standardizedSessionListPath(workspace.path),
            runtimeProvider: Self.normalizedRuntimeProvider(runtimeProvider)
        )
    }

    final class DirectoryPageReset {
        let id = UUID()
        private var nextCursor: String?
        private var hasMore: Bool

        // 相同首屏既不重复通知整个工作台，也不让宽屏再发一次相同的目录请求。
        // 新旧成员可能相同而下一页已改变，因此仍需核对游标。
        init?(page: SessionsPage, previous: DirectoryPageReset?, membershipChanged: Bool) {
            if !membershipChanged, let previous,
               previous.hasMore == page.hasMore, previous.nextCursor == page.nextCursor {
                return nil
            }
            nextCursor = page.nextCursor
            hasMore = page.hasMore
        }

        // 分页器已持有这页结果，只更新下次比较的基准。保持原标识，不重启正在执行的请求。
        func recordPagerFirstPage(_ page: SessionsPage) {
            nextCursor = page.nextCursor
            hasMore = page.hasMore
        }
    }

    @discardableResult
    func recordWorkspaceDirectorySessionPage(
        _ items: [AgentSession],
        in workspace: AgentWorkspace,
        runtimeProvider: String,
        replacing: Bool
    ) -> Bool {
        guard isCurrentWorkspaceIdentity(workspace) else { return false }
        let normalizedRuntime = Self.normalizedRuntimeProvider(runtimeProvider)
        let key = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: normalizedRuntime)
        if replacing && normalizedRuntime == Self.nativeHarnessRuntimeProvider {
            let owner = appStore.activeRuntimeBundle.map {
                HarnessMemberOwner(host: appStore.activeHostScope, bundle: ObjectIdentifier($0))
            }
            contextStore.replaceHarnessDirectory(items, workspace: workspace.id, owner: owner)
        }
        // agentd 已按 canonical scope 校验本次 cwd 查询；返回项仍可能保留 symlink 形式的上游 cwd。
        // 因此归属只认“由该查询返回的 ID”，不能再次用 item.dir 的原始拼写做路径比较。
        let pageIDs = Set(items.compactMap { item in
            Self.normalizedRuntimeProvider(item.runtimeProvider ?? item.source) == normalizedRuntime
                ? item.id
                : nil
        })
        var next = workspaceDirectorySessionIDsByKey
        // 整页覆盖只能替换服务端查到的部分；本设备刚创建的会话可能晚于这页请求发出，
        // 不并回去就会在下一轮全局发现后被过滤掉。
        let created = workspaceCreatedSessionIDsByKey[key] ?? []
        next[key] = replacing ? pageIDs.union(created) : next[key, default: []].union(pageIDs)
        reconcileSessionIndexWarmAliases(in: key, pageIDs: pageIDs, replacing: replacing)
        guard next[key] != workspaceDirectorySessionIDsByKey[key] else { return false }
        workspaceDirectorySessionIDsByKey = next
        return true
    }

    /// 创建成功时用服务端确认的工作区和 runtime 登记归属。除了并入目录登记，还单独
    /// 记住"本设备创建"，让稍后落地的旧首屏页不能把它冲掉。
    func recordWorkspaceCreatedSession(
        _ session: AgentSession,
        in workspace: AgentWorkspace,
        runtimeProvider: String
    ) {
        guard isCurrentWorkspaceIdentity(workspace) else { return }
        let key = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: runtimeProvider)
        workspaceCreatedSessionIDsByKey[key, default: []].insert(session.id)
        recordWorkspaceDirectorySessionPage([session], in: workspace, runtimeProvider: runtimeProvider, replacing: false)
    }

    func workspaceForDirectoryScopedSession(_ item: AgentSession) -> AgentWorkspace? {
        let runtime = Self.normalizedRuntimeProvider(item.runtimeProvider ?? item.source)
        return recentWorkspaces.first { workspace in
            if controlledGlobalSessionIDs.contains(item.id) {
                let key = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: runtime)
                return workspaceDirectorySessionIDsByKey[key]?.contains(item.id) == true
            }
            return item.projectID == workspace.id
        }
    }

    var workspaceProjectionCacheMetrics: WorkspaceProjectionCacheMetrics {
        SessionStoreWorkspaceProjectionCache.cache(for: self).metrics
    }

    func workspaceProjectionRevisionSnapshot() -> WorkspaceProjectionRevisionSnapshot {
        SessionStoreWorkspaceProjectionCache.cache(for: self).revisionSnapshot(for: self)
    }

    func sessionLibraryProjectionRevisionSnapshot() -> SessionLibraryProjectionRevisionSnapshot {
        SessionStoreWorkspaceProjectionCache.cache(for: self).sessionLibraryRevisionSnapshot(for: self)
    }

    func cachedSessionLibrarySessions(_ compute: () -> [AgentSession]) -> [AgentSession] {
        SessionStoreWorkspaceProjectionCache.cache(for: self).sessionLibrarySessions(
            for: self,
            compute: compute
        )
    }

    func cachedOpenedWorkspaceSessionLibrarySessions(_ compute: () -> [AgentSession]) -> [AgentSession] {
        SessionStoreWorkspaceProjectionCache.cache(for: self).openedWorkspaceSessionLibrarySessions(
            for: self,
            compute: compute
        )
    }

    func directoryScopedSessions(
        workspaceID: String,
        runtimeProvider: String
    ) -> [AgentSession] {
        guard let workspace = workspacesByID[workspaceID] else { return [] }
        let runtime = Self.normalizedRuntimeProvider(runtimeProvider)
        let cache = SessionStoreWorkspaceProjectionCache.cache(for: self)
        let revisions = cache.revisionSnapshot(for: self)
        let cacheKey = SessionStoreWorkspaceProjectionCache.SingleRuntimeDirectoryKey(
            hostScope: appStore.activeHostScope,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            workspacePath: standardizedSessionListPath(workspace.path),
            runtimeProvider: runtime,
            sessionsRevision: revisions.sessionsRevision,
            archivedSessionIDsRevision: revisions.archivedSessionIDsRevision,
            controlledGlobalSessionIDsRevision: revisions.controlledGlobalSessionIDsRevision,
            workspaceDirectorySessionIDsRevision: revisions.workspaceDirectorySessionIDsRevision,
            selectedSessionID: revisions.selectedSessionID
        )
        return cache.singleRuntimeDirectorySessions(key: cacheKey) {
            let key = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: runtime)
            let confirmedGlobalIDs = workspaceDirectorySessionIDsByKey[key] ?? []
            let scoped = sessions.compactMap { item -> AgentSession? in
                let belongsToWorkspace = controlledGlobalSessionIDs.contains(item.id)
                    ? confirmedGlobalIDs.contains(item.id)
                    : item.projectID == workspace.id
                guard belongsToWorkspace, isListableSession(item),
                      Self.normalizedRuntimeProvider(item.runtimeProvider ?? item.source) == runtime
                else {
                    return nil
                }
                return session(item, in: workspace)
            }
            return Self.sortedSessions(scoped)
        }
    }

    /// 缓存单运行时工作区的完整投影（`directoryScopedSessions` + `reconciledSessions` + 可见切片），
    /// 缓存键完整覆盖主机范围、工作区身份、运行时、Store 修订、未读集合、分页状态/游标与 `visibleLimit`。
    func cachedSingleRuntimeProjection(
        workspaceID: String,
        runtimeProvider: String,
        pageState: WorkspaceRuntimeSessionPageState?,
        visibleLimit: Int
    ) -> WorkspaceSingleRuntimeProjection {
        let clampedLimit = max(1, visibleLimit)
        guard let workspace = workspacesByID[workspaceID] else {
            return WorkspaceSingleRuntimeProjection(
                storedSessions: [],
                reconciledSessions: [],
                visibleSessions: [],
                hasInitialContent: pageState?.hasLoadedFirstPage == true,
                canLoadMore: WorkspaceSessionPresentation.canLoadMore(
                    loadedCount: 0,
                    visibleLimit: clampedLimit,
                    remoteHasMore: pageState?.hasMore == true
                )
            )
        }
        let runtime = Self.normalizedRuntimeProvider(runtimeProvider)
        let cache = SessionStoreWorkspaceProjectionCache.cache(for: self)
        let revisions = cache.revisionSnapshot(for: self)
        let directoryKey = SessionStoreWorkspaceProjectionCache.SingleRuntimeDirectoryKey(
            hostScope: appStore.activeHostScope,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            workspacePath: standardizedSessionListPath(workspace.path),
            runtimeProvider: runtime,
            sessionsRevision: revisions.sessionsRevision,
            archivedSessionIDsRevision: revisions.archivedSessionIDsRevision,
            controlledGlobalSessionIDsRevision: revisions.controlledGlobalSessionIDsRevision,
            workspaceDirectorySessionIDsRevision: revisions.workspaceDirectorySessionIDsRevision,
            selectedSessionID: revisions.selectedSessionID
        )
        let reconciledKey = SessionStoreWorkspaceProjectionCache.SingleRuntimeReconciledKey(
            directoryKey: directoryKey,
            visibleLimit: clampedLimit,
            unreadHistorySessionIDsRevision: revisions.unreadHistorySessionIDsRevision
        )
        return cache.singleRuntimeReconciledProjection(key: reconciledKey, pageState: pageState) {
            let stored = directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: runtime)
            let reconciled = pageState?.reconciledSessions(with: stored) ?? stored
            let visible = WorkspaceSessionPresentation.visibleSessions(reconciled, limit: clampedLimit)
            return WorkspaceSingleRuntimeProjection(
                storedSessions: stored,
                reconciledSessions: reconciled,
                visibleSessions: visible,
                hasInitialContent: pageState?.hasLoadedFirstPage == true || !stored.isEmpty,
                canLoadMore: WorkspaceSessionPresentation.canLoadMore(
                    loadedCount: reconciled.count,
                    visibleLimit: clampedLimit,
                    remoteHasMore: pageState?.hasMore == true
                )
            )
        }
    }

    /// 单趟扫描并按已启用运行时集合裁剪当前工作区的本地缓存会话（不排序，供高频合并投影复用）。
    func directoryScopedSessionsUnsorted(
        workspaceID: String,
        runtimeProviders: [String]
    ) -> [AgentSession] {
        guard let workspace = workspacesByID[workspaceID], !runtimeProviders.isEmpty else {
            return []
        }
        let hostScope = appStore.activeHostScope
        var normalizedProviders = Set<String>()
        normalizedProviders.reserveCapacity(runtimeProviders.count)
        var orderedNormalizedProviders: [String] = []
        orderedNormalizedProviders.reserveCapacity(runtimeProviders.count)
        for provider in runtimeProviders {
            let normalized = Self.normalizedRuntimeProvider(provider)
            if normalizedProviders.insert(normalized).inserted {
                orderedNormalizedProviders.append(normalized)
            }
        }
        let cache = SessionStoreWorkspaceProjectionCache.cache(for: self)
        let revisions = cache.revisionSnapshot(for: self)
        let cacheKey = SessionStoreWorkspaceProjectionCache.MultiRuntimeDirectoryKey(
            hostScope: hostScope,
            workspaceID: workspace.id,
            workspaceName: workspace.name,
            workspacePath: standardizedSessionListPath(workspace.path),
            normalizedProviders: orderedNormalizedProviders,
            sessionsRevision: revisions.sessionsRevision,
            archivedSessionIDsRevision: revisions.archivedSessionIDsRevision,
            controlledGlobalSessionIDsRevision: revisions.controlledGlobalSessionIDsRevision,
            workspaceDirectorySessionIDsRevision: revisions.workspaceDirectorySessionIDsRevision,
            selectedSessionID: revisions.selectedSessionID
        )
        return cache.multiRuntimeUnsortedSessions(key: cacheKey) {
            var confirmedGlobalIDsByRuntime: [String: Set<SessionID>] = [:]
            confirmedGlobalIDsByRuntime.reserveCapacity(orderedNormalizedProviders.count)
            for normalized in orderedNormalizedProviders {
                let key = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: normalized)
                confirmedGlobalIDsByRuntime[normalized] = workspaceDirectorySessionIDsByKey[key] ?? []
            }

            var seen: Set<CanonicalSessionKey> = []
            var combined: [AgentSession] = []
            for item in sessions {
                // 其他目录的普通会话无需规范化运行时。受控全局会话仍以各通道的目录确认为准。
                let isControlled = controlledGlobalSessionIDs.contains(item.id)
                guard isControlled || item.projectID == workspace.id else { continue }
                let runtime = Self.normalizedRuntimeProvider(item.runtimeProvider ?? item.source)
                guard normalizedProviders.contains(runtime) else { continue }
                guard !isControlled || confirmedGlobalIDsByRuntime[runtime]?.contains(item.id) == true,
                      isListableSession(item) else { continue }
                let key = CanonicalSessionKey(
                    hostScope: hostScope,
                    runtimeProvider: runtime,
                    sessionID: item.id
                )
                if seen.insert(key).inserted {
                    combined.append(session(item, in: workspace))
                }
            }
            return combined
        }
    }

    /// 跨已启用运行时投影当前工作区的本地缓存会话（单趟扫描 + 单次排序，按复合键隔离同 ID，不触发网络请求）。
    func directoryScopedSessions(
        workspaceID: String,
        runtimeProviders: [String]
    ) -> [AgentSession] {
        Self.sortedSessions(
            directoryScopedSessionsUnsorted(
                workspaceID: workspaceID,
                runtimeProviders: runtimeProviders
            )
        )
    }

    /// 按复合键汇总 Store 已知的子会话归属证据（P1-2a），供 K 路归并引擎计数前合并。
    func knownSubagentOwnershipByCanonicalKey(
        hostScope: HostScope
    ) -> [CanonicalSessionKey: SubagentOwnershipEvidence] {
        let cache = SessionStoreWorkspaceProjectionCache.cache(for: self)
        let revisions = cache.revisionSnapshot(for: self)
        let cacheKey = SessionStoreWorkspaceProjectionCache.SubagentOwnershipKey(
            hostScope: hostScope,
            sessionsRevision: revisions.sessionsRevision
        )
        return cache.subagentOwnership(key: cacheKey) {
            var map: [CanonicalSessionKey: SubagentOwnershipEvidence] = [:]
            for item in sessions {
                let evidence = SubagentOwnershipEvidence(session: item)
                guard evidence.isSubagent else { continue }
                let key = CanonicalSessionKey(session: item, hostScope: hostScope)
                map[key] = evidence.merged(with: map[key])
            }
            return map
        }
    }

    func removeWorkspaceDirectorySessionScopes(workspaceID: String) {
        contextStore.clearHarnessAccess(workspace: workspaceID)
        workspaceCreatedSessionIDsByKey = workspaceCreatedSessionIDsByKey.filter { $0.key.workspaceID != workspaceID }
        if sessionLibraryDirectoryResets.keys.contains(where: { $0.workspaceID == workspaceID }) {
            sessionLibraryDirectoryResets = sessionLibraryDirectoryResets.filter { $0.key.workspaceID != workspaceID }
        }
        let next = workspaceDirectorySessionIDsByKey.filter { $0.key.workspaceID != workspaceID }
        if next != workspaceDirectorySessionIDsByKey {
            workspaceDirectorySessionIDsByKey = next
        }
    }

    func removeWorkspaceDirectorySessionIDs(_ sessionIDs: Set<SessionID>) {
        guard !sessionIDs.isEmpty else { return }
        contextStore.clearHarnessAccess(revoking: sessionIDs)
        // 全局发现完整遍历后撤权的会话已经不存在，"本设备创建"的记忆也一起清掉。
        workspaceCreatedSessionIDsByKey = workspaceCreatedSessionIDsByKey.mapValues { $0.subtracting(sessionIDs) }
        let next = workspaceDirectorySessionIDsByKey.mapValues { $0.subtracting(sessionIDs) }
        if next != workspaceDirectorySessionIDsByKey {
            workspaceDirectorySessionIDsByKey = next
        }
    }

    @discardableResult
    func refreshDirectoryScopedSessionLibrary(
        workspace: AgentWorkspace,
        consistency: SessionListConsistency,
        restartFromFirst: Bool = false,
        preferredRuntimeProvider: String? = nil,
        primaryRuntimeProvider: String? = nil,
        client: any SessionStoreAPIClient,
        hostScope: HostScope,
        generation: Int,
        skippingRuntimes: Set<String> = [],
        coverage: SessionLibraryCoverage = SessionLibraryCoverage(),
        collectPage: @escaping @MainActor (SessionLibraryDirectoryBatchEntry) -> Void
    ) async -> DirectoryScopedLibraryRefreshOutcome {
        @MainActor func isCurrent() -> Bool {
            appStore.activeHostScope == hostScope && appStore.connectionGeneration == generation
                && !isAppInBackground && !Task.isCancelled
        }
        var outcome = DirectoryScopedLibraryRefreshOutcome(coverage: coverage)
        let runtimes = RuntimeFeatureSupport.runtimeProviders
        let orderedRuntimes = runtimes.filter { $0 == preferredRuntimeProvider }
            + runtimes.filter { $0 != preferredRuntimeProvider }
        @MainActor func fetch(_ runtimeProvider: String) async {
            guard isCurrent() else { return }
            if runtimeProvider != "codex" {
                do {
                    guard try await client.runtimeChannelAvailable(runtimeProvider: runtimeProvider) else { return }
                } catch {
                    outcome.coverage.recordFailure(error, runtime: runtimeProvider, directory: true)
                    return
                }
            }
            guard isCurrent() else { return }
            // 只有选中工作区的主渠道由 15 秒前台轮询维护，可以复用；
            // 其他渠道没有别的刷新来源，每轮都必须查询。主渠道未知时也不能跳过。
            if consistency == .fastIndexed, workspace.id == selectedProjectID,
               let primaryRuntimeProvider,
               Self.normalizedRuntimeProvider(runtimeProvider) == Self.normalizedRuntimeProvider(primaryRuntimeProvider) {
                let cached = directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: runtimeProvider)
                    .filter { !cachedPreviewSessionIDs.contains($0.id) }
                if !cached.isEmpty {
                    // 复用也是本轮目录依据；否则后续全局撤权会误删这些仍有效的行。
                    outcome.fetchedSessionIDs.formUnion(cached.map(\.id))
                    return
                }
            }
            // deepseek 由原生通道承接时走协调器：它管代次、single-flight 与失败保留旧页。
            // 未启用时这段完全不参与，下面照旧走既有 app-server 路径。
            if isNativeHarnessDirectoryEnabled,
               Self.normalizedRuntimeProvider(runtimeProvider) == Self.nativeHarnessRuntimeProvider {
                await refreshNativeHarnessDirectory(
                    workspace: workspace,
                    hostScope: hostScope
                )
                outcome.fetchedSessionIDs.formUnion(directoryScopedSessions(
                    workspaceID: workspace.id, runtimeProvider: runtimeProvider
                ).map(\.id))
                return
            }
            let result = await sessionLibraryPage(
                workspace: workspace,
                runtimeProvider: runtimeProvider,
                consistency: consistency,
                restartFromFirst: restartFromFirst,
                client: client,
                hostScope: hostScope,
                onFailure: { outcome.coverage.recordFailure($0, runtime: runtimeProvider, directory: true) }
            )
            guard isCurrent() else { return }
            guard let page = result.page else { return }
            outcome.coverage.recordPage(page, runtime: runtimeProvider)
            outcome.succeededRequestCount += 1
            outcome.fetchedSessionIDs.formUnion(page.sessions.filter {
                Self.normalizedRuntimeProvider($0.runtimeProvider ?? $0.source) == runtimeProvider
            }.map(\.id))
            collectPage(SessionLibraryDirectoryBatchEntry(
                workspace: result.workspace,
                runtimeProvider: runtimeProvider,
                page: page,
                requestedCursor: result.requestedCursor,
                requestLineage: result.requestLineage
            ))
        }
        await visitLibraryRuntimes(
            orderedRuntimes.filter { !skippingRuntimes.contains($0) },
            concurrently: consistency == .authoritative,
            operation: fetch
        )
        return outcome
    }

    /// 标记工作区横向分页拖动/减速态；停稳（`active == false`）后立即落库拖动期间暂缓的会话库批次。
    func setWorkspaceHorizontalScrollActive(_ active: Bool) {
        guard isWorkspaceHorizontalScrollActive != active else { return }
        isWorkspaceHorizontalScrollActive = active
        if !active {
            flushDeferredSessionLibraryCommitsIfIdle()
        }
    }

    func setConversationScrollActive(_ active: Bool, owner: UUID) {
        if active {
            scrollingConversationOwners.insert(owner)
        } else if scrollingConversationOwners.remove(owner) != nil {
            flushDeferredSessionLibraryCommitsIfIdle()
        }
    }

    func setSessionListScrollActive(_ active: Bool, owner: UUID) {
        if active {
            scrollingSessionListOwners.insert(owner)
        } else if scrollingSessionListOwners.remove(owner) != nil {
            flushDeferredSessionLibraryCommitsIfIdle()
        }
    }

    private var isVerticalScrollActive: Bool {
        !scrollingConversationOwners.isEmpty || !scrollingSessionListOwners.isEmpty
    }

    /// 横向翻页和详情滚动保留原有策略。仅列表纵滑时，首个可用页和主动刷新可越过等待，
    /// 但须先按接收顺序消化旧结果，避免停稳后旧批次覆盖新内容。
    private func shouldDeferLibraryCommit(allowDuringListScroll: Bool) -> Bool {
        if isWorkspaceHorizontalScrollActive || !scrollingConversationOwners.isEmpty { return true }
        guard !scrollingSessionListOwners.isEmpty else { return false }
        guard allowDuringListScroll else { return true }
        flushDeferredSessionLibraryCommits()
        return false
    }

    /// 工作区停稳时，不能让仍在滚动的会话继续拖延原本已能处理的撤权。
    func flushDeferredSessionLibraryCommitsIfIdle() {
        guard !isWorkspaceHorizontalScrollActive else { return }
        if isVerticalScrollActive {
            guard deferredSessionLibraryCommits.contains(where: { commit in
                guard case let .controlledGlobal(_, _, revoked, settled, _, _, _) = commit else { return false }
                return removesGlobalAccess(revoked: revoked, settled: settled)
            }) else { return }
        }
        flushDeferredSessionLibraryCommits()
    }

    private func removesGlobalAccess(revoked: Set<SessionID>, settled: Set<SessionID>?) -> Bool {
        // 某行即使保留目录来源，也可能已经失去全局发现资格。
        !revoked.isEmpty || settled.map { !controlledGlobalSessionIDs.isSubset(of: $0) } == true
    }

    func settlePreviousDiscoveryBeforeRefresh() {
        // 极长的连续滚动可能跨过下一轮刷新。先结算上一轮，再取本轮撤权基线。
        guard !isWorkspaceHorizontalScrollActive, isVerticalScrollActive,
              deferredSessionLibraryCommits.contains(where: {
                  if case .controlledGlobal = $0 { return true }
                  return false
              }) else { return }
        flushDeferredSessionLibraryCommits()
    }

    private func flushDeferredSessionLibraryCommits() {
        guard !deferredSessionLibraryCommits.isEmpty else {
            return
        }
        let pending = deferredSessionLibraryCommits
        deferredSessionLibraryCommits.removeAll()
        defer { codexSessionSync.deferredNotices.removeAll() }
        for commit in pending {
            switch commit {
            case let .selectedProjectPoll(workspace, result, scope, generation, token):
                guard appStore.activeHostScope == scope, sessionListGeneration == generation,
                      selectedProjectID == workspace.id,
                      isCurrentSessionPageRequest(projectID: workspace.id, token: token),
                      sessionListRecovery?.projectID != workspace.id else { continue }
                applyWorkspaceSessionFirstPage(
                    workspace: workspace,
                    page: result.page,
                    runtimeProvider: result.runtimeProvider,
                    consistency: .fastIndexed,
                    requestedCursor: result.requestedCursor,
                    requestLineage: result.requestLineage
                )
            case let .directoryBatch(
                entries,
                hostScope,
                generation,
                consistency,
                restartsFromFirst,
                settlement
            ):
                commitSessionLibraryDirectoryBatch(
                    entries,
                    hostScope: hostScope,
                    generation: generation,
                    consistency: consistency,
                    restartsFromFirst: restartsFromFirst,
                    settlement: settlement
                )
            case let .controlledGlobal(
                discovered,
                ids,
                revokedSessionIDs,
                settledControlledGlobalIDs,
                hostScope,
                generation,
                read
            ):
                commitControlledGlobalSessions(
                    discovered,
                    ids: ids,
                    revokedSessionIDs: revokedSessionIDs,
                    settledControlledGlobalIDs: settledControlledGlobalIDs,
                    hostScope: hostScope,
                    generation: generation,
                    discoveryRead: read
                )
            }
        }
    }

    func hasListableSessionLibraryPage(_ entry: SessionLibraryDirectoryBatchEntry) -> Bool {
        guard isCurrentWorkspaceIdentity(entry.workspace) else { return false }
        let runtime = Self.normalizedRuntimeProvider(entry.runtimeProvider)
        if let lineage = entry.requestLineage,
           !isCurrentSessionListRequestLineage(lineage, workspace: entry.workspace, runtimeProvider: runtime, page: entry.page) {
            return false
        }
        return entry.page.sessions.contains { session in
            Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == runtime
                && isListableSession(session)
        }
    }

    /// 目录阶段批量提交：若正处于列表或会话滚动期则暂缓至停稳，否则立刻一次合并写入 `sessions`。
    func commitOrDeferSessionLibraryDirectoryBatch(
        _ entries: [SessionLibraryDirectoryBatchEntry],
        hostScope: HostScope,
        generation: Int,
        consistency: SessionListConsistency,
        restartsFromFirst: Bool,
        settlement: SessionLibraryDirectorySettlement?
    ) {
        guard appStore.activeHostScope == hostScope,
              appStore.connectionGeneration == generation else {
            return
        }
        if shouldDeferLibraryCommit(allowDuringListScroll: consistency == .authoritative || settlement == .firstUsablePage) {
            var queuedEntries = entries
            // 停稳前旧页仍可能失效。把已到的候选页按顺序放入同一批，停稳时逐页校验并一次发布。
            if settlement == .firstUsablePage,
               case .directoryBatch(
                   var previousEntries, let previousScope, let previousGeneration,
                   let previousConsistency, let previousRestart, let previousSettlement
               ) = deferredSessionLibraryCommits.last,
               previousScope == hostScope,
               previousGeneration == generation,
               previousConsistency == consistency,
               previousRestart == restartsFromFirst,
               previousSettlement == .firstUsablePage {
                deferredSessionLibraryCommits.removeLast()
                previousEntries.append(contentsOf: entries)
                queuedEntries = previousEntries
            }
            deferredSessionLibraryCommits.append(.directoryBatch(
                entries: queuedEntries,
                hostScope: hostScope,
                generation: generation,
                consistency: consistency,
                restartsFromFirst: restartsFromFirst,
                settlement: settlement
            ))
            return
        }
        commitSessionLibraryDirectoryBatch(
            entries,
            hostScope: hostScope,
            generation: generation,
            consistency: consistency,
            restartsFromFirst: restartsFromFirst,
            settlement: settlement
        )
    }

    /// 跨「工作区 × 运行时」一次性校验、合并并提交目录页，整批最多触发一次 `sessions` 赋值与索引重建。
    func commitSessionLibraryDirectoryBatch(
        _ entries: [SessionLibraryDirectoryBatchEntry],
        hostScope: HostScope,
        generation: Int,
        consistency: SessionListConsistency,
        restartsFromFirst: Bool,
        settlement: SessionLibraryDirectorySettlement?
    ) {
        guard appStore.activeHostScope == hostScope,
              appStore.connectionGeneration == generation else {
            return
        }
        var nextDirectoryIDs = workspaceDirectorySessionIDsByKey
        var resets = sessionLibraryDirectoryResets
        var didReset = false
        var nextSessions = sessions
        var nextIndexByID = sessionIndexByID
        var allPreparedSessions: [AgentSession] = []
        var acceptedEntries: [(entry: SessionLibraryDirectoryBatchEntry, normalizedRuntime: String)] = []
        var acceptedFirstPageIDs: Set<SessionID> = []
        var acceptedLiveIDs = Set<SessionID>()
        var staleCachedIDsToPrune = Set<SessionID>()

        for entry in entries {
            guard isCurrentWorkspaceIdentity(entry.workspace) else { continue }
            let normalizedRuntime = Self.normalizedRuntimeProvider(entry.runtimeProvider)
            if let requestLineage = entry.requestLineage,
               !isCurrentSessionListRequestLineage(
                   requestLineage,
                   workspace: entry.workspace,
                   runtimeProvider: normalizedRuntime,
                   page: entry.page
               ) {
                continue
            }
            if normalizedRuntime == "codex",
               consistency == .authoritative,
               !restartsFromFirst,
               authoritativeWorkspaceSessionFirstPageContinuationCursor(
                   workspace: entry.workspace,
                   runtimeProvider: normalizedRuntime
               )
                != entry.requestedCursor {
                continue
            }

            let directoryKey = workspaceDirectoryScopeKey(for: entry.workspace, runtimeProvider: normalizedRuntime)
            let pageIDs = Set(entry.page.sessions.compactMap { item in
                Self.normalizedRuntimeProvider(item.runtimeProvider ?? item.source) == normalizedRuntime
                    ? item.id
                    : nil
            })
            let created = workspaceCreatedSessionIDsByKey[directoryKey] ?? []
            let replacing = consistency == .authoritative && entry.requestedCursor == nil
            reconcileSessionIndexWarmAliases(in: directoryKey, pageIDs: pageIDs, replacing: replacing)
            nextDirectoryIDs[directoryKey] = replacing
                ? pageIDs.union(created)
                : nextDirectoryIDs[directoryKey, default: []].union(pageIDs)
            if replacing, let reset = DirectoryPageReset(
                page: entry.page, previous: resets[directoryKey],
                membershipChanged: nextDirectoryIDs[directoryKey] != workspaceDirectorySessionIDsByKey[directoryKey]
            ) {
                resets[directoryKey] = reset
                didReset = true
            }

            let protectAuthoritative = consistency == .fastIndexed
                && shouldProtectAuthoritativeWorkspaceSessionFirstPage(
                    workspace: entry.workspace,
                    incomingConsistency: .fastIndexed,
                    runtimeProvider: normalizedRuntime
                )
            let pageSessions = sessions(entry.page, in: entry.workspace)
            let entryLiveIDs = Set(pageSessions.map(\.id))
            acceptedLiveIDs.formUnion(entryLiveIDs)
            if let scope = completedSessionIndexScope(
                for: entry.workspace, runtimeProvider: normalizedRuntime, page: entry.page,
                consistency: consistency, requestedCursor: entry.requestedCursor
            ) {
                staleCachedIDsToPrune.formUnion(
                    staleCachedPreviewSessionIDs(
                        in: nextSessions,
                        scope: scope,
                        keepingLiveIDs: entryLiveIDs
                    )
                )
            }
            if settlement == .firstUsablePage {
                acceptedFirstPageIDs.formUnion(pageIDs)
            }
            for row in pageSessions {
                allPreparedSessions.append(mergeSessionIntoBatch(
                    row, preservingScan: protectAuthoritative && !isCachedPreviewSession(row.id),
                    sessions: &nextSessions, indexByID: &nextIndexByID
                ))
            }
            acceptedEntries.append((entry, normalizedRuntime))
        }

        // 只在实际提交时撤销旧游标。滚动期间延迟的批次和已过期的响应不应提前打断翻页。
        if didReset {
            sessionLibraryDirectoryResets = resets
        }
        if nextDirectoryIDs != workspaceDirectorySessionIDsByKey {
            workspaceDirectorySessionIDsByKey = nextDirectoryIDs
        }
        if !acceptedEntries.isEmpty {
            let prunedStale = staleCachedIDsToPrune.subtracting(acceptedLiveIDs)
            if !prunedStale.isEmpty {
                nextSessions.removeAll { prunedStale.contains($0.id) }
            }
        }
        if !allPreparedSessions.isEmpty {
            ingestSessionContexts(allPreparedSessions)
        }
        if !acceptedEntries.isEmpty {
            commitLiveSessionIndex(nextSessions, liveIDs: acceptedLiveIDs)
        }
        for (entry, normalizedRuntime) in acceptedEntries {
            if normalizedRuntime == "codex" {
                updateWorkspaceSessionFirstPageState(
                    workspace: entry.workspace,
                    page: entry.page,
                    consistency: consistency,
                    requestedCursor: entry.requestedCursor,
                    runtimeProvider: normalizedRuntime
                )
                recordWorkspaceSessionFirstPageCompletion(
                    workspace: entry.workspace,
                    page: entry.page,
                    consistency: consistency,
                    runtimeProvider: normalizedRuntime
                )
            }
            clearWorkspaceUnavailable(entry.workspace.id)
        }
        // 以整批落库后的行判断是否可展示。稀疏页可能继承到最新的子会话归属。
        if settlement == .completedDirectoryPhase || acceptedFirstPageIDs.contains(where: { id in
            sessionsByID[id].map(isListableSession) == true
        }) {
            settleInitialSessionLibrary(profileID: hostScope.profileID)
        }
    }

    /// 全局发现与撤权批量提交：拖动期暂缓至停稳（同代次累计中间快照直接被最终快照覆盖）。
    func commitOrDeferControlledGlobalSessions(
        _ discovered: [SessionsPage],
        ids: Set<SessionID>,
        revokedSessionIDs: Set<SessionID>,
        settledControlledGlobalIDs: Set<SessionID>?,
        hostScope: HostScope,
        generation: Int,
        authoritative: Bool = false,
        discoveryRead: SessionListRead? = nil
    ) {
        guard appStore.activeHostScope == hostScope,
              appStore.connectionGeneration == generation else {
            return
        }
        // 纵向滚动只推迟后台列表刷新。撤权仍按原时序处理，先消费旧批次以免其事后回填。
        if !isWorkspaceHorizontalScrollActive,
           removesGlobalAccess(revoked: revokedSessionIDs, settled: settledControlledGlobalIDs) {
            flushDeferredSessionLibraryCommits()
        } else if shouldDeferLibraryCommit(allowDuringListScroll: authoritative || sessions.isEmpty) {
            if !revokedSessionIDs.isEmpty {
                // 切机时新首屏异步编码，快速切回也不能命中上次留下的旧首屏。
                hostWarmSnapshotCache.remove(profileID: hostScope.profileID)
            }
            let commit = DeferredSessionLibraryCommit.controlledGlobal(
                discovered: discovered,
                ids: ids,
                revokedSessionIDs: revokedSessionIDs,
                settledControlledGlobalIDs: settledControlledGlobalIDs,
                hostScope: hostScope,
                generation: generation,
                read: discoveryRead ?? beginWorkspaceTrackingRead()
            )
            // 同一轮全局发现的中间首轮快照（无撤权/未结算）会被后续累计快照完整超集覆盖，避免停稳后重复落库。
            if let lastIndex = deferredSessionLibraryCommits.indices.last,
               case let .controlledGlobal(_, _, previousRevoked, previousSettled, previousHostScope, previousGeneration, _) = deferredSessionLibraryCommits[lastIndex],
               previousRevoked.isEmpty,
               previousSettled == nil,
               previousHostScope == hostScope,
               previousGeneration == generation {
                deferredSessionLibraryCommits[lastIndex] = commit
            } else {
                deferredSessionLibraryCommits.append(commit)
            }
            return
        }
        commitControlledGlobalSessions(
            discovered,
            ids: ids,
            revokedSessionIDs: revokedSessionIDs,
            settledControlledGlobalIDs: settledControlledGlobalIDs,
            hostScope: hostScope,
            generation: generation,
            discoveryRead: discoveryRead
        )
    }

    /// 一次性原子提交全局发现结果与授权撤权，最多触发一次 `sessions` 写入与索引重建。
    func commitControlledGlobalSessions(
        _ discovered: [SessionsPage],
        ids: Set<SessionID>,
        revokedSessionIDs: Set<SessionID>,
        settledControlledGlobalIDs: Set<SessionID>?,
        hostScope: HostScope,
        generation: Int,
        discoveryRead: SessionListRead? = nil
    ) {
        guard appStore.activeHostScope == hostScope,
              appStore.connectionGeneration == generation else {
            return
        }
        var superseded = Set<SessionID>()
        if let read = discoveryRead, !read.canShare || read.invalidatedWorkspaces?.isEmpty == false {
            for page in discovered {
                for row in page.sessions where !canApplyDiscoveredSession(row, from: read) {
                    superseded.insert(row.id)
                }
            }
            for id in settledControlledGlobalIDs ?? ids where !read.canSeed(id) {
                superseded.insert(id)
            }
        }
        // 过时行既不能授予新资格，也不能把原来只在全局可见的工作树降为普通目录行。
        let retained = controlledGlobalSessionIDs.intersection(superseded).subtracting(revokedSessionIDs)
        let targetControlledIDs = (settledControlledGlobalIDs ?? controlledGlobalSessionIDs.union(ids))
            .subtracting(superseded).union(retained)
        if targetControlledIDs != controlledGlobalSessionIDs {
            controlledGlobalSessionIDs = targetControlledIDs
        }
        if !revokedSessionIDs.isEmpty {
            invalidateSessionListRequests(revoking: revokedSessionIDs)
            removeWorkspaceDirectorySessionIDs(revokedSessionIDs)
            // 远端搜索是独立于 canonical sessions 的增强缓存。若不同时清理，
            // 激活搜索后会把已撤权的外部 Worktree Thread 再投影回完整列表。
            let retainedRemoteSearchResults = remoteSessionSearchResults.filter {
                !revokedSessionIDs.contains($0.id)
            }
            if retainedRemoteSearchResults != remoteSessionSearchResults {
                remoteSessionSearchResults = retainedRemoteSearchResults
            }
            for sessionID in revokedSessionIDs {
                remoteSessionSearchSnippetByID.removeValue(forKey: sessionID)
            }
        }
        var next = sessions
        var indexByID = sessionIndexByID
        var lookup = DirectorySessionLookup()
        let preparedDiscovered = discovered.flatMap { page in
            page.sessions.compactMap { row -> AgentSession? in
                guard !superseded.contains(row.id) else { return nil }
                var latest = sessionPreservingObservedCompletion(row, requestedAt: page.requestedAt)
                if controlledGlobalSessionIDs.contains(latest.id),
                   let workspace = lookup.workspace(for: latest, in: self) {
                    latest = session(latest, in: workspace)
                }
                return mergeSessionIntoBatch(latest, sessions: &next, indexByID: &indexByID)
            }
        }
        if !preparedDiscovered.isEmpty {
            ingestSessionContexts(preparedDiscovered)
        }
        if !revokedSessionIDs.isEmpty {
            next.removeAll { revokedSessionIDs.contains($0.id) }
            sessionIndexDiskCache.removeSessions(
                ids: revokedSessionIDs, profileID: hostScope.profileID, now: sessionListNow()
            )
        }
        if !preparedDiscovered.isEmpty || !revokedSessionIDs.isEmpty {
            commitLiveSessionIndex(next, liveIDs: Set(preparedDiscovered.map(\.id)).subtracting(revokedSessionIDs))
        }
    }

    /// 工作区详情按 Runtime 独立分页。Codex 首屏复用 canonical single-flight，
    /// opaque cursor 和 Claude 请求仍独立归属于当前 Runtime。
    func workspaceRuntimeSessionsPage(
        projectID: String,
        runtimeProvider: String,
        cursor: String?,
        limit: Int,
        excludingListableSessionIDs: Set<SessionID> = [],
        restartFromFirst: Bool = false,
        fillsPresentationWindow: Bool = true,
        preservesWireOrder: Bool = false,
        isRequestCurrent: (() -> Bool)? = nil
    ) async throws -> SessionsPage {
        guard isRequestCurrent?() != false,
              let workspace = ensureWorkspaceForKnownProjectID(projectID) else {
            throw CancellationError()
        }
        let generation = sessionListGeneration
        let lease = try captureProjectsGitHostLease()
        let normalizedRuntime = Self.normalizedRuntimeProvider(runtimeProvider)
        let directoryKey = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: normalizedRuntime)
        let resetID = sessionLibraryDirectoryResets[directoryKey]?.id
        let continuationRead = cursor.map { _ in
            beginIndependentSessionListRequest(
                for: workspace, hostScope: lease.scope, runtimeProvider: normalizedRuntime
            )
        }
        let requestedLimit = max(1, limit)
        let baseContext = WorkspaceSwipeSignpost.rpcContext
        let resolvedMode = baseContext?.mode ?? .single
        let propagatedContext = WorkspaceSwipeSignpost.derivedRPCContext(
            workspaceID: workspace.id,
            runtime: normalizedRuntime,
            mode: resolvedMode,
            attemptKind: baseContext?.attemptKind ?? .primary,
            isRetry: baseContext?.isRetry ?? false
        )
        // 「全部」模式已由 pumpPages 记录请求尝试与重试上下文；单运行时与后台调用在此补齐尝试埋点（非实发 RPC）。
        let standaloneAttemptToken = resolvedMode == .all
            ? nil
            : WorkspaceSwipeSignpost.beginRefreshAttempt(
                workspaceID: workspace.id,
                runtime: normalizedRuntime,
                mode: resolvedMode,
                isRetry: propagatedContext.isRetry
            )
        var standaloneAttemptOutcome = "err"
        defer {
            WorkspaceSwipeSignpost.endRefreshAttempt(standaloneAttemptToken, outcome: standaloneAttemptOutcome)
        }
        let page: SessionsPage
        var canonicalFirstPageResult: SessionListFirstPageResult?
        var directFirstPageLineage: SessionListRead?
        do {
            if normalizedRuntime == "codex",
               cursor == nil,
               excludingListableSessionIDs.isEmpty {
                // Host 切换后的 refreshAll 与工作区 View 会同时请求 Codex 首屏。直接调用
                // client 会让后发 thread/list 被 app-server 以 -32080 拒绝。
                let result = try await WorkspaceSwipeSignpost.$rpcContext.withValue(propagatedContext) {
                    try await sessionListFirstPage(
                        workspace: workspace,
                        limit: requestedLimit,
                        // 非手动下拉刷新复用既有 2s 权威首屏短缓存；手动下拉（restartFromFirst == true）始终绕过缓存。
                        reuseRecent: !restartFromFirst,
                        consistency: .authoritative,
                        source: .workspaceForeground,
                        restartFromFirst: restartFromFirst,
                        client: lease.client,
                        hostScope: lease.scope,
                        runtimeProvider: normalizedRuntime,
                        fillsPresentationWindow: fillsPresentationWindow,
                        isRequestCurrent: isRequestCurrent
                    )
                }
                canonicalFirstPageResult = result
                page = result.page
            } else {
                let queuedFirstPage = cursor == nil ? currentSessionListRequestLineage(
                    workspace: workspace, hostScope: lease.scope, runtimeProvider: normalizedRuntime
                ) : nil
                directFirstPageLineage = queuedFirstPage
                page = try await WorkspaceSwipeSignpost.$rpcContext.withValue(propagatedContext) {
                    let requestKey = WorkspaceRuntimePageRequests.Key(
                        hostScope: lease.scope,
                        generation: generation,
                        workspacePath: standardizedSessionListPath(workspace.path),
                        runtimeProvider: normalizedRuntime
                    )
                    return try await workspaceRuntimePageRequests.run(key: requestKey, while: {
                        guard self.isCurrentSessionListRequest(generation), self.isCurrentWorkspaceIdentity(workspace, hostScope: lease.scope),
                              isRequestCurrent?() != false else { return false }
                        guard let queuedFirstPage else { return continuationRead?.workspaceIsValid == true }
                        return self.isCurrentSessionListRequestLineage(
                            queuedFirstPage, workspace: workspace, hostScope: lease.scope, runtimeProvider: normalizedRuntime
                        )
                    }) { canContinue in
                        try await self.sessionListPageFillingPresentationWindow(
                            client: lease.client,
                            workspace: workspace,
                            runtimeProvider: normalizedRuntime,
                            cursor: cursor,
                            limit: requestedLimit,
                            consistency: .authoritative,
                            source: cursor == nil ? .workspaceForeground : .workspaceLoadMore,
                            expectedHostScope: lease.scope,
                            excludingListableSessionIDs: excludingListableSessionIDs,
                            fillsPresentationWindow: fillsPresentationWindow,
                            firstPageRead: queuedFirstPage,
                            isRequestCurrent: canContinue
                        )
                    }
                }
            }
            try requireCurrentProjectsGitHost(lease)
            // 「全部」页可能在手动刷新的任务返回前切走，必须在写入 canonical Store 前确认调用权。
            guard isCurrentSessionListRequest(generation), isRequestCurrent?() != false, continuationRead?.accepts(page) != false,
                  cursor == nil || sessionLibraryDirectoryResets[directoryKey]?.id == resetID,
                  isCurrentWorkspaceIdentity(workspace, hostScope: lease.scope) else {
                throw CancellationError()
            }
            if let requestLineage = canonicalFirstPageResult?.requestLineage ?? directFirstPageLineage,
               !isCurrentSessionListRequestLineage(
                   requestLineage,
                   workspace: workspace,
                   hostScope: lease.scope,
                   runtimeProvider: normalizedRuntime,
                   page: page
               ) {
                // 旧首屏即使稍后在 apply 阶段会被拒绝，也不能先覆盖目录成员集合。
                throw CancellationError()
            }
            standaloneAttemptOutcome = "ok"
        } catch {
            guard isCurrentSessionListRequest(generation), isRequestCurrent?() != false else {
                standaloneAttemptOutcome = "cancelled"
                throw CancellationError()
            }
            standaloneAttemptOutcome = isCancellationError(error)
                ? "cancelled"
                : (sessionListPolicyFailure(from: error) != nil ? "rate_limited" : "err")
            throw error
        }

        if cursor == nil {
            sessionLibraryDirectoryResets[directoryKey]?.recordPagerFirstPage(page)
        }
        recordWorkspaceDirectorySessionPage(
            page.sessions,
            in: workspace,
            runtimeProvider: normalizedRuntime,
            replacing: cursor == nil
        )
        if let canonicalFirstPageResult {
            // 复用 canonical 请求也必须提交同一条 authoritative cursor 的推进结果；
            // 否则 child-dense 首屏会反复从旧 continuation 重拉，View 与 Store 看到两套进度。
            _ = applyWorkspaceSessionFirstPage(
                workspace: workspace,
                page: page,
                runtimeProvider: normalizedRuntime,
                consistency: .authoritative,
                requestedCursor: canonicalFirstPageResult.requestedCursor,
                // Runtime 页面只拿到 Codex rows，不能整页替换并误删同工作区已缓存的
                // Claude 会话或旧分页；沿用该入口原先的 merge-only 展示语义。
                preserveAllLoaded: true,
                restartsFromFirst: restartFromFirst,
                directoryPageAlreadyRecorded: true,
                requestLineage: canonicalFirstPageResult.requestLineage
            )
        } else {
            mergeSessionPage(
                sessions(page, in: workspace),
                completedScope: completedSessionIndexScope(
                    for: workspace, runtimeProvider: normalizedRuntime, page: page,
                    consistency: .authoritative, requestedCursor: cursor
                )
            )
            clearWorkspaceUnavailable(workspace.id)
        }

        // 沿用本页顺序，只返回实际落库的行，避免为返回值先消费一次暂存推送。
        let listable = page.sessions.compactMap { sessionsByID[$0.id] }.filter { session in
            isListableSession(session)
                && !excludingListableSessionIDs.contains(session.id)
                && Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == normalizedRuntime
        }
        return SessionsPage(
            sessions: preservesWireOrder ? listable : SessionIndexStore.sortedSessions(listable),
            // 限流时回退的过期页只供当前筛选展示，不能作为其他筛选的新快照。
            requestedAt: canonicalFirstPageResult?.isStale == true ? nil : page.requestedAt,
            nextCursor: page.nextCursor,
            hasMore: page.hasMore,
            listMeta: page.listMeta,
            rawSortEvidenceBySessionID: page.rawSortEvidenceBySessionID,
            observedAdvancedPageCount: page.observedAdvancedPageCount
        )
    }
}
