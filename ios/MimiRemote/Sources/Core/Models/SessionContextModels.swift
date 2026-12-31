import Foundation

struct SessionContextSnapshot: Codable, Hashable {
    var sessionID: SessionID?
    var threadID: String?
    var createdAt: Date?
    var parentThreadID: String?
    /// Optional 保留“旧协议未知”与“明确不是子 Agent”的差异，并兼容旧持久化 JSON。
    var isSubagent: Bool?
    var status: SessionContextStatus?
    var environment: SessionContextEnvironment?
    var git: SessionContextGitInfo?
    var goal: ThreadGoal?
    var tasks: [SessionContextTask]
    var sources: [SessionContextSource]
    var subagents: [SessionContextSubagent]
    var updatedAt: Date?
    /// 仅随实时 `thread/tokenUsage/updated` 传递的数值用量，供本轮 token 计数使用；
    /// 不在 CodingKeys 中，不进入持久化。
    var tokenUsage: AppServerTokenUsageSample?
    var progressChanges: [TurnProgressUpdate] = []
    var harnessFacts: [HarnessProgressFact] = []
    var harnessTeam: TurnPlanSnapshot?
    // Transient hint on a live tool result. Never cache or serialize it.
    var refreshHarnessDirectory = false

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case threadID = "thread_id"
        case createdAt = "created_at"
        case parentThreadID = "parent_thread_id"
        case isSubagent = "is_subagent"
        case status
        case environment
        case git
        case goal
        case tasks
        case sources
        case subagents
        case updatedAt = "updated_at"
    }

    init(
        sessionID: SessionID? = nil,
        threadID: String? = nil,
        createdAt: Date? = nil,
        parentThreadID: String? = nil,
        isSubagent: Bool? = nil,
        status: SessionContextStatus? = nil,
        environment: SessionContextEnvironment? = nil,
        git: SessionContextGitInfo? = nil,
        goal: ThreadGoal? = nil,
        tasks: [SessionContextTask] = [],
        sources: [SessionContextSource] = [],
        subagents: [SessionContextSubagent] = [],
        updatedAt: Date? = nil
    ) {
        self.sessionID = sessionID
        self.threadID = threadID
        self.createdAt = createdAt
        self.parentThreadID = parentThreadID
        self.isSubagent = isSubagent
        self.status = status
        self.environment = environment
        self.git = git
        self.goal = goal
        self.tasks = tasks
        self.sources = sources
        self.subagents = subagents
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionID = try container.decodeIfPresent(SessionID.self, forKey: .sessionID)
        self.threadID = try container.decodeIfPresent(String.self, forKey: .threadID)
        self.createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt)
        self.parentThreadID = try container.decodeIfPresent(String.self, forKey: .parentThreadID)
        self.isSubagent = try container.decodeIfPresent(Bool.self, forKey: .isSubagent)
        self.status = try container.decodeIfPresent(SessionContextStatus.self, forKey: .status)
        self.environment = try container.decodeIfPresent(SessionContextEnvironment.self, forKey: .environment)
        self.git = try container.decodeIfPresent(SessionContextGitInfo.self, forKey: .git)
        self.goal = try container.decodeIfPresent(ThreadGoal.self, forKey: .goal)
        self.tasks = try container.decodeIfPresent([SessionContextTask].self, forKey: .tasks) ?? []
        self.sources = try container.decodeIfPresent([SessionContextSource].self, forKey: .sources) ?? []
        self.subagents = try container.decodeIfPresent([SessionContextSubagent].self, forKey: .subagents) ?? []
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
    }
}

struct SessionContextStatus: Codable, Hashable {
    var type: String
    var activeFlags: [String]

    enum CodingKeys: String, CodingKey {
        case type
        case activeFlags = "active_flags"
    }

    private enum AlternateCodingKeys: String, CodingKey {
        case activeFlags
    }

    init(type: String, activeFlags: [String] = []) {
        self.type = type
        self.activeFlags = activeFlags
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let alternate = try decoder.container(keyedBy: AlternateCodingKeys.self)
        self.type = try container.decodeIfPresent(String.self, forKey: .type) ?? ""
        self.activeFlags = try container.decodeIfPresent([String].self, forKey: .activeFlags)
            ?? alternate.decodeIfPresent([String].self, forKey: .activeFlags)
            ?? []
    }
}

struct SessionContextEnvironment: Codable, Hashable {
    var id: String?
    var kind: String?
    var label: String?
    var cwd: String?
    var provider: String?
    var runtimeProvider: String?

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case label
        case cwd
        case provider
        case runtimeProvider = "runtime_provider"
    }
}

struct SessionContextGitInfo: Codable, Hashable {
    var sha: String?
    var branch: String?
    var originURL: String?

    enum CodingKeys: String, CodingKey {
        case sha
        case branch
        case originURL = "origin_url"
    }

    private enum AlternateCodingKeys: String, CodingKey {
        case originURL = "originUrl"
    }

    init(sha: String? = nil, branch: String? = nil, originURL: String? = nil) {
        self.sha = sha
        self.branch = branch
        self.originURL = originURL
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let alternate = try decoder.container(keyedBy: AlternateCodingKeys.self)
        self.sha = try container.decodeIfPresent(String.self, forKey: .sha)
        self.branch = try container.decodeIfPresent(String.self, forKey: .branch)
        self.originURL = try container.decodeIfPresent(String.self, forKey: .originURL)
            ?? alternate.decodeIfPresent(String.self, forKey: .originURL)
    }
}

struct SessionContextTask: Identifiable, Codable, Hashable {
    var id: String
    var kind: String
    var title: String
    var subtitle: String?
    var status: String?

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case title
        case subtitle
        case status
    }

    init(id: String, kind: String, title: String, subtitle: String? = nil, status: String? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.status = status
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let title = try container.decodeIfPresent(String.self, forKey: .title) ?? L10n.text("ui.task")
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? title
        self.kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "task"
        self.title = title
        self.subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        self.status = try container.decodeIfPresent(String.self, forKey: .status)
    }
}

struct SessionContextSource: Identifiable, Codable, Hashable {
    var id: String
    var kind: String
    var label: String
    var subtitle: String?

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case label
        case subtitle
    }

    init(id: String, kind: String, label: String, subtitle: String? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
        self.subtitle = subtitle
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let label = try container.decodeIfPresent(String.self, forKey: .label) ?? L10n.text("ui.source")
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? label
        self.kind = try container.decodeIfPresent(String.self, forKey: .kind) ?? "source"
        self.label = label
        self.subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
    }
}

/// This capability is valid for one pending request on one live connection.
/// It must never be reconstructed from a cached approval summary.
struct SubagentApproval: Identifiable, Hashable {
    let id: UUID
    let approval: ApprovalSummary
    let order: UInt64
    var submitted = false
    /// The coordinator owns an agy RPC. The member only identifies its row.
    var sourceMemberID: SessionID?
    var memberID: SessionID? { sourceMemberID ?? approval.owningSessionID }
}

/// Older history pages have smaller ordinals. Pages of the same turn
/// advance by offset even when turns are fetched round-robin.
struct MemberHistoryPosition: Hashable, Comparable {
    let page: Int
    let turn: Int
    let offset: Int

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.page, lhs.turn, lhs.offset) < (rhs.page, rhs.turn, rhs.offset)
    }
}

// An attempt carries a short display snapshot only. Never retain a ticket,
// connection, question or child address as part of a previous attempt.
enum MemberExecutionID: Hashable {
    case dispatch(String)
    case claude(task: String, run: String)
    case codex(String)
}

struct MemberExecutionSummary: Identifiable, Hashable {
    let id: MemberExecutionID
    let status: SubagentProductStatus
    let assignment: String?
    let detail: String?
}

struct SessionContextSubagent: Identifiable, Codable, Hashable {
    var executionItemID: String?
    var priorExecutions: [MemberExecutionSummary] = []
    var displayedTurn: TurnID?

    var executionID: MemberExecutionID? {
        if let dispatch = swarm?.dispatchID { return .dispatch(dispatch) }
        if let task = claude?.taskID, let run = claude?.runID { return .claude(task: task, run: run) }
        return executionItemID.map(MemberExecutionID.codex)
    }

    private var executionSummary: MemberExecutionSummary? {
        guard let executionID else { return nil }
        return MemberExecutionSummary(
            id: executionID, status: .resolve(status: status),
            assignment: CodexSubagentItemProjection.preview(assignment),
            detail: CodexSubagentItemProjection.preview(swarm?.result ?? statusMessage)
        )
    }

    mutating func includeEarlier(_ older: Self) {
        if priorExecutions.isEmpty && executionID == older.executionID {
            priorExecutions = older.priorExecutions
            return
        }
        if let end = older.executionSummary, end.status.isTerminal,
           let index = priorExecutions.firstIndex(where: { $0.id == end.id }) {
            let prior = priorExecutions[index]
            if !prior.status.isTerminal || (prior.status == end.status && prior.detail == nil) {
                priorExecutions[index] = MemberExecutionSummary(
                    id: end.id, status: end.status, assignment: end.assignment ?? prior.assignment,
                    detail: end.detail ?? prior.detail
                )
            }
        }
        let incoming = older.priorExecutions + [older.executionSummary].compactMap { $0 }
        guard !incoming.isEmpty else { return }
        var seen = Set(priorExecutions.map(\.id))
        if let executionID { seen.insert(executionID) }
        let missing = incoming.filter { seen.insert($0.id).inserted }
        if !missing.isEmpty { priorExecutions.insert(contentsOf: missing, at: 0) }
    }
    var historyPosition: MemberHistoryPosition?
    // nil means a sparse update; [] is an authoritative empty queue. Never encoded.
    var liveApprovals: [SubagentApproval]?
    // Publish only the presence of a child question, never its answers or fields.
    var liveInputCount: Int?
    var agentPath: String?
    var assignment: String?
    var swarm: SwarmMemberSnapshot?
    // Derived from the Claude bridge. Never a session address.
    var claude: ClaudeMemberExecution?
    var harnessMember = false
    var harnessAddress: HarnessMemberAddress?
    var startsExecution = false
    var isHistory = false
    var id: String
    var parentThreadID: String?
    var sessionID: String?
    var nickname: String?
    var role: String?
    var status: String?
    var statusMessage: String?
    var canAcceptDirectInput: Bool?
    /// 挂在父会话目录上的子 Agent 审批副本；与主会话 `pendingApproval` 分离，避免混淆。
    var pendingApproval: ApprovalSummary?
    /// 合并时显式清除父目录审批副本；不落盘，仅用于解决后的上下文更新。
    var clearsPendingApproval: Bool
    var resolvedApprovalID: String?

    enum CodingKeys: String, CodingKey {
        case id
        case parentThreadID = "parent_thread_id"
        case sessionID = "session_id"
        case nickname
        case role
        case agentPath = "agent_path"
        case assignment
        case swarm
        case status
        case statusMessage = "status_message"
        case canAcceptDirectInput = "can_accept_direct_input"
        case pendingApproval = "pending_approval"
    }

    private enum AlternateCodingKeys: String, CodingKey {
        case parentThreadID = "parentThreadId"
        case sessionID = "sessionId"
        case statusMessage
        case canAcceptDirectInput
        case pendingApproval
    }

    var displayName: String {
        if let nickname, !nickname.isEmpty {
            if nickname.hasPrefix("/root/") {
                if let readable = Self.humanizedAgentPath(nickname) { return readable }
            } else {
                return nickname
            }
        }
        if let agentPath, !agentPath.isEmpty,
           let readable = Self.humanizedAgentPath(agentPath) {
            return readable
        }
        if let role, !role.isEmpty { return role }
        return L10n.text("ui.sub_agent")
    }

    /// 把 Codex v2 的 `/root/darwin_ci_check` 等内部树路径转为可读短标题，
    /// 保留原始 `agentPath` 字段不变供只读详情和协议层使用。
    static func humanizedAgentPath(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed == "/root" || trimmed == "root" { return nil }
        if trimmed.hasPrefix("/root/") {
            trimmed.removeFirst("/root/".count)
        }
        let segments = trimmed.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        guard let leaf = segments.last, !leaf.isEmpty, leaf != "root" else { return nil }

        // 已含空格或非纯标识符（例如中文名）时直接保留去前缀后的末段。
        guard !leaf.contains(where: \.isWhitespace) else { return leaf }
        let separators = CharacterSet(charactersIn: "_-")
        let parts = leaf.components(separatedBy: separators).filter { !$0.isEmpty }
        guard !parts.isEmpty else { return leaf }

        let acronyms: [String: String] = [
            "ai": "AI", "api": "API", "ci": "CI", "cli": "CLI", "cpu": "CPU",
            "css": "CSS", "db": "DB", "go": "Go", "gpu": "GPU", "html": "HTML",
            "http": "HTTP", "id": "ID", "ios": "iOS", "ipad": "iPad", "js": "JS",
            "json": "JSON", "mac": "Mac", "macos": "macOS", "mcp": "MCP",
            "pr": "PR", "qa": "QA", "rpc": "RPC", "sdk": "SDK", "sql": "SQL",
            "ssh": "SSH", "ts": "TS", "ui": "UI", "url": "URL", "ux": "UX"
        ]
        if parts.count == 1 {
            let token = parts[0]
            let lower = token.lowercased()
            if let acronym = acronyms[lower] { return acronym }
            guard token == lower, let first = token.first, first.isASCII, first.isLetter else {
                return token
            }
            return first.uppercased() + token.dropFirst()
        }

        return parts.enumerated().map { index, token in
            let lower = token.lowercased()
            if let acronym = acronyms[lower] { return acronym }
            if index == 0, let first = token.first, first.isASCII, first.isLetter {
                return first.uppercased() + token.dropFirst()
            }
            return token
        }.joined(separator: " ")
    }

    init(
        id: String,
        parentThreadID: String? = nil,
        sessionID: String? = nil,
        nickname: String? = nil,
        role: String? = nil,
        status: String? = nil,
        statusMessage: String? = nil,
        canAcceptDirectInput: Bool? = nil,
        pendingApproval: ApprovalSummary? = nil,
        clearsPendingApproval: Bool = false,
        resolvedApprovalID: String? = nil,
        agentPath: String? = nil,
        assignment: String? = nil,
        startsExecution: Bool = false
    ) {
        self.agentPath = agentPath
        self.assignment = assignment
        self.startsExecution = startsExecution
        self.id = id
        self.parentThreadID = parentThreadID
        self.sessionID = sessionID
        self.nickname = nickname
        self.role = role
        self.status = status
        self.statusMessage = statusMessage
        self.canAcceptDirectInput = canAcceptDirectInput
        self.pendingApproval = pendingApproval
        self.clearsPendingApproval = clearsPendingApproval
        self.resolvedApprovalID = resolvedApprovalID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let alternate = try decoder.container(keyedBy: AlternateCodingKeys.self)
        let nickname = try container.decodeIfPresent(String.self, forKey: .nickname)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        self.parentThreadID = try container.decodeIfPresent(String.self, forKey: .parentThreadID)
            ?? alternate.decodeIfPresent(String.self, forKey: .parentThreadID)
        self.sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
            ?? alternate.decodeIfPresent(String.self, forKey: .sessionID)
        self.nickname = nickname
        self.agentPath = try container.decodeIfPresent(String.self, forKey: .agentPath)
        self.swarm = try container.decodeIfPresent(SwarmMemberSnapshot.self, forKey: .swarm)
        self.assignment = try container.decodeIfPresent(String.self, forKey: .assignment)
        self.role = try container.decodeIfPresent(String.self, forKey: .role)
        self.status = try container.decodeIfPresent(String.self, forKey: .status)
        self.statusMessage = try container.decodeIfPresent(String.self, forKey: .statusMessage)
            ?? alternate.decodeIfPresent(String.self, forKey: .statusMessage)
        self.canAcceptDirectInput = try container.decodeIfPresent(Bool.self, forKey: .canAcceptDirectInput)
            ?? alternate.decodeIfPresent(Bool.self, forKey: .canAcceptDirectInput)
        self.pendingApproval = try container.decodeIfPresent(ApprovalSummary.self, forKey: .pendingApproval)
            ?? alternate.decodeIfPresent(ApprovalSummary.self, forKey: .pendingApproval)
        self.clearsPendingApproval = false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(parentThreadID, forKey: .parentThreadID)
        try container.encodeIfPresent(sessionID, forKey: .sessionID)
        try container.encodeIfPresent(nickname, forKey: .nickname)
        try container.encodeIfPresent(role, forKey: .role)
        try container.encodeIfPresent(agentPath, forKey: .agentPath)
        try container.encodeIfPresent(assignment, forKey: .assignment)
        try container.encodeIfPresent(swarm, forKey: .swarm)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(statusMessage, forKey: .statusMessage)
        try container.encodeIfPresent(canAcceptDirectInput, forKey: .canAcceptDirectInput)
        try container.encodeIfPresent(pendingApproval, forKey: .pendingApproval)
    }
}

extension SessionContextSubagent {
    /// Preserve identity independently of status. Prior history may fill in
    /// missing metadata but must never reopen a completed execution.
    mutating func supplement(from previous: SessionContextSubagent) {
        parentThreadID = previous.parentThreadID ?? parentThreadID
        sessionID = sessionID ?? previous.sessionID
        let earlierPage = historyPosition.flatMap { current in previous.historyPosition.map { current < $0 } } ?? false
        let sameExecution = executionID != nil && executionID == previous.executionID
        let different = executionID != nil && previous.executionID != nil && !sameExecution
        let repeated = different && previous.priorExecutions.contains { $0.id == executionID }
        if earlierPage || repeated || (different && isHistory && !previous.isHistory && claude == nil) {
            let older = self
            self = previous
            includeEarlier(older)
            nickname = nickname ?? older.nickname
            role = role ?? older.role
            agentPath = agentPath ?? older.agentPath
            if older.canAcceptDirectInput == false { canAcceptDirectInput = false }
            return
        }
        historyPosition = historyPosition ?? previous.historyPosition
        nickname = nickname ?? previous.nickname
        role = role ?? previous.role
        agentPath = agentPath ?? previous.agentPath
        if let current = claude {
            if let prior = previous.claude {
                let sameTask = current.taskID != nil && current.taskID == prior.taskID
                let later: Bool
                let older: Bool
                if sameTask, let nextRun = current.runID, let priorRun = prior.runID {
                    later = priorRun.utf16.lexicographicallyPrecedes(nextRun.utf16)
                    older = nextRun.utf16.lexicographicallyPrecedes(priorRun.utf16)
                } else {
                    later = false
                    older = false
                }
                if older || (isHistory && !previous.isHistory && !later)
                    || (!later && SubagentProductStatus.resolve(status: previous.status).isTerminal
                        && status != previous.status) {
                    let incoming = self
                    priorExecutions = previous.priorExecutions
                    claude = prior
                    includeEarlier(incoming)
                    status = previous.status
                    statusMessage = previous.statusMessage
                    assignment = previous.assignment
                    isHistory = previous.isHistory
                    return
                }
            }
            includeEarlier(previous)
            return
        }
        executionItemID = executionItemID ?? previous.executionItemID
        claude = previous.claude
        let newDispatch = swarm?.dispatchID != nil && swarm?.dispatchID != previous.swarm?.dispatchID
        let backfill = isHistory && !previous.isHistory && previous.swarm != nil
        if backfill {
            nickname = previous.nickname ?? nickname
            role = previous.role ?? role
        }
        if (!newDispatch && !different) || backfill { assignment = assignment ?? previous.assignment }
        if previous.canAcceptDirectInput == false || canAcceptDirectInput == nil {
            canAcceptDirectInput = previous.canAcceptDirectInput
        }
        if backfill {
            swarm = previous.swarm
            includeEarlier(previous)
            status = previous.status
            statusMessage = previous.statusMessage
            assignment = previous.assignment ?? assignment
            isHistory = false
            return
        }
        if swarm != nil {
            includeEarlier(previous)
            if !newDispatch, SubagentProductStatus.resolve(status: previous.status).isTerminal,
               !SubagentProductStatus.resolve(status: status).isTerminal {
                self.swarm = previous.swarm
                status = previous.status
                statusMessage = previous.statusMessage
                isHistory = previous.isHistory
            }
            return
        }
        swarm = previous.swarm
        if priorExecutions.isEmpty && !different {
            priorExecutions = previous.priorExecutions
        } else {
            includeEarlier(previous)
        }
        if different { return }
        let prior = SubagentProductStatus.resolve(status: previous.status)
        let candidate = SubagentProductStatus.resolve(status: status)
        let historicalBackfill = isHistory && !previous.isHistory && prior != .unknown
        if historicalBackfill || (prior.isTerminal && (!startsExecution || isHistory || sameExecution))
            || (candidate == .dispatched && prior != .unknown) {
            status = previous.status
            statusMessage = previous.statusMessage ?? statusMessage
            isHistory = previous.isHistory
        } else if status == nil || candidate == .unknown && prior != .unknown {
            status = previous.status
            isHistory = previous.isHistory
        }
        if !startsExecution { statusMessage = statusMessage ?? previous.statusMessage }
    }
}
