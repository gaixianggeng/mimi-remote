import Foundation

/// Antigravity `/swarm` 成员在审批卡与 Inspector 中的展示辅助。
enum SwarmMemberPresentation {
    static let attributionPrefix = "[Swarm "
    static let collapseThreshold = 3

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
        let message = (statusMessage ?? "").lowercased()
        return message.contains("awaiting approval") || message.contains("waiting for approval") || message.contains("待审批")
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
        if let nickname = subagent.nickname?.trimmingCharacters(in: .whitespacesAndNewlines), !nickname.isEmpty {
            return nickname
        }
        if let message = subagent.statusMessage {
            if let handle = message.split(whereSeparator: { $0 == " " || $0 == ":" || $0 == "·" })
                .map(String.init)
                .first(where: { $0.hasPrefix("@") && $0.count > 1 }) {
                return handle
            }
        }
        let id = subagent.id.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? "Subagent" : id
    }

    static func shouldCollapse(memberCount: Int) -> Bool {
        memberCount >= collapseThreshold
    }
}
