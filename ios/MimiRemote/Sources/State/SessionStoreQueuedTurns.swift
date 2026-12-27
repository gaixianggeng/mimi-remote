import Foundation

enum QueuedTurnAcceptedDisposition {
    case serverQueued(submissionID: String)
    case awaitingStart(turnID: TurnID?)
    case guidance
    case terminal(turnID: TurnID?)
    case superseded(turnID: TurnID?, activeTurnID: TurnID)
    case threadClosed(turnID: TurnID?)
}

// 排队 Turn 的调度、连接监控、发送结果归并与持久化对账集中在同一协调边界。
extension SessionStore {
    func scheduleTurnCompletionReconciliationIfNeeded(
        message: AgentMessage,
        metadata: AgentEventMetadata,
        hostScope: HostScope
    ) {
        let sessionID = metadata.sessionID ?? message.sessionID
        guard message.role == .assistant,
              message.kind == .message,
              let turnID = metadata.turnID ?? message.turnID
        else {
            return
        }
        startTurnCompletionReconciliation(
            sessionID: sessionID,
            expectedTurnID: turnID,
            hostScope: hostScope
        )
    }

    func resumeTurnCompletionReconciliationIfNeeded(
        sessionID: SessionID,
        hostScope: HostScope
    ) {
        guard let turnID = sessionsByID[sessionID]?.activeTurnID,
              conversationStore.messages(for: sessionID).contains(where: {
                  $0.role == .assistant
                      && $0.kind == .message
                      && $0.turnID == turnID
                      && $0.sendStatus == .confirmed
              })
        else {
            return
        }
        startTurnCompletionReconciliation(
            sessionID: sessionID,
            expectedTurnID: turnID,
            hostScope: hostScope
        )
    }

    private func startTurnCompletionReconciliation(
        sessionID: SessionID,
        expectedTurnID turnID: TurnID,
        hostScope: HostScope
    ) {
        guard let session = sessionsByID[sessionID],
              session.activeTurnID == turnID,
              turnCompletionReconciliationJobsBySessionID[session.id] == nil,
              !turnCompletionReconciliationDelaysNanoseconds.isEmpty
        else {
            return
        }

        let delays = turnCompletionReconciliationDelaysNanoseconds
        turnCompletionReconciliationGeneration &+= 1
        let generation = turnCompletionReconciliationGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            for delay in delays {
                do {
                    try await Task.sleep(nanoseconds: delay)
                    try Task.checkCancellation()
                } catch {
                    break
                }
                guard self.shouldReconcileTurnCompletion(
                    sessionID: sessionID,
                    expectedTurnID: turnID,
                    hostScope: hostScope
                ) else {
                    break
                }

                do {
                    guard let page = try await self.clientFactory().latestTurnHistoryPage(
                        sessionID: sessionID
                    ) else {
                        break
                    }
                    try Task.checkCancellation()
                    guard self.shouldReconcileTurnCompletion(
                        sessionID: sessionID,
                        expectedTurnID: turnID,
                        hostScope: hostScope
                    ) else {
                        break
                    }
                    guard let lifecycle = self.terminalLifecycle(
                        in: page,
                        matching: turnID
                    ) else {
                        continue
                    }
                    guard self.finishTurnCompletionReconciliation(
                        sessionID: sessionID,
                        generation: generation
                    ) else {
                        break
                    }

                    // item/completed 只说明一个回复 Item 已结束。只有最新完整 Turn 的权威页
                    // 明确确认同一 activeTurnID 终态后，才复用既有 turn/completed 收敛路径。
                    await self.applyRuntimeEvent(
                        .turnCompleted(AgentEventMetadata(
                            seq: page.snapshotSeq,
                            sessionID: sessionID,
                            turnID: turnID,
                            itemID: nil,
                            messageID: nil,
                            clientMessageID: nil,
                            revision: nil,
                            createdAt: nil,
                            turnLifecycle: lifecycle
                        )),
                        lease: HostSessionLease(hostScope: hostScope, sessionID: sessionID)
                    )
                    return
                } catch is CancellationError {
                    break
                } catch CodexAppServerSessionRuntimeError.paginatedHistoryUnavailable(_) {
                    break
                } catch {
                    // 短暂的历史请求冲突或弱网失败不改变本地状态；有限退避后再试。
                    continue
                }
            }
            _ = self.finishTurnCompletionReconciliation(
                sessionID: sessionID,
                generation: generation
            )
        }
        turnCompletionReconciliationJobsBySessionID[sessionID] = TurnCompletionReconciliationJob(
            generation: generation,
            expectedTurnID: turnID,
            task: task
        )
    }

    func shouldReconcileTurnCompletion(
        sessionID: SessionID,
        expectedTurnID: TurnID,
        hostScope: HostScope
    ) -> Bool {
        guard appStore.activeHostScope == hostScope,
              connectionTermination == nil,
              appStore.isConfigured,
              !isAppInBackground,
              let session = sessionsByID[sessionID]
        else {
            return false
        }
        return session.activeTurnID == expectedTurnID
    }

    func terminalLifecycle(
        in page: HistoryMessagesPage,
        matching turnID: TurnID
    ) -> ConversationTurnLifecycle? {
        let lifecycles = page.messages.lazy
            .filter { $0.turnID == turnID }
            .compactMap(\.turnLifecycle)
            .filter(\.isTerminal)
        if lifecycles.contains(.failed) {
            return .failed
        }
        if lifecycles.contains(.interrupted) {
            return .interrupted
        }
        return lifecycles.contains(.completed) ? .completed : nil
    }

    func reconcileTurnCompletionFromHistoryPage(
        _ page: HistoryMessagesPage,
        sessionID: SessionID,
        hostScope: HostScope
    ) async {
        guard let turnID = sessionsByID[sessionID]?.activeTurnID,
              shouldReconcileTurnCompletion(sessionID: sessionID, expectedTurnID: turnID, hostScope: hostScope),
              let turnIndex = page.turnStates.lastIndex(where: { $0.id == turnID }),
              page.turnStates[turnIndex].lifecycle.isTerminal
        else { return }
        // 同页若已有更新但尚未确认结束的轮次，旧轮次的终态不能放行下一条输入。
        // 必须看原始轮次事实，不能从可见消息推断：新轮次可能尚未产生任何 Item。
        guard page.turnStates.dropFirst(turnIndex + 1).allSatisfy({ $0.lifecycle.isTerminal }) else {
            return
        }
        let completedUpdatedAt = authoritativeTurnUpdatedAt(
            in: page,
            turnID: turnID,
            fallback: sessionsByID[sessionID]?.updatedAt
        )
        await applyRuntimeEvent(
            .turnCompleted(AgentEventMetadata(
                seq: page.snapshotSeq,
                sessionID: sessionID,
                turnID: turnID,
                itemID: nil,
                messageID: nil,
                clientMessageID: nil,
                revision: nil,
                createdAt: nil,
                turnLifecycle: page.turnStates[turnIndex].lifecycle
            )),
            lease: HostSessionLease(hostScope: hostScope, sessionID: sessionID),
            sendsNotification: false
        )
        if sessionsByID[sessionID]?.isRunning == false {
            markSessionLocallyCompleted(
                sessionID,
                completedTurnIDs: [turnID],
                updatedAt: completedUpdatedAt
            )
            clearResumingTurnWait(for: sessionID)
        }
    }

    @discardableResult
    func updateQueuedTurn(
        clientMessageID: ClientMessageID,
        payload: CodexAppServerTurnPayload
    ) -> Bool {
        guard !payload.isEmpty,
              let location = queuedTurnLocation(clientMessageID: clientMessageID),
              let queuedTurn = queuedRunningTurnsBySessionID[location.sessionID]?[location.index],
              queuedTurn.dispatchState != .dispatching,
              !queuedTurn.intent.startsGoal || !payload.textPrompt.isEmpty
        else {
            return false
        }
        // Saving an unchanged plain-text edit need not re-encode unrelated images.
        // Compare UTF-8 so different normalizations of the user's input survive.
        if queuedTurn.lastError == nil, !queuedTurn.intent.startsGoal,
           queuedTurn.payload.options == payload.options,
           queuedTurn.payload.input.count == 1, payload.input.count == 1,
           case .text(let old, let oldElements) = queuedTurn.payload.input[0], oldElements.isEmpty,
           case .text(let text, let elements) = payload.input[0], elements.isEmpty,
           old.utf8.elementsEqual(text.utf8) {
            return true
        }
        return mutateAndPersistQueuedTurns {
            guard var queue = queuedRunningTurnsBySessionID[location.sessionID],
                  queue.indices.contains(location.index) else { return }
            if queuedTurn.acceptsDeliveryProof,
               queuedTurn.payload != payload || !queuedTurn.payload.textPrompt.utf8.elementsEqual(payload.textPrompt.utf8) {
                if queuedTurn.dispatchState == .needsConfirmation {
                    queue[location.index].retryState = .edited
                } else {
                    renewQueuedDeliveryIdentity(&queue[location.index])
                }
            }
            queue[location.index].payload = payload
            if case .goal(_, let tokenBudget) = queue[location.index].intent {
                queue[location.index].intent = .goal(
                    objective: payload.textPrompt,
                    tokenBudget: tokenBudget
                )
            }
            queue[location.index].lastError = nil
            queuedRunningTurnsBySessionID[location.sessionID] = queue
        }
    }

    @discardableResult
    func deleteQueuedTurn(clientMessageID: ClientMessageID) -> Bool {
        guard let location = queuedTurnLocation(clientMessageID: clientMessageID),
              queuedRunningTurnsBySessionID[location.sessionID]?[location.index].dispatchState != .dispatching
        else {
            return false
        }
        let didPersist = mutateAndPersistQueuedTurns {
            guard var queue = queuedRunningTurnsBySessionID[location.sessionID],
                  queue.indices.contains(location.index) else { return }
            let removed = queue.remove(at: location.index)
            if removed.dispatchState == .waiting,
               removePendingPermissionTurnBoundary(
                   sessionID: location.sessionID,
                   clientMessageID: removed.clientMessageID
               ) != nil {
                // 删除尚未开始的边界项后，后续等待项不能永久继承 accepted-but-not-started 门闩。
                for index in queue.indices where queue[index].waitsForAcceptedTurnStart == true {
                    queue[index].waitsForAcceptedTurnStart = nil
                    queue[index].blockedCompletionID = nil
                    queue[index].expectedTurnID = sessionsByID[location.sessionID]?.activeTurnID
                }
            }
            setQueuedTurns(queue, sessionID: location.sessionID)
        }
        if didPersist {
            stopQueuedSessionMonitoringIfIdle(sessionID: location.sessionID)
        }
        return didPersist
    }

    // Called inside mutateAndPersistQueuedTurns. Rekey the item and its
    // permission snapshots together so a failed write restores all of them.
    private func renewQueuedDeliveryIdentity(_ item: inout QueuedTurnEntry) {
        let oldID = item.id
        let id = item.sessionID
        item.renewDeliveryIdentity()
        func rekey(_ boundary: PendingPermissionTurnBoundary) -> PendingPermissionTurnBoundary {
            .init(sessionID: id, clientMessageID: item.id, permissionSelection: boundary.permissionSelection)
        }
        if var boundaries = pendingPermissionTurnBoundariesBySessionID[id],
           let index = boundaries.firstIndex(where: { $0.clientMessageID == oldID }) {
            boundaries[index] = rekey(boundaries[index])
            pendingPermissionTurnBoundariesBySessionID[id] = boundaries
        }
        if let retry = permissionTurnRetryRequirementsByClientMessageID[oldID], retry.sessionID == id {
            permissionTurnRetryRequirementsByClientMessageID.removeValue(forKey: oldID)
            permissionTurnRetryRequirementsByClientMessageID[item.id] = rekey(retry)
        }
    }

    @discardableResult
    func retryQueuedTurn(clientMessageID: ClientMessageID) -> Bool {
        guard let location = queuedTurnLocation(clientMessageID: clientMessageID),
              queuedRunningTurnsBySessionID[location.sessionID]?[location.index].dispatchState == .needsConfirmation
        else {
            return false
        }
        if unpersistedQueueReceipts[location.sessionID]?.contains(clientMessageID) == true {
            guard applyQueueHistoryEvidence(sessionID: location.sessionID, deliveredIDs: []) else { return false }
            stopQueuedSessionMonitoringIfIdle(sessionID: location.sessionID)
            return true
        }
        let didPersist = mutateAndPersistQueuedTurns {
            guard var queue = queuedRunningTurnsBySessionID[location.sessionID],
                  queue.indices.contains(location.index) else { return }
            if queue[location.index].retryState == .edited {
                renewQueuedDeliveryIdentity(&queue[location.index])
            } else {
                queue[location.index].retryState = .confirmed
            }
            queue[location.index].dispatchState = .waiting
            queue[location.index].expectedTurnID = sessionsByID[location.sessionID]?.activeTurnID
            queue[location.index].lastError = nil
            queuedRunningTurnsBySessionID[location.sessionID] = queue
        }
        if didPersist {
            ensureQueuedSessionMonitoring(sessionID: location.sessionID)
            dispatchNextQueuedRunningTurnIfIdle(sessionID: location.sessionID)
        }
        return didPersist
    }

    enum QueuedTurnBindingEvent {
        case started(TurnID)
        case completed(TurnID, beforeObservedStart: Bool)
        case idleSnapshot
    }

    /// 一次保存会编码当前电脑的所有待发消息（包括其他会话的图片）。
    /// 只在本会话的等待条件变化时落盘，事件去重和后续派发仍由调用方处理。
    func updateQueuedTurnBindings(sessionID: SessionID, event: QueuedTurnBindingEvent) {
        guard var queue = queuedRunningTurnsBySessionID[sessionID] else { return }
        var changed = false
        for index in queue.indices where queue[index].dispatchState == .waiting {
            let expectedTurnID: TurnID?
            let clearBarrier: Bool
            switch event {
            case .started(let turnID):
                expectedTurnID = turnID
                clearBarrier = true
            case .idleSnapshot:
                // An idle snapshot does not prove that an accepted turn has started.
                guard queue[index].waitsForAcceptedTurnStart != true else { continue }
                expectedTurnID = nil
                clearBarrier = false
            case .completed(let turnID, let beforeObservedStart):
                // 漏掉 started 时，终态也能释放已接受的等待项。其余项只认绑定的回合。
                clearBarrier = queue[index].waitsForAcceptedTurnStart == true
                guard beforeObservedStart || clearBarrier || queue[index].expectedTurnID == turnID else {
                    continue
                }
                expectedTurnID = nil
            }
            if queue[index].expectedTurnID != expectedTurnID {
                queue[index].expectedTurnID = expectedTurnID
                changed = true
            }
            if clearBarrier,
               queue[index].waitsForAcceptedTurnStart != nil || queue[index].blockedCompletionID != nil {
                queue[index].waitsForAcceptedTurnStart = nil
                queue[index].blockedCompletionID = nil
                changed = true
            }
        }
        guard changed else { return }
        mutateAndPersistQueuedTurns {
            queuedRunningTurnsBySessionID[sessionID] = queue
        }
    }

    /// 回合确认进入终态后解除绑定到该回合的排队等待项及 accepted-but-not-started 门闩，并推进 FIFO。
    /// `applyRuntimeEvent(.turnCompleted)` 与权威历史首屏收敛共用此逻辑，避免队列项永久卡在旧 `expectedTurnID`。
    func reconcileQueuedTurnsAfterTurnCompletion(
        sessionID id: SessionID,
        completedTurnID: TurnID
    ) {
        let hasPersistedAcceptedTurnBarrier = queuedRunningTurnsBySessionID[id]?.contains(where: {
            $0.dispatchState == .waiting
                && $0.waitsForAcceptedTurnStart == true
                && $0.blockedCompletionID == completedTurnID
        }) == true
        let isRepeatedCompletionWhileAwaitingStart = hasPersistedAcceptedTurnBarrier
            || (queuedTurnAwaitingStartSessionIDs.contains(id)
                && queuedTurnBlockedCompletionIDBySessionID[id] == completedTurnID)
        guard !isRepeatedCompletionWhileAwaitingStart else { return }

        let completedBeforeObservedStart = queuedTurnAwaitingStartSessionIDs.remove(id) != nil
        queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: id)
        updateQueuedTurnBindings(
            sessionID: id,
            event: .completed(completedTurnID, beforeObservedStart: completedBeforeObservedStart)
        )
        queuedTurnStartedIDBySessionID.removeValue(forKey: id)
        if queuedRunningTurnsBySessionID[id]?.first?.dispatchState == .waiting,
           queuedRunningTurnsBySessionID[id]?.first?.waitsForAcceptedTurnStart != true,
           queuedRunningTurnsBySessionID[id]?.first?.expectedTurnID == nil {
            queuedTurnBlockedCompletionIDBySessionID[id] = completedTurnID
        }
        dispatchNextQueuedRunningTurnIfIdle(sessionID: id)
        stopQueuedSessionMonitoringIfIdle(sessionID: id)
    }

    func cancelTurnCompletionReconciliation(sessionID: SessionID) {
        turnCompletionReconciliationJobsBySessionID.removeValue(forKey: sessionID)?.task.cancel()
    }

    func cancelAllTurnCompletionReconciliations() {
        turnCompletionReconciliationJobsBySessionID.values.forEach { $0.task.cancel() }
        turnCompletionReconciliationJobsBySessionID.removeAll()
        queuedTurnActiveTurnProbesBySessionID.values.forEach { $0.task.cancel() }
        queuedTurnActiveTurnProbesBySessionID.removeAll()
    }

    @discardableResult
    func finishTurnCompletionReconciliation(sessionID: SessionID, generation: UInt64) -> Bool {
        guard turnCompletionReconciliationJobsBySessionID[sessionID]?.generation == generation else {
            return false
        }
        turnCompletionReconciliationJobsBySessionID.removeValue(forKey: sessionID)
        return true
    }

    func dispatchNextQueuedRunningTurnIfIdle(
        sessionID: SessionID,
        allowsRunningWithoutActiveTurn: Bool = false
    ) {
        if unpersistedQueueReceipts[sessionID] != nil,
           !applyQueueHistoryEvidence(sessionID: sessionID, deliveredIDs: []) { return }
        guard let session = sessionsByID[sessionID],
              !queuedTurnAwaitingStartSessionIDs.contains(sessionID),
              queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID] == nil,
              let queue = queuedRunningTurnsBySessionID[sessionID],
              let next = queue.first,
              next.dispatchState == .waiting,
              !isCheckingQueuedDelivery(next),
              next.waitsForAcceptedTurnStart != true
        else {
            return
        }
        if let pendingBoundary = pendingPermissionTurnBoundary(for: sessionID),
           pendingBoundary.clientMessageID != next.clientMessageID,
           !queue.contains(where: { $0.clientMessageID == pendingBoundary.clientMessageID }) {
            // 边界项仍在队列后方时，先发送排在它前面的普通项。只有 ACK 后边界项已离队、
            // 仍等待精确 started 的 orphan boundary 才能阻止后续消息越过。
            return
        }
        guard let socket = socketForQueuedDispatch(sessionID: sessionID) else {
            ensureQueuedSessionMonitoring(sessionID: sessionID)
            return
        }
        let usesServerQueue = socket.turnDeliveryMode == .sharedServerQueue
            && next.intent.canGuideCurrentTurn
            && !queuedGuidanceDispatchClientMessageIDs.contains(next.clientMessageID)
        // shared queue 由 App Server 绑定当前 turn；expectedTurnID 只是直连 steer 的本地旧约束。
        guard usesServerQueue || next.expectedTurnID == nil else { return }
        guard usesServerQueue || session.activeTurnID == nil else { return }
        guard usesServerQueue || canControlSession(session) else {
            setStatusMessage(L10n.text("ui.message_to_be_sent_is_waiting_please_take"))
            return
        }
        if !usesServerQueue, session.isRunning, !allowsRunningWithoutActiveTurn {
            // 运行中却没有本地 turn ID 不等于空闲：直连 turn/start 会被插进进行中的回合（#751）。
            probeActiveTurnBeforeQueuedDispatch(sessionID: sessionID)
            return
        }

        guard mutateAndPersistQueuedTurns({
            guard var queue = queuedRunningTurnsBySessionID[sessionID], !queue.isEmpty else { return }
            queue[0].dispatchState = .dispatching
            queue[0].lastAttemptAt = Date()
            queue[0].lastError = nil
            queuedRunningTurnsBySessionID[sessionID] = queue
        }) else {
            return
        }

        if case .goal(let objective, let tokenBudget) = next.intent {
            Task { @MainActor [weak self, socket] in
                guard let self else { return }
                guard await self.setThreadGoal(
                    threadID: sessionID,
                    objective: objective,
                    status: .active,
                    tokenBudget: tokenBudget
                ) else {
                    self.markQueuedTurnWaitingAfterDefiniteFailure(
                        clientMessageID: next.clientMessageID,
                        message: L10n.text("ui.target_setup_failed_and_has_not_been_sent")
                    )
                    return
                }
                self.performQueuedTurnSend(next, session: session, socket: socket)
            }
        } else {
            performQueuedTurnSend(next, session: session, socket: socket)
        }
    }

    func performQueuedTurnSend(
        _ item: QueuedTurnEntry,
        session: AgentSession,
        socket: any SessionWebSocketClient
    ) {
        guard queuedTurnLocation(clientMessageID: item.clientMessageID) != nil else { return }
        setForegroundActivity(.waitingForAssistant, sessionID: session.id)

        queuedTurnAwaitingStartSessionIDs.insert(session.id)
        if socket.turnDeliveryMode == .sharedServerQueue {
            queuedServerSubmissionAwaitingOutcomeBySessionID[session.id] = item.clientMessageID
        }
        guard socket.sendTurn(item.payload, clientMessageID: item.clientMessageID) else {
            if queuedServerSubmissionAwaitingOutcomeBySessionID[session.id] == item.clientMessageID {
                queuedServerSubmissionAwaitingOutcomeBySessionID.removeValue(forKey: session.id)
            }
            queuedTurnAwaitingStartSessionIDs.remove(session.id)
            markQueuedTurnWaitingAfterDefiniteFailure(
                clientMessageID: item.clientMessageID,
                message: L10n.text("ui.the_connection_is_not_ready_yet_the_message")
            )
            clearForegroundActivity(sessionID: session.id)
            return
        }

        // 只有传输层接受 turn/start 后才进入 timeline；纯本地等待项只在输入框上方的队列托盘展示。
        conversationStore.appendLocalUser(
            item.previewText,
            sessionID: session.id,
            clientMessageID: item.clientMessageID,
            sendStatus: .sending,
            turnPayload: item.payload,
            userDelivery: .queued
        )
        setSessionListProjection(
            sessionID: session.id,
            preview: item.previewText,
            source: .localUser,
            clientMessageID: item.clientMessageID
        )

        // dispatching + awaitingStart 已能阻止重复派发。只有 accepted 回调或 turn/started
        // 才能证明上游接收，派发窗口内不再乐观伪造 running。
        freshEmptyHistorySignatureBySessionID.removeValue(forKey: session.id)
        setStatusMessage(L10n.format(
            "ui.the_queued_message_has_been_sent_waiting_for",
            SessionRuntimePresentation(session: session).title
        ))
    }

    func markQueuedTurnWaitingAfterDefiniteFailure(
        clientMessageID: ClientMessageID,
        message: String
    ) {
        guard let location = queuedTurnLocation(clientMessageID: clientMessageID) else { return }
        _ = mutateAndPersistQueuedTurns {
            guard var queue = queuedRunningTurnsBySessionID[location.sessionID],
                  queue.indices.contains(location.index) else { return }
            queue[location.index].dispatchState = .waiting
            queue[location.index].lastError = message
            queuedRunningTurnsBySessionID[location.sessionID] = queue
        }
        setStatusMessage(message)
    }

    @discardableResult
    func cancelQueuedRunningTurns(sessionID: SessionID, markMessagesFailed: Bool) -> Bool {
        let queued = queuedRunningTurnsBySessionID[sessionID] ?? []
        if !queued.isEmpty {
            guard mutateAndPersistQueuedTurns({
                queuedRunningTurnsBySessionID.removeValue(forKey: sessionID)
                let waitingIDs = Set(queued.lazy.filter { $0.dispatchState == .waiting }.map(\.clientMessageID))
                if var boundaries = pendingPermissionTurnBoundariesBySessionID[sessionID] {
                    for boundary in boundaries where waitingIDs.contains(boundary.clientMessageID) {
                        if markMessagesFailed {
                            permissionTurnRetryRequirementsByClientMessageID[boundary.clientMessageID] = boundary
                        }
                    }
                    // 未派发的边界随队列取消；已派发或结果不确定的边界仍须等精确 started。
                    boundaries.removeAll { waitingIDs.contains($0.clientMessageID) }
                    if boundaries.isEmpty {
                        pendingPermissionTurnBoundariesBySessionID.removeValue(forKey: sessionID)
                    } else {
                        pendingPermissionTurnBoundariesBySessionID[sessionID] = boundaries
                    }
                }
            }) else { return false }
        }
        // 只有持久化成功才清理派发追踪或把消息标成失败。
        queuedGuidanceDispatchClientMessageIDs.subtract(queued.map(\.clientMessageID))
        if let clientMessageID = queuedServerSubmissionAwaitingOutcomeBySessionID.removeValue(forKey: sessionID) {
            queuedServerSubmissionStartedBeforeOutcomeClientMessageIDs.remove(clientMessageID)
        }
        queuedTurnStartedIDBySessionID.removeValue(forKey: sessionID)
        queuedTurnAwaitingStartSessionIDs.remove(sessionID)
        queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: sessionID)
        stopQueuedSessionMonitoringIfIdle(sessionID: sessionID)
        if markMessagesFailed {
            for item in queued {
                conversationStore.updateSendStatus(
                    clientMessageID: item.clientMessageID,
                    sessionID: sessionID,
                    status: .failed
                )
            }
        }
        return true
    }

    func socketForQueuedDispatch(sessionID: SessionID) -> (any SessionWebSocketClient)? {
        if selectedSessionID == sessionID,
           connectedSessionID == sessionID,
           case .connected = webSocketStatus {
            return webSocket
        }
        guard queuedSessionReadyIDs.contains(sessionID) else {
            return nil
        }
        return queuedSessionSockets[sessionID]
    }

    func ensureQueuedSessionMonitoring(sessionID: SessionID) {
        guard queuedRunningTurnsBySessionID[sessionID]?.isEmpty == false
                || queuedTurnAwaitingStartSessionIDs.contains(sessionID)
                || queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID] != nil
                || pendingGuidanceBySessionID[sessionID]?.isEmpty == false,
              connectionTermination == nil,
              !appStore.requiresRePairing,
              appStore.isConfigured,
              !isAppInBackground,
              !isNetworkUnavailable,
              let session = sessionsByID[sessionID]
        else {
            return
        }

        if selectedSessionID == sessionID {
            if queuedSessionSockets[sessionID] != nil {
                stopQueuedSessionMonitoring(sessionID: sessionID)
            }
            if connectedSessionID != sessionID || webSocket == nil {
                connectWebSocket(session, replayBufferedEvents: true, allowNonRunning: true)
            }
            return
        }
        guard queuedSessionSockets[sessionID] == nil else {
            return
        }
        guard let credentialFingerprint = appStore.authenticatedCredentialFingerprint else {
            return
        }

        let generation = (queuedSessionSocketGenerationByID[sessionID] ?? 0) + 1
        queuedSessionSocketGenerationByID[sessionID] = generation
        let eventLease = HostSessionLease(
            hostScope: appStore.activeHostScope,
            sessionID: sessionID
        )
        let socket = sessionWebSocketFactory?(session) ?? webSocketFactory()
        socket.onStatus = { [weak self] status in
            Task { @MainActor in
                guard self?.isCurrentQueuedSessionSocket(sessionID: sessionID, generation: generation) == true else {
                    return
                }
                switch status {
                case .connected:
                    self?.queuedSessionReadyIDs.insert(sessionID)
                    self?.queuedSessionReconnectAttemptBySessionID.removeValue(forKey: sessionID)
                    // 与前台 .connected 一致：连上即说明 writer 已可用，否则确认重试后仍被冲突挡住派发。
                    // 只在确有冲突时清，避免用户停在别的页面时空发布。
                    if self?.hasActiveWriterConflict(sessionID: sessionID) == true {
                        self?.setActiveWriterConflict(false, sessionID: sessionID)
                    }
                    if let self, let currentSocket = self.queuedSessionSockets[sessionID] {
                        self.dispatchPendingGuidance(sessionID: sessionID, socket: currentSocket)
                    }
                    self?.dispatchNextQueuedRunningTurnIfIdle(sessionID: sessionID)
                case .failed(let message):
                    self?.queuedSessionReadyIDs.remove(sessionID)
                    _ = self?.failPendingGuidanceConnection(sessionID: sessionID, message: message)
                    self?.handleQueuedSessionConnectionFailure(
                        sessionID: sessionID,
                        generation: generation,
                        message: message
                    )
                case .terminated(let reason):
                    guard let self else { return }
                    self.queuedSessionReadyIDs.remove(sessionID)
                    _ = self.failPendingGuidanceConnection(sessionID: sessionID, message: reason.message)
                    let socketFingerprint = self.queuedSessionCredentialFingerprintByID[sessionID]
                    if reason == .credentialsInvalid,
                       !self.appStore.isCurrentCredentialFingerprint(socketFingerprint) {
                        self.scheduleQueuedSessionReconnect(
                            sessionID: sessionID,
                            generation: generation,
                            reason: reason.message
                        )
                        return
                    }
                    self.terminateConnection(reason)
                case .disconnected:
                    self?.queuedSessionReadyIDs.remove(sessionID)
                    _ = self?.failPendingGuidanceConnection(
                        sessionID: sessionID,
                        message: L10n.text("ui.sending_failed_websocket_not_connected")
                    )
                    self?.scheduleQueuedSessionReconnect(
                        sessionID: sessionID,
                        generation: generation,
                        reason: L10n.text("ui.the_connection_has_been_lost")
                    )
                case .connecting:
                    break
                }
            }
        }
        socket.onEvent = { [weak self] event in
            Task { @MainActor in
                guard self?.isCurrentQueuedSessionSocket(sessionID: sessionID, generation: generation) == true else {
                    return
                }
                await self?.applyRuntimeEvent(event, lease: eventLease)
            }
        }
        socket.onSendAccepted = { [weak self] clientMessageID in
            Task { @MainActor in
                guard self?.isCurrentQueuedSessionSocket(sessionID: sessionID, generation: generation) == true,
                      let clientMessageID else { return }
                if self?.acceptPendingGuidance(clientMessageID: clientMessageID, sessionID: sessionID) == true {
                    return
                }
                _ = self?.handleQueuedSendAccepted(clientMessageID: clientMessageID, sessionID: sessionID)
            }
        }
        socket.onSendFailure = { [weak self] clientMessageID, message in
            Task { @MainActor in
                guard self?.isCurrentQueuedSessionSocket(sessionID: sessionID, generation: generation) == true,
                      let clientMessageID else { return }
                if self?.failPendingGuidance(
                    clientMessageID: clientMessageID,
                    sessionID: sessionID,
                    message: message
                ) == true {
                    return
                }
                _ = self?.handleQueuedSendFailure(
                    clientMessageID: clientMessageID,
                    sessionID: sessionID,
                    message: message
                )
            }
        }
        socket.onTurnSendOutcome = { [weak self] clientMessageID, outcome in
            Task { @MainActor in
                guard let self else {
                    return
                }
                let isCurrentConnection = self.isCurrentQueuedSessionSocket(
                    sessionID: sessionID,
                    generation: generation
                )
                guard isCurrentConnection else {
                    return
                }
                let wasPendingGuidance = clientMessageID.map {
                    self.finishPendingGuidance(clientMessageID: $0, sessionID: sessionID)
                } ?? false
                self.handleTurnSendOutcome(
                    clientMessageID: clientMessageID,
                    sessionID: sessionID,
                    outcome: outcome
                )
                if wasPendingGuidance {
                    self.stopQueuedSessionMonitoringIfIdle(sessionID: sessionID)
                }
            }
        }
        socket.onGuidanceFallbackToTurnStart = { [weak self] clientMessageID in
            Task { @MainActor in
                guard let self, let clientMessageID,
                      self.isCurrentQueuedSessionSocket(sessionID: sessionID, generation: generation) else { return }
                self.handleGuidanceFallbackToTurnStart(clientMessageID: clientMessageID, sessionID: sessionID)
            }
        }
        socket.onApprovalDecisionFailure = { _, _ in }
        socket.onUserInputResponseFailure = { _, _, _ in }
        socket.onControlFailure = { _ in }
        queuedSessionSockets[sessionID] = socket
        queuedSessionCredentialFingerprintByID[sessionID] = credentialFingerprint
        socket.connect(sessionID: sessionID, replayBufferedEvents: true)
    }

    /// 离开会话后由后台连接等当前回合结束再派发排队消息。Codex、Claude 与 DeepSeek
    /// 共用这条链路；只读会话和本地草稿不新建后台连接。
    func continueQueuedMonitoringAfterLeaving(_ session: AgentSession) {
        guard !session.isLocalDraft,
              !isProtocolReadOnlySession(session),
              queuedRunningTurnsBySessionID[session.id]?.isEmpty == false else { return }
        ensureQueuedSessionMonitoring(sessionID: session.id)
    }

    func ensureAllQueuedSessionMonitoring() {
        let sessionIDs = Set(queuedRunningTurnsBySessionID.keys)
            .union(queuedTurnAwaitingStartSessionIDs)
            .union(queuedServerSubmissionAwaitingOutcomeBySessionID.keys)
        for sessionID in sessionIDs {
            ensureQueuedSessionMonitoring(sessionID: sessionID)
        }
    }

    func isCurrentQueuedSessionSocket(sessionID: SessionID, generation: Int) -> Bool {
        queuedSessionSockets[sessionID] != nil
            && queuedSessionSocketGenerationByID[sessionID] == generation
    }

    func stopQueuedSessionMonitoringIfIdle(sessionID: SessionID) {
        guard queuedRunningTurnsBySessionID[sessionID]?.isEmpty != false,
              !queuedTurnAwaitingStartSessionIDs.contains(sessionID),
              queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID] == nil,
              pendingGuidanceBySessionID[sessionID]?.isEmpty != false else { return }
        queuedSessionReconnectAttemptBySessionID.removeValue(forKey: sessionID)
        guard queuedSessionSockets[sessionID] != nil || queuedSessionReconnectTasks[sessionID] != nil else {
            return
        }
        stopQueuedSessionMonitoring(sessionID: sessionID)
    }

    func stopQueuedSessionMonitoring(
        sessionID: SessionID,
        preservingPendingGuidance: Bool = true,
        preservingReconnectBudget: Bool = false
    ) {
        // 用户重入原会话时允许前台连接接管展示，但已经提交的 steer 必须由旧连接等到 ACK。
        guard !preservingPendingGuidance
                || pendingGuidanceBySessionID[sessionID]?.isEmpty != false else { return }
        markDispatchingQueuedTurnsNeedsConfirmation(
            sessionID: sessionID,
            message: L10n.text("ui.the_connection_has_been_interrupted_sending_results_requires")
        )
        queuedSessionSocketGenerationByID[sessionID, default: 0] += 1
        queuedSessionReconnectTasks.removeValue(forKey: sessionID)?.cancel()
        if !preservingReconnectBudget {
            queuedSessionReconnectAttemptBySessionID.removeValue(forKey: sessionID)
        }
        queuedSessionReadyIDs.remove(sessionID)
        queuedSessionCredentialFingerprintByID.removeValue(forKey: sessionID)
        let socket = queuedSessionSockets.removeValue(forKey: sessionID)
        socket?.disconnect()
    }

    /// 后台排队连接与前台共用指数退避；连续失败到上限（约一分钟）后停止自动重连，
    /// 等打开会话、刷新、回前台或网络恢复时再试。
    static let maximumQueuedSessionReconnectAttempts = 6

    func handleQueuedSessionConnectionFailure(sessionID: SessionID, generation: Int, message: String) {
        // writer 冲突与网关策略拒绝对同样的连接参数是确定性的，与前台主连接一样不再重连。
        let activeWriterConflict = Self.isCodexActiveWriterConflict(message)
        guard activeWriterConflict || Self.isDeterministicGatewayPolicyFailure(message) else {
            scheduleQueuedSessionReconnect(sessionID: sessionID, generation: generation, reason: message)
            return
        }
        guard isCurrentQueuedSessionSocket(sessionID: sessionID, generation: generation) else { return }
        if activeWriterConflict {
            setActiveWriterConflict(true, sessionID: sessionID)
        }
        stopQueuedSessionReconnect(sessionID: sessionID, generation: generation, reason: message, requiresConfirmation: true)
    }

    func scheduleQueuedSessionReconnect(sessionID: SessionID, generation: Int, reason: String) {
        guard isCurrentQueuedSessionSocket(sessionID: sessionID, generation: generation),
              queuedRunningTurnsBySessionID[sessionID]?.isEmpty == false
                || queuedTurnAwaitingStartSessionIDs.contains(sessionID) else { return }
        let attempt = queuedSessionReconnectAttemptBySessionID[sessionID, default: 0] + 1
        guard attempt <= Self.maximumQueuedSessionReconnectAttempts else {
            stopQueuedSessionReconnect(sessionID: sessionID, generation: generation, reason: reason, requiresConfirmation: false)
            return
        }
        queuedSessionReconnectAttemptBySessionID[sessionID] = attempt
        retireQueuedSessionSocket(sessionID: sessionID, generation: generation)
        let delay = webSocketReconnectDelayNanoseconds(attempt)
        let reconnectSleep = webSocketReconnectSleep
        // 用户在看别的页面；中间重试不弹提示，只在停止重连时说明一次。
        queuedSessionReconnectTasks[sessionID] = Task { @MainActor [weak self] in
            do {
                try await reconnectSleep(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.queuedSessionReconnectTasks.removeValue(forKey: sessionID)
            self.ensureQueuedSessionMonitoring(sessionID: sessionID)
        }
    }

    /// 停止原会话的后台重连。确定性拒绝要等用户处理（例如先在电脑上关闭会话）后确认重试，
    /// 所以把队首改为待确认并记下原因；暂时性失败保持等待，由后续入口重新触发。
    func stopQueuedSessionReconnect(
        sessionID: SessionID,
        generation: Int,
        reason: String,
        requiresConfirmation: Bool
    ) {
        retireQueuedSessionSocket(sessionID: sessionID, generation: generation)
        let detail = Self.isCodexActiveWriterConflict(reason) ? L10n.text("ui.codex_active_writer_conflict") : reason
        let message = UserFacingError(
            rawMessage: L10n.format("ui.failed_to_connect_to_queue_to_be_sent", detail)
        ).message
        if requiresConfirmation {
            _ = mutateAndPersistQueuedTurns {
                guard var queue = queuedRunningTurnsBySessionID[sessionID],
                      queue.first?.dispatchState == .waiting else { return }
                queue[0].dispatchState = .needsConfirmation
                queue[0].lastError = message
                queuedRunningTurnsBySessionID[sessionID] = queue
            }
        }
        setStatusMessage(message)
    }

    private func retireQueuedSessionSocket(sessionID: SessionID, generation: Int) {
        markDispatchingQueuedTurnsNeedsConfirmation(
            sessionID: sessionID,
            message: L10n.text("ui.the_connection_has_been_interrupted_sending_results_requires")
        )
        let socket = queuedSessionSockets.removeValue(forKey: sessionID)
        queuedSessionCredentialFingerprintByID.removeValue(forKey: sessionID)
        queuedSessionSocketGenerationByID[sessionID, default: generation] += 1
        queuedSessionReconnectTasks.removeValue(forKey: sessionID)?.cancel()
        socket?.onStatus = nil
        socket?.disconnect()
    }

    /// 回后台与断网只是暂停：保留各会话已用的重试预算，恢复后用尽的队列只再试一次。
    /// 切换电脑、凭据失效等真正的拆除才清零。
    func stopAllQueuedSessionMonitoring(preservingReconnectBudget: Bool = false) {
        failAllPendingGuidance()
        let sessionIDs = Set(queuedSessionSockets.keys).union(queuedSessionReconnectTasks.keys)
        for sessionID in sessionIDs {
            stopQueuedSessionMonitoring(
                sessionID: sessionID,
                preservingPendingGuidance: false,
                preservingReconnectBudget: preservingReconnectBudget
            )
        }
        if !preservingReconnectBudget {
            queuedSessionReconnectAttemptBySessionID.removeAll()
        }
    }

    func markDispatchingQueuedTurnsNeedsConfirmation(
        sessionID: SessionID,
        message: String
    ) {
        guard queuedRunningTurnsBySessionID[sessionID]?.contains(where: {
            $0.dispatchState == .dispatching && $0.serverSubmissionID == nil
        }) == true else {
            return
        }
        // 尚未收到 accepted 的 dispatching 项在连接退役后结果不确定，不能继续保留
        // awaiting-start 门闩；已经 accepted 且已离队的项则由重连继续等待 started。
        queuedTurnAwaitingStartSessionIDs.remove(sessionID)
        queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: sessionID)
        markInterruptedQueuedDispatches(sessionID: sessionID, message: message)
    }

    func reconciledAcceptedDisposition(
        sessionID: SessionID,
        disposition: QueuedTurnAcceptedDisposition,
        ignoringActiveTurnID: TurnID? = nil
    ) -> QueuedTurnAcceptedDisposition {
        let reportedActiveTurnID = sessionsByID[sessionID]?.activeTurnID
        // guidance fallback 只忽略 RPC 前确认已经失效的精确 turn ID。
        let currentActiveTurnID = reportedActiveTurnID == ignoringActiveTurnID
            ? nil
            : reportedActiveTurnID
        func isTerminal(_ turnID: TurnID) -> Bool {
            conversationStore.turnLifecycle(
                sessionID: sessionID,
                turnID: turnID
            )?.isTerminal == true
        }

        switch disposition {
        case .serverQueued:
            return disposition
        case .awaitingStart(let turnID):
            if let turnID, isTerminal(turnID) {
                return .terminal(turnID: turnID)
            }
            if let currentActiveTurnID,
               currentActiveTurnID != turnID {
                return .superseded(turnID: turnID, activeTurnID: currentActiveTurnID)
            }
            return disposition
        case .terminal(let turnID):
            if let currentActiveTurnID,
               currentActiveTurnID != turnID {
                return .superseded(turnID: turnID, activeTurnID: currentActiveTurnID)
            }
            return disposition
        case .superseded(let turnID, let reportedActiveTurnID):
            let effectiveActiveTurnID: TurnID
            if let currentActiveTurnID,
               currentActiveTurnID != turnID,
               currentActiveTurnID != reportedActiveTurnID {
                effectiveActiveTurnID = currentActiveTurnID
            } else {
                effectiveActiveTurnID = reportedActiveTurnID
            }
            if isTerminal(effectiveActiveTurnID) {
                // 终态事件可能先于 superseded ACK 到达，不能再次复活已完成的 turn。
                return .terminal(turnID: effectiveActiveTurnID)
            }
            return .superseded(turnID: turnID, activeTurnID: effectiveActiveTurnID)
        case .threadClosed(let turnID):
            if let currentActiveTurnID,
               currentActiveTurnID != turnID {
                return .superseded(turnID: turnID, activeTurnID: currentActiveTurnID)
            }
            return disposition
        case .guidance:
            return disposition
        }
    }

    @discardableResult
    func handleQueuedSendAccepted(
        clientMessageID: ClientMessageID,
        sessionID: SessionID,
        disposition explicitDisposition: QueuedTurnAcceptedDisposition? = nil
    ) -> Bool {
        guard let location = queuedTurnLocation(clientMessageID: clientMessageID),
              location.sessionID == sessionID,
              let item = queuedRunningTurnsBySessionID[sessionID]?[location.index],
              item.retryState != .edited,
              item.dispatchState == .dispatching || item.acceptsDeliveryProof
        else {
            return false
        }
        if queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID] == clientMessageID {
            queuedServerSubmissionAwaitingOutcomeBySessionID.removeValue(forKey: sessionID)
        }
        let wasGuidance = queuedGuidanceDispatchClientMessageIDs.remove(clientMessageID) != nil
        let ignoredStaleActiveTurnID: TurnID?
        if wasGuidance,
           case .awaitingStart = explicitDisposition {
            ignoredStaleActiveTurnID = item.expectedTurnID
        } else {
            ignoredStaleActiveTurnID = nil
        }
        let disposition = reconciledAcceptedDisposition(
            sessionID: sessionID,
            disposition: explicitDisposition
                ?? (wasGuidance
                    ? .guidance
                    : .awaitingStart(turnID: nil)),
            ignoringActiveTurnID: ignoredStaleActiveTurnID
        )

        guard mutateAndPersistQueuedTurns({
            guard var queue = queuedRunningTurnsBySessionID[sessionID],
                  queue.indices.contains(location.index) else { return }
            queue.remove(at: location.index)
            switch disposition {
            case .serverQueued:
                break
            case .awaitingStart(let turnID):
                let blockedCompletionID = queuedTurnBlockedCompletionIDBySessionID[sessionID]
                for index in queue.indices where queue[index].dispatchState == .waiting {
                    // guidance 已由 Runtime 降级为新的 turn/start 时，ACK 中的精确 ID
                    // 就是本地权威状态；普通发送仍要等待 started 事件解除门闩。
                    queue[index].waitsForAcceptedTurnStart = wasGuidance ? nil : true
                    queue[index].blockedCompletionID = wasGuidance ? nil : blockedCompletionID
                    queue[index].expectedTurnID = turnID
                }
            case .superseded(_, let activeTurnID):
                for index in queue.indices where queue[index].dispatchState == .waiting {
                    queue[index].waitsForAcceptedTurnStart = nil
                    queue[index].blockedCompletionID = nil
                    queue[index].expectedTurnID = activeTurnID
                }
            case .terminal:
                for index in queue.indices where queue[index].dispatchState == .waiting {
                    queue[index].waitsForAcceptedTurnStart = nil
                    queue[index].blockedCompletionID = nil
                    queue[index].expectedTurnID = nil
                }
            case .threadClosed:
                for index in queue.indices where queue[index].dispatchState == .waiting {
                    queue[index].waitsForAcceptedTurnStart = nil
                    queue[index].blockedCompletionID = nil
                    queue[index].expectedTurnID = nil
                }
            case .guidance:
                break
            }
            setQueuedTurns(queue, sessionID: sessionID)
        }) else {
            unpersistedQueueReceipts[sessionID, default: []].insert(clientMessageID)
            if case .awaitingStart = disposition, !wasGuidance {
                queuedTurnAwaitingStartSessionIDs.insert(sessionID)
            }
            return true
        }
        switch disposition {
        case .serverQueued:
            break
        case .awaitingStart(let turnID):
            if wasGuidance, let turnID {
                // stale guidance 在 RPC 前确认 active turn 缺失后会降级为新的 turn/start。
                // 只有这一条显式 accepted 路径可以把 ACK 中的新 turn 设为本地权威状态；
                // terminal / superseded 已在上面的 disposition 对账中被改写，不会复活旧 turn。
                updateSession(sessionID) { session in
                    session.status = SessionStatus.running.rawValue
                    session.activeTurnID = turnID
                }
            }
        case .guidance:
            if wasGuidance, selectedSessionID == sessionID {
                setStatusMessage(L10n.text("ui.directed_current_reply_immediately"))
            }
        case .terminal(let turnID):
            queuedTurnAwaitingStartSessionIDs.remove(sessionID)
            queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: sessionID)
            let terminalStatus = turnID.flatMap {
                conversationStore.turnLifecycle(sessionID: sessionID, turnID: $0)
            } == .failed ? SessionStatus.failed : .completed
            updateSession(sessionID) { session in
                guard session.activeTurnID == nil
                        || session.activeTurnID == turnID else {
                    return
                }
                // external activity 误判可能已把已完成会话重写为 running；ACK 必须恢复终态。
                session.status = terminalStatus.rawValue
                session.activeTurnID = nil
            }
        case .superseded(let turnID, let activeTurnID):
            queuedTurnAwaitingStartSessionIDs.remove(sessionID)
            queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: sessionID)
            updateSession(sessionID) { session in
                guard session.activeTurnID == nil
                        || session.activeTurnID == turnID
                        || session.activeTurnID == activeTurnID else {
                    return
                }
                session.status = SessionStatus.running.rawValue
                session.activeTurnID = activeTurnID
            }
        case .threadClosed(let turnID):
            queuedTurnAwaitingStartSessionIDs.remove(sessionID)
            queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: sessionID)
            updateSession(sessionID) { session in
                guard session.activeTurnID == nil
                        || session.activeTurnID == turnID else {
                    return
                }
                session.status = "closed"
                session.activeTurnID = nil
            }
        }
        conversationStore.updateSendStatus(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            status: .sent
        )
        conversationStore.compactTurnPayloadAfterSendAccepted(
            clientMessageID: clientMessageID,
            sessionID: sessionID
        )
        stopQueuedSessionMonitoringIfIdle(sessionID: sessionID)
        if case .terminal = disposition {
            // 终态早于 ACK 时，对应 completion 已经过去；持久化移除首项后立即推进 FIFO。
            dispatchNextQueuedRunningTurnIfIdle(sessionID: sessionID)
        }
        return true
    }

    @discardableResult
    func handleServerQueueReceiptAccepted(
        clientMessageID: ClientMessageID,
        sessionID: SessionID,
        submissionID: String,
        startedTurnID: TurnID? = nil
    ) -> Bool {
        guard let location = queuedTurnLocation(clientMessageID: clientMessageID),
              location.sessionID == sessionID,
              let item = queuedRunningTurnsBySessionID[sessionID]?[location.index],
              item.retryState != .edited,
              item.dispatchState == .dispatching || item.acceptsDeliveryProof else {
            return false
        }
        if queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID] == clientMessageID {
            queuedServerSubmissionAwaitingOutcomeBySessionID.removeValue(forKey: sessionID)
        }
        let alreadyStartedTurnID = item.serverStartedTurnID ?? startedTurnID
        if alreadyStartedTurnID != nil {
            // queue/items reconciliation 返回的精确 started 证据强于 queue/add ACK。
            // 直接用一次持久化事务完成该项，避免先标记 sent、后续移除失败。
            return finishServerQueuedTurnStart(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                turnID: alreadyStartedTurnID
            )
        }
        guard mutateAndPersistQueuedTurns({
            guard var queue = queuedRunningTurnsBySessionID[sessionID],
                  queue.indices.contains(location.index),
                  queue[location.index].clientMessageID == clientMessageID else { return }
            queue[location.index].dispatchState = .dispatching
            queue[location.index].serverSubmissionID = submissionID
            queue[location.index].serverStartedTurnID = alreadyStartedTurnID
            queue[location.index].lastError = nil
            queuedRunningTurnsBySessionID[sessionID] = queue
        }) else {
            return false
        }
        conversationStore.updateSendStatus(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            status: .sent
        )
        conversationStore.compactTurnPayloadAfterSendAccepted(
            clientMessageID: clientMessageID,
            sessionID: sessionID
        )
        return true
    }

    @discardableResult
    func handleServerQueueTurnStarted(
        clientMessageID: ClientMessageID,
        sessionID: SessionID,
        turnID: TurnID?
    ) -> Bool {
        guard let location = queuedTurnLocation(clientMessageID: clientMessageID),
              location.sessionID == sessionID,
              let item = queuedRunningTurnsBySessionID[sessionID]?[location.index],
              item.dispatchState == .dispatching || item.acceptsDeliveryProof else {
            return false
        }
        if item.dispatchState == .waiting {
            // A late user echo for an earlier attempt does not release a
            // different in-flight send's start or submission barrier.
            guard applyQueueHistoryEvidence(sessionID: sessionID, deliveredIDs: [clientMessageID]) else { return false }
            dispatchNextQueuedRunningTurnIfIdle(sessionID: sessionID)
            stopQueuedSessionMonitoringIfIdle(sessionID: sessionID)
            return true
        }
        // 调用方只在 userMessage 携带精确 client ID 时进入这里。该证据足以确认
        // App Server 已接收并启动，不依赖可能已经丢失的 queue/add ACK。
        return finishServerQueuedTurnStart(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            turnID: turnID
        )
    }

    @discardableResult
    func finishServerQueuedTurnStart(
        clientMessageID: ClientMessageID,
        sessionID: SessionID,
        turnID: TurnID?
    ) -> Bool {
        guard let location = queuedTurnLocation(clientMessageID: clientMessageID),
              location.sessionID == sessionID else { return false }
        let awaitsSubmissionOutcome = queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID]
            == clientMessageID
        guard mutateAndPersistQueuedTurns({
            guard var queue = queuedRunningTurnsBySessionID[sessionID],
                  queue.indices.contains(location.index),
                  queue[location.index].clientMessageID == clientMessageID else { return }
            queue.remove(at: location.index)
            setQueuedTurns(queue, sessionID: sessionID)
        }) else {
            unpersistedQueueReceipts[sessionID, default: []].insert(clientMessageID)
            return false
        }
        let markedSent = conversationStore.updateSendStatus(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            status: .sent
        )
        if !markedSent {
            // 结果不确定时 UI 会先标记 failed。精确 started 已证明服务端接收，
            // 先进入允许重试的 sending，再收敛到 sent；confirmed 仍保持终态不回退。
            if conversationStore.updateSendStatus(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                status: .sending
            ) {
                conversationStore.updateSendStatus(
                    clientMessageID: clientMessageID,
                    sessionID: sessionID,
                    status: .sent
                )
            }
        }
        conversationStore.compactTurnPayloadAfterSendAccepted(
            clientMessageID: clientMessageID,
            sessionID: sessionID
        )
        if let turnID {
            conversationStore.bindTurnID(
                turnID,
                clientMessageID: clientMessageID,
                sessionID: sessionID
            )
        }
        if awaitsSubmissionOutcome {
            // started 是已接收的强证据，但 queue/add Task 仍可能持有 Runtime 单提交保护。
            // 保留 session 门闩，等同一 client ID 的 outcome 回调后再推进 FIFO。
            queuedServerSubmissionStartedBeforeOutcomeClientMessageIDs.insert(clientMessageID)
            return true
        }
        queuedTurnAwaitingStartSessionIDs.remove(sessionID)
        queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: sessionID)
        dispatchNextQueuedRunningTurnIfIdle(sessionID: sessionID)
        stopQueuedSessionMonitoringIfIdle(sessionID: sessionID)
        return true
    }

    func serverQueueDeliveryActive(sessionID: SessionID) -> Bool {
        if connectedSessionID == sessionID {
            return webSocket?.turnDeliveryMode == .sharedServerQueue
        }
        return queuedSessionSockets[sessionID]?.turnDeliveryMode == .sharedServerQueue
    }

    @discardableResult
    func handleQueuedSendFailure(
        clientMessageID: ClientMessageID,
        sessionID: SessionID,
        message: String
    ) -> Bool {
        guard let location = queuedTurnLocation(clientMessageID: clientMessageID),
              location.sessionID == sessionID,
              queuedRunningTurnsBySessionID[sessionID]?[location.index].dispatchState == .dispatching
        else {
            return false
        }
        if queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID] == clientMessageID {
            queuedServerSubmissionAwaitingOutcomeBySessionID.removeValue(forKey: sessionID)
        }
        queuedGuidanceDispatchClientMessageIDs.remove(clientMessageID)
        markInterruptedQueuedDispatches(
            sessionID: sessionID, clientMessageID: clientMessageID,
            message: L10n.format("ui.uncertain_sending_result_value", message)
        )
        conversationStore.updateSendStatus(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            status: .failed
        )
        clearForegroundActivity(sessionID: sessionID)
        queuedTurnAwaitingStartSessionIDs.remove(sessionID)
        queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: sessionID)
        // 排队项可能由后台连接替原会话派发；错误和 writer 冲突只归属原会话，不能落到当前页面。
        setErrorMessage(L10n.format("ui.the_result_of_the_message_to_be_sent", message), sessionID: sessionID)
        return true
    }

    @discardableResult
    func handleQueuedActiveTurnConflict(
        clientMessageID: ClientMessageID,
        sessionID: SessionID,
        activeTurnID: TurnID
    ) -> Bool {
        guard let location = queuedTurnLocation(clientMessageID: clientMessageID),
              location.sessionID == sessionID,
              let item = queuedRunningTurnsBySessionID[sessionID]?[location.index],
              item.dispatchState == .dispatching else {
            return false
        }
        if queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID] == clientMessageID {
            queuedServerSubmissionAwaitingOutcomeBySessionID.removeValue(forKey: sessionID)
        }
        // guidance fallback 已发现权威的新 active turn；清掉旧 steer 标记，
        // 后续等待项再派发时必须完全按普通 turn/start 处理。
        queuedGuidanceDispatchClientMessageIDs.remove(clientMessageID)
        queuedTurnAwaitingStartSessionIDs.remove(sessionID)
        queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: sessionID)
        guard mutateAndPersistQueuedTurns({
            guard var queue = queuedRunningTurnsBySessionID[sessionID],
                  queue.indices.contains(location.index) else { return }
            queue[location.index].dispatchState = .waiting
            queue[location.index].expectedTurnID = activeTurnID
            queue[location.index].lastError = nil
            queuedRunningTurnsBySessionID[sessionID] = queue
        }) else {
            return true
        }
        conversationStore.appendLocalUser(
            item.previewText,
            sessionID: sessionID,
            clientMessageID: clientMessageID,
            sendStatus: .local,
            turnPayload: item.payload,
            userDelivery: .queued
        )
        ensureQueuedSessionMonitoring(sessionID: sessionID)
        return true
    }

    @discardableResult
    func handleQueuedSendRejected(
        clientMessageID: ClientMessageID,
        sessionID: SessionID,
        message: String
    ) -> Bool {
        guard let location = queuedTurnLocation(clientMessageID: clientMessageID),
              location.sessionID == sessionID,
              queuedRunningTurnsBySessionID[sessionID]?[location.index].dispatchState == .dispatching else {
            return false
        }
        if queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID] == clientMessageID {
            queuedServerSubmissionAwaitingOutcomeBySessionID.removeValue(forKey: sessionID)
        }
        queuedGuidanceDispatchClientMessageIDs.remove(clientMessageID)
        queuedTurnAwaitingStartSessionIDs.remove(sessionID)
        queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: sessionID)
        _ = mutateAndPersistQueuedTurns {
            guard var queue = queuedRunningTurnsBySessionID[sessionID],
                  queue.indices.contains(location.index) else { return }
            let removed = queue.remove(at: location.index)
            if let boundary = removePendingPermissionTurnBoundary(
                sessionID: sessionID,
                clientMessageID: removed.clientMessageID
            ) {
                permissionTurnRetryRequirementsByClientMessageID[removed.clientMessageID] = boundary
                for index in queue.indices where queue[index].waitsForAcceptedTurnStart == true {
                    queue[index].waitsForAcceptedTurnStart = nil
                    queue[index].blockedCompletionID = nil
                    queue[index].expectedTurnID = sessionsByID[sessionID]?.activeTurnID
                }
            }
            setQueuedTurns(queue, sessionID: sessionID)
        }
        conversationStore.updateSendStatus(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            status: .failed
        )
        clearForegroundActivity(sessionID: sessionID)
        clearSessionListProjection(sessionID: sessionID, clientMessageID: clientMessageID)
        setErrorMessage(L10n.format("ui.sending_failed_value", message), sessionID: sessionID)
        stopQueuedSessionMonitoringIfIdle(sessionID: sessionID)
        return true
    }

    func applyQueuedTurnStart(sessionID: SessionID, clientMessageID: ClientMessageID?) {
        guard let clientMessageID else { return }
        if queuedRunningTurnsBySessionID[sessionID]?.contains(where: {
            $0.id == clientMessageID && $0.dispatchState != .dispatching && $0.acceptsDeliveryProof
        }) == true {
            guard applyQueueHistoryEvidence(sessionID: sessionID, deliveredIDs: [clientMessageID]) else { return }
        }
        satisfyPendingPermissionTurnBoundary(sessionID: sessionID, clientMessageID: clientMessageID)
    }

    @discardableResult
    func reconcileQueuedReceipts(sessionID: SessionID, historyMessages: [CodexHistoryMessage]) -> Bool {
        guard queuedRunningTurnsBySessionID[sessionID]?.contains(where: \.acceptsDeliveryProof) == true
        else { return true }
        return applyQueueHistoryEvidence(
            sessionID: sessionID, deliveredIDs: Self.deliveredQueueIDs(in: historyMessages)
        )
    }

    func isCheckingQueuedDelivery(_ entry: QueuedTurnEntry) -> Bool {
        entry.acceptsDeliveryProof && pendingQueueHistoryChecks.values.contains { $0.contains(entry.id) }
    }

    static func deliveredQueueIDs(in messages: [CodexHistoryMessage]) -> Set<ClientMessageID> {
        Set(messages.compactMap { $0.role == "user" ? $0.clientMessageID : nil })
    }

    // Both ordinary history refreshes and recovery can obtain receipts. Use
    // the current queue, since an item may have been edited during a request.
    func applyQueueHistoryEvidence(
        sessionID: SessionID,
        deliveredIDs: Set<ClientMessageID>,
        startedTurnIDs: Set<TurnID> = []
    ) -> Bool {
        guard var queue = queuedRunningTurnsBySessionID[sessionID] else {
            unpersistedQueueReceipts[sessionID] = nil
            return true
        }
        let pending = unpersistedQueueReceipts[sessionID] ?? []
        let proven = deliveredIDs.union(pending)
        var removed = Set<ClientMessageID>()
        queue.removeAll { item in
            guard proven.contains(item.id),
                  item.acceptsDeliveryProof || (pending.contains(item.id) && item.dispatchState == .dispatching)
            else { return false }
            removed.insert(item.id)
            return true
        }
        var changed = !removed.isEmpty
        for index in queue.indices
        where queue[index].dispatchState == .waiting
            && queue[index].waitsForAcceptedTurnStart == true
            && queue[index].expectedTurnID.map(startedTurnIDs.contains) == true {
            queue[index].waitsForAcceptedTurnStart = nil
            queue[index].blockedCompletionID = nil
            changed = true
        }
        if changed && !mutateAndPersistQueuedTurns({ setQueuedTurns(queue, sessionID: sessionID) }) {
            // Keep the ordinary rollback, but never resend a proven item while
            // waiting for storage to recover. Store only affected local IDs.
            if !removed.isEmpty { unpersistedQueueReceipts[sessionID] = removed }
            return false
        }
        unpersistedQueueReceipts[sessionID] = nil
        return true
    }

    func reconcilePersistedQueuedTurns() async {
        guard !Task.isCancelled else { return }
        retryQueuedTurnRestoreIfNeeded()
        guard !queuedRunningTurnsBySessionID.isEmpty,
              connectionTermination == nil,
              !appStore.requiresRePairing,
              !isNetworkUnavailable
        else {
            return
        }
        let hostScope = appStore.activeHostScope
        let queueProfileID = currentQueuedTurnProfileID
        let pathGeneration = networkPathGeneration
        func isCurrentRecovery() -> Bool {
            !Task.isCancelled && appStore.activeHostScope == hostScope
                && currentQueuedTurnProfileID == queueProfileID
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
            guard isCurrentRecovery(), pathGeneration == networkPathGeneration else { return }
            guard queuedRunningTurnsBySessionID[sessionID]?.isEmpty == false else { continue }
            if sessionsByID[sessionID] == nil {
                do {
                    let response = try await client.session(id: sessionID, afterSeq: replayWatermark(for: sessionID))
                    guard isCurrentRecovery(), pathGeneration == networkPathGeneration else { return }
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
            if !reconcilableIDs.isEmpty || !orphanPermissionIDs.isEmpty || hasPersistedAcceptedStartBarrier {
                // Concurrent first-page refreshes, turn completions and user
                // retries must wait for all outstanding checks of this ID.
                let check = UUID()
                pendingQueueHistoryChecks[check] = reconcilableIDs
                defer { pendingQueueHistoryChecks.removeValue(forKey: check) }
                var deliveredIDs = Set<ClientMessageID>()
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
                    guard isCurrentRecovery() else { return }
                    guard let page = result else { break }
                    deliveredIDs.formUnion(
                        Self.deliveredQueueIDs(in: page.messages).intersection(reconcilableIDs)
                    )
                    // A receipt for this exact message still counts on the same host.
                    // A previous network path cannot release a barrier or start a new send.
                    guard pathGeneration == networkPathGeneration else { break }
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
                guard applyQueueHistoryEvidence(
                    sessionID: sessionID,
                    deliveredIDs: deliveredIDs,
                    startedTurnIDs: pathGeneration == networkPathGeneration ? startedTurnIDs : []
                ) else { continue }
                guard pathGeneration == networkPathGeneration else { return }
                // Releasing the first permission can synchronously dispatch the next
                // item. First retire proven deliveries from every page, durably.
                reconcilePendingPermissionTurnBoundaries(
                    sessionID: sessionID,
                    startedClientMessageIDs: permissionStartIDs
                )
            }

            // The active turn may have changed during any of the history requests,
            // including the last one timing out. Bind only to the current session.
            guard let authoritativeSession = sessionsByID[sessionID],
                  queuedRunningTurnsBySessionID[sessionID]?.first?.dispatchState == .waiting else {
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

    func handleTurnSendOutcome(
        clientMessageID: ClientMessageID?,
        sessionID: SessionID,
        outcome: TurnSendOutcome
    ) {
        let resolvedServerSubmissionClientMessageID: ClientMessageID?
        if let clientMessageID,
           queuedServerSubmissionAwaitingOutcomeBySessionID[sessionID] == clientMessageID {
            queuedServerSubmissionAwaitingOutcomeBySessionID.removeValue(forKey: sessionID)
            resolvedServerSubmissionClientMessageID = clientMessageID
        } else {
            resolvedServerSubmissionClientMessageID = nil
        }
        if let resolvedServerSubmissionClientMessageID,
           queuedServerSubmissionStartedBeforeOutcomeClientMessageIDs.remove(
               resolvedServerSubmissionClientMessageID
           ) != nil {
            // 精确 started 已确认服务端接收。迟到 outcome 只释放 RPC 门闩，
            // 即使它报告 uncertain/rejected，也不能把更强的 started 证据降级为失败。
            if case .serverQueued(_, let startedTurnID) = outcome,
               let startedTurnID {
                conversationStore.bindTurnID(
                    startedTurnID,
                    clientMessageID: resolvedServerSubmissionClientMessageID,
                    sessionID: sessionID
                )
            }
            queuedTurnAwaitingStartSessionIDs.remove(sessionID)
            queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: sessionID)
            dispatchNextQueuedRunningTurnIfIdle(sessionID: sessionID)
            stopQueuedSessionMonitoringIfIdle(sessionID: sessionID)
            return
        }
        let acceptedTurnID: TurnID?
        switch outcome {
        case .accepted(let turnID),
             .acceptedTerminal(let turnID),
             .acceptedThreadClosed(let turnID):
            acceptedTurnID = turnID
        case .acceptedSuperseded(let turnID, _):
            acceptedTurnID = turnID
        case .serverQueued,
             .guidanceAccepted,
             .activeTurnConflict,
             .rejected,
             .uncertain:
            acceptedTurnID = nil
        }

        if let clientMessageID, let acceptedTurnID {
            conversationStore.bindTurnID(
                acceptedTurnID,
                clientMessageID: clientMessageID,
                sessionID: sessionID
            )
        }
        guard let clientMessageID else { return }

        func finishAccepted(_ disposition: QueuedTurnAcceptedDisposition) {
            if handleQueuedSendAccepted(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                disposition: disposition
            ) {
                return
            }
            let disposition = reconciledAcceptedDisposition(
                sessionID: sessionID,
                disposition: disposition
            )
            conversationStore.updateSendStatus(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                status: .sent
            )
            conversationStore.compactTurnPayloadAfterSendAccepted(
                clientMessageID: clientMessageID,
                sessionID: sessionID
            )
            // 非队列消息也必须 compare-and-apply，避免覆盖已经到达的更新 turn。
            switch disposition {
            case .terminal(let turnID):
                let terminalStatus = turnID.flatMap {
                    conversationStore.turnLifecycle(sessionID: sessionID, turnID: $0)
                } == .failed ? SessionStatus.failed : .completed
                updateSession(sessionID) { session in
                    guard session.activeTurnID == nil || session.activeTurnID == turnID else {
                        return
                    }
                    session.status = terminalStatus.rawValue
                    session.activeTurnID = nil
                }
            case .superseded(let turnID, let activeTurnID):
                updateSession(sessionID) { session in
                    guard session.activeTurnID == nil
                            || session.activeTurnID == turnID
                            || session.activeTurnID == activeTurnID else {
                        return
                    }
                    session.status = SessionStatus.running.rawValue
                    session.activeTurnID = activeTurnID
                }
            case .threadClosed(let turnID):
                updateSession(sessionID) { session in
                    guard session.activeTurnID == nil || session.activeTurnID == turnID else {
                        return
                    }
                    session.status = "closed"
                    session.activeTurnID = nil
                }
            case .awaitingStart, .guidance, .serverQueued:
                break
            }
        }

        switch outcome {
        case .serverQueued(let submissionID, let startedTurnID):
            _ = handleServerQueueReceiptAccepted(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                submissionID: submissionID,
                startedTurnID: startedTurnID
            )
            // queue/add ACK 只有在 receipt 持久化成功后才能推进发送状态。
            // 持久化失败时保留 sending，不能用内存态冒充可恢复确认。
        case .accepted(let turnID):
            finishAccepted(.awaitingStart(turnID: turnID))
        case .acceptedTerminal(let turnID):
            finishAccepted(.terminal(turnID: turnID))
        case .acceptedSuperseded(let turnID, let activeTurnID):
            finishAccepted(.superseded(turnID: turnID, activeTurnID: activeTurnID))
        case .acceptedThreadClosed(let turnID):
            finishAccepted(.threadClosed(turnID: turnID))
        case .guidanceAccepted:
            finishAccepted(.guidance)
        case .activeTurnConflict(let activeTurnID, let message):
            // 新消息未被接受。保留权威 active turn，并让排队项等待原 turn 完成。
            updateSession(sessionID) { item in
                item.activeTurnID = activeTurnID
                if item.pendingUserInput != nil {
                    item.status = "waiting_for_input"
                } else if item.pendingApproval != nil {
                    item.status = "waiting_for_approval"
                } else {
                    item.status = "running"
                }
            }
            if handleQueuedActiveTurnConflict(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                activeTurnID: activeTurnID
            ) {
                setStatusMessage(L10n.text("ui.saved_to_this_machine_and_will_be_sent"))
                return
            }
            preservePermissionTurnRetryRequirementAfterRejection(
                sessionID: sessionID,
                clientMessageID: clientMessageID
            )
            conversationStore.updateSendStatus(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                status: .failed
            )
            setStatusMessage(message)
        case .rejected(let message):
            if handleQueuedSendRejected(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                message: message
            ) {
                return
            }
            preservePermissionTurnRetryRequirementAfterRejection(
                sessionID: sessionID,
                clientMessageID: clientMessageID
            )
            conversationStore.updateSendStatus(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                status: .failed
            )
            clearForegroundActivity(sessionID: sessionID)
            setErrorMessage(L10n.format("ui.sending_failed_value", message), sessionID: sessionID)
        case .uncertain(let message):
            if handleQueuedSendFailure(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                message: message
            ) {
                return
            }
            conversationStore.updateSendStatus(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                status: .uncertain
            )
            clearForegroundActivity(sessionID: sessionID)
            // 写入已开始后的断线/超时不是明确失败。保持中性待确认状态，不能展示会诱导
            // 普通重试的错误横幅；持久化队列已在上面的专用分支进入 needsConfirmation。
            setErrorMessage(nil)
            setStatusMessage(L10n.text("ui.sending_result_pending_confirmation"))
        }
    }
}

// Only local, unsent instructions can be converted. A durable server receipt
// cannot be withdrawn and resent atomically, even with the same client ID.
extension Array where Element == QueuedTurnEntry {
    func permitsManualSteer(_ turn: QueuedTurnEntry) -> Bool {
        guard turn.dispatchState == .waiting, turn.intent.canGuideCurrentTurn,
              turn.serverSubmissionID == nil, turn.serverStartedTurnID == nil,
              turn.requiresFreshTurn != true, turn.waitsForAcceptedTurnStart != true,
              let index = firstIndex(where: { $0.id == turn.id }) else { return false }
        return !self[..<index].contains { $0.requiresFreshTurn == true }
    }
}
