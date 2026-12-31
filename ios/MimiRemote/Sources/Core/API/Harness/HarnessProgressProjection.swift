import Foundation

// These are ephemeral, parent-scoped facts. They never grant permission to open
// a child or carry its messages, tool arguments, approvals or raw diagnostics.
struct HarnessProgressFact: Hashable {
    struct Task: Hashable {
        var id: String
        var revision: Int
        var title: String
        var status: String
        var owner: String?
        var dependencies: [String]
    }

    struct Child: Hashable {
        let id: String
        let created: Int
        let label: String?
        let local: Bool
        var mode: String? = nil
        var journalSequence: Int? = nil

        func matches(_ other: Child) -> Bool {
            id == other.id && created == other.created && mode == other.mode && local == other.local
        }
    }

    enum Payload: Hashable {
        case checklist(TurnPlanSnapshot)
        case teamChange(Task)
        case teamSnapshot([Task], frozen: Bool)
        case teamLocation(Task)
        case catalog(Child)
        case catalogSnapshot([Child])
        case catalogUnavailable
        case settlement(SessionID, String)
    }

    let seq: Int
    let turn: TurnID?
    let payload: Payload
    var snapshot = false
    var teamUnchangedAfter: Int?

    private static func id(_ raw: HarnessJSONValue?) -> String? {
        guard let id = raw?.stringValue, id == CodexSubagentItemProjection.validID(id) else { return nil }
        return id
    }

    static func number(_ raw: HarnessJSONValue?) -> Int? {
        guard case let .number(value) = raw, value >= 0, value <= 9_007_199_254_740_991 else { return nil }
        return Int(exactly: value)
    }

    private static func checklist(_ raw: HarnessJSONValue?) -> TurnPlanSnapshot? {
        guard let entries = raw?.arrayValue else { return nil }
        var steps: [TurnPlanSnapshot.Step] = []
        var titles = Set<String>()
        for entry in entries {
            guard let title = entry["content"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, titles.insert(title).inserted,
                  let status = entry["status"]?.stringValue,
                  ["pending", "in_progress", "completed"].contains(status) else { return nil }
            steps.append(.init(title: title, status: status == "in_progress" ? "inProgress" : status))
        }
        return TurnPlanSnapshot(steps: steps)
    }

    private static func task(_ raw: HarnessJSONValue) -> Task? {
        guard let key = id(raw["id"]), let revision = number(raw["revision"]), revision > 0,
              let title = raw["subject"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
              let status = raw["status"]?.stringValue, ["pending", "in_progress", "completed", "deleted"].contains(status),
              let blocked = raw["blockedBy"]?.arrayValue else { return nil }
        let ids = blocked.compactMap { id($0) }
        guard ids.count == blocked.count, Set(ids).count == ids.count, !ids.contains(key) else { return nil }
        return Task(id: key, revision: revision, title: title, status: status, owner: id(raw["ownerId"]), dependencies: ids)
    }

    private static func child(_ raw: HarnessJSONValue, snapshot: Bool) -> Child? {
        guard let key = id(raw[snapshot ? "id" : "childId"]),
              let created = number(raw[snapshot ? "createdAt" : "childCreatedAt"]) else { return nil }
        let mode = raw["mode"]?.stringValue
        let version = number(raw["version"])
        let name = CodexSubagentItemProjection.preview(raw["name"]?.stringValue)
        let label = CodexSubagentItemProjection.preview(raw["label"]?.stringValue)
        if snapshot {
            guard let mode, ["one-shot", "continuable", "external", "unknown"].contains(mode),
                  mode != "continuable" || label != nil else { return nil }
        }
        let known = snapshot || version == 0 || version == 1 || (version == 3 && mode == "continuable" && name != nil)
        let local = known && (mode == "one-shot" || (mode == "continuable" && label != nil))
        return Child(id: key, created: created, label: local ? name ?? label : nil, local: local, mode: local ? mode : nil)
    }

    static func event(_ event: HarnessDurableEvent, parent: String, turn: TurnID?) -> Self? {
        guard let seq = event.seq, seq >= 0, let data = event.data else { return nil }
        let payload: Payload
        switch event.type {
        case "todo/write":
            guard turn != nil, let plan = checklist(data["todos"]) else { return nil }
            payload = .checklist(plan)
        case "team/task":
            guard number(data["version"]) == 2, id(data["teamId"]) == parent,
                  let value = data["task"], let row = task(value) else { return nil }
            payload = .teamChange(row)
        case "subagent/catalog":
            guard let row = child(data, snapshot: false), row.id != parent else { return nil }
            payload = .catalog(row)
        case "user/message":
            guard let source = data["source"], source["kind"]?.stringValue == "subagent-settled",
                  let sender = id(source["senderSessionId"]), sender != parent else { return nil }
            let status: String
            switch source["stopReason"]?.stringValue {
            case "completed": status = "completed"
            case "aborted": status = "cancelled"
            case "error", "refusal", "max-tokens": status = "failed"
            default: status = "unknown"
            }
            payload = .settlement(sender, status)
        default: return nil
        }
        return Self(seq: seq, turn: turn, payload: payload)
    }

    static func baseline(
        _ snapshot: HarnessSnapshot, turn: TurnID?, ordered: [HarnessDurableEvent] = []
    ) -> [Self] {
        guard let projections = snapshot.projections, let values = projections["values"],
              let seq = number(projections["asOfSeq"]), seq == snapshot.cursor else { return [] }
        var result: [Self] = []
        if let turn, let plan = checklist(values["todos"]) {
            result.append(.init(seq: seq, turn: turn, payload: .checklist(plan), snapshot: true))
        }
        if let raw = values["subagentCatalog"] {
            let entries = raw.arrayValue ?? []
            var children = entries.compactMap { child($0, snapshot: true) }
            let sequenced = projections["kind"] == nil || projections["kind"]?.stringValue == "sequenced"
            let valid = sequenced && raw.arrayValue != nil && children.count == entries.count
                && Set(children.map(\.id)).count == entries.count
            if valid, !children.isEmpty, values["agentTeam"]?["tasks"]?.arrayValue?.isEmpty == false {
                // Follow can see an older catalog event than the requested
                // message page. Carry only its sequence on a matching child.
                var indices = Dictionary(uniqueKeysWithValues: children.indices.map { (children[$0].id, $0) })
                for record in ordered.reversed() where record.type == "subagent/catalog" {
                    guard let position = record.seq, position >= 0, position <= seq,
                          let data = record.data, let key = id(data["childId"]),
                          let index = indices.removeValue(forKey: key),
                          let observed = child(data, snapshot: false),
                          observed.local, children[index].matches(observed) else { continue }
                    children[index].journalSequence = position
                    if indices.isEmpty { break }
                }
            }
            let payload: Payload = valid ? .catalogSnapshot(children) : .catalogUnavailable
            result.append(.init(seq: seq, turn: nil, payload: payload, snapshot: true))
        }
        if let team = values["agentTeam"], team != .null {
            let rows = team["tasks"]?.arrayValue
            let tasks = rows?.compactMap(task) ?? []
            let failed = rows?.count != tasks.count || (team["failure"] != nil && team["failure"] != .null)
            // agentTeam spans multiple turns. The opening's active turn scopes
            // todos only, and cannot move a previous team's work into it.
            result.append(.init(seq: seq, turn: nil, payload: .teamSnapshot(tasks, frozen: failed), snapshot: true))
        }
        return result
    }
}

extension HarnessDurableEvent {
    var isMemberMessage: Bool {
        guard type == "user/message", let source = data?["source"] else { return false }
        return ["subagent-settled", "agent-message"].contains(source["kind"]?.stringValue ?? "")
            || source["senderSessionId"] != nil
    }

    // Scope only events witnessed between turn/start and its matching end.
    // A page starting mid-turn is not evidence of the previous turn number.
    func anchored(in turn: Int?) -> Self {
        guard let turn, data?["turn"] == nil, var object = data?.objectValue,
              ["user/message", "assistant/message", "tool/call", "tool/result",
               "todo/write", "team/task", "subagent/catalog"].contains(type ?? "") else { return self }
        object["turn"] = .number(Double(turn))
        return Self(type: type, seq: seq, time: time, data: .object(object))
    }
}

/// Read a contiguous journal suffix backwards from the authoritative cursor.
/// A page can separate a deletion from its turn/start. Keep just the newest
/// mutation, never a history of rows or the contents of unrelated events.
struct HarnessTeamHistory: Equatable {
    private let cursor: Int
    private var expected: Int
    private var change: HarnessProgressFact.Task?
    private var located: HarnessProgressFact?
    private(set) var unchangedAfter: Int?
    private var boundary: Int?
    private var conflict = false

    init?(baseline: [HarnessProgressFact]) {
        guard let fact = baseline.last, case .teamSnapshot(let tasks, false) = fact.payload,
              !tasks.isEmpty else { return nil }
        cursor = fact.seq
        expected = cursor
    }

    private mutating func observe(_ turn: Int?) {
        if turn == nil || (boundary != nil && boundary != turn) { conflict = true }
        boundary = turn
    }

    mutating func prepend(_ records: [HarnessDurableEvent], parent: String) -> HarnessProgressFact? {
        // A history read may be cancelled between decoding and Store delivery.
        // Replaying the immutable page must neither lose nor advance its proof.
        if let located { return records.last?.seq == expected ? located : nil }
        guard let newest = records.last?.seq, newest == expected else { return nil }
        for record in records.reversed() {
            guard expected >= 0, record.seq == expected else {
                expected = -1
                return nil
            }
            expected -= 1
            if change == nil, record.type != "team/task" { unchangedAfter = expected }
            switch record.type {
            case HarnessWireEventType.turnEnd:
                guard change == nil else {
                    expected = -1
                    return nil
                }
                boundary = nil
                conflict = false
                observe(HarnessProgressFact.number(record.data?["turn"]))
            case HarnessWireEventType.stepStart, HarnessWireEventType.stepEnd:
                observe(HarnessProgressFact.number(record.data?["turn"]))
            case "team/task" where change == nil:
                guard let fact = HarnessProgressFact.event(record, parent: parent, turn: nil),
                      case .teamChange(let task) = fact.payload else {
                    expected = -1
                    return nil
                }
                change = task
                if record.data?["turn"] != nil { observe(HarnessProgressFact.number(record.data?["turn"])) }
            case HarnessWireEventType.turnStart:
                guard let change else {
                    boundary = nil
                    conflict = false
                    continue
                }
                expected = -1
                observe(HarnessProgressFact.number(record.data?["turn"]))
                guard !conflict, let boundary else { return nil }
                expected = newest
                located = .init(seq: cursor, turn: "h-turn-\(boundary)", payload: .teamLocation(change), snapshot: true)
                return located
            default: break
            }
        }
        return nil
    }
}

struct HarnessProgressScan {
    private(set) var active: Int?
    private(set) var latest: TurnID?
    private var high: Int?
    private var liveChecklistTurn: Int?
    private var liveTeamTurn: Int?
    private var conflictingStep = false
    private var memberMessages: [String: (turn: Int, step: Int?)] = [:]
    private(set) var deliveredMemberMessage = false

    // Sending to an idle continuable worker starts another run without a
    // catalog change. Delivery warrants a directory check, never a status.
    // Retain only tool call IDs for the current step, not recipients or text.
    private mutating func observeMemberDelivery(_ record: HarnessDurableEvent) -> Bool {
        switch record.type {
        case HarnessWireEventType.turnStart, HarnessWireEventType.turnEnd,
             HarnessWireEventType.stepStart, HarnessWireEventType.stepEnd:
            if !memberMessages.isEmpty { memberMessages.removeAll() }
        case HarnessWireEventType.toolCall:
            guard let id = record.data?["callId"]?.stringValue, !id.isEmpty else { break }
            if record.data?["name"]?.stringValue == "send_message",
               let turn = HarnessProgressFact.number(record.data?["turn"]) {
                memberMessages[id] = (turn, HarnessProgressFact.number(record.data?["step"]))
            } else if !memberMessages.isEmpty {
                memberMessages[id] = nil
            }
        case HarnessWireEventType.toolResult:
            guard !memberMessages.isEmpty, let message = record.data?["message"],
                  let id = message["source"]?["callId"]?.stringValue,
                  let call = memberMessages.removeValue(forKey: id) else { break }
            return call.turn == HarnessProgressFact.number(record.data?["turn"])
                && call.step == HarnessProgressFact.number(record.data?["step"])
                && message["source"]?["kind"]?.stringValue == "tool"
                && message["toolCallId"]?.stringValue == id
                && message["isError"]?.boolValue == false
                && HarnessPresentationProjector.toolEntry(from: record)?.status == "completed"
        default: break
        }
        return false
    }

    mutating func restoreActive(_ turn: Int?, through cursor: Int? = nil) {
        if let cursor, cursor > (high ?? -1) {
            high = cursor
            memberMessages.removeAll()
            liveChecklistTurn = nil
            liveTeamTurn = nil
        }
        guard let turn, turn >= 0 else { return }
        active = turn
        liveTeamTurn = turn
        conflictingStep = false
        liveChecklistTurn = turn
        latest = "h-turn-\(turn)"
    }

    // session/page may cut either side of a turn. Only a contiguous segment
    // with consistent native boundaries can supply a missing progress turn.
    // Team mutations also require a witnessed turn/start in this segment.
    // Build the small index before accept() performs forward-only projection.
    static func progressTurns(in records: [HarnessDurableEvent]) -> [Int: Int] {
        guard records.contains(where: { $0.type == "todo/write" || $0.type == "team/task" }) else { return [:] }
        var result: [Int: Int] = [:]
        var pending: [Int] = []
        var anchor: Int?
        var started = false
        var invalid = false
        var previous: Int?
        func flush() {
            if !invalid, let anchor {
                for seq in pending { result[seq] = anchor }
            }
            pending.removeAll(keepingCapacity: true)
            started = false
            anchor = nil
            invalid = false
        }
        for record in records {
            guard let seq = record.seq, seq >= 0 else {
                flush()
                previous = nil
                continue
            }
            if let previous, seq <= previous { return [:] }
            if record.type == HarnessWireEventType.turnStart || previous.map({ seq - $0 > 1 }) == true {
                flush()
            }
            previous = seq
            switch record.type {
            case HarnessWireEventType.turnStart, HarnessWireEventType.turnEnd,
                 HarnessWireEventType.stepStart, HarnessWireEventType.stepEnd:
                if record.type == HarnessWireEventType.turnStart { started = true }
                let turn = HarnessProgressFact.number(record.data?["turn"])
                if turn == nil || (anchor != nil && anchor != turn) { invalid = true }
                anchor = turn
                if record.type == HarnessWireEventType.turnEnd { flush() }
            case "todo/write", "team/task":
                if record.type == "team/task", !started { continue }
                if record.data?["turn"] == nil { pending.append(seq) }
            default: break
            }
        }
        flush()
        return result
    }

    mutating func accept(_ record: HarnessDurableEvent, progressTurns: [Int: Int]? = nil) -> HarnessDurableEvent {
        deliveredMemberMessage = false
        guard let seq = record.seq, seq >= 0, high.map({ seq > $0 }) ?? true else { return record }
        if let high, seq - high > 1 {
            liveChecklistTurn = nil
            liveTeamTurn = nil
            conflictingStep = false
            memberMessages.removeAll()
        }
        high = seq
        deliveredMemberMessage = observeMemberDelivery(record)
        if record.type == HarnessWireEventType.turnStart {
            active = HarnessProgressFact.number(record.data?["turn"])
            liveTeamTurn = active
            liveChecklistTurn = active
            conflictingStep = false
            latest = active.map { "h-turn-\($0)" }
        } else if record.type == HarnessWireEventType.stepStart || record.type == HarnessWireEventType.stepEnd {
            // A long turn may reopen inside a step with no active model attempt.
            // This only restores its checklist, never group or member ownership.
            let step = HarnessProgressFact.number(record.data?["turn"])
            if liveTeamTurn != step { liveTeamTurn = nil }
            if step == nil || (liveChecklistTurn != nil && step != liveChecklistTurn) { conflictingStep = true }
            liveChecklistTurn = conflictingStep ? nil : step
            latest = liveChecklistTurn.map { "h-turn-\($0)" }
        }
        if record.type == "todo/write" {
            return record.anchored(in: progressTurns == nil ? liveChecklistTurn : progressTurns?[seq])
        }
        if record.type == "team/task" {
            return record.anchored(in: progressTurns == nil ? liveTeamTurn : progressTurns?[seq])
        }
        let event = record.anchored(in: active)
        if record.type == HarnessWireEventType.turnEnd {
            latest = HarnessPresentationProjector.turnIdentity(from: record) ?? latest
            active = nil
            liveTeamTurn = nil
            liveChecklistTurn = nil
            conflictingStep = false
        }
        return event
    }
}
