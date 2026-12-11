import Foundation

/// Codex collab / subAgentActivity item → 父会话目录条目。
enum CodexSubagentItemProjection {
    static func contextSubagents(
        from item: [String: CodexAppServerJSONValue],
        parentThreadID: SessionID?
    ) -> [SessionContextSubagent] {
        guard let parentThreadID, !parentThreadID.isEmpty else {
            return []
        }
        let type = stringValue(in: item, keys: ["type"])
        if type == "subAgentActivity" {
            guard let childThreadID = stringValue(in: item, keys: ["agentThreadId"]),
                  childThreadID == childThreadID.trimmingCharacters(in: .whitespacesAndNewlines),
                  !childThreadID.isEmpty
            else {
                return []
            }
            let kind = stringValue(in: item, keys: ["kind"])?.lowercased()
            let status: String
            switch kind {
            case "completed":
                status = "completed"
            case "interrupted":
                status = "interrupted"
            case "interacted", "started":
                status = "running"
            default:
                status = kind ?? "running"
            }
            return [
                SessionContextSubagent(
                    id: childThreadID,
                    parentThreadID: parentThreadID,
                    nickname: stringValue(in: item, keys: ["agentNickname", "nickname"]),
                    role: stringValue(in: item, keys: ["agentRole", "role", "agentPath"]),
                    status: status,
                    statusMessage: stringValue(in: item, keys: ["agentPath", "message"])
                )
            ]
        }
        guard type == "collabAgentToolCall" else {
            return []
        }
        let receiverThreadIDs = item["receiverThreadIds"]?.arrayValue?
            .compactMap(\.stringValue)
            .filter { rawID in
                !rawID.isEmpty
                    && rawID == rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            ?? []
        let agentStates = item["agentsStates"]?.objectValue ?? [:]
        return Array(Set(receiverThreadIDs)).sorted().map { childThreadID in
            let state = agentStates[childThreadID]?.objectValue
            return SessionContextSubagent(
                id: childThreadID,
                parentThreadID: parentThreadID,
                sessionID: stringValue(in: state ?? [:], keys: ["sessionId"]),
                nickname: stringValue(in: item, keys: ["agentNickname", "nickname", "tool"]),
                role: stringValue(in: item, keys: ["agentRole", "role"]),
                status: stringValue(in: state ?? [:], keys: ["status"])
                    ?? agentStates[childThreadID]?.stringValue
                    ?? stringValue(in: item, keys: ["status"]),
                statusMessage: stringValue(in: state ?? [:], keys: ["message"]),
                canAcceptDirectInput: state?["canAcceptDirectInput"]?.boolValue
            )
        }
    }

    private static func stringValue(
        in params: [String: CodexAppServerJSONValue],
        keys: [String]
    ) -> String? {
        for key in keys {
            if let value = params[key]?.stringValue {
                return value
            }
        }
        return nil
    }
}
