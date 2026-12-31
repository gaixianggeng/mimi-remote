import Foundation

struct HistoryItemEnrichmentWork {
    let continuation: HistoryTurnItemsContinuation
    let historyPageOrdinal: Int
    let retryCount: Int

    var pageKey: HistoryItemEnrichmentPageKey {
        HistoryItemEnrichmentPageKey(
            turnID: continuation.turnID,
            cursor: continuation.cursor
        )
    }
}

struct HistoryItemFailure {
    let work: HistoryItemEnrichmentWork
    let buffered: [HistoryItemEnrichmentBufferedPage]
    let itemIDs: Set<AgentItemID>
    let seen: Set<HistoryItemEnrichmentPageKey>
    let oversized: Bool
}

struct HistoryItemEnrichmentBufferedPage {
    let turnID: TurnID
    let historyPageOrdinal: Int
    let turnIndex: Int
    let itemOffset: Int
    let completionRequiredTurnID: TurnID?
    let messages: [CodexHistoryMessage]
}

struct HistoryItemEnrichmentPageKey: Hashable {
    let turnID: TurnID
    let cursor: String?
}

struct HistoryItemEnrichmentState {
    var token: UUID
    let hostScope: HostScope
    var pending: [HistoryItemEnrichmentWork]
    var inFlight: HistoryItemEnrichmentWork?
    var queuedPageKeys: Set<HistoryItemEnrichmentPageKey>
    var seenPageKeys: Set<HistoryItemEnrichmentPageKey> = []
    var oldestHistoryPageOrdinal: Int
    var loadedItemIDsByTurnID: [TurnID: Set<AgentItemID>] = [:]
    var bufferedPages: [HistoryItemEnrichmentBufferedPage] = []
    var bufferedAuthoritativeItems: [TurnID: Set<AgentItemID>] = [:]
    var bufferedFinishedTurnIDs: Set<TurnID> = []
    var didPublish = false
    var firstPageTurns: Set<TurnID> = []
    var task: Task<Void, Never>?
}

@MainActor
extension SessionStore {
    func ingestMemberHistory(_ context: SessionContextSnapshot?, sessionID: SessionID, earlier: Bool) {
        let page = contextStore.prepareHistory(context, parent: sessionID, earlier: earlier)
        if let page { contextStore.upsertHistoryPage(page, sessionID: sessionID) }
        if !earlier, let page {
            if let session = sessionsByID[sessionID],
               page.subagents.contains(where: { $0.parentThreadID == sessionID }) {
                appStore.memberIndex.didRefreshMembers(in: session)
            }
            refreshHarnessMembers(for: page, fallbackSessionID: sessionID)
        }
    }

    func replaceHistoryItemEnrichment(page: HistoryMessagesPage, sessionID: SessionID) {
        // 刷新只取代新首屏覆盖的轮次。保留已上翻窗口中的游标、在途工作和未发布的片段。
        if page.resetsPaginationContext {
            cancelHistoryItemEnrichment(sessionID: sessionID)
        } else if page.loadMode == .economy {
            // 用户临时选择省流时不再发起明细请求，保留之前上翻的未完成任务供恢复。
            pauseHistoryItemEnrichment(sessionID: sessionID)
            return
        } else {
            let covered = page.coveredTurns
            pauseHistoryItemEnrichment(sessionID: sessionID)
            if var old = historyItemEnrichmentBySessionID.removeValue(forKey: sessionID),
               old.hostScope == appStore.activeHostScope {
                old.pending.removeAll { covered.contains($0.continuation.turnID) }
                let kept = Set(old.pending.map { $0.continuation.turnID })
                old.bufferedPages.removeAll { covered.contains($0.turnID) }
                old.bufferedAuthoritativeItems = old.bufferedAuthoritativeItems.filter { !covered.contains($0.key) }
                old.bufferedFinishedTurnIDs.subtract(covered)
                if !kept.isEmpty {
                    old.firstPageTurns = []
                    old.queuedPageKeys = Set(old.pending.map(\.pageKey))
                    old.seenPageKeys = old.seenPageKeys.filter { kept.contains($0.turnID) }
                    old.loadedItemIDsByTurnID = old.loadedItemIDsByTurnID.filter { kept.contains($0.key) }
                }
                publishHistoryItemPublication(takeHistoryItemPublication(from: &old), sessionID: sessionID)
                if !kept.isEmpty { historyItemEnrichmentBySessionID[sessionID] = old }
            }
            if let failed = historyItemFailures[sessionID] {
                let remaining = failed.filter { !covered.contains($0.key) }
                historyItemFailures[sessionID] = remaining.isEmpty ? nil : remaining
            }
        }
        appendHistoryItemEnrichment(page: page, sessionID: sessionID, isFirstPage: true)
        if let failures = historyItemFailures[sessionID] {
            for turn in failures.keys {
                retryHistoryItem(sessionID: sessionID, turnID: turn)
            }
        }
        startHistoryItemEnrichment(sessionID: sessionID)
    }

    func appendHistoryItemEnrichment(page: HistoryMessagesPage, sessionID: SessionID, isFirstPage: Bool = false) {
        guard page.loadMode == .full, !page.itemContinuations.isEmpty else {
            return
        }
        if var state = historyItemEnrichmentBySessionID[sessionID],
           state.hostScope == appStore.activeHostScope {
            let historyPageOrdinal = isFirstPage ? contextStore.historyOrdinal(sessionID)
                : min(state.oldestHistoryPageOrdinal - 1, contextStore.historyOrdinal(sessionID))
            if isFirstPage { state.firstPageTurns = page.coveredTurns }
            let work = Self.historyItemEnrichmentWork(
                page: page,
                historyPageOrdinal: historyPageOrdinal
            )
            let uniqueWork = work.filter {
                historyItemFailures[sessionID]?[$0.continuation.turnID] == nil
                    && !state.seenPageKeys.contains($0.pageKey)
                    && state.queuedPageKeys.insert($0.pageKey).inserted
            }
            guard !uniqueWork.isEmpty else {
                startHistoryItemEnrichment(sessionID: sessionID)
                return
            }
            state.oldestHistoryPageOrdinal = min(state.oldestHistoryPageOrdinal, historyPageOrdinal)
            if isFirstPage {
                state.pending.insert(contentsOf: uniqueWork, at: 0)
            } else {
                state.pending.append(contentsOf: uniqueWork)
            }
            historyItemEnrichmentBySessionID[sessionID] = state
            startHistoryItemEnrichment(sessionID: sessionID)
            return
        }

        let ordinal = contextStore.historyOrdinal(sessionID)
        let work = Self.historyItemEnrichmentWork(page: page, historyPageOrdinal: ordinal).filter {
            historyItemFailures[sessionID]?[$0.continuation.turnID] == nil
        }
        guard !work.isEmpty else { return }
        historyItemEnrichmentBySessionID[sessionID] = HistoryItemEnrichmentState(
            token: UUID(),
            hostScope: appStore.activeHostScope,
            pending: work,
            inFlight: nil,
            queuedPageKeys: Set(work.map(\.pageKey)),
            oldestHistoryPageOrdinal: ordinal,
            firstPageTurns: isFirstPage || !historySessionsWithAdditionalPages.contains(sessionID) ? page.coveredTurns : [],
            task: nil
        )
        startHistoryItemEnrichment(sessionID: sessionID)
    }

    func pauseHistoryItemEnrichment(sessionID: SessionID) {
        guard var state = historyItemEnrichmentBySessionID[sessionID] else {
            return
        }
        state.task?.cancel()
        // 保持 .enriching，重开同一快照才会复用已成功的页。取消不保证底层 client
        // 立即停止，因此换代 token 阻止迟到响应覆盖已保留的分页进度。
        state.token = UUID()
        state.task = nil
        if let inFlight = state.inFlight {
            state.pending.insert(inFlight, at: 0)
            state.inFlight = nil
        }
        historyItemEnrichmentBySessionID[sessionID] = state
    }

    func resumeHistoryItemEnrichmentIfNeeded(sessionID: SessionID) {
        guard !economyHistorySessions.contains(sessionID) else { return }
        resumeHistoryGapIfNeeded(sessionID: sessionID)
        startHistoryItemEnrichment(sessionID: sessionID)
    }

    private func startHistoryItemEnrichment(sessionID: SessionID) {
        guard selectedSessionID == sessionID || (relatedSessionSocketID == sessionID && relatedSessionSocket != nil),
              var state = historyItemEnrichmentBySessionID[sessionID],
              state.hostScope == appStore.activeHostScope,
              state.task == nil,
              !state.pending.isEmpty else {
            return
        }
        state.token = UUID()
        let token = state.token
        historyItemEnrichmentBySessionID[sessionID] = state
        let defersInitialRequest = isClaudeHistoryItemEnrichment(sessionID: sessionID)
        let task = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { return }
            if defersInitialRequest {
                // 首屏 summary 已经落入 Store。Claude 的大量工具页让出一个调度周期，
                // 先让正文、输入和滚动完成首帧提交，再开始后台补齐。
                await Task.yield()
                guard !Task.isCancelled,
                      self.isCurrentHistoryItemEnrichment(sessionID: sessionID, token: token) else {
                    return
                }
            }
            await self.runHistoryItemEnrichment(sessionID: sessionID, token: token)
        }
        historyItemEnrichmentBySessionID[sessionID]?.task = task
    }

    func cancelHistoryItemEnrichment(sessionID: SessionID) {
        historyItemFailures.removeValue(forKey: sessionID)
        earlierHistoryFailures.remove(sessionID)
        guard let state = historyItemEnrichmentBySessionID.removeValue(forKey: sessionID) else {
            return
        }
        state.task?.cancel()
    }

    func cancelAllHistoryItemEnrichment() {
        historyItemEnrichmentBySessionID.values.forEach { $0.task?.cancel() }
        historyItemEnrichmentBySessionID = [:]
        historyItemFailures = [:]
        earlierHistoryFailures = []
        historyFirstPageMarkers = [:]
        historyGapBoundaries = [:]
        economyHistorySessions = []
    }

    private func runHistoryItemEnrichment(sessionID: SessionID, token: UUID) async {
        let owner = AgyHistoryReadOwner(self, session: sessionsByID[sessionID])
        let client: SessionStoreAPIClient
        do {
            client = try clientFactory()
        } catch {
            finishHistoryItemEnrichment(sessionID: sessionID, token: token, failed: true)
            return
        }

        while !Task.isCancelled {
            guard let work = dequeueHistoryItemEnrichment(sessionID: sessionID, token: token) else {
                finishHistoryItemEnrichment(sessionID: sessionID, token: token, failed: false)
                return
            }
            do {
                let page = try await client.historyTurnItemsPage(
                    sessionID: sessionID,
                    continuation: work.continuation
                )
                guard isCurrentHistoryItemEnrichment(sessionID: sessionID, token: token) else {
                    return
                }
                applyHistoryItemPage(
                    page,
                    work: work,
                    sessionID: sessionID,
                    token: token
                )
            } catch {
                guard !Task.isCancelled,
                      isCurrentHistoryItemEnrichment(sessionID: sessionID, token: token) else { return }
                let rejected = owner?.handleRefusal(error, in: self) == true
                await handleHistoryItemFailure(
                    work: work, error: error, sessionID: sessionID, token: token
                )
                if rejected {
                    finishHistoryItemEnrichment(sessionID: sessionID, token: token, failed: true)
                    return
                }
            }
        }
    }

    private func dequeueHistoryItemEnrichment(
        sessionID: SessionID,
        token: UUID
    ) -> HistoryItemEnrichmentWork? {
        guard var state = historyItemEnrichmentBySessionID[sessionID],
              state.token == token,
              state.hostScope == appStore.activeHostScope,
              !state.pending.isEmpty else {
            return nil
        }
        let work = state.pending.removeFirst()
        state.inFlight = work
        historyItemEnrichmentBySessionID[sessionID] = state
        return work
    }

    private func applyHistoryItemPage(
        _ page: HistoryTurnItemsPage,
        work: HistoryItemEnrichmentWork,
        sessionID: SessionID,
        token: UUID
    ) {
        guard var state = historyItemEnrichmentBySessionID[sessionID], state.token == token else {
            return
        }
        state.inFlight = nil
        state.queuedPageKeys.remove(work.pageKey)
        guard state.seenPageKeys.insert(work.pageKey).inserted else {
            saveHistoryItemFailure(work, state: &state, sessionID: sessionID, restart: true)
            historyItemEnrichmentBySessionID[sessionID] = state
            return
        }
        if !page.subagents.isEmpty || page.plan != nil, state.hostScope == appStore.activeHostScope {
            let position = MemberHistoryPosition(
                page: work.historyPageOrdinal, turn: work.continuation.turnIndex, offset: work.continuation.itemOffset
            )
            var members = page.subagents
            for index in members.indices {
                members[index].historyPosition = position
                members[index].isHistory = true
            }
            var delta = SessionContextSnapshot(sessionID: sessionID, threadID: sessionID, subagents: members)
            delta.progressChanges = [
                TurnProgressUpdate(turnID: work.continuation.turnID, plan: page.plan, members: members,
                                   isHistory: true, isSupplementalPlan: true)
            ]
            contextStore.upsert(delta, fallbackSessionID: sessionID)
        }
        let turnID = work.continuation.turnID
        state.loadedItemIDsByTurnID[turnID, default: []].formUnion(page.itemIDs)
        if let continuation = page.continuation {
            // 每个 Turn 先补一页，再轮转到下一个 Turn，不让极端大 Turn 独占整条 SSH 链路。
            let nextWork = HistoryItemEnrichmentWork(
                continuation: continuation,
                historyPageOrdinal: work.historyPageOrdinal,
                retryCount: 0
            )
            if state.seenPageKeys.contains(nextWork.pageKey) {
                // A→B→A 等 cursor 环路不是分页完成。保留已经加载的内容，但不能把
                // 不完整 Item 集合当作权威快照去删除当前时间线中的消息。
                saveHistoryItemFailure(work, state: &state, sessionID: sessionID, restart: true)
                historyItemEnrichmentBySessionID[sessionID] = state
                return
            } else if state.queuedPageKeys.insert(nextWork.pageKey).inserted {
                state.pending.append(nextWork)
            }
        } else if Self.isCompletedHistoryTurn(work.continuation.turn) {
            state.bufferedAuthoritativeItems[turnID] = state.loadedItemIDsByTurnID.removeValue(forKey: turnID) ?? []
        } else {
            state.loadedItemIDsByTurnID.removeValue(forKey: turnID)
        }
        // 游标结束只表示页已读完，不扩大成功状态才允许权威删除旧 Item 的规则。
        if page.continuation == nil {
            state.bufferedFinishedTurnIDs.insert(turnID)
        }
        state.bufferedPages.append(HistoryItemEnrichmentBufferedPage(
            turnID: turnID,
            historyPageOrdinal: work.historyPageOrdinal,
            turnIndex: work.continuation.turnIndex,
            itemOffset: work.continuation.itemOffset,
            completionRequiredTurnID: Self.shouldWaitForLatestTurnItems(work.continuation)
                ? turnID : nil,
            messages: page.messages
        ))
        // 未读完的最新 Turn 不能占用发布批次，否则旧 Turn 会退化成每页刷新一次时间线。
        let readyPageCount = state.bufferedPages.filter { page in
            page.completionRequiredTurnID.map { state.bufferedFinishedTurnIDs.contains($0) } ?? true
        }.count
        let shouldPublish = !state.didPublish
            || readyPageCount >= historyItemPagesPerPublish(sessionID: sessionID)
            || state.pending.isEmpty
        let publication = shouldPublish ? takeHistoryItemPublication(from: &state) : nil
        historyItemEnrichmentBySessionID[sessionID] = state
        publishHistoryItemPublication(publication, sessionID: sessionID)
    }

    private func handleHistoryItemFailure(
        work: HistoryItemEnrichmentWork,
        error: Error,
        sessionID: SessionID,
        token: UUID
    ) async {
        guard isCurrentHistoryItemEnrichment(sessionID: sessionID, token: token) else { return }
        let failure = historyPolicyFailure(from: error)
        let oversized = failure?.reason == "history_response_too_large"
        var retry: HistoryTurnItemsContinuation?
        if oversized, work.continuation.pageLimit > 1 {
            // 缩页严格递减，与繁忙或网络退避分别计数，避免一次占用就耗掉最后一级。
            retry = work.continuation.withPageLimit(Self.nextHistoryItemPageLimit(below: work.continuation.pageLimit))
        } else if let failure, failure.isGatewayBusy, work.retryCount < 3 {
            let delay = historyPolicyRetryDelay(for: failure)
            recordGlobalHistoryCooldown(error, delay: delay)
            try? await Task.sleep(nanoseconds: delay)
            retry = work.continuation
        } else if let delay = HistoryReadRetry.delay(error, attempt: work.retryCount) {
            try? await Task.sleep(nanoseconds: delay)
            retry = work.continuation
        }
        guard !Task.isCancelled, var state = historyItemEnrichmentBySessionID[sessionID],
              state.token == token, state.hostScope == appStore.activeHostScope else { return }
        state.inFlight = nil
        if let retry {
            state.pending.insert(HistoryItemEnrichmentWork(
                continuation: retry,
                historyPageOrdinal: work.historyPageOrdinal,
                retryCount: oversized ? work.retryCount : work.retryCount + 1
            ), at: 0)
        } else {
            state.queuedPageKeys.remove(work.pageKey)
            saveHistoryItemFailure(work, state: &state, sessionID: sessionID, oversized: oversized)
        }
        historyItemEnrichmentBySessionID[sessionID] = state
    }

    private func finishHistoryItemEnrichment(sessionID: SessionID, token: UUID, failed: Bool) {
        guard var state = historyItemEnrichmentBySessionID[sessionID], state.token == token else {
            return
        }
        if failed {
            for work in state.pending {
                saveHistoryItemFailure(work, state: &state, sessionID: sessionID)
            }
        }
        let publication = takeHistoryItemPublication(from: &state)
        historyItemEnrichmentBySessionID.removeValue(forKey: sessionID)
        publishHistoryItemPublication(publication, sessionID: sessionID)
        // 较早记录的一页缺失不改变首屏的回放基线和下一页的加载模式。
        let incomplete = historyItemFailures[sessionID]?.keys.contains { id in
            state.firstPageTurns.contains(id) || historyFirstPageMarkers[sessionID]?.turns.contains(id) == true
        } ?? false
        guard incomplete else {
            if state.firstPageTurns.isEmpty && historyLoadedQualityBySessionID[sessionID] != .enriching { return }
            historyLoadedQualityBySessionID[sessionID] = .full
            if selectedSessionID == sessionID {
                HostSwitchSignpost.event("conversation_history_ready")
            }
            return
        }
        historyLoadedQualityBySessionID[sessionID] = .summary
        if selectedSessionID == sessionID {
            HostSwitchSignpost.event("conversation_history_summary_ready")
        }
    }

    private func saveHistoryItemFailure(
        _ work: HistoryItemEnrichmentWork, state: inout HistoryItemEnrichmentState, sessionID: SessionID,
        oversized: Bool = false, restart: Bool = false
    ) {
        let page = work.continuation
        let id = page.turnID
        let continuation = restart ? HistoryTurnItemsContinuation(
            turnID: id, turn: page.turn, turnIndex: page.turnIndex, itemOffset: 0, cursor: nil,
            pageLimit: page.pageLimit, threadIsActive: page.threadIsActive, isLatestTurn: page.isLatestTurn,
            hasVisibleUserMessageBefore: false, timestampFallback: page.timestampFallback
        ) : page
        let pending = state.bufferedPages.filter { $0.turnID == id && $0.completionRequiredTurnID != nil }
        state.bufferedPages.removeAll { $0.turnID == id && $0.completionRequiredTurnID != nil }
        historyItemFailures[sessionID, default: [:]][id] = HistoryItemFailure(
            work: HistoryItemEnrichmentWork(
                continuation: continuation, historyPageOrdinal: work.historyPageOrdinal, retryCount: 0
            ),
            buffered: restart ? [] : pending,
            itemIDs: restart ? [] : state.loadedItemIDsByTurnID[id] ?? [],
            seen: restart ? [] : state.seenPageKeys.filter { $0.turnID == id },
            oversized: oversized
        )
    }

    func retryHistoryItem(sessionID: SessionID, turnID: TurnID) {
        guard let failure = historyItemFailures[sessionID]?[turnID],
              selectedSessionID == sessionID || relatedSessionSocketID == sessionID else { return }
        var state = historyItemEnrichmentBySessionID[sessionID] ?? HistoryItemEnrichmentState(
            token: UUID(), hostScope: appStore.activeHostScope, pending: [], inFlight: nil, queuedPageKeys: [],
            oldestHistoryPageOrdinal: failure.work.historyPageOrdinal
        )
        guard state.hostScope == appStore.activeHostScope,
              state.queuedPageKeys.insert(failure.work.pageKey).inserted else { return }
        historyItemFailures[sessionID]?.removeValue(forKey: turnID)
        if historyItemFailures[sessionID]?.isEmpty == true { historyItemFailures.removeValue(forKey: sessionID) }
        if historyFirstPageMarkers[sessionID]?.turns.contains(turnID) == true
            || (historyFirstPageMarkers[sessionID] == nil && failure.work.continuation.isLatestTurn) {
            state.firstPageTurns.insert(turnID)
            historyLoadedQualityBySessionID[sessionID] = .enriching
        }
        state.pending.insert(failure.work, at: 0)
        state.seenPageKeys = state.seenPageKeys.filter { $0.turnID != turnID }.union(failure.seen)
        state.bufferedPages.append(contentsOf: failure.buffered)
        state.loadedItemIDsByTurnID[turnID] = failure.itemIDs
        historyItemEnrichmentBySessionID[sessionID] = state
        startHistoryItemEnrichment(sessionID: sessionID)
    }

    private func isCurrentHistoryItemEnrichment(sessionID: SessionID, token: UUID) -> Bool {
        guard let state = historyItemEnrichmentBySessionID[sessionID] else {
            return false
        }
        return state.token == token && state.hostScope == appStore.activeHostScope
    }

    private static func nextHistoryItemPageLimit(below current: Int) -> Int {
        if current > 20 { return 20 }
        if current > 10 { return 10 }
        return 1
    }

    private func historyItemPagesPerPublish(sessionID: SessionID) -> Int {
        guard let session = sessionsByID[sessionID] else { return 4 }
        // Claude 的工具/MCP transcript 更容易拆成大量 items/list 小页。首个可展示批次立即发布，
        // 后续批量稍大一些，减少 MainActor 上 history merge + timeline projection 的频率；
        // Codex 保持原来的 4 页节奏，避免扩大既有行为面。
        return Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == "claude" ? 8 : 4
    }

    private func isClaudeHistoryItemEnrichment(sessionID: SessionID) -> Bool {
        guard let session = sessionsByID[sessionID] else { return false }
        return Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == "claude"
    }

    private static func historyItemEnrichmentWork(
        page: HistoryMessagesPage,
        historyPageOrdinal: Int
    ) -> [HistoryItemEnrichmentWork] {
        var seenPageKeys = Set<HistoryItemEnrichmentPageKey>()
        return page.itemContinuations.sorted { $0.turnIndex > $1.turnIndex }.compactMap {
            let work = HistoryItemEnrichmentWork(
                continuation: $0,
                historyPageOrdinal: historyPageOrdinal,
                retryCount: 0
            )
            return seenPageKeys.insert(work.pageKey).inserted ? work : nil
        }
    }

    private typealias HistoryItemPublication = (
        messages: [CodexHistoryMessage],
        authoritativeItems: [TurnID: Set<AgentItemID>]
    )

    private func takeHistoryItemPublication(
        from state: inout HistoryItemEnrichmentState
    ) -> HistoryItemPublication? {
        var readyPages: [HistoryItemEnrichmentBufferedPage] = []
        var deferredPages: [HistoryItemEnrichmentBufferedPage] = []
        for page in state.bufferedPages {
            if let turnID = page.completionRequiredTurnID, !state.bufferedFinishedTurnIDs.contains(turnID) {
                deferredPages.append(page)
            } else {
                readyPages.append(page)
            }
        }
        guard !readyPages.isEmpty || !state.bufferedAuthoritativeItems.isEmpty else {
            return nil
        }
        // 最新已完成 Turn 的 summary 没有完整 Item 序号，不能猜测新页在末条回复的哪一侧。
        // 等这个 Turn 的 cursor 真正结束再一起发布；暂停保留缓冲，失败时继续显示首屏摘要。
        // 只发布本批新增页。重放旧页会用冻结的历史快照覆盖已经到达的实时内容，
        // 同时让累计工作量退化为 O(P²)。Reducer 的增量模式只在同一 Turn 内建立顺序。
        let orderedPages = readyPages.sorted { lhs, rhs in
            if lhs.historyPageOrdinal != rhs.historyPageOrdinal {
                return lhs.historyPageOrdinal < rhs.historyPageOrdinal
            }
            if lhs.turnIndex != rhs.turnIndex {
                return lhs.turnIndex < rhs.turnIndex
            }
            return lhs.itemOffset < rhs.itemOffset
        }
        let publication = (
            messages: orderedPages.flatMap(\.messages),
            authoritativeItems: state.bufferedAuthoritativeItems
        )
        state.bufferedPages = deferredPages
        state.bufferedAuthoritativeItems = [:]
        state.bufferedFinishedTurnIDs = []
        state.didPublish = true
        return publication
    }

    private func publishHistoryItemPublication(
        _ publication: HistoryItemPublication?,
        sessionID: SessionID
    ) {
        guard let publication else {
            return
        }
        // summary 文案已经首屏显示。已满足顺序条件的 Item 页按 Provider 合批，
        // 避免每个 SSH 响应都触发时间线投影和 List diff。
        HostSwitchSignpost.begin(
            "conversation_history_merge",
            metadata: "messages=\(publication.messages.count) authoritative_turns=\(publication.authoritativeItems.count)"
        )
        defer {
            HostSwitchSignpost.end(
                "conversation_history_merge",
                metadata: "messages=\(publication.messages.count)"
            )
        }
        conversationStore.setHistory(
            publication.messages,
            sessionID: sessionID,
            authoritativeCompletedTurnItems: publication.authoritativeItems,
            timelineMutationKind: .enrichment
        )
        // 只有本次首屏的最新一轮才可更新可读回复，较早回合的补页不参与。
        if let latest = historyReadEvidenceBySessionID[sessionID]?.latestTurn, latest.lifecycle == .completed,
           publication.authoritativeItems[latest.id] != nil || publication.messages.contains(where: { $0.turnID == latest.id }) {
            recordHistoryReadEvidence(publication.messages, sessionID: sessionID, latestTurn: latest)
        }
    }

    private static func shouldWaitForLatestTurnItems(_ continuation: HistoryTurnItemsContinuation) -> Bool {
        guard continuation.isLatestTurn else { return false }
        let turn = continuation.turn
        let raw = turn["status"]?.stringValue
            ?? turn["status"]?.objectValue?["type"]?.stringValue
            ?? turn["status"]?.objectValue?["status"]?.stringValue
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "active", "running", "inprogress", "in_progress", "waiting_for_approval", "waiting_for_input":
            return false
        case "failed", "failure", "systemerror", "system_error", "interrupted", "cancelled", "canceled", "aborted":
            // 失败和取消也已结束；缺少完成时间不能让部分过程页越过末条摘要。
            return true
        default:
            break
        }
        if isCompletedHistoryTurn(turn) { return true }
        // 与历史投影兼容相同完成时间字段；显式运行态始终即时发布，不能被 updatedAt 冻结。
        return ["completedAt", "completed_at", "updatedAt", "updated_at", "finishedAt", "finished_at"].contains { key in
            guard let rawDate = turn[key]?.stringValue else { return false }
            return CodexAppServerSessionRuntime.date(from: rawDate) != nil
        }
    }

    private static func isCompletedHistoryTurn(_ turn: [String: CodexAppServerJSONValue]) -> Bool {
        let raw = turn["status"]?.stringValue
            ?? turn["status"]?.objectValue?["type"]?.stringValue
            ?? turn["status"]?.objectValue?["status"]?.stringValue
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "completed", "complete", "succeeded", "success":
            return true
        default:
            return false
        }
    }
}
