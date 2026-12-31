import Foundation

struct HistoryLoadSignature: Equatable {
    let updatedAt: Date?
    let revision: ModelRevision?
    let lastSeq: EventSequence?
    private let localCodexRecencyAt: Date?

    init(session: AgentSession) {
        // 本机完成水位优先比较 recencyAt。即使 updatedAt 同秒，旧首屏也不能替新一轮确认已读。
        localCodexRecencyAt = session.codexStateConnection != nil && session.codexReceipt == nil
            ? session.recencyAt : nil
        self.updatedAt = session.updatedAt
        self.revision = session.revision
        self.lastSeq = session.lastSeq
    }
}

/// 旧主机或超长回合会从实时读取回退到普通历史。只有发起请求时的连接和
/// 会话选择仍有效，才可以用这次拒绝终止当前连接。
struct AgyHistoryReadOwner {
    private let connection: ConnectionProbeScope
    private let selection: SessionSelectionLease

    @MainActor
    init?(_ store: SessionStore, session: AgentSession?) {
        guard let session, session.runtimeProvider == "agy", store.selectedSessionID == session.id else { return nil }
        connection = ConnectionProbeScope(store.appStore)
        selection = store.currentSelectionLease()
    }

    @MainActor
    func handleRefusal(_ error: Error, in store: SessionStore) -> Bool {
        guard !Task.isCancelled, connection.canVerify(store.appStore),
              store.isSelectionLeaseCurrent(selection), store.connectionTermination == nil,
              !store.isAppInBackground, !store.isNetworkUnavailable else { return false }
        return store.terminateConnectionIfCredentialsInvalid(error)
    }
}

// 加载会话历史，处理预算、进度、同步与翻页。
extension SessionStore {
    func piBranchChanged(sessionID: SessionID) {
        guard let session = sessionsByID[sessionID],
              RuntimeFeatureSupport.isPi(session.runtimeProvider ?? session.source) else { return }
        if let job = historyLoadJobsBySessionID[sessionID] {
            cancelHistoryLoadJob(job, sessionID: sessionID)
        }
        _ = beginHistoryLoadJob(sessionID: sessionID)
        _ = beginHistoryPageRequest(sessionID: sessionID)
        resetPiBranchHistory(sessionID: sessionID)
        let host = appStore.activeHostScope
        Task { [weak self] in
            guard let self, self.appStore.activeHostScope == host, self.selectedSessionID == sessionID else { return }
            await self.loadHistory(for: session, force: true, reason: .authoritativeReopen)
        }
    }

    private func resetPiBranchHistory(sessionID: SessionID) {
        let profile = appStore.activeHostScope.profileID
        for key in historyFirstPageInFlightByKey.keys where key.profileID == profile && key.sessionID == sessionID {
            historyFirstPageInFlightByKey.removeValue(forKey: key)?.task.cancel()
        }
        historyFirstPageCacheByKey = historyFirstPageCacheByKey.filter {
            $0.key.profileID != profile || $0.key.sessionID != sessionID
        }
        historyLoadedSignatureBySessionID.removeValue(forKey: sessionID)
        freshEmptyHistorySignatureBySessionID.removeValue(forKey: sessionID)
        historyLoadedQualityBySessionID.removeValue(forKey: sessionID)
        historyReplayBoundaryBySessionID.removeValue(forKey: sessionID)
        historyFirstPageMarkers.removeValue(forKey: sessionID)
        historySessionsWithAdditionalPages.remove(sessionID)
        earlierHistoryFailures.remove(sessionID)
        closeHistoryPagination(sessionID: sessionID)
        cancelHistoryItemEnrichment(sessionID: sessionID)
        conversationStore.reset(sessionID: sessionID, keepingPendingInput: true)
    }

    func markEmptyHistoryLoaded(for session: AgentSession) {
        conversationStore.replaceHistorySnapshot([], sessionID: session.id)
        historyLoadedSignatureBySessionID[session.id] = HistoryLoadSignature(session: session)
        historyReadEvidenceBySessionID[session.id] = nil
        historyLoadedQualityBySessionID[session.id] = .full
        freshEmptyHistorySignatureBySessionID[session.id] = HistoryLoadSignature(session: session)
        historySavingsNoticesBySessionID.removeValue(forKey: session.id)
    }

    @discardableResult
    func loadHistoryIfNeeded(for session: AgentSession) async -> Bool {
        // 本地草稿没有服务端 thread，更没有 rollout；所有历史读取都必须短路。
        if session.isLocalDraft {
            return true
        }
        if canReuseFreshEmptyHistory(for: session) {
            return true
        }
        guard !canReuseLoadedHistory(for: session, loadMode: .full) else {
            resumeHistoryItemEnrichmentIfNeeded(sessionID: session.id)
            return true
        }
        return await loadHistory(for: session)
    }

    func canReuseFreshEmptyHistory(for session: AgentSession) -> Bool {
        guard let baseline = freshEmptyHistorySignatureBySessionID[session.id] else {
            return false
        }
        // thread/start 与 thread/list 的 updatedAt 来源并不稳定，不能用它判断首个 turn 是否存在。
        // 本地首发会主动清除此标记；远端状态若已出现 turn/seq/revision，也立即恢复正常历史补拉。
        let isStillFresh = baseline.revision == session.revision
            && baseline.lastSeq == session.lastSeq
            && session.activeTurnID == nil
        if !isStillFresh {
            freshEmptyHistorySignatureBySessionID.removeValue(forKey: session.id)
        }
        return isStillFresh
    }

    // quiet 模式用于切回已加载会话时的后台补拉：默认界面继续展示缓存，不出进度条，
    // 失败也不打扰用户（下一次轮询/手动刷新仍会兜底）。选中会话可用 showsProgress
    // 只打开轻量进度反馈，不改变 quiet 的失败和 notice 语义。
    @discardableResult
    func loadHistory(
        for session: AgentSession,
        quiet: Bool = false,
        showsProgress: Bool? = nil,
        loadMode: HistoryMessagesPage.LoadMode = .full,
        force: Bool = false,
        reason: HistoryLoadReason = .automatic,
        successStatusMessage: String? = nil,
        allowPolicyRetry: Bool = true,
        policyRetryAttempt: Int = 0,
        recoveryGeneration: UInt64? = nil,
        fullTurnPageLimit: Int? = nil,
        noticeMessageOverride: String? = nil
    ) async -> Bool {
        if session.isLocalDraft {
            return true
        }
        let hostScope = appStore.activeHostScope
        // quiet 只控制失败、状态和 savings notice 是否打扰用户；选中的已缓存会话仍可
        // 显示轻量历史补拉进度，避免消息区只有本地 user 气泡而看不出 assistant 仍在补齐。
        let shouldShowProgress = showsProgress ?? !quiet
        // 普通自动/权威打开只需要 progress；savings 横幅应只在用户明确选择
        // full/summary，或策略层已经确认需要降级/重试时出现。否则每次短暂的
        // 首屏请求都会先暴露“正在加载完整历史”的决策卡片，再在成功时立即消失。
        let shouldShowSavingsNotice = !quiet
            && (noticeMessageOverride != nil || reason == .summaryChoice || reason == .manualFull)
        if !force, canReuseLoadedHistory(for: session, loadMode: loadMode) {
            resumeHistoryItemEnrichmentIfNeeded(sessionID: session.id)
            return true
        }

        if let existing = historyLoadJobsBySessionID[session.id] {
            let belongsToOlderRecovery = recoveryGeneration.map {
                existing.recoveryGeneration != $0
            } ?? false
            if belongsToOlderRecovery {
                // 先比较恢复代次，再比较 full/economy。旧代 full 降级出的 economy
                // job 也不能让新代 full 恢复直接返回成功。
                cancelHistoryLoadJob(existing, sessionID: session.id)
            } else if existing.loadMode == loadMode {
                if reason == .writerRetry || reason == .missingAssistantReply {
                    // writer 重试和完成后补读都要求越过对应事件边界的新快照；
                    // 旧请求即使也是 bypass，也可能尚未包含刚完成的正文。
                    cancelHistoryLoadJob(existing, sessionID: session.id)
                } else if force,
                   existing.cachePolicy != .bypass,
                   recoveryGeneration != nil || reason == .authoritativeReopen {
                    // 只有回前台/网络恢复需要读取“此刻”的权威历史：加入一个更早启动的
                    // reuseRecent job 可能拿到自主 turn 完成前的快照，因此直接换代。显式重新
                    // 打开仍在等待的终态会话也遵守同一规则，不能复用离开前的局部快照。
                    // 用户手动刷新没有恢复代次，应复用并提升已有 quiet job；否则会制造
                    // 重复请求，且旧 waiter 可能吞掉本该呈现给用户的失败反馈。
                    cancelHistoryLoadJob(existing, sessionID: session.id)
                } else {
                    // 已有同模式加载时直接等待同一个 job，避免切换/刷新制造重复大包请求。
                    // 前台刷新加入 quiet job 后必须提升共享 job 的反馈级别；否则 quiet waiter
                    // 若先恢复，会先移除 job 并吞掉失败提示，手动刷新只能静默返回 false。
                    if shouldShowProgress {
                        promoteHistoryLoadJobForVisibleProgress(existing, sessionID: session.id)
                    }
                    if !quiet {
                        promoteHistoryLoadJobForForegroundReporting(
                            existing,
                            sessionID: session.id,
                            successStatusMessage: successStatusMessage,
                            showSavingsNotice: shouldShowSavingsNotice
                        )
                    }
                    if shouldShowProgress {
                        showHistoryLoading(sessionID: session.id)
                    }
                    let didLoad = await awaitHistoryLoadJob(
                        existing,
                        session: session,
                        quiet: quiet,
                        successStatusMessage: successStatusMessage
                    )
                    if shouldShowProgress, appStore.activeHostScope == hostScope {
                        hideHistoryLoading(
                            sessionID: session.id,
                            ifCurrentHistoryLoadJobToken: existing.token
                        )
                    }
                    return didLoad
                }
            } else {
                switch reason {
                case .authoritativeReopen, .summaryChoice, .manualFull, .writerRetry, .missingAssistantReply:
                    cancelHistoryLoadJob(existing, sessionID: session.id)
                case .automatic:
                    return true
                }
            }
        }

        let signature = HistoryLoadSignature(session: session)
        let jobToken = beginHistoryLoadJob(sessionID: session.id)
        // 自适应缩页时 full 直接按目标 turn 数请求（runtime 对 ≤ ladder 顶端的 limit 视为精确 turn 数）。
        let limit: Int
        if loadMode == .full, let fullTurnPageLimit {
            limit = fullTurnPageLimit
        } else {
            limit = loadMode == .full ? fullHistoryPageLimit : economyHistoryPageLimit
        }
        let hasNewerSessionSnapshot = historyLoadedSignatureBySessionID[session.id].map { $0 != signature } == true
        let cachePolicy: HistoryFirstPageCachePolicy = force || hasNewerSessionSnapshot ? .bypass : .reuseRecent
        let task = Task { [self] in
            guard appStore.activeHostScope == hostScope else { throw CancellationError() }
            return try await historyFirstPage(
                sessionID: session.id,
                limit: limit,
                loadMode: loadMode,
                cachePolicy: cachePolicy,
                // 活跃轮在首屏之后才订阅实时事件。该场景和专用的恢复/补读任务有自己的回放或退避，
                // 不能因为历史的额外等待而推迟订阅。
                retryTransport: !session.isRunning && recoveryGeneration == nil
                    && reason != .missingAssistantReply && reason != .writerRetry
            )
        }
        let job = HistoryLoadJob(
            token: jobToken,
            sessionSignature: signature,
            loadMode: loadMode,
            cachePolicy: cachePolicy,
            recoveryGeneration: recoveryGeneration,
            allowPolicyRetry: allowPolicyRetry,
            policyRetryAttempt: policyRetryAttempt,
            fullTurnPageLimit: loadMode == .full ? fullTurnPageLimit : nil,
            task: task,
            showsProgress: shouldShowProgress,
            requiresForegroundReporting: !quiet,
            foregroundSuccessStatusMessage: quiet ? nil : successStatusMessage,
            foregroundSelectionLease: quiet ? nil : currentSelectionLease(),
            agyHistoryOwner: AgyHistoryReadOwner(self, session: session)
        )
        historyLoadJobsBySessionID[session.id] = job
        if shouldShowSavingsNotice {
            setHistoryLoadNotice(
                sessionID: session.id,
                kind: loadMode == .full ? .loadingFull : .loadingSummary,
                // 自适应缩页/降级重试会先给出带量级的提示；没有 override 时保持既有默认文案，
                // 避免这里的重设把 failHistoryLoadJob 刚写入的结构化原因覆盖成泛化文案。
                message: noticeMessageOverride ?? (loadMode == .economy ? deferredFullHistoryNotice(sessionID: session.id) : nil)
            )
        }

        if shouldShowProgress {
            showHistoryLoading(sessionID: session.id)
        }
        defer {
            if shouldShowProgress, appStore.activeHostScope == hostScope {
                hideHistoryLoading(
                    sessionID: session.id,
                    ifCurrentHistoryLoadJobToken: jobToken
                )
            }
        }

        return await awaitHistoryLoadJob(job, session: session, quiet: quiet, successStatusMessage: successStatusMessage)
    }

    func promoteHistoryLoadJobForForegroundReporting(
        _ job: HistoryLoadJob,
        sessionID: SessionID,
        successStatusMessage: String?,
        showSavingsNotice: Bool
    ) {
        guard var current = historyLoadJobsBySessionID[sessionID], current.token == job.token else {
            return
        }
        current.requiresForegroundReporting = true
        current.foregroundSelectionLease = currentSelectionLease()
        if let successStatusMessage {
            current.foregroundSuccessStatusMessage = successStatusMessage
        }
        historyLoadJobsBySessionID[sessionID] = current
        if showSavingsNotice {
            setHistoryLoadNotice(
                sessionID: sessionID,
                kind: current.loadMode == .full ? .loadingFull : .loadingSummary,
                message: current.loadMode == .economy ? deferredFullHistoryNotice(sessionID: sessionID) : nil
            )
        }
    }

    func promoteHistoryLoadJobForVisibleProgress(_ job: HistoryLoadJob, sessionID: SessionID) {
        guard var current = historyLoadJobsBySessionID[sessionID], current.token == job.token else {
            return
        }
        // quiet 后台 job 被当前会话的可见 waiter 加入后，后续缩页/summary 替代任务
        // 也必须继承这项能力，不能只靠外层 defer 清理旧 token 的进度。
        current.showsProgress = true
        historyLoadJobsBySessionID[sessionID] = current
    }

    func scheduleQuietHistoryRefresh(for session: AgentSession, showsProgress: Bool = false) {
        Task { [weak self] in
            guard let self, self.selectedSessionID == session.id else {
                return
            }
            await self.loadHistory(for: session, quiet: true, showsProgress: showsProgress)
        }
    }

    func canReuseLoadedHistory(for session: AgentSession, loadMode: HistoryMessagesPage.LoadMode) -> Bool {
        guard conversationStore.hasLoadedHistory(sessionID: session.id),
              let loadedSignature = historyLoadedSignatureBySessionID[session.id],
              loadedSignature == HistoryLoadSignature(session: session),
              let loadedQuality = historyLoadedQualityBySessionID[session.id]
        else {
            return false
        }
        // 正在逐页补齐的首屏已经启动同一份 full 请求，不能因尚未完成而重复拉取 Turn 页。
        return loadMode == .economy || loadedQuality != .summary
    }

    func hasLoadedFullHistorySnapshot(sessionID: SessionID) -> Bool {
        conversationStore.hasLoadedHistory(sessionID: sessionID)
            && historyLoadedQualityBySessionID[sessionID] == .full
    }

    /// 重连预检只需要判断“刚刚是否已经拿到过同会话的完整首屏”。这里故意忽略
    /// thread/read 刷新的 metadata signature：resume 后的短暂断流会更新 session 元数据，
    /// 但在 4 秒缓存窗内立刻绕过缓存重拉同一大页只会放大弱网开销。超过短窗后仍按
    /// 正常恢复链路补拉，真正断线期间的消息也会由事件回放与后续历史对账兜底。
    func hasRecentFullHistoryFirstPage(sessionID: SessionID, now: Date = Date()) -> Bool {
        guard hasLoadedFullHistorySnapshot(sessionID: sessionID) else { return false }
        return historyFirstPageCacheByKey.contains { key, entry in
            key.profileID == appStore.activeHostScope.profileID
                && key.sessionID == sessionID
                && key.loadMode == .full
                && now.timeIntervalSince(entry.loadedAt) < historyFirstPageCacheTTL
        }
    }

    func awaitHistoryLoadJob(
        _ job: HistoryLoadJob,
        session: AgentSession,
        quiet: Bool,
        successStatusMessage: String?
    ) async -> Bool {
        let hostScope = appStore.activeHostScope
        let diagnosticStartedAt = Date()
        let diagnosticCorrelation = diagnosticCorrelation(sessionID: session.id)
        AppDiagnostics.record(
            stage: .sessionHistory,
            result: .started,
            correlation: diagnosticCorrelation
        )
        do {
            let result = try await job.task.value
            // 切主机会清空整数 token；新主机同名会话可能重用相同值，提交前还须验证主机代次。
            guard appStore.activeHostScope == hostScope else { return false }
            let ownsJob = historyLoadJobsBySessionID[session.id]?.token == job.token
            let willReconcileTurnCompletion = ownsJob
                && job.cachePolicy == .bypass
                && !isAppInBackground
                && connectionTermination == nil
                && appStore.isConfigured
            let didLoad = finishHistoryLoadJob(
                job,
                result: result,
                sessionID: session.id,
                quiet: quiet,
                successStatusMessage: successStatusMessage,
                deferActiveTurnConvergence: willReconcileTurnCompletion
            )
            if didLoad, ownsJob, job.cachePolicy == .bypass {
                // Runtime 的补偿事件可能投递给正在退役的订阅。使用本次有效的新快照
                // 直接校准 Store，避免正文已补齐却仍握着旧 activeTurnID。
                await reconcileTurnCompletionFromHistoryPage(
                    result.page,
                    sessionID: session.id,
                    hostScope: hostScope
                )
            }
            AppDiagnostics.record(
                stage: .sessionHistory,
                result: didLoad ? .succeeded : .cancelled,
                durationMilliseconds: AppDiagnostics.elapsedMilliseconds(since: diagnosticStartedAt),
                correlation: diagnosticCorrelation
            )
            return didLoad
        } catch {
            guard appStore.activeHostScope == hostScope else { return false }
            if !isHistoryLoadCancellation(error) {
                AppDiagnostics.record(
                    stage: .sessionHistory,
                    result: .failed,
                    reason: .transport,
                    durationMilliseconds: AppDiagnostics.elapsedMilliseconds(since: diagnosticStartedAt),
                    correlation: diagnosticCorrelation
                )
            }
            return await failHistoryLoadJob(job, session: session, error: error, quiet: quiet)
        }
    }

    // 空首屏或尚未补齐的最新一轮可能只留下旧气泡。回执只能对应本次实际返回的最新回复。
    func recordHistoryReadEvidence(
        _ messages: [CodexHistoryMessage], sessionID: SessionID, latestTurn: HistoryTurnState?
    ) {
        let last = messages.last { message in
            (latestTurn == nil || message.turnID == latestTurn?.id)
                && (message.role == "user" || (message.role == "assistant" && message.kind == .message))
        }
        let replyID = last.flatMap { message -> MessageID? in
            guard latestTurn == nil || latestTurn?.lifecycle == .completed,
                  message.role == "assistant", message.turnLifecycle == .completed,
                  (message.sendStatus ?? .confirmed) == .confirmed, !message.content.isEmpty else { return nil }
            return conversationStore.historyStableID(for: message)
        }
        historyReadEvidenceBySessionID[sessionID] = (latestTurn, replyID)
        if deferredNotificationRead?.lease.sessionID == sessionID { deferredNotificationRead?.replyID = replyID }
    }

    func finishHistoryLoadJob(
        _ job: HistoryLoadJob,
        result: HistoryFirstPageResult,
        sessionID: SessionID,
        quiet: Bool,
        successStatusMessage: String?,
        deferActiveTurnConvergence: Bool = false
    ) -> Bool {
        guard let current = historyLoadJobsBySessionID[sessionID], current.token == job.token else {
            // 当前 job 已被用户选择 summary 或新的刷新取代；旧结果可以完成，但不能覆盖界面。
            return historyLoadedSignatureBySessionID[sessionID] == job.sessionSignature
        }
        let hasCurrentForegroundOwner = current.foregroundSelectionLease
            .map(isSelectionLeaseCurrent) ?? false
        let effectiveQuiet = !current.requiresForegroundReporting || !hasCurrentForegroundOwner
        let effectiveSuccessStatusMessage = current.foregroundSuccessStatusMessage ?? successStatusMessage
        historyLoadJobsBySessionID.removeValue(forKey: sessionID)
        guard isCurrentHistoryPageRequest(sessionID: sessionID, token: result.token) else {
            return false
        }
        if !conversationStore.hasLoadedHistory(sessionID: sessionID) {
            // ConversationStore 会独立按 LRU 淘汰正文。正文不存在时，SessionStore 中残留的
            // 深层 cursor 或 exhausted 状态已经失去对应时间线，必须让新首屏重建分页基线。
            cancelHistoryItemEnrichment(sessionID: sessionID)
            historyFirstPageMarkers.removeValue(forKey: sessionID)
            historyGapBoundaries.removeValue(forKey: sessionID)
            historySessionsWithAdditionalPages.remove(sessionID)
            historyPreviousCursorBySessionID.removeValue(forKey: sessionID)
            historyHasMoreBeforeBySessionID.removeValue(forKey: sessionID)
            historySeenPreviousCursorsBySessionID.removeValue(forKey: sessionID)
        }
        let resumesSelection = job.recoveryGeneration == recoveryHistoryGeneration && selectedSessionID == sessionID
            && (resumingTurnSessionID == sessionID || appLifecycleSuspendedSessionID == sessionID
                || networkSuspendedSessionID == sessionID)
        applyHistoryFirstPage(
            result.page,
            sessionID: sessionID,
            isRecovery: resumesSelection,
            deferActiveTurnConvergence: deferActiveTurnConvergence
        )
        updateHistoryPageState(
            sessionID: sessionID, page: result.page, firstPageMode: job.loadMode,
            preserveExistingCursorOnEmptyPage: true
        )
        if !current.invalidatedA2UIReuse {
            historyLoadedSignatureBySessionID[sessionID] = job.sessionSignature
        }
        if deferredNotificationRead?.lease.sessionID == sessionID || sessionsByID[sessionID]?.codexStateConnection != nil {
            recordHistoryReadEvidence(result.page.messages, sessionID: sessionID, latestTurn: result.page.turnStates.last)
            if current.invalidatedA2UIReuse { historyReadEvidenceBySessionID[sessionID] = nil }
        }
        // full 页自带 notice 只有一种成因：本页 Turn 需要补 Item，而当前 runtime 没有
        // thread/items/list。这时快照不完整，既不能标 .full 也不能清掉提示。
        let pageReportsIncompleteItems = !(result.page.notice ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        if job.loadMode == .economy {
            historyLoadedQualityBySessionID[sessionID] = .summary
        } else if !result.page.itemContinuations.isEmpty {
            historyLoadedQualityBySessionID[sessionID] = .enriching
        } else if pageReportsIncompleteItems {
            historyLoadedQualityBySessionID[sessionID] = .summary
        } else {
            historyLoadedQualityBySessionID[sessionID] = .full
        }
        if job.loadMode == .full {
            deferredFullHistorySessionIDs.remove(sessionID)
            if !pageReportsIncompleteItems {
                historySavingsNoticesBySessionID.removeValue(forKey: sessionID)
            }
        } else if !effectiveQuiet {
            setHistoryLoadNotice(
                sessionID: sessionID,
                kind: .summaryLoaded,
                message: deferredFullHistoryNotice(sessionID: sessionID)
            )
        }
        if job.loadMode == .economy {
            // Turn 可能在 summary 请求尚未返回时就完成；等当前 job 落盘后再补拉 full，
            // 避免不同模式的并发请求互相抢占并丢失恢复机会。
            scheduleDeferredFullHistoryReloadAfterTurnCompletion(sessionID: sessionID)
        }
        if selectedSessionID == sessionID {
            HostSwitchSignpost.event("conversation_history_first_page_ready")
            switch historyLoadedQualityBySessionID[sessionID] {
            case .some(.full):
                saveNotificationReply(sessionID: sessionID)
                HostSwitchSignpost.event("conversation_history_ready")
            case .some(.summary):
                HostSwitchSignpost.event("conversation_history_summary_ready")
            case .some(.enriching), .none:
                break
            }
        }
        if let effectiveSuccessStatusMessage {
            // 会话页的历史卡片已经在说「当前显示缩略历史」并带「加载完整内容」时，同一件事
            // 不再另弹一条轻提示；手动刷新的成功也不弹（#738）。文案仍写入状态，只是不弹出。
            let cardStatesResult = historySavingsNoticesBySessionID[sessionID]?.kind == .summaryLoaded
            let isQuietRefresh = quietHistoryRefreshSessionIDs.contains(sessionID)
            setStatusMessage(
                effectiveSuccessStatusMessage,
                presentation: cardStatesResult || isQuietRefresh ? .silent : .toast
            )
        }
        return true
    }

    func failHistoryLoadJob(
        _ job: HistoryLoadJob,
        session: AgentSession,
        error: Error,
        quiet: Bool
    ) async -> Bool {
        let sessionID = session.id
        guard let current = historyLoadJobsBySessionID[sessionID], current.token == job.token else {
            return false
        }
        let hasCurrentForegroundOwner = current.foregroundSelectionLease
            .map(isSelectionLeaseCurrent) ?? false
        let effectiveQuiet = !current.requiresForegroundReporting || !hasCurrentForegroundOwner
        historyLoadJobsBySessionID.removeValue(forKey: sessionID)
        if isHistoryLoadCancellation(error) {
            return false
        }
        if let failure = error as? HistoryFirstPageFetchFailure,
           !isCurrentHistoryPageRequest(sessionID: sessionID, token: failure.token) {
            return false
        }
        let underlying = (error as? HistoryFirstPageFetchFailure)?.underlying ?? error
        if current.agyHistoryOwner?.handleRefusal(underlying, in: self) == true { return false }
        if CodexAppServerConnectionError.isAgyAdapterFailure(underlying), !effectiveQuiet {
            let message = UserFacingError(underlying).message
            // 历史请求和实时订阅可能同时失败，只显示一条带重试入口的提示。
            setHistoryLoadNotice(
                sessionID: sessionID, kind: job.loadMode == .full ? .fullFailed : .summaryFailed,
                message: message, coveredErrorMessage: message
            )
            return false
        }
        if let policyFailure = historyPolicyFailure(from: error) {
            let delay = historyPolicyRetryDelay(for: policyFailure)
            recordGlobalHistoryCooldown(error, delay: delay)
            switch job.loadMode {
            case .full where policyFailure.isGatewayBusy
                && job.allowPolicyRetry
                && job.policyRetryAttempt < historyPolicyBusyRetryLimit:
                // 预算/同请求占用只说明 gateway 此刻繁忙，与历史体量无关。economy 与 full
                // 首页发的都是 summary 的 thread/turns/list，命中同一份预算：降级既绕不开限流，
                // 还会把“繁忙”误报成“内容较大”、再叠加“15 秒后重试缩略历史”，最后停在
                // 没有 item 补齐的缩略历史。因此保持 full(summary-first) 原地有限次退避。
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled else { return false }
                if let selectedSessionID, selectedSessionID != sessionID { return false }
                return await loadHistory(
                    for: session,
                    quiet: effectiveQuiet,
                    showsProgress: current.showsProgress,
                    loadMode: .full,
                    force: true,
                    reason: .automatic,
                    successStatusMessage: effectiveQuiet ? nil : current.foregroundSuccessStatusMessage,
                    policyRetryAttempt: job.policyRetryAttempt + 1,
                    recoveryGeneration: job.recoveryGeneration,
                    fullTurnPageLimit: job.fullTurnPageLimit
                )
            case .full where policyFailure.isGatewayBusy:
                // 退避后仍繁忙：已有正文时保持现状，由下一次刷新兜底；首次打开给出可重试的
                // 完整历史失败提示。两种情况都不降级缩略，也不显示体量类文案。
                if !effectiveQuiet, !conversationStore.hasLoadedHistory(sessionID: sessionID) {
                    setHistoryLoadNotice(sessionID: sessionID, kind: .fullFailed)
                }
                return false
            case .full where policyFailure.reason == "history_response_too_large"
                && policyFailure.method == "thread/turns/list" && policyFailure.itemsView == "summary":
                // 真实摘要页已经缩到一轮。旧网关无法分块时保留现有正文和明确的重试入口。
                if !effectiveQuiet {
                    setHistoryLoadNotice(sessionID: sessionID, kind: .fullFailed)
                }
                return false
            case .full:
                // 低波及自适应缩页：仅当实际可分页的 thread/turns/list full
                // 被 gateway 按体量阻断时才逐级缩页。老 agentd 回退到 thread/read 后
                // limit 不会改变线上请求，不能误做 10→5→2→1 的重复全量读取。
                // 从当前 full 页向下（10→5→2→1）重试完整历史，尽量多呈现真实完整内容；
                // 缺少结构化线索或已缩到最小仍超限时，才回退缩略历史。
                if policyFailure.reason == "history_response_too_large",
                   policyFailure.method == "thread/turns/list",
                   policyFailure.itemsView == "full",
                   policyFailure.responseBytes != nil,
                   let nextTurnPageLimit = nextFullTurnPageLimit(
                       below: job.fullTurnPageLimit ?? fullHistoryTurnPageLadder.first ?? 10
                   ) {
                    let retryMessage = fullHistoryLadderRetryNotice(policyFailure)
                    if !effectiveQuiet {
                        setHistoryLoadNotice(sessionID: sessionID, kind: .loadingFull, message: retryMessage)
                        setStatusMessage(retryMessage, presentation: .silent)
                    }
                    return await loadHistory(
                        for: session,
                        quiet: effectiveQuiet,
                        showsProgress: current.showsProgress,
                        loadMode: .full,
                        force: true,
                        reason: .automatic,
                        successStatusMessage: effectiveQuiet ? nil : L10n.text("ui.full_history_loaded"),
                        recoveryGeneration: job.recoveryGeneration,
                        fullTurnPageLimit: nextTurnPageLimit,
                        noticeMessageOverride: effectiveQuiet ? nil : retryMessage
                    )
                }
                if policyFailure.reason == "history_response_too_large", session.isRunning {
                    deferredFullHistorySessionIDs.insert(sessionID)
                }
                let message = fullHistoryOversizeNotice(policyFailure, sessionID: sessionID)
                if !effectiveQuiet {
                    setHistoryLoadNotice(sessionID: sessionID, kind: .loadingSummary, message: message)
                    setStatusMessage(message, presentation: .silent)
                }
                return await loadHistory(
                    for: session,
                    quiet: effectiveQuiet,
                    showsProgress: current.showsProgress,
                    loadMode: .economy,
                    force: true,
                    reason: .automatic,
                    successStatusMessage: effectiveQuiet ? nil : L10n.text("ui.thumbnail_history_automatically_loaded"),
                    recoveryGeneration: job.recoveryGeneration,
                    noticeMessageOverride: effectiveQuiet ? nil : message
                )
            case .economy where policyFailure.reason == "history_response_too_large":
                break
            case .economy where job.allowPolicyRetry:
                let seconds = policyFailure.retryAfterSeconds ?? Int((delay + 999_999_999) / 1_000_000_000)
                let message = L10n.plural("ui.compact_history_retry_seconds_count", count: seconds)
                if !effectiveQuiet {
                    setHistoryLoadNotice(sessionID: sessionID, kind: .loadingSummary, message: message)
                    setStatusMessage(message, presentation: .silent)
                }
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled else {
                    return false
                }
                if let selectedSessionID, selectedSessionID != sessionID {
                    return false
                }
                return await loadHistory(
                    for: session,
                    quiet: effectiveQuiet,
                    showsProgress: current.showsProgress,
                    loadMode: .economy,
                    force: true,
                    reason: .automatic,
                    successStatusMessage: effectiveQuiet ? nil : L10n.text("ui.thumbnail_history_loaded"),
                    allowPolicyRetry: false,
                    recoveryGeneration: job.recoveryGeneration
                )
            default:
                break
            }
        }
        if job.loadMode == .full {
            if !effectiveQuiet {
                setHistoryLoadNotice(sessionID: sessionID, kind: .fullFailed)
                reportOperationFailure(error, presentation: .silent) { L10n.format("ui.full_history_loading_failed_value", $0) }
            }
        } else {
            // 终态失败必须离开“正在加载”横幅，否则重连触发的静默刷新会让界面永远停在加载中。
            if !effectiveQuiet {
                // 同一次失败只留状态条这一处提示：原因写成可读文案，原文仍进 errorMessage 供重试与诊断，
                // 会话页据 coveredErrorMessage 不再并排显示错误条（#718）。
                let format: (String) -> String = { L10n.format("ui.thumbnail_history_loading_failed_value", $0) }
                setHistoryLoadNotice(
                    sessionID: sessionID,
                    kind: .summaryFailed,
                    message: format(UserFacingError(error).message),
                    coveredErrorMessage: format(error.localizedDescription)
                )
                setErrorMessage(for: error, format: format)
            }
        }
        return false
    }

    func isHistoryLoadCancellation(_ error: Error) -> Bool {
        // 首屏请求会先包装底层 transport 错误；取消判定必须看原始错误。
        let underlying = (error as? HistoryFirstPageFetchFailure)?.underlying ?? error
        return isCancellationError(underlying)
    }

    // gateway 策略拒绝（-32080）对同样的请求参数是确定性失败：自动重连只会带着相同参数再次被拒，
    // 结果是错误横幅无限刷新。历史预算类拒绝（限流/响应过大/pending 过多）是时间窗资源，恢复后
    // 可以成功，这些仍保留重连与 history 重试路径。
    nonisolated static func isDeterministicGatewayPolicyFailure(_ message: String) -> Bool {
        guard message.contains("-32080") else {
            return false
        }
        let lowerMessage = message.lowercased()
        if lowerMessage.contains("thread/turns/list")
            || lowerMessage.contains("thread/read")
            || lowerMessage.contains("history response")
            || lowerMessage.contains("limit/itemsview")
            || message.contains("相同历史或列表请求仍在执行") {
            return false
        }
        return !(message.contains("历史响应")
            || message.contains("临时限流")
            || message.contains("响应过大")
            || message.contains("内容过大")
            || message.contains("请求过多"))
    }

    func sessionListPolicyFailure(from error: Error) -> SessionListPolicyFailure? {
        let appServerError: CodexAppServerError?
        if case CodexAppServerConnectionError.appServer(let error) = error {
            appServerError = error
        } else {
            appServerError = nil
        }
        let data = appServerError?.data?.objectValue
        let method = data?["method"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let reason = data?["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let message = error.localizedDescription.lowercased()
        let isStructuredListPolicy = appServerError?.code == -32080
            && method == "thread/list"
            && (reason == "history_budget_limited" || reason == "history_request_in_flight")
        let isLegacyListPolicy = message.contains("-32080")
            && message.contains("thread/list")
            && (message.contains("临时限流") || message.contains("相同历史或列表请求"))
        guard isStructuredListPolicy || isLegacyListPolicy else { return nil }

        let fallbackNanoseconds: UInt64 = reason == "history_request_in_flight"
            ? 1_000_000_000
            : 15_000_000_000
        let requestedNanoseconds: UInt64
        if let retryAfterMs = data?["retryAfterMs"]?.intValue, retryAfterMs > 0 {
            requestedNanoseconds = UInt64(retryAfterMs) * 1_000_000
        } else if let retryAfterSeconds = data?["retryAfterSeconds"]?.intValue, retryAfterSeconds > 0 {
            requestedNanoseconds = UInt64(retryAfterSeconds) * 1_000_000_000
        } else {
            requestedNanoseconds = fallbackNanoseconds
        }
        // 防止异常上游把客户端挂起太久；正常 gateway 窗口目前是 1~15 秒。
        let boundedNanoseconds = min(max(requestedNanoseconds, 1_000_000), 60_000_000_000)
        let seconds = max(1, Int((boundedNanoseconds + 999_999_999) / 1_000_000_000))
        return SessionListPolicyFailure(
            retryAfterNanoseconds: boundedNanoseconds,
            retryAfterSeconds: seconds
        )
    }

    func historyPolicyFailure(from error: Error) -> HistoryPolicyFailure? {
        let underlying = (error as? HistoryFirstPageFetchFailure)?.underlying ?? error
        let message = underlying.localizedDescription
        let appServerError: CodexAppServerError?
        if case CodexAppServerConnectionError.appServer(let error) = underlying {
            appServerError = error
        } else {
            appServerError = nil
        }

        let data = appServerError?.data?.objectValue
        let structuredReason = data?["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let reason: String?
        // 结构化 reason 是权威分类：网关的限流、同请求占用与体量阻断都带 history_* reason，
        // 其他 reason（如 thread_read_scope_mismatch）与历史体量无关。
        if let structuredReason, !structuredReason.isEmpty {
            guard appServerError?.code == -32080, structuredReason.hasPrefix("history_") else {
                return nil
            }
            reason = structuredReason
        } else if message.contains("-32080"), message.contains("相同历史或列表请求仍在执行") {
            // 丢了 data 的同请求占用与 history_request_in_flight 同义：按繁忙原地重试，不能走体量降级。
            reason = "history_request_in_flight"
        } else if Self.isLegacyHistoryPolicyMessage(message) {
            reason = nil
        } else {
            return nil
        }

        let retryAfterMs = data?["retryAfterMs"]?.intValue
        let retryAfterSeconds = data?["retryAfterSeconds"]?.intValue
            ?? Self.retryAfterSeconds(fromHistoryPolicyMessage: message)
        let retryAfterNanoseconds: UInt64?
        if let retryAfterMs, retryAfterMs > 0 {
            retryAfterNanoseconds = boundedHistoryPolicyRetryNanoseconds(UInt64(retryAfterMs) * 1_000_000)
        } else if let retryAfterSeconds, retryAfterSeconds > 0 {
            retryAfterNanoseconds = boundedHistoryPolicyRetryNanoseconds(UInt64(retryAfterSeconds) * 1_000_000_000)
        } else {
            retryAfterNanoseconds = nil
        }
        // gateway 在 history_response_too_large 时已带上被阻断的完整体量与 cap；
        // 保留下来供界面展示结构化量级，而不是只显示泛化的“过程输出较大”。
        let responseBytes = data?["responseBytes"]?.intValue
        let maxResponseBytes = data?["maxResponseBytes"]?.intValue
        let method = data?["method"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let itemsView = data?["itemsView"]?.stringValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return HistoryPolicyFailure(
            reason: reason,
            method: (method?.isEmpty == false) ? method : nil,
            retryAfterNanoseconds: retryAfterNanoseconds,
            retryAfterSeconds: retryAfterSeconds,
            responseBytes: (responseBytes.map { $0 > 0 } == true) ? responseBytes : nil,
            maxResponseBytes: (maxResponseBytes.map { $0 > 0 } == true) ? maxResponseBytes : nil,
            itemsView: (itemsView?.isEmpty == false) ? itemsView : nil
        )
    }

    /// 旧版 agentd 的历史策略拒绝不带 reason，只能按措辞识别：限流与预算类都含「thread/method」（授权与参数
    /// 校验文案不含），体量阻断写「history response 过大」。不能凭方法名判断——「thread/read.threadId 未由当前
    /// gateway 连接授权」这类授权拒绝同样带方法名，误判后小会话会被降级成缩略历史并显示体量文案（#785）。
    nonisolated static func isLegacyHistoryPolicyMessage(_ message: String) -> Bool {
        guard message.contains("-32080") else {
            return false
        }
        let lowerMessage = message.lowercased()
        return lowerMessage.contains("history response")
            || lowerMessage.contains("limit/itemsview")
            || lowerMessage.contains("thread/method")
            || message.contains("历史响应")
            || message.contains("临时限流")
            || message.contains("响应过大")
            || message.contains("内容过大")
    }

    func historyPolicyRetryDelay(for failure: HistoryPolicyFailure) -> UInt64 {
        failure.retryAfterNanoseconds
            ?? (failure.reason == "history_request_in_flight" ? 1_000_000_000 : historyPolicyRetryFallbackNanoseconds)
    }

    func boundedHistoryPolicyRetryNanoseconds(_ nanoseconds: UInt64) -> UInt64 {
        min(max(nanoseconds, 1_000_000), historyPolicyRetryMaxNanoseconds)
    }

    nonisolated static func retryAfterSeconds(fromHistoryPolicyMessage message: String) -> Int? {
        let patterns = [
            #""retryAfterSeconds"\s*:\s*(\d+)"#,
            #""retry_after_seconds"\s*:\s*(\d+)"#,
            #"请\s*(\d+)\s*秒后重试"#
        ]
        let range = NSRange(message.startIndex..<message.endIndex, in: message)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else {
                continue
            }
            guard let match = regex.firstMatch(in: message, range: range),
                  let secondsRange = Range(match.range(at: 1), in: message),
                  let seconds = Int(message[secondsRange]) else {
                continue
            }
            return seconds
        }
        return nil
    }

    /// 缩略提示里展示的历史体量。二进制步进、locale 无关（String(format:) 不本地化小数点），
    /// 让 UI 文案与回归断言都稳定，例如 9,786,022 → “9.3 MB”、5,242,880 → “5.0 MB”。
    nonisolated static func historyByteDescription(_ bytes: Int) -> String {
        let value = max(0, bytes)
        if value >= 1 << 20 {
            return String(format: "%.1f MB", Double(value) / Double(1 << 20))
        }
        if value >= 1 << 10 {
            return String(format: "%.0f KB", Double(value) / Double(1 << 10))
        }
        return "\(value) B"
    }

    /// full 首屏被 gateway cap 阻断时的缩略提示：优先展示结构化量级（完整体量 vs 上限），
    /// 运行中与非运行中给出不同去向说明；缺量级时回退到既有泛化文案。
    func fullHistoryOversizeNotice(_ failure: HistoryPolicyFailure, sessionID: SessionID) -> String {
        let deferred = deferredFullHistoryNotice(sessionID: sessionID)
        guard failure.reason == "history_response_too_large",
              let responseBytes = failure.responseBytes,
              let maxResponseBytes = failure.maxResponseBytes else {
            return deferred ?? L10n.text("ui.the_full_history_content_is_large_and_the")
        }
        let full = Self.historyByteDescription(responseBytes)
        let cap = Self.historyByteDescription(maxResponseBytes)
        // deferred 非空 ⇔ 运行中且触发 too_large：完整历史会在 Turn 完成后自动恢复。
        if deferred != nil {
            return L10n.format("ui.full_history_exceeds_limit_running_value", full, cap)
        }
        return L10n.format("ui.full_history_exceeds_limit_value", full, cap)
    }

    /// 自适应缩页重试阶段的提示：仍在尝试加载完整历史，只是换更小的 turn 页，
    /// 与最终回退缩略（fullHistoryOversizeNotice）区分开。
    func fullHistoryLadderRetryNotice(_ failure: HistoryPolicyFailure) -> String {
        guard let responseBytes = failure.responseBytes,
              let maxResponseBytes = failure.maxResponseBytes else {
            return L10n.text("ui.the_full_history_content_is_large_and_the")
        }
        return L10n.format(
            "ui.full_history_exceeds_limit_retrying_value",
            Self.historyByteDescription(responseBytes),
            Self.historyByteDescription(maxResponseBytes)
        )
    }

    /// full 自适应缩页的下一级 turn 页大小：取 ladder 中严格小于当前值的最大项；
    /// 已到最小（1）则返回 nil，交由调用方回退缩略历史。不会重复相同参数。
    func nextFullTurnPageLimit(below current: Int) -> Int? {
        fullHistoryTurnPageLadder.first(where: { $0 < current })
    }

    func cancelHistoryLoadJob(_ job: HistoryLoadJob, sessionID: SessionID) {
        if historyLoadJobsBySessionID[sessionID]?.token == job.token {
            // best-effort 取消旧 job；即使底层请求已发出，token 校验也会阻止迟到结果覆盖当前视图。
            job.task.cancel()
            historyLoadJobsBySessionID.removeValue(forKey: sessionID)
            // 新 job 可能继续保持 quiet；先清掉旧代可见进度，由替代 job
            // 按自己的 showsProgress 选择是否重新写入。
            hideHistoryLoading(sessionID: sessionID)
        }
    }

    func hideHistoryLoading(
        sessionID: SessionID,
        ifCurrentHistoryLoadJobToken token: Int
    ) {
        // 旧 job 被权威重开/恢复任务取代后可能才结束 await；只允许当前代清进度，
        // 避免旧 waiter 把新 job 刚写入的加载反馈误删。
        guard historyLoadJobTokenBySessionID[sessionID] == token else {
            return
        }
        hideHistoryLoading(sessionID: sessionID)
    }

    func setHistoryLoadNotice(
        sessionID: SessionID,
        kind: HistorySavingsNotice.Kind,
        message customMessage: String? = nil,
        coveredErrorMessage: String? = nil
    ) {
        let defaultMessage: String
        switch kind {
        case .loadingFull:
            defaultMessage = L10n.text("ui.loading_the_complete_history_you_may_need_to")
        case .fullFailed:
            defaultMessage = L10n.text("ui.the_complete_history_failed_to_load_the_content")
        case .loadingSummary:
            defaultMessage = L10n.text("ui.loading_thumbnail_history")
        case .summaryLoaded:
            defaultMessage = L10n.text("ui.currently_showing_abbreviated_history")
        case .summaryFailed:
            defaultMessage = L10n.text("ui.the_thumbnail_history_loading_failed_possibly_due_to")
        }
        switch kind {
        case .loadingFull, .loadingSummary:
            // 手动刷新时内容已经在页面上，过渡状态只由刷新按钮的禁用态表达，不在顶部插一张卡片。
            if quietHistoryRefreshSessionIDs.contains(sessionID) { return }
        case .fullFailed, .summaryLoaded, .summaryFailed:
            break
        }
        let message = customMessage ?? defaultMessage
        historySavingsNoticesBySessionID[sessionID] = HistorySavingsNotice(
            sessionID: sessionID,
            kind: kind,
            message: message,
            coveredErrorMessage: coveredErrorMessage
        )
    }

    func deferredFullHistoryNotice(sessionID: SessionID) -> String? {
        guard deferredFullHistorySessionIDs.contains(sessionID) else {
            return nil
        }
        return L10n.text("ui.the_full_history_will_be_restored_after_the_current_turn")
    }

    /// 电脑端持有方停下（执行完、被拒或退出）时只推状态，不推它那一轮工具调用的结果；打开会话时
    /// 按"持有方仍在处理"显示为进行中的命令会一直停在进行中。打开着的会话静默补拉一次历史，
    /// 让它们收敛到真实结果（#706）。
    func scheduleHistoryReconcileAfterComputerHolderStopped(sessionID: SessionID) {
        guard selectedSessionID == sessionID,
              historyLoadJobsBySessionID[sessionID] == nil,
              let session = sessionsByID[sessionID],
              !session.isRunning
        else {
            return
        }
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await Task.yield()
            guard self.selectedSessionID == sessionID,
                  self.historyLoadJobsBySessionID[sessionID] == nil,
                  let latestSession = self.sessionsByID[sessionID],
                  !latestSession.isRunning
            else {
                return
            }
            _ = await self.loadHistory(
                for: latestSession,
                quiet: true,
                loadMode: .full,
                force: true,
                reason: .automatic
            )
        }
    }

    /// full 响应只在 Turn 运行期间因过程项临时膨胀时才进入该路径。完成事件已经先把
    /// session 更新为 completed；这里异步补拉，避免历史网络请求阻塞事件队列和完成通知。
    func scheduleDeferredFullHistoryReloadAfterTurnCompletion(sessionID: SessionID) {
        guard deferredFullHistorySessionIDs.contains(sessionID),
              selectedSessionID == sessionID,
              queuedRunningTurnsBySessionID[sessionID]?.isEmpty != false,
              historyLoadJobsBySessionID[sessionID] == nil,
              let session = sessionsByID[sessionID],
              !session.isRunning
        else {
            return
        }
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await Task.yield()
            guard self.deferredFullHistorySessionIDs.contains(sessionID),
                  self.selectedSessionID == sessionID,
                  self.queuedRunningTurnsBySessionID[sessionID]?.isEmpty != false,
                  self.historyLoadJobsBySessionID[sessionID] == nil,
                  let latestSession = self.sessionsByID[sessionID],
                  !latestSession.isRunning
            else {
                return
            }
            // 发起 canonical full 前移除标记；若完成后的 full 仍然过大，应回到普通缩略提示，
            // 不能继续声称会在“当前 Turn 完成后”恢复。
            self.deferredFullHistorySessionIDs.remove(sessionID)
            let didLoad = await self.loadHistory(
                for: latestSession,
                quiet: true,
                loadMode: .full,
                force: true,
                reason: .automatic
            )
            if !didLoad,
               self.historyLoadedQualityBySessionID[sessionID] == .summary {
                self.setHistoryLoadNotice(sessionID: sessionID, kind: .summaryLoaded)
            }
        }
    }

    @discardableResult
    func refreshSelectedSessionContent(
        _ session: AgentSession,
        successStatusMessage: String? = L10n.text("ui.the_current_session_has_been_refreshed"),
        reason: HistoryLoadReason = .manualFull
    ) async -> Bool {
        let selection = currentSelectionLease()
        isRefreshingSelectedSession = true
        defer { isRefreshingSelectedSession = false }

        let didLoad = await loadHistory(
            for: session,
            quiet: false,
            loadMode: .full,
            force: true,
            reason: reason,
            successStatusMessage: successStatusMessage
        )
        if didLoad, isSelectionLeaseCurrent(selection) {
            if !session.isRunning {
                clearForegroundActivity(sessionID: session.id)
                clearRuntimeActivity(sessionID: session.id)
            }
            if webSocketStatus.requiresAgyRetry,
               webSocketStatusLease == HostSessionLease(hostScope: appStore.activeHostScope, sessionID: session.id),
               let current = sessionsByID[session.id] {
                connectWebSocket(current, allowNonRunning: true)
            }
            // 手动刷新当前会话只等待历史页接口；列表/运行态校准放到后台，
            // 避免 thread/list 之类的慢接口把“刷新历史”按钮继续卡住。
            Task { [weak self] in
                await self?.reconcileSessionStateAfterHistoryRefresh(session, selection: selection)
            }
            setErrorMessage(nil)
        }
        return didLoad
    }

    func historyFirstPage(
        sessionID: SessionID,
        limit: Int,
        loadMode: HistoryMessagesPage.LoadMode,
        cachePolicy: HistoryFirstPageCachePolicy,
        retryTransport: Bool = true
    ) async throws -> HistoryFirstPageResult {
        let hostScope = appStore.activeHostScope
        let key = HistoryFirstPageRequestKey(
            profileID: hostScope.profileID,
            sessionID: sessionID,
            limit: limit,
            loadMode: loadMode
        )
        if cachePolicy == .reuseRecent,
           let cached = historyFirstPageCacheByKey[key],
           Date().timeIntervalSince(cached.loadedAt) < historyFirstPageCacheTTL {
            // 缓存命中没有建立新读取上下文，不能再次把已推进的分页 cursor 重置回首屏。
            var page = cached.page
            page.resetsPaginationContext = false
            return HistoryFirstPageResult(page: page, token: cached.token)
        }
        if cachePolicy == .reuseRecent,
           let inFlight = historyFirstPageInFlightByKey[key] {
            do {
                let page = try await inFlight.task.value
                guard appStore.activeHostScope == hostScope else { throw CancellationError() }
                return HistoryFirstPageResult(page: page, token: inFlight.token)
            } catch {
                throw HistoryFirstPageFetchFailure(underlying: error, token: inFlight.token)
            }
        }

        let token = beginHistoryPageRequest(sessionID: sessionID)
        let client = try clientFactory()
        let task = Task {
            try await readHistoryWindow(
                client: client, sessionID: sessionID, before: nil, limit: limit, mode: loadMode,
                retryTransport: retryTransport
            ) {
                self.appStore.activeHostScope == hostScope
                    && self.isCurrentHistoryPageRequest(sessionID: sessionID, token: token)
            }
        }
        historyFirstPageInFlightByKey[key] = HistoryFirstPageInFlight(token: token, task: task)
        do {
            let page = try await task.value
            guard appStore.activeHostScope == hostScope else { throw CancellationError() }
            if historyFirstPageInFlightByKey[key]?.token == token {
                historyFirstPageInFlightByKey.removeValue(forKey: key)
                historyFirstPageCacheByKey[key] = HistoryFirstPageCacheEntry(page: page, loadedAt: Date(), token: token)
            }
            return HistoryFirstPageResult(page: page, token: token)
        } catch {
            if appStore.activeHostScope == hostScope,
               historyFirstPageInFlightByKey[key]?.token == token {
                historyFirstPageInFlightByKey.removeValue(forKey: key)
            }
            throw HistoryFirstPageFetchFailure(underlying: error, token: token)
        }
    }

    func applyHistoryFirstPage(
        _ page: HistoryMessagesPage,
        sessionID: SessionID,
        isRecovery: Bool = false,
        deferActiveTurnConvergence: Bool = false
    ) {
        // 手机新建线程在首屏读取前只有原始分支的实时回显。断线期间切树后不能把这些行拼回去。
        if let branch = page.piBranchID, branch != (historyFirstPageMarkers[sessionID]?.piBranchID ?? "root") {
            resetPiBranchHistory(sessionID: sessionID)
        }
        // 只记录真正被页面采用的读取；取消、过期及仅校准状态的读取不能推进回放边界。
        historyReplayBoundaryBySessionID[sessionID] = page.replayBoundary
        ingestMemberHistory(page.context, sessionID: sessionID, earlier: false)
        conversationStore.replaceHistorySnapshot(
            page.messages,
            sessionID: sessionID,
            authoritativeCompletedTurnItems: page.authoritativeCompletedTurnItems,
            resumesStreamingItems: isRecovery && connectedSessionID != sessionID
                && page.replayBoundary?.sessionID == sessionID && page.loadMode == .full && page.notice == nil,
            pageAnchors: historyPageAnchors(page, sessionID: sessionID, firstPage: true)
        )
        conversationStore.reconcileUncertainGuidedMessages(
            sessionID: sessionID,
            authoritativeHistory: page.messages,
            historyIsComplete: page.loadMode == .full && !page.hasMoreBefore
        )
        reconcilePendingPermissionTurnBoundaries(
            sessionID: sessionID,
            historyMessages: page.messages,
            latestTurnStates: page.authoritativeQueueTurnStates
        )
        replaceHistoryItemEnrichment(page: page, sessionID: sessionID)
        updateHistorySavingsNotice(sessionID: sessionID, page: page)
        convergeRunningSessionFromAuthoritativeHistoryPage(
            page,
            sessionID: sessionID,
            deferActiveTurnConvergence: deferActiveTurnConvergence
        )
    }

    func authoritativeTurnUpdatedAt(
        in page: HistoryMessagesPage,
        turnID: TurnID,
        fallback: Date?
    ) -> Date? {
        let turnDates = page.messages.compactMap { message -> Date? in
            guard message.turnID == turnID, !message.isTimestampFallback else { return nil }
            return message.updatedAt ?? message.createdAt
        }
        return turnDates.max() ?? fallback
    }

    /// 完整权威首屏落地时，如 `turnStates` 已明确证明当前运行回合进入终态（且其后无新运行回合），
    /// 立刻收敛本地陈旧的 `isRunning` / `activeTurnID` 并记下本地完成凭据，
    /// 既不让无关列表刷新或额外 WebSocket 往返拖住界面，也防止晚到的旧列表快照把状态拉回运行中。
    func convergeRunningSessionFromAuthoritativeHistoryPage(
        _ page: HistoryMessagesPage,
        sessionID: SessionID,
        deferActiveTurnConvergence: Bool = false
    ) {
        let hasNotice = !(page.notice ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        guard page.loadMode == .full, !hasNotice, !page.turnStates.isEmpty else {
            historyConfirmedInProgressTurnIDBySessionID.removeValue(forKey: sessionID)
            return
        }
        if let latestInProgress = page.turnStates.last(where: { $0.lifecycle == .inProgress }) {
            historyConfirmedInProgressTurnIDBySessionID[sessionID] = latestInProgress.id
        } else {
            historyConfirmedInProgressTurnIDBySessionID.removeValue(forKey: sessionID)
        }
        guard let session = sessionsByID[sessionID],
              session.isRunning,
              canControlSession(session),
              !session.isHeldOnComputer,
              !isAwaitingSessionCreation(session) else {
            return
        }
        let completedTurnID: TurnID
        let terminalLifecycle: ConversationTurnLifecycle
        if let activeTurnID = session.activeTurnID, !activeTurnID.isEmpty {
            guard let turnIndex = page.turnStates.lastIndex(where: { $0.id == activeTurnID }),
                  page.turnStates[turnIndex].lifecycle.isTerminal,
                  page.turnStates.dropFirst(turnIndex + 1).allSatisfy({ $0.lifecycle.isTerminal }) else {
                return
            }
            if deferActiveTurnConvergence,
               shouldReconcileTurnCompletion(
                   sessionID: sessionID,
                   expectedTurnID: activeTurnID,
                   hostScope: appStore.activeHostScope
               ) {
                // `awaitHistoryLoadJob` 紧接着会经 `reconcileTurnCompletionFromHistoryPage`
                // 走完整 `.turnCompleted` 链路（含队列解阻塞、建议与刷新调度），不在此提前清掉 activeTurnID。
                return
            }
            completedTurnID = activeTurnID
            terminalLifecycle = page.turnStates[turnIndex].lifecycle
        } else {
            guard !conversationStore.hasLocallyUnreconciledUserDelivery(sessionID: sessionID),
                  let latest = page.turnStates.last,
                  latest.lifecycle.isTerminal,
                  page.turnStates.allSatisfy({ $0.lifecycle.isTerminal }) else {
                return
            }
            completedTurnID = latest.id
            terminalLifecycle = latest.lifecycle
        }

        let completedUpdatedAt = authoritativeTurnUpdatedAt(
            in: page,
            turnID: completedTurnID,
            fallback: session.updatedAt
        )
        let nextStatus = terminalLifecycle == .failed
            ? SessionStatus.failed.rawValue
            : SessionStatus.completed.rawValue
        markSessionLocallyCompleted(
            sessionID,
            completedTurnIDs: [session.activeTurnID, completedTurnID],
            updatedAt: completedUpdatedAt
        )
        updateSession(sessionID) { item in
            item.status = nextStatus
            item.activeTurnID = nil
            item.pendingApproval = nil
            item.pendingUserInput = nil
        }
        var completion = SessionContextSnapshot(
            sessionID: sessionID,
            status: SessionContextStatus(type: nextStatus),
            updatedAt: Date()
        )
        completion.progressChanges = [.init(turnID: completedTurnID, sequence: page.snapshotSeq, ended: true)]
        contextStore.upsert(completion, fallbackSessionID: sessionID)
        if sessionID == selectedSessionID,
           statusMessage == L10n.text("ui.stopping_current_reply") {
            setStatusMessage(nil)
        }
        cancelTurnCompletionReconciliation(sessionID: sessionID)
        clearForegroundActivity(sessionID: sessionID)
        clearRuntimeActivity(sessionID: sessionID)
        clearResumingTurnWait(for: sessionID)
        reconcileQueuedTurnsAfterTurnCompletion(
            sessionID: sessionID,
            completedTurnID: completedTurnID
        )
    }

    func updateHistorySavingsNotice(sessionID: SessionID, page: HistoryMessagesPage) {
        // full 页也可能带 notice：runtime 缺少 thread/items/list 时首屏内容确实补不齐。
        // 是否提示只看 page.notice 本身，不再由 loadMode 反推。
        guard let notice = page.notice?.trimmingCharacters(in: .whitespacesAndNewlines),
              !notice.isEmpty
        else {
            historySavingsNoticesBySessionID.removeValue(forKey: sessionID)
            return
        }
        historySavingsNoticesBySessionID[sessionID] = HistorySavingsNotice(
            sessionID: sessionID,
            kind: .summaryLoaded,
            message: deferredFullHistoryNotice(sessionID: sessionID) ?? notice
        )
    }

    func reconcileSessionStateAfterHistoryRefresh(_ session: AgentSession, selection: SessionSelectionLease) async {
        guard selection.sessionID == session.id, isSelectionLeaseCurrent(selection), !Task.isCancelled else { return }
        let provider = Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source)
        if session.isRunning || provider == "agy" || provider == "claude" || provider == "pi" {
            do {
                let client = try clientFactory()
                let response = try await client.session(id: session.id, afterSeq: logStore.lastSeq(for: session.id))
                // 通知可能重新选中同一会话并建好新订阅。旧点读不能改写状态或断开这次连接。
                guard isSelectionLeaseCurrent(selection), !Task.isCancelled else { return }
                let refreshed = self.session(response.session, in: workspaceForSession(session))
                upsert(refreshed)
                if !refreshed.isRunning {
                    clearForegroundActivity(sessionID: session.id)
                    clearRuntimeActivity(sessionID: session.id)
                } else if !canControlSession(refreshed),
                          !isConnectingForCodexTakeover(refreshed),
                          !refreshed.isHeldOnComputer,
                          connectedSessionID == refreshed.id {
                    disconnectWebSocket()
                }
                if let recentOutput = response.recentOutput, !recentOutput.isEmpty {
                    // recent_output 只作为诊断日志展示；对话内容以 app-server 结构化 history/event 为准。
                    logStore.append(recentOutput, sessionID: session.id, seq: response.lastSeq)
                }
            } catch {
                // 运行态快照读取失败时，后台静默用列表刷新重新同步 app-server 线程状态。
                guard isSelectionLeaseCurrent(selection), !Task.isCancelled else { return }
                await refreshSessionListQuietlyIfStillSelected(projectID: session.projectID)
            }
        } else {
            await refreshSessionListQuietlyIfStillSelected(projectID: session.projectID)
        }
    }

    func updateHistoryPageState(
        sessionID: SessionID,
        page: HistoryMessagesPage,
        requestedCursor: String? = nil,
        firstPageMode: HistoryMessagesPage.LoadMode? = nil,
        preserveExistingCursorOnEmptyPage: Bool
    ) {
        recordHistorySnapshotSeq(page.snapshotSeq, sessionID: sessionID)
        defer { advanceHistoryGap(sessionID: sessionID, page: page, firstPage: requestedCursor == nil) }
        if requestedCursor == nil {
            let wasEconomy = economyHistorySessions.contains(sessionID)
            let economy = (firstPageMode ?? page.loadMode) == .economy
            if economy {
                economyHistorySessions.insert(sessionID)
            } else {
                economyHistorySessions.remove(sessionID)
            }
            var markers = page.historyMarkers
            let previous = historyFirstPageMarkers[sessionID]
            markers.piBranchID = markers.piBranchID ?? previous?.piBranchID
            let hasGap = page.hasMoreBefore && !markers.isEmpty
                && previous?.isEmpty == false && previous?.isDisjoint(with: markers) == true
            if page.resetsPaginationContext || economy {
                historyGapBoundaries.removeValue(forKey: sessionID)
            } else if hasGap, let previous, !previous.turns.isEmpty, !markers.turns.isEmpty {
                // 连续断线时先接回最近一次首屏，随后沿被打断的游标继续填上一个缺口。
                // 缩略版读过的页还缺明细，切回完整模式时保留新链上的游标。
                let checkpoint = wasEconomy ? nil : HistoryGap.Checkpoint(
                    cursor: historyPreviousCursorBySessionID[sessionID],
                    seenCursors: historySeenPreviousCursorsBySessionID[sessionID] ?? []
                )
                historyGapBoundaries[sessionID, default: []].append(HistoryGap(
                    original: previous, checkpoint: checkpoint, newerTurns: markers.turns
                ))
            }
            if !markers.isEmpty || page.resetsPaginationContext || page.piBranchID != nil {
                historyFirstPageMarkers[sessionID] = markers
            }
            if hasGap || page.resetsPaginationContext || economy || wasEconomy {
                historySessionsWithAdditionalPages.remove(sessionID)
                earlierHistoryFailures.remove(sessionID)
            }
            if historySessionsWithAdditionalPages.contains(sessionID),
               historyHasMoreBeforeBySessionID[sessionID] != nil,
               !page.resetsPaginationContext {
                // 用户已经翻到更深窗口后，首屏刷新只合并最新内容。不能让滑出首屏的
                // 有效历史消失。新读取上下文则以服务端 hasMore 重建分页，补齐离线新增的间隙。
                return
            }
            if let cursor = page.previousCursor, page.hasMoreBefore {
                historyPreviousCursorBySessionID[sessionID] = cursor
                historyHasMoreBeforeBySessionID[sessionID] = true
                historySeenPreviousCursorsBySessionID[sessionID] = [cursor]
            } else if preserveExistingCursorOnEmptyPage,
                      !page.resetsPaginationContext,
                      page.messages.isEmpty,
                      historyPreviousCursorBySessionID[sessionID] != nil {
                // resume/刷新首屏偶发空页时不要丢掉已有 older cursor。用户主动点“加载更早”
                // 的请求仍会传 false，让后端空页可以明确关闭分页入口。
                historyHasMoreBeforeBySessionID[sessionID] = true
            } else {
                closeHistoryPagination(sessionID: sessionID)
            }
            return
        }

        guard let cursor = page.previousCursor, page.hasMoreBefore else {
            closeHistoryPagination(sessionID: sessionID)
            return
        }
        var seenCursors = historySeenPreviousCursorsBySessionID[sessionID] ?? []
        if let requestedCursor {
            seenCursors.insert(requestedCursor)
        }
        guard seenCursors.insert(cursor).inserted else {
            // App Server 偶发返回 A → B → A 时，当前页内容仍可保留，但后续已不再
            // 可靠。关闭入口，避免回到旧页形成无限循环。
            historySeenPreviousCursorsBySessionID[sessionID] = seenCursors
            historyPreviousCursorBySessionID.removeValue(forKey: sessionID)
            historyHasMoreBeforeBySessionID[sessionID] = false
            return
        }
        historySeenPreviousCursorsBySessionID[sessionID] = seenCursors
        historyPreviousCursorBySessionID[sessionID] = cursor
        historyHasMoreBeforeBySessionID[sessionID] = true
    }

    func closeHistoryPagination(sessionID: SessionID) {
        historyGapBoundaries.removeValue(forKey: sessionID)
        historyPreviousCursorBySessionID.removeValue(forKey: sessionID)
        historyHasMoreBeforeBySessionID[sessionID] = false
        historySeenPreviousCursorsBySessionID.removeValue(forKey: sessionID)
    }

    func beginHistoryLoadJob(sessionID: SessionID) -> Int {
        let token = (historyLoadJobTokenBySessionID[sessionID] ?? 0) + 1
        historyLoadJobTokenBySessionID[sessionID] = token
        // 新首屏同步接管上下文，旧分页的迟到响应和 defer 都不能再改变加载状态。
        if loadingEarlierHistorySessionIDs.remove(sessionID) != nil {
            hideHistoryLoading(sessionID: sessionID)
        }
        return token
    }

    // 历史首屏也会并发触发：点选历史、前台恢复、手动刷新都可能同时请求 before=nil。
    // 只接受最新 token，避免旧 rollout 快照晚到后覆盖较新的消息投影和分页 cursor。
    func beginHistoryPageRequest(sessionID: SessionID) -> Int {
        let token = (historyPageRequestTokenBySessionID[sessionID] ?? 0) + 1
        historyPageRequestTokenBySessionID[sessionID] = token
        return token
    }

    func isCurrentHistoryPageRequest(sessionID: SessionID, token: Int) -> Bool {
        historyPageRequestTokenBySessionID[sessionID] == token
    }
}
