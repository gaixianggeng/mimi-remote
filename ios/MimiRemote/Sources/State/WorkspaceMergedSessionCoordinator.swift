import Foundation
import Observation
import SwiftUI

/// 合并浏览工作区会话列表的唯一键（区分主机、工作区路径与已启用运行时集合）。
struct WorkspaceMergedPresentationKey: Hashable {
    let hostScope: HostScope
    let workspaceID: String
    let workspacePath: String
    let enabledRuntimes: [WorkspaceSessionRuntimeChoice]
}

/// 合并浏览首屏任务触发键，供 `WorkspaceRootView` 的 `.task(id:)` 观察。
/// 不包含会随首波返回而翻转的 `needsInitialLoad`，避免第一波完成后取消仍在执行的后续波次。
struct WorkspaceMergedSessionRefreshScope: Equatable {
    let key: WorkspaceMergedPresentationKey?
    let hasNoConfiguredHost: Bool

    @MainActor
    init(key: WorkspaceMergedPresentationKey?, sessionStore: SessionStore, hasNoConfiguredHost: Bool) {
        self.key = Self.canLoadPages(in: sessionStore) ? key : nil
        self.hasNoConfiguredHost = hasNoConfiguredHost
    }

    @MainActor
    static func canLoadPages(in sessionStore: SessionStore) -> Bool {
        let appStore = sessionStore.appStore
        // Credentials can return before RootView finishes recovering the Tailcat connection.
        return !sessionStore.isAppInBackground && !appStore.isCredentialMemorySuspended
            && (!appStore.isTailcatExperimentModeEnabled || appStore.tailcatExperimentEndpoint != nil)
    }
}

/// 单个 `WorkspaceMergedPresentationKey` 专属的可观察槽位。
/// 只有当该 key 对应的槽位数据变化（刷新、续页、运行时可用性对账、移除或 `resetAll()`）时才递增 `revision`，
/// 将 SwiftUI 视图失效严格隔离在目标合并详情页，避免波及 `WorkspaceRootView` 与其他已挂载页面。
@MainActor
@Observable
final class WorkspaceMergedPageObservationSlot {
    fileprivate(set) var revision: UInt64 = 0

    fileprivate func markChanged() {
        revision &+= 1
    }
}

/// `@MainActor` 合并工作区会话列表协调器：
/// - 驱动 `WorkspaceMergedSessionEngine` 与 `SessionListRPCBudgetLedger`；
/// - 受控并发（`maxConcurrentRPCs = 2`、单路 `<= 12`、总预算 `<= 16`）拉取已启用运行时首屏与续页；
/// - 复用 `SessionStore.workspaceRuntimeSessionsPage`（保留 Codex canonical single-flight、Claude/Agy WS 与 DeepSeek 原生 HTTP 通道）；
/// - 隔离单路不可用/失败，不让一个坏通道拖垮「全部」列表；
/// - 按 `WorkspaceMergedPresentationKey` 提供逐页 `@Observable` 观察槽，不向根视图或其他页面广播整表变更。
@MainActor
final class WorkspaceMergedSessionCoordinator {
    private struct Slot {
        var engine: WorkspaceMergedSessionEngine
        var budget: SessionListRPCBudgetLedger
        var visibleLimit: Int
        var isLoading: Bool = false
        var shouldResumeInterruptedRefresh = false
        var activeInvocationID: UUID?
        var previousRefreshStreams: [WorkspaceSessionRuntimeChoice: WorkspaceMergedSessionEngine.StreamState] = [:]
        var errorMessage: String?
        var revision: UInt64 = 0

        mutating func finishInvocation(wasInterrupted: Bool = false) {
            let wasRefreshing = isLoading
            activeInvocationID = nil
            isLoading = false
            engine.normalizeLoadingStreams()
            // 刷新可能只提交了部分通道。同步恢复还没拿到新页的旧流，不等迟到的任务收尾。
            for (runtime, previous) in previousRefreshStreams where previous.hasRestorablePage {
                if engine.streams[runtime]?.status == .idle {
                    engine.restoreStream(runtime, from: previous)
                }
            }
            previousRefreshStreams.removeAll()
            if wasInterrupted && wasRefreshing {
                shouldResumeInterruptedRefresh = engine.streams.values.contains(where: \.canFetchMore)
            }
        }
    }

    private struct ProjectionCacheKey: Hashable {
        let sessionStoreID: ObjectIdentifier
        let presentationKey: WorkspaceMergedPresentationKey
        let activeHostScope: HostScope
        let workspaceName: String?
        let workspacePath: String?
        let slotRevision: UInt64?
        let visibleLimit: Int
        let budgetExhausted: Bool
        let storeRevisions: WorkspaceProjectionRevisionSnapshot
    }

    private struct ProjectionCacheEntry {
        let key: ProjectionCacheKey
        let projection: WorkspaceMergedProjection
    }

    private static let maxCachedProjections = 64

    private var slots: [WorkspaceMergedPresentationKey: Slot] = [:]
    private var pendingRuntimeRefresh: [WorkspaceMergedPresentationKey: AsyncStream<Void>.Continuation] = [:]
    private var observationSlots: [WorkspaceMergedPresentationKey: WorkspaceMergedPageObservationSlot] = [:]
    private var nextSlotRevision: UInt64 = 0
    private var projectionCacheByKey: [WorkspaceMergedPresentationKey: ProjectionCacheEntry] = [:]
    private(set) var projectionCacheHitCount = 0
    private(set) var projectionCacheMissCount = 0

    /// 返回指定合并页专属的可观察槽位；调用方读取 `slot.revision` 即可仅订阅该页变更。
    func observationSlot(for key: WorkspaceMergedPresentationKey) -> WorkspaceMergedPageObservationSlot {
        if let existing = observationSlots[key] {
            return existing
        }
        let created = WorkspaceMergedPageObservationSlot()
        observationSlots[key] = created
        return created
    }

    private func storeSlot(_ slot: Slot, for key: WorkspaceMergedPresentationKey) {
        var next = slot
        nextSlotRevision &+= 1
        next.revision = nextSlotRevision
        slots[key] = next
        if next.activeInvocationID == nil, let waiter = pendingRuntimeRefresh.removeValue(forKey: key) {
            waiter.yield(())
            waiter.finish()
        }
        projectionCacheByKey.removeValue(forKey: key)
        observationSlots[key]?.markChanged()
    }

    func hasLoadedFirstPage(for key: WorkspaceMergedPresentationKey) -> Bool {
        guard let slot = slots[key] else { return false }
        let active = slot.engine.streams.values.filter { !$0.status.isHostDisabled }
        if active.isEmpty {
            return !slot.engine.streams.isEmpty
        }
        return active.contains { $0.hasLoadedAnyPage || $0.status.isUnavailableOrFailed }
    }

    func needsInitialPages(for key: WorkspaceMergedPresentationKey) -> Bool {
        guard let slot = slots[key] else { return true }
        return slot.activeInvocationID == nil
            && (slot.shouldResumeInterruptedRefresh || slot.engine.streams.values.contains { $0.status == .idle })
    }

    func loadState(for key: WorkspaceMergedPresentationKey) -> WorkspaceSessionLoadState {
        guard let slot = slots[key] else { return .idle }
        if slot.isLoading {
            return .loading
        }
        let active = slot.engine.streams.values.filter { !$0.status.isHostDisabled }
        if let errorMessage = slot.errorMessage,
           !active.isEmpty,
           active.allSatisfy({ $0.status.isUnavailableOrFailed }) {
            return .failed(errorMessage)
        }
        return hasLoadedFirstPage(for: key) ? .loaded : .idle
    }

    func projection(
        for key: WorkspaceMergedPresentationKey,
        sessionStore: SessionStore
    ) -> WorkspaceMergedProjection {
        let slot = slots[key]
        let workspace = sessionStore.workspacesByID[key.workspaceID]
        let storeRevisions = sessionStore.workspaceProjectionRevisionSnapshot()
        let resolvedVisibleLimit = slot?.visibleLimit ?? SessionStore.initialSessionPageLimit
        let resolvedBudgetExhausted = slot?.budget.isTotalBudgetExhausted ?? false
        let cacheKey = ProjectionCacheKey(
            sessionStoreID: ObjectIdentifier(sessionStore),
            presentationKey: key,
            activeHostScope: sessionStore.appStore.activeHostScope,
            workspaceName: workspace?.name,
            workspacePath: workspace.map { sessionStore.standardizedSessionListPath($0.path) },
            slotRevision: slot?.revision,
            visibleLimit: resolvedVisibleLimit,
            budgetExhausted: resolvedBudgetExhausted,
            storeRevisions: storeRevisions
        )
        if let cached = projectionCacheByKey[key], cached.key == cacheKey {
            projectionCacheHitCount &+= 1
            return cached.projection
        }

        projectionCacheMissCount &+= 1
        let enabledProviders = key.enabledRuntimes.map(\.runtimeProvider)
        let cachedFallback = sessionStore.directoryScopedSessionsUnsorted(
            workspaceID: key.workspaceID,
            runtimeProviders: enabledProviders
        )
        let canonicalByKey = canonicalSessionMap(
            cachedFallback,
            hostScope: key.hostScope
        )
        let knownOwnership = sessionStore.knownSubagentOwnershipByCanonicalKey(
            hostScope: key.hostScope
        )
        let archivedKeys = archivedCanonicalKeys(
            sessionStore: sessionStore,
            hostScope: key.hostScope,
            engine: slot?.engine,
            canonicalByKey: canonicalByKey
        )
        let createdSessions = newlyCreatedSessions(
            for: key,
            cachedFallback: cachedFallback,
            sessionStore: sessionStore
        )
        let localActivityKeys = localActivityCanonicalKeys(
            for: cachedFallback,
            sessionStore: sessionStore,
            hostScope: key.hostScope
        )

        let computed: WorkspaceMergedProjection
        if cacheKey.activeHostScope != key.hostScope {
            computed = WorkspaceMergedSessionEngine(hostScope: key.hostScope, enabledRuntimes: key.enabledRuntimes)
                .projection(targetVisibleCount: SessionStore.initialSessionPageLimit)
        } else if let slot {
            computed = slot.engine.projection(
                targetVisibleCount: slot.visibleLimit,
                cachedFallbackSessions: cachedFallback,
                canonicalByKey: canonicalByKey,
                knownOwnership: knownOwnership,
                archivedKeys: archivedKeys,
                newlyCreatedSessions: createdSessions,
                budgetExhausted: resolvedBudgetExhausted,
                localActivityKeys: localActivityKeys
            )
        } else {
            let transientEngine = WorkspaceMergedSessionEngine(
                hostScope: key.hostScope,
                enabledRuntimes: key.enabledRuntimes
            )
            computed = transientEngine.projection(
                targetVisibleCount: SessionStore.initialSessionPageLimit,
                cachedFallbackSessions: cachedFallback,
                canonicalByKey: canonicalByKey,
                knownOwnership: knownOwnership,
                archivedKeys: archivedKeys,
                newlyCreatedSessions: createdSessions,
                localActivityKeys: localActivityKeys
            )
        }
        if projectionCacheByKey.count >= Self.maxCachedProjections, projectionCacheByKey[key] == nil {
            projectionCacheByKey.removeAll(keepingCapacity: true)
        }
        projectionCacheByKey[key] = ProjectionCacheEntry(key: cacheKey, projection: computed)
        return computed
    }

    func refresh(
        project: AgentProject,
        key: WorkspaceMergedPresentationKey,
        sessionStore: SessionStore,
        restartFromFirst: Bool = false,
        reason: WorkspaceSwipeSignpost.RefreshReason = .initial,
        resumingMissingFirstPages: Bool = false
    ) async {
        guard !Task.isCancelled, sessionStore.appStore.activeHostScope == key.hostScope else { return }
        if resumingMissingFirstPages {
            guard WorkspaceMergedSessionRefreshScope.canLoadPages(in: sessionStore),
                  needsInitialPages(for: key) else { return }
        }
        let existing = slots[key]
        let resetsStreams = existing == nil || !resumingMissingFirstPages
        let logicalToken = WorkspaceSwipeSignpost.beginLogicalRefresh(
            workspaceID: key.workspaceID,
            runtime: "all",
            mode: .all,
            reason: reason
        )
        var logicalOutcome: WorkspaceSwipeSignpost.LogicalOutcome = .cancelled
        defer { WorkspaceSwipeSignpost.endLogicalRefresh(logicalToken, outcome: logicalOutcome) }
        pruneStaleEnabledRuntimeSlots(keeping: key)
        let invocationID = UUID()
        var slot = existing ?? Slot(
            engine: WorkspaceMergedSessionEngine(
                hostScope: key.hostScope,
                enabledRuntimes: key.enabledRuntimes
            ),
            budget: SessionListRPCBudgetLedger(),
            visibleLimit: SessionStore.initialSessionPageLimit
        )
        slot.finishInvocation()
        let previousStreams = slot.engine.streams
        if resetsStreams {
            slot.previousRefreshStreams = previousStreams
        }
        slot.budget = SessionListRPCBudgetLedger()
        slot.isLoading = true
        slot.shouldResumeInterruptedRefresh = false
        slot.activeInvocationID = invocationID
        if resetsStreams {
            slot.errorMessage = nil
        }
        storeSlot(slot, for: key)

        // 仅在主机尚无可用通道或某通道此前发生真实故障时重探可用性；
        // 不在每次下拉刷新时重探主机主动关闭的通道（避免制造多余 503 与延迟）。
        if restartFromFirst {
            let shouldRecheckAll = sessionStore.availableRuntimeProviders.isEmpty
            let runtimesToProbe = key.enabledRuntimes.filter { runtime in
                if shouldRecheckAll { return true }
                return previousStreams[runtime]?.status.isUnavailableOrFailed == true
            }
            for runtime in runtimesToProbe {
                guard !Task.isCancelled,
                      slots[key]?.activeInvocationID == invocationID,
                      sessionStore.appStore.activeHostScope == key.hostScope else { break }
                _ = await sessionStore.retryRuntimeAvailability(runtime.runtimeProvider)
            }
        }
        guard var currentSlot = slots[key], currentSlot.activeInvocationID == invocationID else {
            let hostChanged = sessionStore.appStore.activeHostScope != key.hostScope
            let (outcome, cause) = Self.staleSlotOutcomeAndCause(
                isTaskCancelled: Task.isCancelled,
                hostChanged: hostChanged
            )
            logicalOutcome = outcome
            WorkspaceSwipeSignpost.recordCancel(
                layer: .pageTask,
                mode: .all,
                workspaceID: key.workspaceID,
                runtime: "all",
                cause: cause
            )
            return
        }
        if resetsStreams && !Task.isCancelled {
            currentSlot.engine.resetForRefresh(
                availableRuntimeProviders: sessionStore.availableRuntimeProviders,
                confirmedUnavailableRuntimeProviders: sessionStore.confirmedUnavailableRuntimeProviders
            )
            currentSlot.visibleLimit = SessionStore.initialSessionPageLimit
            storeSlot(currentSlot, for: key)
        }

        let pumpSummary = await pumpPages(
            project: project,
            key: key,
            invocationID: invocationID,
            sessionStore: sessionStore,
            restartFromFirst: restartFromFirst
        )

        guard var finalSlot = slots[key], finalSlot.activeInvocationID == invocationID else {
            let hostChanged = sessionStore.appStore.activeHostScope != key.hostScope
                || pumpSummary.abortedCause == .hostChange
            let (outcome, cause) = Self.staleSlotOutcomeAndCause(
                isTaskCancelled: Task.isCancelled,
                hostChanged: hostChanged
            )
            logicalOutcome = outcome
            WorkspaceSwipeSignpost.recordCancel(
                layer: .pageTask,
                mode: .all,
                workspaceID: key.workspaceID,
                runtime: "all",
                cause: cause
            )
            return
        }
        finalSlot.finishInvocation(wasInterrupted: Task.isCancelled)
        storeSlot(finalSlot, for: key)
        let hostChanged = sessionStore.appStore.activeHostScope != key.hostScope
            || pumpSummary.abortedCause == .hostChange
        if Task.isCancelled || hostChanged {
            logicalOutcome = .cancelled
            WorkspaceSwipeSignpost.recordCancel(
                layer: .pageTask,
                mode: .all,
                workspaceID: key.workspaceID,
                runtime: "all",
                cause: hostChanged ? .hostChange : .scopeChange
            )
        } else if pumpSummary.abortedCause == .invocationSuperseded {
            logicalOutcome = .superseded
            WorkspaceSwipeSignpost.recordCancel(
                layer: .pageTask,
                mode: .all,
                workspaceID: key.workspaceID,
                runtime: "all",
                cause: .invocationSuperseded
            )
        } else {
            logicalOutcome = Self.resolvedLogicalOutcome(
                summary: pumpSummary,
                streams: finalSlot.engine.streams.values
            )
        }
    }

    /// 响应冷启动/切主机后 `sessionStore.availableRuntimeProviders` 的异步探测扩展：
    /// 仅把当前为 `.hostDisabled` 但已变为可用的运行时恢复为 `.idle` 并补拉首屏，不清空已加载的流。
    func reconcileAvailableRuntimeProviders(
        project: AgentProject,
        key: WorkspaceMergedPresentationKey,
        sessionStore: SessionStore
    ) async {
        guard !Task.isCancelled, sessionStore.appStore.activeHostScope == key.hostScope,
              WorkspaceMergedSessionRefreshScope.canLoadPages(in: sessionStore) else { return }
        pruneStaleEnabledRuntimeSlots(keeping: key)
        guard var slot = slots[key] else { return }
        let outcome = slot.engine.reconcileAvailableRuntimeProviders(
            sessionStore.availableRuntimeProviders,
            confirmedUnavailableRuntimeProviders: sessionStore.confirmedUnavailableRuntimeProviders
        )
        guard outcome.didMutate else { return }
        guard outcome.didReviveAnyStream else {
            storeSlot(slot, for: key)
            return
        }

        slot.finishInvocation()
        let invocationID = UUID()
        slot.activeInvocationID = invocationID
        slot.budget = SessionListRPCBudgetLedger()
        storeSlot(slot, for: key)

        await pumpPages(
            project: project,
            key: key,
            invocationID: invocationID,
            sessionStore: sessionStore,
            restartFromFirst: false
        )

        guard var finalSlot = slots[key], finalSlot.activeInvocationID == invocationID else { return }
        finalSlot.finishInvocation()
        storeSlot(finalSlot, for: key)
    }

    /// 宽屏目录会直接显示已写入 Store 的所有行，只有仍有远端下一页时才提供翻页入口。
    /// AGY 在列表顶部单列时，页尾仍要保留其他助手的错误和重新加载入口。
    func otherRuntimeFailure(for key: WorkspaceMergedPresentationKey) -> String? {
        _ = observationSlot(for: key).revision
        guard let slot = slots[key] else { return nil }
        for runtime in key.enabledRuntimes where runtime != .agy {
            switch slot.engine.streams[runtime]?.status {
            case .failed(let message), .unavailable(.some(let message)):
                return message
            case .unavailable(nil):
                return L10n.text("ui.workspace_merged_all_unavailable_message")
            default:
                continue
            }
        }
        return nil
    }

    func directoryPageStatus(for key: WorkspaceMergedPresentationKey) -> (isBusy: Bool, hasMore: Bool) {
        _ = observationSlot(for: key).revision
        guard let slot = slots[key] else { return (false, false) }
        return (slot.activeInvocationID != nil, slot.engine.streams.values.contains(where: \.canFetchMore))
    }

    func loadMore(
        project: AgentProject,
        key: WorkspaceMergedPresentationKey,
        sessionStore: SessionStore,
        showsAllLoadedRows: Bool = false
    ) async {
        guard var slot = slots[key] else {
            await refresh(project: project, key: key, sessionStore: sessionStore, restartFromFirst: false)
            return
        }
        pruneStaleEnabledRuntimeSlots(keeping: key)
        slot.finishInvocation()
        let invocationID = UUID()
        let previousLimit = slot.visibleLimit
        // 汇总首屏可能同时取回多个助手各一页，宽屏会话库已显示了这些行，下一次要直接推进远端游标。
        let loadedCount = showsAllLoadedRows ? projection(for: key, sessionStore: sessionStore).displayableCount : 0
        let targetLimit = WorkspaceSessionPresentation.nextVisibleLimit(
            current: max(previousLimit, loadedCount),
            pageSize: SessionStore.expandedSessionPageLimit
        )
        slot.visibleLimit = targetLimit
        slot.activeInvocationID = invocationID
        slot.budget = SessionListRPCBudgetLedger()
        storeSlot(slot, for: key)

        await pumpPages(
            project: project,
            key: key,
            invocationID: invocationID,
            sessionStore: sessionStore,
            restartFromFirst: false
        )

        guard var updated = slots[key], updated.activeInvocationID == invocationID else { return }
        updated.finishInvocation()
        let enabledProviders = key.enabledRuntimes.map(\.runtimeProvider)
        let cachedFallback = sessionStore.directoryScopedSessionsUnsorted(
            workspaceID: key.workspaceID,
            runtimeProviders: enabledProviders
        )
        let canonicalByKey = canonicalSessionMap(cachedFallback, hostScope: key.hostScope)
        let knownOwnership = sessionStore.knownSubagentOwnershipByCanonicalKey(hostScope: key.hostScope)
        let archivedKeys = archivedCanonicalKeys(
            sessionStore: sessionStore,
            hostScope: key.hostScope,
            engine: updated.engine,
            canonicalByKey: canonicalByKey
        )
        let createdSessions = newlyCreatedSessions(
            for: key,
            cachedFallback: cachedFallback,
            sessionStore: sessionStore
        )
        let localActivityKeys = localActivityCanonicalKeys(
            for: cachedFallback,
            sessionStore: sessionStore,
            hostScope: key.hostScope
        )
        let proj = updated.engine.projection(
            targetVisibleCount: updated.visibleLimit,
            cachedFallbackSessions: cachedFallback,
            canonicalByKey: canonicalByKey,
            knownOwnership: knownOwnership,
            archivedKeys: archivedKeys,
            newlyCreatedSessions: createdSessions,
            budgetExhausted: updated.budget.isTotalBudgetExhausted,
            localActivityKeys: localActivityKeys
        )
        updated.visibleLimit = WorkspaceSessionPresentation.committedVisibleLimit(
            current: previousLimit,
            target: targetLimit,
            loadedCount: proj.displayableCount
        )
        storeSlot(updated, for: key)
    }

    func reloadAfterFailure(
        project: AgentProject,
        key: WorkspaceMergedPresentationKey,
        sessionStore: SessionStore
    ) async {
        guard !Task.isCancelled, key.hostScope == sessionStore.appStore.activeHostScope else { return }
        if let notice = projection(for: key, sessionStore: sessionStore).partialNotice,
           notice.unavailableRuntimes == [.agy], notice.degradedRuntimes.isEmpty {
            _ = await retryUnavailable(runtime: .agy, project: project, key: key, sessionStore: sessionStore)
        } else {
            await refresh(project: project, key: key, sessionStore: sessionStore, restartFromFirst: true, reason: .manual)
        }
    }

    // 单助手页确认连接失败后，已有的混合页仍可展示缓存。只标记同一目录中的
    // AGY 流，不重置别的助手的游标、已展开范围或正在执行的刷新。
    func applyAgyListFailure(
        _ message: String,
        for key: WorkspaceSessionPresentationKey,
        to mixed: WorkspaceMergedPresentationKey,
        sessionStore: SessionStore
    ) {
        guard !Task.isCancelled, key.runtimeProvider == "agy",
              key.hostScope == mixed.hostScope, key.hostScope == sessionStore.appStore.activeHostScope,
              key.workspaceID == mixed.workspaceID, key.workspacePath == mixed.workspacePath,
              sessionStore.appStore.currentAgyListError == message,
              var slot = slots[mixed], slot.activeInvocationID == nil,
              let stream = slot.engine.streams[.agy],
              stream.hasRestorablePage, !stream.status.isHostDisabled else { return }
        slot.engine.markFailed(.agy, message: message, retainingPageFrom: stream)
        slot.errorMessage = message
        storeSlot(slot, for: mixed)
    }

    // 已耗尽的合并流不再补入普通缓存。单助手取到更新的权威首屏后，直接接替对应的流，
    // 让新成员可见，也让新结果中已删除的成员退出。其他助手保留原游标和已展开的范围。
    func applySingleRuntimeFirstPage(
        _ page: SessionsPage,
        for key: WorkspaceSessionPresentationKey,
        to mixed: WorkspaceMergedPresentationKey,
        sessionStore: SessionStore
    ) {
        guard !Task.isCancelled, let runtime = WorkspaceSessionRuntimeChoice(rawValue: key.runtimeProvider),
              key.hostScope == mixed.hostScope, key.hostScope == sessionStore.appStore.activeHostScope,
              key.workspaceID == mixed.workspaceID, key.workspacePath == mixed.workspacePath,
              !sessionStore.confirmedUnavailableRuntimeProviders.contains(key.runtimeProvider),
              runtime != .agy || sessionStore.appStore.currentAgyListError == nil,
              var slot = slots[mixed], slot.activeInvocationID == nil,
              let stream = slot.engine.streams[runtime],
              page.sessions.allSatisfy({ SessionIndexStore.isSession($0, inRuntime: key.runtimeProvider) })
        else { return }
        let recoveringAgy = runtime == .agy && (stream.status.isUnavailableOrFailed || stream.status.isHostDisabled)
        if !recoveringAgy {
            // 未耗尽的流仍会合并 Store 的新成员。不要用另一个未完首屏回退它的续页游标。
            guard stream.status == .exhausted || (stream.status == .ready && !page.hasMore),
                  let requestedAt = page.requestedAt,
                  requestedAt > (stream.lastPageRequestedAt ?? .distantPast),
                  SessionListMeta.resolvedIntegrity(
                      from: page.listMeta, runtimeProvider: key.runtimeProvider, isControlledGlobal: false
                  ).isTrusted,
                  SessionListMeta.resolvedDisposition(from: page.listMeta, isControlledGlobal: false) == .advance
            else { return }
        }
        slot.engine.ingestPage(
            runtime: runtime,
            page: page,
            knownOwnership: sessionStore.knownSubagentOwnershipByCanonicalKey(hostScope: key.hostScope),
            isRefresh: true
        )
        storeSlot(slot, for: mixed)
        preserveExpandedWindow(
            in: mixed, runtime: runtime, previousCount: stream.displayEntries.count, sessionStore: sessionStore
        )
    }

    // 短尾页的可见上限可能刚好等于已加载条数。让新增的行占用自己的空间，
    // 避免把已经展开的其他助手挤回「显示更多」；普通首屏仍遵守初始条数。
    private func preserveExpandedWindow(
        in key: WorkspaceMergedPresentationKey,
        runtime: WorkspaceSessionRuntimeChoice,
        previousCount: Int,
        sessionStore: SessionStore
    ) {
        guard var slot = slots[key], slot.visibleLimit > SessionStore.initialSessionPageLimit,
              let count = slot.engine.streams[runtime]?.displayEntries.count, count > previousCount else { return }
        let loaded = projection(for: key, sessionStore: sessionStore).displayableCount
        let next = min(loaded, slot.visibleLimit + (count - previousCount))
        guard next > slot.visibleLimit else { return }
        slot.visibleLimit = next
        storeSlot(slot, for: key)
    }

    func retryUnavailable(
        runtime: WorkspaceSessionRuntimeChoice,
        project: AgentProject,
        key: WorkspaceMergedPresentationKey,
        sessionStore: SessionStore
    ) async -> Bool {
        await reloadRuntime(runtime, project: project, key: key, sessionStore: sessionStore, probe: true)
    }

    func refreshRuntime(
        _ runtime: WorkspaceSessionRuntimeChoice,
        project: AgentProject,
        key: WorkspaceMergedPresentationKey,
        sessionStore: SessionStore
    ) async {
        // 终端发来列表变更时，不能打断用户的重试或续页，也不能丢掉这次变更。
        // 同一目录的连续通知合并到最后一个等待者。离开目录只结束等待，不再发请求。
        while slots[key]?.activeInvocationID != nil {
            guard !Task.isCancelled, key.hostScope == sessionStore.appStore.activeHostScope else { return }
            let (stream, waiter) = AsyncStream<Void>.makeStream()
            pendingRuntimeRefresh.updateValue(waiter, forKey: key)?.finish()
            var iterator = stream.makeAsyncIterator()
            guard await iterator.next() != nil else { return }
        }
        _ = await reloadRuntime(runtime, project: project, key: key, sessionStore: sessionStore, probe: false)
    }

    private func reloadRuntime(
        _ runtime: WorkspaceSessionRuntimeChoice,
        project: AgentProject,
        key: WorkspaceMergedPresentationKey,
        sessionStore: SessionStore,
        probe: Bool
    ) async -> Bool {
        guard !Task.isCancelled, key.enabledRuntimes.contains(runtime),
              sessionStore.appStore.activeHostScope == key.hostScope,
              var slot = slots[key], slot.activeInvocationID == nil else { return false }
        // 探测期间也占用本页的调用权。切页会撤销它，可用性变化不应另起一轮混合分页。
        let invocationID = UUID()
        slot.activeInvocationID = invocationID
        storeSlot(slot, for: key)
        defer {
            if var current = slots[key], current.activeInvocationID == invocationID {
                current.finishInvocation()
                storeSlot(current, for: key)
            }
        }
        if probe {
            guard await sessionStore.retryRuntimeAvailability(runtime.runtimeProvider) else { return false }
        }
        guard !Task.isCancelled, sessionStore.appStore.activeHostScope == key.hostScope,
              var current = slots[key], current.activeInvocationID == invocationID else { return false }
        let previousCount = current.engine.streams[runtime]?.displayEntries.count ?? 0
        current.previousRefreshStreams[runtime] = current.engine.streams[runtime]
        // 终端通知触发的后台刷新保留当前行，手动探测不可用助手仍从空状态重试。
        current.engine.resetStreamToIdle(runtime, retainingPreview: !probe)
        current.budget = SessionListRPCBudgetLedger()
        storeSlot(current, for: key)
        let result = await pumpPages(
            project: project,
            key: key,
            invocationID: invocationID,
            sessionStore: sessionStore,
            restartFromFirst: true,
            onlyRuntime: runtime
        )
        if runtime == .agy, result.succeededCount > 0, slots[key]?.activeInvocationID == invocationID {
            preserveExpandedWindow(in: key, runtime: runtime, previousCount: previousCount, sessionStore: sessionStore)
        }
        return result.succeededCount > 0
    }

    /// 切页时撤销上一选中工作区的在途合并刷新提交权，确保迟到响应不会回写并闪现；
    /// 经由 `storeSlot` 推进槽位修订、清空投影缓存并通知本页观察槽退出 loading 态。
    func cancelActiveRefresh(forWorkspaceID workspaceID: String? = nil) {
        for key in slots.keys where workspaceID == nil || key.workspaceID == workspaceID {
            cancelActiveRefresh(for: key)
        }
    }

    func cancelActiveRefresh(for key: WorkspaceMergedPresentationKey) {
        pendingRuntimeRefresh.removeValue(forKey: key)?.finish()
        guard var slot = slots[key], slot.activeInvocationID != nil else { return }
        slot.finishInvocation(wasInterrupted: true)
        storeSlot(slot, for: key)
    }

    func removeWorkspace(workspaceID: String) {
        let removedKeys = Set(slots.keys.filter { $0.workspaceID == workspaceID })
            .union(observationSlots.keys.filter { $0.workspaceID == workspaceID })
            .union(projectionCacheByKey.keys.filter { $0.workspaceID == workspaceID })
        for key in removedKeys {
            pendingRuntimeRefresh.removeValue(forKey: key)?.finish()
            slots[key] = nil
            projectionCacheByKey.removeValue(forKey: key)
            observationSlots.removeValue(forKey: key)?.markChanged()
        }
    }

    func resetAll() {
        for waiter in pendingRuntimeRefresh.values { waiter.finish() }
        pendingRuntimeRefresh.removeAll()
        slots.removeAll()
        projectionCacheByKey.removeAll()
        let activeObservationSlots = Array(observationSlots.values)
        observationSlots.removeAll()
        for observationSlot in activeObservationSlots {
            observationSlot.markChanged()
        }
    }

    // MARK: - Private

    private func pruneStaleEnabledRuntimeSlots(keeping key: WorkspaceMergedPresentationKey) {
        let staleKeys = Set(slots.keys)
            .union(observationSlots.keys)
            .union(projectionCacheByKey.keys)
            .filter { existingKey in
                existingKey != key
                    && existingKey.hostScope == key.hostScope
                    && existingKey.workspaceID == key.workspaceID
                    && existingKey.workspacePath == key.workspacePath
            }
        guard !staleKeys.isEmpty else { return }
        for staleKey in staleKeys {
            pendingRuntimeRefresh.removeValue(forKey: staleKey)?.finish()
            slots[staleKey] = nil
            projectionCacheByKey.removeValue(forKey: staleKey)
            observationSlots.removeValue(forKey: staleKey)?.markChanged()
        }
    }

    private struct PumpObservationSummary {
        var succeededCount = 0
        var failedCount = 0
        var cancelledCount = 0
        /// 仅观测：记录因 Host 变化或 slot 被新调用取代而提前退出波次循环的原因，
        /// 避免外层对空汇总误记 `.ok` 或漏记取消。
        var abortedCause: WorkspaceSwipeSignpost.CancelCause? = nil
    }

    private static func staleSlotOutcomeAndCause(
        isTaskCancelled: Bool,
        hostChanged: Bool
    ) -> (WorkspaceSwipeSignpost.LogicalOutcome, WorkspaceSwipeSignpost.CancelCause) {
        if hostChanged {
            return (.cancelled, .hostChange)
        }
        if isTaskCancelled {
            return (.cancelled, .scopeChange)
        }
        return (.superseded, .invocationSuperseded)
    }

    private static func resolvedLogicalOutcome<S: Sequence>(
        summary: PumpObservationSummary,
        streams: S
    ) -> WorkspaceSwipeSignpost.LogicalOutcome where S.Element == WorkspaceMergedSessionEngine.StreamState {
        if summary.failedCount > 0 {
            return summary.succeededCount > 0 ? .partial : .failed
        }
        if summary.succeededCount > 0 {
            return summary.cancelledCount > 0 ? .partial : .ok
        }
        if summary.cancelledCount > 0 {
            return .cancelled
        }
        let streamList = Array(streams)
        if !streamList.isEmpty, streamList.allSatisfy({ $0.status.isUnavailableOrFailed }) {
            return .failed
        }
        return streamList.isEmpty || streamList.allSatisfy({ $0.status.isHostDisabled }) ? .skipped : .ok
    }

    @discardableResult
    private func pumpPages(
        project: AgentProject,
        key: WorkspaceMergedPresentationKey,
        invocationID: UUID,
        sessionStore: SessionStore,
        restartFromFirst: Bool,
        onlyRuntime: WorkspaceSessionRuntimeChoice? = nil
    ) async -> PumpObservationSummary {
        // 同一 pump 内遭遇 -32080 限流或单路取消的运行时立即记入阻塞集合，避免在 while 波次中紧循环刷爆配额。
        var blockedRuntimesInPump = Set(key.enabledRuntimes.filter { onlyRuntime != nil && $0 != onlyRuntime })
        var summary = PumpObservationSummary()
        let isInvocationCurrent: () -> Bool = { [weak self, weak sessionStore] in
            sessionStore?.appStore.activeHostScope == key.hostScope
                && self?.slots[key]?.activeInvocationID == invocationID
        }

        // 以有限波次调度并发请求（每波最多同时跑 budget.maxConcurrentRPCs == 2 路），
        // 每收到一批响应即归并、传播子会话归属并重新评估是否已填满目标展示窗口。
        while !Task.isCancelled {
            guard sessionStore.appStore.activeHostScope == key.hostScope,
                  var slot = slots[key],
                  slot.activeInvocationID == invocationID else {
                summary.abortedCause = sessionStore.appStore.activeHostScope != key.hostScope
                    ? .hostChange
                    : .invocationSuperseded
                return summary
            }

            // 还有未请求的通道时必取首屏，也不限制为严格健康流。
            // 等首屏都返回后再合并和排序，避免停稳瞬间重复计算当前可见的缓存预览。
            let anyIdle = slot.engine.enabledRuntimes.contains {
                !blockedRuntimesInPump.contains($0) && slot.engine.streams[$0]?.status == .idle
            }
            let onlyHealthyForStrict: Bool
            if anyIdle {
                onlyHealthyForStrict = false
            } else {
                let enabledProviders = key.enabledRuntimes.map(\.runtimeProvider)
                let cached = sessionStore.directoryScopedSessionsUnsorted(
                    workspaceID: key.workspaceID,
                    runtimeProviders: enabledProviders
                )
                let canonicalByKey = canonicalSessionMap(cached, hostScope: key.hostScope)
                let preWaveKnownOwnership = sessionStore.knownSubagentOwnershipByCanonicalKey(hostScope: key.hostScope)
                let archivedKeys = archivedCanonicalKeys(
                    sessionStore: sessionStore,
                    hostScope: key.hostScope,
                    engine: slot.engine,
                    canonicalByKey: canonicalByKey
                )

                let currentProjection = slot.engine.projection(
                    targetVisibleCount: slot.visibleLimit,
                    cachedFallbackSessions: cached,
                    canonicalByKey: canonicalByKey,
                    knownOwnership: preWaveKnownOwnership,
                    archivedKeys: archivedKeys,
                    localActivityKeys: localActivityCanonicalKeys(
                        for: cached,
                        sessionStore: sessionStore,
                        hostScope: key.hostScope
                    )
                )
                guard slot.engine.needsMorePages(
                    targetVisibleCount: slot.visibleLimit,
                    projection: currentProjection,
                    excluding: blockedRuntimesInPump
                ) else {
                    return summary
                }
                onlyHealthyForStrict = currentProjection.totalLoadedListableCount >= slot.visibleLimit
            }

            // 收集本波可并发拉取的运行时（受 SessionListRPCBudgetLedger 原子并发与总预算硬限制）。
            var wave: [(runtime: WorkspaceSessionRuntimeChoice, cursor: String?, excluding: Set<SessionID>, isFirstPage: Bool, pageIndex: Int)] = []
            var planned = blockedRuntimesInPump
            while let nextRuntime = slot.engine.nextRuntimeToFetch(
                excluding: planned,
                onlyHealthyForStrict: onlyHealthyForStrict
            ) {
                let reserveOutcome = slot.budget.reserve(runtimeProvider: nextRuntime.runtimeProvider)
                switch reserveOutcome {
                case .reserved:
                    planned.insert(nextRuntime)
                    let stream = slot.engine.streams[nextRuntime]
                    let isFirst = stream?.hasLoadedAnyPage != true
                    let cursor = isFirst ? nil : stream?.nextCursor
                    let pageIndex = isFirst ? 0 : (stream?.observedPageIndex ?? 0)
                    let excluding: Set<SessionID> = isFirst
                        ? []
                        : Set((stream?.rawEntries ?? []).map { $0.canonicalKey.sessionID })
                    slot.engine.markLoading(nextRuntime)
                    wave.append((nextRuntime, cursor, excluding, isFirst, pageIndex))
                case .concurrencyLimitReached:
                    break
                case .perRuntimeLimitReached:
                    planned.insert(nextRuntime)
                    continue
                case .totalBudgetExhausted:
                    break
                }
                if reserveOutcome == .concurrencyLimitReached || reserveOutcome == .totalBudgetExhausted {
                    break
                }
            }
            storeSlot(slot, for: key)
            guard !wave.isEmpty else { return summary }

            let budget = slot.budget
            let results: [(WorkspaceSessionRuntimeChoice, Bool, Result<SessionsPage, Error>)] = await withTaskGroup(
                of: (WorkspaceSessionRuntimeChoice, Bool, Result<SessionsPage, Error>).self
            ) { group in
                for taskSpec in wave {
                    group.addTask { @MainActor in
                        var hasActiveReservation = true
                        defer {
                            if hasActiveReservation {
                                budget.finish(runtimeProvider: taskSpec.runtime.runtimeProvider)
                            }
                        }
                        let pageLimit = taskSpec.isFirstPage
                            ? SessionStore.initialSessionPageLimit
                            : SessionStore.expandedSessionPageLimit
                        let runtimeProvider = taskSpec.runtime.runtimeProvider
                        @MainActor
                        func fetchPage(context: WorkspaceSwipeSignpost.RPCContext) async throws -> SessionsPage {
                            try await WorkspaceSwipeSignpost.$rpcContext.withValue(context) {
                                try await sessionStore.workspaceRuntimeSessionsPage(
                                    projectID: project.id,
                                    runtimeProvider: runtimeProvider,
                                    cursor: taskSpec.cursor,
                                    limit: pageLimit,
                                    excludingListableSessionIDs: taskSpec.excluding,
                                    restartFromFirst: restartFromFirst && taskSpec.isFirstPage,
                                    fillsPresentationWindow: false,
                                    preservesWireOrder: true,
                                    isRequestCurrent: isInvocationCurrent
                                )
                            }
                        }
                        // pumpPages 仅记录请求尝试与重试上下文，不得计为实发 RPC（可能命中 single-flight 或触发多次补页）。
                        let attemptToken = WorkspaceSwipeSignpost.beginRefreshAttempt(
                            workspaceID: key.workspaceID,
                            runtime: runtimeProvider,
                            mode: .all,
                            isRetry: false
                        )
                        var firstOutcome = "err"
                        defer {
                            WorkspaceSwipeSignpost.endRefreshAttempt(attemptToken, outcome: firstOutcome)
                        }
                        let attemptContext = WorkspaceSwipeSignpost.derivedRPCContext(
                            workspaceID: key.workspaceID,
                            runtime: runtimeProvider,
                            mode: .all,
                            pageIndex: taskSpec.pageIndex,
                            attemptKind: .primary,
                            isRetry: false
                        )
                        do {
                            let page = try await fetchPage(context: attemptContext)
                            firstOutcome = "ok"
                            return (taskSpec.runtime, taskSpec.isFirstPage, .success(page))
                        } catch {
                            firstOutcome = isCancellationError(error)
                                ? "cancelled"
                                : (sessionStore.sessionListPolicyFailure(from: error) != nil ? "rate_limited" : "err")
                            // 在退避 sleep 前先结束首次 attempt（`defer` 兜底为幂等 no-op），避免把退避耗时计入首次尝试。
                            WorkspaceSwipeSignpost.endRefreshAttempt(attemptToken, outcome: firstOutcome)
                            // 若遇到网关瞬态 -32080（同请求仍在执行 / 极短窗口），先释放并发槽并退避等待，
                            // 醒来后重新校验 hostScope / invocationID 并向预算账本申请配额后再重试一次。
                            if let policyFailure = sessionStore.sessionListPolicyFailure(from: error),
                               policyFailure.retryAfterNanoseconds <= 2_000_000_000,
                               !Task.isCancelled {
                                budget.finish(runtimeProvider: runtimeProvider)
                                hasActiveReservation = false
                                try? await Task.sleep(nanoseconds: policyFailure.retryAfterNanoseconds)
                                guard !Task.isCancelled,
                                      sessionStore.appStore.activeHostScope == key.hostScope,
                                      self.slots[key]?.activeInvocationID == invocationID else {
                                    let cause: WorkspaceSwipeSignpost.CancelCause = sessionStore.appStore.activeHostScope != key.hostScope
                                        ? .hostChange
                                        : (Task.isCancelled ? .scopeChange : .invocationSuperseded)
                                    WorkspaceSwipeSignpost.recordCancel(
                                        layer: .pageTask,
                                        mode: .all,
                                        workspaceID: key.workspaceID,
                                        runtime: runtimeProvider,
                                        cause: cause
                                    )
                                    return (taskSpec.runtime, taskSpec.isFirstPage, .failure(CancellationError()))
                                }
                                guard budget.reserve(runtimeProvider: runtimeProvider) == .reserved else {
                                    return (taskSpec.runtime, taskSpec.isFirstPage, .failure(error))
                                }
                                hasActiveReservation = true
                                let retryToken = WorkspaceSwipeSignpost.beginRefreshAttempt(
                                    workspaceID: key.workspaceID,
                                    runtime: runtimeProvider,
                                    mode: .all,
                                    isRetry: true
                                )
                                var retryOutcome = "err"
                                defer {
                                    WorkspaceSwipeSignpost.endRefreshAttempt(retryToken, outcome: retryOutcome)
                                }
                                let retryContext = WorkspaceSwipeSignpost.derivedRPCContext(
                                    workspaceID: key.workspaceID,
                                    runtime: runtimeProvider,
                                    mode: .all,
                                    pageIndex: taskSpec.pageIndex,
                                    attemptKind: .policyRetry,
                                    isRetry: true
                                )
                                do {
                                    let retried = try await fetchPage(context: retryContext)
                                    retryOutcome = "ok"
                                    return (taskSpec.runtime, taskSpec.isFirstPage, .success(retried))
                                } catch {
                                    retryOutcome = isCancellationError(error) ? "cancelled" : "err"
                                    return (taskSpec.runtime, taskSpec.isFirstPage, .failure(error))
                                }
                            }
                            return (taskSpec.runtime, taskSpec.isFirstPage, .failure(error))
                        }
                    }
                }
                var collected: [(WorkspaceSessionRuntimeChoice, Bool, Result<SessionsPage, Error>)] = []
                for await item in group {
                    collected.append(item)
                }
                return collected
            }

            guard sessionStore.appStore.activeHostScope == key.hostScope,
                  var updatedSlot = slots[key],
                  updatedSlot.activeInvocationID == invocationID else {
                summary.abortedCause = sessionStore.appStore.activeHostScope != key.hostScope
                    ? .hostChange
                    : .invocationSuperseded
                return summary
            }
            if Task.isCancelled {
                updatedSlot.engine.normalizeLoadingStreams()
                storeSlot(updatedSlot, for: key)
                return summary
            }

            let knownOwnership = sessionStore.knownSubagentOwnershipByCanonicalKey(hostScope: key.hostScope)
            for (runtime, isFirstPage, result) in results {
                switch result {
                case let .success(page):
                    summary.succeededCount += 1
                    updatedSlot.engine.ingestPage(
                        runtime: runtime,
                        page: page,
                        knownOwnership: knownOwnership,
                        isControlledGlobal: false,
                        isRefresh: isFirstPage
                    )
                case let .failure(error):
                    if isCancellationError(error) {
                        summary.cancelledCount += 1
                        blockedRuntimesInPump.insert(runtime)
                        // 仅在页面任务确被取消、Host/工作区范围变化或调用被取代时记 `page_task`；
                        // 底层传输自行返回取消（如 Harness 传输已记 `transport` 的 `.cancelled`）
                        // 且页面任务仍活跃、范围未变时，不再额外误报 `page_task/scope_change`。
                        let hostChanged = sessionStore.appStore.activeHostScope != key.hostScope
                        let superseded = slots[key]?.activeInvocationID != invocationID
                        let workspaceChanged: Bool
                        if let currentWorkspace = sessionStore.workspacesByID[key.workspaceID] {
                            workspaceChanged = sessionStore.standardizedSessionListPath(currentWorkspace.path)
                                != sessionStore.standardizedSessionListPath(key.workspacePath)
                        } else {
                            workspaceChanged = true
                        }
                        if Task.isCancelled || hostChanged || superseded || workspaceChanged {
                            let cause: WorkspaceSwipeSignpost.CancelCause = hostChanged
                                ? .hostChange
                                : (superseded ? .invocationSuperseded : .scopeChange)
                            WorkspaceSwipeSignpost.recordCancel(
                                layer: .pageTask,
                                mode: .all,
                                workspaceID: key.workspaceID,
                                runtime: runtime.runtimeProvider,
                                cause: cause
                            )
                        }
                        if let previous = updatedSlot.previousRefreshStreams[runtime], previous.hasRestorablePage {
                            updatedSlot.engine.restoreStream(runtime, from: previous)
                        } else if let existing = updatedSlot.engine.streams[runtime], existing.hasLoadedAnyPage {
                            var preserved = existing
                            preserved.status = preserved.hasMore ? .ready : .exhausted
                            updatedSlot.engine.restoreStream(runtime, from: preserved)
                        } else {
                            updatedSlot.engine.resetStreamToIdle(runtime)
                        }
                    } else if sessionStore.sessionListPolicyFailure(from: error) != nil {
                        summary.failedCount += 1
                        blockedRuntimesInPump.insert(runtime)
                        // 短时间连续下拉触发网关 -32080 限流时，若该通道已有已加载列表则保留旧数据，
                        // 不把正常限流渲染成“运行时不可用/返回了部分结果”的误报横幅，并在本次 pump 停止继续请求。
                        if let previous = updatedSlot.previousRefreshStreams[runtime], previous.hasRestorablePage {
                            updatedSlot.engine.restoreStream(runtime, from: previous)
                        } else if let existing = updatedSlot.engine.streams[runtime], existing.hasLoadedAnyPage {
                            var preserved = existing
                            preserved.status = preserved.hasMore ? .ready : .exhausted
                            updatedSlot.engine.restoreStream(runtime, from: preserved)
                        } else {
                            updatedSlot.engine.markFailed(runtime, message: UserFacingError(error).message)
                            updatedSlot.errorMessage = UserFacingError(error).message
                        }
                    } else if isRuntimeUnavailableError(error) {
                        summary.failedCount += 1
                        updatedSlot.engine.markUnavailable(runtime, reason: UserFacingError(error).message)
                        updatedSlot.errorMessage = UserFacingError(error).message
                    } else {
                        summary.failedCount += 1
                        let message = UserFacingError(error).message
                        let retainPreview = restartFromFirst && isFirstPage && isRuntimeListTimeout(error)
                            && !sessionStore.confirmedUnavailableRuntimeProviders.contains(runtime.runtimeProvider)
                        let previous = retainPreview
                            ? updatedSlot.previousRefreshStreams[runtime] : nil
                        updatedSlot.engine.markFailed(runtime, message: message, retainingPageFrom: previous)
                        updatedSlot.errorMessage = message
                    }
                }
            }
            storeSlot(updatedSlot, for: key)
        }
        return summary
    }

    private func isRuntimeUnavailableError(_ error: Error) -> Bool {
        if case CodexAppServerSessionRuntimeError.gatewayUnavailable = error {
            return true
        }
        return error is HarnessNativeUnavailableError
    }

    private func isRuntimeListTimeout(_ error: Error) -> Bool {
        if (error as? HarnessTransportError) == .timedOut { return true }
        switch error as? CodexAppServerConnectionError {
        case .timeout?:
            return true
        case .outcomeUnknown(let method, _, let cause)?:
            return method == "thread/list" && cause == L10n.text("ui.request_timed_out_after_sending")
        case .transport(let underlying)?:
            return (underlying as? URLError)?.code == .timedOut
        default:
            return (error as? URLError)?.code == .timedOut
        }
    }

    private func localActivityCanonicalKeys(
        for cachedFallback: [AgentSession],
        sessionStore: SessionStore,
        hostScope: HostScope
    ) -> Set<CanonicalSessionKey> {
        guard !sessionStore.recentActivityProjectionBySessionID.isEmpty else { return [] }
        var keys: Set<CanonicalSessionKey> = []
        for session in cachedFallback
        where sessionStore.recentActivityProjectionBySessionID[session.id] != nil {
            keys.insert(CanonicalSessionKey(session: session, hostScope: hostScope))
        }
        return keys
    }

    private func canonicalSessionMap(
        _ sessions: [AgentSession],
        hostScope: HostScope
    ) -> [CanonicalSessionKey: AgentSession] {
        var map: [CanonicalSessionKey: AgentSession] = [:]
        map.reserveCapacity(sessions.count)
        for item in sessions {
            map[CanonicalSessionKey(session: item, hostScope: hostScope)] = item
        }
        return map
    }

    private func archivedCanonicalKeys(
        sessionStore: SessionStore,
        hostScope: HostScope,
        engine: WorkspaceMergedSessionEngine? = nil,
        canonicalByKey: [CanonicalSessionKey: AgentSession] = [:]
    ) -> Set<CanonicalSessionKey> {
        let archivedIDs = sessionStore.archivedSessionIDs
        guard !archivedIDs.isEmpty else { return [] }
        let selectedID = sessionStore.selectedSessionID
        var result: Set<CanonicalSessionKey> = []
        for item in sessionStore.sessions {
            guard archivedIDs.contains(item.id),
                  item.id != selectedID,
                  !item.isRunning else {
                continue
            }
            result.insert(CanonicalSessionKey(session: item, hostScope: hostScope))
        }
        if let engine {
            for stream in engine.streams.values {
                for raw in stream.displayEntries {
                    guard archivedIDs.contains(raw.canonicalKey.sessionID) else { continue }
                    let liveSession = canonicalByKey[raw.canonicalKey] ?? raw.session
                    guard liveSession.id != selectedID, !liveSession.isRunning else { continue }
                    result.insert(raw.canonicalKey)
                }
            }
        }
        return result
    }

    private func newlyCreatedSessions(
        for key: WorkspaceMergedPresentationKey,
        cachedFallback: [AgentSession],
        sessionStore: SessionStore
    ) -> [AgentSession] {
        guard let workspace = sessionStore.workspacesByID[key.workspaceID] else { return [] }
        var createdKeys: Set<CanonicalSessionKey> = []
        for runtime in key.enabledRuntimes {
            let scopeKey = sessionStore.workspaceDirectoryScopeKey(
                for: workspace,
                runtimeProvider: runtime.runtimeProvider
            )
            if let ids = sessionStore.workspaceCreatedSessionIDsByKey[scopeKey] {
                for id in ids {
                    createdKeys.insert(
                        CanonicalSessionKey(
                            hostScope: key.hostScope,
                            runtimeProvider: runtime.runtimeProvider,
                            sessionID: id
                        )
                    )
                }
            }
        }
        guard !createdKeys.isEmpty else { return [] }
        return cachedFallback.filter {
            createdKeys.contains(CanonicalSessionKey(session: $0, hostScope: key.hostScope))
        }
    }
}
