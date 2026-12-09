import Foundation

struct DirectoryScopedLibraryRefreshOutcome {
    var fetchedSessionIDs: Set<SessionID> = []
    /// 只有真正取得目录响应才计数；原生 deepseek 协调器不计入。
    var succeededRequestCount = 0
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
        var runtimes: [String] = []
        for runtime in RuntimeFeatureSupport.runtimeProviders {
            if (try? await client.runtimeChannelAvailable(runtimeProvider: runtime)) == true {
                runtimes.append(runtime)
            }
        }
        return runtimes
    }

    func primarySessionRuntimeProvider(
        client: any SessionStoreAPIClient
    ) async throws -> String {
        guard let runtime = await availableSessionRuntimeProviders(client: client).first else {
            throw CodexAppServerSessionRuntimeError.gatewayUnavailable
        }
        return runtime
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

    func recordWorkspaceDirectorySessionPage(
        _ items: [AgentSession],
        in workspace: AgentWorkspace,
        runtimeProvider: String,
        replacing: Bool
    ) {
        guard isCurrentWorkspaceIdentity(workspace) else { return }
        let normalizedRuntime = Self.normalizedRuntimeProvider(runtimeProvider)
        let key = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: normalizedRuntime)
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
        if next != workspaceDirectorySessionIDsByKey {
            workspaceDirectorySessionIDsByKey = next
        }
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

    func directoryScopedSessions(
        workspaceID: String,
        runtimeProvider: String
    ) -> [AgentSession] {
        guard let workspace = workspacesByID[workspaceID] else { return [] }
        let runtime = Self.normalizedRuntimeProvider(runtimeProvider)
        let key = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: runtime)
        let confirmedGlobalIDs = workspaceDirectorySessionIDsByKey[key] ?? []
        let scoped = sessions.compactMap { item -> AgentSession? in
            let belongsToWorkspace = controlledGlobalSessionIDs.contains(item.id)
                ? confirmedGlobalIDs.contains(item.id)
                : item.projectID == workspace.id
            guard isListableSession(item),
                  Self.normalizedRuntimeProvider(item.runtimeProvider ?? item.source) == runtime,
                  belongsToWorkspace
            else {
                return nil
            }
            return session(item, in: workspace)
        }
        return Self.sortedSessions(scoped)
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
        var confirmedGlobalIDsByRuntime: [String: Set<SessionID>] = [:]
        confirmedGlobalIDsByRuntime.reserveCapacity(runtimeProviders.count)
        for provider in runtimeProviders {
            let normalized = Self.normalizedRuntimeProvider(provider)
            if normalizedProviders.insert(normalized).inserted {
                let key = workspaceDirectoryScopeKey(for: workspace, runtimeProvider: normalized)
                confirmedGlobalIDsByRuntime[normalized] = workspaceDirectorySessionIDsByKey[key] ?? []
            }
        }

        var seen: Set<CanonicalSessionKey> = []
        var combined: [AgentSession] = []
        for item in sessions {
            let runtime = Self.normalizedRuntimeProvider(item.runtimeProvider ?? item.source)
            guard normalizedProviders.contains(runtime) else { continue }
            let belongsToWorkspace = controlledGlobalSessionIDs.contains(item.id)
                ? (confirmedGlobalIDsByRuntime[runtime]?.contains(item.id) == true)
                : item.projectID == workspace.id
            guard belongsToWorkspace, isListableSession(item) else { continue }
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
        var map: [CanonicalSessionKey: SubagentOwnershipEvidence] = [:]
        for item in sessions {
            let evidence = SubagentOwnershipEvidence(session: item)
            guard evidence.isSubagent else { continue }
            let key = CanonicalSessionKey(session: item, hostScope: hostScope)
            map[key] = evidence.merged(with: map[key])
        }
        return map
    }

    func alignGlobalSessionToKnownDirectoryScope(_ item: AgentSession) -> AgentSession {
        guard controlledGlobalSessionIDs.contains(item.id),
              let workspace = workspaceForDirectoryScopedSession(item) else {
            return item
        }
        return session(item, in: workspace)
    }

    func removeWorkspaceDirectorySessionScopes(workspaceID: String) {
        workspaceCreatedSessionIDsByKey = workspaceCreatedSessionIDsByKey.filter { $0.key.workspaceID != workspaceID }
        let next = workspaceDirectorySessionIDsByKey.filter { $0.key.workspaceID != workspaceID }
        if next != workspaceDirectorySessionIDsByKey {
            workspaceDirectorySessionIDsByKey = next
        }
    }

    func removeWorkspaceDirectorySessionIDs(_ sessionIDs: Set<SessionID>) {
        guard !sessionIDs.isEmpty else { return }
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
        generation: Int
    ) async -> DirectoryScopedLibraryRefreshOutcome {
        var outcome = DirectoryScopedLibraryRefreshOutcome()
        let runtimes = RuntimeFeatureSupport.runtimeProviders
        let orderedRuntimes = runtimes.filter { $0 == preferredRuntimeProvider }
            + runtimes.filter { $0 != preferredRuntimeProvider }
        for runtimeProvider in orderedRuntimes {
            if runtimeProvider != "codex",
               (try? await client.runtimeChannelAvailable(runtimeProvider: runtimeProvider)) != true { continue }
            // 只有选中工作区的主渠道由 15 秒前台轮询维护，可以复用；
            // 其他渠道没有别的刷新来源，每轮都必须查询。主渠道未知时也不能跳过。
            if consistency == .fastIndexed, workspace.id == selectedProjectID,
               let primaryRuntimeProvider,
               Self.normalizedRuntimeProvider(runtimeProvider) == Self.normalizedRuntimeProvider(primaryRuntimeProvider) {
                let cached = directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: runtimeProvider)
                if !cached.isEmpty {
                    // 复用也是本轮目录依据；否则后续全局撤权会误删这些仍有效的行。
                    outcome.fetchedSessionIDs.formUnion(cached.map(\.id))
                    continue
                }
            }
            guard appStore.activeHostScope == hostScope, !Task.isCancelled else { return outcome }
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
                continue
            }
            let result = await sessionLibraryPage(
                workspace: workspace,
                runtimeProvider: runtimeProvider,
                consistency: consistency,
                restartFromFirst: restartFromFirst,
                client: client,
                hostScope: hostScope
            )
            if result.page != nil { outcome.succeededRequestCount += 1 }
            guard appStore.activeHostScope == hostScope, !Task.isCancelled else { return outcome }
            outcome.fetchedSessionIDs.formUnion((result.page?.sessions ?? []).filter {
                Self.normalizedRuntimeProvider($0.runtimeProvider ?? $0.source) == runtimeProvider
            }.map(\.id))
            mergeSessionLibraryPages(
                [result],
                generation: generation,
                consistency: consistency,
                runtimeProvider: runtimeProvider,
                restartsFromFirst: restartFromFirst
            )
        }
        return outcome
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
        preservesWireOrder: Bool = false
    ) async throws -> SessionsPage {
        guard let workspace = ensureWorkspaceForKnownProjectID(projectID) else {
            throw CancellationError()
        }
        let lease = try captureProjectsGitHostLease()
        let normalizedRuntime = Self.normalizedRuntimeProvider(runtimeProvider)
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
                        reuseRecent: false,
                        consistency: .authoritative,
                        source: .workspaceForeground,
                        restartFromFirst: restartFromFirst,
                        client: lease.client,
                        hostScope: lease.scope,
                        runtimeProvider: normalizedRuntime,
                        fillsPresentationWindow: fillsPresentationWindow
                    )
                }
                canonicalFirstPageResult = result
                page = result.page
            } else {
                page = try await WorkspaceSwipeSignpost.$rpcContext.withValue(propagatedContext) {
                    try await sessionListPageFillingPresentationWindow(
                        client: lease.client,
                        workspace: workspace,
                        runtimeProvider: normalizedRuntime,
                        cursor: cursor,
                        limit: requestedLimit,
                        consistency: .authoritative,
                        source: cursor == nil ? .workspaceForeground : .workspaceLoadMore,
                        expectedHostScope: lease.scope,
                        excludingListableSessionIDs: excludingListableSessionIDs,
                        fillsPresentationWindow: fillsPresentationWindow
                    )
                }
            }
            try requireCurrentProjectsGitHost(lease)
            if let canonicalFirstPageResult,
               let requestLineage = canonicalFirstPageResult.requestLineage,
               !isCurrentSessionListRequestLineage(
                   requestLineage,
                   workspace: workspace,
                   hostScope: lease.scope,
                   runtimeProvider: normalizedRuntime
               ) {
                // 旧首屏即使稍后在 apply 阶段会被拒绝，也不能先覆盖目录成员集合。
                throw CancellationError()
            }
            standaloneAttemptOutcome = "ok"
        } catch {
            standaloneAttemptOutcome = isCancellationError(error)
                ? "cancelled"
                : (sessionListPolicyFailure(from: error) != nil ? "rate_limited" : "err")
            throw error
        }

        let prepared = sessions(page.sessions, in: workspace).map(sessionPreparedForStorage)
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
                requestLineage: canonicalFirstPageResult.requestLineage
            )
        } else {
            mergeSessionPage(prepared)
            clearWorkspaceUnavailable(workspace.id)
        }

        let listable = prepared.filter { session in
            isListableSession(session)
                && !excludingListableSessionIDs.contains(session.id)
                && Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == normalizedRuntime
        }
        return SessionsPage(
            sessions: preservesWireOrder ? listable : SessionIndexStore.sortedSessions(listable),
            nextCursor: page.nextCursor,
            hasMore: page.hasMore,
            listMeta: page.listMeta,
            rawSortEvidenceBySessionID: page.rawSortEvidenceBySessionID,
            observedAdvancedPageCount: page.observedAdvancedPageCount
        )
    }
}
