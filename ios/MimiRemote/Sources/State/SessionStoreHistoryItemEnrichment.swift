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

struct HistoryItemEnrichmentBufferedPage {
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
    var didFail = false
    var task: Task<Void, Never>?
}

@MainActor
extension SessionStore {
    func ingestMemberHistory(_ context: SessionContextSnapshot?, sessionID: SessionID, earlier: Bool) {
        let page = contextStore.prepareHistory(context, parent: sessionID, earlier: earlier)
        ingestHistoryContext(page, fallbackSessionID: sessionID)
        if !earlier, let page {
            if let session = sessionsByID[sessionID],
               page.subagents.contains(where: { $0.parentThreadID == sessionID }) {
                appStore.memberIndex.didRefreshMembers(in: session)
            }
            refreshHarnessMembers(for: page, fallbackSessionID: sessionID)
        }
    }

    func replaceHistoryItemEnrichment(page: HistoryMessagesPage, sessionID: SessionID) {
        cancelHistoryItemEnrichment(sessionID: sessionID)
        appendHistoryItemEnrichment(page: page, sessionID: sessionID)
    }

    func appendHistoryItemEnrichment(page: HistoryMessagesPage, sessionID: SessionID) {
        guard page.loadMode == .full, !page.itemContinuations.isEmpty else {
            return
        }
        if var state = historyItemEnrichmentBySessionID[sessionID],
           state.hostScope == appStore.activeHostScope {
            let historyPageOrdinal = min(state.oldestHistoryPageOrdinal - 1, contextStore.historyOrdinal(sessionID))
            let work = Self.historyItemEnrichmentWork(
                page: page,
                historyPageOrdinal: historyPageOrdinal
            )
            let uniqueWork = work.filter {
                !state.seenPageKeys.contains($0.pageKey)
                    && state.queuedPageKeys.insert($0.pageKey).inserted
            }
            guard !uniqueWork.isEmpty else {
                startHistoryItemEnrichment(sessionID: sessionID)
                return
            }
            state.oldestHistoryPageOrdinal = historyPageOrdinal
            state.pending.append(contentsOf: uniqueWork)
            historyItemEnrichmentBySessionID[sessionID] = state
            startHistoryItemEnrichment(sessionID: sessionID)
            return
        }

        let ordinal = contextStore.historyOrdinal(sessionID)
        let work = Self.historyItemEnrichmentWork(page: page, historyPageOrdinal: ordinal)
        historyItemEnrichmentBySessionID[sessionID] = HistoryItemEnrichmentState(
            token: UUID(),
            hostScope: appStore.activeHostScope,
            pending: work,
            inFlight: nil,
            queuedPageKeys: Set(work.map(\.pageKey)),
            oldestHistoryPageOrdinal: ordinal,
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
        guard let state = historyItemEnrichmentBySessionID.removeValue(forKey: sessionID) else {
            return
        }
        state.task?.cancel()
    }

    func cancelAllHistoryItemEnrichment() {
        historyItemEnrichmentBySessionID.values.forEach { $0.task?.cancel() }
        historyItemEnrichmentBySessionID = [:]
    }

    private func runHistoryItemEnrichment(sessionID: SessionID, token: UUID) async {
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
            } catch is CancellationError {
                return
            } catch {
                guard await retryHistoryItemEnrichmentIfPossible(
                    work: work,
                    error: error,
                    sessionID: sessionID,
                    token: token
                ) else {
                    markHistoryItemEnrichmentFailed(work: work, sessionID: sessionID, token: token)
                    continue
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
            state.didFail = true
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
                state.didFail = true
                state.loadedItemIDsByTurnID.removeValue(forKey: turnID)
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

    private func retryHistoryItemEnrichmentIfPossible(
        work: HistoryItemEnrichmentWork,
        error: Error,
        sessionID: SessionID,
        token: UUID
    ) async -> Bool {
        guard isCurrentHistoryItemEnrichment(sessionID: sessionID, token: token),
              let failure = historyPolicyFailure(from: error) else { return false }
        let delay = failure.retryAfterNanoseconds ?? historyPolicyRetryFallbackNanoseconds
        recordGlobalHistoryCooldown(error, delay: delay)
        guard work.retryCount < 3 else { return false }
        var continuation = work.continuation
        if failure.reason == "history_response_too_large", continuation.pageLimit > 1 {
            continuation = continuation.withPageLimit(Self.nextHistoryItemPageLimit(below: continuation.pageLimit))
        } else if failure.reason == "history_budget_limited" {
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else {
                return false
            }
        } else {
            return false
        }
        guard var state = historyItemEnrichmentBySessionID[sessionID], state.token == token else {
            return false
        }
        state.inFlight = nil
        state.pending.insert(
            HistoryItemEnrichmentWork(
                continuation: continuation,
                historyPageOrdinal: work.historyPageOrdinal,
                retryCount: work.retryCount + 1
            ),
            at: 0
        )
        historyItemEnrichmentBySessionID[sessionID] = state
        return true
    }

    private func markHistoryItemEnrichmentFailed(
        work: HistoryItemEnrichmentWork,
        sessionID: SessionID,
        token: UUID
    ) {
        guard var state = historyItemEnrichmentBySessionID[sessionID], state.token == token else {
            return
        }
        state.inFlight = nil
        state.queuedPageKeys.remove(work.pageKey)
        state.didFail = true
        historyItemEnrichmentBySessionID[sessionID] = state
    }

    private func finishHistoryItemEnrichment(sessionID: SessionID, token: UUID, failed: Bool) {
        guard var state = historyItemEnrichmentBySessionID[sessionID], state.token == token else {
            return
        }
        let publication = takeHistoryItemPublication(from: &state)
        historyItemEnrichmentBySessionID.removeValue(forKey: sessionID)
        publishHistoryItemPublication(publication, sessionID: sessionID)
        guard failed || state.didFail else {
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
        setHistoryLoadNotice(
            sessionID: sessionID,
            kind: .summaryLoaded,
            message: CodexAppServerSessionRuntime.economyHistoryNotice
        )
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
