import Foundation

struct HistoryWindowMarkers {
    let messages: Set<MessageID>
    let turns: Set<TurnID>
    var piBranchID: String?

    var isEmpty: Bool { messages.isEmpty && turns.isEmpty }

    func isDisjoint(with other: Self) -> Bool {
        turns.isDisjoint(with: other.turns) && messages.isDisjoint(with: other.messages)
    }
}

/// 补页沿新游标往回读，旧窗口的分页进度只在确认接回同一上下文后复用。
struct HistoryGap {
    struct Checkpoint {
        let cursor: String?
        let seenCursors: Set<String>
    }

    let original: HistoryWindowMarkers
    let checkpoint: Checkpoint?
    var newerTurns: Set<TurnID>
}

extension HistoryMessagesPage {
    /// 实时事件可能已经写入正文，不能用整个时间线判断新旧首屏是否相交。
    var historyMarkers: HistoryWindowMarkers {
        HistoryWindowMarkers(messages: Set(messages.map(\.id)), turns: coveredTurns, piBranchID: piBranchID)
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
    func historyPagingMode(sessionID: SessionID) -> HistoryMessagesPage.LoadMode {
        if economyHistorySessions.contains(sessionID) { return .economy }
        // 不支持明细的旧端只读摘要。单轮明细失败也会降为 summary，但完整读取仍可继续。
        if historyLoadedQualityBySessionID[sessionID] == .summary, historyItemFailures[sessionID] == nil {
            return .economy
        }
        return .full
    }

    /// 补页或刷新可能比上次缩小的首屏更宽。跨过该首屏时，新增的前缀仍在
    /// 更早的窗口之后，必须沿未补完的缺口找到最近的、不与本页重叠的下界。
    func historyPageAnchors(
        _ page: HistoryMessagesPage, sessionID: SessionID, firstPage: Bool
    ) -> ConversationTimelineReducer.PageAnchors? {
        guard !page.resetsPaginationContext, page.loadMode == .full else { return nil }
        let markers = page.historyMarkers
        if firstPage {
            guard page.hasMoreBefore, !markers.turns.isEmpty,
                  let previous = historyFirstPageMarkers[sessionID], !previous.turns.isEmpty else { return nil }
            if previous.isDisjoint(with: markers) {
                return .init(olderTurns: previous.turns, newerTurns: [])
            }
        }
        guard let gaps = historyGapBoundaries[sessionID], let current = gaps.last else { return nil }
        let lower = gaps.last { $0.original.isDisjoint(with: markers) }
        return .init(olderTurns: lower?.original.turns ?? [], newerTurns: firstPage ? [] : current.newerTurns)
    }

    func advanceHistoryGap(sessionID: SessionID, page: HistoryMessagesPage, firstPage: Bool) {
        guard let gaps = historyGapBoundaries[sessionID], let gap = gaps.last else { return }
        guard canLoadEarlierHistory(sessionID: sessionID) else {
            historyGapBoundaries.removeValue(forKey: sessionID)
            return
        }
        if !gap.original.isDisjoint(with: page.historyMarkers) {
            if let checkpoint = gap.checkpoint {
                historyPreviousCursorBySessionID[sessionID] = checkpoint.cursor
                historyHasMoreBeforeBySessionID[sessionID] = checkpoint.cursor != nil
                historySeenPreviousCursorsBySessionID[sessionID] = checkpoint.seenCursors
            }
            guard gaps.count > 1, canLoadEarlierHistory(sessionID: sessionID) else {
                historyGapBoundaries.removeValue(forKey: sessionID)
                return
            }
            historyGapBoundaries[sessionID]?.removeLast()
        } else if !page.messages.isEmpty, !firstPage || !historySessionsWithAdditionalPages.contains(sessionID) {
            // 刷新若沿用深层游标，锚点也保持不动。改用新首屏游标时两者必须一起更新。
            historyGapBoundaries[sessionID]?[gaps.count - 1].newerTurns = page.coveredTurns
        }
        resumeHistoryGapIfNeeded(sessionID: sessionID)
    }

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
                let page = try await client.messagesPage(
                    sessionID: sessionID, before: before, limit: requested, loadMode: mode
                )
                if before != nil, let branch = page.piBranchID, isCurrent(),
                   branch != historyFirstPageMarkers[sessionID]?.piBranchID {
                    piBranchChanged(sessionID: sessionID)
                    throw CancellationError()
                }
                return page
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
