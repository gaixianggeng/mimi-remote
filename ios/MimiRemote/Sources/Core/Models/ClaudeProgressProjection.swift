import Foundation

struct ClaudeMemberExecution: Equatable, Hashable {
    var taskID: String?
    var runID: String?
    var parentTaskID: String?
    var background: Bool?
    var workerRestart: Bool
}

enum ClaudeProgressProjection {
    typealias Object = [String: CodexAppServerJSONValue]

    static func hasMember(in item: Object) -> Bool {
        item["agentsStates"]?.objectValue?.values.contains { $0["claudeMember"]?.objectValue != nil } == true
    }

    static func memberID(_ raw: String?) -> String? {
        guard let raw = CodexSubagentItemProjection.validID(raw), raw.hasPrefix("subagent-"),
              !raw.dropFirst("subagent-".count).isEmpty else { return nil }
        return raw
    }

    static func member(_ raw: Object, parent: String) -> SessionContextSubagent? {
        guard let id = memberID(raw["id"]?.stringValue), id != parent else { return nil }
        var row = SessionContextSubagent(
            id: id, parentThreadID: parent,
            nickname: CodexSubagentItemProjection.preview(raw["nickname"]?.stringValue),
            role: CodexSubagentItemProjection.preview(raw["role"]?.stringValue),
            status: raw["status"]?.stringValue ?? "unknown",
            statusMessage: CodexSubagentItemProjection.preview(raw["message"]?.stringValue),
            canAcceptDirectInput: false,
            assignment: CodexSubagentItemProjection.preview(raw["assignment"]?.stringValue)
        )
        row.claude = ClaudeMemberExecution(
            taskID: CodexSubagentItemProjection.validID(raw["taskId"]?.stringValue),
            runID: CodexSubagentItemProjection.validID(raw["runId"]?.stringValue),
            parentTaskID: CodexSubagentItemProjection.validID(raw["parentTaskId"]?.stringValue),
            background: raw["background"]?.boolValue,
            workerRestart: raw["reason"]?.stringValue == "worker_restart"
        )
        return row
    }

    static func members(_ raw: Object, parent: String, history: Bool) -> [SessionContextSubagent] {
        var seen = Set<String>()
        return (raw["members"]?.arrayValue ?? []).compactMap { value in
            guard let record = value.objectValue, var row = member(record, parent: parent),
                  seen.insert(row.id).inserted else { return nil }
            row.isHistory = history
            return row
        }
    }

    static func plan(_ raw: Object) -> TurnPlanSnapshot? {
        guard let checklist = raw["checklist"]?.objectValue,
              var result = TurnPlanSnapshot.parse(checklist["plan"], explanation: nil) else { return nil }
        result.isCompleteList = checklist["isCompleteList"]?.boolValue == true
        return result
    }

    static func event(_ params: Object, metadata: AgentEventMetadata) -> AgentEvent? {
        guard let parent = CodexSubagentItemProjection.validID(metadata.sessionID),
              parent == params["threadId"]?.stringValue, metadata.turnID == nil,
              let turn = CodexSubagentItemProjection.validID(params["sourceTurnId"]?.stringValue),
              let progress = params["progress"]?.objectValue else { return nil }
        let rows = members(progress, parent: parent, history: false)
        let checklist = plan(progress)
        guard !rows.isEmpty || checklist != nil else { return nil }
        var context = SessionContextSnapshot(
            sessionID: parent, threadID: parent, environment: .init(runtimeProvider: "claude"),
            subagents: rows, updatedAt: metadata.createdAt
        )
        context.progressChanges = [.init(
            turnID: turn, plan: checklist, members: rows, revision: metadata.revision,
            sequence: metadata.seq, timestamp: metadata.createdAt, detached: true
        )]
        return .sessionContext(context, metadata)
    }
}
