import Foundation

extension CodexAppServerSessionRuntime {
    func validatedReplayGeneration(_ boundary: HistoryReplayBoundary?, sessionID: SessionID) -> Int? {
        guard let boundary, boundary.runtimeID == historyReplayRuntimeID,
              boundary.sessionID == sessionID,
              boundary.generation <= bufferedEventGenerationBySessionID[sessionID, default: 0] else { return nil }
        return boundary.generation
    }

    func completeDeferredStateReplay(
        sessionID: SessionID,
        token: UUID,
        replayPolicy: CodexAppServerBufferedEventReplayPolicy = .stateOnly,
        historyReplayBoundary: HistoryReplayBoundary? = nil
    ) {
        guard let mailbox = eventMailboxesBySessionID[sessionID]?[token],
              let generation = deferredStateReplayEventsBySessionID[sessionID]?.removeValue(forKey: token)
        else {
            return
        }
        let hasRemainingDeferredSubscriber = deferredStateReplayEventsBySessionID[sessionID]?.isEmpty == false
        if !hasRemainingDeferredSubscriber {
            deferredStateReplayEventsBySessionID.removeValue(forKey: sessionID)
        }
        let captured = bufferedEventsBySessionID[sessionID] ?? []
        if hasRemainingDeferredSubscriber {
            completedDeferredStateReplaySessionIDs.insert(sessionID)
        } else {
            bufferedEventsBySessionID.removeValue(forKey: sessionID)
            completedDeferredStateReplaySessionIDs.remove(sessionID)
        }
        var replayedInteractionIDs: Set<String> = []
        let replay: [AgentEvent]
        switch replayPolicy {
        case .all:
            // 恢复首屏失败时，仍需交付订阅建立之前和等待历史期间的所有内容。
            replay = captured.map(\.event)
        case .stateOnly:
            // 预先建立监听的订阅，到此才知道页面实际采用的是哪次读取。
            let boundary = validatedReplayGeneration(historyReplayBoundary, sessionID: sessionID)
            replay = stateOnlyBufferedEvents(
                captured, sessionID: sessionID, activeIncrementalPayloadFromGeneration: boundary ?? generation
            )
        }
        for event in replay {
            if let interactionID = pendingInteractionReplayID(for: event) {
                replayedInteractionIDs.insert(interactionID)
            }
            mailbox.send(event)
        }
        replaySubagentApprovals(parent: sessionID, to: mailbox)
        for event in pendingInteractionEvents(sessionID: sessionID) {
            guard let interactionID = pendingInteractionReplayID(for: event),
                  replayedInteractionIDs.insert(interactionID).inserted else {
                continue
            }
            mailbox.send(event)
        }
    }
}

/// 历史页已经先读取权威快照；这里只保留恢复窗口中的完成内容与当前状态，避免旧回合
/// 逐条发布 running/completed。生产调用在 connect 成功后必有 currentSession；缺失时不猜状态。
enum CodexAppServerBufferedEventReplay {
    static func stateOnly(
        _ events: [AgentEvent],
        currentSession: AgentSession?,
        pendingInteractionIDs: Set<String>
    ) -> [AgentEvent] {
        let replayBoundary = latestReplayBoundary(in: events)
        let retainedPayloads = retainedPayloadEvents(events, currentSession: currentSession)
        let activeIncrementalPayloads = retainedPayloads.filter(shouldReplayAfterAuthoritativeSession)
        var replay = retainedPayloads.filter { !shouldReplayAfterAuthoritativeSession($0) }

        guard let currentSession else {
            // 没有权威快照时不从旧控制事件推断生命周期，也不提交 replay cursor。
            replay.append(contentsOf: pendingEvents(
                events,
                pendingInteractionIDs: pendingInteractionIDs
            ))
            return replay
        }

        if currentSession.isRunning {
            if let event = latestActiveStart(in: events, session: currentSession) {
                replay.append(removingReplayBoundary(from: event))
            }
        } else if let event = latestTerminalEvent(in: events, session: currentSession) {
            replay.append(removingReplayBoundary(from: event))
        }

        // Runtime 快照是生命周期唯一事实来源。旧 session/status/context 不能覆盖它。
        replay.append(.session(currentSession))
        // 当前回合在 thread/read 之后产生的增量按原顺序落在权威快照之后，避免快照内的
        // 旧 context 覆盖门内文件变更或运行中过程卡附带的最新 context。
        replay.append(contentsOf: activeIncrementalPayloads)
        replay.append(contentsOf: pendingEvents(
            events,
            pendingInteractionIDs: pendingInteractionIDs
        ))

        if let replayBoundary {
            // 游标只在内容、最终会话和 pending 卡片全部落地后提交。
            replay.append(.sessionStatus(
                currentSession.status,
                AgentEventMetadata(
                    seq: replayBoundary.metadata.seq,
                    sessionID: currentSession.id,
                    turnID: nil,
                    itemID: nil,
                    messageID: nil,
                    clientMessageID: nil,
                    revision: replayBoundary.metadata.revision,
                    createdAt: replayBoundary.metadata.createdAt,
                    replayBoundarySequence: replayBoundary.sequence,
                    replayCursorEpoch: replayBoundary.metadata.replayCursorEpoch
                )
            ))
        }
        return replay
    }

    private static func retainedPayloadEvents(
        _ events: [AgentEvent],
        currentSession: AgentSession?
    ) -> [AgentEvent] {
        events.compactMap { event in
            switch event {
            case .session, .sessionRow, .sessionStatus,
                 .turnStarted, .turnCompleted, .error,
                 .approvalRequest, .approvalResolved,
                 .userInputRequest, .userInputResolved:
                return nil
            case .sessionContext(let context, let metadata):
                // During the authorized history read, a Claude worker can
                // finish after its coordinator, even during a different turn.
                let detachedProgress = currentSession?.runtimeProvider == "claude"
                    && currentSession?.id == context.sessionID && metadata.sessionID == context.sessionID
                    && metadata.turnID == nil && context.environment?.runtimeProvider == "claude"
                    && !context.progressChanges.isEmpty && context.progressChanges.allSatisfy(\.detached)
                guard detachedProgress || belongsToActiveTurn(metadata, currentSession: currentSession) else {
                    return nil
                }
                return .sessionContext(
                    context,
                    contentMetadata(metadata, currentSession: currentSession)
                )
            case .messageCompleted(let message, let metadata):
                return .messageCompleted(
                    message,
                    contentMetadata(metadata, currentSession: currentSession)
                )
            case .processItemCompleted(let message, let context, let metadata):
                if message.activityPayload?.isInProgress == true,
                   !belongsToActiveTurn(metadata, currentSession: currentSession) {
                    return nil
                }
                return .processItemCompleted(
                    message,
                    context,
                    contentMetadata(metadata, currentSession: currentSession)
                )
            case .assistantDelta(let delta, let metadata):
                guard belongsToActiveTurn(metadata, currentSession: currentSession) else {
                    return nil
                }
                return .assistantDelta(
                    delta,
                    contentMetadata(metadata, currentSession: currentSession)
                )
            case .logDelta(let delta, let metadata):
                // thread/read 已覆盖订阅前的正文和过程状态，却不包含恢复门内新产生的
                // 增量日志与运行中卡片。只补当前权威活动回合，避免重复日志或复活旧卡。
                guard belongsToActiveTurn(metadata, currentSession: currentSession) else {
                    return nil
                }
                return .logDelta(
                    delta,
                    contentMetadata(metadata, currentSession: currentSession)
                )
            default:
                return event
            }
        }
    }

    private static func shouldReplayAfterAuthoritativeSession(_ event: AgentEvent) -> Bool {
        switch event {
        case .assistantDelta, .logDelta, .sessionContext:
            return true
        case .messageCompleted(_, let metadata),
             .processItemCompleted(_, _, let metadata):
            // contentMetadata 只为权威活动回合保留 turnID；同回合 started/completed 必须一起
            // 留在快照之后并保持原顺序，避免 completed 先落地后又被 started 复活。
            return metadata.turnID != nil
        default:
            return false
        }
    }

    private static func belongsToActiveTurn(
        _ metadata: AgentEventMetadata,
        currentSession: AgentSession?
    ) -> Bool {
        currentSession?.isRunning == true
            && currentSession?.activeTurnID != nil
            && metadata.turnID == currentSession?.activeTurnID
    }

    private static func latestActiveStart(
        in events: [AgentEvent],
        session: AgentSession
    ) -> AgentEvent? {
        guard let activeTurnID = session.activeTurnID else { return nil }
        return events.reversed().first { event in
            guard case .turnStarted(let metadata) = event else { return false }
            return metadata.turnID == activeTurnID
        }
    }

    private static func latestTerminalEvent(
        in events: [AgentEvent],
        session: AgentSession
    ) -> AgentEvent? {
        events.reversed().first { event in
            switch event {
            case .turnCompleted(let metadata):
                if session.status == SessionStatus.failed.rawValue {
                    return metadata.turnLifecycle == .failed
                }
                return session.status == SessionStatus.completed.rawValue
                    && metadata.turnLifecycle != .failed
            case .error:
                return session.status == SessionStatus.failed.rawValue
            default:
                return false
            }
        }
    }

    private static func pendingEvents(
        _ events: [AgentEvent],
        pendingInteractionIDs: Set<String>
    ) -> [AgentEvent] {
        var latestByID: [String: (index: Int, event: AgentEvent)] = [:]
        for (index, event) in events.enumerated() {
            let interactionID: String?
            switch event {
            case .approvalRequest(let request, _):
                interactionID = "approval:\(request.id)"
            case .userInputRequest(let request, _):
                interactionID = "user-input:\(request.id)"
            default:
                interactionID = nil
            }
            if let interactionID, pendingInteractionIDs.contains(interactionID) {
                latestByID[interactionID] = (index, event)
            }
        }
        return latestByID.values.sorted { $0.index < $1.index }.map(\.event)
    }

    private struct ReplayBoundary {
        let sequence: UInt64
        let metadata: AgentEventMetadata
    }

    private static func latestReplayBoundary(in events: [AgentEvent]) -> ReplayBoundary? {
        events.compactMap { event -> ReplayBoundary? in
            guard let metadata = metadata(for: event),
                  let sequence = metadata.replayBoundarySequence else {
                return nil
            }
            return ReplayBoundary(sequence: sequence, metadata: metadata)
        }.max { lhs, rhs in
            // 重置后的低序号属于新一轮回放，不能让之前缓存的高序号盖住它。
            let left = lhs.metadata.replayCursorEpoch ?? 0
            let right = rhs.metadata.replayCursorEpoch ?? 0
            return left == right ? lhs.sequence < rhs.sequence : left < right
        }
    }

    private static func metadata(for event: AgentEvent) -> AgentEventMetadata? {
        switch event {
        case .session, .unknown, .promptSuggestion, .piBranchChanged:
            return nil
        case .sessionRow(_, let metadata),
             .sessionStatus(_, let metadata),
             .sessionContext(_, let metadata),
             .permissionProfileUpdated(_, let metadata),
             .collaborationModeUpdated(_, let metadata),
             .goalUpdated(_, let metadata),
             .goalCleared(let metadata),
             .turnStarted(let metadata),
             .assistantDelta(_, let metadata),
             .messageCompleted(_, let metadata),
             .processItemCompleted(_, _, let metadata),
             .logDelta(_, let metadata),
             .diffUpdated(_, let metadata),
             .approvalRequest(_, let metadata),
             .approvalResolved(let metadata),
             .userInputRequest(_, let metadata),
             .userInputResolved(let metadata, _),
             .turnCompleted(let metadata),
             .warning(_, let metadata),
             .error(_, let metadata):
            return metadata
        }
    }

    private static func removingReplayBoundary(from event: AgentEvent) -> AgentEvent {
        switch event {
        case .turnStarted(let metadata):
            return .turnStarted(metadataWithoutReplayBoundary(metadata, turnID: metadata.turnID))
        case .turnCompleted(let metadata):
            return .turnCompleted(metadataWithoutReplayBoundary(metadata, turnID: metadata.turnID))
        case .error(let error, let metadata):
            return .error(error, metadataWithoutReplayBoundary(metadata, turnID: metadata.turnID))
        default:
            return event
        }
    }

    private static func contentMetadata(
        _ metadata: AgentEventMetadata,
        currentSession: AgentSession?
    ) -> AgentEventMetadata {
        let keepsActiveTurn = currentSession?.isRunning == true
            && currentSession?.activeTurnID != nil
            && currentSession?.activeTurnID == metadata.turnID
        return metadataWithoutReplayBoundary(
            metadata,
            turnID: keepsActiveTurn ? metadata.turnID : nil
        )
    }

    private static func metadataWithoutReplayBoundary(
        _ metadata: AgentEventMetadata,
        turnID: TurnID?
    ) -> AgentEventMetadata {
        AgentEventMetadata(
            seq: metadata.seq,
            sessionID: metadata.sessionID,
            turnID: turnID,
            itemID: metadata.itemID,
            messageID: metadata.messageID,
            clientMessageID: metadata.clientMessageID,
            revision: metadata.revision,
            createdAt: metadata.createdAt,
            turnLifecycle: metadata.turnLifecycle,
            turnError: metadata.turnError,
            replayBoundarySequence: nil,
            replayCursorEpoch: nil
        )
    }
}

extension CodexAppServerSessionRuntime {
    func backfillActiveTurnFromLiveNotification(
        method: String,
        params: [String: CodexAppServerJSONValue]
    ) {
        guard method != "turn/completed",
              // thread/* 不能证明 turn 活跃；已确认终止的 turn item 只是迟到历史。
              !method.hasPrefix("thread/"),
              let threadID = params["threadId"]?.stringValue,
              let turnID = params["turnId"]?.stringValue,
              !turnID.isEmpty,
              !hasObservedTerminal(sessionID: threadID, turnID: turnID),
              let context = contextsBySessionID[threadID],
              context.activeTurnID != turnID || context.session.status != "running" else {
            return
        }
        _ = withUpdatedSession(threadID, emitting: .snapshot) { item in
            // 真正错过 turn/started 的 live 通知仍可补齐发送层所需的 activeTurnID。
            item.status = "running"
            item.activeTurnID = turnID
        }
    }
}

extension AgentEvent {
    func withReplayBoundarySequence(_ sequence: UInt64?, epoch: UInt64?) -> AgentEvent {
        guard let sequence else { return self }
        switch self {
        case .session, .promptSuggestion, .piBranchChanged, .unknown:
            return self
        case .sessionRow(let row, let metadata):
            return .sessionRow(row, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .sessionStatus(let status, let metadata):
            return .sessionStatus(status, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .sessionContext(let context, let metadata):
            return .sessionContext(context, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .permissionProfileUpdated(let profile, let metadata):
            return .permissionProfileUpdated(profile, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .collaborationModeUpdated(let mode, let metadata):
            return .collaborationModeUpdated(mode, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .goalUpdated(let goal, let metadata):
            return .goalUpdated(goal, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .goalCleared(let metadata):
            return .goalCleared(metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .turnStarted(let metadata):
            return .turnStarted(metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .assistantDelta(let delta, let metadata):
            return .assistantDelta(delta, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .messageCompleted(let message, let metadata):
            return .messageCompleted(message, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .processItemCompleted(let message, let context, let metadata):
            return .processItemCompleted(message, context, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .logDelta(let delta, let metadata):
            return .logDelta(delta, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .diffUpdated(let diff, let metadata):
            return .diffUpdated(diff, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .approvalRequest(let request, let metadata):
            return .approvalRequest(request, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .approvalResolved(let metadata):
            return .approvalResolved(metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .userInputRequest(let request, let metadata):
            return .userInputRequest(request, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .userInputResolved(let metadata, let skipped):
            return .userInputResolved(metadata.withReplayBoundarySequence(sequence, epoch: epoch), skipped: skipped)
        case .turnCompleted(let metadata):
            return .turnCompleted(metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .warning(let warning, let metadata):
            return .warning(warning, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        case .error(let error, let metadata):
            return .error(error, metadata.withReplayBoundarySequence(sequence, epoch: epoch))
        }
    }
}
