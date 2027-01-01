import Foundation

// 恢复会话选择，合并列表投影并维护索引与搜索结果。
extension SessionStore {
    func prepareSelectedSessionAfterRefresh(
        _ session: AgentSession,
        autoAttach: Bool,
        selectionLease: SessionSelectionLease
    ) async {
        guard isSelectionLeaseCurrent(selectionLease) else { return }
        if session.isLocalDraft {
            // 会话列表轮询可以保留选中的本地草稿，但绝不能为它读历史或建立订阅。
            disconnectWebSocket()
            return
        }
        await loadHistoryIfNeeded(for: session)
        guard isSelectionLeaseCurrent(selectionLease) else { return }
        if isConnectingForCodexTakeover(session) || hasRejectedSessionConnection(sessionID: session.id) { return }
        if session.cwdMissing == true {
            disconnectWebSocket()
            return
        }
        if session.isRunning {
            if autoAttach && (canControlSession(session) || isProtocolReadOnlySession(session)) {
                // 前台恢复会反复走到这里；已加载会话的 loadHistoryIfNeeded 是 no-op，此时若做
                // 完整回放，backlog 里的旧卡会被追加到已合并的时间线后面。状态级回放已经
                // 覆盖 completed 内容，足够补齐离开期间的输出。
                connectWebSocket(session, replayBufferedEvents: false)
            } else if !canControlSession(session) {
                disconnectWebSocket()
            }
        } else if autoAttach {
            if enterDesktopHeldModeWithoutWriterAttachIfNeeded(for: session, refreshInBackground: true) {
                scheduleQuietHistoryRefresh(for: session)
            } else {
                // 非运行会话回前台仍恢复页面连接。连接只读取持久化历史；发送时再由 gateway
                // 按当前 owner 建立写入路径，期间完成的输出由静默补拉兜底。
                connectWebSocket(session, replayBufferedEvents: false, allowNonRunning: true)
                scheduleQuietHistoryRefresh(for: session)
            }
        } else if connectedSessionID != nil {
            disconnectWebSocket()
        }
    }

    static func replacingSessions(_ current: [AgentSession], with fresh: [AgentSession], projectID: String?) -> [AgentSession] {
        SessionIndexStore.replacingSessions(current, with: fresh, projectID: projectID)
    }

    func replaceSessionsIfChanged(
        with fresh: [AgentSession],
        projectID: String?,
        runtimeProvider: String? = nil,
        liveIDs: Set<SessionID>? = nil
    ) {
        var nextFresh: [AgentSession] = []
        var indexByID: [SessionID: Int] = [:]
        nextFresh.reserveCapacity(fresh.count)
        for row in fresh {
            _ = mergeSessionIntoBatch(row, sessions: &nextFresh, indexByID: &indexByID)
        }
        let next = SessionIndexStore.replacingSessions(
            sessions, with: nextFresh, projectID: projectID, runtimeProvider: runtimeProvider
        )
        ingestSessionContexts(next)
        if let liveIDs {
            commitLiveSessionIndex(next, liveIDs: liveIDs)
        } else if next != sessions {
            sessions = next
        }
    }

    func pageSessionsPreservingSelection(_ fresh: [AgentSession], projectID: String) -> [AgentSession] {
        var result = fresh
        var knownIDs = Set(fresh.map(\.id))

        if let selectedSessionID,
           let selected = sessionsByID[selectedSessionID],
           selected.projectID == projectID,
           !knownIDs.contains(selected.id),
           shouldRetainSessionMissingFromFreshPage(selected) {
            knownIDs.insert(selected.id)
            result.append(selected)
        }

        if let carSelection = selectedCarStatusSession,
           let selected = sessionsByID[carSelection.sessionID],
           selected.projectID == projectID,
           !knownIDs.contains(selected.id),
           shouldRetainSessionMissingFromFreshPage(selected) {
            result.append(selected)
        }

        // 分页首屏只取最近会话；用户正在查看或明确设为状态 Widget 的旧会话必须保留，
        // 否则前台刷新/清空远端搜索会让后续状态同步失去 canonical 数据源。
        return result
    }

    func pageSessionsPreservingLoadedWindow(
        _ fresh: [AgentSession],
        projectID: String,
        runtimeProvider: String? = nil,
        preserveAllLoaded: Bool = false,
        preserveCachedPreviews: Bool = true
    ) -> [AgentSession] {
        acknowledgeRecentActivityProjections(in: fresh)
        let freshIDs = Set(fresh.map(\.id))
        recordRunningSessionsMissingFromFreshPage(freshIDs: freshIDs, projectID: projectID, runtimeProvider: runtimeProvider)
        var result = pageSessionsPreservingSelection(fresh, projectID: projectID)
        var knownIDs = Set(result.map(\.id))
        // 生命周期合并必须读取 canonical sessions；`sessions(forProjectID:)` 是顶层展示投影，
        // 已按 MIM-24 排除 child，不能用来决定 canonical 数据是否保留。
        let canonicalProjectSessions = canonicalSessions(forProjectID: projectID)
        let projectedSessions = canonicalProjectSessions.filter { session in
            guard recentActivityProjectionBySessionID[session.id] != nil,
                  shouldRetainSessionMissingFromFreshPage(session),
                  !knownIDs.contains(session.id) else {
                return false
            }
            knownIDs.insert(session.id)
            return true
        }
        // 新建/发送后的列表请求可能命中旧缓存或旧的 single-flight 响应；服务端列表确认前不能删掉本地最近项。
        result.append(contentsOf: projectedSessions)
        let knownRunningSessions = canonicalProjectSessions.filter { session in
            guard session.isRunning,
                  shouldRetainSessionMissingFromFreshPage(session),
                  !knownIDs.contains(session.id) else {
                return false
            }
            knownIDs.insert(session.id)
            return true
        }
        // thread/list 的索引可能短暂落后于实时事件：先短暂保留，连续缺失后用
        // thread/read 校准。读取也失败时最多保留 3 个刷新周期，不能形成永久幽灵运行态。
        result.append(contentsOf: knownRunningSessions)

        let knownChildSessions = canonicalProjectSessions.filter { session in
            guard session.isSubagentThread,
                  shouldRetainSessionMissingFromFreshPage(session),
                  !knownIDs.contains(session.id) else {
                return false
            }
            knownIDs.insert(session.id)
            return true
        }
        // workspace thread/list 可能不返回已通过父上下文进入的 child。顶层展示继续隐藏它，
        // 但刷新不能删除父子导航、历史与次级观察仍依赖的 canonical 记录。
        result.append(contentsOf: knownChildSessions)

        let controlledGlobalSessions = canonicalProjectSessions.filter { session in
            guard controlledGlobalSessionIDs.contains(session.id),
                  shouldRetainSessionMissingFromFreshPage(session),
                  !knownIDs.contains(session.id) else {
                return false
            }
            knownIDs.insert(session.id)
            return true
        }
        // 工作区 thread/list 只查询精确 cwd，不会返回同仓外部 Worktree。只保留本 Host
        // 已由 agentd 全局裁剪授权的 ID；下一次完整全局遍历会负责清除已消失项。
        result.append(contentsOf: controlledGlobalSessions)

        if preserveCachedPreviews, !cachedPreviewSessionIDs.isEmpty {
            result.append(contentsOf: canonicalProjectSessions.filter {
                cachedPreviewSessionIDs.contains($0.id) && knownIDs.insert($0.id).inserted
            })
        }

        guard preserveAllLoaded
                || sessionProjectsWithAdditionalPages.contains(projectID)
                || isShowingAllSessions(projectID: projectID) else {
            return result
        }

        let olderLoadedSessions = canonicalProjectSessions.filter { session in
            guard shouldRetainSessionMissingFromFreshPage(session),
                  !cachedPreviewSessionIDs.contains(session.id),
                  !knownIDs.contains(session.id) else {
                return false
            }
            knownIDs.insert(session.id)
            return true
        }
        guard !olderLoadedSessions.isEmpty else {
            return result
        }
        // 用户已经展开/翻页看到的旧会话属于本地分页窗口；后台首屏刷新只更新最新状态，
        // 不能把这些旧页踢掉，否则列表会在轮询后从“图二”回跳到“图一”。
        result.append(contentsOf: olderLoadedSessions)
        return result
    }

    func recordRunningSessionsMissingFromFreshPage(freshIDs: Set<SessionID>, projectID: String, runtimeProvider: String? = nil) {
        // 只结算本页 Runtime：Codex 首屏既不能给同工作区的 Claude 会话累加缺失，也不能清掉它的计数（#721）。
        let inRuntime = { (session: AgentSession) in SessionIndexStore.isSession(session, inRuntime: runtimeProvider) }
        let runningSessions = canonicalSessions(forProjectID: projectID).filter { $0.isRunning && inRuntime($0) }
        let runningIDs = Set(runningSessions.map(\.id))

        // 当前页重新出现、或实时事件已把它改成终态时，连续缺失计数立即失效。
        let resolvedSessionIDs: [SessionID] = missingRunningSessionStateByID.compactMap { element in
            let (sessionID, state) = element
            guard state.projectID == projectID,
                  sessionsByID[sessionID].map(inRuntime) ?? true,
                  freshIDs.contains(sessionID) || !runningIDs.contains(sessionID) else {
                return nil
            }
            return sessionID
        }
        for sessionID in resolvedSessionIDs {
            missingRunningSessionStateByID.removeValue(forKey: sessionID)
        }

        for session in runningSessions where !freshIDs.contains(session.id) {
            let previous = missingRunningSessionStateByID[session.id]?.consecutiveRefreshMisses ?? 0
            let nextMisses = previous + 1
            missingRunningSessionStateByID[session.id] = MissingRunningSessionState(
                projectID: projectID,
                consecutiveRefreshMisses: nextMisses
            )
            if nextMisses >= Self.missingRunningSessionReadThreshold,
               nextMisses <= Self.maximumUnverifiedRunningSessionMisses {
                scheduleMissingRunningSessionReconciliation(session)
            }
        }
    }

    func canonicalSessions(forProjectID projectID: String) -> [AgentSession] {
        sessions.filter { $0.projectID == projectID }
    }

    func shouldRetainSessionMissingFromFreshPage(_ session: AgentSession) -> Bool {
        guard session.isRunning,
              let state = missingRunningSessionStateByID[session.id] else {
            return true
        }
        return state.consecutiveRefreshMisses <= Self.maximumUnverifiedRunningSessionMisses
            || missingRunningSessionReconciliationTasksByID[session.id] != nil
    }

    func scheduleMissingRunningSessionReconciliation(_ session: AgentSession) {
        guard missingRunningSessionReconciliationTasksByID[session.id] == nil else {
            return
        }
        let sessionID = session.id
        missingRunningSessionReconciliationTasksByID[sessionID] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.missingRunningSessionReconciliationTasksByID.removeValue(forKey: sessionID)
            }
            do {
                let response = try await self.clientFactory().session(
                    id: sessionID,
                    afterSeq: self.logStore.lastSeq(for: sessionID)
                )
                try Task.checkCancellation()
                let refreshed = self.session(response.session, in: self.workspaceForSession(session))
                // thread/read 是这里的权威状态：无论仍在运行还是已经完成，都从新的事实重新计数。
                self.missingRunningSessionStateByID.removeValue(forKey: sessionID)
                self.upsert(refreshed)
                if !refreshed.isRunning {
                    self.clearForegroundActivity(sessionID: sessionID)
                    self.clearRuntimeActivity(sessionID: sessionID)
                }
            } catch is CancellationError {
                return
            } catch {
                // 读取失败不猜测终态；后续刷新还会再校准一次，但未验证状态最多只保留 3 个周期。
                return
            }
        }
    }

    func sessions(_ page: SessionsPage, in workspace: AgentWorkspace) -> [AgentSession] {
        page.sessions.map { session(sessionPreservingObservedCompletion($0, requestedAt: page.requestedAt), in: workspace) }
    }

    func resetSessionListProjections() {
        listProjectionBySessionID = [:]
        recentActivityProjectionBySessionID = [:]
        piIndexObservedAtBySessionID = [:]
    }

    // AGY 可能在结束前取到 running，等其它目录读完或滚动停下才提交。
    // 只忽略跨过这次结束且无更新证据的旧行，后续请求仍能发现同秒启动的新任务。
    func sessionPreservingObservedCompletion(_ incoming: AgentSession, requestedAt: Date?) -> AgentSession {
        // 目录批次可能等横滑结束才提交。只保护跨过实时推送的旧行，不比较两台设备的时钟。
        // 后发的目录请求仍可校准状态，包括 Pi 切换到时间更早的分支。
        if let requestedAt, let observedAt = piIndexObservedAtBySessionID[incoming.id],
           requestedAt < observedAt, RuntimeFeatureSupport.isPi(incoming.runtimeProvider ?? incoming.source),
           let current = sessionsByID[incoming.id], RuntimeFeatureSupport.isPi(current.runtimeProvider ?? current.source),
           (incoming.updatedAt ?? .distantPast) <= (current.updatedAt ?? .distantPast) {
            return current
        }
        // 即使没有回执，也能用取页时间识别晚于同连接运行探测才提交的旧占用结论。
        if incoming.writerHeldElsewhere == false, let connection = incoming.codexStateConnection,
           let requestedAt, let current = sessionsByID[incoming.id], current.codexStateConnection == connection,
           let checkedAt = codexSessionSync.confirmedRun(for: current)?.checkedAt ?? codexSessionSync.lastSuccess[incoming.id],
           requestedAt < checkedAt, current.writerHeldElsewhere == true {
            var row = incoming
            row.writerHeldElsewhere = true
            return row
        }
        guard incoming.runtimeProvider == "agy", incoming.activityState.isRunning, incoming.activeTurnID == nil,
              let requestedAt, let finishedAt = historyCompletionObservedAtBySessionID[incoming.id],
              requestedAt < finishedAt, let current = sessionsByID[incoming.id],
              (incoming.updatedAt ?? .distantPast) <= (current.updatedAt ?? .distantPast)
        else { return incoming }
        return current
    }

    func sessionPreservingHarnessModel(_ incoming: AgentSession) -> AgentSession {
        // 搜索或其他稀疏目录项没有模型投影，不能擦掉同一主机的已知模型。
        guard incoming.harnessModelSelection == nil,
              RuntimeFeatureSupport.isDeepSeek(incoming.runtimeProvider ?? incoming.source),
              let known = sessionsByID[incoming.id]?.harnessModelSelection else { return incoming }
        var updated = incoming
        updated.harnessModelSelection = known
        return updated
    }

    func session(_ item: AgentSession, in workspace: AgentWorkspace?) -> AgentSession {
        guard let workspace else {
            return alignSessionToKnownWorkspace(item)
        }
        var projected = AgentSession(
            id: item.id,
            projectID: workspace.id,
            project: workspace.name,
            dir: item.dir.isEmpty ? workspace.path : item.dir,
            title: item.title,
            status: item.status,
            source: item.source,
            runtimeProvider: item.runtimeProvider,
            harnessModelSelection: item.harnessModelSelection,
            resumeID: item.resumeID,
            createdAt: item.createdAt,
            updatedAt: item.updatedAt,
            recencyAt: item.recencyAt,
            preview: item.preview,
            activeTurnID: item.activeTurnID,
            lastSeq: item.lastSeq,
            revision: item.revision,
            usage: item.usage,
            rateLimit: item.rateLimit,
            pendingApproval: item.pendingApproval,
            pendingUserInput: item.pendingUserInput,
            goal: item.goal,
            appServerSessionID: item.appServerSessionID,
            parentThreadID: item.parentThreadID,
            isSubagent: item.isSubagent,
            agentNickname: item.agentNickname,
            agentRole: item.agentRole,
            canAcceptDirectInput: item.canAcceptDirectInput,
            // 别处持有的摘要和只读标记必须一起进工作区投影，否则输入框灰了却没有原因提示。
            claudeOwner: item.claudeOwner,
            writerHeldElsewhere: item.writerHeldElsewhere,
            externalSyncState: item.externalSyncState,
            spawnedFromThreadID: item.spawnedFromThreadID,
            sessionOrigin: item.sessionOrigin,
            cwdMissing: item.cwdMissing,
            context: item.context
        )
        projected.sessionIndexPreviewOrigin = item.sessionIndexPreviewOrigin
        projected.isUnavailableSessionPreview = item.isUnavailableSessionPreview
        // 点读可能先后经历史、重连与 upsert 投影。需在填入展示路径时保留原始来源。
        projected.hasInferredNotificationDirectory = item.hasInferredNotificationDirectory || (
            item.dir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && sessionsByID[item.id]?.hasInferredNotificationDirectory == true
        )
        projected.piModel = item.piModel
        projected.agyModel = item.agyModel
        projected.codexReceipt = item.codexReceipt
        projected.codexPageNotices = item.codexPageNotices
        projected.codexPageReplacedRevisions = item.codexPageReplacedRevisions
        projected.codexPageFirstManual = item.codexPageFirstManual
        projected.copyCodexConnection(from: item)
        projected.desktopTurn = item.desktopTurn
        return projected
    }

    func alignSessionToKnownWorkspace(_ item: AgentSession) -> AgentSession {
        if let existing = sessionsByID[item.id],
           let workspace = workspacesByID[existing.projectID] {
            return session(item, in: workspace)
        }
        if let workspace = workspaceForPath(item.dir) {
            return session(item, in: workspace)
        }
        return item
    }

    func workspaceForSession(_ session: AgentSession) -> AgentWorkspace? {
        workspacesByID[session.projectID] ?? workspaceForPath(session.dir)
    }

    func workspaceForPath(_ rawPath: String, in candidates: [AgentWorkspace]? = nil) -> AgentWorkspace? {
        let path = WorkspacePathIdentity.hostDirectoryPath(rawPath)
        guard !path.isEmpty else {
            return nil
        }
        return (candidates ?? recentWorkspaces)
            .filter { workspace in
                let workspacePath = WorkspacePathIdentity.hostDirectoryPath(workspace.path)
                return remoteHostPath(path, isWithin: workspacePath)
            }
            .max { lhs, rhs in
                remoteHostPathDepth(lhs.path) < remoteHostPathDepth(rhs.path)
            }
    }

    func remoteHostPath(_ path: String, isWithin root: String) -> Bool {
        guard !path.isEmpty, !root.isEmpty else {
            return false
        }
        guard path == root else {
            let separator: Character = root.contains("\\") ? "\\" : "/"
            let prefix = root.last == separator ? root : root + String(separator)
            return path.hasPrefix(prefix)
        }
        return true
    }

    func remoteHostPathDepth(_ path: String) -> Int {
        path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).count
    }

    // 同批内重复行必须接着前一次已合并的状态处理，尤其是前一行刚消费的推送。
    func mergeSessionIntoBatch(
        _ incoming: AgentSession, preservingScan: Bool = false,
        sessions next: inout [AgentSession], indexByID: inout [SessionID: Int]
    ) -> AgentSession {
        if let index = indexByID[incoming.id], next.indices.contains(index) {
            let previous = next[index]
            let row = preservingScan ? preservingScannedContent(previous, refreshing: incoming) : incoming
            let prepared = sessionPreparedForStorage(row, previousCodexRow: previous)
            next[index] = prepared
            return prepared
        }
        let prepared = sessionPreparedForStorage(incoming)
        indexByID[incoming.id] = next.count
        next.append(prepared)
        return prepared
    }

    func mergeSessionPage(
        _ pageSessions: [AgentSession],
        isLivePage: Bool = true,
        completedScope: WorkspaceDirectorySessionScopeKey? = nil
    ) {
        var next = sessions
        var indexByID = sessionIndexByID
        let prepared = pageSessions.map {
            mergeSessionIntoBatch($0, sessions: &next, indexByID: &indexByID)
        }
        ingestSessionContexts(prepared)
        guard isLivePage else {
            if next != sessions { sessions = next }
            return
        }
        let liveIDs = Set(pageSessions.map(\.id))
        if let completedScope {
            let stale = staleCachedPreviewSessionIDs(in: next, scope: completedScope, keepingLiveIDs: liveIDs)
            if !stale.isEmpty { next.removeAll { stale.contains($0.id) } }
        }
        commitLiveSessionIndex(next, liveIDs: liveIDs)
    }

    /// fastIndexed 可能晚于 authoritative 返回，或在翻页边界重复同一 ID。
    /// 已有权威行保留普通字段，只单调吸收线程身份；新 ID 仍按正常路径完整加入。
    func mergeFastIndexedSessionPagePreservingAuthoritativeFields(
        _ pageSessions: [AgentSession],
        workspace: AgentWorkspace,
        runtimeProvider: String
    ) {
        guard shouldProtectAuthoritativeWorkspaceSessionFirstPage(
            workspace: workspace,
            incomingConsistency: .fastIndexed,
            runtimeProvider: runtimeProvider
        ) else {
            mergeSessionPage(pageSessions)
            return
        }
        let qualitySafeSessions = pageSessions.map { incoming in
            guard !cachedPreviewSessionIDs.contains(incoming.id),
                  let existing = sessionsByID[incoming.id] else {
                return incoming
            }
            return preservingScannedContent(existing, refreshing: incoming)
        }
        mergeSessionPage(qualitySafeSessions)
    }

    func sessionPreservingRecencyFloor(_ incoming: AgentSession) -> AgentSession {
        var result = incoming
        // 预览中的旧时间不能覆盖真实记录。终端活动应按 Pi 实际更新时间推进。
        if !cachedPreviewSessionIDs.contains(incoming.id),
           let existingRecency = sessionsByID[incoming.id]?.recencyAt,
           existingRecency > (incoming.recencyAt ?? .distantPast) {
            result.recencyAt = existingRecency
        }
        result.advancePiListActivity()
        return result
    }

    func setSessionListProjection(
        sessionID: SessionID,
        preview rawPreview: String,
        source: SessionListProjection.Source,
        clientMessageID: ClientMessageID?,
        isDispatching: Bool = true
    ) {
        // 所有从 App 发出的消息（新建、直发、引导、队列派发）都经过这里；纯图片消息的预览为空，
        // 所以要在下面的空预览判断之前登记，评分邀请才只统计用户在 App 里发起的回合（#842）。
        // 只入本地队列、尚未派发的消息不登记：下一个完成事件属于正在运行的那一轮，
        // 等队列真正派发时这里会再被调用一次。
        if source == .localUser, isDispatching { appReviewPrompt?.recordTurnSubmitted(sessionID: sessionID) }
        // 异步答复的传输信封只发给 Agent；会话列表与时间线一样只展示答案。
        let displayPreview = CodexAsyncQuestionReply(text: rawPreview)?.displayText ?? rawPreview
        let preview = displayPreview
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !preview.isEmpty else {
            return
        }

        let existingProjection = listProjectionBySessionID[sessionID]
        let existingSession = sessionsByID[sessionID]
        let projection = SessionListProjection(
            preview: preview,
            updatedAt: Date(),
            baseRemoteUpdatedAt: existingProjection.map(\.baseRemoteUpdatedAt) ?? existingSession?.updatedAt,
            basePreview: existingProjection?.basePreview ?? existingSession?.preview,
            source: source,
            clientMessageID: clientMessageID
        )
        listProjectionBySessionID[sessionID] = projection
        updateSession(sessionID) { item in
            item.preview = projection.preview
            item.updatedAt = projection.updatedAt
        }
        if source == .localUser {
            setSessionRecentActivityProjection(sessionID: sessionID, clientMessageID: clientMessageID)
        }
    }

    func clearSessionListProjection(sessionID: SessionID, clientMessageID: ClientMessageID?) {
        guard let projection = listProjectionBySessionID[sessionID] else {
            return
        }
        if let clientMessageID,
           let projectionClientID = projection.clientMessageID,
           projectionClientID != clientMessageID {
            return
        }
        listProjectionBySessionID.removeValue(forKey: sessionID)
        // 回滚只发生在发送失败时；这条消息没有发出，它的登记也要撤销（#842）。
        if projection.source == .localUser { appReviewPrompt?.discardTurnSubmitted(sessionID: sessionID) }
        updateSession(sessionID) { item in
            item.preview = projection.basePreview
            item.updatedAt = projection.baseRemoteUpdatedAt ?? item.updatedAt
        }
    }

    func moveSessionListProjection(from sourceSessionID: SessionID, to targetSessionID: SessionID, clientMessageID: ClientMessageID?) {
        if sourceSessionID != targetSessionID {
            appReviewPrompt?.moveSubmittedSession(from: sourceSessionID, to: targetSessionID)
        }
        guard sourceSessionID != targetSessionID,
              let projection = listProjectionBySessionID[sourceSessionID]
        else {
            return
        }
        if let clientMessageID,
           let projectionClientID = projection.clientMessageID,
           projectionClientID != clientMessageID {
            return
        }
        listProjectionBySessionID.removeValue(forKey: sourceSessionID)
        let existing = sessionsByID[targetSessionID]
        listProjectionBySessionID[targetSessionID] = SessionListProjection(
            preview: projection.preview,
            updatedAt: projection.updatedAt,
            baseRemoteUpdatedAt: existing?.updatedAt,
            basePreview: existing?.preview,
            source: projection.source,
            clientMessageID: projection.clientMessageID
        )
        moveSessionRecentActivityProjection(
            from: sourceSessionID,
            to: targetSessionID,
            clientMessageID: clientMessageID
        )
    }

    func rebuildProjectIndex() {
        var byID: [String: AgentProject] = [:]
        byID.reserveCapacity(projects.count)
        for project in projects {
            byID[project.id] = project
        }
        projectsByID = byID
    }

    func rebuildWorkspaceIndex() {
        var byID: [String: AgentWorkspace] = [:]
        byID.reserveCapacity(recentWorkspaces.count)
        for workspace in recentWorkspaces {
            byID[workspace.id] = workspace
        }
        workspacesByID = byID
        setSidebarProjectsIfChanged(recentWorkspaces.map(\.project))
    }

    func rebuildSessionIndexes(trigger: String = "sessions_did_set") {
        let rebuildToken = WorkspaceSwipeSignpost.beginIndexRebuild(
            sessionCount: sessions.count,
            trigger: trigger
        )
        defer { WorkspaceSwipeSignpost.end(rebuildToken) }
        var byID: [SessionID: AgentSession] = [:]
        var indexByID: [SessionID: Int] = [:]
        byID.reserveCapacity(sessions.count)
        indexByID.reserveCapacity(sessions.count)
        for (index, session) in sessions.enumerated() {
            byID[session.id] = session
            indexByID[session.id] = index
        }
        sessionsByID = byID
        sessionIndexByID = indexByID
        // 冷启动恢复快照、首屏只拉 Codex 等路径里，会话会先于对应 Runtime 的列表回到 Store；
        // 用它补齐路由表，避免只带会话 ID 的请求默认落到 Codex 通道（#784）。
        appStore.runtimeRoutesForActiveHost().rememberMissing(sessions)
        synchronizeHistoryReadStates()
        pruneSessionScopedState(validSessionIDs: Set(byID.keys))

        // 和 Codex/Litter 的 snapshot 思路一致：Store 在数据变更时生成排序/分组投影，
        // SwiftUI 列表渲染时只读取缓存，避免每个项目行反复 filter + sort。
        let listableSessions = sessions.filter(isListableSession)
        let sorted = sortedSessionsForList(listableSessions)
        // Codex 与 Claude 的分页结果可能分批写入；全局和工作区列表都必须重新按同一活动时间排序。
        // recencyAt 已隔离 Agent 后台输出噪声，因此不再因任一运行态冻结整张列表。
        sortedAllSessions = sorted

        var grouped: [String: [AgentSession]] = [:]
        grouped.reserveCapacity(sidebarProjects.count)
        for session in sorted {
            grouped[session.projectID, default: []].append(session)
        }
        sortedSessionsByProjectID = grouped

        // 快照会按各项目当前窗口生成预览和隐藏数量，不再额外遍历一遍默认窗口。
        rebuildProjectSessionListSnapshots()
    }

    func makeProjectSessionListSnapshot(forProjectID projectID: String) -> ProjectSessionListSnapshot {
        let baseSessions = sortedSessionsByProjectID[projectID] ?? []
        if isSessionSearchActive {
            let matchingSessions = sessionsMatchingSearch(sessionsIncludingRemoteSearch(baseSessions, projectID: projectID))
            return ProjectSessionListSnapshot(
                projectID: projectID,
                isExpanded: true,
                isShowingAll: true,
                visibleSessions: matchingSessions,
                allSessionCount: matchingSessions.count,
                hiddenCount: 0,
                canLoadMore: false,
                isLoadingMore: false,
                hasCollapsedPreview: false
            )
        }

        let allSessions = baseSessions
        let visibleLimit = sessionVisibleLimit(forProjectID: projectID)
        let visibleSessions = sessionsIncludingDerivedReadOnlySupplements(
            base: Self.lifecycleVisibleSessions(allSessions, limit: visibleLimit),
            candidates: allSessions
        )
        let isShowingAll = visibleLimit > Self.sessionPreviewLimit

        return ProjectSessionListSnapshot(
            projectID: projectID,
            isExpanded: expandedProjectIDs.contains(projectID),
            isShowingAll: isShowingAll,
            visibleSessions: visibleSessions,
            allSessionCount: allSessions.count,
            hiddenCount: max(0, allSessions.count - visibleSessions.count),
            canLoadMore: canLoadMoreSessions(projectID: projectID),
            isLoadingMore: sessionPageLoadingTokenByProjectID[projectID] != nil,
            hasCollapsedPreview: allSessions.count > Self.sessionPreviewLimit
        )
    }

    /// 项目折叠时仍要完整保留运行态；历史会话只负责填满剩余预览位。
    /// 这样即使排序被冻结、运行任务不在前三条，也不会被“显示更多”折叠掉。
    static func lifecycleVisibleSessions(
        _ sessions: [AgentSession],
        limit: Int
    ) -> [AgentSession] {
        let normalizedLimit = max(0, limit)
        guard sessions.count > normalizedLimit else {
            return sessions
        }
        let active = sessions.filter(\.isRunning)
        guard !active.isEmpty else {
            return Array(sessions.prefix(normalizedLimit))
        }
        let historyLimit = max(0, normalizedLimit - active.count)
        return active + Array(sessions.lazy.filter { !$0.isRunning }.prefix(historyLimit))
    }

    /// 项目预览和根侧栏共用同一个有界补充规则。完整保留原窗口及其顺序，再追加最多
    /// 3 条派生只读历史；项目窗口特意把运行会话放在最前，不能用全量时间排序破坏它。
    /// candidates 已使用稳定 recencyAt 排序，因此补充行不会读取 Agent 持续推进的
    /// updatedAt 让 MIM-57 的列表再次跳动。
    func sessionsIncludingDerivedReadOnlySupplements(
        base: [AgentSession],
        candidates: [AgentSession]
    ) -> [AgentSession] {
        guard !controlledGlobalSessionIDs.isEmpty else { return base }
        let supplements = candidates.lazy
            .filter {
                !$0.isRunning
                    && !$0.isLocalDraft
                    && self.isControlledGlobalDerivedReadOnlySession($0)
            }
            .prefix(Self.derivedReadOnlyHistorySupplementLimit)
        var result = base
        // 最多三个候选，保留“先取前三条，再与窗口去重”的顺序。
        for session in supplements where !result.contains(where: { $0.id == session.id }) {
            result.append(session)
        }
        return result
    }

    func rebuildProjectSessionListSnapshot(forProjectID projectID: String) {
        let snapshot = makeProjectSessionListSnapshot(forProjectID: projectID)
        sessionListSnapshotsByProjectID[projectID] = snapshot
    }

    func rebuildProjectSessionListSnapshots() {
        var projectIDs: Set<String> = []
        projectIDs.reserveCapacity(sidebarProjects.count + sortedSessionsByProjectID.count)
        for project in sidebarProjects {
            projectIDs.insert(project.id)
        }
        projectIDs.formUnion(sortedSessionsByProjectID.keys)
        projectIDs.formUnion(expandedProjectIDs)
        projectIDs.formUnion(showingAllSessionProjectIDs)
        projectIDs.formUnion(sessionHasMoreByProjectID.keys)
        projectIDs.formUnion(sessionPageLoadingTokenByProjectID.keys)

        var snapshots: [String: ProjectSessionListSnapshot] = [:]
        snapshots.reserveCapacity(projectIDs.count)
        for projectID in projectIDs {
            snapshots[projectID] = makeProjectSessionListSnapshot(forProjectID: projectID)
        }
        sessionListSnapshotsByProjectID = snapshots
    }

    var normalizedSessionSearchQuery: String {
        Self.normalizedSearchText(sessionSearchQuery)
    }

    func scheduleRemoteSessionSearch() {
        sessionSearchTask?.cancel()
        sessionSearchTask = nil
        sessionSearchGeneration &+= 1
        let generation = sessionSearchGeneration
        let connectionGeneration = appStore.connectionGeneration
        let searchTerm = sessionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        // 每个关键词只保留自身的远端投影，避免连续搜索让基础会话库永久膨胀；用户点开后
        // selectSession 会通过既有 upsert 路径正式加入 sessions，因此不会破坏选择状态。
        resetRemoteSessionSearchState()

        // 空查询只恢复本地已加载列表，不发请求，也不删除之前搜索补入的会话缓存。
        guard !searchTerm.isEmpty,
              !isNetworkUnavailable,
              connectionTermination == nil
        else {
            return
        }

        isSearchingRemoteSessionResults = true
        sessionSearchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                // 旧查询的 defer 不能清掉新查询从防抖阶段开始展示的 loading。
                if self.sessionSearchGeneration == generation {
                    self.sessionSearchTask = nil
                    self.isSearchingRemoteSessionResults = false
                }
            }
            do {
                if self.sessionSearchDebounceNanoseconds > 0 {
                    try await self.sessionSearchSleep(self.sessionSearchDebounceNanoseconds)
                }
            } catch {
                return
            }
            guard !Task.isCancelled,
                  self.sessionSearchGeneration == generation,
                  self.appStore.connectionGeneration == connectionGeneration,
                  !self.isNetworkUnavailable,
                  self.connectionTermination == nil
            else {
                return
            }

            do {
                let client = try self.clientFactory()
                let read = self.beginWorkspaceTrackingRead()
                let page = try await client.searchSessions(query: searchTerm, cursor: nil, limit: 50)
                // 部分 transport 在取消后仍可能交付已完成响应；generation 是最终防线，禁止旧查询污染新结果。
                guard !Task.isCancelled,
                      self.sessionSearchGeneration == generation,
                      self.appStore.connectionGeneration == connectionGeneration,
                      self.sessionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == searchTerm,
                      !self.isNetworkUnavailable,
                      self.connectionTermination == nil
                else {
                    return
                }
                self.applyRemoteSessionSearchPage(page, replacing: true, requestedCursor: nil, read: read)
            } catch {
                // 搜索属于列表增强：旧服务 method unavailable、弱网或临时鉴权失败都只回退本地过滤，
                // 不能把普通搜索失败升级成全局连接/鉴权终态。
            }
        }
    }

    func resetRemoteSessionSearchState() {
        sessionSearchLoadMoreTask?.cancel()
        sessionSearchLoadMoreTask = nil
        sessionSearchLoadingCursor = nil
        remoteSessionSearchSnippetByID = [:]
        previewRecoverySearchReads.removeAll()
        remoteSessionSearchResults = []
        remoteSessionSearchNotice = nil
        sessionSearchNextCursor = nil
        sessionSearchHasMore = false
        isSearchingRemoteSessionResults = false
        isLoadingMoreSessionSearchResults = false
    }

    func cancelRemoteSessionSearchRequestsPreservingResults() {
        sessionSearchTask?.cancel()
        sessionSearchTask = nil
        sessionSearchLoadMoreTask?.cancel()
        sessionSearchLoadMoreTask = nil
        sessionSearchGeneration &+= 1
        sessionSearchLoadingCursor = nil
        isSearchingRemoteSessionResults = false
        isLoadingMoreSessionSearchResults = false
    }

    // 全局发现与搜索要等收到结果才能将每一行关联到工作区。
    func beginWorkspaceTrackingRead() -> SessionListRead {
        let read = SessionListRead(key: WorkspaceSessionFirstPageKey(
            hostScope: appStore.activeHostScope, workspaceID: "", workspacePath: "", runtimeProvider: ""
        ), tracksReturnedWorkspace: true, originalWorkspaces: recentWorkspaces)
        pendingSessionListReads.add(read)
        return read
    }

    // 远端搜索命中不直接修改会话索引。只有用户点开当前搜索的真实同目录行时才恢复。
    func canRecoverSearchedPreview(_ item: AgentSession) -> Bool {
        guard let read = previewRecoverySearchReads[item.id],
              read.key.hostScope == appStore.activeHostScope, read.canSeed(item.id),
              read.invalidatedWorkspaces?.contains(item.projectID) != true,
              connectionTermination == nil, !appStore.requiresRePairing,
              !archivedSessionIDs.contains(item.id), !unavailableWorkspaceIDs.contains(item.projectID),
              !deferredGlobalRevocations(for: read.key.hostScope).contains(item.id),
              let workspace = workspacesByID[item.projectID],
              matchesSessionIndexDirectory(item.dir, workspace.path),
              isSessionSearchActive, remoteSessionSearchResults.contains(item) else { return false }
        return true
    }

    func recoverSearchedPreview(_ item: AgentSession) -> AgentSession? {
        guard canRecoverSearchedPreview(item) else { return nil }
        mergeSessionPage([item])
        return sessionsByID[item.id]
    }

    func removeSearchResults(inWorkspace projectID: String) {
        let removedIDs = Set(remoteSessionSearchResults.lazy.filter { $0.projectID == projectID }.map(\.id))
        guard !removedIDs.isEmpty else { return }
        for id in removedIDs {
            previewRecoverySearchReads.removeValue(forKey: id)
            remoteSessionSearchSnippetByID.removeValue(forKey: id)
        }
        remoteSessionSearchResults.removeAll { removedIDs.contains($0.id) }
    }

    func applyRemoteSessionSearchPage(
        _ page: ThreadSearchPage,
        replacing: Bool,
        requestedCursor: String?,
        read: SessionListRead? = nil
    ) {
        if replacing { previewRecoverySearchReads.removeAll() }
        if replacing || !page.unavailableRuntimeProviders.isEmpty {
            let providers = page.unavailableRuntimeProviders.map {
                $0 == "deepseek" ? "DeepSeek" : $0.capitalized
            }
            remoteSessionSearchNotice = providers.isEmpty ? nil
                : L10n.format("ui.search_runtime_unavailable", providers.joined(separator: ", "))
        }
        var sessionsByID: [SessionID: AgentSession] = [:]
        var snippetsByID: [SessionID: String] = replacing ? [:] : remoteSessionSearchSnippetByID
        if !replacing {
            for session in remoteSessionSearchResults {
                sessionsByID[session.id] = session
            }
        }

        for result in page.results {
            let alignedSession = alignSessionToKnownWorkspace(result.session)
            let id = alignedSession.id
            if let read, !canApplyDiscoveredSession(result.session, from: read)
                || read.invalidatedWorkspaces?.contains(alignedSession.projectID) == true { continue }
            if invalidatedSessionPreviewIDs.contains(id) {
                previewRecoverySearchReads.removeValue(forKey: id)
                guard let read, read.key.hostScope == appStore.activeHostScope,
                      !unavailableWorkspaceIDs.contains(alignedSession.projectID),
                      let workspace = workspacesByID[alignedSession.projectID],
                      result.session.cwdMissing != true,
                      matchesSessionIndexDirectory(result.session.dir, workspace.path) else { continue }
                previewRecoverySearchReads[id] = read
            }
            sessionsByID[id] = alignedSession
            let snippet = result.snippet.trimmingCharacters(in: .whitespacesAndNewlines)
            if snippet.isEmpty {
                snippetsByID.removeValue(forKey: alignedSession.id)
            } else {
                // 后续页若重复返回同一 thread，以新 snippet 为准；canonical sessions 始终不参与写入。
                snippetsByID[alignedSession.id] = snippet
            }
        }

        remoteSessionSearchSnippetByID = snippetsByID
        remoteSessionSearchResults = Self.sortedSessions(Array(sessionsByID.values))

        let nextCursor = page.nextCursor.flatMap { cursor in
            cursor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : cursor
        }
        let canContinue = nextCursor != nil && nextCursor != requestedCursor
        sessionSearchNextCursor = canContinue ? nextCursor : nil
        sessionSearchHasMore = canContinue
    }

    func sessionsIncludingRemoteSearch(
        _ base: [AgentSession],
        projectID: String? = nil
    ) -> [AgentSession] {
        guard isSessionSearchActive, !remoteSessionSearchResults.isEmpty else {
            return base
        }
        let remote = remoteSessionSearchResults.filter { session in
            // 远端搜索结果不会经过 canonical sessions 的列表索引；必须在合并投影时
            // 再走一次统一谓词，避免 child Thread 通过搜索重新出现在顶层列表。
            isListableSession(session)
                && (projectID == nil || session.projectID == projectID)
        }
        guard !remote.isEmpty else {
            return base
        }
        // 同一 ID 保留基础会话的权威状态/preview；snippet 单独展示，不能因一次搜索覆盖 canonical session。
        var combined = base
        let baseIDs = Set(base.map(\.id))
        combined.append(contentsOf: remote.filter { !baseIDs.contains($0.id) })
        return Self.sortedSessions(combined)
    }

    func sessionsMatchingSearch(_ items: [AgentSession]) -> [AgentSession] {
        let query = normalizedSessionSearchQuery
        guard !query.isEmpty else {
            return items
        }
        // 搜索只作用于已加载会话投影，不改原始 sessions；这样清空搜索后能恢复分页、冻结顺序和选择状态。
        let remoteResultIDs = Set(remoteSessionSearchResults.map(\.id))
        // Codex 可能按 token/FTS 命中，snippet 不保证包含完整连续查询；远端结果应视为已经命中，
        // 这里只对普通本地会话继续做 literal contains 过滤。
        return items.filter { remoteResultIDs.contains($0.id) || sessionMatchesSearch($0, query: query) }
    }

    func sessionMatchesSearch(_ session: AgentSession, query: String) -> Bool {
        [
            session.title,
            session.preview,
            session.project,
            session.dir,
            SessionListPresentation.rowStatus(for: session, isCachedPreview: isCachedPreviewSession(session.id)).title,
            session.id,
            session.resumeID
        ].contains { value in
            Self.normalizedSearchText(value ?? "").contains(query)
        }
    }

    func isListableSession(_ session: AgentSession) -> Bool {
        // canonical sessions 仍保留 child，供父子导航、历史和实时观察使用；
        // 只有顶层 presentation 排除 child，避免同一父会话的派生 Thread 被平铺成重复会话。
        !session.isSubagentThread
            && !session.isUnavailableSessionPreview
            && (!archivedSessionIDs.contains(session.id) || session.id == selectedSessionID || session.isRunning)
    }

    /// 只用于根侧栏的有界展示优先级，不参与授权、父子关系或输入权限判断。
    /// `<codex_delegation>` 是 Codex Desktop 独立派生 Thread 的兼容提示；必须同时满足
    /// agentd 受控全局授权、Codex runtime 与协议只读，不能单凭用户可伪造的 preview 提权。
    func isControlledGlobalDerivedReadOnlySession(_ session: AgentSession) -> Bool {
        guard !session.isSubagentThread,
              controlledGlobalSessionIDs.contains(session.id),
              Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == "codex",
              !session.allowsDirectInput else {
            return false
        }

        let preview = session.preview?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return preview.hasPrefix("<codex_delegation>")
    }

    func projectMatchesSearch(_ project: AgentProject) -> Bool {
        let query = normalizedSessionSearchQuery
        guard !query.isEmpty else {
            return true
        }
        return [
            project.name,
            project.path,
            project.id
        ].contains { value in
            Self.normalizedSearchText(value).contains(query)
        }
    }

    static func normalizedSearchText(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    func trimListContexts(keeping current: Set<SessionID>) {
        // Build a lookup only when enough rows actually left the loaded list.
        lazy var searchIDs = Set(remoteSessionSearchResults.map(\.id))
        contextStore.trimListSummaries(keeping: current) { id in
            searchIDs.contains(id) || retainsContextOutsideList(id)
        }
    }

    func retainsHistoryScope(_ key: ScopedSessionID, includingTranscript: Bool) -> Bool {
        guard key.profileID == appStore.activeHostScope.profileID else { return false }
        let id = key.sessionID
        // The evicted transcript is still in the published dictionary during the callback.
        if let session = sessionsByID[id], SessionContextStore.requiresLiveState(session) { return true }
        return retainsContextOutsideList(id, includingTranscript: includingTranscript)
            || remoteSessionSearchResults.contains { $0.id == id }
    }

    private func retainsContextOutsideList(_ id: SessionID, includingTranscript: Bool = true) -> Bool {
        if id == selectedSessionID || id == connectedSessionID || id == relatedSessionSocketID
            || pinnedSessionIDs.contains(id) || id == selectedCarStatusSession?.sessionID { return true }
        if queuedRunningTurnsBySessionID[id] != nil || pendingPermissionTurnBoundariesBySessionID[id] != nil
            || queuedSessionSockets[id] != nil || pendingGuidanceBySessionID[id] != nil
            || pendingApprovalDecisionIDsBySessionID[id] != nil || pendingUserInputRequestsBySessionID[id] != nil
            || pendingUserInputResponseIDsBySessionID[id] != nil { return true }
        return missingRunningSessionStateByID[id] != nil || missingRunningSessionReconciliationTasksByID[id] != nil
            || (includingTranscript && (conversationStore.hasLoadedHistory(sessionID: id)
                || !conversationStore.messages(for: id).isEmpty))
    }

    func pruneSessionScopedState(validSessionIDs: Set<SessionID>) {
        pruneCachedPreviewSessionIDs(validSessionIDs: validSessionIDs)
        codexSessionSync.prune(validSessionIDs)
        trimListContexts(keeping: validSessionIDs)
        // 会话分页只保留当前已知列表和被选中保留的 session；旧 session 的 cursor/token/activity
        // 继续留在字典里没有业务价值，长时间浏览大量历史时还会慢慢堆内存。
        historyPreviousCursorBySessionID = historyPreviousCursorBySessionID.filter { validSessionIDs.contains($0.key) }
        historyHasMoreBeforeBySessionID = historyHasMoreBeforeBySessionID.filter { validSessionIDs.contains($0.key) }
        historySeenPreviousCursorsBySessionID = historySeenPreviousCursorsBySessionID.filter { validSessionIDs.contains($0.key) }
        historySessionsWithAdditionalPages.formIntersection(validSessionIDs)
        economyHistorySessions.formIntersection(validSessionIDs)
        historyGapBoundaries = historyGapBoundaries.filter { validSessionIDs.contains($0.key) }
        historyFirstPageMarkers = historyFirstPageMarkers.filter { validSessionIDs.contains($0.key) }
        earlierHistoryFailures.formIntersection(validSessionIDs)
        historyItemFailures = historyItemFailures.filter { validSessionIDs.contains($0.key) }
        historySnapshotSeqBySessionID = historySnapshotSeqBySessionID.filter { validSessionIDs.contains($0.key) }
        historyReplayBoundaryBySessionID = historyReplayBoundaryBySessionID.filter { validSessionIDs.contains($0.key) }
        historyPageRequestTokenBySessionID = historyPageRequestTokenBySessionID.filter { validSessionIDs.contains($0.key) }
        if !visibleHistoryLoadingSessionIDs.isSubset(of: validSessionIDs) {
            visibleHistoryLoadingSessionIDs.formIntersection(validSessionIDs)
        }
        let staleHistoryLoadJobIDs = historyLoadJobsBySessionID.keys.filter { !validSessionIDs.contains($0) }
        for sessionID in staleHistoryLoadJobIDs {
            historyLoadJobsBySessionID[sessionID]?.task.cancel()
            historyLoadJobsBySessionID.removeValue(forKey: sessionID)
        }
        historyLoadJobTokenBySessionID = historyLoadJobTokenBySessionID.filter { validSessionIDs.contains($0.key) }
        historyLoadedSignatureBySessionID = historyLoadedSignatureBySessionID.filter { validSessionIDs.contains($0.key) }
        historyReadEvidenceBySessionID = historyReadEvidenceBySessionID.filter { validSessionIDs.contains($0.key) }
        historyLoadedQualityBySessionID = historyLoadedQualityBySessionID.filter { validSessionIDs.contains($0.key) }
        let staleItemEnrichmentIDs = historyItemEnrichmentBySessionID.keys.filter { !validSessionIDs.contains($0) }
        for sessionID in staleItemEnrichmentIDs {
            cancelHistoryItemEnrichment(sessionID: sessionID)
        }
        deferredFullHistorySessionIDs.formIntersection(validSessionIDs)
        let staleHistoryFirstPageKeys = historyFirstPageInFlightByKey.keys.filter { !validSessionIDs.contains($0.sessionID) }
        for key in staleHistoryFirstPageKeys {
            historyFirstPageInFlightByKey[key]?.task.cancel()
            historyFirstPageInFlightByKey.removeValue(forKey: key)
        }
        historyFirstPageCacheByKey = historyFirstPageCacheByKey.filter { validSessionIDs.contains($0.key.sessionID) }
        if historySavingsNoticesBySessionID.keys.contains(where: { !validSessionIDs.contains($0) }) {
            historySavingsNoticesBySessionID = historySavingsNoticesBySessionID.filter { validSessionIDs.contains($0.key) }
        }
        listProjectionBySessionID = listProjectionBySessionID.filter { validSessionIDs.contains($0.key) }
        piIndexObservedAtBySessionID = piIndexObservedAtBySessionID.filter { validSessionIDs.contains($0.key) }
        recentActivityProjectionBySessionID = recentActivityProjectionBySessionID.filter { validSessionIDs.contains($0.key) }
        initialHistoryLoadingSessionIDs.formIntersection(validSessionIDs)
        missingRunningSessionStateByID = missingRunningSessionStateByID.filter { sessionID, _ in
            validSessionIDs.contains(sessionID) || missingRunningSessionReconciliationTasksByID[sessionID] != nil
        }
        let staleTurnCompletionReconciliationIDs = turnCompletionReconciliationJobsBySessionID.keys.filter {
            !validSessionIDs.contains($0)
        }
        for sessionID in staleTurnCompletionReconciliationIDs {
            cancelTurnCompletionReconciliation(sessionID: sessionID)
        }
        for sessionID in missingAssistantReplyBackfillJobsBySessionID.keys where !validSessionIDs.contains(sessionID) {
            cancelMissingAssistantReplyBackfill(sessionID: sessionID)
        }

        let loadingEarlierSessionIDs = loadingEarlierHistorySessionIDs.intersection(validSessionIDs)
        if loadingEarlierSessionIDs != loadingEarlierHistorySessionIDs {
            loadingEarlierHistorySessionIDs = loadingEarlierSessionIDs
        }

        let staleActivitySessionIDs = Set(foregroundActivityBySessionID.keys).subtracting(validSessionIDs)
        for sessionID in staleActivitySessionIDs {
            foregroundActivityClearTasks[sessionID]?.cancel()
            foregroundActivityClearTasks.removeValue(forKey: sessionID)
        }
        lastSeenEventSeqBySessionID = lastSeenEventSeqBySessionID.filter { validSessionIDs.contains($0.key) }
        let foregroundActivities = foregroundActivityBySessionID.filter { validSessionIDs.contains($0.key) }
        if foregroundActivities != foregroundActivityBySessionID {
            foregroundActivityBySessionID = foregroundActivities
        }
        let runtimeActivities = runtimeActivityBySessionID.filter { validSessionIDs.contains($0.key) }
        if runtimeActivities != runtimeActivityBySessionID {
            runtimeActivityBySessionID = runtimeActivities
        }
        pruneContextWindowState(validSessionIDs: validSessionIDs)
    }

    static func sortedSessions(_ items: [AgentSession]) -> [AgentSession] {
        SessionIndexStore.sortedSessions(items)
    }

    func sortedSessionsForList(_ items: [AgentSession]) -> [AgentSession] {
        let sorted = Self.sortedSessions(items)
        guard !pinnedSessionIDs.isEmpty else { return sorted }
        var pinned: [AgentSession] = []
        var unpinned: [AgentSession] = []
        pinned.reserveCapacity(min(sorted.count, pinnedSessionIDs.count))
        unpinned.reserveCapacity(sorted.count)
        for item in sorted {
            if pinnedSessionIDs.contains(item.id) {
                pinned.append(item)
            } else {
                unpinned.append(item)
            }
        }
        return pinned + unpinned
    }

    static func projectIDs(_ items: [AgentProject]) -> Set<String> {
        var ids: Set<String> = []
        ids.reserveCapacity(items.count)
        for item in items {
            ids.insert(item.id)
        }
        return ids
    }
}

extension SessionStore {
    /// 全局发现可能在请求期间或横滑缓交期间遇到工作区撤销。只过滤过时行，
    /// 不丢掉同页其它工作区，也不把本轮结果留作下次发现的授权依据。
    func canApplyDiscoveredSession(_ item: AgentSession, from read: SessionListRead) -> Bool {
        guard read.canSeed(item.id) else { return false }
        guard let invalid = read.invalidatedWorkspaces, !invalid.isEmpty else { return true }
        if invalid.contains(item.projectID) { return false }
        // 忘记子工作树后，同一个路径在新目录表里可能只匹配根项目。
        if let original = workspaceForPath(item.dir, in: read.originalWorkspaces),
           invalid.contains(original.id) || invalid.contains(retainedWorkspaceID(for: original.id)) { return false }
        if let current = sessionsByID[item.id], invalid.contains(current.projectID) { return false }
        if let workspace = workspaceForPath(item.dir), invalid.contains(workspace.id) { return false }
        return true
    }
}
