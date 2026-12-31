import Foundation

/// Antigravity `/swarm` 成员在审批卡与 Inspector 中的展示辅助。
enum SwarmMemberPresentation {
    static let attributionPrefix = "[Swarm "
    /// collab 工具名本身不是成员昵称，投影时必须跳过。
    private static let collabToolNames: Set<String> = [
        "spawnagent", "spawn_agent", "sendinput", "send_input",
        "wait", "closeagent", "close_agent", "collabagenttoolcall",
    ]

    static func isProvisionalReceiverID(_ id: String) -> Bool {
        id.hasPrefix("swarm-pending:")
    }

    static func isCollabToolName(_ value: String?) -> Bool {
        guard let value else { return false }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return collabToolNames.contains(normalized)
    }

    /// 优先显式昵称，其次 statusMessage 中的 `@handle`，永不回退到 spawnAgent 等工具名。
    static func preferredNickname(
        agentNickname: String? = nil,
        nickname: String? = nil,
        tool: String? = nil,
        statusMessage: String? = nil
    ) -> String? {
        for candidate in [agentNickname, nickname] {
            if let value = usableNickname(candidate), !isCollabToolName(value) {
                return value
            }
        }
        if let handle = handle(in: statusMessage) { return handle }
        if let toolName = usableNickname(tool), !isCollabToolName(toolName) {
            return toolName
        }
        return nil
    }

    private static func usableNickname(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func handle(in message: String?) -> String? {
        guard let message else { return nil }
        return message
            .split(whereSeparator: { $0 == " " || $0 == ":" || $0 == "·" })
            .map(String.init)
            .first(where: { $0.hasPrefix("@") && $0.count > 1 })
    }

    /// 旧版仅从 agy 审批标题前缀提取 `[Swarm @name]` 归属。
    static func memberLabel(from texts: String?...) -> String? {
        for text in texts {
            guard let text, let match = firstAttribution(in: text) else { continue }
            return match
        }
        return nil
    }

    static func firstAttribution(in text: String) -> String? {
        guard text.hasPrefix(attributionPrefix) else { return nil }
        let after = text.dropFirst(attributionPrefix.count).prefix(80)
        guard let end = after.firstIndex(of: "]") else { return nil }
        let raw = String(after[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        return raw.hasPrefix("@") ? raw : "@\(raw)"
    }

}

/// Present only for a roster snapshot from the bridge. Never use a roster
/// count or a nickname as a credential for a request.
struct SwarmMemberSnapshot: Codable, Hashable {
    let dispatchID: String?
    let statusSource: String
    let activity: String?
    let activityStatus: String?
    let result: String?
    let resultSourceID: String?
    let selected: Bool
    let pendingApprovalCount: Int

    init?(_ state: CodexSubagentItemProjection.Object) {
        guard state["memberStatus"]?.stringValue != nil,
              let source = state["statusSource"]?.stringValue else { return nil }
        statusSource = source
        dispatchID = CodexSubagentItemProjection.validID(state["dispatchItemId"]?.stringValue)
        activity = CodexSubagentItemProjection.preview(state["activity"]?.stringValue)
        activityStatus = state["activityStatus"]?.stringValue
        result = CodexSubagentItemProjection.preview(state["result"]?.stringValue)
        resultSourceID = CodexSubagentItemProjection.validID(state["resultSourceItemId"]?.stringValue)
        selected = state["selected"]?.boolValue == true && resultSourceID != nil && result?.isEmpty == false
        if case .int(let n) = state["pendingApprovalCount"], (0...100_000).contains(n) {
            pendingApprovalCount = Int(n)
        } else {
            pendingApprovalCount = 0
        }
    }

    var isUnconfirmed: Bool {
        ["timeout", "rosterUnavailable", "processExit"].contains(statusSource)
    }
}

extension SessionContextSubagent {
    var pendingRequestCount: Int {
        if let liveApprovals { return liveApprovals.count }
        if isHistory { return pendingApproval == nil ? 0 : 1 }
        return max(swarm?.pendingApprovalCount ?? 0, pendingApproval == nil ? 0 : 1)
    }
}
