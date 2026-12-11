import SwiftUI

/// Codex `CollabAgentStatus` / 会话等待态到产品五态的统一映射。
/// 侧栏、相关子 Agent 页和审批卡共用，避免各处只识别 running/completed。
enum SubagentProductStatus: String, Equatable {
    case running
    case awaitingApproval
    case completed
    case failed
    case cancelled

    static func resolve(
        status: String?,
        sessionStatus: String? = nil,
        hasPendingApproval: Bool = false
    ) -> SubagentProductStatus {
        if hasPendingApproval
            || matches(sessionStatus, "waiting_for_approval", "waitingforapproval")
            || matches(status, "waiting_for_approval", "waitingforapproval", "waitingonapproval") {
            return .awaitingApproval
        }
        let normalized = normalizedToken(status) ?? normalizedToken(sessionStatus) ?? ""
        switch normalized {
        case "pendinginit", "running", "active", "inprogress", "in_progress", "started", "interacted":
            return .running
        case "completed", "complete", "success", "succeeded", "shutdown":
            return .completed
        case "errored", "failed", "failure", "systemerror", "system_error", "notfound":
            return .failed
        case "interrupted", "cancelled", "canceled", "aborted", "stopped":
            return .cancelled
        default:
            if matches(sessionStatus, "running", "active", "in_progress", "inprogress") {
                return .running
            }
            if matches(sessionStatus, "completed", "complete", "success") {
                return .completed
            }
            if matches(sessionStatus, "failed", "systemerror") {
                return .failed
            }
            if matches(sessionStatus, "interrupted", "cancelled", "canceled") {
                return .cancelled
            }
            return .running
        }
    }

    var localizedText: String {
        switch self {
        case .running:
            return L10n.text("ui.running")
        case .awaitingApproval:
            return L10n.text("ui.pending_approval")
        case .completed:
            return L10n.text("ui.complete")
        case .failed:
            return L10n.text("ui.abnormal")
        case .cancelled:
            return L10n.text("ui.canceled")
        }
    }

    var symbolName: String {
        switch self {
        case .running:
            return "circle.fill"
        case .awaitingApproval:
            return "exclamationmark.shield.fill"
        case .completed:
            return "checkmark.circle.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        case .cancelled:
            return "xmark.circle.fill"
        }
    }

    func color(tokens: ThemeTokens) -> Color {
        switch self {
        case .running:
            return tokens.tint(for: .active)
        case .awaitingApproval:
            return tokens.tint(for: .warning)
        case .completed:
            return .green
        case .failed:
            return .red
        case .cancelled:
            return tokens.tertiaryText
        }
    }

    private static func normalizedToken(_ raw: String?) -> String? {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        return trimmed.lowercased()
    }

    private static func matches(_ raw: String?, _ candidates: String...) -> Bool {
        guard let token = normalizedToken(raw) else { return false }
        return candidates.contains(token)
    }
}

enum SubagentStatusPresentation {
    static let collapseThreshold = 3

    static func productStatus(
        for subagent: SessionContextSubagent,
        session: AgentSession? = nil
    ) -> SubagentProductStatus {
        SubagentProductStatus.resolve(
            status: subagent.status,
            sessionStatus: session?.status,
            hasPendingApproval: subagent.pendingApproval != nil || session?.pendingApproval != nil
        )
    }

    static func statusText(
        for subagent: SessionContextSubagent,
        session: AgentSession? = nil
    ) -> String {
        productStatus(for: subagent, session: session).localizedText
    }
}
