import Foundation

/// Antigravity `/swarm` 成员在审批卡与 Inspector 中的展示辅助。
enum SwarmMemberPresentation {
    static let attributionPrefix = "[Swarm "
    static let collapseThreshold = 3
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

    /// 从审批标题/正文/命令中提取 `[Swarm @name]` 归属。
    static func memberLabel(from texts: String?...) -> String? {
        for text in texts {
            guard let text, let match = firstAttribution(in: text) else { continue }
            return match
        }
        return nil
    }

    static func firstAttribution(in text: String) -> String? {
        guard let start = text.range(of: attributionPrefix) else { return nil }
        let after = text[start.upperBound...]
        guard let end = after.firstIndex(of: "]") else { return nil }
        let raw = String(after[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        return raw.hasPrefix("@") ? raw : "@\(raw)"
    }

    static func isAwaitingApproval(status: String?, statusMessage: String?) -> Bool {
        let normalized = (status ?? "").lowercased()
        if normalized.contains("approval") || normalized.contains("waiting_for_approval") {
            return true
        }
        // 协议侧 statusMessage 用英文 token；展示文案由 UI 经 L10n 生成，勿在此硬编码中文。
        let message = (statusMessage ?? "").lowercased()
        return message.contains("awaiting approval") || message.contains("waiting for approval")
    }

    static func isCancelled(status: String?, statusMessage: String?) -> Bool {
        let normalized = (status ?? "").lowercased()
        if ["cancelled", "canceled", "interrupted", "killed", "shutdown"].contains(normalized) {
            return true
        }
        let message = (statusMessage ?? "").lowercased()
        return message.contains("cancelled") || message.contains("canceled") || message.contains("interrupted") || message.contains("killed")
    }

    static func isFailed(status: String?) -> Bool {
        let normalized = (status ?? "").lowercased()
        return ["failed", "errored", "systemerror", "error"].contains(normalized)
    }

    static func isRunning(status: String?) -> Bool {
        let normalized = (status ?? "").lowercased()
        return ["active", "running", "inprogress", "in_progress", "started", "pendinginit", "pending_init"].contains(normalized)
    }

    static func isCompleted(status: String?) -> Bool {
        let normalized = (status ?? "").lowercased()
        return ["completed", "complete", "success", "succeeded", "idle"].contains(normalized)
    }

    /// 优先昵称，其次从 statusMessage 提取 `@handle`，最后回退到 id。
    static func displayName(for subagent: SessionContextSubagent) -> String {
        if let nickname = preferredNickname(
            nickname: subagent.nickname,
            statusMessage: subagent.statusMessage
        ) {
            return nickname
        }
        let id = subagent.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if isProvisionalReceiverID(id) { return "Subagent" }
        return id.isEmpty ? "Subagent" : id
    }

    static func shouldCollapse(memberCount: Int) -> Bool {
        memberCount >= collapseThreshold
    }
}
