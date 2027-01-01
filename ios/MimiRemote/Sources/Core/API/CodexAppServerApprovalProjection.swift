import Foundation

// The UI item ID is not the JSON-RPC ID. Preserve its type and owner even
// when several sessions share one connection.
struct CodexPendingRequestKey: Hashable {
    let sessionID: SessionID
    let rpcID: CodexAppServerRequestID
}

// 审批、用户输入与 MCP 反向请求的挂起登记、校验与响应构造集中在同一投影边界。
extension CodexAppServerSessionRuntime {
    func pendingInteractionEvents(sessionID: SessionID) -> [AgentEvent] {
        var seenApprovalRequestIDs: Set<CodexAppServerRequestID> = []
        let approvalEvents = pendingApprovalRequestsByID.values.compactMap { request -> AgentEvent? in
            guard approvalSessionID(for: request) == sessionID,
                  memberApprovalSource(request) == nil,
                  seenApprovalRequestIDs.insert(request.id).inserted else {
                return nil
            }
            return projector.project(request)
        }
        let userInputEvents = orderedInputs(for: sessionID).compactMap { request -> AgentEvent? in
            guard let event = projector.project(request) else { return nil }
            return attributingMemberInput(event, request: request)
        }
        return approvalEvents + userInputEvents
    }

    // A coordinator exposes one form at a time. Re-attachment must finish
    // on the same form as live delivery, regardless of dictionary iteration.
    private func orderedInputs(for session: SessionID) -> [CodexAppServerServerRequest] {
        inputPresentations.filter { $0.key.sessionID == session }
            .sorted { $0.value.order < $1.value.order }
            .compactMap { pendingUserInputRequestsByID[$0.key] }
    }

    private func attributingMemberInput(
        _ event: AgentEvent, request: CodexAppServerServerRequest
    ) -> AgentEvent {
        guard case .userInputRequest(let input, let metadata) = event,
              let member = memberApprovalSource(request),
              let id = userInputRequestID(for: request),
              input.threadID == approvalSessionID(for: request) else { return event }
        return .userInputRequest(AgentUserInputRequest(
            id: id, threadID: input.threadID, turnID: input.turnID, itemID: input.itemID,
            questions: input.questions, sourceMemberID: member
        ), metadata)
    }

    // agy and Claude multiplex member approvals on the coordinator's connection.
    // A human-readable prefix cannot establish a member identity.
    func memberApprovalSource(_ request: CodexAppServerServerRequest) -> SessionID? {
        guard let params = request.params?.objectValue,
              let owner = CodexSubagentItemProjection.validID(params["threadId"]?.stringValue),
              owner == approvalSessionID(for: request) else { return nil }
        let member: String?
        switch (runtimeProvider, params["sourceKind"]?.stringValue) {
        case ("agy", "swarm_member"):
            member = CodexSubagentItemProjection.validID(params["swarmMemberId"]?.stringValue)
        case ("claude", "claude_agent"):
            member = ClaudeProgressProjection.memberID(params["claudeMemberId"]?.stringValue)
        default:
            return nil
        }
        return member == owner ? nil : member
    }

    private func interactionItemID(_ request: CodexAppServerServerRequest) -> String {
        let params = request.params?.objectValue ?? [:]
        for key in ["itemId", "item_id", "requestId", "request_id", "callId", "approvalId"] {
            if let value = params[key]?.stringValue { return value }
        }
        return params["item"]?.objectValue?["id"]?.stringValue ?? request.id.description
    }

    func approvalID(for request: CodexAppServerServerRequest) -> String? {
        request.params?.objectValue?["approvalId"]?.stringValue ?? interactionItemID(request)
    }

    private func nativeUserInputAlias(_ request: CodexAppServerServerRequest) -> String {
        request.method == "mcpServer/elicitation/request" ? request.id.description : interactionItemID(request)
    }

    private func userInputRequestID(for request: CodexAppServerServerRequest) -> String? {
        guard let key = pendingRequestKey(for: request), pendingUserInputRequestsByID[key] == request else { return nil }
        return inputPresentations[key]?.id
    }

    func pendingRequestKey(for request: CodexAppServerServerRequest) -> CodexPendingRequestKey? {
        guard let owner = approvalSessionID(for: request), !owner.isEmpty, request.id != .null else { return nil }
        return CodexPendingRequestKey(sessionID: owner, rpcID: request.id)
    }

    func rememberPendingApprovalRequest(_ request: CodexAppServerServerRequest) {
        guard isApprovalLikeServerRequest(request), let key = pendingRequestKey(for: request) else { return }
        if pendingApprovalRequestsByID[key] != request,
           let previous = activeApprovalTickets.removeValue(forKey: key) {
            publishSubagentApprovals(previous)
        }
        pendingApprovalRequestsByID[key] = request
    }

    func removePendingApprovalRequest(_ request: CodexAppServerServerRequest) {
        guard let key = pendingRequestKey(for: request), pendingApprovalRequestsByID[key] == request else { return }
        pendingApprovalRequestsByID.removeValue(forKey: key)
        if let ticket = activeApprovalTickets.removeValue(forKey: key) {
            publishSubagentApprovals(ticket)
        }
    }

    @discardableResult
    func rememberPendingUserInputRequest(_ request: CodexAppServerServerRequest) -> Bool {
        guard isUserInputServerRequest(request), let key = pendingRequestKey(for: request) else { return false }
        let previous = pendingUserInputRequestsByID[key]
        let member = memberApprovalSource(request)
        // The bridge may replay A while B is being filled in. Reattaching a
        // page already restores the outstanding forms from the pending table.
        if member != nil, previous?.method == request.method, previous?.params == request.params { return false }
        if previous == request { return true }
        let oldMember = previous.flatMap(memberApprovalSource)
        // Different workers can share an itemId. Only a live, typed RPC owns
        // this opaque UI identifier. Neither field changes on the wire.
        interactionOrder &+= 1
        let id = member == nil ? nativeUserInputAlias(request) : UUID().uuidString
        inputPresentations[key] = (id, interactionOrder)
        pendingUserInputRequestsByID[key] = request
        if let oldMember, oldMember != member {
            publishSubagentApprovals(child: oldMember, parent: key.sessionID)
        }
        publishMemberQuestion(request, key: key)
        return true
    }

    func removePendingUserInputRequest(_ request: CodexAppServerServerRequest) {
        guard let key = pendingRequestKey(for: request), pendingUserInputRequestsByID[key] == request else { return }
        pendingUserInputRequestsByID.removeValue(forKey: key)
        inputPresentations[key] = nil
        publishMemberQuestion(request, key: key)
    }

    private func publishMemberQuestion(_ request: CodexAppServerServerRequest, key: CodexPendingRequestKey) {
        if let source = memberApprovalSource(request) {
            publishSubagentApprovals(child: source, parent: key.sessionID)
        } else {
            publishSubagentApprovals(child: key.sessionID)
        }
    }

    private func resolutionKey(
        _ params: [String: CodexAppServerJSONValue]
    ) -> CodexPendingRequestKey? {
        let owner = approvalSessionID(from: params)
        if let value = params["requestId"] ?? params["request_id"] ?? params["id"] {
            let rpcID: CodexAppServerRequestID
            switch value {
            case .int(let id): rpcID = .int(id)
            case .string(let id) where !id.isEmpty: rpcID = .string(id)
            default: return nil
            }
            if let owner { return CodexPendingRequestKey(sessionID: owner, rpcID: rpcID) }
            // Legacy unscoped notifications can resolve only an unambiguous RPC.
            let matches = pendingApprovalRequestsByID.keys.filter { $0.rpcID == rpcID }
                + pendingUserInputRequestsByID.keys.filter { $0.rpcID == rpcID }
            return matches.count == 1 ? matches.first : nil
        }
        guard let owner,
              let alias = (params["approvalId"] ?? params["itemId"] ?? params["item_id"])?.stringValue,
              !alias.isEmpty else { return nil }
        var matches = pendingApprovalRequestsByID.compactMap { key, request in
            key.sessionID == owner && approvalID(for: request) == alias ? key : nil
        }
        if params["approvalId"] == nil {
            matches += pendingUserInputRequestsByID.compactMap { key, request in
                key.sessionID == owner && nativeUserInputAlias(request) == alias ? key : nil
            }
        }
        return matches.count == 1 ? matches.first : nil
    }

    func clearResolvedServerRequest(from notification: CodexAppServerNotification) -> CodexAppServerResolvedServerRequests {
        var resolved = CodexAppServerResolvedServerRequests()
        guard notification.method == "serverRequest/resolved",
              let key = resolutionKey(notification.params?.objectValue ?? [:]) else { return resolved }
        let approval = pendingApprovalRequestsByID[key]
        let input = pendingUserInputRequestsByID[key]
        guard approval == nil || input == nil else { return resolved }
        resolvedServerRequestTombstonesByKey[key] = Date()
        pruneInteractionTombstones()
        if let approval {
            removePendingApprovalRequest(approval)
            resolved.approvalSessionIDs = [key.sessionID]
            resolved.approvalRequests = [approval]
            if let id = approvalID(for: approval) {
                discardBufferedResolvedInteractionRequests(sessionID: key.sessionID, requestIDs: [id], approval: true)
            }
        } else if let input, let id = userInputRequestID(for: input) {
            removePendingUserInputRequest(input)
            resolved.userInputSessionIDs = [key.sessionID]
            resolved.userInputRequests = [(input, id)]
            discardBufferedResolvedInteractionRequests(sessionID: key.sessionID, requestIDs: [id], approval: false)
        }
        return resolved
    }

    func clearAllPendingServerRequests() -> CodexAppServerResolvedServerRequests {
        let approvalSessionIDs = uniqueStrings(pendingApprovalRequestsByID.values.compactMap { request in
            approvalSessionID(for: request)
        })
        let userInputSessionIDs = uniqueStrings(pendingUserInputRequestsByID.values.compactMap { request in
            approvalSessionID(for: request)
        })
        var queues = Set(activeApprovalTickets.values.compactMap { ticket -> ApprovalQueue? in
            guard let member = ticket.memberID, let parent = ticket.approval.parentSessionID else { return nil }
            return ApprovalQueue(parent: parent, child: member)
        })
        for (key, request) in pendingUserInputRequestsByID {
            if let source = memberApprovalSource(request) {
                queues.insert(ApprovalQueue(parent: key.sessionID, child: source))
            }
        }
        pendingUserInputRequestsByID.removeAll(keepingCapacity: false)
        inputPresentations.removeAll()
        activeApprovalTickets.removeAll()
        // Publish the reset before the empty queue projection drops approval-only rows.
        memberIndexObserver?(.reset(runtimeProvider))
        for queue in queues { publishSubagentApprovals(child: queue.child, parent: queue.parent) }
        for child in userInputSessionIDs { publishSubagentApprovals(child: child) }
        subagentParentByID.removeAll()
        resolvedServerRequestTombstonesByKey.removeAll()
        pendingApprovalRequestsByID.removeAll(keepingCapacity: false)
        return CodexAppServerResolvedServerRequests(approvalSessionIDs: approvalSessionIDs, userInputSessionIDs: userInputSessionIDs)
    }

    @discardableResult
    func applyPendingInteractionToSession(_ event: AgentEvent, preservingStatus: Bool = false) -> AgentSession? {
        switch event {
        case .approvalRequest(let request, let metadata):
            guard let sessionID = metadata.sessionID else { return nil }
            return withUpdatedSession(sessionID, emitting: preservingStatus ? .local : .snapshot) { session in
                if !preservingStatus { session.status = SessionStatus.waitingForApproval.rawValue }
                session.activeTurnID = metadata.turnID ?? session.activeTurnID
                let parentID = session.parentThreadID
                session.pendingApproval = ApprovalSummary(
                    id: request.id, title: request.title, body: request.body, kind: request.kind,
                    risk: request.risk, count: nil, availableDecisions: request.availableDecisions,
                    persistentPermissionRules: request.persistentPermissionRules,
                    alwaysAllowLabel: request.alwaysAllowLabel,
                    alwaysAllowScopeUncertain: request.alwaysAllowScopeUncertain,
                    owningSessionID: sessionID,
                    parentSessionID: parentID,
                    sourceSubagentNickname: session.agentNickname,
                    sourceSubagentRole: session.agentRole
                )
            }
        case .userInputRequest(let request, let metadata):
            guard let sessionID = metadata.sessionID else { return nil }
            return withUpdatedSession(sessionID, emitting: preservingStatus ? .local : .snapshot) { session in
                if !preservingStatus { session.status = SessionStatus.waitingForInput.rawValue }
                session.activeTurnID = metadata.turnID ?? session.activeTurnID
                session.pendingUserInput = request
            }
        default:
            return nil
        }
    }

    func interactionPreservesBaseStatus(_ request: CodexAppServerServerRequest) -> Bool {
        guard isTurnIndependentMCPElicitation(request),
              let sessionID = approvalSessionID(for: request) else { return false }
        return contextsBySessionID[sessionID]?.activeTurnID == nil
    }

    func emitPendingInteraction(_ event: AgentEvent, request: CodexAppServerServerRequest) {
        if case .approvalRequest(let value, _) = event, memberApprovalSource(request) != nil {
            // Never overwrite a concurrent coordinator approval or replay a
            // member as an actionable main-session approval.
            if let key = pendingRequestKey(for: request), pendingApprovalRequestsByID[key] == request {
                registerSubagentApproval(value, key: key)
            }
            return
        }
        let event = attributingMemberInput(event, request: request)
        let preservesStatus = interactionPreservesBaseStatus(request)
        let canonical = applyPendingInteractionToSession(event, preservingStatus: preservesStatus)
        emit(event)
        // 无页面订阅时也要推会话快照，否则子 Agent 审批只进缓冲区，父会话侧栏/Composer 看不到。
        // EventReducer 会把 request 解释成 turn 内等待态；独立 MCP 需用 canonical 快照恢复原状态。
        if let canonical { emit(.session(canonical)) }
        if case .approvalRequest(let value, _) = event,
           let key = pendingRequestKey(for: request), pendingApprovalRequestsByID[key] == request {
            registerSubagentApproval(value, key: key)
        }
    }

    func recordSubagentOwnership(from item: [String: CodexAppServerJSONValue], parent: SessionID) {
        guard runtimeProvider == "codex" else { return }
        switch item["type"]?.stringValue {
        case "subAgentActivity":
            if let id = CodexSubagentItemProjection.lifecycleChildID(from: item, parent: parent) {
                recordSubagentOwner(child: id, parent: parent)
            }
        case "collabAgentToolCall":
            guard ["spawnAgent", "spawn_agent"].contains(item["tool"]?.stringValue ?? ""),
                  item["senderThreadId"] == nil || item["senderThreadId"]?.stringValue == parent else { return }
            for receiver in item["receiverThreadIds"]?.arrayValue ?? [] {
                if let id = receiver.stringValue { recordSubagentOwner(child: id, parent: parent) }
            }
        default: break
        }
    }

    func recordSubagentOwner(child: SessionID, parent: SessionID) {
        guard runtimeProvider == "codex", child != parent, !child.isEmpty, !parent.isEmpty,
              child == child.trimmingCharacters(in: .whitespacesAndNewlines),
              parent == parent.trimmingCharacters(in: .whitespacesAndNewlines),
              subagentParentByID[child] == nil else { return }
        var ancestor: SessionID? = parent
        while let id = ancestor {
            if id == child { return }
            ancestor = subagentParentByID[id]
        }
        if let other = contextsBySessionID[child]?.session.parentThreadID, other != parent { return }
        subagentParentByID[child] = parent
        if pendingUserInputRequestsByID.keys.contains(where: { $0.sessionID == child }) {
            publishSubagentApprovals(child: child)
        } else if !pendingUserInputRequestsByID.isEmpty || !activeApprovalTickets.isEmpty {
            publishMemberQueues()
        }
        // The server request can precede the spawn record on the other pump.
        for (key, request) in pendingApprovalRequestsByID where key.sessionID == child {
            if case .approvalRequest(let value, _) = projector.project(request) {
                registerSubagentApproval(value, key: key)
            }
        }
    }

    private func registerSubagentApproval(_ value: AgentApprovalRequest, key: CodexPendingRequestKey) {
        guard let request = pendingApprovalRequestsByID[key], activeApprovalTickets[key] == nil else { return }
        let source = memberApprovalSource(request)
        let parent: SessionID
        let nickname: String?
        let role: String?
        if source != nil {
            parent = key.sessionID
            let params = request.params?.objectValue
            nickname = CodexSubagentItemProjection.preview(
                runtimeProvider == "claude" ? params?["claudeMemberNickname"]?.stringValue
                    : (params?["swarmMember"]?.stringValue ?? params?["agentNickname"]?.stringValue)
            )
            role = nil
        } else {
            guard runtimeProvider == "codex", let owner = subagentParentByID[key.sessionID],
                  owner != key.sessionID, !owner.isEmpty else { return }
            parent = owner
            let child = contextsBySessionID[key.sessionID]?.session
            nickname = child?.agentNickname
            role = child?.agentRole
        }
        let summary = ApprovalSummary(
            id: value.id, title: value.title, body: value.body, kind: value.kind, risk: value.risk,
            count: nil, availableDecisions: value.availableDecisions,
            persistentPermissionRules: value.persistentPermissionRules,
            alwaysAllowLabel: value.alwaysAllowLabel,
            alwaysAllowScopeUncertain: value.alwaysAllowScopeUncertain,
            owningSessionID: key.sessionID, parentSessionID: parent,
            sourceSubagentNickname: nickname, sourceSubagentRole: role
        )
        interactionOrder &+= 1
        let ticket = SubagentApproval(id: UUID(), approval: summary, order: interactionOrder, sourceMemberID: source)
        activeApprovalTickets[key] = ticket
        publishSubagentApprovals(ticket)
    }

    private func subagentApprovalEvent(child: SessionID, parent: SessionID) -> AgentEvent {
        var member = SessionContextSubagent(id: child, parentThreadID: parent)
        member.liveApprovals = activeApprovalTickets.values.filter { ticket in
            ticket.memberID == child && ticket.approval.parentSessionID == parent
        }.sorted { $0.order < $1.order }
        member.liveInputCount = pendingUserInputRequestsByID.filter { key, request in
            if let source = memberApprovalSource(request) { return key.sessionID == parent && source == child }
            return key.sessionID == child && subagentParentByID[child] == parent
        }.count
        member.pendingApproval = member.liveApprovals?.first?.approval
        member.nickname = member.pendingApproval?.sourceSubagentNickname
        if runtimeProvider == "agy" || runtimeProvider == "claude" {
            member.canAcceptDirectInput = false
        }
        let snapshot = SessionContextSnapshot(
            sessionID: parent, threadID: parent, subagents: [member], updatedAt: Date()
        )
        return .sessionContext(snapshot, metadata(threadID: parent, turnID: nil))
    }

    private struct ApprovalQueue: Hashable {
        let parent: SessionID
        let child: SessionID
    }

    private func publishSubagentApprovals(_ ticket: SubagentApproval) {
        guard let child = ticket.memberID, let parent = ticket.approval.parentSessionID else { return }
        publishSubagentApprovals(child: child, parent: parent)
    }

    private func publishSubagentApprovals(child: SessionID, parent explicitParent: SessionID? = nil) {
        guard let parent = explicitParent ?? subagentParentByID[child] else { return }
        publishMemberQueues()
        // A queue is a live permission snapshot. Never buffer old tickets as history.
        guard let subscribers = eventMailboxesBySessionID[parent] else { return }
        let event = subagentApprovalEvent(child: child, parent: parent)
        for (token, mailbox) in subscribers where !isDeferredStateReplay(sessionID: parent, token: token) {
            mailbox.send(event)
        }
    }

    func replaySubagentApprovals(parent: SessionID, to mailbox: CodexAppServerEventMailbox) {
        let children = Set(activeApprovalTickets.values.compactMap { ticket in
            ticket.approval.parentSessionID == parent ? ticket.memberID : nil
        })
        let inputs = pendingUserInputRequestsByID.compactMap { key, request -> SessionID? in
            if let source = memberApprovalSource(request) { return key.sessionID == parent ? source : nil }
            return subagentParentByID[key.sessionID] == parent ? key.sessionID : nil
        }
        for child in children.union(inputs).sorted() {
            mailbox.send(subagentApprovalEvent(child: child, parent: parent))
        }
    }

    func respondToSubagentApproval(parent: SessionID, ticket: SubagentApproval, decision: String) async throws {
        guard ticket.approval.parentSessionID == parent,
              let child = ticket.memberID, child != parent,
              let key = activeApprovalTickets.first(where: { $0.value == ticket })?.key,
              key.sessionID == ticket.approval.owningSessionID,
              !ticket.submitted, let request = pendingApprovalRequestsByID[key],
              let connection else {
            throw CodexAppServerSessionRuntimeError.approvalNotFound(ticket.approval.id)
        }
        if let source = ticket.sourceMemberID {
            guard key.sessionID == parent, memberApprovalSource(request) == source else {
                throw CodexAppServerSessionRuntimeError.approvalNotFound(ticket.approval.id)
            }
        } else {
            guard runtimeProvider == "codex", subagentParentByID[child] == parent,
                  (contextsBySessionID[child]?.session.parentThreadID ?? parent) == parent else {
                throw CodexAppServerSessionRuntimeError.approvalNotFound(ticket.approval.id)
            }
        }
        try await sendApproval(request, key: key, decision: decision, over: connection)
    }

    // The reply frame carries only the typed RPC ID, never a session ID.
    private func isUniqueWireRequest(_ id: CodexAppServerRequestID) -> Bool {
        pendingApprovalRequestsByID.keys.filter { $0.rpcID == id }.count
            + pendingUserInputRequestsByID.keys.filter { $0.rpcID == id }.count == 1
    }

    private func sendApproval(
        _ request: CodexAppServerServerRequest, key: CodexPendingRequestKey,
        decision: String, over current: CodexAppServerConnection
    ) async throws {
        guard connection === current, !isRetired, pendingApprovalRequestsByID[key] == request,
              isUniqueWireRequest(key.rpcID), activeApprovalTickets[key]?.submitted != true else {
            throw CodexAppServerSessionRuntimeError.approvalNotFound(approvalID(for: request) ?? request.id.description)
        }
        let ticket = activeApprovalTickets[key]
        if let ticket {
            activeApprovalTickets[key]?.submitted = true
            publishSubagentApprovals(ticket)
        }
        let result = approvalResponse(
            method: request.method, params: request.params?.objectValue ?? [:],
            decision: normalizeApprovalDecision(decision)
        )
        do {
            try await current.respond(to: request, result: result)
        } catch {
            if let ticket, activeApprovalTickets[key]?.id == ticket.id {
                activeApprovalTickets[key] = ticket
                publishSubagentApprovals(ticket)
            }
            throw error
        }
    }

    @discardableResult
    func emitApprovalResolved(
        sessionID: SessionID,
        resolvedApprovalID: String? = nil,
        preservingStatus: Bool = false
    ) -> Bool {
        let context = contextsBySessionID[sessionID]
        let currentID = context?.session.pendingApproval?.id
        if let resolvedApprovalID, let currentID, currentID != resolvedApprovalID {
            return false
        }
        let isTerminal = context.map {
            isTerminalSessionStatus($0.session.status) || $0.session.status == SessionStatus.closed.rawValue
        } == true
        let shouldPreserveStatus = preservingStatus
            || (isTerminal && currentID != nil && context?.activeTurnID == nil)
        guard !isTerminal || shouldPreserveStatus else { return false }
        let parentID = context?.session.parentThreadID
        let updated = withUpdatedSession(sessionID, emitting: shouldPreserveStatus ? .local : .snapshot) { session in
            session.pendingApproval = nil
            if !shouldPreserveStatus {
                session.status = session.pendingUserInput == nil
                    ? SessionStatus.running.rawValue
                    : SessionStatus.waitingForInput.rawValue
            }
        }
        emit(.approvalResolved(AgentEventMetadata(
            seq: nil,
            sessionID: sessionID,
            turnID: nil,
            itemID: nil,
            messageID: nil,
            clientMessageID: nil,
            revision: nil,
            createdAt: Date()
        )))
        if let updated { emit(.session(updated)) }
        if let parentID, !parentID.isEmpty {
            emit(.sessionContext(
                SessionContextSnapshot(
                    sessionID: parentID,
                    threadID: parentID,
                    subagents: [
                        SessionContextSubagent(
                            id: sessionID,
                            parentThreadID: parentID,
                            status: shouldPreserveStatus ? updated?.status : nil,
                            clearsPendingApproval: true,
                            resolvedApprovalID: resolvedApprovalID ?? currentID
                        )
                    ],
                    updatedAt: Date()
                ),
                AgentEventMetadata(
                    seq: nil,
                    sessionID: parentID,
                    turnID: nil,
                    itemID: nil,
                    messageID: nil,
                    clientMessageID: nil,
                    revision: nil,
                    createdAt: Date()
                )
            ))
        }
        _ = shouldPreserveStatus
        return true
    }

    @discardableResult
    func emitUserInputResolved(
        sessionID: SessionID,
        skipped: Bool,
        resolvedRequestID: String? = nil,
        preservingStatus: Bool = false
    ) -> Bool {
        let context = contextsBySessionID[sessionID]
        let currentID = context?.session.pendingUserInput?.id
        if let resolvedRequestID, let currentID, currentID != resolvedRequestID {
            return false
        }
        let isTerminal = context.map {
            isTerminalSessionStatus($0.session.status) || $0.session.status == SessionStatus.closed.rawValue
        } == true
        let shouldPreserveStatus = preservingStatus
            || (isTerminal && currentID != nil && context?.activeTurnID == nil)
        guard !isTerminal || shouldPreserveStatus else { return false }
        let updated = withUpdatedSession(sessionID, emitting: shouldPreserveStatus ? .local : .snapshot) { session in
            session.pendingUserInput = nil
            if !shouldPreserveStatus {
                session.status = session.pendingApproval == nil
                    ? SessionStatus.running.rawValue
                    : SessionStatus.waitingForApproval.rawValue
            }
        }
        emit(.userInputResolved(AgentEventMetadata(
            seq: nil,
            sessionID: sessionID,
            turnID: nil,
            itemID: nil,
            messageID: nil,
            clientMessageID: nil,
            revision: nil,
            createdAt: Date()
        ), skipped: skipped))
        if shouldPreserveStatus, let updated { emit(.session(updated)) }
        return true
    }

    func remainingPendingApprovalRequest(sessionID: SessionID, turnID: TurnID?) -> CodexAppServerServerRequest? {
        Set(pendingApprovalRequestsByID.values).first {
            memberApprovalSource($0) == nil && approvalSessionID(for: $0) == sessionID && pendingRequest($0, matchesTurnID: turnID)
        }
    }

    func remainingPendingUserInputRequest(sessionID: SessionID, turnID: TurnID?) -> CodexAppServerServerRequest? {
        orderedInputs(for: sessionID).last { pendingRequest($0, matchesTurnID: turnID) }
    }

    func pendingRequest(_ request: CodexAppServerServerRequest, matchesTurnID turnID: TurnID?) -> Bool {
        guard let turnID else { return approvalTurnID(for: request) == nil }
        return approvalTurnID(for: request) == turnID
            || (approvalTurnID(for: request) == nil && !isTurnIndependentMCPElicitation(request))
    }

    func pendingApproval(sessionID: SessionID, approvalID id: String) -> CodexAppServerServerRequest? {
        let matches = pendingApprovalRequestsByID.compactMap { key, request in
            key.sessionID == sessionID && memberApprovalSource(request) == nil && approvalID(for: request) == id ? request : nil
        }
        return matches.count == 1 ? matches.first : nil
    }

    func respondToApproval(sessionID: SessionID, approvalID id: String, decision: String) async throws {
        guard let request = pendingApproval(sessionID: sessionID, approvalID: id),
              let key = pendingRequestKey(for: request) else {
            throw CodexAppServerSessionRuntimeError.approvalNotFound(id)
        }
        let original = connection
        let current = try await ensureConnection()
        guard original == nil || original === current else {
            throw CodexAppServerSessionRuntimeError.approvalNotFound(id)
        }
        try await sendApproval(request, key: key, decision: decision, over: current)
    }

    func respondToUserInput(sessionID: SessionID, requestID: String, answers: [String: [String]]?) async throws {
        let matches = pendingUserInputRequestsByID.compactMap { key, request in
            key.sessionID == sessionID && userInputRequestID(for: request) == requestID ? request : nil
        }
        guard matches.count == 1, let request = matches.first, let key = pendingRequestKey(for: request) else {
            throw CodexAppServerSessionRuntimeError.userInputRequestNotFound(requestID)
        }
        let original = connection
        let current = try await ensureConnection()
        guard !isRetired, connection === current, original == nil || original === current,
              userInputRequestID(for: request) == requestID,
              pendingUserInputRequestsByID[key] == request, isUniqueWireRequest(key.rpcID) else {
            throw CodexAppServerSessionRuntimeError.userInputRequestNotFound(requestID)
        }
        if let answers {
            try await current.respond(to: request, result: userInputResponse(for: request, answers: answers))
        } else {
            guard runtimeProvider == "agy", request.method == "mcpServer/elicitation/request",
                  request.params?["mimiAgyForm"]?.boolValue == true else {
                throw CodexAppServerSessionRuntimeError.userInputRequestNotFound(requestID)
            }
            try await current.respond(to: request, result: .object(["action": .string("cancel")]))
        }
    }

    func approvalSessionID(for request: CodexAppServerServerRequest) -> SessionID? {
        approvalSessionID(from: request.params?.objectValue ?? [:])
    }

    func approvalTurnID(for request: CodexAppServerServerRequest) -> TurnID? {
        let params = request.params?.objectValue ?? [:]
        return params["turnId"]?.stringValue
            ?? params["turnID"]?.stringValue
            ?? params["turn_id"]?.stringValue
    }

    func approvalSessionID(from params: [String: CodexAppServerJSONValue]) -> SessionID? {
        CodexAppServerRequestScope.sessionID(in: params)
    }

    func uniqueStrings(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    func approvalResponse(
        method: String,
        params: [String: CodexAppServerJSONValue],
        decision: String
    ) -> CodexAppServerJSONValue {
        if method == "item/commandExecution/requestApproval" || method == "item/fileChange/requestApproval" {
            return .object(["decision": .string(decision)])
        }
        if method == "item/permissions/requestApproval" {
            let normalizedDecision = normalizeApprovalDecision(decision)
            let requested = params["permissions"]
            let granted: CodexAppServerJSONValue
            if normalizedDecision == "accept", let requested, isValidRequestedPermissionProfile(requested) {
                // 当前界面只提供“批准全部请求项”与“拒绝”。原请求对象经过本地结构校验后
                // 原样返回，因此不会生成 App Server 没有请求过的路径或网络权限。
                granted = requested
            } else {
                granted = .object([:])
            }
            return .object([
                "permissions": granted,
                "scope": .string("turn"),
                "strictAutoReview": .bool(true)
            ])
        }
        if method == "mcpServer/elicitation/request" {
            if CodexMCPToolApprovalProtocol.isToolCall(params) {
                return mcpToolApprovalResponse(params: params, decision: decision)
            }
            return .object([
                "action": .string(decision == "accept" ? "accept" : decision == "cancel" ? "cancel" : "decline"),
                "content": .null,
                "_meta": .null
            ])
        }
        return .object(["decision": .string(decision)])
    }

    func isValidRequestedPermissionProfile(_ value: CodexAppServerJSONValue) -> Bool {
        guard let profile = value.objectValue,
              hasOnlyKeys(profile, ["fileSystem", "network"])
        else {
            return false
        }
        if let fileSystem = profile["fileSystem"], !isNull(fileSystem) {
            guard let object = fileSystem.objectValue, isValidRequestedFileSystemPermissions(object) else {
                return false
            }
        }
        if let network = profile["network"], !isNull(network) {
            guard let object = network.objectValue,
                  hasOnlyKeys(object, ["enabled"]),
                  object["enabled"].map({ isNull($0) || $0.boolValue != nil }) ?? true
            else {
                return false
            }
        }
        return true
    }

    private func isValidRequestedFileSystemPermissions(
        _ object: [String: CodexAppServerJSONValue]
    ) -> Bool {
        guard hasOnlyKeys(object, ["entries", "globScanMaxDepth", "read", "write"]) else {
            return false
        }
        for key in ["read", "write"] {
            guard let value = object[key], !isNull(value) else { continue }
            guard let paths = value.arrayValue,
                  paths.allSatisfy({ strictNonEmptyString($0) != nil })
            else {
                return false
            }
        }
        if let depth = object["globScanMaxDepth"], !isNull(depth) {
            guard case .int(let value) = depth, value > 0 else {
                return false
            }
        }
        if let entries = object["entries"], !isNull(entries) {
            guard let values = entries.arrayValue,
                  values.allSatisfy(isValidRequestedFileSystemEntry)
            else {
                return false
            }
        }
        return true
    }

    private func isValidRequestedFileSystemEntry(_ value: CodexAppServerJSONValue) -> Bool {
        guard let object = value.objectValue,
              hasOnlyKeys(object, ["access", "path"]),
              let access = object["access"].flatMap(strictNonEmptyString),
              ["read", "write", "deny"].contains(access),
              let path = object["path"]?.objectValue,
              let type = path["type"].flatMap(strictNonEmptyString)
        else {
            return false
        }
        switch type {
        case "path":
            return hasOnlyKeys(path, ["type", "path"])
                && path["path"].flatMap(strictNonEmptyString) != nil
        case "glob_pattern":
            return hasOnlyKeys(path, ["type", "pattern"])
                && path["pattern"].flatMap(strictNonEmptyString) != nil
        case "special":
            guard hasOnlyKeys(path, ["type", "value"]),
                  let special = path["value"]?.objectValue,
                  let kind = special["kind"].flatMap(strictNonEmptyString)
            else {
                return false
            }
            switch kind {
            case "root", "minimal", "tmpdir", "slash_tmp":
                return hasOnlyKeys(special, ["kind"])
            case "project_roots":
                return hasOnlyKeys(special, ["kind", "subpath"])
                    && validOptionalString(special["subpath"])
            case "unknown":
                return hasOnlyKeys(special, ["kind", "path", "subpath"])
                    && special["path"].flatMap(strictNonEmptyString) != nil
                    && validOptionalString(special["subpath"])
            default:
                return false
            }
        default:
            return false
        }
    }

    private func hasOnlyKeys(
        _ object: [String: CodexAppServerJSONValue],
        _ allowed: Set<String>
    ) -> Bool {
        Set(object.keys).isSubset(of: allowed)
    }

    private func strictNonEmptyString(_ value: CodexAppServerJSONValue) -> String? {
        guard case .string(let raw) = value else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || raw.contains("\0") ? nil : trimmed
    }

    private func validOptionalString(_ value: CodexAppServerJSONValue?) -> Bool {
        guard let value else { return true }
        return isNull(value) || strictNonEmptyString(value) != nil
    }

    private func isNull(_ value: CodexAppServerJSONValue) -> Bool {
        if case .null = value { return true }
        return false
    }

    func mcpToolApprovalResponse(
        params: [String: CodexAppServerJSONValue],
        decision: String
    ) -> CodexAppServerJSONValue {
        let persistenceModes = CodexMCPToolApprovalProtocol.persistenceModes(params)
        let normalized = normalizeApprovalDecision(decision)
        let persist: String?
        switch normalized {
        case "accept":
            persist = nil
        case "acceptForSession" where persistenceModes.contains("session"):
            persist = "session"
        case "acceptAlways" where persistenceModes.contains("always"):
            persist = "always"
        case "cancel":
            return .object(["action": .string("cancel"), "content": .null, "_meta": .null])
        default:
            // 客户端不能扩大上游声明的权限范围；未知或未提供的持久化选项一律拒绝。
            return .object(["action": .string("decline"), "content": .null, "_meta": .null])
        }
        return .object([
            "action": .string("accept"),
            "content": .null,
            "_meta": persist.map { .object(["persist": .string($0)]) } ?? .null
        ])
    }

    func userInputResponse(
        for request: CodexAppServerServerRequest,
        answers: [String: [String]]
    ) -> CodexAppServerJSONValue {
        if request.method == "mcpServer/elicitation/request" {
            return mcpElicitationResponse(request: request, answers: answers)
        }
        return .object([
            "answers": .object(answers.mapValues { values in
                .object([
                    "answers": .array(values.map { .string($0) })
                ])
            })
        ])
    }

    func mcpElicitationResponse(
        request: CodexAppServerServerRequest,
        answers: [String: [String]]
    ) -> CodexAppServerJSONValue {
        guard !answers.isEmpty else {
            // 没有可验证的内容时 fail closed，避免对未知/unsupported schema 误回 accept。
            return .object([
                "action": .string("decline"),
                "content": .null,
                "_meta": .null
            ])
        }

        let schema = request.params?["requestedSchema"]
        let schemaProperties = schema?["properties"]?.objectValue ?? [:]
        let required = Set(schema?["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
        let content = answers.reduce(into: [String: CodexAppServerJSONValue]()) { result, entry in
            let propertySchema = schemaProperties[entry.key]?.objectValue ?? [:]
            if entry.value.isEmpty {
                guard request.params?["mimiAgyForm"]?.boolValue == true,
                      AgyFormField(schema: propertySchema, required: required.contains(entry.key)).submitsEmptyArray
                else { return }
                result[entry.key] = .array([])
                return
            }
            result[entry.key] = mcpElicitationValue(from: entry.value, schema: propertySchema)
        }
        guard !content.isEmpty else {
            return .object(["action": .string("decline"), "content": .null, "_meta": .null])
        }
        return .object([
            "action": .string("accept"),
            "content": .object(content),
            "_meta": .null
        ])
    }

    func mcpElicitationValue(
        from answers: [String],
        schema: [String: CodexAppServerJSONValue]
    ) -> CodexAppServerJSONValue {
        let first = answers[0]
        switch schema["type"]?.stringValue {
        case "array":
            return .array(answers.map { .string($0) })
        case "boolean":
            let normalized = first.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // Upstream payload values are protocol data, not UI copy. Keep both known
            // Chinese spellings accepted regardless of the device display language.
            return .bool(["true", "1", "yes", "是", "允许"].contains(normalized))
        case "integer":
            return Int64(first).map(CodexAppServerJSONValue.int) ?? .string(first)
        case "number":
            return Double(first).map(CodexAppServerJSONValue.double) ?? .string(first)
        default:
            return .string(first)
        }
    }

    func normalizeApprovalDecision(_ decision: String) -> String {
        switch decision.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "accept", "approve", "approved", "yes":
            return "accept"
        case "acceptforsession", "accept_for_session":
            return "acceptForSession"
        case "acceptalways", "accept_always", "acceptandremember", "accept_and_remember":
            return "acceptAlways"
        case "acceptwithpermissionupdate", "accept_with_permission_update":
            return "acceptWithPermissionUpdate"
        case "cancel":
            return "cancel"
        default:
            return "decline"
        }
    }
}
