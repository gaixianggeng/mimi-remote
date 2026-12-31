import Foundation

// A second recovery can finish ahead of the first one. The last waiter
// only wakes an already approved retry, never one from an obsolete path.
struct QueuedHistoryChecks {
    // 独立于列表里的运行标记。历史能先于列表确认队列前面仍有回合在运行。
    var runningTurnBySessionID: [SessionID: TurnID] = [:]
    private var active: [UUID: Set<ClientMessageID>] = [:]
    private var ready: [SessionID: (id: ClientMessageID, generation: Int)] = [:]

    mutating func begin(_ ids: Set<ClientMessageID>) -> UUID {
        let token = UUID()
        active[token] = ids
        return token
    }

    func contains(_ id: ClientMessageID) -> Bool {
        active.values.contains { $0.contains(id) }
    }

    mutating func deferRetryIfNeeded(
        sessionID: SessionID, item: QueuedTurnEntry?, path: Int, excluding token: UUID
    ) {
        guard let item, item.dispatchState == .waiting, item.acceptsDeliveryProof,
              active.contains(where: { $0.key != token && $0.value.contains(item.id) }) else { return }
        ready[sessionID] = (item.id, path)
    }

    mutating func end(_ token: UUID, sessionID: SessionID, path: Int) -> ClientMessageID? {
        guard active.removeValue(forKey: token) != nil,
              let retry = ready[sessionID], !contains(retry.id) else { return nil }
        ready.removeValue(forKey: sessionID)
        return retry.generation == path ? retry.id : nil
    }
}

// Failure to persist a delivery cannot turn a known receipt into an
// unsent draft. A queue/add ACK without a start remains a server barrier.
struct QueuedDeliveryEvidence {
    var delivered = Set<ClientMessageID>()
    var started = Set<ClientMessageID>()
    var submissions: [ClientMessageID: String] = [:]
    // A direct turn/start may still return an authoritative terminal or
    // superseded result. Keep that FIFO barrier until the RPC resolves.
    var directStart: ClientMessageID?

    var isEmpty: Bool {
        delivered.isEmpty && started.isEmpty && submissions.isEmpty && directStart == nil
    }

    func contains(_ id: ClientMessageID) -> Bool {
        delivered.contains(id) || submissions[id] != nil || directStart == id
    }

    mutating func retain(_ ids: Set<ClientMessageID>, permissions: Set<ClientMessageID>) {
        if let directStart, !ids.contains(directStart) { self.directStart = nil }
        delivered.formIntersection(ids)
        started.formIntersection(permissions)
        submissions = submissions.filter { ids.contains($0.key) }
    }
}

extension SessionStore {
    func applyQueuedTurnStart(sessionID: SessionID, clientMessageID: ClientMessageID?) {
        guard let clientMessageID else { return }
        let proven = queuedRunningTurnsBySessionID[sessionID]?.contains {
            $0.id == clientMessageID && $0.dispatchState != .dispatching && $0.acceptsDeliveryProof
        } == true
        _ = applyQueueHistoryEvidence(
            sessionID: sessionID, deliveredIDs: proven ? [clientMessageID] : [],
            permissionStartIDs: [clientMessageID]
        )
    }

    func isCheckingQueuedDelivery(_ entry: QueuedTurnEntry) -> Bool {
        entry.acceptsDeliveryProof && pendingQueueHistoryChecks.contains(entry.id)
    }

    static func deliveredQueueIDs(in messages: [CodexHistoryMessage]) -> Set<ClientMessageID> {
        Set(messages.compactMap { $0.role == "user" ? $0.clientMessageID : nil })
    }

    // 仅首屏能说明最新回合。旧页可以证明某条消息已送达，不能证明现在已空闲。
    private func observeQueueHistory(_ states: [HistoryTurnState], sessionID: SessionID) -> TurnID? {
        guard let latest = states.last, let queue = queuedRunningTurnsBySessionID[sessionID],
              let session = sessionsByID[sessionID], canUseQueuedSessionIndex(session) else { return nil }

        if latest.lifecycle == .inProgress {
            // 新的实时 started 优先于先前请求返回的历史页。若历史本身包含这个回合
            // 的终态和下一轮运行态，则后者仍须阻止派发。
            let live = session.activeTurnID ?? queuedTurnStartedIDBySessionID[sessionID]
            if let live, live != latest.id,
               !states.contains(where: { $0.id == live && $0.lifecycle.isTerminal }) { return nil }
            if conversationStore.turnLifecycle(sessionID: sessionID, turnID: latest.id)?.isTerminal != true {
                pendingQueueHistoryChecks.runningTurnBySessionID[sessionID] = latest.id
            }
            return nil
        }

        let terminal = states.reversed().prefix { $0.lifecycle.isTerminal }
        let running = pendingQueueHistoryChecks.runningTurnBySessionID[sessionID]
        if let running, terminal.contains(where: { $0.id == running }) {
            pendingQueueHistoryChecks.runningTurnBySessionID[sessionID] = nil
        }
        guard session.activeTurnID == nil, !session.isRunning,
              pendingQueueHistoryChecks.runningTurnBySessionID[sessionID] == nil else { return nil }
        let barrier = queue.first { $0.dispatchState == .waiting && $0.waitsForAcceptedTurnStart == true }
        guard let expected = barrier?.expectedTurnID ?? running,
              terminal.contains(where: { $0.id == expected }) else { return nil }
        return expected
    }

    func reconcilePendingPermissionTurnBoundaries(
        sessionID: SessionID,
        historyMessages: [CodexHistoryMessage],
        latestTurnStates: [HistoryTurnState] = []
    ) {
        let head = queuedRunningTurnsBySessionID[sessionID]?.first?.id
        let boundary = pendingPermissionTurnBoundary(for: sessionID)?.clientMessageID
        guard head != nil || boundary != nil, isCurrentQueueProfile else { return }
        let completed = observeQueueHistory(latestTurnStates, sessionID: sessionID)
        guard applyQueueHistoryEvidence(
            sessionID: sessionID, deliveredIDs: Self.deliveredQueueIDs(in: historyMessages),
            latestTurnStates: latestTurnStates,
            permissionStartIDs: Self.permissionStartClientMessageIDs(in: historyMessages)
        ) else { return }
        if let completed {
            reconcileQueuedTurnsAfterTurnCompletion(sessionID: sessionID, completedTurnID: completed)
            return
        }
        let headChanged = head != queuedRunningTurnsBySessionID[sessionID]?.first?.id
        let boundaryChanged = boundary != pendingPermissionTurnBoundary(for: sessionID)?.clientMessageID
        if (headChanged || boundaryChanged),
           serverQueueDeliveryActive(sessionID: sessionID) || sessionsByID[sessionID]?.activeTurnID == nil {
            dispatchNextQueuedRunningTurnIfIdle(sessionID: sessionID)
            stopQueuedSessionMonitoringIfIdle(sessionID: sessionID)
        }
    }

    // A history page can retire several items. Persist every matching
    // delivery and the proven FIFO permissions before advancing the queue.
    func applyQueueHistoryEvidence(
        sessionID: SessionID,
        deliveredIDs: Set<ClientMessageID>,
        latestTurnStates: [HistoryTurnState] = [],
        startedTurnIDs: Set<TurnID> = [],
        permissionStartIDs: Set<ClientMessageID> = []
    ) -> Bool {
        var queue = queuedRunningTurnsBySessionID[sessionID] ?? []
        let head = queue.first
        // A user history message needs both IDs here. turnStarted already
        // proves a real start. Never infer one from an assistant or a draft.
        if let head, head.dispatchState == .dispatching, head.lastAttemptAt != nil,
           head.serverSubmissionID == nil, permissionStartIDs.contains(head.id),
           queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID] == nil {
            unpersistedQueueReceipts[sessionID, default: .init()].directStart = head.id
        }
        let pending = unpersistedQueueReceipts[sessionID] ?? QueuedDeliveryEvidence()
        let proven = deliveredIDs.union(pending.delivered)
        let starts = permissionStartIDs.union(pending.started)
        let inFlight = queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID]
        var removed = Set<ClientMessageID>()
        queue.removeAll { item in
            guard proven.contains(item.id),
                  item.acceptsDeliveryProof || (item.dispatchState == .dispatching
                    && (pending.delivered.contains(item.id) || inFlight == item.id))
            else { return false }
            removed.insert(item.id)
            return true
        }
        // 同一首屏确认 A 已结束且 B 正在运行时，把等待条件随回执一起持久化。
        // 下一页可能只剩 B 的终态，重启后也不应继续等 A 或趁列表空闲抢发。
        let running = pendingQueueHistoryChecks.runningTurnBySessionID[sessionID]
        let successor = latestTurnStates.last?.lifecycle == .inProgress && latestTurnStates.last?.id == running
            ? running : nil
        var changed = !removed.isEmpty
        for index in queue.indices {
            let item = queue[index]
            if let submission = pending.submissions[item.id], item.retryState != .edited {
                queue[index].dispatchState = .dispatching
                queue[index].serverSubmissionID = submission
                queue[index].lastError = nil
                changed = true
            } else if item.dispatchState == .waiting, item.waitsForAcceptedTurnStart == true,
                      let accepted = item.expectedTurnID {
                if let successor, successor != accepted,
                   latestTurnStates.last(where: { $0.id == accepted })?.lifecycle.isTerminal == true {
                    queue[index].expectedTurnID = successor
                    queue[index].blockedCompletionID = accepted
                    changed = true
                } else if startedTurnIDs.contains(accepted) {
                    queue[index].waitsForAcceptedTurnStart = nil
                    queue[index].blockedCompletionID = nil
                    changed = true
                }
            }
        }
        let canAdvance = matchingPermissionBoundary(sessionID: sessionID, startedIDs: starts) != nil
        guard changed || canAdvance else { return true }
        var advanced: PendingPermissionTurnBoundary?
        guard mutateAndPersistQueuedTurns({
            if changed { setQueuedTurns(queue, sessionID: sessionID) }
            while let boundary = matchingPermissionBoundary(sessionID: sessionID, startedIDs: starts) {
                consumePermissionBoundary(boundary)
                advanced = boundary
            }
        }) else {
            var retry = pending
            retry.delivered.formUnion(removed)
            let permissions = pendingPermissionTurnBoundariesBySessionID[sessionID] ?? []
            retry.started.formUnion(permissions.lazy.map(\.clientMessageID).filter(starts.contains))
            if !retry.isEmpty { unpersistedQueueReceipts[sessionID] = retry }
            return false
        }
        if let id = pending.directStart, queue.contains(where: { $0.id == id }) {
            unpersistedQueueReceipts[sessionID] = QueuedDeliveryEvidence(directStart: id)
        } else {
            unpersistedQueueReceipts[sessionID] = nil
        }
        if let advanced { didSatisfyPermissionBoundary(advanced) }
        if let head, removed.contains(head.id) {
            if inFlight == head.id {
                queuedServerSubmissionStartedBeforeOutcomeClientMessageIDs.insert(head.id)
            } else if inFlight == nil, head.serverSubmissionID != nil
                        || (head.dispatchState == .dispatching && serverQueueDeliveryActive(sessionID: sessionID)) {
                queuedTurnAwaitingStartSessionIDs.remove(sessionID)
                queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: sessionID)
            }
        }
        return true
    }

    // A late transport failure cannot undo an exact start already observed.
    // Flush the receipt before letting any later item leave the queue.
    func finishObservedQueueStart(sessionID: SessionID, id: ClientMessageID) -> Bool {
        guard var evidence = unpersistedQueueReceipts[sessionID], evidence.directStart == id else { return false }
        evidence.directStart = nil
        evidence.delivered.insert(id)
        unpersistedQueueReceipts[sessionID] = evidence
        queuedGuidanceDispatchClientMessageIDs.remove(id)
        if applyQueueHistoryEvidence(sessionID: sessionID, deliveredIDs: []) {
            conversationStore.updateSendStatus(clientMessageID: id, sessionID: sessionID, status: .sent)
            conversationStore.compactTurnPayloadAfterSendAccepted(clientMessageID: id, sessionID: sessionID)
        }
        return true
    }

    // 预览把运行态降为 idle。点读只能补上明确的活动回合，不能确认目录、写入能力或空闲。
    private func bindQueuedPreviewTurn(
        _ preview: AgentSession, detail: AgentSession, queue: [QueuedTurnEntry]
    ) {
        guard detail.id == preview.id, detail.projectID == preview.projectID,
              SessionIndexStore.isSession(detail, inRuntime: preview.runtimeProvider ?? preview.source),
              let workspace = workspacesByID[preview.projectID],
              matchesSessionIndexDirectory(preview.dir, workspace.path),
              matchesSessionIndexDirectory(detail.dir, workspace.path),
              detail.cwdMissing != true, detail.isRunning,
              let turnID = detail.activeTurnID, !turnID.isEmpty else { return }
        var updated = queue
        var changed = false
        for index in updated.indices where updated[index].dispatchState == .waiting
            && updated[index].waitsForAcceptedTurnStart != true && updated[index].expectedTurnID != turnID {
            updated[index].expectedTurnID = turnID
            changed = true
        }
        if changed {
            mutateAndPersistQueuedTurns { setQueuedTurns(updated, sessionID: preview.id) }
        }
    }

    func reconcilePersistedQueuedTurns(only sessionIDs: Set<SessionID>? = nil) async {
        guard !Task.isCancelled else { return }
        retryQueuedTurnRestoreIfNeeded()
        guard !queuedRunningTurnsBySessionID.isEmpty, isCurrentQueueProfile,
              connectionTermination == nil,
              !appStore.requiresRePairing,
              !isNetworkUnavailable
        else {
            return
        }
        let hostScope = appStore.activeHostScope
        let queueProfileID = currentQueuedTurnProfileID
        let pathGeneration = networkPathGeneration
        func sameOwner() -> Bool {
            appStore.activeHostScope == hostScope && currentQueuedTurnProfileID == queueProfileID
        }
        func isCurrentRecovery() -> Bool {
            sameOwner() && !Task.isCancelled && pathGeneration == networkPathGeneration
                && connectionTermination == nil && !appStore.requiresRePairing && !isNetworkUnavailable
        }
        let client: any SessionStoreAPIClient
        do {
            client = try clientFactory()
        } catch {
            return
        }

        // 每个有待发项的 thread 只做一次有界快照/历史核对。这里宁可要求用户确认重试，
        // 也不在 client_message_id 是否已落库不明确时盲目重放。
        for sessionID in Array(queuedRunningTurnsBySessionID.keys) {
            guard isCurrentRecovery() else { return }
            guard queuedRunningTurnsBySessionID[sessionID]?.isEmpty == false else { continue }
            if let sessionIDs {
                // 预览确认只唤醒仍存在的行。前一项核对期间，用户可能已经移除后一项目录。
                guard sessionIDs.contains(sessionID), let live = sessionsByID[sessionID],
                      canUseQueuedSessionIndex(live) else { continue }
            }
            if sessionsByID[sessionID]?.cwdMissing != true {
                queuedPreviewRecoveryIDs.remove(sessionID)
            }
            guard !invalidatedSessionPreviewIDs.contains(sessionID) else { continue }
            if isCachedPreviewSession(sessionID) {
                guard let preview = sessionsByID[sessionID], currentSessionMatchingPreview(preview) != nil,
                      !deferredGlobalRevocations(for: hostScope).contains(sessionID),
                      let queue = queuedRunningTurnsBySessionID[sessionID] else { continue }
                let response = try? await client.session(id: sessionID, afterSeq: replayWatermark(for: sessionID))
                guard isCurrentRecovery() else { return }
                guard preview.sessionIndexPreviewOrigin == sessionIndexPreviewOrigin,
                      currentSessionMatchingPreview(preview) != nil,
                      !deferredGlobalRevocations(for: hostScope).contains(sessionID),
                      queuedRunningTurnsBySessionID[sessionID] == queue else { continue }
                if isCachedPreviewSession(sessionID) {
                    if let response {
                        bindQueuedPreviewTurn(preview, detail: response.session, queue: queue)
                    }
                    continue
                }
                // 点读期间已到达联机页，只使用当前索引。
            }
            if sessionsByID[sessionID] == nil {
                do {
                    let response = try await client.session(id: sessionID, afterSeq: replayWatermark(for: sessionID))
                    guard isCurrentRecovery() else { return }
                    guard queuedRunningTurnsBySessionID[sessionID]?.isEmpty == false else { continue }
                    // A newer session event or list refresh can arrive while the request is pending.
                    if sessionsByID[sessionID] == nil {
                        upsert(session(response.session, in: nil))
                    }
                } catch {
                    continue
                }
            }

            let currentQueue = queuedRunningTurnsBySessionID[sessionID] ?? []
            let queuedClientMessageIDs = Set(currentQueue.map(\.clientMessageID))
            let reconcilableIDs = Set(currentQueue.lazy.filter(\.acceptsDeliveryProof).map(\.id))
            let hasPersistedAcceptedStartBarrier = currentQueue.contains {
                $0.dispatchState == .waiting && $0.waitsForAcceptedTurnStart == true
            }
            let orphanPermissionIDs = Set(
                (pendingPermissionTurnBoundariesBySessionID[sessionID] ?? []).lazy
                    .map(\.clientMessageID)
                    .filter { !queuedClientMessageIDs.contains($0) }
            )
            let acceptedTurnIDs = Set(currentQueue.compactMap { item in
                item.dispatchState == .waiting && item.waitsForAcceptedTurnStart == true ? item.expectedTurnID : nil
            })
            if !reconcilableIDs.isEmpty || !orphanPermissionIDs.isEmpty || hasPersistedAcceptedStartBarrier
                || pendingQueueHistoryChecks.runningTurnBySessionID[sessionID] != nil {
                // Concurrent first-page refreshes, turn completions and user
                // retries must wait for all outstanding checks of this ID.
                let check = pendingQueueHistoryChecks.begin(reconcilableIDs)
                defer {
                    if let retry = pendingQueueHistoryChecks.end(
                        check, sessionID: sessionID, path: networkPathGeneration
                    ), sameOwner(), connectionTermination == nil, !isNetworkUnavailable, !appStore.requiresRePairing,
                       queuedRunningTurnsBySessionID[sessionID]?.first?.id == retry {
                        dispatchNextQueuedRunningTurnIfIdle(sessionID: sessionID)
                    }
                }
                var deliveredIDs = Set<ClientMessageID>()
                var latestTurnStates: [HistoryTurnState] = []
                var startedTurnIDs = Set<TurnID>()
                var permissionStartIDs = Set<ClientMessageID>()
                var before: String?
                var seenCursors = Set<String>()
                while true {
                    let result = try? await client.messagesPage(
                        sessionID: sessionID,
                        before: before,
                        limit: 60,
                        loadMode: .full
                    )
                    guard sameOwner() else { return }
                    guard let page = result else { break }
                    deliveredIDs.formUnion(
                        Self.deliveredQueueIDs(in: page.messages).intersection(reconcilableIDs)
                    )
                    // A receipt for this exact message still counts on the same host.
                    // A previous network path cannot release a barrier or start a new send.
                    guard isCurrentRecovery() else { break }
                    if before == nil { latestTurnStates = page.authoritativeQueueTurnStates }
                    startedTurnIDs.formUnion(page.messages.compactMap { message -> TurnID? in
                        guard let turnID = message.turnID?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                              !turnID.isEmpty else { return nil }
                        return turnID
                    })
                    permissionStartIDs.formUnion(Self.permissionStartClientMessageIDs(in: page.messages))

                    // 早期收据、权限 started 和已接受回合都可能早于最近一页。
                    // 最新页上先见到的证明也要保留，等 FIFO 头部成立再逐条应用。
                    let needsOlderPermissionProof = pendingPermissionTurnBoundariesBySessionID[sessionID]?
                        .contains {
                            orphanPermissionIDs.contains($0.clientMessageID)
                                && !permissionStartIDs.contains($0.clientMessageID)
                        } == true
                    guard !reconcilableIDs.isSubset(of: deliveredIDs)
                            || !acceptedTurnIDs.isSubset(of: startedTurnIDs)
                            || needsOlderPermissionProof,
                          page.hasMoreBefore,
                          let cursor = page.previousCursor?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                          !cursor.isEmpty,
                          seenCursors.insert(cursor).inserted else { break }
                    before = cursor
                }
                let completed = isCurrentRecovery() ? observeQueueHistory(latestTurnStates, sessionID: sessionID) : nil
                let canConfirmStart = isCurrentRecovery() && completed == nil
                    && pendingQueueHistoryChecks.runningTurnBySessionID[sessionID] == nil
                guard applyQueueHistoryEvidence(
                    sessionID: sessionID,
                    deliveredIDs: deliveredIDs,
                    latestTurnStates: isCurrentRecovery() ? latestTurnStates : [],
                    startedTurnIDs: canConfirmStart ? startedTurnIDs : [],
                    permissionStartIDs: isCurrentRecovery() ? permissionStartIDs : []
                ) else { continue }
                guard isCurrentRecovery() else { return }
                if let completed {
                    reconcileQueuedTurnsAfterTurnCompletion(sessionID: sessionID, completedTurnID: completed)
                }
                pendingQueueHistoryChecks.deferRetryIfNeeded(
                    sessionID: sessionID, item: queuedRunningTurnsBySessionID[sessionID]?.first,
                    path: pathGeneration, excluding: check
                )
            }

            // The active turn may have changed during any of the history requests,
            // including the last one timing out. Bind only to the current session.
            guard let authoritativeSession = sessionsByID[sessionID],
                  canUseQueuedSessionIndex(authoritativeSession) else {
                if sessionIDs == nil { ensureQueuedSessionMonitoring(sessionID: sessionID) }
                continue
            }
            guard queuedRunningTurnsBySessionID[sessionID]?.first?.dispatchState == .waiting else {
                ensureQueuedSessionMonitoring(sessionID: sessionID)
                continue
            }
            updateQueuedTurnBindings(
                sessionID: sessionID,
                event: authoritativeSession.activeTurnID.map(QueuedTurnBindingEvent.started) ?? .idleSnapshot
            )
            ensureQueuedSessionMonitoring(sessionID: sessionID)
            dispatchNextQueuedRunningTurnIfIdle(sessionID: sessionID)
        }
    }
}

extension HistoryMessagesPage {
    var authoritativeQueueTurnStates: [HistoryTurnState] {
        guard loadMode == .full, (notice ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return [] }
        return turnStates
    }
}
