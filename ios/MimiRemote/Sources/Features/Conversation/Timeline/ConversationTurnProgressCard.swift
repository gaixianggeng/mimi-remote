import SwiftUI

struct TurnProgressCardIdentity: Hashable {
    let scope: ScopedSessionID
    let turn: TurnID
}

struct ConversationTurnProgressCard: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.conversationTimelineIsScrolling) private var scrolling
    @Environment(\.conversationDeferredMedia) private var deferLayout
    @Environment(\.phoneConversationDetailIsActive) private var detailActive
    @Environment(\.conversationMediaLayoutWillChange) private var willChangeLayout
    @Environment(\.openSubagentSession) private var openMember
    @ObservedObject private var slot: TurnProgressSlot
    let canNavigate: Bool
    let turnID: TurnID?
    @State private var presented: TurnProgressContent

    init(slot: TurnProgressSlot, canNavigate: Bool, turnID: TurnID? = nil) {
        self.turnID = turnID
        self.slot = slot
        self.canNavigate = canNavigate
        _presented = State(initialValue: slot.content)
    }

    private var tokens: ThemeTokens { themeStore.tokens(for: colorScheme) }
    private var isExpanded: Bool { slot.disclosure.expansionOverride ?? presented.defaultExpanded }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                willChangeLayout()
                slot.disclosure.expansionOverride = !isExpanded
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "list.bullet.clipboard")
                        .foregroundStyle(tokens.secondaryText)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.text("ui.turn_progress_title"))
                            .font(themeStore.uiFont(.subheadline, weight: .semibold))
                            .foregroundStyle(tokens.primaryText)
                        Text(presented.summary)
                            .font(themeStore.uiFont(.caption))
                            .foregroundStyle(tokens.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 2)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(themeStore.uiFont(.caption))
                        .foregroundStyle(tokens.secondaryText)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(L10n.text(isExpanded ? "ui.turn_progress_expanded" : "ui.turn_progress_collapsed"))
            .accessibilityIdentifier("conversation.progress.toggle")

            if isExpanded, let plan = presented.plan {
                steps(plan)
            }
            if isExpanded, let team = presented.team { steps(team, team: true) }
            let visible = isExpanded
                ? MemberWindow.visible(presented.members, limit: slot.disclosure.memberLimit, status: \.displayStatus)
                : presented.attention
            if !visible.isEmpty {
                Divider()
                if isExpanded { heading("ui.turn_progress_members") }
                ForEach(visible) { member in
                    memberButton(member)
                    if isExpanded { PreviousExecutions(relation: member.relation) }
                }
                if isExpanded && visible.count < presented.members.count {
                    MoreMembersButton(limit: $slot.disclosure.memberLimit, remaining: presented.members.count - visible.count)
                } else if !isExpanded, presented.hiddenFailures > 0 {
                    Button {
                        willChangeLayout()
                        slot.disclosure.expansionOverride = true
                    } label: {
                        Text(L10n.format("ui.turn_progress_more_failures", presented.hiddenFailures))
                            .font(themeStore.uiFont(.callout))
                            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("conversation.progress.failures")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(tokens.border.opacity(0.55))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.progress")
        .onChange(of: slot.content) { _, _ in synchronize() }
        .onChange(of: scrolling) { _, _ in synchronize() }
        .onChange(of: detailActive) { _, _ in synchronize() }
        .onAppear { synchronize() }
    }

    private func synchronize() {
        let revocable = presented.team != nil || presented.members.first?.relation.harnessMember == true
        let syncChanged = slot.content.planNeedsSync != presented.planNeedsSync
            || slot.content.counts[.awaitingSync] != presented.counts[.awaitingSync]
        guard slot.content != presented else { return }
        guard revocable || syncChanged || (detailActive && !scrolling) else {
            // 只有松手后确实可能改变行高的内容才需要提前记住正文位置。
            if detailActive && scrolling { deferLayout() }
            return
        }
        willChangeLayout()
        presented = slot.content
    }

    private func heading(_ key: String) -> some View {
        Text(L10n.text(key))
            .font(themeStore.uiFont(.caption, weight: .semibold))
            .foregroundStyle(tokens.secondaryText)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func steps(_ plan: TurnPlanSnapshot, team: Bool = false) -> some View {
        Divider()
        heading(team ? "ui.turn_progress_team" : "ui.turn_progress_steps")
        if let explanation = plan.explanation, !explanation.isEmpty {
            Text(explanation)
                .font(themeStore.uiFont(.callout))
                .foregroundStyle(tokens.secondaryText)
        }
        let showsAllSteps = team ? slot.disclosure.showsTeam : slot.disclosure.showsPlan
        let visible = showsAllSteps ? plan.steps.count : min(plan.steps.count, 6)
        ForEach(0..<visible, id: \.self) { index in
            let step = plan.steps[index]
            let owner = step.memberID.flatMap { slot.directory.labels[$0] ?? presented.nameByID[$0] } ?? step.ownerLabel
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: step.symbol)
                    .accessibilityHidden(true)
                    .foregroundStyle(step.status == "completed" ? tokens.tint(for: .active) : tokens.secondaryText)
                VStack(alignment: .leading, spacing: 3) {
                    Text(step.title)
                        .font(themeStore.uiFont(.callout))
                        .foregroundStyle(tokens.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    let status = !team && presented.planNeedsSync && step.status == "inProgress"
                        ? L10n.format("ui.turn_progress_previous_status", step.statusText) : step.statusText
                    Text([status, step.rawStatus, step.priorityText, owner].compactMap { $0 }.joined(separator: " · "))
                        .font(themeStore.uiFont(.caption))
                        .foregroundStyle(tokens.secondaryText)
                    if !step.dependencies.isEmpty {
                        let dependencies = step.dependencies.map { presented.taskTitles[$0] ?? "#\($0)" }
                        Text(L10n.format("ui.turn_progress_depends", dependencies.joined(separator: ", ")))
                            .font(themeStore.uiFont(.caption))
                            .foregroundStyle(tokens.secondaryText)
                    }
                }
            }
            .accessibilityElement(children: .combine)
        }
        if plan.steps.count > 6 {
            Button {
                willChangeLayout()
                slot.disclosure.toggleSteps(team: team)
            } label: {
                Text(showsAllSteps ? L10n.text("ui.turn_progress_fewer_steps")
                     : L10n.format("ui.turn_progress_all_steps", plan.steps.count))
                    .font(themeStore.uiFont(.caption, weight: .medium))
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(team ? "conversation.progress.team.steps" : "conversation.progress.plan.steps")
        }
    }

    private func memberButton(_ member: TurnProgressContent.Member) -> some View {
        let relation = member.relation
        let name = slot.directory.labels[member.id] ?? presented.name(for: member)
        let status = member.displayStatus
        return Button {
            guard canNavigate else { return }
            var selected = relation
            selected.displayedTurn = turnID
            openMember(selected)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: status.symbolName)
                    .font(themeStore.uiFont(status == .running ? .caption2 : .callout))
                    .frame(width: 20)
                    .foregroundStyle(status.color(tokens: tokens))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(name)
                        .font(themeStore.uiFont(.callout, weight: .medium))
                        .foregroundStyle(tokens.primaryText)
                    Text(member.statusLabel)
                        .font(themeStore.uiFont(.caption, weight: .medium))
                        .foregroundStyle(tokens.secondaryText)
                    if isExpanded {
                        if let role = relation.role, role != name {
                            detail(role)
                        }
                        if let assignment = relation.assignment, !presented.alreadyShows(assignment, for: member.id) {
                            detail(assignment)
                        }
                        if let activity = relation.statusMessage, activity != relation.assignment { detail(activity) }
                        if let result = relation.swarm?.result, result != relation.statusMessage { detail(result) }
                        if let time = member.updatedAt {
                            Text(TurnProgressContent.lastUpdate(time))
                                .font(themeStore.uiFont(.caption2))
                                .foregroundStyle(tokens.tertiaryText)
                        }
                    }
                }
                Spacer(minLength: 4)
                if canNavigate {
                    Image(systemName: "chevron.right")
                        .font(themeStore.uiFont(.caption))
                        .foregroundStyle(tokens.tertiaryText)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canNavigate)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("conversation.progress.member")
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .font(themeStore.uiFont(.caption))
            .foregroundStyle(tokens.secondaryText)
            .lineLimit(3)
    }
}

extension TurnProgressContent {
    static func lastUpdate(_ date: Date) -> String {
        L10n.format("ui.turn_progress_last_update", date.formatted(date: .abbreviated, time: .shortened))
    }

    var summary: String {
        var labels: [String] = []
        if !members.isEmpty {
            var details = [L10n.format("ui.turn_progress_loaded_members", members.count)]
            let order: [SubagentProductStatus] = [
                .awaitingApproval, .awaitingInput, .failed, .running, .dispatched,
                .preparing, .awaitingSync, .unconfirmed, .parked, .paused, .stopped, .cancelled, .unavailable,
                .unknown, .closed, .completed
            ]
            for status in order {
                if let count = counts[status] { details.append("\(status.localizedText) \(count)") }
            }
            labels.append(details.joined(separator: " · "))
        }
        if let plan {
            var details = [plan.isCompleteList
                ? L10n.format("ui.turn_progress_completed_count", completedSteps, plan.steps.count)
                : L10n.format("ui.turn_progress_known_steps", plan.steps.count)]
            if failedSteps > 0 { details.append(L10n.format("ui.turn_progress_failed_steps", failedSteps)) }
            if planNeedsSync { details.append(L10n.text("ui.turn_progress_sync")) }
            labels.append(details.joined(separator: " · "))
            if planNeedsSync, let planUpdatedAt { labels.append(Self.lastUpdate(planUpdatedAt)) }
        }
        if let team {
            var details = [L10n.format("ui.turn_progress_team_count", team.steps.count)]
            if failedTeamSteps > 0 { details.append(L10n.format("ui.turn_progress_failed_steps", failedTeamSteps)) }
            if !team.isCompleteList { details.append(L10n.text("ui.turn_progress_sync")) }
            labels.append(details.joined(separator: " · "))
        }
        return labels.joined(separator: "\n")
    }

    func name(for member: Member) -> String {
        nameByID[member.id] ?? member.relation.displayName
    }

    func alreadyShows(_ assignment: String, for member: SessionID) -> Bool {
        plan?.steps.prefix(6).contains { $0.memberID == member && $0.title == assignment } == true
    }
}

extension TurnProgressContent.Member {
    var statusLabel: String {
        var labels: [String] = []
        if displayStatus == .awaitingSync {
            labels.append(displayStatus.localizedText)
            if status != .unknown {
                labels.append(L10n.format("ui.turn_progress_previous_status", status.localizedText))
            }
        } else if status == .awaitingApproval {
            labels.append(approvals > 1 ? "\(status.localizedText) \(approvals)" : status.localizedText)
        }
        if inputCount > 0 {
            let title = SubagentProductStatus.awaitingInput.localizedText
            labels.append(inputCount > 1 ? "\(title) \(inputCount)" : title)
        }
        if labels.isEmpty { labels.append(status.localizedText) }
        if relation.claude?.background == true { labels.append(L10n.text("ui.turn_progress_background")) }
        if relation.claude?.workerRestart == true { labels.append(L10n.text("ui.turn_progress_restarted")) }
        return labels.joined(separator: " · ")
    }
}

extension TurnPlanSnapshot.Step {
    var priorityText: String? {
        switch priority {
        case "high": return L10n.text("ui.turn_progress_priority_high")
        case "medium": return L10n.text("ui.turn_progress_priority_medium")
        case "low": return L10n.text("ui.turn_progress_priority_low")
        default: return priority
        }
    }

    var statusText: String {
        switch status {
        case "pending": return L10n.text("ui.not_started")
        case "inProgress", "in_progress": return L10n.text("ui.in_progress")
        case "completed": return L10n.text("ui.complete")
        case "failed": return L10n.text("ui.abnormal")
        case "cancelled", "canceled": return L10n.text("ui.canceled")
        default: return L10n.text("ui.unknown")
        }
    }

    var symbol: String {
        switch status {
        case "pending": return "circle"
        case "inProgress", "in_progress": return "circle.dotted"
        case "completed": return "checkmark.circle.fill"
        case "failed": return "exclamationmark.triangle"
        case "cancelled", "canceled": return "xmark.circle"
        default: return "questionmark.circle"
        }
    }
}

struct MoreMembersButton: View {
    @Environment(\.conversationMediaLayoutWillChange) private var willChangeLayout
    @Binding var limit: Int
    let remaining: Int

    var body: some View {
        Button {
            willChangeLayout()
            limit += MemberWindow.batch
        } label: {
            Text(L10n.format("ui.turn_progress_more_members", min(remaining, MemberWindow.batch)))
                .font(.callout)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("subagent.more")
    }
}

struct PreviousExecutions: View {
    @Environment(\.conversationMediaLayoutWillChange) private var willChangeLayout
    @State private var expanded = false
    let relation: SessionContextSubagent

    var body: some View {
        if !relation.priorExecutions.isEmpty {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(relation.priorExecutions.reversed()) { run in
                    VStack(alignment: .leading, spacing: 4) {
                        Label(run.status.localizedText, systemImage: run.status.symbolName)
                        if let task = run.assignment { Text(task) }
                        if let detail = run.detail, detail != run.assignment { Text(detail) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                }
            } label: {
                Text(L10n.format("ui.turn_progress_previous_runs", relation.priorExecutions.count))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .onChange(of: expanded) { _, _ in willChangeLayout() }
        }
    }
}
