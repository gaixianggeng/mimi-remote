import Foundation

/// Both history and live events use the status of each member, never the
/// status of the tool invocation or its enclosing turn.
enum CodexSubagentItemProjection {
    typealias Object = [String: CodexAppServerJSONValue]

    static func validID(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, !SwarmMemberPresentation.isProvisionalReceiverID(raw), raw == raw.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return raw
    }

    static func spawnSource(_ thread: Object) -> Object {
        let source = thread["source"]?.objectValue
        let child = (source?["subAgent"] ?? source?["subagent"])?.objectValue
        return (child?["thread_spawn"] ?? child?["threadSpawn"])?.objectValue ?? [:]
    }

    /// A worker can report back to its parent or contact a peer. Only
    /// lifecycle events describe a child, even if interaction arrives first.
    static func lifecycleChildID(from item: Object, parent: SessionID) -> SessionID? {
        guard item["agentPath"]?.stringValue != "/root",
              let id = validID(item["agentThreadId"]?.stringValue), id != parent else { return nil }
        // Older history omitted kind. Explicit null and unknown kinds are not lifecycle events.
        if let kind = item["kind"], !["started", "completed", "interrupted"].contains(kind.stringValue ?? "") {
            return nil
        }
        return id
    }

    static func contextSubagents(from item: Object, parentThreadID: SessionID?) -> [SessionContextSubagent] {
        guard let parent = validID(parentThreadID) else { return [] }
        switch item["type"]?.stringValue {
        case "subAgentActivity":
            guard let id = lifecycleChildID(from: item, parent: parent) else { return [] }
            let kind = item["kind"]?.stringValue
            let status: String?
            switch kind {
            case "started": status = "running"
            case "completed", "interrupted": status = kind
            default: status = nil
            }
            return [SessionContextSubagent(
                id: id, parentThreadID: parent,
                nickname: text(item, "agentNickname", "nickname"),
                role: text(item, "agentRole", "role"),
                status: status, statusMessage: preview(text(item, "message")),
                agentPath: text(item, "agentPath"), startsExecution: kind == "started"
            )]
        case "collabAgentToolCall":
            guard item["senderThreadId"] == nil || item["senderThreadId"]?.stringValue == parent,
                  !["sendMessage", "sendInput", "send_message", "send_input"].contains(item["tool"]?.stringValue ?? "") else { return [] }
        default: return []
        }

        var seen: Set<String> = [parent]
        var receivers: [String] = []
        let raw = item["receiverThreadIds"]?.arrayValue ?? []
        for receiver in raw {
            if let id = validID(receiver.stringValue), seen.insert(id).inserted { receivers.append(id) }
        }
        if raw.isEmpty, let id = validID(text(item, "childThreadId", "agentThreadId", "subagentThreadId")), id != parent {
            receivers.append(id)
        }
        let states = item["agentsStates"]?.objectValue ?? [:]
        let individual = receivers.count == 1 && raw.count <= 1
        let tool = item["tool"]?.stringValue
        let spawn = tool == "spawnAgent" || tool == "spawn_agent"
        let dispatch = spawn || tool == "followupTask"
        let succeeded = item["status"]?.stringValue == "completed"
        return receivers.map { id in
            let state = states[id]?.objectValue ?? [:]
            if let raw = state["claudeMember"]?.objectValue,
               let member = ClaudeProgressProjection.member(raw, parent: parent), member.id == id {
                return member
            }
            let status = text(state, "status") ?? states[id]?.stringValue
            let swarm = SwarmMemberSnapshot(state)
            let name = text(state, "agentNickname", "nickname") ?? (individual ? text(item, "agentNickname", "nickname") : nil)
            let legacyRoster = item["id"]?.stringValue?.hasSuffix(":swarm-roster") == true && swarm == nil
            let memberName = legacyRoster
                ? SwarmMemberPresentation.preferredNickname(nickname: name, statusMessage: preview(text(state, "message")))
                : name
            var member = SessionContextSubagent(
                id: id, parentThreadID: parent,
                sessionID: validID(state["sessionId"]?.stringValue),
                nickname: preview(memberName),
                role: text(state, "agentRole", "role") ?? (individual ? text(item, "agentRole", "role") : nil),
                status: swarm == nil ? status ?? (spawn && succeeded ? "dispatched" : nil) : text(state, "memberStatus"),
                statusMessage: swarm == nil ? preview(text(state, "message")) : swarm?.activity,
                canAcceptDirectInput: state["canAcceptDirectInput"]?.boolValue,
                agentPath: text(state, "agentPath"),
                assignment: preview(text(state, "prompt", "task") ?? (individual && dispatch ? text(item, "prompt") : nil)),
                startsExecution: (tool == "resumeAgent" || tool == "followupTask") && succeeded && status == "running"
            )
            member.swarm = swarm
            if swarm != nil {
                member.canAcceptDirectInput = false
            } else if succeeded && (spawn || member.startsExecution) {
                member.executionItemID = validID(item["id"]?.stringValue)
            }
            return member
        }
    }

    static func preview(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let head = raw.prefix(161)
        return head.count > 160 ? String(head.prefix(160)) + "…" : String(head)
    }

    private static func text(_ object: Object, _ keys: String...) -> String? {
        for key in keys {
            if let value = object[key]?.stringValue, !value.isEmpty { return value }
        }
        return nil
    }
}
