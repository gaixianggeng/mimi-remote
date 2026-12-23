import Foundation

extension HistoryMessagesPage {
    /// 判断刷新后的首屏是否仍接得上原窗口。实时事件可能已经写入正文，不能用整个时间线判断。
    var historyMarkers: Set<String> {
        var keys = Set(messages.map { "message:" + $0.id })
        keys.formUnion(coveredTurns.map { "turn:" + $0 })
        return keys
    }

    var coveredTurns: Set<TurnID> {
        var ids = Set(turnStates.map(\.id))
        ids.formUnion(messages.compactMap(\.turnID))
        ids.formUnion(itemContinuations.map(\.turnID))
        ids.formUnion(authoritativeCompletedTurnItems.keys)
        ids.remove("")
        return ids
    }
}

extension SessionStore {
    /// 离线新增超过一屏，最上面已经有旧正文。自动沿新游标回填两个窗口之间的缺口；
    /// 命中原窗口后即停。一次只调度一页，下一页由成功提交触发，切主机或换代立即失效。
    func resumeHistoryGapIfNeeded(sessionID: SessionID) {
        guard historyGapBoundaries[sessionID] != nil,
              let cursor = historyPreviousCursorBySessionID[sessionID],
              selectedSessionID == sessionID, !earlierHistoryFailures.contains(sessionID) else { return }
        let host = appStore.activeHostScope
        let generation = historyLoadJobTokenBySessionID[sessionID]
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.appStore.activeHostScope == host, self.selectedSessionID == sessionID,
                  self.historyGapBoundaries[sessionID] != nil,
                  self.historyLoadJobTokenBySessionID[sessionID] == generation,
                  self.historyPreviousCursorBySessionID[sessionID] == cursor,
                  !self.earlierHistoryFailures.contains(sessionID) else { return }
            await self.loadEarlierHistory(sessionID: sessionID)
        }
    }

    /// full 是客户端希望得到的内容。线上分页先请求 summary，再读取各轮明细。
    /// 只缩实际发送的轮数，继续使用原 cursor 和 full 模式，不能切到默认 15 轮的 economy。
    func readHistoryWindow(
        client: SessionStoreAPIClient,
        sessionID: SessionID,
        before: String?,
        limit: Int,
        mode: HistoryMessagesPage.LoadMode,
        retryTransport: Bool = true,
        isCurrent: () -> Bool
    ) async throws -> HistoryMessagesPage {
        var requested = limit
        var attempts = 0
        while true {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            do {
                return try await client.messagesPage(
                    sessionID: sessionID, before: before, limit: requested, loadMode: mode
                )
            } catch {
                guard isCurrent(), !Task.isCancelled else { throw CancellationError() }
                let failure = historyPolicyFailure(from: error)
                if mode == .full, failure?.reason == "history_response_too_large",
                   failure?.method == "thread/turns/list",
                   failure?.itemsView == "summary" || (before != nil && failure?.itemsView == "full"),
                   let smaller = nextFullTurnPageLimit(below: min(requested, fullHistoryTurnPageLadder.first ?? 10)) {
                    requested = smaller
                    continue
                }
                // 首屏繁忙由共享 job 的策略层退避，避免重复消耗重试次数。
                let delay: UInt64
                if before != nil, let failure, failure.isGatewayBusy, attempts < historyPolicyBusyRetryLimit {
                    delay = historyPolicyRetryDelay(for: failure)
                    recordGlobalHistoryCooldown(error, delay: delay)
                } else if retryTransport, let retry = HistoryReadRetry.delay(error, attempt: attempts) {
                    delay = retry
                } else {
                    throw error
                }
                attempts += 1
                try await Task.sleep(nanoseconds: delay)
            }
        }
    }
}
