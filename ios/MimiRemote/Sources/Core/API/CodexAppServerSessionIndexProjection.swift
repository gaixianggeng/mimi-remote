import Foundation

enum PiHistoryChange: Sendable {
    case list(cwd: String)
    case branch(sessionID: SessionID)
}

// 列表级实时状态（#683）：没有页面订阅（没有邮箱）的会话，事件只进缓冲区，等被选中时回放。
// 列表不能等到那时——终端里的 Claude 开始 / 结束处理、本 App 在别的页面发起的会话跑完，都要
// 立刻反映到行上。这里把会改变列表状态的事件折算成会话快照交给 sessionIndexObserver。
extension CodexAppServerSessionRuntime {
    func sessionID(from event: AgentEvent) -> SessionID? {
        switch event {
        case .session(let session):
            return session.id
        case .sessionRow(let row, _):
            return row.id
        case .piBranchChanged(let id):
            return id
        case .sessionStatus(_, let metadata),
             .sessionContext(_, let metadata),
             .permissionProfileUpdated(_, let metadata),
             .collaborationModeUpdated(_, let metadata),
             .goalCleared(let metadata),
             .promptSuggestion(_, let metadata),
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
             .warning(_, let metadata):
            return metadata.sessionID
        case .goalUpdated(let goal, let metadata):
            return metadata.sessionID ?? goal.threadID
        case .error(_, let metadata):
            return metadata.sessionID
        case .unknown:
            return nil
        }
    }

    func notifySessionIndex(for event: AgentEvent, sessionID: SessionID) {
        guard let observer = sessionIndexObserver else {
            return
        }
        switch event {
        case .session(let session):
            observer(session)
        default:
            break
        }
    }
}

extension CodexAppServerSessionRuntime {
    func setSessionIndexObserver(_ observer: (@Sendable (AgentSession) -> Void)?) {
        sessionIndexObserver = observer
    }

    func setPiHistoryObserver(_ observer: @escaping @Sendable (PiHistoryChange) -> Void) {
        piHistoryObserver = observer
    }

    func setMemberIndexObserver(_ observer: (@Sendable (MemberIndexUpdate) -> Void)?) {
        memberIndexObserver = observer
        publishMemberQueues()
    }

    private func visibleMemberRoot(_ parent: SessionID) -> SessionID {
        var root = parent
        // Only confirmed acyclic spawn edges enter this table.
        while let next = subagentParentByID[root] { root = next }
        return root
    }

    func publishMemberQueues() {
        guard let observer = memberIndexObserver else { return }
        var queues: [SessionID: MemberQueueSummary] = [:]
        for ticket in activeApprovalTickets.values {
            guard let parent = ticket.approval.parentSessionID, ticket.memberID != nil else { continue }
            let root = visibleMemberRoot(parent)
            var item = queues[root] ?? .init()
            item.approvals += 1
            if root != parent { item.indirect += 1 }
            if root == parent && ticket.order < (item.firstOrder ?? .max) {
                item.firstTicket = ticket.id
                item.firstOrder = ticket.order
            }
            queues[root] = item
        }
        for (key, request) in pendingUserInputRequestsByID {
            if memberApprovalSource(request) != nil {
                queues[key.sessionID, default: .init()].questions += 1
            } else if let parent = subagentParentByID[key.sessionID] {
                let root = visibleMemberRoot(parent)
                queues[root, default: .init()].questions += 1
                if root != parent { queues[root, default: .init()].indirect += 1 }
            }
        }
        observer(.queues(runtimeProvider, queues))
    }

    func publishMemberActivity(_ event: AgentEvent, sessionID: SessionID) {
        guard let observer = memberIndexObserver else { return }
        var changes: [SessionID: MemberExecutionSignal] = [:]
        let parent: SessionID
        switch event {
        case .sessionContext(let context, let metadata), .processItemCompleted(_, let context?, let metadata):
            guard !context.subagents.isEmpty else { return }
            parent = visibleMemberRoot(sessionID)
            for member in context.subagents where member.parentThreadID == sessionID && !member.isHistory {
                guard let id = CodexSubagentItemProjection.validID(member.id), id != sessionID,
                      let status = member.status else { continue }
                if runtimeProvider == "codex", subagentParentByID[id] != sessionID { continue }
                let product = SubagentProductStatus.resolve(status: status)
                guard product != .unknown, product != .awaitingInput, product != .awaitingApproval else { continue }
                changes[id] = .init(status: product, run: member.executionID, turn: context.progressChanges.first?.turnID ?? metadata.turnID,
                                    starts: member.startsExecution)
            }
        case .sessionStatus(let status, _):
            guard let owner = subagentParentByID[sessionID], let status else { return }
            let product = SubagentProductStatus.resolve(status: status)
            guard product != .awaitingApproval, product != .awaitingInput else { return }
            parent = visibleMemberRoot(owner)
            changes[sessionID] = .init(status: product, starts: product == .running)
        case .turnCompleted(let metadata):
            guard let owner = subagentParentByID[sessionID],
                  contextsBySessionID[sessionID]?.activeTurnID == nil
                    || contextsBySessionID[sessionID]?.activeTurnID == metadata.turnID else { return }
            parent = visibleMemberRoot(owner)
            changes[sessionID] = .init(status: .unknown)
        case .session(let child):
            guard let owner = subagentParentByID[child.id],
                  child.parentThreadID == nil || child.parentThreadID == owner else { return }
            parent = visibleMemberRoot(owner)
            let product = SubagentProductStatus.resolve(status: child.status)
            guard product != .awaitingApproval, product != .awaitingInput else { return }
            changes[child.id] = .init(status: product)
        default: return
        }
        if !changes.isEmpty {
            observer(.activity(.init(runtime: runtimeProvider, parent: parent), changes))
        }
    }
}
