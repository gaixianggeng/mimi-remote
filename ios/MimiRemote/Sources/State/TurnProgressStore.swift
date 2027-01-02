import Foundation
import Observation

struct TurnPlanSnapshot: Hashable {
    struct Step: Hashable {
        let title: String
        let status: String
        var taskID: String?
        var memberID: String?
        var ownerLabel: String?
        var dependencies: [String] = []
        var priority: String?
        var rawStatus: String?

        var marker: String {
            switch status {
            case "completed": return "✓"
            case "inProgress": return "→"
            default: return "·"
            }
        }
    }

    let steps: [Step]
    var explanation: String?
    var isCompleteList = true

    static func parse(_ raw: CodexAppServerJSONValue?, explanation: String?) -> Self? {
        guard let values = raw?.arrayValue else { return nil }
        var steps: [Step] = []
        for value in values {
            guard let record = value.objectValue,
                  let title = record["step"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { return nil }
            steps.append(Step(
                title: title,
                status: record["status"]?.stringValue ?? "unknown",
                taskID: CodexSubagentItemProjection.validID(record["taskId"]?.stringValue),
                memberID: CodexSubagentItemProjection.validID(record["memberThreadId"]?.stringValue),
                ownerLabel: CodexSubagentItemProjection.preview(record["owner"]?.stringValue),
                dependencies: record["dependencies"]?.arrayValue?.compactMap {
                    CodexSubagentItemProjection.validID($0.stringValue)
                } ?? []
            ))
        }
        return Self(steps: steps, explanation: explanation)
    }

    // ACP sends whole lists with no stable task IDs, owners or dependencies.
    static func agyItem(_ item: [String: CodexAppServerJSONValue]) -> Self? {
        guard item["type"]?.stringValue == "plan", let values = item["agyPlan"]?.arrayValue else { return nil }
        var steps: [Step] = []
        for value in values {
            guard let record = value.objectValue,
                  let title = record["step"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, let status = record["status"]?.stringValue, !status.isEmpty else { return nil }
            let known = ["completed", "inProgress", "pending"].contains(status)
            steps.append(Step(
                title: title, status: known ? status : "unknown",
                priority: CodexSubagentItemProjection.preview(record["priority"]?.stringValue),
                rawStatus: known ? nil : CodexSubagentItemProjection.preview(
                    status == "unknown" ? record["rawStatus"]?.stringValue : status
                )
            ))
        }
        return Self(steps: steps)
    }

    var plainText: String {
        ([explanation].compactMap { $0 } + steps.map { "\($0.marker) \($0.title)" }).joined(separator: "\n")
    }
}

extension AgentMessage {
    func canCoalescePlan(with next: AgentMessage) -> Bool {
        guard turnPlan != nil || next.turnPlan != nil else { return true }
        guard turnPlan != nil, next.turnPlan != nil else { return false }
        return revision <= next.revision
    }
}

struct TurnProgressUpdate: Hashable {
    let turnID: TurnID
    var plan: TurnPlanSnapshot?
    var members: [SessionContextSubagent] = []
    var revision: ModelRevision?
    var sequence: EventSequence?
    var timestamp: Date?
    var isHistory = false
    var isSupplementalPlan = false
    var harnessReplacement = false
    var team: TurnPlanSnapshot?
    // Buffered native events keep the shared projector clock but cannot
    // make a previously finished turn active when revisiting a session.
    var detached = false
    var ended = false
}

extension SessionContextSnapshot {
    func withProgress(_ metadata: AgentEventMetadata, originalTurn: TurnID? = nil) -> Self {
        guard !subagents.isEmpty, progressChanges.isEmpty, let turn = metadata.turnID ?? originalTurn else { return self }
        var next = self
        next.progressChanges = [TurnProgressUpdate(
            turnID: turn, members: subagents, revision: metadata.revision,
            sequence: metadata.seq, timestamp: metadata.createdAt ?? updatedAt, detached: metadata.turnID == nil
        )]
        return next
    }
}

/// Only the set of visible turn IDs participates in the timeline cache key.
struct TurnProgressLayout: Equatable {
    var turns: Set<TurnID> = []
    var latestLiveTurn: TurnID?
}

// A request menu contains only a subset of members. Number duplicate names
// once in the parent directory, never by menu position or by ticket order.
@MainActor
@Observable
final class MemberDirectoryNames {
    private(set) var labels: [SessionID: String] = [:]

    // Reserve both actual names and generated labels. A second use of an
    // actual name changes the first member's label as well as the new one.
    @ObservationIgnored private var firstOwner: [String: Int] = [:]
    @ObservationIgnored private var defaultName: String?

    func update(_ rows: [SessionContextSubagent], appendedOne: Bool = false) {
        let fallback = L10n.text("ui.sub_agent")
        if appendedOne, defaultName == fallback, rows.count == labels.count + 1,
           let last = rows.last, labels[last.id] == nil, append(last, to: rows) { return }

        let next = Self.directoryLabels(rows)
        firstOwner = next.firstOwner
        defaultName = fallback
        if labels != next.labels { labels = next.labels }
    }

    private func append(_ member: SessionContextSubagent, to rows: [SessionContextSubagent]) -> Bool {
        let name = member.displayName
        let index = rows.count - 1
        guard let first = firstOwner[name] else {
            firstOwner[name] = index
            labels[member.id] = name
            return true
        }
        let original = rows[first]
        let originalName = original.displayName
        // An incoming real name like "Review #1" can displace a generated
        // label. Rebuild with all real names reserved before numbering.
        guard originalName == name else { return false }
        if labels[original.id] == name {
            let firstLabel = Self.numbered(originalName, at: first, in: &firstOwner)
            let newLabel = Self.numbered(name, at: index, in: &firstOwner)
            labels.merge([original.id: firstLabel, member.id: newLabel]) { _, new in new }
        } else {
            labels[member.id] = Self.numbered(name, at: index, in: &firstOwner)
        }
        return true
    }

    private static func numbered(_ name: String, at index: Int, in owners: inout [String: Int]) -> String {
        var label = name
        repeat { label += " #\(index + 1)" } while owners[label] != nil
        owners[label] = index
        return label
    }

    static func makeLabels(_ rows: [SessionContextSubagent]) -> [SessionID: String] {
        directoryLabels(rows).labels
    }

    private static func directoryLabels(
        _ rows: [SessionContextSubagent]
    ) -> (labels: [SessionID: String], firstOwner: [String: Int]) {
        let names = rows.map(\.displayName)
        var firstOwner = [String: Int]()
        var repeated = Set<String>()
        for (offset, name) in names.enumerated() {
            if firstOwner[name] == nil { firstOwner[name] = offset } else { repeated.insert(name) }
        }
        var result: [SessionID: String] = [:]
        for (offset, row) in rows.enumerated() {
            let name = names[offset]
            result[row.id] = repeated.contains(name) ? numbered(name, at: offset, in: &firstOwner) : name
        }
        return (result, firstOwner)
    }
}

struct TurnProgressContent: Equatable {
    struct Member: Identifiable, Equatable {
        var relation: SessionContextSubagent
        var status: SubagentProductStatus
        var approvals: Int
        var updatedAt: Date?
        var inputCount = 0
        var id: String { relation.id }

        var hasExecutionFlags: Bool {
            relation.claude?.background == true || relation.claude?.workerRestart == true
        }

        var displayStatus: SubagentProductStatus {
            SubagentStatusPresentation.presentation(status, for: relation, approvals: approvals > 0, input: inputCount > 0)
        }
    }

    var plan: TurnPlanSnapshot?
    var planUpdatedAt: Date?
    var planNeedsSync = false
    var members: [Member] = []
    var team: TurnPlanSnapshot?

    private(set) var nameByID: [String: String] = [:]
    private(set) var counts: [SubagentProductStatus: Int] = [:]
    private(set) var attention: [Member] = []
    private(set) var hasExecutionFlags = false
    private(set) var completedSteps = 0
    private(set) var failedSteps = 0
    private(set) var failedTeamSteps = 0
    private(set) var taskTitles: [String: String] = [:]

    mutating func indexPresentation() {
        let names = members.map { $0.relation.displayName }
        let grouped = Dictionary(grouping: names, by: { $0 })
        var labels: [String: String] = [:]
        var totals: [SubagentProductStatus: Int] = [:]
        var waiting: [Member] = []
        var failures: [Member] = []
        for (index, member) in members.enumerated() {
            let name = names[index]
            labels[member.id] = grouped[name]?.count == 1 ? name : "\(name) #\(index + 1)"
            let status = member.displayStatus
            if status == .awaitingApproval {
                totals[.awaitingApproval, default: 0] += max(member.approvals, 1)
                if member.inputCount > 0 { totals[.awaitingInput, default: 0] += member.inputCount }
            } else {
                totals[status, default: 0] += max(member.inputCount, 1)
            }
            switch status {
            case .awaitingApproval, .awaitingInput: waiting.append(member)
            case .failed where failures.count < MemberWindow.failurePreview: failures.append(member)
            default: break
            }
        }
        counts = totals
        hasExecutionFlags = members.contains { $0.hasExecutionFlags }
        nameByID = labels
        attention = waiting + failures
        var titles: [String: String] = [:]
        completedSteps = 0
        failedSteps = 0
        failedTeamSteps = 0
        for step in plan?.steps ?? [] {
            if step.status == "completed" { completedSteps += 1 }
            if step.status == "failed" { failedSteps += 1 }
            if let id = step.taskID { titles[id] = titles[id] == nil ? step.title : "#\(id)" }
        }
        for step in team?.steps ?? [] {
            if step.status == "failed" { failedTeamSteps += 1 }
            if let id = step.taskID { titles[id] = step.title }
        }
        taskTitles = titles
    }

    var isEmpty: Bool { plan == nil && team == nil && members.isEmpty }
    var hasPendingSteps: Bool {
        planNeedsSync
            || plan?.isCompleteList == false
            || team?.isCompleteList == false
            || plan?.steps.contains { $0.status != "completed" } == true
            || team?.steps.contains { $0.status != "completed" } == true
    }
    var isAllCompleted: Bool {
        !isEmpty && !hasPendingSteps && members.allSatisfy { $0.displayStatus == .completed }
    }
    var defaultExpanded: Bool {
        guard !isAllCompleted else { return false }
        return members.count < SubagentStatusPresentation.collapseThreshold
    }
    var hiddenFailures: Int { max(0, (counts[.failed] ?? 0) - MemberWindow.failurePreview) }
}

enum MemberWindow {
    static let batch = 32
    static let failurePreview = 3

    static func visible<Row>(
        _ rows: [Row], limit: Int, status: (Row) -> SubagentProductStatus
    ) -> [Row] {
        guard rows.count > 1 else { return rows }
        var requests: [Row] = []
        var failures: [Row] = []
        var active: [Row] = []
        var other: [Row] = []
        for row in rows {
            switch status(row) {
            case .awaitingApproval, .awaitingInput: requests.append(row)
            case .failed:
                if failures.count < limit + failurePreview { failures.append(row) }
            case .running, .preparing, .dispatched:
                if active.count < limit { active.append(row) }
            default: if other.count < limit { other.append(row) }
            }
        }
        // Requests stay reachable even when a large batch failed. Keep a
        // small failure preview alongside running work, page the rest.
        var visible = requests
        visible.append(contentsOf: failures.prefix(failurePreview))
        let running = active.prefix(batch / 2)
        visible.append(contentsOf: running)
        var remaining = limit - running.count
        let moreFailures = failures.dropFirst(failurePreview).prefix(remaining)
        visible.append(contentsOf: moreFailures)
        remaining -= moreFailures.count
        let moreActive = active.dropFirst(running.count).prefix(remaining)
        visible.append(contentsOf: moreActive)
        visible.append(contentsOf: other.prefix(remaining - moreActive.count))
        return visible
    }
}

/// A timeline row may disappear while a member detail is open. Keep the
/// reading position on its scoped turn, independent of runtime snapshots.
struct TurnProgressDisclosure: Equatable {
    var expansionOverride: Bool?
    var memberLimit = MemberWindow.batch
    var showsPlan = false
    var showsTeam = false
    var showsCompletedMembers = false

    mutating func toggleSteps(team: Bool) {
        if team { showsTeam.toggle() }
        else { showsPlan.toggle() }
    }
}

/// One publisher per turn. The timeline does not subscribe to step text or
/// member changes. Tickets and private question data stay in the live runtime.
@MainActor
final class TurnProgressSlot: ObservableObject {
    let directory: MemberDirectoryNames

    init(directory: MemberDirectoryNames? = nil) {
        self.directory = directory ?? MemberDirectoryNames()
    }

    @Published private(set) var content = TurnProgressContent()
    @Published var disclosure = TurnProgressDisclosure()
    private var memberIndex: [SessionID: Int] = [:]
    private var lastPlanRevision: ModelRevision?
    private var lastPlanSequence: EventSequence?
    private var receivedPlan = false
    private var hasLivePlan = false
    private var acceptsRestoredPlan = false
    private var latestMemberSequence: [SessionID: EventSequence] = [:]

    private func publish(_ value: TurnProgressContent) {
        guard value.members != content.members || value.plan != content.plan || value.team != content.team
                || value.planNeedsSync != content.planNeedsSync || value.planUpdatedAt != content.planUpdatedAt else { return }
        var indexed = value
        indexed.indexPresentation()
        content = indexed
    }

    func retireConnection(restoresChecklist: Bool) {
        acceptsRestoredPlan = restoresChecklist
        if restoresChecklist { receivedPlan = false }
        // Projector sequence numbers survive a transport replacement.
        var next = content
        next.planNeedsSync = next.plan?.steps.contains { $0.status != "completed" } == true
        for index in next.members.indices {
            var row = next.members[index]
            row.relation.isHistory = true
            row.relation.historyPosition = nil
            row.approvals = 0
            row.inputCount = 0
            row.status = SubagentStatusPresentation.productStatus(for: row.relation)
            next.members[index] = row
        }
        publish(next)
    }

    func apply(
        _ update: TurnProgressUpdate, parent: SessionID,
        interaction: (String) -> SessionContextSubagent?
    ) {
        var next = content
        if update.harnessReplacement {
            next.team = update.team
            next.members = update.members.map { member($0, current: nil, timestamp: nil) }
            memberIndex = Dictionary(uniqueKeysWithValues: next.members.enumerated().map { ($1.id, $0) })
            publish(next)
            return
        }
        if let plan = update.plan, acceptsPlan(update) {
            receivedPlan = true
            if !update.isHistory { acceptsRestoredPlan = false }
            if !update.isHistory && !hasLivePlan {
                hasLivePlan = true
                lastPlanRevision = nil
                lastPlanSequence = nil
            }
            lastPlanSequence = update.sequence ?? lastPlanSequence
            lastPlanRevision = update.revision ?? lastPlanRevision
            let replacement = plan.steps.isEmpty ? nil : plan
            if next.plan != replacement || next.planNeedsSync {
                next.planUpdatedAt = replacement == nil ? nil : update.timestamp
            }
            next.plan = replacement
            next.planNeedsSync = false
        }
        for var row in update.members {
            guard CodexSubagentItemProjection.validID(row.id) != nil,
                  row.id != parent, row.parentThreadID == parent else { continue }
            let position = memberIndex[row.id]
            let previous = position.map { next.members[$0] }
            if !update.isHistory, let sequence = update.sequence {
                if let latest = latestMemberSequence[row.id], latest > sequence { continue }
                latestMemberSequence[row.id] = sequence
            }
            row.isHistory = update.isHistory
            if let previous { row.supplement(from: previous.relation) }
            row.startsExecution = false
            row.pendingApproval = nil
            row.liveApprovals = nil
            row.liveInputCount = nil
            let value = member(row, current: interaction(row.id), timestamp: previous?.updatedAt)
            guard value != previous else { continue }
            var replacement = value
            if previous?.relation.executionID != row.executionID || previous?.relation.status != row.status
                || previous?.relation.isHistory != row.isHistory {
                replacement.updatedAt = update.timestamp
            } else if !row.isHistory || previous?.updatedAt == nil {
                replacement.updatedAt = update.timestamp ?? previous?.updatedAt
            }
            if let position, let previous, update.members.count == 1, update.plan == nil,
               previous.displayStatus == replacement.displayStatus,
               previous.approvals == replacement.approvals, previous.inputCount == replacement.inputCount,
               previous.relation.displayName == replacement.relation.displayName,
               ![.awaitingApproval, .awaitingInput, .failed].contains(replacement.displayStatus) {
                // A single activity edit leaves every summary index and pinned row intact.
                next.members[position] = replacement
                content = next
                return
            }
            if let position { next.members[position] = replacement }
            else {
                memberIndex[row.id] = next.members.count
                next.members.append(replacement)
            }
        }
        publish(next)
    }

    private func acceptsPlan(_ update: TurnProgressUpdate) -> Bool {
        // A continuation can fill a gap but never supersedes a summary, even an explicit clear.
        if update.isSupplementalPlan && receivedPlan { return false }
        // History and live events use independent version spaces.
        if update.isHistory && hasLivePlan { return acceptsRestoredPlan }
        if !update.isHistory && !hasLivePlan { return true }
        if let lastPlanRevision, let revision = update.revision, revision <= lastPlanRevision { return false }
        if let lastPlanSequence, let sequence = update.sequence, sequence <= lastPlanSequence { return false }
        return true
    }

    func refreshInteraction(for id: String, current: SessionContextSubagent?) {
        guard let index = memberIndex[id] else { return }
        let previous = content.members[index]
        let value = member(previous.relation, current: current, timestamp: previous.updatedAt)
        if value != previous {
            var next = content
            next.members[index] = value
            publish(next)
        }
    }

    private func member(
        _ relation: SessionContextSubagent, current: SessionContextSubagent?, timestamp: Date?
    ) -> TurnProgressContent.Member {
        var display = relation
        // An old turn can still contain a positive roster count. Once a
        // newer turn owns this member, that count is no longer actionable.
        display.liveApprovals = current == nil ? [] : current?.liveApprovals
        display.liveInputCount = current?.liveInputCount
        display.pendingApproval = current?.pendingApproval
        return .init(
            relation: relation, status: SubagentStatusPresentation.productStatus(for: display),
            approvals: display.pendingRequestCount, updatedAt: timestamp,
            inputCount: max(0, display.liveInputCount ?? 0)
        )
    }
}

@MainActor
@Observable
final class TurnProgressStore {
    @ObservationIgnored private var directories: [ScopedSessionID: MemberDirectoryNames] = [:]

    func directory(for scope: ScopedSessionID) -> MemberDirectoryNames {
        if let directory = directories[scope] { return directory }
        let directory = MemberDirectoryNames()
        directories[scope] = directory
        return directory
    }

    private var layouts: [ScopedSessionID: TurnProgressLayout] = [:]
    @ObservationIgnored private var slots: [ScopedSessionID: [TurnID: TurnProgressSlot]] = [:]
    @ObservationIgnored private var owners: [ScopedSessionID: [SessionID: Owner]] = [:]
    @ObservationIgnored private var latestSequence: [ScopedSessionID: EventSequence] = [:]

    @ObservationIgnored var liveMembersToRetain: ((ScopedSessionID) -> Set<SessionID>)?
    @ObservationIgnored var didRemoveScope: ((ScopedSessionID) -> Void)?

    private struct Owner {
        let turn: TurnID
        let history: Bool
        var position: MemberHistoryPosition?
        let sequence: EventSequence?
        var earlierTurns: Set<TurnID> = []

        func accepts(_ other: Owner) -> Bool {
            if other.history {
                guard history else { return false }
                guard let current = position else {
                    return turn == other.turn || !earlierTurns.contains(other.turn)
                }
                guard let incoming = other.position else { return false }
                return incoming > current
            }
            if turn != other.turn && earlierTurns.contains(other.turn) { return false }
            if !history, let sequence, let incoming = other.sequence { return incoming > sequence }
            return true
        }
    }

    func owns(_ id: SessionID, turn: TurnID, in scope: ScopedSessionID) -> Bool {
        owners[scope]?[id]?.turn == turn
    }

    func isSuperseded(_ id: SessionID, turn: TurnID, in scope: ScopedSessionID) -> Bool {
        guard let owner = owners[scope]?[id] else { return false }
        return owner.turn != turn
    }

    func mayUpdateDirectory(_ id: SessionID, change: TurnProgressUpdate, in scope: ScopedSessionID) -> Bool {
        guard !change.isHistory, let owner = owners[scope]?[id] else { return true }
        return owner.accepts(Owner(turn: change.turnID, history: false, position: nil, sequence: change.sequence))
    }

    func layout(for scope: ScopedSessionID) -> TurnProgressLayout {
        layouts[scope] ?? TurnProgressLayout()
    }

    func slot(for scope: ScopedSessionID, turn: TurnID) -> TurnProgressSlot? {
        slots[scope]?[turn]
    }

    func hasState(for scope: ScopedSessionID) -> Bool {
        slots[scope] != nil || owners[scope] != nil || latestSequence[scope] != nil || layouts[scope] != nil
    }

    func removeDirectory(for scope: ScopedSessionID) {
        directories.removeValue(forKey: scope)?.update([])
    }

    func remove(scope: ScopedSessionID, evictingTranscript: Bool = false) {
        // Cards belong to the evicted transcript. In-flight members can still
        // be visible, so keep their event ordering until the connection resets.
        let retained = evictingTranscript && owners[scope] != nil ? liveMembersToRetain?(scope) : nil
        if let retained, !retained.isEmpty, let current = owners[scope] {
            let live = current.filter { retained.contains($0.key) && !$0.value.history }
            owners[scope] = live.isEmpty ? nil : live
        } else {
            owners[scope] = nil
        }
        removeDirectory(for: scope)
        if owners[scope] == nil { latestSequence[scope] = nil }
        slots[scope] = nil
        if layouts[scope] != nil { layouts[scope] = nil }
        didRemoveScope?(scope)
    }

    func remove(profileID: String) {
        for key in Array(directories.keys) where key.profileID == profileID {
            directories.removeValue(forKey: key)?.update([])
        }
        latestSequence = latestSequence.filter { $0.key.profileID != profileID }
        slots = slots.filter { $0.key.profileID != profileID }
        owners = owners.filter { $0.key.profileID != profileID }
        layouts = layouts.filter { $0.key.profileID != profileID }
    }

    func resetHistory(for scope: ScopedSessionID, retiringConnection: Bool, restoresChecklist: Bool = false) {
        if retiringConnection {
            owners[scope] = nil
            if slots[scope] == nil { latestSequence[scope] = nil }
            if layouts[scope]?.latestLiveTurn != nil { layouts[scope]?.latestLiveTurn = nil }
            for slot in slots[scope]?.values ?? [:].values { slot.retireConnection(restoresChecklist: restoresChecklist) }
        } else if var known = owners[scope] {
            for (id, var owner) in known where owner.history {
                slots[scope]?[owner.turn]?.refreshInteraction(for: id, current: nil)
                owner.position = nil
                known[id] = owner
            }
            owners[scope] = known
        }
    }

    func receive(
        _ changes: [TurnProgressUpdate], for scope: ScopedSessionID,
        interactions: [SessionContextSubagent], lookup: (SessionID) -> SessionContextSubagent?
    ) {
        for change in changes {
            guard let turn = CodexSubagentItemProjection.validID(change.turnID) else { continue }
            if !change.isHistory, let sequence = change.sequence {
                latestSequence[scope] = max(latestSequence[scope] ?? .min, sequence)
            }
            if change.ended {
                if layouts[scope]?.latestLiveTurn == turn { layouts[scope]?.latestLiveTurn = nil }
                continue
            }
            let slot = slots[scope]?[turn] ?? TurnProgressSlot(directory: directory(for: scope))
            let wasEmpty = slot.content.isEmpty
            // Native Harness interactions are scoped to the root channel. No child RPC owners.
            for member in change.members where !change.harnessReplacement && member.parentThreadID == scope.sessionID && member.id != scope.sessionID {
                var candidate = Owner(turn: turn, history: change.isHistory, position: member.historyPosition, sequence: change.sequence)
                let previous = owners[scope]?[member.id]
                let provenSupersession = !candidate.history || (previous?.position != nil)
                if let previous {
                    guard previous.accepts(candidate) else {
                        if previous.turn != turn && (!candidate.history || candidate.position != nil) {
                            owners[scope]?[member.id]?.earlierTurns.insert(turn)
                        }
                        continue
                    }
                    if provenSupersession || previous.turn == turn {
                        candidate.earlierTurns = previous.earlierTurns
                    }
                }
                if let previous, previous.turn != turn {
                    if provenSupersession {
                        candidate.earlierTurns.insert(previous.turn)
                    }
                    slots[scope]?[previous.turn]?.refreshInteraction(for: member.id, current: nil)
                }
                owners[scope, default: [:]][member.id] = candidate
            }
            slot.apply(change, parent: scope.sessionID) { id in
                self.owners[scope]?[id]?.turn == turn ? lookup(id) : nil
            }
            if slots[scope]?[turn] == nil { slots[scope, default: [:]][turn] = slot }
            if wasEmpty != slot.content.isEmpty {
                if slot.content.isEmpty {
                    layouts[scope]?.turns.remove(turn)
                    if layouts[scope]?.latestLiveTurn == turn { layouts[scope]?.latestLiveTurn = nil }
                } else {
                    var layout = layouts[scope] ?? .init()
                    layout.turns.insert(turn)
                    if !change.isHistory, !change.detached, change.sequence.map({ $0 >= (latestSequence[scope] ?? .min) }) ?? true {
                        layout.latestLiveTurn = turn
                    }
                    layouts[scope] = layout
                }
            }
        }
        guard let memberTurns = owners[scope] else { return }
        for row in interactions {
            guard row.parentThreadID == scope.sessionID, let turn = memberTurns[row.id]?.turn,
                  let slot = slots[scope]?[turn], let current = lookup(row.id),
                  current.parentThreadID == scope.sessionID else { continue }
            // A confirmed child thread can update its own status without
            // carrying a parent turn. Never create a new turn from that event.
            if changes.isEmpty, !row.isHistory, row.status != nil, row.swarm == nil,
               current.swarm == nil, !row.startsExecution {
                slot.apply(.init(turnID: turn, members: [row]), parent: scope.sessionID) { _ in current }
            } else if row.liveApprovals != nil || row.liveInputCount != nil
                        || row.pendingApproval != nil || row.clearsPendingApproval {
                slot.refreshInteraction(for: row.id, current: current)
            }
        }
    }
}
