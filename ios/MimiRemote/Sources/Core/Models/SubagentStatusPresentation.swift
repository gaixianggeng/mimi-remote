import SwiftUI

/// A completed tool, an idle thread and a successful execution are distinct.
enum SubagentProductStatus: String, Equatable {
    case awaitingSync, unknown, dispatched, preparing, running, awaitingInput, awaitingApproval
    case completed, failed, cancelled, closed, unavailable, parked, paused, stopped, unconfirmed

    var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled, .closed, .stopped: return true
        default: return false
        }
    }

    static func resolve(
        status: String?,
        sessionStatus: String? = nil,
        hasPendingApproval: Bool = false
    ) -> SubagentProductStatus {
        if hasPendingApproval { return .awaitingApproval }
        let member = parse(status)
        let session = parse(sessionStatus)
        if member == .awaitingApproval || session == .awaitingApproval { return .awaitingApproval }
        if member.isTerminal { return member }
        if session.isTerminal || session == .awaitingInput { return session }
        if member == .unknown || member == .dispatched || member == .preparing {
            return session == .unknown ? member : session
        }
        return member
    }

    private static func parse(_ value: String?) -> SubagentProductStatus {
        guard let value else { return .unknown }
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "_", with: "") {
        case "dispatched": return .dispatched
        case "pendinginit", "initializing": return .preparing
        case "running", "active", "inprogress", "started": return .running
        case "waitingforapproval", "waitingonapproval", "pendingapproval": return .awaitingApproval
        case "waitingforinput", "waitingonuserinput", "waitingforuserinput", "waitingoninput": return .awaitingInput
        case "completed", "complete", "success", "succeeded": return .completed
        case "errored", "failed", "failure", "systemerror": return .failed
        case "interrupted", "cancelled", "canceled", "aborted": return .cancelled
        case "stopped": return .stopped
        case "paused": return .paused
        case "parked": return .parked
        case "shutdown", "closed": return .closed
        case "notfound", "unavailable": return .unavailable
        default: return .unknown
        }
    }

    var localizedText: String {
        switch self {
        case .awaitingSync: return L10n.text("ui.turn_progress_sync")
        case .paused: return L10n.text("ui.turn_progress_paused")
        case .parked: return L10n.text("ui.sub_agent_parked")
        case .stopped: return L10n.text("ui.sub_agent_stopped")
        case .unconfirmed: return L10n.text("ui.to_be_confirmed")
        case .unknown: return L10n.text("ui.unknown")
        case .dispatched: return L10n.text("ui.sub_agent_dispatched")
        case .preparing: return L10n.text("ui.preparing")
        case .running: return L10n.text("ui.running")
        case .awaitingInput: return L10n.text("ui.waiting_for_input")
        case .awaitingApproval: return L10n.text("ui.pending_approval")
        case .completed: return L10n.text("ui.complete")
        case .failed: return L10n.text("ui.abnormal")
        case .cancelled: return L10n.text("ui.canceled")
        case .closed: return L10n.text("ui.closed")
        case .unavailable: return L10n.text("ui.not_available")
        }
    }

    var symbolName: String {
        switch self {
        case .awaitingSync: return "arrow.triangle.2.circlepath"
        case .parked, .paused: return "pause.circle"
        case .stopped: return "stop.circle.fill"
        case .unconfirmed, .unknown: return "questionmark.circle"
        case .dispatched: return "paperplane"
        case .preparing: return "hourglass"
        case .running: return "circle.fill"
        case .awaitingInput: return "text.bubble"
        case .awaitingApproval: return "exclamationmark.shield.fill"
        case .completed: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .cancelled: return "xmark.circle.fill"
        case .closed: return "stop.circle"
        case .unavailable: return "minus.circle"
        }
    }

    func color(tokens: ThemeTokens) -> Color {
        switch self {
        case .preparing, .dispatched, .running: return tokens.tint(for: .active)
        case .awaitingApproval, .awaitingInput: return tokens.tint(for: .warning)
        case .completed: return .green
        case .failed: return .red
        case .awaitingSync, .parked, .paused, .stopped, .unconfirmed, .cancelled, .closed, .unavailable, .unknown: return tokens.tertiaryText
        }
    }
}

enum SubagentStatusPresentation {
    static let collapseThreshold = 3

    static func summary(_ members: [SessionContextSubagent], sessions: [SessionID: AgentSession]) -> String {
        var counts: [SubagentProductStatus: Int] = [:]
        for member in members {
            let status = displayStatus(for: member, session: sessions[member.id])
            counts[status, default: 0] += status == .awaitingApproval ? max(1, member.pendingRequestCount) : 1
        }
        let visible: [SubagentProductStatus] = [.awaitingApproval, .awaitingInput, .failed, .running, .awaitingSync]
        let details = visible.compactMap { state in counts[state].map { "\(state.localizedText) \($0)" } }
        return ([L10n.format("ui.turn_progress_loaded_members", members.count)] + details).joined(separator: " · ")
    }

    // Keep recorded states for replay. Only live requests belong in the action counts.
    static func displayStatus(
        for row: SessionContextSubagent, session: AgentSession? = nil
    ) -> SubagentProductStatus {
        let status = productStatus(for: row, session: session)
        let approvals = row.pendingRequestCount > 0
            || (row.swarm == nil && row.liveApprovals == nil && session?.pendingApproval != nil && !row.isHistory)
        return presentation(status, for: row, approvals: approvals, input: (row.liveInputCount ?? 0) > 0)
    }

    static func presentation(
        _ status: SubagentProductStatus, for row: SessionContextSubagent, approvals: Bool, input: Bool
    ) -> SubagentProductStatus {
        if approvals { return .awaitingApproval }
        if input { return .awaitingInput }
        if status.isTerminal { return status }
        // Harness joins its history with the current, authorized directory.
        if (row.isHistory && !row.harnessMember) || status == .awaitingApproval || status == .awaitingInput {
            return .awaitingSync
        }
        return status
    }

    static func productStatus(
        for subagent: SessionContextSubagent,
        session: AgentSession? = nil
    ) -> SubagentProductStatus {
        if subagent.pendingRequestCount > 0 || (subagent.swarm == nil && subagent.liveApprovals == nil && session?.pendingApproval != nil) {
            return .awaitingApproval
        }
        if (subagent.liveInputCount ?? 0) > 0 { return .awaitingInput }
        if let swarm = subagent.swarm {
            let status = SubagentProductStatus.resolve(status: subagent.status)
            return status == .unknown && swarm.isUnconfirmed ? .unconfirmed : status
        }
        var sessionStatus = session?.status
        if subagent.liveApprovals != nil && sessionStatus == SessionStatus.waitingForApproval.rawValue {
            sessionStatus = nil
        }
        if subagent.liveInputCount == 0 && sessionStatus == SessionStatus.waitingForInput.rawValue {
            sessionStatus = nil
        }
        return SubagentProductStatus.resolve(status: subagent.status, sessionStatus: sessionStatus)
    }

    static func statusText(
        for subagent: SessionContextSubagent,
        session: AgentSession? = nil
    ) -> String {
        productStatus(for: subagent, session: session).localizedText
    }
}
