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

        func matches(_ other: Child) -> Bool {
            id == other.id && created == other.created && mode == other.mode && local == other.local
        }
    }

    enum Payload: Hashable {
        case checklist(TurnPlanSnapshot)
        case teamChange(Task)
        case teamSnapshot([Task], frozen: Bool)
        case catalog(Child)
        case catalogSnapshot([Child])
        case catalogUnavailable
        case settlement(SessionID, String)
    }

    let seq: Int
    let turn: TurnID?
    let payload: Payload
    var snapshot = false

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

    static func baseline(_ snapshot: HarnessSnapshot, turn: TurnID?) -> [Self] {
        guard let projections = snapshot.projections, let values = projections["values"],
              let seq = number(projections["asOfSeq"]), seq == snapshot.cursor else { return [] }
        var result: [Self] = []
        if let turn, let plan = checklist(values["todos"]) {
            result.append(.init(seq: seq, turn: turn, payload: .checklist(plan), snapshot: true))
        }
        if let raw = values["subagentCatalog"] {
            let entries = raw.arrayValue ?? []
            let children = entries.compactMap { child($0, snapshot: true) }
            let sequenced = projections["kind"] == nil || projections["kind"]?.stringValue == "sequenced"
            let valid = sequenced && raw.arrayValue != nil && children.count == entries.count
                && Set(children.map(\.id)).count == entries.count
            let payload: Payload = valid ? .catalogSnapshot(children) : .catalogUnavailable
            result.append(.init(seq: seq, turn: nil, payload: payload, snapshot: true))
        }
        if let team = values["agentTeam"], let rows = team["tasks"]?.arrayValue {
            let tasks = rows.compactMap(task)
            if tasks.count == rows.count {
                let frozen = team["failure"] != nil && team["failure"] != .null
                result.append(.init(seq: seq, turn: turn, payload: .teamSnapshot(tasks, frozen: frozen), snapshot: true))
            }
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

struct HarnessProgressScan {
    private(set) var active: Int?
    private(set) var latest: TurnID?
    private var high: Int?

    mutating func restoreActive(_ turn: Int?) {
        guard let turn, turn >= 0 else { return }
        active = turn
        latest = "h-turn-\(turn)"
    }

    mutating func accept(_ record: HarnessDurableEvent) -> HarnessDurableEvent {
        guard let seq = record.seq, high.map({ seq > $0 }) ?? true else { return record }
        high = seq
        if record.type == HarnessWireEventType.turnStart {
            active = HarnessProgressFact.number(record.data?["turn"])
            latest = active.map { "h-turn-\($0)" }
        }
        let event = record.anchored(in: active)
        if record.type == HarnessWireEventType.turnEnd {
            latest = HarnessPresentationProjector.turnIdentity(from: record) ?? latest
            active = nil
        }
        return event
    }
}
