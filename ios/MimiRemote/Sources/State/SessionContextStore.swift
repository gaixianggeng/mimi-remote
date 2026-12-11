import Foundation

@MainActor
final class SessionContextStore: ObservableObject {
    @Published private var activeProfileID = ""
    @Published private var contextsBySessionID: [ScopedSessionID: SessionContextSnapshot] = [:]

    private let maxTasks = 8

    func activate(profileID: String) {
        guard activeProfileID != profileID else {
            return
        }
        activeProfileID = profileID
    }

    func remove(profileID: String) {
        let filteredContexts = contextsBySessionID.filter { $0.key.profileID != profileID }
        if filteredContexts.count != contextsBySessionID.count {
            contextsBySessionID = filteredContexts
        }
    }

    func context(for sessionID: SessionID?) -> SessionContextSnapshot? {
        guard let sessionID else {
            return nil
        }
        return contextsBySessionID[scopedSessionID(for: sessionID)]
    }

    func upsert(_ context: SessionContextSnapshot, fallbackSessionID: SessionID?) {
        let sessionID = context.sessionID ?? fallbackSessionID
        guard let sessionID, !sessionID.isEmpty else {
            return
        }
        var next = context
        next.sessionID = sessionID
        let scopedSessionID = scopedSessionID(for: sessionID)
        let merged = Self.merged(base: contextsBySessionID[scopedSessionID], update: next, maxTasks: maxTasks)
        guard contextsBySessionID[scopedSessionID] != merged else {
            return
        }
        contextsBySessionID[scopedSessionID] = merged
        attachSubagentsToParents(from: merged)
    }

    func upsert(from session: AgentSession) {
        if var context = session.context {
            if context.goal == nil {
                context.goal = session.goal
            }
            // list/read 的 ownership 字段比增量 context 事件完整；这里只补空值并让 child 身份单调为真。
            context.createdAt = context.createdAt ?? session.createdAt
            context.parentThreadID = Self.nonEmpty(context.parentThreadID, session.parentThreadID)
            context.isSubagent = Self.mergedSubagentFlag(
                base: context.isSubagent,
                update: session.isSubagent,
                hasParent: context.parentThreadID != nil
            )
            upsert(context, fallbackSessionID: session.id)
            return
        }
        let context = SessionContextSnapshot(
            sessionID: session.id,
            threadID: session.resumeID,
            createdAt: session.createdAt,
            parentThreadID: session.parentThreadID,
            isSubagent: session.isSubagentThread ? true : session.isSubagent,
            status: SessionContextStatus(type: Self.statusType(from: session.status)),
            environment: SessionContextEnvironment(
                id: "local",
                kind: "local",
                label: L10n.text("ui.local"),
                cwd: session.dir,
                provider: session.runtimeProvider ?? session.source,
                runtimeProvider: session.runtimeProvider
            ),
            goal: session.goal,
            tasks: [],
            sources: [SessionContextSource(id: "session_source", kind: "session", label: session.source, subtitle: nil)],
            updatedAt: session.updatedAt
        )
        upsert(context, fallbackSessionID: session.id)
    }

    func updateStatus(sessionID: SessionID, status: String) {
        upsert(
            SessionContextSnapshot(
                sessionID: sessionID,
                status: SessionContextStatus(type: Self.statusType(from: status)),
                updatedAt: Date()
            ),
            fallbackSessionID: sessionID
        )
    }

    func clearGoal(sessionID: SessionID) {
        let scopedSessionID = scopedSessionID(for: sessionID)
        guard var context = contextsBySessionID[scopedSessionID] else {
            return
        }
        guard context.goal != nil else {
            return
        }
        context.goal = nil
        context.updatedAt = Date()
        contextsBySessionID[scopedSessionID] = context
    }

    func clearPendingApprovalTasks(sessionID: SessionID) {
        let scopedSessionID = scopedSessionID(for: sessionID)
        guard var context = contextsBySessionID[scopedSessionID] else {
            return
        }
        let filtered = context.tasks.filter { task in
            guard task.status == "waiting" else {
                return true
            }
            let kind = task.kind.lowercased()
            return !(kind.contains("approval") || kind == "command" || kind == "file_change")
        }
        guard filtered != context.tasks else {
            return
        }
        context.tasks = filtered
        context.updatedAt = Date()
        contextsBySessionID[scopedSessionID] = context
    }

    /// 把子 Agent 审批副本挂到父会话目录，或在解决后显式清除。
    func setSubagentPendingApproval(
        parentSessionID: SessionID,
        childSessionID: SessionID,
        approval: ApprovalSummary?,
        nickname: String? = nil,
        role: String? = nil,
        statusMessage: String? = nil
    ) {
        let trimmedChild = childSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedParent = parentSessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChild.isEmpty, !trimmedParent.isEmpty else { return }

        let attributed = approval?.attributed(
            owningSessionID: trimmedChild,
            parentSessionID: trimmedParent,
            nickname: nickname,
            role: role
        )
        var relation = SessionContextSubagent(
            id: trimmedChild,
            parentThreadID: trimmedParent,
            nickname: nickname,
            role: role,
            status: attributed == nil ? nil : SessionStatus.waitingForApproval.rawValue,
            statusMessage: statusMessage ?? attributed?.title,
            pendingApproval: attributed
        )
        if attributed == nil {
            // 显式清除：用占位更新覆盖已有副本。
            relation.pendingApproval = nil
            relation.clearsPendingApproval = true
            relation.status = "running"
        }
        let update = SessionContextSnapshot(
            sessionID: trimmedParent,
            threadID: trimmedParent,
            subagents: [relation],
            updatedAt: Date()
        )
        upsert(update, fallbackSessionID: trimmedParent)

        // mergeSubagents 不会用 nil 清掉旧副本；清除时直接改父上下文。
        if attributed == nil {
            let scopedParent = scopedSessionID(for: trimmedParent)
            guard var context = contextsBySessionID[scopedParent] else { return }
            var changed = false
            context.subagents = context.subagents.map { item in
                guard item.id == trimmedChild else { return item }
                var next = item
                if next.pendingApproval != nil {
                    next.pendingApproval = nil
                    changed = true
                }
                if next.status == SessionStatus.waitingForApproval.rawValue {
                    next.status = "running"
                    changed = true
                }
                return next
            }
            if changed {
                context.updatedAt = Date()
                contextsBySessionID[scopedParent] = context
            }
        }
    }

    private func attachSubagentsToParents(from context: SessionContextSnapshot) {
        for subagent in context.subagents {
            guard let parentThreadID = subagent.parentThreadID, !parentThreadID.isEmpty else {
                continue
            }
            var candidateIDs = [parentThreadID]
            if !parentThreadID.hasPrefix("codex_") {
                candidateIDs.append("codex_\(parentThreadID)")
            }
            for parentSessionID in Set(candidateIDs) {
                let scopedParentSessionID = scopedSessionID(for: parentSessionID)
                let parentUpdate = SessionContextSnapshot(
                    sessionID: parentSessionID,
                    threadID: parentThreadID,
                    subagents: [subagent],
                    updatedAt: Date()
                )
                let merged = Self.merged(base: contextsBySessionID[scopedParentSessionID], update: parentUpdate, maxTasks: maxTasks)
                if contextsBySessionID[scopedParentSessionID] != merged {
                    contextsBySessionID[scopedParentSessionID] = merged
                }
            }
        }
    }

    private func scopedSessionID(for sessionID: SessionID) -> ScopedSessionID {
        ScopedSessionID(profileID: activeProfileID, sessionID: sessionID)
    }

    private static func merged(
        base: SessionContextSnapshot?,
        update: SessionContextSnapshot,
        maxTasks: Int
    ) -> SessionContextSnapshot {
        guard var base else {
            var next = update
            next.tasks = Array(update.tasks.prefix(maxTasks))
            next.parentThreadID = nonEmpty(next.parentThreadID, nil)
            next.isSubagent = mergedSubagentFlag(
                base: nil,
                update: next.isSubagent,
                hasParent: next.parentThreadID != nil
            )
            return next
        }
        base.sessionID = update.sessionID ?? base.sessionID
        base.threadID = update.threadID ?? base.threadID
        // ownership 是线程身份，不是瞬时状态。稀疏 status/task 更新不得把已知 child 降级成 root。
        base.createdAt = base.createdAt ?? update.createdAt
        base.parentThreadID = nonEmpty(base.parentThreadID, update.parentThreadID)
        base.isSubagent = mergedSubagentFlag(
            base: base.isSubagent,
            update: update.isSubagent,
            hasParent: base.parentThreadID != nil
        )
        base.status = update.status ?? base.status
        base.environment = mergeEnvironment(base.environment, update.environment)
        base.git = update.git ?? base.git
        base.goal = update.goal ?? base.goal
        base.tasks = mergeTasks(base.tasks, update.tasks, limit: maxTasks)
        base.sources = mergeSources(base.sources, update.sources)
        base.subagents = mergeSubagents(base.subagents, update.subagents)
        base.updatedAt = update.updatedAt ?? base.updatedAt ?? Date()
        return base
    }

    private static func mergeEnvironment(
        _ base: SessionContextEnvironment?,
        _ update: SessionContextEnvironment?
    ) -> SessionContextEnvironment? {
        guard var update else {
            return base
        }
        if let base {
            update.id = nonEmpty(update.id, base.id)
            update.kind = nonEmpty(update.kind, base.kind)
            update.label = nonEmpty(update.label, base.label)
            update.cwd = nonEmpty(update.cwd, base.cwd)
            update.provider = nonEmpty(update.provider, base.provider)
        }
        return update
    }

    private static func mergeTasks(
        _ base: [SessionContextTask],
        _ update: [SessionContextTask],
        limit: Int
    ) -> [SessionContextTask] {
        guard !update.isEmpty else {
            return base
        }
        var seen = Set<String>()
        var out: [SessionContextTask] = []
        for task in update + base {
            let key = task.id.isEmpty ? "\(task.kind):\(task.title)" : task.id
            guard !seen.contains(key) else {
                continue
            }
            seen.insert(key)
            out.append(task)
            if out.count >= limit {
                break
            }
        }
        return out
    }

    private static func mergeSources(
        _ base: [SessionContextSource],
        _ update: [SessionContextSource]
    ) -> [SessionContextSource] {
        mergeUnique(update + base) { source in
            source.id.isEmpty ? "\(source.kind):\(source.label)" : source.id
        }
    }

    private static func mergeSubagents(
        _ base: [SessionContextSubagent],
        _ update: [SessionContextSubagent]
    ) -> [SessionContextSubagent] {
        var result: [SessionContextSubagent] = []
        var indexByKey: [String: Int] = [:]
        for subagent in update + base {
            let key = subagent.id.isEmpty ? subagent.displayName : subagent.id
            guard !key.isEmpty else { continue }
            if let index = indexByKey[key] {
                var current = result[index]
                current.id = nonEmpty(current.id, subagent.id) ?? ""
                current.parentThreadID = nonEmpty(current.parentThreadID, subagent.parentThreadID)
                current.sessionID = nonEmpty(current.sessionID, subagent.sessionID)
                current.nickname = nonEmpty(current.nickname, subagent.nickname)
                current.role = nonEmpty(current.role, subagent.role)
                current.status = nonEmpty(current.status, subagent.status)
                current.statusMessage = nonEmpty(current.statusMessage, subagent.statusMessage)
                // update 先于 base：优先保留先见到的非空审批；只有显式 clears 才清掉父目录副本。
                if current.clearsPendingApproval || subagent.clearsPendingApproval {
                    current.pendingApproval = nil
                    current.clearsPendingApproval = true
                } else if current.pendingApproval == nil {
                    current.pendingApproval = subagent.pendingApproval
                }
                switch (current.canAcceptDirectInput, subagent.canAcceptDirectInput) {
                case (.some(false), _), (_, .some(false)):
                    current.canAcceptDirectInput = false
                case (nil, let fallback):
                    current.canAcceptDirectInput = fallback
                default:
                    break
                }
                result[index] = current
            } else {
                indexByKey[key] = result.count
                result.append(subagent)
            }
        }
        return result
    }

    private static func mergeUnique<T>(_ values: [T], key: (T) -> String) -> [T] {
        var seen = Set<String>()
        var out: [T] = []
        for value in values {
            let key = key(value)
            guard !key.isEmpty, !seen.contains(key) else {
                continue
            }
            seen.insert(key)
            out.append(value)
        }
        return out
    }

    private static func statusType(from status: String) -> String {
        switch status {
        case "running", "waiting_for_approval", "waiting_for_input":
            return "active"
        case "failed":
            return "systemError"
        case "history":
            return "notLoaded"
        default:
            return status
        }
    }

    private static func nonEmpty(_ preferred: String?, _ fallback: String?) -> String? {
        guard let preferred, !preferred.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return fallback
        }
        return preferred
    }

    private static func mergedSubagentFlag(
        base: Bool?,
        update: Bool?,
        hasParent: Bool
    ) -> Bool? {
        if hasParent || base == true || update == true {
            return true
        }
        return update ?? base
    }
}
