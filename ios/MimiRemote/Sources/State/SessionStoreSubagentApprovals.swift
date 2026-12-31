import Foundation

extension SessionStore {
    func decideApproval(_ approval: ApprovalSummary, decision: String) {
        guard let owningSession = selectedSession,
              (approval.owningSessionID ?? owningSession.id) == owningSession.id,
              canControlSession(owningSession) else {
            setErrorMessage(L10n.text("ui.this_session_is_running_on_another_client_please_d0b49af6"))
            return
        }
        let owningSessionID = owningSession.id
        guard owningSession.isRunning, let socket = readyWebSocket(for: owningSession) else {
            setErrorMessage(L10n.text("ui.approval_failed_websocket_not_connected"))
            return
        }
        guard !isApprovalDecisionPending(approval, sessionID: owningSessionID) else {
            setStatusMessage(L10n.text("ui.approval_decision_is_being_sent"))
            return
        }
        let normalizedDecision = decision.trimmingCharacters(in: .whitespacesAndNewlines)
        let isAccepting = normalizedDecision.lowercased().hasPrefix("accept")
        markApprovalDecisionPending(approval.id, sessionID: owningSessionID)
        guard socket.sendApprovalDecision(approvalID: approval.id, decision: normalizedDecision, message: nil) else {
            AppDiagnostics.record(stage: .approval, result: .failed, reason: .transport)
            clearPendingApprovalDecision(sessionID: owningSessionID, approvalID: approval.id)
            setErrorMessage(L10n.text("ui.approval_sending_failed_websocket_not_connected"))
            return
        }
        AppDiagnostics.record(
            stage: .approval,
            result: .started,
            correlation: diagnosticCorrelation(sessionID: owningSessionID)
        )
        if isAccepting {
            noteAppReviewApprovalAccepted(session: owningSession)
        }
        if normalizedDecision.caseInsensitiveCompare("acceptWithPermissionUpdate") == .orderedSame {
            setStatusMessage(L10n.text("ui.sent_decision_to_approve_and_remember_rules_awaiting"))
        } else {
            setStatusMessage(
                isAccepting
                    ? L10n.text("ui.the_approval_decision_has_been_sent_waiting_for")
                    : L10n.text("ui.the_rejection_decision_has_been_sent_and_is")
            )
        }
    }

    func decideApproval(_ approval: ApprovalSummary, accept: Bool) {
        decideApproval(approval, decision: accept ? "accept" : "decline")
    }

    func isApprovalDecisionPending(_ approval: ApprovalSummary) -> Bool {
        let sessionID = approval.owningSessionID ?? selectedSession?.id
        guard let sessionID else { return false }
        return isApprovalDecisionPending(approval, sessionID: sessionID)
    }

    func canSubmitSubagentApproval(parent: SessionID) -> Bool {
        guard let session = selectedSession, session.id == parent else { return false }
        return !isSelectedSessionObserving && canControlSession(session) && !isNetworkUnavailable && !appStore.requiresRePairing
            && connectionTermination == nil && webSocketStatus == .connected
            && isCurrentWebSocketConnection(
                sessionID: parent, generation: webSocketConnectionGeneration, hostScope: appStore.activeHostScope
            ) && webSocket is any SubagentApprovalSocket
    }

    func isSubagentApprovalPending(_ ticket: SubagentApproval) -> Bool {
        guard let owner = ticket.memberID else { return false }
        return ticket.submitted || pendingSubagentDecisions[ticket.id] == owner
    }

    func decideSubagentApproval(_ ticket: SubagentApproval, decision: String) {
        guard let parent = ticket.approval.parentSessionID, let child = ticket.memberID,
              child != parent, canSubmitSubagentApproval(parent: parent),
              ticket.approval.owningSessionID == (ticket.sourceMemberID == nil ? child : parent),
              let socket = webSocket as? any SubagentApprovalSocket,
              let member = contextStore.context(for: parent)?.subagents.first(where: { $0.id == child }),
              member.parentThreadID == parent, member.liveApprovals?.contains(ticket) == true,
              !isSubagentApprovalPending(ticket) else { return }
        let generation = webSocketConnectionGeneration
        let scope = appStore.activeHostScope
        pendingSubagentDecisions[ticket.id] = child
        let sent = socket.sendSubagentApproval(parent: parent, ticket: ticket, decision: decision) { [weak self] message in
            guard let self, self.isCurrentWebSocketConnection(
                sessionID: parent, generation: generation, hostScope: scope
            ), self.isSubagentApprovalPending(ticket) else { return }
            self.pendingSubagentDecisions.removeValue(forKey: ticket.id)
            self.setErrorMessage(L10n.format("ui.approval_sending_failed_value", message))
        }
        if !sent {
            pendingSubagentDecisions.removeValue(forKey: ticket.id)
            setErrorMessage(L10n.text("ui.approval_sending_failed_websocket_not_connected"))
        }
    }

    func reconcileSubagentDecisions(_ updates: [SessionContextSubagent]) {
        guard !pendingSubagentDecisions.isEmpty else { return }
        for member in updates {
            guard let tickets = member.liveApprovals else { continue }
            let active = Set(tickets.map(\.id))
            for (id, child) in pendingSubagentDecisions where member.id == child && !active.contains(id) {
                pendingSubagentDecisions.removeValue(forKey: id)
            }
        }
    }
}

// Secondary sessions share the parent selection but use a separate read-only subscription.
extension SessionStore {
    // A roster describes work, not authorization to read an independent
    // session. An unknown member ID must never fall through to another provider.
    func relatedParent(
        _ relation: SessionContextSubagent, parent: SessionID, ancestors: [SessionID]
    ) -> AgentSession? {
        guard let root = selectedSession, root.id == (ancestors.first ?? parent),
              let runtime = SessionRuntimePresentation.listPresentation(for: root)?.kind else { return nil }
        var session = root
        var seen: Set<String> = [root.id]
        if let resume = root.resumeID?.trimmedNonEmpty { seen.insert(resume) }
        for id in (ancestors + [parent]).dropFirst() {
            guard let child = sessionsByID[id], seen.insert(id).inserted,
                  child.parentThreadID == session.id || (session.resumeID != nil && child.parentThreadID == session.resumeID),
                  SessionRuntimePresentation.listPresentation(for: child)?.kind == runtime,
                  sameRelatedWorkspace(child, session),
                  let edge = contextStore.context(for: session.id)?.subagents.first(where: { $0.id == id }),
                  edge.parentThreadID == session.id || (session.resumeID != nil && edge.parentThreadID == session.resumeID)
            else { return nil }
            if let resume = child.resumeID?.trimmedNonEmpty, resume != id, !seen.insert(resume).inserted { return nil }
            session = child
        }
        guard !seen.contains(relation.id), CodexSubagentItemProjection.validID(relation.id) != nil,
              relation.parentThreadID == session.id || (session.resumeID != nil && relation.parentThreadID == session.resumeID)
                || (ancestors.isEmpty && relation.parentThreadID == nil) else { return nil }
        if !ancestors.isEmpty {
            guard let edge = contextStore.context(for: parent)?.subagents.first(where: { $0.id == relation.id }),
                  edge.parentThreadID == relation.parentThreadID else { return nil }
        }
        if let child = sessionsByID[relation.id], !relation.harnessMember && relation.claude == nil {
            guard validRelatedChild(child, of: session, ancestors: ancestors, seen: seen) else { return nil }
        }
        return session
    }

    private func validRelatedChild(
        _ child: AgentSession, of parent: AgentSession, ancestors: [SessionID], seen: Set<SessionID>
    ) -> Bool {
        guard SessionRuntimePresentation.listPresentation(for: child)?.kind == SessionRuntimePresentation(session: parent).kind,
              child.runtimeProvider == nil || parent.runtimeProvider == nil || child.runtimeProvider == parent.runtimeProvider,
              child.parentThreadID == parent.id || (parent.resumeID != nil && child.parentThreadID == parent.resumeID)
                || (ancestors.isEmpty && child.parentThreadID == nil),
              !seen.contains(child.resumeID ?? child.id) else { return false }
        return ancestors.isEmpty || sameRelatedWorkspace(child, parent)
    }

    private func sameRelatedWorkspace(_ child: AgentSession, _ parent: AgentSession) -> Bool {
        guard !child.dir.isEmpty, !parent.dir.isEmpty else { return false }
        if child.dir == parent.dir { return true }
        guard let workspace = workspaceForPath(parent.dir), let next = workspaceForPath(child.dir) else { return false }
        return workspace.id == next.id
    }

    func usesLocalMemberDetails(
        _ relation: SessionContextSubagent, parent: SessionID, ancestors: [SessionID] = []
    ) -> Bool {
        guard !contextStore.isDisplayedTurnSuperseded(relation, parent: parent),
              let session = relatedParent(relation, parent: parent, ancestors: ancestors) else { return true }
        let provider = SessionRuntimePresentation(session: session).kind
        if provider == .claude || provider == .deepSeek || relation.harnessMember { return true }
        let child = sessionsByID[relation.id]
        if let child, SessionRuntimePresentation(session: child).kind != provider { return true }
        if relation.swarm != nil || provider == .antigravity {
            guard let child, child.runtimeProvider == "agy", provider == .antigravity,
                  let owner = child.parentThreadID, owner == parent || owner == session.resumeID else { return true }
        }
        return false
    }

    func prepareRelatedSession(
        _ relation: SessionContextSubagent,
        parentSessionID: SessionID,
        ancestors: [SessionID] = []
    ) async -> AgentSession? {
        let hostScope = appStore.activeHostScope
        guard let parent = relatedParent(relation, parent: parentSessionID, ancestors: ancestors),
              !usesLocalMemberDetails(relation, parent: parentSessionID, ancestors: ancestors),
              !Task.isCancelled, CodexSubagentItemProjection.validID(relation.id) != nil,
              relation.id != parent.id, relation.id != parent.resumeID,
              relation.parentThreadID == nil || relation.parentThreadID == parent.id || relation.parentThreadID == parent.resumeID
        else { return nil }
        stopRelatedSessionObservation()
        relatedSessionSocketID = relation.id
        let generation = relatedSessionSocketGeneration
        defer {
            if relatedSessionSocketGeneration == generation, relatedSessionSocket == nil {
                stopRelatedSessionObservation(sessionID: relation.id)
            }
        }
        func isCurrent() -> Bool {
            !Task.isCancelled && appStore.activeHostScope == hostScope
                && !usesLocalMemberDetails(relation, parent: parentSessionID, ancestors: ancestors)
                && relatedSessionSocketID == relation.id && relatedSessionSocketGeneration == generation
        }

        // gateway 重启后连接级 receiver 授权会丢失。先刷新父历史，现代
        // thread/turns/list 与旧版 thread/read 都会重新登记 receiverThreadIds。
        if ancestors.isEmpty {
            _ = await loadHistory(for: parent, quiet: true, force: true)
        }
        guard isCurrent() else { return nil }

        do {
            let client = try clientFactory()
            if let route = client.rememberedRuntimeRoute(forSessionID: relation.id),
               Self.normalizedRuntimeProvider(route) != SessionRuntimePresentation(session: parent).kind.rawValue { return nil }
            let response = try await client.session(
                id: relation.id,
                afterSeq: replayWatermark(for: relation.id)
            )
            guard isCurrent() else { return nil }
            var child = response.session
            let path = ancestors + [parent.id]
            let seen = Set(path + path.compactMap { sessionsByID[$0]?.resumeID?.trimmedNonEmpty })
            guard child.id == relation.id,
                  validRelatedChild(child, of: parent, ancestors: ancestors, seen: seen) else { return nil }
            if projectsByID[child.projectID] == nil,
               sidebarProjectsByID[child.projectID] == nil {
                child = session(child, in: workspaceForSession(parent))
            }
            child.parentThreadID = child.parentThreadID ?? relation.parentThreadID ?? parentSessionID
            child.appServerSessionID = child.appServerSessionID ?? relation.sessionID
            child.agentNickname = child.agentNickname ?? relation.nickname
            child.agentRole = child.agentRole ?? relation.role
            // 父事件与 child read 任一来源明确只读时都取更严格值；两边都明确
            // 可写才允许普通会话控制链路重新开放写入，未知则 fail-closed。
            child.canAcceptDirectInput = ancestors.isEmpty && child.canAcceptDirectInput == true
                && relation.canAcceptDirectInput == true
            upsert(child)
            guard await loadHistory(for: child, quiet: true, force: true), isCurrent() else { return nil }
            let current = sessionsByID[child.id] ?? child
            observeRelatedSession(current)
            return current
        } catch {
            guard isCurrent() else { return nil }
            setErrorMessage(for: error)
            return nil
        }
    }

    func observeRelatedSession(_ session: AgentSession) {
        guard !session.isLocalDraft,
              !isAppInBackground,
              !isNetworkUnavailable,
              connectionTermination == nil,
              !appStore.requiresRePairing
        else {
            return
        }
        if relatedSessionSocketID == session.id, relatedSessionSocket != nil {
            return
        }
        stopRelatedSessionObservation()
        relatedSessionSocketGeneration &+= 1
        let generation = relatedSessionSocketGeneration
        let lease = HostSessionLease(hostScope: appStore.activeHostScope, sessionID: session.id)
        let socket = sessionWebSocketFactory?(session) ?? webSocketFactory()
        socket.onStatus = { [weak self] status in
            guard case .terminated(let reason) = status else { return }
            Task { @MainActor in
                guard let self,
                      self.relatedSessionSocketGeneration == generation,
                      self.relatedSessionSocketID == session.id else { return }
                self.stopRelatedSessionObservation(sessionID: session.id)
                if reason == .credentialsInvalid {
                    self.terminateConnection(reason)
                }
            }
        }
        socket.onEvent = { [weak self] event in
            Task { @MainActor in
                guard let self,
                      self.relatedSessionSocketGeneration == generation,
                      self.relatedSessionSocketID == session.id else { return }
                await self.applyRuntimeEvent(event, lease: lease)
            }
        }
        // 次级阅读区绝不发送 turn/control；失败回调只需保持 no-op。
        socket.onSendAccepted = { _ in }
        socket.onSendFailure = { _, _ in }
        socket.onTurnSendOutcome = { _, _ in }
        socket.onGuidanceFallbackToTurnStart = { _ in }
        socket.onApprovalDecisionFailure = { _, _ in }
        socket.onUserInputResponseFailure = { _, _, _ in }
        socket.onControlFailure = { _ in }
        relatedSessionSocket = socket
        relatedSessionSocketID = session.id
        resumeHistoryItemEnrichmentIfNeeded(sessionID: session.id)
        socket.connect(
            sessionID: session.id,
            replayBufferedEvents: false,
            afterSequence: historySnapshotSeqBySessionID[session.id],
            historyReplayBoundary: historyReplayBoundaryBySessionID[session.id]
        )
    }

    func stopRelatedSessionObservation(sessionID: SessionID? = nil) {
        if let sessionID, relatedSessionSocketID != sessionID {
            return
        }
        relatedSessionSocketGeneration &+= 1
        if let leaf = relatedSessionSocketID, leaf != selectedSessionID {
            pauseHistoryItemEnrichment(sessionID: leaf)
        }
        relatedSessionSocketID = nil
        let socket = relatedSessionSocket
        relatedSessionSocket = nil
        socket?.disconnect()
    }
}
