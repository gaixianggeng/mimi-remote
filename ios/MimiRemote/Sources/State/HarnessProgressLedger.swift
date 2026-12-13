import Foundation

/// Only compare journal sequence numbers within one root. Directory rows are
/// authorization and current activity observations, not journal revisions.
@MainActor
final class HarnessProgressLedger {
    typealias Fact = HarnessProgressFact

    private struct Member {
        var child: Fact.Child
        var seq: Int
        var turn: TurnID?
        var origin: Int?
    }

    private struct Settlement {
        var seq: Int
        var status: String
    }

    // The task protocol identifies an owner by session ID alone. Remember
    // the generation observed at assignment, without retaining its label.
    private enum Assignment {
        case awaitingCatalog(firstSeen: Int)
        case bound(created: Int, mode: String?, requiresEvidenceBefore: Int?)

        init?(_ child: Fact.Child?, before: Int? = nil) {
            guard let child, child.local else { return nil }
            self = .bound(created: child.created, mode: child.mode, requiresEvidenceBefore: before)
        }

        func matches(_ member: Member) -> Bool {
            guard case let .bound(created, mode, before) = self,
                  member.child.local, member.child.created == created, member.child.mode == mode else { return false }
            guard let before else { return true }
            return member.origin.map { $0 < before } ?? false
        }
    }

    private var catalog: [String: Member] = [:]
    private var catalogThrough = -1
    private var unavailableThrough: Int?
    private var settlements: [String: Settlement] = [:]
    private var authorized: [String: Bool] = [:]
    private var lastSequence = -1
    private var settlementFloor: [String: Int] = [:]
    private var removedMembers = Set<SessionID>()
    private var stepsThrough: [TurnID: Int] = [:]
    private var tasks: [String: Fact.Task] = [:]
    private var assignments: [String: Assignment] = [:]
    private var order: [String] = []
    private var deletedTaskIDs = Set<String>()
    private var teamThrough = -1
    private var confirmedTeam: ClosedRange<Int>?
    private var teamTurn: TurnID?
    private var pendingMutation: (seq: Int, turn: TurnID?, task: Fact.Task)?
    private var pendingTasks: [String: Fact.Task] = [:]
    private var pendingAssignments: [String: Assignment] = [:]
    private var recovering = false
    private var attemptedThrough = -1
    private var frozen = false
    private var renderedTurns = Set<TurnID>()
    private(set) var rows: [SessionContextSubagent] = []
    private(set) var team: TurnPlanSnapshot?
    private var rendered = false

    func matches(_ address: HarnessMemberAddress) -> Bool {
        guard let member = catalog[address.child], member.child.local, isVisible(member) else { return false }
        return member.child.created == address.created && member.child.mode == address.mode
    }

    // Share a single recovery per parent. A request already in flight can
    // predate the gap, or another task can change while the first page loads.
    enum RecoveryResult { case joined, loaded, failed }

    func recoverTeam(using refresh: @escaping @MainActor () async -> RecoveryResult) {
        guard frozen, !recovering, teamThrough > attemptedThrough else { return }
        recovering = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.recovering = false }
            for _ in 0..<2 {
                guard self.frozen else { break }
                self.attemptedThrough = self.teamThrough
                let result = await refresh()
                guard result != .failed,
                      result == .joined || self.teamThrough > self.attemptedThrough else { break }
            }
        }
    }

    func updateDirectory(_ new: [String: Bool]) {
        guard new != authorized else { return }
        for (id, running) in new where running && authorized[id] != true {
            // A continuable child can run again without a new catalog record.
            settlementFloor[id] = lastSequence
            settlements[id] = nil
        }
        for id in authorized.keys where new[id] == nil {
            settlementFloor[id] = lastSequence
            settlements[id] = nil
            removedMembers.insert(id)
            catalog[id] = nil
        }
        authorized = new
        rendered = false
    }

    private func isVisible(_ member: Member) -> Bool {
        unavailableThrough.map { member.seq > $0 } ?? true
    }

    private func assignment(for task: Fact.Task, replacing previous: Fact.Task?, at fact: Fact) -> Assignment? {
        guard task.status != "deleted", let owner = task.owner else { return nil }
        let pending = pendingTasks[task.id]
        if (pending ?? previous)?.owner == owner {
            let prior = pending == nil ? assignments[task.id] : pendingAssignments[task.id]
            guard case .awaitingCatalog(let firstSeen) = prior,
                  case .teamSnapshot = fact.payload else { return prior }
            // The first partial page can start after the catalog event. Pin
            // the generation at the same snapshot as the team. A matching
            // journal entry before the first assignment is still required.
            guard catalogThrough == fact.seq, unavailableThrough == nil,
                  let member = catalog[owner], member.seq <= fact.seq else { return nil }
            return Assignment(member.child, before: firstSeen)
        }
        if catalogThrough < 0, catalog[owner] == nil, !removedMembers.contains(owner),
           case .teamChange = fact.payload {
            return .awaitingCatalog(firstSeen: fact.seq)
        }
        guard let member = catalog[owner], isVisible(member) else { return nil }
        return Assignment(member.child)
    }

    func ingest(_ facts: [Fact], parent: SessionID) -> (changes: [TurnProgressUpdate], revoked: Set<SessionID>) {
        var plans: [TurnID: TurnPlanSnapshot] = [:]
        var revoked = Set<SessionID>()
        func retire(_ old: Member, at sequence: Int) {
            let id = old.child.id
            if old.child.local && authorized[id] != nil { revoked.insert(id) }
            settlements[id] = nil
            settlementFloor[id] = max(settlementFloor[id] ?? -1, sequence)
        }
        func readmit(_ id: SessionID, at sequence: Int) {
            guard removedMembers.remove(id) != nil else { return }
            settlementFloor[id] = max(settlementFloor[id] ?? -1, sequence)
        }
        for fact in facts {
            lastSequence = max(lastSequence, fact.seq)
            switch fact.payload {
            case .checklist(let plan):
                guard let turn = fact.turn, fact.seq > (stepsThrough[turn] ?? -1) else { continue }
                stepsThrough[turn] = fact.seq
                plans[turn] = plan
            case .teamLocation(let task):
                // A surviving row can predate the deletion of its siblings.
                // Locate only the same confirmed board, never update its rows.
                guard !frozen, let confirmedTeam, confirmedTeam.upperBound == teamThrough,
                      confirmedTeam.contains(fact.seq), confirms(task, in: tasks),
                      let turn = fact.turn else { continue }
                if task.status == "deleted" { deletedTaskIDs.insert(task.id) }
                guard turn != teamTurn else { continue }
                teamTurn = turn
                rendered = false
            case .teamChange(let task):
                guard fact.seq > teamThrough else { continue }
                teamThrough = fact.seq
                pendingMutation = (fact.seq, fact.turn, task)
                pendingAssignments[task.id] = assignment(for: task, replacing: tasks[task.id], at: fact)
                pendingTasks[task.id] = task
                guard !frozen else { continue }
                rendered = false
                let prior = tasks[task.id]
                guard !deletedTaskIDs.contains(task.id), task.revision == (prior?.revision ?? 0) + 1,
                      task.status != "deleted" || prior != nil else { frozen = true; continue }
                tasks[task.id] = task
                // An independent insertion or a status-only update cannot
                // invalidate the graph. Check edges only when they change.
                let graphChanged = task.status == "deleted" || task.dependencies != (prior?.dependencies ?? [])
                guard !graphChanged || validGraph(tasks) else {
                    tasks[task.id] = prior
                    frozen = true
                    continue
                }
                assignments[task.id] = pendingAssignments.removeValue(forKey: task.id)
                if prior == nil { order.append(task.id) }
                if task.status == "deleted" { deletedTaskIDs.insert(task.id) }
                teamTurn = fact.turn
                pendingMutation = nil
                pendingTasks.removeValue(forKey: task.id)
            case .teamSnapshot(let list, let failed):
                guard fact.seq >= teamThrough else { continue }
                let previousSequence = teamThrough
                var next: [String: Fact.Task] = [:]
                for task in list where task.status != "deleted" { next[task.id] = task }
                teamThrough = fact.seq
                guard !failed, next.count == list.count, validGraph(next),
                      respectsRevisions(next, at: fact.seq) else {
                    if !frozen { rendered = false }
                    frozen = true
                    continue
                }
                var earliest = fact.seq
                if let pendingMutation {
                    // A later snapshot may include a different task's change in
                    // an unseen turn. Only a fully accounted list can move.
                    let expected = tasks.merging(pendingTasks) { _, change in change }
                    teamTurn = next == expected.filter({ $0.value.status != "deleted" }) ? pendingMutation.turn : nil
                    for task in pendingTasks.values where task.status == "deleted" { deletedTaskIDs.insert(task.id) }
                } else if next != tasks.filter({ $0.value.status != "deleted" }) {
                    teamTurn = nil
                } else if !frozen, let confirmedTeam, confirmedTeam.upperBound == previousSequence,
                          (fact.teamUnchangedAfter ?? fact.seq) <= previousSequence {
                    // A reconnect can advance past an in-flight history page.
                    // An equal list alone cannot rule out intervening deletions.
                    earliest = confirmedTeam.lowerBound
                }
                var nextAssignments: [String: Assignment] = [:]
                for task in list {
                    nextAssignments[task.id] = assignment(for: task, replacing: tasks[task.id], at: fact)
                }
                assignments = nextAssignments
                pendingAssignments.removeAll()
                pendingMutation = nil
                pendingTasks.removeAll()
                frozen = false
                confirmedTeam = earliest...fact.seq
                tasks = next
                order = list.map(\.id)
                rendered = false
            case .catalog(let child):
                guard child.id != parent else { continue }
                if fact.seq <= catalogThrough {
                    // Historical evidence may locate a generation, never authorize it.
                    if var member = catalog[child.id], member.child.matches(child),
                       member.child.local && child.local {
                        let earlier = fact.seq < (member.origin ?? Int.max)
                        guard earlier || (member.turn == nil && fact.turn != nil) else { continue }
                        if earlier { member.origin = fact.seq }
                        if member.turn == nil, let turn = fact.turn {
                            member.turn = turn
                            member.seq = fact.seq
                        }
                        catalog[child.id] = member
                        rendered = false
                    }
                    continue
                }
                guard fact.seq > (catalog[child.id]?.seq ?? -1) else { continue }
                var origin = fact.seq
                if let previous = catalog[child.id] {
                    if previous.child.matches(child) {
                        origin = previous.origin ?? fact.seq
                    } else {
                        retire(previous, at: fact.seq)
                    }
                }
                readmit(child.id, at: fact.seq)
                catalog[child.id] = Member(child: child, seq: fact.seq, turn: fact.turn, origin: origin)
                if let settlement = settlements[child.id], settlement.seq <= fact.seq { settlements[child.id] = nil }
                rendered = false
            case .catalogUnavailable:
                // A malformed baseline cannot authorize a reader or prove a deletion.
                guard fact.seq >= catalogThrough else { continue }
                catalogThrough = fact.seq
                unavailableThrough = fact.seq
                rendered = false
            case .catalogSnapshot(let children):
                guard fact.seq >= catalogThrough else { continue }
                catalogThrough = fact.seq
                unavailableThrough = nil
                var next = catalog.filter { $0.value.seq > fact.seq }
                for child in children where child.id != parent && next[child.id] == nil {
                    if var previous = catalog[child.id], previous.child.matches(child) {
                        previous.child = child
                        if let origin = child.journalSequence {
                            previous.origin = min(previous.origin ?? origin, origin)
                        }
                        next[child.id] = previous
                    } else {
                        readmit(child.id, at: fact.seq)
                        next[child.id] = Member(child: child, seq: -1, turn: nil, origin: child.journalSequence)
                    }
                }
                for (id, old) in catalog where next[id]?.child.matches(old.child) != true {
                    retire(old, at: fact.seq)
                    if next[id] == nil { removedMembers.insert(id) }
                }
                catalog = next
                rendered = false
            case .settlement(let id, let status):
                // A notification carries only a sender ID. Never cache it across a gap
                // in membership, even if the next child has the same ID.
                guard !removedMembers.contains(id),
                      fact.seq > (settlementFloor[id] ?? -1),
                      fact.seq > (settlements[id]?.seq ?? -1), fact.seq > (catalog[id]?.seq ?? -1) else { continue }
                settlements[id] = Settlement(seq: fact.seq, status: status)
                rendered = false
            }
        }

        var changes = plans.map { TurnProgressUpdate(turnID: $0.key, plan: $0.value, isHistory: true) }
        guard !rendered else { return (changes, revoked) }
        rendered = true
        var byTurn: [TurnID: [SessionContextSubagent]] = [:]
        var labels: [String: String] = [:]
        rows = []
        for id in catalog.keys.sorted() {
            guard let member = catalog[id], isVisible(member), member.child.local,
                  let running = authorized[id] else { continue }
            let status = running ? "running" : settlements[id]?.status ?? "unknown"
            var row = SessionContextSubagent(id: id, parentThreadID: parent, nickname: member.child.label,
                                            status: status, canAcceptDirectInput: false)
            row.harnessMember = true
            if let mode = member.child.mode {
                row.harnessAddress = HarnessMemberAddress(parent: parent, child: id, mode: mode, created: member.child.created)
            }
            row.isHistory = true
            rows.append(row)
            labels[id] = row.displayName
            if let turn = member.turn { byTurn[turn, default: []].append(row) }
        }
        let teamSteps = order.compactMap { id -> TurnPlanSnapshot.Step? in
            guard let task = tasks[id], task.status != "deleted" else { return nil }
            let owner = task.owner.flatMap { owner -> String? in
                guard labels[owner] != nil, let member = catalog[owner],
                      assignments[task.id]?.matches(member) == true else { return nil }
                return owner
            }
            let label = task.owner == parent ? L10n.text("ui.turn_progress_main_agent") : owner.flatMap { labels[$0] }
            return .init(title: task.title, status: task.status == "in_progress" ? "inProgress" : task.status,
                         taskID: id, memberID: owner, ownerLabel: label,
                         dependencies: task.dependencies)
        }
        team = teamSteps.isEmpty && !frozen ? nil : TurnPlanSnapshot(
            steps: teamSteps, explanation: frozen ? L10n.text("ui.turn_progress_team_stale") : nil,
            isCompleteList: !frozen
        )

        var turns = Set(byTurn.keys)
        if team != nil, let teamTurn { turns.insert(teamTurn) }
        for turn in turns.union(renderedTurns) {
            changes.append(TurnProgressUpdate(turnID: turn, members: byTurn[turn] ?? [],
                isHistory: true, harnessReplacement: true, team: turn == teamTurn ? team : nil))
        }
        renderedTurns = turns
        return (changes, revoked)
    }

    private func confirms(_ task: Fact.Task, in next: [String: Fact.Task]) -> Bool {
        task.status == "deleted" ? next[task.id] == nil : next[task.id] == task
    }

    private func respectsRevisions(_ next: [String: Fact.Task], at seq: Int) -> Bool {
        if let pendingMutation, seq == pendingMutation.seq, !confirms(pendingMutation.task, in: next) {
            return false
        }
        for (id, row) in next {
            if deletedTaskIDs.contains(id) { return false }
            let previous = pendingTasks[id] ?? tasks[id]
            guard let previous else { continue }
            if previous.status == "deleted" || row.revision < previous.revision
                || (row.revision == previous.revision && row != previous) { return false }
        }
        return true
    }

    // Validate dependency existence and acyclicity without recursive traversal.
    private func validGraph(_ tasks: [String: Fact.Task]) -> Bool {
        var remaining: [String: Int] = [:]
        var waiting: [String: [String]] = [:]
        var queue: [String] = []
        for task in tasks.values where task.status != "deleted" {
            if task.dependencies.isEmpty { queue.append(task.id) }
            remaining[task.id] = task.dependencies.count
            for id in task.dependencies {
                guard let dependency = tasks[id], dependency.status != "deleted" else { return false }
                waiting[id, default: []].append(task.id)
            }
        }
        while let id = queue.popLast() {
            remaining.removeValue(forKey: id)
            for dependent in waiting[id] ?? [] {
                remaining[dependent, default: 0] -= 1
                if remaining[dependent] == 0 { queue.append(dependent) }
            }
        }
        return remaining.isEmpty
    }
}
