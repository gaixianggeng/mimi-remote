import Foundation

/// 同一个远端请求的结果可以被多个页面共享，并延迟到横滑停稳后提交。
/// 记录请求发出后的撤权，既不影响新查询，也不丢弃同一目录下无关的结果。
@MainActor
final class SessionListRead {
    let key: WorkspaceSessionFirstPageKey
    let lineage: UUID?
    private(set) var workspaceIsValid = true
    private var revokedIDs: Set<SessionID> = []

    // 通知直读和远端搜索需要等响应的 cwd 才能确定工作树。普通分页不记录其它目录。
    private(set) var invalidatedWorkspaces: Set<String>?
    let originalWorkspaces: [AgentWorkspace]

    init(
        key: WorkspaceSessionFirstPageKey, lineage: UUID? = nil,
        tracksReturnedWorkspace: Bool = false, originalWorkspaces: [AgentWorkspace] = []
    ) {
        self.key = key
        self.originalWorkspaces = originalWorkspaces
        self.lineage = lineage
        invalidatedWorkspaces = tracksReturnedWorkspace ? [] : nil
    }

    var canShare: Bool { workspaceIsValid && revokedIDs.isEmpty }

    func invalidate(workspaceID: String?, revoking ids: Set<SessionID>) {
        if workspaceID == key.workspaceID { workspaceIsValid = false }
        if let workspaceID { invalidatedWorkspaces?.insert(workspaceID) }
        revokedIDs.formUnion(ids)
    }

    /// 首次 RPC 发出前可能还在排队或限流。只有无游标、无种子的首屏能重新确认旧 ID。
    func startUnseededFirstPage() {
        revokedIDs.removeAll()
    }

    func canSeed(_ id: SessionID) -> Bool {
        workspaceIsValid && !revokedIDs.contains(id)
    }

    func accepts(_ page: SessionsPage) -> Bool {
        guard workspaceIsValid else { return false }
        return revokedIDs.isEmpty || !page.sessions.contains { revokedIDs.contains($0.id) }
    }
}

extension SessionStore {
    static func isAgyListConnectionFailure(_ error: Error) -> Bool {
        guard !isCancellationError(error) else { return false }
        switch error as? CodexAppServerConnectionError {
        case .timeout("initialize", _)?, .outcomeUnknown("initialize", _, _)?:
            return true
        default:
            return CodexAppServerConnectionError.isAgyAdapterFailure(error)
        }
    }

    var sessionListGeneration: SessionListGeneration {
        SessionListGeneration(
            route: appStore.connectionGeneration,
            credentials: appStore.credentialLifecycleGeneration,
            foreground: sessionListForegroundGeneration
        )
    }

    func isCurrentSessionListRequest(_ generation: SessionListGeneration) -> Bool {
        !Task.isCancelled && !isAppInBackground && !appStore.isCredentialMemorySuspended
            && generation == sessionListGeneration
    }

    func refreshSessionListQuietlyIfStillSelected(projectID: String) async {
        guard selectedProjectID == projectID else {
            return
        }
        await refreshSessions(
            forProjectID: projectID,
            showLoading: false,
            clearErrorOnSuccess: false,
            updateStatusMessage: false,
            reportErrorOnFailure: false
        )
    }

    func refreshSessions(
        forProjectID projectID: String,
        showLoading: Bool = true,
        clearErrorOnSuccess: Bool = true,
        updateStatusMessage: Bool = true,
        reportErrorOnFailure: Bool = true,
        reuseRecent: Bool? = nil,
        consistency: SessionListConsistency = .fastIndexed,
        activatesProject: Bool = true,
        foregroundLease: SessionSelectionLease? = nil,
        recoveryRuntime: String? = nil,
        remainingListRecoveryRetries: Int = 0,
        isBackgroundPoll: Bool = false
    ) async {
        let generation = sessionListGeneration
        guard isCurrentSessionListRequest(generation) else { return }
        // 同一首屏的轮询和手动恢复各自保留发起时的版本。晚到的成功或失败都不能处理新错误。
        let foregroundErrorRevision = errorMessageRevision
        let canReportForeground: () -> Bool = {
            // 自动补刷可以更新列表，不能抹掉会话拒绝。凭据终止仍由失败处理优先判断。
            if !showLoading, self.isShowingSessionConnectionRejection { return false }
            return (foregroundLease.map(self.isSelectionLeaseCurrent) ?? true)
                && (self.errorMessage == nil
                    || (clearErrorOnSuccess && self.errorMessageRevision == foregroundErrorRevision))
        }
        var projectID = projectID
        guard let workspace = ensureWorkspaceForKnownProjectID(projectID) else {
            // 静默后台刷新或当前正在查看目录缺失的只读历史（如 C15 仅浏览已删除目录）时，
            // 不能用泛化的“工作区已过期”覆盖目录缺失的专门说明。
            if reportErrorOnFailure, canReportForeground(), selectedSession?.cwdMissing != true {
                setErrorMessage(L10n.text("ui.the_workspace_has_expired_please_reopen_it"))
            }
            return
        }
        projectID = workspace.id
        // 网关预算仍按主机和实际目录生效。旧定时任务已无权补刷，也不能挡住新线路的刷新。
        if let recovery = sessionListRecovery, !recovery.scope.canVerify(appStore) {
            sessionListRecovery = nil
            recovery.task.cancel()
        }
        let automatic = isBackgroundPoll || recoveryRuntime != nil
        guard !automatic || canAutomaticallyRefreshSessionList else { return }
        if let recovery = sessionListRecovery, recovery.projectID == projectID, recoveryRuntime == nil {
            if showLoading, consistency == .authoritative {
                // 手动精确刷新也会等待冷却，接管到期请求，避免在解析主运行时期间抢发第二次。
                recovery.task.cancel()
            } else if !showLoading, consistency == .fastIndexed, !recovery.task.isCancelled {
                return
            }
        }
        if activatesProject, selectedProjectID != projectID {
            setSelectedProjectID(projectID)
        }
        if showLoading {
            isLoading = true
        }
        defer {
            if showLoading {
                isLoading = false
            }
        }
        var requestToken: Int?
        let hostRequestStartedAt = sessionListNow()
        let hostScope = appStore.activeHostScope
        var runtime = recoveryRuntime
        do {
            requestToken = beginSessionFirstPageRequest(
                projectID: projectID,
                consistency: consistency
            )
            defer { finishSessionFirstPageRequest(projectID: projectID, token: requestToken ?? 0) }
            let client = try clientFactory()
            if runtime == nil { runtime = try await primarySessionRuntimeProvider(client: client) }
            guard isCurrentSessionListRequest(generation) else { return }
            let result = try await sessionListFirstPage(
                workspace: workspace,
                limit: Self.initialSessionPageLimit,
                reuseRecent: reuseRecent ?? !showLoading,
                consistency: consistency,
                source: .selectedProject,
                client: client, hostScope: hostScope, runtimeProvider: runtime,
                isRequestCurrent: automatic ? { self.canAutomaticallyRefreshSessionList } : nil
            )
            let page = result.page
            guard isCurrentSessionListRequest(generation),
                  isCurrentSessionPageRequest(projectID: projectID, token: requestToken ?? 0) else {
                return
            }
            guard !activatesProject || selectedProjectID == projectID else {
                return
            }
            if result.isStale, sessionListRecovery?.projectID == projectID {
                return
            }
            // refreshSessions 是可见页面的周期 Host API；成功即续期在线证据，
            // 即使会话 payload 未变化，也允许 Widget 在 TTL 中点做有界 heartbeat。
            recordCarStatusHostObservation(at: sessionListNow())
            if !result.isFromCache && !result.isStale {
                reconcileConnectionStatusAfterBusinessSuccess(hostScope: hostScope)
            }
            // 仅定时轮询可缓交。不要持有加载状态等手势结束，也不能让它覆盖后来的刷新或翻页。
            if isBackgroundPoll, consistency == .fastIndexed, !scrollingSessionListOwners.isEmpty,
               errorMessageOrigin != .connectionProbe, sessionListRecovery?.projectID != projectID, let requestToken,
               sortedSessionsByProjectID[projectID]?.isEmpty == false {
                deferredSessionLibraryCommits.append(.selectedProjectPoll(
                    workspace: workspace, result: result, hostScope: hostScope,
                    generation: generation, token: requestToken
                ))
                return
            }
            // 只替换当前项目的会话，避免一次项目点击误删其他项目已经加载好的列表。
            guard applyWorkspaceSessionFirstPage(
                workspace: workspace,
                page: page,
                runtimeProvider: result.runtimeProvider,
                consistency: consistency,
                requestedCursor: result.requestedCursor,
                requestLineage: result.requestLineage
            ) else { return }
            finishSessionListRecovery(projectID: projectID, runtime: result.runtimeProvider)
            if updateStatusMessage, canReportForeground() {
                setStatusMessage(L10n.plural("ui.sessions_loaded_count", count: filteredSessions.count), presentation: .silent)
            }
            // 手动刷新/切换工作区成功时可以清掉旧错误；发送后的后台刷新不能抢掉刚产生的发送失败提示。
            if clearErrorOnSuccess, canReportForeground() {
                setErrorMessage(nil)
            }
        } catch {
            guard isCurrentSessionListRequest(generation),
                  isCurrentWorkspaceIdentity(workspace, hostScope: hostScope),
                  let requestToken, isCurrentSessionPageRequest(projectID: projectID, token: requestToken)
            else { return }
            if !isCancellationError(error) {
                if Self.carStatusHostDidRespond(to: error) {
                    recordCarStatusHostObservation(at: sessionListNow())
                } else {
                    // 只让当前请求淘汰不晚于自身的旧证据，避免并发迟到失败覆盖新成功。
                    invalidateCarStatusHostObservation(ifNotNewerThan: hostRequestStartedAt)
                }
            }
            if remainingListRecoveryRetries > 0, !Task.isCancelled,
               let recovery = sessionListRecovery, recovery.projectID == projectID,
               let failure = sessionListPolicyFailure(from: error) {
                // 首次恢复若又收到新的限流响应，只按新期限再排一次，不递归追赶。
                scheduleSessionListRecovery(
                    workspace: workspace, runtime: recovery.runtime, consistency: consistency,
                    message: recovery.message, failure: failure,
                    remainingRetries: remainingListRecoveryRetries - 1
                )
            }
            if reportErrorOnFailure, selectedProjectID == projectID {
                await handleWorkspaceLoadFailure(
                    workspace: workspace,
                    error: error,
                    runtime: runtime,
                    consistency: consistency,
                    reportForeground: canReportForeground(),
                    canApplyAfterAvailabilityCheck: {
                        self.isCurrentSessionListRequest(generation)
                            && self.isCurrentSessionPageRequest(projectID: projectID, token: requestToken ?? 0)
                            && self.selectedProjectID == projectID && canReportForeground()
                    }
                )
            }
        }
    }

    func sessionLibraryPage(
        workspace: AgentWorkspace,
        runtimeProvider: String = "codex",
        consistency: SessionListConsistency = .fastIndexed,
        restartFromFirst: Bool = false,
        client: (any SessionStoreAPIClient)? = nil,
        hostScope: HostScope? = nil,
        onFailure: (Error) -> Void = { _ in }
    ) async -> (
        workspace: AgentWorkspace,
        page: SessionsPage?,
        requestedCursor: String?,
        requestLineage: SessionListRead?
    ) {
        let hostRequestStartedAt = sessionListNow()
        let generation = sessionListGeneration
        let effectiveHostScope = hostScope ?? appStore.activeHostScope
        do {
            let normalizedRuntime = Self.normalizedRuntimeProvider(runtimeProvider)
            let result: SessionListFirstPageResult
            if normalizedRuntime == "codex" {
                result = try await sessionListFirstPage(
                    workspace: workspace,
                    limit: Self.initialSessionPageLimit,
                    reuseRecent: consistency == .fastIndexed,
                    consistency: consistency,
                    source: .libraryIndex,
                    restartFromFirst: restartFromFirst,
                    client: client,
                    hostScope: effectiveHostScope,
                    runtimeProvider: normalizedRuntime
                )
            } else {
                let resolvedClient: any SessionStoreAPIClient
                if let client {
                    resolvedClient = client
                } else {
                    resolvedClient = try clientFactory()
                }
                let scope = hostScope ?? appStore.activeHostScope
                let lineage = currentSessionListRequestLineage(
                    workspace: workspace, hostScope: scope, runtimeProvider: normalizedRuntime
                )
                let page = try await sessionListPageFillingPresentationWindow(
                    client: resolvedClient,
                    workspace: workspace,
                    runtimeProvider: normalizedRuntime,
                    cursor: nil,
                    limit: Self.initialSessionPageLimit,
                    consistency: consistency,
                    source: .libraryIndex,
                    expectedHostScope: scope,
                    isRequestCurrent: {
                        self.isCurrentSessionListRequest(generation) && self.isCurrentSessionListRequestLineage(
                            lineage, workspace: workspace, hostScope: scope, runtimeProvider: normalizedRuntime
                        )
                    }
                )
                result = SessionListFirstPageResult(
                    page: page,
                    runtimeProvider: normalizedRuntime,
                    requestedCursor: nil,
                    requestLineage: lineage
                )
            }
            guard isCurrentSessionListRequest(generation) else {
                return (workspace, nil, nil, nil)
            }
            recordCarStatusHostObservation(at: sessionListNow())
            if !result.isFromCache && !result.isStale {
                reconcileConnectionStatusAfterBusinessSuccess(hostScope: effectiveHostScope)
            }
            return (workspace, result.page, result.requestedCursor, result.requestLineage)
        } catch {
            if isCurrentSessionListRequest(generation), !isCancellationError(error) {
                if Self.carStatusHostDidRespond(to: error) {
                    recordCarStatusHostObservation(at: sessionListNow())
                } else {
                    invalidateCarStatusHostObservation(ifNotNewerThan: hostRequestStartedAt)
                }
            }
            // 初始化失败影响整个通道。单个目录的拒绝、列表限流及取消都不能影响下一目录。
            onFailure(error)
            // 某个最近工作区失效不能阻断整个会话库；该项目仍可在工作区页单独重试。
            return (workspace, nil, nil, nil)
        }
    }

    func mergeSessionLibraryPages(
        _ results: [(
            workspace: AgentWorkspace,
            page: SessionsPage?,
            requestedCursor: String?,
            requestLineage: SessionListRead?
        )],
        generation: Int,
        consistency: SessionListConsistency = .fastIndexed,
        runtimeProvider: String = "codex",
        restartsFromFirst: Bool = false
    ) {
        guard generation == appStore.connectionGeneration else { return }
        let normalizedRuntime = Self.normalizedRuntimeProvider(runtimeProvider)
        for result in results {
            guard let page = result.page,
                  isCurrentWorkspaceIdentity(result.workspace) else { continue }
            if let requestLineage = result.requestLineage,
               !isCurrentSessionListRequestLineage(
                   requestLineage,
                   workspace: result.workspace,
                   runtimeProvider: normalizedRuntime,
                   page: page
               ) {
                continue
            }
            if normalizedRuntime == "codex",
               consistency == .authoritative,
               !restartsFromFirst,
               authoritativeWorkspaceSessionFirstPageContinuationCursor(
                   workspace: result.workspace,
                   runtimeProvider: normalizedRuntime
               )
                != result.requestedCursor {
                continue
            }
            recordWorkspaceDirectorySessionPage(
                page.sessions,
                in: result.workspace,
                runtimeProvider: runtimeProvider,
                replacing: consistency == .authoritative && result.requestedCursor == nil
            )
            let pageSessions = sessions(page, in: result.workspace)
            if consistency == .fastIndexed {
                mergeFastIndexedSessionPagePreservingAuthoritativeFields(
                    pageSessions,
                    workspace: result.workspace,
                    runtimeProvider: normalizedRuntime
                )
            } else {
                // 新一轮权威刷新必须能修正旧权威数据；只有弱一致性页需要降级保护。
                mergeSessionPage(
                    pageSessions,
                    completedScope: completedSessionIndexScope(
                        for: result.workspace, runtimeProvider: normalizedRuntime, page: page,
                        consistency: consistency, requestedCursor: result.requestedCursor
                    )
                )
            }
            if normalizedRuntime == "codex" {
                updateWorkspaceSessionFirstPageState(
                    workspace: result.workspace,
                    page: page,
                    consistency: consistency,
                    requestedCursor: result.requestedCursor,
                    runtimeProvider: normalizedRuntime
                )
                recordWorkspaceSessionFirstPageCompletion(
                    workspace: result.workspace,
                    page: page,
                    consistency: consistency,
                    runtimeProvider: normalizedRuntime
                )
            }
            clearWorkspaceUnavailable(result.workspace.id)
        }
    }

    func workspaceSessionFirstPageKey(
        for workspace: AgentWorkspace,
        hostScope: HostScope? = nil,
        runtimeProvider: String = "codex"
    ) -> WorkspaceSessionFirstPageKey {
        WorkspaceSessionFirstPageKey(
            hostScope: hostScope ?? appStore.activeHostScope,
            workspaceID: workspace.id,
            workspacePath: standardizedSessionListPath(workspace.path),
            runtimeProvider: Self.normalizedRuntimeProvider(runtimeProvider)
        )
    }

    func beginIndependentSessionListRequest(
        for workspace: AgentWorkspace,
        hostScope: HostScope,
        runtimeProvider: String
    ) -> SessionListRead {
        let key = workspaceSessionFirstPageKey(
            for: workspace, hostScope: hostScope, runtimeProvider: runtimeProvider
        )
        let read = SessionListRead(key: key)
        pendingSessionListReads.add(read)
        return read
    }

    /// 全局行可能挂在根目录，直到工作树页返回才能知道实际目录，不能用旧 projectID 推断归属。
    func invalidateSessionListRequests(for workspaceID: String? = nil, revoking ids: Set<SessionID> = []) {
        let host = appStore.activeHostScope
        func matchesHost(_ key: SessionListFirstPageRequestKey) -> Bool {
            key.profileID == host.profileID && key.connectionGeneration == Int(truncatingIfNeeded: host.generation)
        }
        for read in pendingSessionListReads.allObjects where read.key.hostScope == host {
            read.invalidate(workspaceID: workspaceID, revoking: ids)
        }
        // 只淘汰命中撤权 ID 的整页。不能删行后继续使用旧页的游标。
        sessionListFirstPageCacheByKey = sessionListFirstPageCacheByKey.filter { key, entry in
            guard matchesHost(key) else { return true }
            return key.workspaceID != workspaceID && !entry.page.sessions.contains { ids.contains($0.id) }
        }
        if !ids.isEmpty {
            // 全局重新发现某个 ID 不等于目录已重新确认。保留同页其它行和续跑游标。
            var retained = workspaceSessionFirstPageCompletionByKey
            for (key, completion) in workspaceSessionFirstPageCompletionByKey
            where key.hostScope == host && !ids.isDisjoint(with: completion.scannedSessionIDs) {
                retained[key]?.scannedSessionIDs.removeAll(where: ids.contains)
            }
            if retained != workspaceSessionFirstPageCompletionByKey {
                workspaceSessionFirstPageCompletionByKey = retained
            }
        }
        guard let workspaceID else { return }
        removeSearchResults(inWorkspace: workspaceID)
        for (key, request) in sessionListFirstPageInFlightByKey
        where matchesHost(key) && key.workspaceID == workspaceID {
            request.traversalControl.stopAfterCurrentPage()
        }
        // 目录失效前扫过的行不能成为下一轮的首屏种子。保留用户已展开窗口的独立深页游标。
        func keep(_ key: WorkspaceSessionFirstPageKey) -> Bool {
            key.hostScope != host || key.workspaceID != workspaceID
        }
        sessionListRequestLineageByWorkspaceKey = sessionListRequestLineageByWorkspaceKey.filter { keep($0.key) }
        let retained = workspaceSessionFirstPageCompletionByKey.filter { keep($0.key) }
        if retained.count != workspaceSessionFirstPageCompletionByKey.count {
            observedWorkspaceSessionFirstPageAdvancedPagesByKey = observedWorkspaceSessionFirstPageAdvancedPagesByKey.filter {
                keep($0.key)
            }
            workspaceSessionFirstPageCompletionByKey = retained
        }
    }

    func currentSessionListRequestLineage(
        workspace: AgentWorkspace,
        hostScope: HostScope,
        runtimeProvider: String = "codex"
    ) -> SessionListRead {
        let key = workspaceSessionFirstPageKey(
            for: workspace,
            hostScope: hostScope,
            runtimeProvider: runtimeProvider
        )
        let lineage = sessionListRequestLineageByWorkspaceKey[key] ?? UUID()
        if sessionListRequestLineageByWorkspaceKey[key] == nil {
            sessionListRequestLineageByWorkspaceKey[key] = lineage
        }
        let read = SessionListRead(key: key, lineage: lineage)
        pendingSessionListReads.add(read)
        return read
    }

    func isCurrentSessionListRequestLineage(
        _ read: SessionListRead,
        workspace: AgentWorkspace,
        hostScope: HostScope? = nil,
        runtimeProvider: String = "codex",
        page: SessionsPage? = nil
    ) -> Bool {
        let key = workspaceSessionFirstPageKey(
            for: workspace, hostScope: hostScope, runtimeProvider: runtimeProvider
        )
        guard read.key == key, read.workspaceIsValid, let lineage = read.lineage,
              sessionListRequestLineageByWorkspaceKey[key] == lineage else { return false }
        return page.map { read.accepts($0) } ?? true
    }

    /// 任何跨 await 的工作区列表结果在提交前都要重新确认身份。
    /// 用户可能已经移除该工作区，或同一 ID 已迁移到另一路径；旧响应不能复活会话或完成态。
    func isCurrentWorkspaceIdentity(
        _ workspace: AgentWorkspace,
        hostScope expectedHostScope: HostScope? = nil
    ) -> Bool {
        if let expectedHostScope, appStore.activeHostScope != expectedHostScope {
            return false
        }
        guard let currentWorkspace = workspacesByID[workspace.id] else {
            return false
        }
        return standardizedSessionListPath(currentWorkspace.path)
            == standardizedSessionListPath(workspace.path)
    }

    func workspaceSessionFirstPageConsistency(
        projectID: String,
        runtimeProvider: String = "codex"
    ) -> SessionListConsistency? {
        guard let workspace = ensureWorkspaceForKnownProjectID(projectID) else {
            return nil
        }
        guard let completion = workspaceSessionFirstPageCompletionByKey[
            workspaceSessionFirstPageKey(for: workspace, runtimeProvider: runtimeProvider)
        ], completion.isPresentationWindowComplete else {
            return nil
        }
        return completion.consistency
    }

    func needsAuthoritativeWorkspaceSessionFirstPage(
        projectID: String,
        runtimeProvider: String = "codex"
    ) -> Bool {
        workspaceSessionFirstPageConsistency(
            projectID: projectID,
            runtimeProvider: runtimeProvider
        ) != .authoritative
    }

    func authoritativeWorkspaceSessionFirstPageContinuationCursor(
        workspace: AgentWorkspace,
        hostScope: HostScope? = nil,
        runtimeProvider: String = "codex"
    ) -> String? {
        let completion = workspaceSessionFirstPageCompletionByKey[
            workspaceSessionFirstPageKey(
                for: workspace,
                hostScope: hostScope,
                runtimeProvider: runtimeProvider
            )
        ]
        guard completion?.consistency == .authoritative,
              completion?.isPresentationWindowComplete == false else {
            return nil
        }
        return completion?.continuationCursor
    }

    func authoritativeWorkspaceSessionFirstPageProgress(
        workspace: AgentWorkspace,
        hostScope: HostScope? = nil,
        runtimeProvider: String = "codex"
    ) -> WorkspaceSessionFirstPageCompletion? {
        let completion = workspaceSessionFirstPageCompletionByKey[
            workspaceSessionFirstPageKey(
                for: workspace,
                hostScope: hostScope,
                runtimeProvider: runtimeProvider
            )
        ]
        guard completion?.consistency == .authoritative,
              completion?.isPresentationWindowComplete == false,
              completion?.continuationCursor != nil else {
            return nil
        }
        return completion
    }

    /// 仅观测：读取工作区首屏 cursor 链最近一次已提交成功结果的累计推进页数；
    /// 优先使用独立非 `@Published` 字典（覆盖业务等价结果保留旧 completion 的分支）。
    func observedAuthoritativeWorkspaceSessionFirstPageAdvancedPages(
        for key: WorkspaceSessionFirstPageKey,
        completion: WorkspaceSessionFirstPageCompletion
    ) -> Int {
        max(0, observedWorkspaceSessionFirstPageAdvancedPagesByKey[key] ?? completion.observedAdvancedPageCount)
    }

    func recordWorkspaceSessionFirstPageCompletion(
        workspace: AgentWorkspace,
        page: SessionsPage,
        consistency: SessionListConsistency,
        runtimeProvider: String = "codex"
    ) {
        guard isCurrentWorkspaceIdentity(workspace) else { return }
        let hostScope = appStore.activeHostScope
        let key = workspaceSessionFirstPageKey(
            for: workspace,
            hostScope: hostScope,
            runtimeProvider: runtimeProvider
        )
        if let existingCompletion = workspaceSessionFirstPageCompletionByKey[key],
           existingCompletion.consistency == .authoritative,
           consistency == .fastIndexed {
            invalidateAuthoritativeWorkspaceSessionPresentationCompletionIfNeeded(
                workspace: workspace,
                runtimeProvider: runtimeProvider
            )
            return
        }
        let presentationWindowComplete = isWorkspaceSessionPresentationWindowComplete(
            workspace: workspace,
            page: page,
            limit: Self.initialSessionPageLimit
        )
        let continuationCursor = consistency == .authoritative && !presentationWindowComplete
            ? page.nextCursor
            : nil
        var seenSessionIDs = Set<SessionID>()
        let scannedSessionIDs = page.sessions.compactMap { session in
            seenSessionIDs.insert(session.id).inserted ? session.id : nil
        }
        let resolvedObservedAdvancedPageCount = page.resolvedObservedAdvancedPageCount
        let existingCompletion = workspaceSessionFirstPageCompletionByKey[key]
        let completion: WorkspaceSessionFirstPageCompletion
        if let existingCompletion,
           existingCompletion.consistency == consistency,
           existingCompletion.isPresentationWindowComplete == presentationWindowComplete,
           existingCompletion.continuationCursor == continuationCursor,
           existingCompletion.scannedSessionIDs == scannedSessionIDs {
            // completedAt 表示首次进入当前语义状态的时刻；相同结果不重写时间戳，
            // 也避免 @Published 在重复轮询时制造无意义的整页刷新。
            completion = existingCompletion
        } else {
            completion = WorkspaceSessionFirstPageCompletion(
                consistency: consistency,
                isPresentationWindowComplete: presentationWindowComplete,
                continuationCursor: continuationCursor,
                scannedSessionIDs: scannedSessionIDs,
                // cursor 推进仍属于同一个“欠填”语义状态，保留首次进入时间；
                // 但 completion 本身必须发布，让下一批和诊断观察到新的安全 continuation。
                completedAt: existingCompletion?.consistency == consistency
                    && existingCompletion?.isPresentationWindowComplete == presentationWindowComplete
                    ? existingCompletion?.completedAt ?? sessionListNow()
                    : sessionListNow(),
                observedAdvancedPageCount: resolvedObservedAdvancedPageCount
            )
        }
        // 仅观测页数独立更新，即使业务等价复用旧 completion 也跟随本次成功结果，不触发 @Published 发布。
        observedWorkspaceSessionFirstPageAdvancedPagesByKey = observedWorkspaceSessionFirstPageAdvancedPagesByKey.filter {
            $0.key.hostScope == hostScope
        }
        observedWorkspaceSessionFirstPageAdvancedPagesByKey[key] = resolvedObservedAdvancedPageCount
        // 旧 generation 的结论永远不能再次命中；一次性构造并比较新字典，避免 filter 和
        // 下标写入分别发布，且相同 completion 不应触发 WorkspaceRoot 的观察更新。
        var nextCompletions = workspaceSessionFirstPageCompletionByKey.filter {
            $0.key.hostScope == hostScope
        }
        nextCompletions[key] = completion
        if nextCompletions != workspaceSessionFirstPageCompletionByKey {
            workspaceSessionFirstPageCompletionByKey = nextCompletions
        }
    }

    /// 弱一致性数据可以补认 child ownership，使已经完成的 20 条权威根会话窗口重新欠填。
    /// 只有仍有安全 continuation 时才失效；真正耗尽的短列表已经是完整展示结果，不应循环重拉。
    func invalidateAuthoritativeWorkspaceSessionPresentationCompletionIfNeeded(
        workspace: AgentWorkspace,
        runtimeProvider: String = "codex"
    ) {
        guard isCurrentWorkspaceIdentity(workspace) else { return }
        let key = workspaceSessionFirstPageKey(
            for: workspace,
            runtimeProvider: runtimeProvider
        )
        guard let existingCompletion = workspaceSessionFirstPageCompletionByKey[key],
              existingCompletion.consistency == .authoritative,
              existingCompletion.isPresentationWindowComplete,
              sessionHasMoreByProjectID[workspace.id] == true,
              sessions(forProjectID: workspace.id).count < Self.initialSessionPageLimit
        else {
            return
        }
        workspaceSessionFirstPageCompletionByKey[key] = WorkspaceSessionFirstPageCompletion(
            consistency: .authoritative,
            isPresentationWindowComplete: false,
            continuationCursor: sessionPageCursorByProjectID[workspace.id],
            // late-child 只改变 sticky ownership；沿用原权威链实际扫描过的 ID，
            // 续跑时会从 sessionsByID 读取最新身份并把被补认的 child 从 root 计数中减掉。
            scannedSessionIDs: existingCompletion.scannedSessionIDs,
            completedAt: sessionListNow(),
            observedAdvancedPageCount: observedAuthoritativeWorkspaceSessionFirstPageAdvancedPages(
                for: key,
                completion: existingCompletion
            )
        )
    }

    func shouldProtectAuthoritativeWorkspaceSessionFirstPage(
        workspace: AgentWorkspace,
        incomingConsistency: SessionListConsistency,
        runtimeProvider: String = "codex"
    ) -> Bool {
        incomingConsistency == .fastIndexed
            && workspaceSessionFirstPageCompletionByKey[
                workspaceSessionFirstPageKey(
                    for: workspace,
                    runtimeProvider: runtimeProvider
                )
            ]?.consistency == .authoritative
    }

    func updateWorkspaceSessionFirstPageState(
        workspace: AgentWorkspace,
        page: SessionsPage,
        consistency: SessionListConsistency,
        requestedCursor: String? = nil,
        runtimeProvider: String = "codex"
    ) {
        guard isCurrentWorkspaceIdentity(workspace) else { return }
        guard !shouldProtectAuthoritativeWorkspaceSessionFirstPage(
            workspace: workspace,
            incomingConsistency: consistency,
            runtimeProvider: runtimeProvider
        ) else {
            // 弱一致性页可以补行和更新运行态，但不能重置权威首屏留下的 cursor 或已展开窗口。
            rebuildProjectSessionListSnapshot(forProjectID: workspace.id)
            return
        }
        let pageStateRequestedCursor: String?
        if let requestedCursor,
           !sessionProjectsWithAdditionalPages.contains(workspace.id)
            || sessionPageCursorByProjectID[workspace.id] == requestedCursor {
            // 未展开窗口可直接推进；已展开窗口只有在 authoritative continuation
            // 与当前 deep cursor 是同一条链时才推进，避免较浅 head-fill cursor 覆盖用户深层位置。
            pageStateRequestedCursor = requestedCursor
        } else {
            pageStateRequestedCursor = nil
        }
        updateSessionPageState(
            projectID: workspace.id,
            page: page,
            requestedCursor: pageStateRequestedCursor
        )
    }

    // 扫描和计数可能重复，页面也可能被丢弃。回执顺序和暂存推送只在实际合并时更新。
    private func sessionForPageScan(_ row: AgentSession, in workspace: AgentWorkspace) -> AgentSession {
        sessionPreparedForStorage(session(row, in: workspace), commitCodexState: false)
    }

    func isWorkspaceSessionPresentationWindowComplete(
        workspace: AgentWorkspace,
        page: SessionsPage,
        limit: Int
    ) -> Bool {
        guard page.hasMore else { return true }
        var listableIDs = Set<SessionID>()
        for rawSession in page.sessions {
            let session = sessionForPageScan(rawSession, in: workspace)
            if isListableSession(session) {
                listableIDs.insert(session.id)
            }
        }
        return listableIDs.count >= max(1, limit)
    }

    @discardableResult
    func applyWorkspaceSessionFirstPage(
        workspace: AgentWorkspace,
        page: SessionsPage,
        runtimeProvider: String = "codex",
        consistency: SessionListConsistency,
        requestedCursor: String? = nil,
        preserveAllLoaded: Bool = false,
        restartsFromFirst: Bool = false,
        directoryPageAlreadyRecorded: Bool = false,
        requestLineage: SessionListRead? = nil
    ) -> Bool {
        guard isCurrentWorkspaceIdentity(workspace) else { return false }
        // 新首屏开始后，旧后台快速页也不能复活已从目录移除的成员。
        if let requestLineage,
           !isCurrentSessionListRequestLineage(
               requestLineage,
               workspace: workspace,
               runtimeProvider: runtimeProvider,
               page: page
           ) {
            return false
        }
        if consistency == .authoritative,
           !restartsFromFirst,
           authoritativeWorkspaceSessionFirstPageContinuationCursor(
               workspace: workspace,
               runtimeProvider: runtimeProvider
           )
            != requestedCursor {
            // 同 cursor waiter 的旧结果允许首个提交者推进；其余 waiter 若观察到进度已改变，
            // 必须丢弃，不能把 completion 或 opaque cursor 倒回上一批。
            return false
        }
        if !directoryPageAlreadyRecorded {
            let replacesDirectory = consistency == .authoritative && requestedCursor == nil
            let membershipChanged = recordWorkspaceDirectorySessionPage(
                page.sessions, in: workspace, runtimeProvider: runtimeProvider, replacing: replacesDirectory
            )
            // 回前台和重连也会用首屏替换目录。分页器自己的请求已由调用方登记，不能触发自刷新。
            if replacesDirectory {
                let key = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: runtimeProvider)
                if let reset = DirectoryPageReset(
                    page: page, previous: sessionLibraryDirectoryResets[key], membershipChanged: membershipChanged
                ) {
                    sessionLibraryDirectoryResets[key] = reset
                }
            }
        }
        let pageSessions = sessions(page, in: workspace)
        let presentationWindowComplete = isWorkspaceSessionPresentationWindowComplete(
            workspace: workspace,
            page: page,
            limit: Self.initialSessionPageLimit
        )
        let completedScope = completedSessionIndexScope(
            for: workspace, runtimeProvider: runtimeProvider, page: page,
            consistency: consistency, requestedCursor: requestedCursor
        )
        if shouldProtectAuthoritativeWorkspaceSessionFirstPage(
            workspace: workspace,
            incomingConsistency: consistency,
            runtimeProvider: runtimeProvider
        ) {
            // authoritative 一旦完成，后续 State DB 稀疏页只能补新 ID 和单调线程身份；
            // 同 ID 的 title/status 等普通字段不能被迟到弱页覆盖。
            mergeFastIndexedSessionPagePreservingAuthoritativeFields(
                pageSessions,
                workspace: workspace,
                runtimeProvider: runtimeProvider
            )
        } else if !presentationWindowComplete {
            // 展示窗口欠填时保留旧可见行，只补充已扫描 canonical 数据；新 cursor 仍可继续推进。
            // fast waiter 可能共享到这张 authoritative 部分页，也必须沿用 merge-only，不能再次删旧根会话。
            mergeSessionPage(pageSessions)
        } else {
            replaceSessionsIfChanged(
                with: pageSessionsPreservingLoadedWindow(
                    pageSessions,
                    projectID: workspace.id,
                    runtimeProvider: runtimeProvider,
                    preserveAllLoaded: preserveAllLoaded,
                    preserveCachedPreviews: completedScope == nil
                ),
                projectID: workspace.id,
                runtimeProvider: runtimeProvider,
                liveIDs: Set(pageSessions.map(\.id))
            )
        }
        updateWorkspaceSessionFirstPageState(
            workspace: workspace,
            page: page,
            consistency: consistency,
            requestedCursor: requestedCursor,
            runtimeProvider: runtimeProvider
        )
        recordWorkspaceSessionFirstPageCompletion(
            workspace: workspace,
            page: page,
            consistency: consistency,
            runtimeProvider: runtimeProvider
        )
        clearWorkspaceUnavailable(workspace.id)
        return true
    }

    func sessionListFirstPage(
        workspace: AgentWorkspace,
        limit: Int,
        reuseRecent: Bool,
        consistency: SessionListConsistency = .fastIndexed,
        source: SessionListRequestSource,
        restartFromFirst: Bool = false,
        client fixedClient: (any SessionStoreAPIClient)? = nil,
        hostScope expectedHostScope: HostScope? = nil,
        runtimeProvider requestedRuntimeProvider: String? = nil,
        fillsPresentationWindow: Bool? = nil,
        isRequestCurrent: (() -> Bool)? = nil
    ) async throws -> SessionListFirstPageResult {
        let effectiveFillsPresentationWindow = fillsPresentationWindow ?? (consistency == .authoritative)
        let requestStartedAt = sessionListNow()
        let generation = sessionListGeneration
        let hostScope = expectedHostScope ?? appStore.activeHostScope
        func canConsume() -> Bool {
            isCurrentSessionListRequest(generation)
                && isCurrentWorkspaceIdentity(workspace, hostScope: hostScope)
                && isRequestCurrent?() != false
        }
        // 共享任务独立于每个调用者。先检查本次等待的提交权，再解包成功或错误（包括迟到的 401）。
        func consume(_ result: Result<SessionsPage, Error>) throws -> SessionsPage {
            guard canConsume() else { throw CancellationError() }
            return try result.get()
        }
        guard canConsume() else { throw CancellationError() }
        let client = try fixedClient ?? clientFactory()
        let runtimeProvider: String
        if let requestedRuntimeProvider {
            runtimeProvider = Self.normalizedRuntimeProvider(requestedRuntimeProvider)
        } else {
            runtimeProvider = try await primarySessionRuntimeProvider(client: client)
        }
        guard canConsume() else { throw CancellationError() }
        prepareSessionListForCurrentRoute()
        var requestLineage = currentSessionListRequestLineage(
            workspace: workspace,
            hostScope: hostScope,
            runtimeProvider: runtimeProvider
        )
        let completionKey = workspaceSessionFirstPageKey(
            for: workspace,
            hostScope: hostScope,
            runtimeProvider: runtimeProvider
        )
        let authoritativeProgress = consistency == .authoritative
            && !restartFromFirst
            && effectiveFillsPresentationWindow
            ? authoritativeWorkspaceSessionFirstPageProgress(
                workspace: workspace,
                hostScope: hostScope,
                runtimeProvider: runtimeProvider
            )
            : nil
        let requestedCursor = authoritativeProgress?.continuationCursor
        // 仅观测：与 requestedCursor 在同一段无 await 的状态读取中捕获，避免等待在途请求或限流冷却期间
        // 被并发刷新推进/重启后，旧 waiter 用旧游标发出带新 pageIndex 的 RPC。
        let priorObservedAdvancedPages = authoritativeProgress.map {
            observedAuthoritativeWorkspaceSessionFirstPageAdvancedPages(for: completionKey, completion: $0)
        } ?? 0
        let key = SessionListFirstPageRequestKey(
            profileID: hostScope.profileID,
            connectionGeneration: generation.route,
            workspaceID: workspace.id,
            workspacePath: workspace.path,
            runtimeProvider: runtimeProvider,
            limit: limit,
            consistency: consistency,
            cursor: requestedCursor
        )
        while true {
            guard canConsume() else { throw CancellationError() }
            guard requestLineage.workspaceIsValid else { throw CancellationError() }
            // 手动刷新可以绕过短缓存，但同一时刻仍必须等待已存在的共享请求。
            if let inFlight = sessionListFirstPageInFlightByKey[key] {
                if !inFlight.requestLineage.canShare || !inFlight.traversalControl.shouldContinue
                    || (effectiveFillsPresentationWindow && !inFlight.fillsPresentationWindow) {
                    // 先排空已撤销或覆盖不足的请求，再启动新首屏，避免同一工作区并发触发 -32080。
                    _ = try? await inFlight.task.value
                    retireSessionListFirstPageInFlight(key: key, id: inFlight.id)
                    continue
                }
                // 在真正加入共享请求时即记录复用，确保共享请求失败、限流或取消时仍能准确对账。
                WorkspaceSwipeSignpost.recordRefreshDelivery(
                    workspaceID: workspace.id,
                    runtime: key.runtimeProvider,
                    delivery: .sharedInFlight
                )
                inFlight.traversalControl.addConsumer(isRequestCurrent)
                let page = try consume(await inFlight.task.result)
                guard inFlight.requestLineage.accepts(page) else { throw CancellationError() }
                SessionListDiagnostics.completed(
                    source: source,
                    consistency: consistency,
                    delivery: .sharedInFlight,
                    count: page.sessions.count,
                    duration: sessionListNow().timeIntervalSince(requestStartedAt)
                )
                return SessionListFirstPageResult(
                    page: page,
                    runtimeProvider: key.runtimeProvider,
                    requestedCursor: key.cursor,
                    requestLineage: inFlight.requestLineage
                )
            }

            let matchesCurrentWorkspace: (SessionListFirstPageRequestKey) -> Bool = { candidate in
                candidate.profileID == key.profileID
                    && candidate.connectionGeneration == key.connectionGeneration
                    && candidate.workspaceID == key.workspaceID
                    && candidate.workspacePath == key.workspacePath
            }

            // 旧请求行数较少或不填窗，也占用同一个网关名额；撤权后等其结束再单独取页。
            if let pending = sessionListFirstPageInFlightByKey.first(where: {
                matchesCurrentWorkspace($0.key) && $0.key.runtimeProvider == key.runtimeProvider
                    && !$0.value.requestLineage.canShare
            }) {
                _ = try? await pending.value.task.value
                retireSessionListFirstPageInFlight(key: pending.key, id: pending.value.id)
                continue
            }

            if consistency == .authoritative,
               let weakerInFlight = sessionListFirstPageInFlightByKey.first(where: { entry in
                    matchesCurrentWorkspace(entry.key)
                        && entry.key.runtimeProvider == key.runtimeProvider
                        && entry.key.consistency == .fastIndexed
               }) {
                // 冷启动的 fastIndexed 可能早于前台精确首屏。不能把弱结果冒充 authoritative，
                // 也不能并发再打一个 thread/list；先排空弱请求，再回到循环重新加入/创建精确 single-flight。
                // waiter 只按请求身份退休已经完成的旧 entry；即使旧 owner 稍后恢复，也不能误删同 key 的新请求。
                // 弱请求失败或取消时，只要当前 host/task 仍有效，前台 authoritative 仍必须继续真正请求一次。
                _ = try? await weakerInFlight.value.task.value
                retireSessionListFirstPageInFlight(
                    key: weakerInFlight.key,
                    id: weakerInFlight.value.id
                )
                guard isCurrentWorkspaceIdentity(workspace, hostScope: hostScope),
                      !Task.isCancelled else {
                    throw CancellationError()
                }
                continue
            }

            if consistency == .authoritative,
               restartFromFirst,
               let continuationInFlight = sessionListFirstPageInFlightByKey.first(where: { entry in
                   matchesCurrentWorkspace(entry.key)
                       && entry.key.runtimeProvider == key.runtimeProvider
                       && entry.key.consistency == .authoritative
                       && entry.key.cursor != nil
               }) {
                // 用户主动刷新必须从 nil 首屏开始，但仍要先排空正在执行的 continuation，
                // 避免同一工作区并发两条 thread/list cursor 链。
                continuationInFlight.value.traversalControl.stopAfterCurrentPage()
                _ = try? await continuationInFlight.value.task.value
                retireSessionListFirstPageInFlight(
                    key: continuationInFlight.key,
                    id: continuationInFlight.value.id
                )
                guard isCurrentWorkspaceIdentity(workspace, hostScope: hostScope),
                      !Task.isCancelled else {
                    throw CancellationError()
                }
                continue
            }

            if consistency == .fastIndexed,
               let authoritativeContinuationInFlight = sessionListFirstPageInFlightByKey.first(where: { entry in
                   matchesCurrentWorkspace(entry.key)
                       && entry.key.runtimeProvider == key.runtimeProvider
                       && entry.key.consistency == .authoritative
                       && entry.key.cursor != key.cursor
               }) {
                // continuation page 不能冒充 fastIndexed 的 nil 首屏，但 gateway 同一工作区
                // 仍只允许一条 thread/list cursor 链：先排空权威续跑，再单独发弱首屏。
                _ = try? await authoritativeContinuationInFlight.value.task.value
                retireSessionListFirstPageInFlight(
                    key: authoritativeContinuationInFlight.key,
                    id: authoritativeContinuationInFlight.value.id
                )
                guard isCurrentWorkspaceIdentity(workspace, hostScope: hostScope),
                      !Task.isCancelled else {
                    throw CancellationError()
                }
                continue
            }

            // 会话库只需要 8 条时，可以复用同工作区正在执行的 20 条请求；反向复用会缩短主列表，不能做。
            // 后台快速刷新也可以等待更强的权威请求；权威刷新不能复用快速索引结果，否则会重新引入漏会话问题。
            if let (largerKey, largerInFlight) = sessionListFirstPageInFlightByKey.first(where: { entry in
                matchesCurrentWorkspace(entry.key)
                    && entry.key.runtimeProvider == key.runtimeProvider
                    && entry.key.cursor == key.cursor
                    && (
                        entry.key.consistency == key.consistency
                            || (key.consistency == .fastIndexed && entry.key.consistency == .authoritative)
                    )
                    && entry.key.limit >= key.limit
                    && (!effectiveFillsPresentationWindow || entry.value.fillsPresentationWindow)
            }) {
                if !largerInFlight.traversalControl.shouldContinue {
                    _ = try? await largerInFlight.task.value
                    retireSessionListFirstPageInFlight(key: largerKey, id: largerInFlight.id)
                    continue
                }
                // 在真正加入更强共享请求时即记录复用，不因后续失败、限流或取消而丢失复用计数。
                WorkspaceSwipeSignpost.recordRefreshDelivery(
                    workspaceID: workspace.id,
                    runtime: key.runtimeProvider,
                    delivery: .largerInFlight
                )
                largerInFlight.traversalControl.addConsumer(isRequestCurrent)
                let page = try consume(await largerInFlight.task.result)
                guard largerInFlight.requestLineage.accepts(page) else { throw CancellationError() }
                SessionListDiagnostics.completed(
                    source: source,
                    consistency: consistency,
                    delivery: .largerInFlight,
                    count: page.sessions.count,
                    duration: sessionListNow().timeIntervalSince(requestStartedAt)
                )
                return SessionListFirstPageResult(
                    page: page,
                    runtimeProvider: key.runtimeProvider,
                    requestedCursor: key.cursor,
                    requestLineage: largerInFlight.requestLineage
                )
            }
            let now = sessionListNow()
            if reuseRecent,
               key.cursor == nil,
               let cached = sessionListFirstPageCacheByKey[key]
                    ?? cachedSessionListEntry(
                        workspace: workspace,
                        runtimeProvider: runtimeProvider,
                        minimumLimit: limit,
                        consistency: consistency,
                        hostScope: hostScope
                    ),
               now.timeIntervalSince(cached.loadedAt) < sessionListFirstPageCacheTTL {
                SessionListDiagnostics.completed(
                    source: source,
                    consistency: consistency,
                    delivery: .cache,
                    count: cached.page.sessions.count,
                    duration: sessionListNow().timeIntervalSince(requestStartedAt)
                )
                WorkspaceSwipeSignpost.recordRefreshDelivery(
                    workspaceID: workspace.id,
                    runtime: key.runtimeProvider,
                    delivery: .cache
                )
                return SessionListFirstPageResult(
                    isFromCache: true,
                    page: cached.page,
                    runtimeProvider: key.runtimeProvider,
                    requestedCursor: key.cursor,
                    requestLineage: requestLineage
                )
            }

            if let cooldownDelay = sessionListCooldownDelayNanoseconds(for: workspace, runtime: runtimeProvider) {
                // 只有弱一致性后台轮询可以复用旧页。authoritative 必须等待窗口后真的请求；
                // 否则 fastIndexed 稀疏缓存会被调用方误记成“精确首屏已完成”。
                if consistency == .fastIndexed, reuseRecent,
                   let stale = cachedSessionListPage(
                       workspace: workspace,
                       runtimeProvider: runtimeProvider,
                       minimumLimit: limit
                   ) {
                    SessionListDiagnostics.completed(
                        source: source,
                        consistency: consistency,
                        delivery: .staleCache,
                        count: stale.sessions.count,
                        duration: sessionListNow().timeIntervalSince(requestStartedAt)
                    )
                    WorkspaceSwipeSignpost.recordRefreshDelivery(
                        workspaceID: workspace.id,
                        runtime: key.runtimeProvider,
                        delivery: .staleCache
                    )
                    return SessionListFirstPageResult(
                        isStale: true,
                        isFromCache: true,
                        page: stale,
                        runtimeProvider: key.runtimeProvider,
                        requestedCursor: key.cursor,
                        requestLineage: requestLineage
                    )
                }
                // 冷启动或精确刷新等待窗口并继续请求，保证首屏最终自动恢复。
                let before = sessionListNow()
                await sessionListSleep(cooldownDelay)
                try Task.checkCancellation()
                // 等待期间可能已有同查询开始或预算延后，重新检查在途、缓存与截止时间。
                guard sessionListNow() > before else { throw CancellationError() }
                continue
            }
            break
        }

        // 续跑只带上当前权威链真正扫描过的 ID，不能把旧缓存或已经“显示更多”的旧页
        // 冒充权威种子；从 sessionsByID 重建可吸收迟到的 sticky child ownership。
        let presentationSeedSessions = authoritativeProgress?.scannedSessionIDs.compactMap {
            requestLineage.canSeed($0) ? sessionsByID[$0] : nil
        } ?? []
        let requestID = UUID()
        if restartFromFirst {
            // 只有真正创建新的 nil 首屏任务时才换代；并发手动刷新若加入同一任务，
            // 会在上面的 exact in-flight 分支复用同一 lineage，不会让 owner 失效。
            sessionListRequestLineageByWorkspaceKey[completionKey] = UUID()
            requestLineage = currentSessionListRequestLineage(
                workspace: workspace, hostScope: hostScope, runtimeProvider: runtimeProvider
            )
        }
        let traversalControl = SessionListFirstPageTraversalControl(isRequestCurrent: isRequestCurrent)
        let firstPageRPCContext = WorkspaceSwipeSignpost.derivedRPCContext(
            workspaceID: workspace.id,
            runtime: runtimeProvider,
            mode: Self.resolvedObservedRPCMode(for: source),
            pageIndex: priorObservedAdvancedPages
        )
        let task = Task {
            let batchPage = try await WorkspaceSwipeSignpost.$rpcContext.withValue(firstPageRPCContext) {
                try await sessionListPageFillingPresentationWindow(
                    client: client,
                    workspace: workspace,
                    runtimeProvider: runtimeProvider,
                    cursor: requestedCursor,
                    limit: limit,
                    consistency: consistency,
                    source: source,
                    expectedHostScope: hostScope,
                    initialSessions: presentationSeedSessions,
                    fillsPresentationWindow: effectiveFillsPresentationWindow,
                    firstPageRead: requestLineage,
                    isRequestCurrent: { self.isCurrentSessionListRequest(generation) && traversalControl.shouldContinue }
                )
            }
            guard priorObservedAdvancedPages > 0 else {
                return batchPage
            }
            return SessionsPage(
                sessions: batchPage.sessions,
                requestedAt: batchPage.requestedAt,
                nextCursor: batchPage.nextCursor,
                hasMore: batchPage.hasMore,
                listMeta: batchPage.listMeta,
                rawSortEvidenceBySessionID: batchPage.rawSortEvidenceBySessionID,
                observedAdvancedPageCount: priorObservedAdvancedPages &+ batchPage.resolvedObservedAdvancedPageCount
            )
        }
        sessionListFirstPageInFlightByKey[key] = SessionListFirstPageInFlight(
            id: requestID,
            task: task,
            traversalControl: traversalControl,
            requestLineage: requestLineage,
            fillsPresentationWindow: effectiveFillsPresentationWindow,
            libraryOwner: source == .libraryIndex ? sessionLibraryIndexRefreshJob?.id : nil
        )
        do {
            let page = try consume(await task.result)
            retireSessionListFirstPageInFlight(key: key, id: requestID)
            guard isCurrentWorkspaceIdentity(workspace, hostScope: hostScope),
                  !Task.isCancelled,
                  traversalControl.shouldContinue,
                  requestLineage.accepts(page),
                  sessionListRequestLineageByWorkspaceKey[completionKey] == requestLineage.lineage else {
                throw CancellationError()
            }
            if requestLineage.canShare, key.cursor == nil,
               consistency != .authoritative
                || isWorkspaceSessionPresentationWindowComplete(
                    workspace: workspace,
                    page: page,
                    limit: limit
                ) {
                sessionListFirstPageCacheByKey[key] = SessionListFirstPageCacheEntry(
                    page: page,
                    loadedAt: sessionListNow()
                )
            }
            SessionListDiagnostics.completed(
                source: source,
                consistency: consistency,
                delivery: .network,
                count: page.sessions.count,
                duration: sessionListNow().timeIntervalSince(requestStartedAt)
            )
            WorkspaceSwipeSignpost.recordRefreshDelivery(
                workspaceID: workspace.id,
                runtime: key.runtimeProvider,
                delivery: .network
            )
            return SessionListFirstPageResult(
                page: page,
                runtimeProvider: key.runtimeProvider,
                requestedCursor: key.cursor,
                requestLineage: requestLineage
            )
        } catch {
            retireSessionListFirstPageInFlight(key: key, id: requestID)
            throw error
        }
    }

    /// transport 的 limit 约束 raw rows；子 Agent 过滤仍可能让展示层不足一页。
    /// 精确首屏与“显示更多”必须沿 opaque cursor 补齐顶层会话，child 仍随 raw rows 进入 canonical Store。
    func sessionListPageFillingPresentationWindow(
        client: any SessionStoreAPIClient,
        workspace: AgentWorkspace,
        runtimeProvider: String,
        cursor initialCursor: String?,
        limit: Int,
        consistency: SessionListConsistency,
        source: SessionListRequestSource,
        expectedHostScope: HostScope,
        initialSessions: [AgentSession] = [],
        excludingListableSessionIDs: Set<SessionID> = [],
        fillsPresentationWindow: Bool = true,
        firstPageRead: SessionListRead? = nil,
        isRequestCurrent: (() -> Bool)? = nil
    ) async throws -> SessionsPage {
        let generation = sessionListGeneration
        let requestedAt = sessionListNow()
        let targetCount = max(1, limit)
        var requestedCursor = initialCursor
        var seenCursors = Set<String>()
        if let initialCursor {
            seenCursors.insert(initialCursor)
        }
        var collectedIndexBySessionID: [SessionID: Int] = [:]
        var listableSessionIDs = Set<SessionID>()
        var collectedSessions: [AgentSession] = []
        var collectorID: UUID?
        var notices: [(SessionID, CodexReadReceipt)] = []
        defer {
            if let collectorID { codexSessionSync.collectingPages[collectorID] = nil }
        }
        for rawSession in initialSessions {
            let session = sessionForPageScan(rawSession, in: workspace)
            guard collectedIndexBySessionID[session.id] == nil else { continue }
            collectedIndexBySessionID[session.id] = collectedSessions.count
            collectedSessions.append(session)
            if isListableSession(session),
               !excludingListableSessionIDs.contains(session.id) {
                listableSessionIDs.insert(session.id)
            }
        }
        // 延续上层传入的跨批次页索引（如单运行时「显示更多」与「全部」模式续页），避免每次重入都从第 0 页重新编号；
        // `observedAdvancedPages` 仅在非 `.samePageRetry` 时递增，不改变业务 `pagesScanned`。
        let basePageIndex = WorkspaceSwipeSignpost.rpcContext?.pageIndex ?? 0
        var observedAdvancedPages = 0
        var pagesScanned = 0
        var lastPage = SessionsPage(sessions: [])
        var collectedRawSortEvidence: [SessionID: RawSortEvidence] = [:]
        var worstListMeta: SessionListMeta?
        var worstListMetaSeverityRank = -1
        var stoppedOnSamePageRetry = false

        while true {
            if Task.isCancelled {
                WorkspaceSwipeSignpost.recordCancel(
                    layer: .pageTask,
                    workspaceID: workspace.id,
                    runtime: runtimeProvider,
                    cause: .cancelledBeforeSend
                )
                throw CancellationError()
            }
            guard isCurrentSessionListRequest(generation),
                  isCurrentWorkspaceIdentity(workspace, hostScope: expectedHostScope) else {
                throw CancellationError()
            }
            guard isRequestCurrent?() != false else {
                throw CancellationError()
            }

            // 独立翻页和单运行时手动刷新也尊重网关期限，醒来后再校验主机和请求所有权。
            if fillsPresentationWindow, source != .libraryIndex,
               let delay = sessionListCooldownDelayNanoseconds(for: workspace, runtime: runtimeProvider) {
                let before = sessionListNow()
                await sessionListSleep(delay)
                guard sessionListNow() > before else { throw CancellationError() }
                continue
            }
            if pagesScanned == 0, initialCursor == nil, initialSessions.isEmpty, let firstPageRead {
                guard isCurrentSessionListRequestLineage(
                    firstPageRead, workspace: workspace, hostScope: expectedHostScope, runtimeProvider: runtimeProvider
                ) else { throw CancellationError() }
                firstPageRead.startUnseededFirstPage()
            }
            let remainingListable = max(1, targetCount - listableSessionIDs.count)
            let rawPageLimit = sessionPresentationFillRawPageLimit(
                remainingListable: remainingListable,
                observedRawCount: collectedSessions.count,
                observedListableCount: listableSessionIDs.count,
                fillsPresentationWindow: fillsPresentationWindow,
                allowsAdaptiveOversampling: consistency == .authoritative
            )
            let archiveSnapshot = archiveReconciliationSnapshot(consistency: consistency)
            let pageStartedAt = ProcessInfo.processInfo.systemUptime
            let pageContext = WorkspaceSwipeSignpost.derivedRPCContext(
                workspaceID: workspace.id,
                runtime: runtimeProvider,
                mode: Self.resolvedObservedRPCMode(for: source),
                pageIndex: basePageIndex + observedAdvancedPages
            )
            let page = try await requestSessionListPage(
                scope: expectedHostScope, workspace: workspace, runtime: runtimeProvider
            ) {
                try await WorkspaceSwipeSignpost.$rpcContext.withValue(pageContext) {
                    try await client.sessionsPage(
                        workspace: workspace,
                        runtimeProvider: runtimeProvider,
                        cursor: requestedCursor,
                        limit: rawPageLimit,
                        consistency: consistency
                    )
                }
            }
            SessionListDiagnostics.refreshStage("page_received", startedAt: pageStartedAt, source: source)
            if Task.isCancelled {
                WorkspaceSwipeSignpost.recordCancel(
                    layer: .pageTask,
                    workspaceID: workspace.id,
                    runtime: runtimeProvider,
                    cause: .cancelledAfterResponse
                )
                throw CancellationError()
            }
            guard isCurrentSessionListRequest(generation),
                  isCurrentWorkspaceIdentity(workspace, hostScope: expectedHostScope),
                  isRequestCurrent?() != false else {
                throw CancellationError()
            }
            reconcileArchivedSessions(page.sessions, snapshot: archiveSnapshot)
            pagesScanned += 1
            lastPage = page
            let pageDisposition = SessionListMeta.resolvedDisposition(
                from: page.listMeta,
                isControlledGlobal: false
            )
            if case .samePageRetry = pageDisposition {
                // 同页重试不推进观测页索引。
            } else {
                observedAdvancedPages += 1
            }
            let pageIntegrity = SessionListMeta.resolvedIntegrity(
                from: page.listMeta,
                runtimeProvider: runtimeProvider,
                isControlledGlobal: false
            )
            let integrityRank = Self.listMetaIntegritySeverityRank(pageIntegrity)
            if pagesScanned == 1 || integrityRank > worstListMetaSeverityRank {
                worstListMetaSeverityRank = integrityRank
                worstListMeta = page.listMeta
            }
            for (sessionID, evidence) in page.rawSortEvidenceBySessionID where collectedRawSortEvidence[sessionID] == nil {
                collectedRawSortEvidence[sessionID] = evidence
            }

            for rawSession in page.sessions {
                // 稀疏列表可能暂时丢 parent/source；先恢复 Store 已知的 sticky ownership，
                // 否则 child 会被误计成 root 并让 authoritative completion 提前成立。
                let session = sessionForPageScan(rawSession, in: workspace)
                if let index = collectedIndexBySessionID[session.id] {
                    // 普通字段以后页为准。只在同一连接内保留较新的显式回执，扫描不更新落库水位。
                    let previous = collectedSessions[index]
                    var merged = sessionPreservingSubagentOwnership(session, withKnown: previous)
                    if let prior = previous.codexReceipt, prior.connectionID == merged.codexStateConnection {
                        merged.codexPageReplacedRevisions = previous.codexPageReplacedRevisions
                        if let later = merged.codexReceipt, later.connectionID == prior.connectionID,
                           later.observed >= prior.observed {
                            if later.position == .manual, later.sameVersion(as: prior) {
                                // 后页仍负责排序。用户可能在翻页间隙打开会话，单独保留该标记的首次时间。
                                merged.codexPageFirstManual = previous.codexPageFirstManual ?? prior
                            } else if later.revision != prior.revision {
                                CodexReceiptOrder.remember(prior.revision, in: &merged.codexPageReplacedRevisions)
                            }
                        } else {
                            merged.codexReceipt = prior
                            merged.codexPageFirstManual = previous.codexPageFirstManual
                        }
                    }
                    collectedSessions[index] = merged
                    if isListableSession(merged),
                       !excludingListableSessionIDs.contains(merged.id) {
                        listableSessionIDs.insert(merged.id)
                    } else {
                        listableSessionIDs.remove(merged.id)
                    }
                    continue
                }
                collectedIndexBySessionID[session.id] = collectedSessions.count
                collectedSessions.append(session)
                if isListableSession(session),
                   !excludingListableSessionIDs.contains(session.id) {
                    listableSessionIDs.insert(session.id)
                }
            }

            if case .samePageRetry = pageDisposition {
                // 网关显式要求同页重试（如 git_ownership_pending）：保留该页 listMeta 与重试游标，
                // 立即停止翻页，不因 nextCursor == requestedCursor 误抛 invalidResponse。
                stoppedOnSamePageRetry = true
                break
            }
            guard !page.hasMore || page.nextCursor != nil else {
                // has_more 没有 opaque continuation 无法安全推进，不能伪装成 exhausted。
                throw AgentAPIError.invalidResponse
            }
            guard fillsPresentationWindow,
                  listableSessionIDs.count < targetCount,
                  page.hasMore,
                  let nextCursor = page.nextCursor
            else {
                break
            }
            // cursor 不前进时不能把 transport 完成误记成 presentation 完成，也不能形成请求风暴。
            guard nextCursor != requestedCursor,
                  seenCursors.insert(nextCursor).inserted
            else {
                throw AgentAPIError.invalidResponse
            }
            guard pagesScanned < Self.maximumSessionPresentationFillPageCount else { break }
            requestedCursor = nextCursor
            if runtimeProvider == "codex", collectorID == nil {
                // 仅在还有下一页时借用本次去重索引。通知不能新增成员，失败或取消也不会污染其他请求。
                prepareCodexSyncScope()
                let id = UUID()
                collectorID = id
                codexSessionSync.collectingPages[id] = { sessionID, value in
                    guard let index = collectedIndexBySessionID[sessionID],
                          collectedSessions[index].codexStateConnection == value.connectionID else { return }
                    if notices.count >= CodexSessionSync.noticeLimit { notices.removeFirst() }
                    notices.append((sessionID, value))
                }
            }
        }
        for (id, value) in notices {
            guard let index = collectedIndexBySessionID[id],
                  collectedSessions[index].codexStateConnection == value.connectionID else { continue }
            collectedSessions[index].codexPageNotices.append(value)
        }

        let effectiveListMeta: SessionListMeta?
        if stoppedOnSamePageRetry, let retryMeta = lastPage.listMeta {
            if worstListMetaSeverityRank > Self.listMetaIntegritySeverityRank(
                SessionListMeta.resolvedIntegrity(
                    from: retryMeta,
                    runtimeProvider: runtimeProvider,
                    isControlledGlobal: false
                )
            ) {
                effectiveListMeta = SessionListMeta(
                    schemaVersion: worstListMeta?.schemaVersion ?? retryMeta.schemaVersion,
                    complete: worstListMeta?.complete,
                    sources: worstListMeta?.sources ?? retryMeta.sources,
                    degradedReason: worstListMeta?.degradedReason ?? retryMeta.degradedReason,
                    degradedSources: worstListMeta?.degradedSources ?? retryMeta.degradedSources,
                    rawPageDisposition: retryMeta.rawPageDisposition,
                    retryReason: retryMeta.retryReason
                )
            } else {
                effectiveListMeta = retryMeta
            }
        } else {
            effectiveListMeta = worstListMeta
        }

        let hasMore = (lastPage.hasMore || stoppedOnSamePageRetry) && lastPage.nextCursor != nil
        SessionListDiagnostics.presentationWindowCompleted(
            source: source,
            consistency: consistency,
            rawCount: collectedSessions.count,
            listableCount: listableSessionIDs.count,
            pagesScanned: pagesScanned,
            hasMore: hasMore
        )
        return SessionsPage(
            sessions: collectedSessions,
            requestedAt: requestedAt,
            nextCursor: hasMore ? lastPage.nextCursor : nil,
            hasMore: hasMore,
            listMeta: effectiveListMeta,
            rawSortEvidenceBySessionID: collectedRawSortEvidence,
            observedAdvancedPageCount: observedAdvancedPages
        )
    }

    /// 仅观测：`.libraryIndex` 后台目录扫描在无上游 RPC 上下文时归入 `.background`，
    /// 保留上游已显式传入的 `.single` / `.all` 模式。
    private static func resolvedObservedRPCMode(
        for source: SessionListRequestSource
    ) -> WorkspaceSwipeSignpost.BrowseMode {
        WorkspaceSwipeSignpost.rpcContext?.mode ?? (source == .libraryIndex ? .background : .single)
    }

    private static func listMetaIntegritySeverityRank(_ integrity: RuntimeSessionListIntegrity) -> Int {
        switch integrity {
        case .trusted:
            return 0
        case .unverifiedHealth:
            return 1
        case .unverifiedGlobalDisposition:
            return 2
        case .degraded:
            return 3
        }
    }

    /// 首次网络请求和 fastIndexed 路径保持调用方给定的小页；只有 authoritative 已经观察到
    /// child 稀释且仍欠填时，才按累计密度估算下一批 raw rows。额外取回的 root 留在 canonical Store
    /// 作为本地预取缓冲，工作区 View 仍用独立可见窗口原子展示 20 条。
    func sessionPresentationFillRawPageLimit(
        remainingListable: Int,
        observedRawCount: Int,
        observedListableCount: Int,
        fillsPresentationWindow: Bool,
        allowsAdaptiveOversampling: Bool
    ) -> Int {
        let remainingListable = max(1, remainingListable)
        guard fillsPresentationWindow,
              allowsAdaptiveOversampling,
              observedRawCount > 0 else {
            return min(remainingListable, Self.maximumSessionPresentationFillRawPageLimit)
        }

        // observedListableCount=0 时用 1 作为保守密度分母，结果会自然封顶 50，
        // 不因 child-only 页除零，也不会把非法的 60 发送给 Gateway。
        let estimatedRawCount = Int(ceil(
            Double(remainingListable) * Double(max(1, observedRawCount))
                / Double(max(1, observedListableCount))
        ))
        let estimateWithSafety = Int(ceil(
            Double(estimatedRawCount) * Double(Self.sessionPresentationFillEstimateSafetyNumerator)
                / Double(Self.sessionPresentationFillEstimateSafetyDenominator)
        ))
        return min(
            Self.maximumSessionPresentationFillRawPageLimit,
            max(Self.minimumSessionPresentationFillPageLimit, estimateWithSafety)
        )
    }

    // thread/list 局部预算按实际 cwd 区分。无 cwd 的跨目录发现有自己的预算。
    func sessionListBudgetKey(for workspace: AgentWorkspace?, runtime: String = "codex") -> SessionListBudgetKey {
        SessionListBudgetKey(
            scope: appStore.activeHostScope,
            runtime: Self.normalizedRuntimeProvider(runtime),
            cwd: workspace.map { standardizedSessionListPath($0.path) }
        )
    }

    private var globalHistoryBudgetKey: SessionListBudgetKey {
        SessionListBudgetKey(scope: appStore.activeHostScope, runtime: "", cwd: nil)
    }

    func sessionListCooldownDelayNanoseconds(for workspace: AgentWorkspace?, runtime: String = "codex") -> UInt64? {
        let key = sessionListBudgetKey(for: workspace, runtime: runtime)
        let now = sessionListNow()
        var maximum: TimeInterval = 0
        // 除网关渠道外，其他原生目录请求不消费历史下行预算。
        let keys = RuntimeFeatureSupport.appServerRuntimeProviders.contains(key.runtime) ? [key, globalHistoryBudgetKey] : [key]
        for budget in keys {
            guard let until = sessionListCooldownUntilByBudgetKey[budget] else { continue }
            if until <= now {
                sessionListCooldownUntilByBudgetKey.removeValue(forKey: budget)
            } else {
                maximum = max(maximum, until.timeIntervalSince(now))
            }
        }
        return maximum > 0 ? UInt64(ceil(maximum * 1_000_000_000)) : nil
    }

    @discardableResult
    func recordGlobalHistoryCooldown(_ error: Error, delay: UInt64) -> Bool {
        let underlying = (error as? HistoryFirstPageFetchFailure)?.underlying ?? error
        guard case CodexAppServerConnectionError.appServer(let rpc) = underlying,
              rpc.code == -32080, let data = rpc.data?.objectValue,
              data["reason"]?.stringValue == "history_budget_limited",
              data["scope"]?.stringValue == "global" else { return false }
        recordSessionListCooldown(globalHistoryBudgetKey, delay: delay)
        return true
    }

    private func recordSessionListCooldown(_ key: SessionListBudgetKey, delay: UInt64) {
        let until = sessionListNow().addingTimeInterval(Double(delay) / 1_000_000_000)
        sessionListCooldownUntilByBudgetKey[key] = max(sessionListCooldownUntilByBudgetKey[key] ?? .distantPast, until)
    }

    func requestSessionListPage(
        scope: HostScope,
        workspace: AgentWorkspace?,
        runtime: String,
        request: () async throws -> SessionsPage
    ) async throws -> SessionsPage {
        // 目录扫描和续页也会经过此处。窗口内不发额外探测，也不能把跳过的通道结算为空页。
        guard scope == appStore.activeHostScope, !Task.isCancelled,
              sessionListCooldownDelayNanoseconds(for: workspace, runtime: runtime) == nil else {
            throw CancellationError()
        }
        let generation = sessionListGeneration
        let observation = runtime == "agy" ? appStore.beginAgyListObservation() : nil
        do {
            let page = try await request()
            guard isCurrentSessionListRequest(generation), scope == appStore.activeHostScope else {
                throw CancellationError()
            }
            if let observation { appStore.finishAgyListObservation(observation, message: nil) }
            return page
        } catch {
            guard isCurrentSessionListRequest(generation), scope == appStore.activeHostScope else {
                throw CancellationError()
            }
            if let observation, Self.isAgyListConnectionFailure(error),
               case .failed(let message) = workspaceSessionLoadFailureDisposition(error, runtimeProvider: runtime) {
                appStore.finishAgyListObservation(observation, message: message)
            }
            if let failure = sessionListPolicyFailure(from: error),
               !recordGlobalHistoryCooldown(error, delay: failure.retryAfterNanoseconds) {
                recordSessionListCooldown(
                    sessionListBudgetKey(for: workspace, runtime: runtime),
                    delay: failure.retryAfterNanoseconds
                )
            }
            throw error
        }
    }

    /// owner 与 waiter 都只能退休自己观察到的那一代请求，避免旧 continuation 删除同 key 的新 in-flight。
    func retireSessionListFirstPageInFlight(
        key: SessionListFirstPageRequestKey,
        id: UUID
    ) {
        guard sessionListFirstPageInFlightByKey[key]?.id == id else { return }
        sessionListFirstPageInFlightByKey.removeValue(forKey: key)
    }

    func cachedSessionListPage(
        workspace: AgentWorkspace,
        runtimeProvider: String,
        minimumLimit: Int
    ) -> SessionsPage? {
        cachedSessionListEntry(
            workspace: workspace,
            runtimeProvider: runtimeProvider,
            minimumLimit: minimumLimit
        )?.page
    }

    func cachedSessionListEntry(
        workspace: AgentWorkspace,
        runtimeProvider: String,
        minimumLimit: Int,
        consistency: SessionListConsistency = .fastIndexed,
        hostScope: HostScope? = nil
    ) -> SessionListFirstPageCacheEntry? {
        let resolvedHostScope = hostScope ?? appStore.activeHostScope
        guard resolvedHostScope == appStore.activeHostScope,
              preparedSessionListGeneration == sessionListGeneration else { return nil }
        let resolvedGeneration = appStore.connectionGeneration
        return sessionListFirstPageCacheByKey
            .filter { entry in
                entry.key.profileID == resolvedHostScope.profileID
                    && entry.key.connectionGeneration == resolvedGeneration
                    && entry.key.workspaceID == workspace.id
                    && entry.key.workspacePath == workspace.path
                    && entry.key.runtimeProvider == runtimeProvider
                    && entry.key.cursor == nil
                    && entry.key.limit >= minimumLimit
                    && (consistency != .authoritative || entry.key.consistency == .authoritative)
            }
            .max { $0.value.loadedAt < $1.value.loadedAt }?
            .value
    }

    func standardizedSessionListPath(_ rawPath: String) -> String {
        WorkspacePathIdentity.hostDirectoryPath(rawPath)
    }

    func updateSessionPageState(
        projectID: String,
        page: SessionsPage,
        requestedCursor: String?
    ) {
        if requestedCursor == nil,
           sessionProjectsWithAdditionalPages.contains(projectID),
           sessionHasMoreByProjectID[projectID] != nil {
            // 用户已经把工作区翻到更深窗口后，轮询/网络恢复/手动刷新只负责合并最新首屏。
            // 若用首屏 cursor 覆盖深层 continuation，下一次“显示更多”会重复第二页；
            // exhausted 也必须保留，否则已消失的入口会被错误恢复。
            rebuildProjectSessionListSnapshot(forProjectID: projectID)
            return
        }
        if let cursor = page.nextCursor, page.hasMore {
            sessionPageCursorByProjectID[projectID] = cursor
            sessionHasMoreByProjectID[projectID] = true
        } else {
            sessionPageCursorByProjectID.removeValue(forKey: projectID)
            sessionHasMoreByProjectID[projectID] = false
        }
        rebuildProjectSessionListSnapshot(forProjectID: projectID)
    }

    /// 同一主机重建隧道时 HostScope 不变。保留已展示的会话和请求序号，释放旧线路的短缓存与加载占位。
    func prepareSessionListForCurrentRoute() {
        let generation = sessionListGeneration
        let previous = preparedSessionListGeneration
        guard previous != generation else { return }
        preparedSessionListGeneration = generation
        guard previous != nil else { return }
        // 同代取消一个等待者仍可复用物理请求。只在换代时移出旧任务，迟到清理仍按 UUID 匹配。
        sessionListFirstPageInFlightByKey.removeAll(keepingCapacity: true)
        sessionListFirstPageCacheByKey.removeAll(keepingCapacity: true)
        sessionFirstPageLoadingConsistencyByProjectID.removeAll()
        sessionFirstPageWaiterCountByProjectID.removeAll()
        for (projectID, token) in sessionPageLoadingTokenByProjectID {
            finishSessionPageRequest(projectID: projectID, token: token)
        }
    }

    // 会话列表请求是按 project 并发的：用户快速切项目、刷新、展开加载更多时，
    // 旧响应可能晚于新响应返回。每次请求递增 token，落库前只接受当前 token。
    func beginSessionPageRequest(projectID: String) -> Int {
        // 普通分页会取代正在等待的首屏提交权；旧 waiter 的 defer 看到新 token 后只做 no-op。
        sessionFirstPageLoadingConsistencyByProjectID.removeValue(forKey: projectID)
        sessionFirstPageWaiterCountByProjectID.removeValue(forKey: projectID)
        let token = (sessionPageRequestTokenByProjectID[projectID] ?? 0) + 1
        sessionPageRequestTokenByProjectID[projectID] = token
        sessionPageLoadingTokenByProjectID[projectID] = token
        rebuildProjectSessionListSnapshot(forProjectID: projectID)
        return token
    }

    /// 相同首屏请求共享提交 token；fastIndexed 在前时，后到的 authoritative 只提升一致性、不换 token。
    /// 网络 single-flight 负责串行升级 RPC；这里保证任一 waiter 都不会仅因启动顺序失去提交权。
    func beginSessionFirstPageRequest(
        projectID: String,
        consistency: SessionListConsistency
    ) -> Int {
        prepareSessionListForCurrentRoute()
        if let token = sessionPageLoadingTokenByProjectID[projectID],
           let activeConsistency = sessionFirstPageLoadingConsistencyByProjectID[projectID] {
            // 提交权只允许从 fastIndexed 单调提升为 authoritative。提升时沿用 token，
            // 让先开始的弱请求可以结束，但不能因后来的精确 waiter 把两边结果都判成过期。
            if activeConsistency == .fastIndexed, consistency == .authoritative {
                sessionFirstPageLoadingConsistencyByProjectID[projectID] = .authoritative
            }
            sessionFirstPageWaiterCountByProjectID[projectID, default: 0] += 1
            return token
        }
        let token = beginSessionPageRequest(projectID: projectID)
        sessionFirstPageLoadingConsistencyByProjectID[projectID] = consistency
        sessionFirstPageWaiterCountByProjectID[projectID] = 1
        return token
    }

    func finishSessionPageRequest(projectID: String, token: Int) {
        guard sessionPageLoadingTokenByProjectID[projectID] == token else {
            return
        }
        sessionPageLoadingTokenByProjectID.removeValue(forKey: projectID)
        rebuildProjectSessionListSnapshot(forProjectID: projectID)
    }

    func finishSessionFirstPageRequest(projectID: String, token: Int) {
        guard sessionPageLoadingTokenByProjectID[projectID] == token else {
            return
        }
        let waiterCount = sessionFirstPageWaiterCountByProjectID[projectID] ?? 1
        guard waiterCount <= 1 else {
            sessionFirstPageWaiterCountByProjectID[projectID] = waiterCount - 1
            return
        }
        sessionFirstPageLoadingConsistencyByProjectID.removeValue(forKey: projectID)
        sessionFirstPageWaiterCountByProjectID.removeValue(forKey: projectID)
        finishSessionPageRequest(projectID: projectID, token: token)
    }

    func isCurrentSessionPageRequest(projectID: String, token: Int) -> Bool {
        sessionPageRequestTokenByProjectID[projectID] == token
    }

    var canAutomaticallyRefreshSessionList: Bool {
        !Task.isCancelled && !isAppInBackground && !isNetworkUnavailable
            && connectionTermination == nil && appStore.allowsAutomaticSessionTraffic
    }

    func pollSelectedProjectSessionsWhileVisible() async {
        while !Task.isCancelled {
            if connectionTermination != nil || appStore.requiresRePairing {
                return
            }
            await sessionListSleep(sessionListPollingDelayNanoseconds())
            if Task.isCancelled {
                return
            }
#if DEBUG
            guard !isDebugWorkbenchUISeedActive else {
                continue
            }
#endif
            guard appStore.isConfigured, canAutomaticallyRefreshSessionList else { continue }
            let scope = ConnectionProbeScope(appStore)
            if let selectedProjectID {
                await refreshSessions(forProjectID: selectedProjectID, showLoading: false, isBackgroundPoll: true)
            }
            // 选中目录的请求在途时，线路可能被切换，或刚收到新的握手拒绝。
            guard scope.canVerify(appStore), canAutomaticallyRefreshSessionList else { continue }
            // 「会话」页允许没有当前工作区。另一端创建的 Harness 会话只能从全局目录
            // 被发现，因此全局兜底不能被 selectedProjectID 这项页面局部状态挡住。
            await refreshSessionLibraryIndexIfStale()
        }
    }

    func refreshSessionLibraryIndexIfStale() async {
        let now = sessionListNow()
        if let lastSessionLibraryIndexRefreshAt,
           now.timeIntervalSince(lastSessionLibraryIndexRefreshAt) < sessionLibraryIndexPollingInterval {
            // 其它通道已刷新时，只在下一次轮询补齐失败的通道，优先最久未成功的一个。
            guard sessionLibraryIndexRefreshJob == nil,
                  let retry = sessionLibraryRetryAt.filter({ $0.value <= now }).keys.min(by: {
                      (sessionLibrarySuccessAt[$0] ?? .distantPast) < (sessionLibrarySuccessAt[$1] ?? .distantPast)
                  }) else { return }
            await refreshSessionLibraryIndex(onlyRuntime: retry)
            return
        }
        await refreshSessionLibraryIndex()
    }

    func sessionListPollingDelayNanoseconds() -> UInt64 {
        // 快档只补偿「本该有前台事件流却断开」的选中会话：断开期间它的输出与状态只能靠轮询。
        // 停在列表页、看电脑端持有或其他只读会话时本来就没有可写事件流，行状态另有运行时
        // 推送（#683）；这时也用快档，常驻轮询会把列表翻页压进 gateway 的次数预算（#716）。
        guard webSocketStatus != .connected,
              let session = selectedSession,
              !session.isLocalDraft,
              canControlSession(session) else {
            return sessionListConnectedPollingDelayNanoseconds
        }
        return sessionListDisconnectedPollingDelayNanoseconds
    }

}

extension SessionStore {
    func scheduleSessionListRecovery(
        workspace: AgentWorkspace, runtime: String, consistency: SessionListConsistency,
        message: String, failure: SessionListPolicyFailure, remainingRetries: Int = 1
    ) {
        guard selectedProjectID == workspace.id else { return }
        sessionListRecovery?.task.cancel()
        let scope = ConnectionProbeScope(appStore)
        let id = UUID()
        let sleep = sessionListSleep
        let deadline = sessionListNow().addingTimeInterval(Double(failure.retryAfterNanoseconds) / 1_000_000_000)
        let task = Task { @MainActor [weak self] in
            await sleep(failure.retryAfterNanoseconds)
            guard let self, self.sessionListRecovery?.id == id else { return }
            defer {
                if !Task.isCancelled, self.sessionListRecovery?.id == id { self.sessionListRecovery = nil }
            }
            guard self.sessionListNow() >= deadline, self.canAutomaticallyRefreshSessionList,
                  scope.canVerify(self.appStore), self.selectedProjectID == workspace.id,
                  self.isCurrentWorkspaceIdentity(workspace, hostScope: scope.host) else { return }
            // 已有列表继续可用。恢复只刷新当前目录，不改变选择或吞掉发送等新错误。
            await self.refreshSessions(
                forProjectID: workspace.id, showLoading: false, clearErrorOnSuccess: false,
                updateStatusMessage: false, reportErrorOnFailure: false, reuseRecent: false,
                consistency: consistency, activatesProject: false,
                recoveryRuntime: runtime, remainingListRecoveryRetries: remainingRetries
            )
        }
        sessionListRecovery = (id, workspace.id, runtime, message, scope, task)
    }

    func finishSessionListRecovery(projectID: String, runtime: String) {
        guard let recovery = sessionListRecovery, recovery.projectID == projectID,
              recovery.runtime == runtime else { return }
        sessionListRecovery = nil
        recovery.task.cancel()
        if statusMessage == recovery.message { statusMessage = nil }
        if operationFeedback?.kind == .info, operationFeedback?.message == recovery.message {
            operationFeedback = nil
        }
        if errorMessageOrigin == .connectionProbe, errorMessage == recovery.message {
            setErrorMessage(nil)
        }
    }
}
