import SwiftUI

// The index has no RPC address, user response, form fields or approval body.
struct MemberIndexKey: Hashable, Sendable {
    let runtime: String
    let parent: SessionID

    init(runtime: String, parent: SessionID) {
        self.runtime = runtime
        self.parent = parent
    }

    init(_ session: AgentSession) {
        runtime = SessionRuntimePresentation.listPresentation(for: session)?.kind.rawValue ?? ""
        parent = session.id
    }
}

struct MemberQueueSummary: Equatable, Sendable {
    var approvals = 0
    var questions = 0
    var indirect = 0
    var firstTicket: UUID?
    var firstOrder: UInt64?
    var hasRequests: Bool { approvals > 0 || questions > 0 }

    // When reattaching, tickets may arrive one member at a time. Wait for
    // the indexed ticket instead of momentarily showing an unrelated one.
    func visibleTicket(in options: [UUID], selected: UUID?) -> UUID? {
        if let selected, options.contains(selected) { return selected }
        if let firstTicket { return options.contains(firstTicket) ? firstTicket : nil }
        return options.first
    }
}

struct MemberActivitySummary: Equatable {
    var queue = MemberQueueSummary()
    var running = 0
    var needsRefresh = false

    var group: MemberActivityGroup? {
        if queue.hasRequests { return .attention }
        return running > 0 ? .working : nil
    }

    var text: String {
        var parts: [String] = []
        if queue.approvals > 0 { parts.append(L10n.format("ui.turn_progress_queue_approvals", queue.approvals)) }
        if queue.questions > 0 { parts.append(L10n.format("ui.turn_progress_queue_questions", queue.questions)) }
        if running > 0 { parts.append(L10n.format("ui.turn_progress_queue_working", running)) }
        return parts.joined(separator: " · ")
    }
}

enum MemberActivityGroup: Hashable {
    case attention, working
}

struct MemberActivityGroups: Equatable, Hashable {
    var values: [MemberIndexKey: MemberActivityGroup] = [:]

    subscript(_ session: AgentSession) -> MemberActivityGroup? {
        guard !session.isSubagentThread, !values.isEmpty else { return nil }
        return values[MemberIndexKey(session)]
    }
}

struct MemberExecutionSignal: Sendable {
    let status: SubagentProductStatus
    var run: MemberExecutionID?
    var turn: TurnID?
    var starts = false

    struct Clock {
        var latest: MemberExecutionSignal
        var pastRuns: Set<MemberExecutionID> = []
        var pastTurns: Set<TurnID> = []

        mutating func accepts(_ incoming: MemberExecutionSignal) -> Bool {
            if let turn = incoming.turn, pastTurns.contains(turn) { return false }
            if let run = incoming.run, pastRuns.contains(run) { return false }
            let newRun = incoming.run != nil && incoming.run != latest.run
            if latest.status.isTerminal && !incoming.status.isTerminal &&
                !newRun && !(incoming.starts && incoming.run == nil) { return false }
            if let run = latest.run, newRun { pastRuns.insert(run) }
            if let turn = latest.turn, let next = incoming.turn, turn != next { pastTurns.insert(turn) }
            var next = incoming
            next.turn = incoming.turn ?? latest.turn
            next.run = incoming.run ?? latest.run
            latest = next
            return true
        }
    }
}

enum MemberIndexUpdate: Sendable {
    case queues(String, [SessionID: MemberQueueSummary])
    case activity(MemberIndexKey, [String: MemberExecutionSignal])
    case reset(String)
}

@MainActor @Observable
final class MemberActivitySlot {
    fileprivate(set) var value = MemberActivitySummary()
}

@MainActor @Observable
final class MemberAttentionIndex {
    private(set) var groups = MemberActivityGroups()
    @ObservationIgnored private var slots: [MemberIndexKey: MemberActivitySlot] = [:]
    @ObservationIgnored private var clocks: [MemberIndexKey: [String: MemberExecutionSignal.Clock]] = [:]
    @ObservationIgnored private var active: [MemberIndexKey: Set<String>] = [:]
    @ObservationIgnored private var waiting: [String: Set<SessionID>] = [:]
    @ObservationIgnored private var harnessParents: [SessionID: SessionID] = [:]

    func slot(for session: AgentSession) -> MemberActivitySlot? {
        guard groups[session] != nil else { return nil }
        return slots[MemberIndexKey(session)]
    }

    // Hints are presentation only. A disconnected row cannot alter grouping
    // or supply a ticket to the composer. Rows observe their individual slot.
    func presentationSlot(for session: AgentSession) -> MemberActivitySlot? {
        guard !session.isSubagentThread else { return nil }
        if let live = slot(for: session) { return live }
        return slots[MemberIndexKey(session)]
    }

    func didRefreshMembers(in session: AgentSession) {
        let key = MemberIndexKey(session)
        guard slots[key]?.value.needsRefresh == true else { return }
        publish(key)
    }

    func clear() {
        for slot in slots.values { slot.value = .init() }
        slots.removeAll()
        clocks.removeAll()
        active.removeAll()
        waiting.removeAll()
        harnessParents.removeAll()
        if !groups.values.isEmpty { groups = .init() }
    }

    func receive(_ update: MemberIndexUpdate) {
        switch update {
        case .queues(let runtime, let queues):
            let previous = waiting[runtime] ?? []
            waiting[runtime] = Set(queues.keys)
            for parent in previous.union(queues.keys) {
                publish(MemberIndexKey(runtime: runtime, parent: parent), queue: queues[parent] ?? .init())
            }
        case .activity(let key, let changes):
            for (child, change) in changes where child != key.parent {
                if clocks[key]?[child] == nil {
                    clocks[key, default: [:]][child] = .init(latest: change)
                } else if clocks[key]?[child]?.accepts(change) != true { continue }
                if change.status == .running { active[key, default: []].insert(child) }
                else { active[key]?.remove(child) }
            }
            if active[key]?.isEmpty == true { active[key] = nil }
            publish(key)
        case .reset(let runtime):
            for key in Array(slots.keys) where key.runtime == runtime {
                active[key] = nil
                // A Harness reset can revoke access. Retain no hint in that case.
                publish(key, queue: .init(), needsRefresh: runtime != "deepseek")
            }
            clocks = clocks.filter { $0.key.runtime != runtime }
            waiting[runtime] = nil
            if runtime == "deepseek" { harnessParents.removeAll() }
        }
    }

    // Only members present in *both* the native catalog and the authorized
    // directory reach this entry point. A removal revokes the mapping too.
    func replaceHarness(
        _ roster: [SessionID: [SessionContextSubagent]],
        requests: [HarnessInteractionStore.PendingInteraction] = []
    ) {
        guard !roster.isEmpty else { return }
        harnessParents = harnessParents.filter { roster[$0.value] == nil }
        for (parent, rows) in roster {
            let key = MemberIndexKey(runtime: "deepseek", parent: parent)
            var running: Set<String> = []
            for row in rows where row.harnessMember && row.parentThreadID == parent && row.id != parent {
                harnessParents[row.id] = parent
                if SubagentProductStatus.resolve(status: row.status) == .running { running.insert(row.id) }
            }
            active[key] = running.isEmpty ? nil : running
        }
        refreshHarness(requests)
        for parent in roster.keys { publish(MemberIndexKey(runtime: "deepseek", parent: parent)) }
    }

    func refreshHarness(_ requests: [HarnessInteractionStore.PendingInteraction]) {
        var queues: [SessionID: MemberQueueSummary] = [:]
        var seen: Set<String> = []
        for request in requests {
            guard let parent = harnessParents[request.sessionID], seen.insert(request.eventID).inserted else { continue }
            switch request.state {
            case .pending, .submitting, .responseUnknown: break
            case .resolved, .externallyCancelled: continue
            }
            queues[parent, default: .init()].indirect += 1
            if request.isApproval { queues[parent, default: .init()].approvals += 1 }
            else if request.isQuestion { queues[parent, default: .init()].questions += 1 }
        }
        receive(.queues("deepseek", queues))
    }

    private func publish(_ key: MemberIndexKey, queue: MemberQueueSummary? = nil, needsRefresh: Bool = false) {
        let slot = slots[key]
        let next = MemberActivitySummary(
            queue: queue ?? slot?.value.queue ?? .init(), running: active[key]?.count ?? 0,
            needsRefresh: needsRefresh
        )
        guard next != (slot?.value ?? .init()) else { return }
        let destination = slot ?? MemberActivitySlot()
        destination.value = next
        slots[key] = next.group == nil && !needsRefresh ? nil : destination
        if groups.values[key] != next.group { groups.values[key] = next.group }
    }
}

struct MemberActivityLabel: View {
    let slot: MemberActivitySlot

    var body: some View {
        let value = slot.value
        if value.needsRefresh {
            Label(L10n.text("ui.turn_progress_queue_refresh"), systemImage: "arrow.triangle.2.circlepath")
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("session.memberRefresh")
        } else if value.group != nil {
            Label(value.text, systemImage: value.queue.hasRequests ? "person.2.fill" : "person.2")
                .font(.caption)
                .foregroundStyle(value.queue.hasRequests ? Color.accentColor : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .help(L10n.text("ui.turn_progress_queue_hint"))
                .accessibilityHint(L10n.text("ui.turn_progress_queue_hint"))
                .accessibilityIdentifier("session.memberActivity")
        }
    }
}

/// Child questions never copy private fields or acquire input permission in the parent.
struct MemberRequestLocation: View {
    let parent: SessionID
    let queue: MemberQueueSummary
    @EnvironmentObject private var sessionStore: SessionStore
    @ObservedObject var contextStore: SessionContextStore
    @Environment(\.openSubagentSession) private var open

    var body: some View {
        let rows = queue.questions == 0 ? [] : contextStore.context(for: parent)?.subagents ?? []
        let questions = rows.filter { $0.parentThreadID == parent && ($0.liveInputCount ?? 0) > 0 }
        if !questions.isEmpty {
            Menu {
                ForEach(Array(questions.enumerated()), id: \.element.id) { index, member in
                    let name = questions.count == 1 ? member.displayName : "\(member.displayName) #\(index + 1)"
                    Button(L10n.format("ui.turn_progress_member_question", name)) { open(member) }
                }
                if sessionStore.selectedSession?.pendingUserInput == nil {
                    Text(L10n.text("ui.turn_progress_question_desktop"))
                }
            } label: {
                Label(L10n.format("ui.turn_progress_queue_questions", queue.questions), systemImage: "text.bubble")
                    .font(.callout)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("approval.memberQuestions")
        }
        if queue.indirect > 0 {
            Text(L10n.format("ui.turn_progress_indirect", queue.indirect))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
