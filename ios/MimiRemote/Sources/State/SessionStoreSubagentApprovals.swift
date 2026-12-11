import Foundation

extension SessionStore {
    /// 主会话与子 Agent 审批共用决策入口。
    /// 子 Agent 通常只读，不能用 `canControlSession(child)`；改为经可控父会话/当前连接回传。
    func decideApproval(_ approval: ApprovalSummary, decision: String) {
        let owningSessionID = approval.owningSessionID
            ?? selectedSession?.id
        guard let owningSessionID else {
            setErrorMessage(L10n.text("ui.approval_failed_websocket_not_connected"))
            return
        }
        let owningSession = sessionsByID[owningSessionID]
        let controlSession = approvalControlSession(for: owningSessionID, owning: owningSession)
        guard let controlSession else {
            setErrorMessage(L10n.text("ui.this_session_is_running_on_another_client_please_d0b49af6"))
            return
        }
        guard controlSession.isRunning || owningSession?.status == SessionStatus.waitingForApproval.rawValue
            || selectedSession?.isRunning == true else {
            setErrorMessage(L10n.text("ui.approval_failed_websocket_not_connected"))
            return
        }
        let relatedSocket: (any SessionWebSocketClient)? = relatedSessionSocketID == owningSessionID
            ? relatedSessionSocket
            : nil
        guard let socket = readyWebSocket(for: controlSession)
            ?? selectedSession.flatMap({ readyWebSocket(for: $0) })
            ?? relatedSocket else {
            AppDiagnostics.record(stage: .approval, result: .failed, reason: .notConnected)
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
        if isAccepting, let owningSession {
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

    /// 当前选中父会话目录里、尚未解决的子 Agent 审批（与主会话 pendingApproval 分离）。
    func pendingRelatedSubagentApprovals(for sessionID: SessionID?) -> [(subagent: SessionContextSubagent, approval: ApprovalSummary)] {
        guard let sessionID,
              let context = contextStore.context(for: sessionID) else {
            return []
        }
        return context.subagents.compactMap { relation in
            let live = sessionsByID[relation.id]?.pendingApproval
            let approval = relation.pendingApproval ?? live
            guard let approval else { return nil }
            let attributed = approval.attributed(
                owningSessionID: approval.owningSessionID ?? relation.id,
                parentSessionID: approval.parentSessionID ?? sessionID,
                nickname: approval.sourceSubagentNickname ?? relation.nickname,
                role: approval.sourceSubagentRole ?? relation.role
            )
            var labeled = relation
            labeled.pendingApproval = attributed
            return (labeled, attributed)
        }
    }

    private func approvalControlSession(
        for owningSessionID: SessionID,
        owning: AgentSession?
    ) -> AgentSession? {
        if let owning, canControlSession(owning) {
            return owning
        }
        if let selected = selectedSession, canControlSession(selected) {
            return selected
        }
        let parentID = owning?.parentThreadID
            ?? owning?.context?.parentThreadID
            ?? contextStore.context(for: owningSessionID)?.parentThreadID
        if let parentID,
           let parent = sessionsByID[parentID],
           canControlSession(parent) {
            return parent
        }
        // 只读子 Agent：只要宿主连接仍在，就允许回传审批，不开放 turn/start。
        if let owning, owning.isSubagentThread || owning.isSubagent == true {
            return selectedSession ?? owning
        }
        return nil
    }
}
