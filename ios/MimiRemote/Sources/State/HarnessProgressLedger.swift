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
    }

    private struct Settlement {
        var seq: Int
        var status: String
    }

    private var catalog: [String: Member] = [:]
    private var catalogThrough = -1
    private var settlements: [String: Settlement] = [:]
    private var authorized: [String: Bool] = [:]
    private var lastSequence = -1
    private var settlementFloor: [String: Int] = [:]
    private var stepsThrough: [TurnID: Int] = [:]
    private var tasks: [String: Fact.Task] = [:]
    private var order: [String] = []
    private var deletedTaskIDs = Set<String>()
    private var teamThrough = -1
    private var confirmedTeam: ClosedRange<Int>?
    private var teamTurn: TurnID?
    private var pendingMutation: (seq: Int, turn: TurnID?, task: Fact.Task)?
    private var pendingTasks: [String: Fact.Task] = [:]
    private var recovering = false
    private var attemptedThrough = -1
    private var frozen = false
    private var renderedTurns = Set<TurnID>()
    private(set) var rows: [SessionContextSubagent] = []
    private(set) var team: TurnPlanSnapshot?
    private var rendered = false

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
            catalog[id] = nil
        }
        authorized = new
        rendered = false
    }

    func ingest(_ facts: [Fact], parent: SessionID) -> [TurnProgressUpdate] {
        var plans: [TurnID: TurnPlanSnapshot] = [:]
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
                    // An older page may prove the original turn, never membership.
                    if var member = catalog[child.id], member.child.created == child.created,
                       member.turn == nil, let turn = fact.turn, member.child.local && child.local {
                        member.turn = turn
                        member.seq = fact.seq
                        catalog[child.id] = member
                        rendered = false
                    }
                    continue
                }
                guard fact.seq > (catalog[child.id]?.seq ?? -1) else { continue }
                catalog[child.id] = Member(child: child, seq: fact.seq, turn: fact.turn)
                if let settlement = settlements[child.id], settlement.seq <= fact.seq { settlements[child.id] = nil }
                rendered = false
            case .catalogSnapshot(let children):
                guard fact.seq >= catalogThrough else { continue }
                catalogThrough = fact.seq
                var next = catalog.filter { $0.value.seq > fact.seq }
                for child in children where child.id != parent && next[child.id] == nil {
                    if var previous = catalog[child.id], previous.child.created == child.created {
                        previous.child = child
                        next[child.id] = previous
                    } else {
                        if catalog[child.id] != nil { settlements[child.id] = nil }
                        next[child.id] = Member(child: child, seq: -1, turn: nil)
                    }
                }
                catalog = next
                rendered = false
            case .settlement(let id, let status):
                guard fact.seq > (settlementFloor[id] ?? -1),
                      fact.seq > (settlements[id]?.seq ?? -1), fact.seq > (catalog[id]?.seq ?? -1) else { continue }
                settlements[id] = Settlement(seq: fact.seq, status: status)
                rendered = false
            }
        }

        var changes = plans.map { TurnProgressUpdate(turnID: $0.key, plan: $0.value, isHistory: true) }
        guard !rendered else { return changes }
        rendered = true
        var byTurn: [TurnID: [SessionContextSubagent]] = [:]
        var labels: [String: String] = [:]
        rows = []
        for id in catalog.keys.sorted() {
            guard let member = catalog[id], member.child.local, let running = authorized[id] else { continue }
            let status = running ? "running" : settlements[id]?.status ?? "unknown"
            var row = SessionContextSubagent(id: id, parentThreadID: parent, nickname: member.child.label,
                                            status: status, canAcceptDirectInput: false)
            row.harnessMember = true
            row.isHistory = true
            rows.append(row)
            labels[id] = row.displayName
            if let turn = member.turn { byTurn[turn, default: []].append(row) }
        }
        let teamSteps = order.compactMap { id -> TurnPlanSnapshot.Step? in
            guard let task = tasks[id], task.status != "deleted" else { return nil }
            let owner = task.owner.flatMap { labels[$0] != nil ? $0 : nil }
            return .init(title: task.title, status: task.status == "in_progress" ? "inProgress" : task.status,
                         taskID: id, memberID: owner, ownerLabel: owner.flatMap { labels[$0] },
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
        return changes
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
