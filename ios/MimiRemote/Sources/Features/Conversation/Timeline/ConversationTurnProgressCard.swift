import SwiftUI

struct TurnProgressCardIdentity: Hashable {
    let scope: ScopedSessionID
    let turn: TurnID
}

struct ConversationTurnProgressCard: View {
    private enum TitleCenter: AlignmentID {
        static func defaultValue(in dimensions: ViewDimensions) -> CGFloat { dimensions[VerticalAlignment.center] }
    }

    @ScaledMetric(relativeTo: .callout) private var titleSize: CGFloat = 16
    @ScaledMetric(relativeTo: .caption) private var captionSize: CGFloat = 12
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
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
    private var isMembersOnly: Bool { presented.plan == nil && presented.team == nil }
    private var runningColor: Color {
        SessionGeometricGlyphResolver.strokeColor(paletteIndex: 0, state: .running, colorScheme: colorScheme)
    }
    private var iconWidth: CGFloat { min(30, max(24, titleSize + 8)) }

    var body: some View {
        Group {
            if !isExpanded && presented.isAllCompleted {
                completedStrip
            } else {
                expandedOrActiveCard
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.progress")
        .onChange(of: slot.content) { _, _ in synchronize() }
        .onChange(of: scrolling) { _, _ in synchronize() }
        .onChange(of: detailActive) { _, _ in synchronize() }
        .onAppear { synchronize() }
    }

    private var completedStrip: some View {
        HStack {
            Button {
                willChangeLayout()
                slot.disclosure.expansionOverride = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(themeStore.uiFont(.caption, weight: .semibold))
                        .foregroundStyle(tokens.success)
                        .accessibilityHidden(true)
                    Text(presented.collapsedSummary)
                        .font(themeStore.uiFont(.caption, weight: .medium))
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(themeStore.uiFont(.caption2, weight: .semibold))
                        .foregroundStyle(tokens.tertiaryText)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(tokens.surface, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(tokens.groupRule, lineWidth: 1)
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(L10n.text("ui.turn_progress_collapsed"))
            .accessibilityIdentifier("conversation.progress.toggle")
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var expandedOrActiveCard: some View {
        let autoActivePreview: [TurnProgressContent.Member] =
            (!isExpanded && slot.disclosure.expansionOverride == nil && presented.attention.isEmpty)
            ? Array(presented.members.filter(\.isActiveWork).prefix(2))
            : []

        let shape = RoundedRectangle(cornerRadius: isMembersOnly ? 16 : 14, style: .continuous)
        return VStack(alignment: .leading, spacing: isMembersOnly ? 1 : 8) {
            cardHeader(autoSurfacesActive: !autoActivePreview.isEmpty)

            if isExpanded, let plan = presented.plan {
                steps(plan)
            }
            if isExpanded, let team = presented.team {
                steps(team, team: true)
            }

            if isExpanded {
                expandedMembersSection
            } else if !presented.attention.isEmpty {
                collapsedAttentionSection
            } else if !autoActivePreview.isEmpty {
                collapsedActiveSection(active: autoActivePreview)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, isMembersOnly ? 4 : 10)
        .background(tokens.surface, in: shape)
        .overlay {
            shape.strokeBorder(tokens.groupRule, lineWidth: isMembersOnly ? 1 / displayScale : 1)
        }
    }

    @ViewBuilder
    private var memberDivider: some View {
        if isMembersOnly {
            Rectangle().fill(tokens.border).frame(height: 1 / displayScale)
        } else {
            Divider()
        }
    }

    private func cardHeader(autoSurfacesActive: Bool) -> some View {
        Button {
            willChangeLayout()
            let nextExpanded = !isExpanded
            slot.disclosure.expansionOverride = nextExpanded
            if nextExpanded && autoSurfacesActive {
                slot.disclosure.showsCompletedMembers = true
            } else if !nextExpanded {
                slot.disclosure.showsCompletedMembers = false
            }
        } label: {
            HStack(alignment: VerticalAlignment(TitleCenter.self), spacing: 9) {
                headerIcon
                    .frame(width: iconWidth)
                    .accessibilityHidden(true)
                if isMembersOnly {
                    memberHeader
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.text("ui.turn_progress_title"))
                            .font(themeStore.uiFont(.subheadline, weight: .semibold))
                            .foregroundStyle(tokens.primaryText)
                        Text(presented.summary)
                            .font(themeStore.uiFont(.caption))
                            .foregroundStyle(tokens.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }

                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(themeStore.uiFont(.caption, weight: .semibold))
                    .foregroundStyle(tokens.tertiaryText)
                    .frame(width: 14)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 3)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(L10n.text(isExpanded ? "ui.turn_progress_expanded" : "ui.turn_progress_collapsed"))
        .accessibilityIdentifier("conversation.progress.toggle")
    }

    @ViewBuilder
    private var headerIcon: some View {
        let status = presented.headerStatus
        if status == .running {
            MemberActivityGlyph(color: tokens.tint(for: .active), size: iconWidth)
        } else {
            Image(systemName: status?.symbolName ?? "list.bullet.clipboard")
                .font(themeStore.uiFont(.callout, weight: .semibold))
                .foregroundStyle(status == .completed ? tokens.success : status?.color(tokens: tokens) ?? tokens.secondaryText)
        }
    }

    private var memberHeader: some View {
        let title = titleLabel(L10n.text("ui.turn_progress_members_title"), weight: .semibold)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                title.fixedSize()
                Spacer(minLength: 0)
                memberSummary.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                title
                memberSummary
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var memberSummary: some View {
        if presented.allMembersRunning {
            HStack(spacing: 4) {
                Circle().fill(runningColor).frame(width: 5.5, height: 5.5)
                    .accessibilityHidden(true)
                Text(L10n.plural("ui.turn_progress_members_running", count: presented.members.count))
                    .font(themeStore.uiFont(size: captionSize, weight: .medium))
                    .foregroundStyle(tokens.conversationSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tokens.elevatedSurface.opacity(0.84), in: Capsule())
            .overlay { Capsule().strokeBorder(tokens.border.opacity(0.6), lineWidth: 1 / displayScale) }
        } else {
            Text(presented.summary)
                .font(themeStore.uiFont(size: captionSize))
                .foregroundStyle(tokens.conversationSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func titleLabel(_ title: String, weight: Font.Weight) -> some View {
        Text(title)
            .font(themeStore.uiFont(size: titleSize, weight: weight))
            .foregroundStyle(tokens.primaryText)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
            .alignmentGuide(VerticalAlignment(TitleCenter.self)) { dimensions in
                let span = dimensions[.lastTextBaseline] - dimensions[.firstTextBaseline]
                return (dimensions.height - span) / 2
            }
    }

    @ViewBuilder
    private var expandedMembersSection: some View {
        let visible = MemberWindow.visible(
            presented.members,
            limit: slot.disclosure.memberLimit,
            status: \.displayStatus
        )
        if !visible.isEmpty {
            memberDivider
            if !isMembersOnly {
                heading("ui.turn_progress_subtasks")
            }
            let isPaginated = visible.count < presented.members.count
            let nonCompleted = visible.filter { $0.displayStatus != .completed }
            let completed = visible.filter { $0.displayStatus == .completed }

            if !isPaginated && !nonCompleted.isEmpty && !completed.isEmpty {
                ForEach(nonCompleted) { member in
                    memberButton(member, showsDetailLines: 2)
                    PreviousExecutions(relation: member.relation)
                }
                completedFoldToggle(
                    count: completed.count,
                    isShowingCompleted: slot.disclosure.showsCompletedMembers
                ) {
                    willChangeLayout()
                    slot.disclosure.showsCompletedMembers.toggle()
                }
                if slot.disclosure.showsCompletedMembers {
                    ForEach(completed) { member in
                        memberButton(member, showsDetailLines: 2)
                        PreviousExecutions(relation: member.relation)
                    }
                }
            } else {
                ForEach(visible) { member in
                    memberButton(member, showsDetailLines: 2)
                    PreviousExecutions(relation: member.relation)
                }
                if isPaginated {
                    MoreMembersButton(
                        limit: $slot.disclosure.memberLimit,
                        remaining: presented.members.count - visible.count
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var collapsedAttentionSection: some View {
        memberDivider
        ForEach(presented.attention) { member in
            memberButton(member, showsDetailLines: 1)
        }
        if presented.hiddenFailures > 0 {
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

    @ViewBuilder
    private func collapsedActiveSection(active: [TurnProgressContent.Member]) -> some View {
        memberDivider
        ForEach(active) { member in
            memberButton(member, showsDetailLines: 1)
        }
        let completedCount = presented.counts[.completed] ?? 0
        if completedCount > 0 {
            completedFoldToggle(count: completedCount, isShowingCompleted: false) {
                willChangeLayout()
                slot.disclosure.expansionOverride = true
                slot.disclosure.showsCompletedMembers = true
            }
        }
    }

    private func completedFoldToggle(
        count: Int,
        isShowingCompleted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 0) {
            Divider()
                .opacity(0.6)
            Button(action: action) {
                HStack(spacing: 9) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(themeStore.uiFont(.caption, weight: .semibold))
                        .frame(width: iconWidth)
                        .foregroundStyle(tokens.success)
                        .accessibilityHidden(true)
                    Text(
                        isShowingCompleted
                            ? L10n.plural("ui.turn_progress_subtasks_collapse_completed", count: count)
                            : L10n.plural("ui.turn_progress_subtasks_completed_fold", count: count)
                    )
                    .font(themeStore.uiFont(.caption, weight: .medium))
                    .foregroundStyle(tokens.secondaryText)
                    Spacer(minLength: 4)
                    Image(systemName: isShowingCompleted ? "chevron.up" : "chevron.down")
                        .font(themeStore.uiFont(.caption, weight: .semibold))
                        .frame(width: 14)
                        .foregroundStyle(tokens.tertiaryText)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("conversation.progress.completed.toggle")
        }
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

    private func memberButton(_ member: TurnProgressContent.Member, showsDetailLines: Int) -> some View {
        let relation = member.relation
        let name = slot.directory.labels[member.id] ?? presented.name(for: member)
        let status = member.displayStatus
        let detailText = member.primaryDetail(
            skippingAssignment: presented.alreadyShows(relation.assignment ?? "", for: member.id)
        )
        let statusColor = status == .completed ? tokens.success : status.color(tokens: tokens)
        let showsSyncTimestamp = isExpanded && status == .awaitingSync

        return Button {
            guard canNavigate else { return }
            var selected = relation
            selected.displayedTurn = turnID
            openMember(selected)
        } label: {
            HStack(alignment: VerticalAlignment(TitleCenter.self), spacing: 9) {
                Group {
                    if status == .running {
                        MemberActivityGlyph(memberID: member.id, color: runningColor, size: iconWidth - 2)
                    } else {
                        Image(systemName: status.symbolName)
                            .font(themeStore.uiFont(.callout))
                            .foregroundStyle(statusColor)
                    }
                }
                .frame(width: iconWidth)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    let title = titleLabel(name, weight: .medium)
                    if presented.showsStatusPill(for: member) {
                        let pill = statusPill(label: member.statusLabel, status: status)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) {
                                title.fixedSize()
                                pill.fixedSize()
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                title
                                pill
                            }
                        }
                    } else {
                        title
                    }
                    if let detailText {
                        detail(detailText, lineLimit: showsDetailLines)
                    }
                    if showsSyncTimestamp, let time = member.updatedAt {
                        Text(TurnProgressContent.lastUpdate(time))
                            .font(themeStore.uiFont(.caption2))
                            .foregroundStyle(tokens.tertiaryText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if canNavigate {
                    Image(systemName: "chevron.right")
                        .font(themeStore.uiFont(.caption, weight: .semibold))
                        .foregroundStyle(tokens.tertiaryText)
                        .frame(width: 14)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 4)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canNavigate)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([name, member.statusLabel, detailText].compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("conversation.progress.member")
    }

    private func statusPill(label: String, status: SubagentProductStatus) -> some View {
        let style = statusPillStyle(for: status)
        return Text(label)
            .font(themeStore.uiFont(size: captionSize, weight: .medium))
            .foregroundStyle(style.foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(style.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func statusPillStyle(for status: SubagentProductStatus) -> (foreground: Color, background: Color) {
        switch status {
        case .running:
            return (tokens.conversationSecondaryText, tokens.elevatedSurface)
        case .preparing, .dispatched:
            let tint = tokens.tint(for: .active)
            return (tint, tint.opacity(0.12))
        case .awaitingApproval, .awaitingInput:
            let tint = tokens.tint(for: .warning)
            return (tint, tint.opacity(0.14))
        case .failed:
            return (.red, Color.red.opacity(0.12))
        default:
            return (tokens.secondaryText, tokens.groupRule.opacity(0.45))
        }
    }

    private func detail(_ text: String, lineLimit: Int) -> some View {
        Text(text)
            .font(themeStore.uiFont(size: captionSize))
            .foregroundStyle(tokens.conversationSecondaryText)
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 汇总保持轨道球，行图标跟随成员身份。滚动复用时按绝对时间恢复，不累加动画。
private struct MemberActivityGlyph: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.phoneConversationDetailIsActive) private var detailActive
    @State private var visible = false

    var memberID: SessionID?
    let color: Color
    let size: CGFloat

    var body: some View {
        let spec = memberID.map { SessionGeometricGlyphResolver.spec(for: $0) }
            ?? SessionGeometricGlyphSpec(kind: .orbitalSphere, paletteIndex: 0, breathOffset: 0.5)
        GeometricGlyphArtwork(
            spec: spec, color: color,
            animates: visible && detailActive && scenePhase == .active,
            rotationPeriod: memberID == nil ? 28 : 14,
            breathIntensity: memberID == nil ? 0.2 : 0.4
        )
        .frame(width: size, height: size)
        .onAppear { visible = true }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .onDisappear { visible = false }
    }
}

extension TurnProgressContent {
    var headerStatus: SubagentProductStatus? {
        if isAllCompleted { return .completed }
        if counts[.awaitingApproval] != nil || counts[.awaitingInput] != nil { return .awaitingApproval }
        if counts[.failed] != nil || failedSteps > 0 || failedTeamSteps > 0 { return .failed }
        if counts[.running] != nil { return .running }
        if counts[.preparing] != nil { return .preparing }
        if counts[.dispatched] != nil { return .dispatched }
        if counts[.awaitingSync] != nil || planNeedsSync { return .awaitingSync }
        return nil
    }

    var allMembersRunning: Bool {
        counts.count == 1 && counts[.running] == members.count
    }

    func showsStatusPill(for member: Member) -> Bool {
        // 只有纯成员卡的标题已完整表达所有成员的同一状态时才合并。
        if plan == nil && team == nil && allMembersRunning && !hasExecutionFlags { return false }
        return member.needsStatusPill
    }

    static func lastUpdate(_ date: Date) -> String {
        L10n.format("ui.turn_progress_last_update", date.formatted(date: .abbreviated, time: .shortened))
    }

    private var summarySegments: [String] {
        var labels: [String] = []
        if !members.isEmpty {
            if members.allSatisfy({ $0.displayStatus == .completed }) {
                labels.append(L10n.plural("ui.turn_progress_subtasks_completed", count: members.count))
            } else {
                var details: [String] = []
                let order: [SubagentProductStatus] = [
                    .awaitingApproval, .awaitingInput, .failed, .running, .dispatched,
                    .preparing, .awaitingSync, .unconfirmed, .parked, .paused, .stopped, .cancelled, .unavailable,
                    .unknown, .closed, .completed
                ]
                for status in order {
                    if let count = counts[status] { details.append("\(status.localizedText) \(count)") }
                }
                if details.isEmpty {
                    details.append(L10n.format("ui.turn_progress_member_count", members.count))
                }
                labels.append(details.joined(separator: " · "))
            }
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
        return labels
    }

    var summary: String {
        summarySegments.joined(separator: "\n")
    }

    var collapsedSummary: String {
        summarySegments.joined(separator: " · ")
    }

    func name(for member: Member) -> String {
        nameByID[member.id] ?? member.relation.displayName
    }

    func alreadyShows(_ assignment: String, for member: SessionID) -> Bool {
        plan?.steps.prefix(6).contains { $0.memberID == member && $0.title == assignment } == true
    }
}

extension TurnProgressContent.Member {
    var isActiveWork: Bool {
        switch displayStatus {
        case .running, .preparing, .dispatched: return true
        default: return false
        }
    }

    var needsStatusPill: Bool {
        displayStatus != .completed || inputCount > 0 || hasExecutionFlags
    }

    func primaryDetail(skippingAssignment: Bool) -> String? {
        let candidates: [String?] = [
            relation.swarm?.result,
            relation.statusMessage,
            skippingAssignment ? nil : relation.assignment
        ]
        for candidate in candidates {
            if let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        if let role = relation.role?.trimmingCharacters(in: .whitespacesAndNewlines),
           !role.isEmpty,
           role.lowercased() != "default",
           role != relation.displayName {
            return role
        }
        return nil
    }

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
