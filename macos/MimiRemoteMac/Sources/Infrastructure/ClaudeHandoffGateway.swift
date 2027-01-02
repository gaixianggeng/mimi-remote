import Foundation

struct ClaudeHandoffSnapshot {
    let session: DesktopSession
    let revision: String
    let turnID: String?
    let reserved: Bool
    let queryClosed: Bool
    let pendingInput: Bool
    let backgroundCount: Int
    let continuing: Bool
    let writesLost: Bool
    let sharedHistory: Bool

    init(result: [String: Any], threadID: String) throws {
        guard let raw = result["thread"] as? [String: Any], raw["id"] as? String == threadID,
              DesktopSessionParser.validatedLiveActivity(from: raw["status"]) != nil,
              let parsed = DesktopSessionParser.session(from: raw, runtime: .claude) else {
            throw LocalGatewayError.invalidResponse
        }
        guard let info = raw["claudeHandoff"] as? [String: Any] else {
            throw ClaudeHandoffFailure.upgrade
        }
        guard let revision = info["revision"] as? String, UUID(uuidString: revision) != nil,
              let reserved = info["reserved"] as? Bool,
              let query = info["queryState"] as? String, ["closed", "closing", "running"].contains(query),
              let pending = info["pendingInput"] as? Bool,
              let count = info["backgroundTaskCount"] as? Int, count >= 0,
              let continuing = info["continuing"] as? Bool, let lost = info["writesLost"] as? Bool,
              raw["canAcceptDirectInput"] is Bool,
              info["interruptibleTurnId"] is NSNull || info["interruptibleTurnId"] is String else {
            throw LocalGatewayError.invalidResponse
        }
        self.session = parsed
        self.revision = revision
        self.reserved = reserved
        self.turnID = info["interruptibleTurnId"] as? String
        self.queryClosed = query == "closed"
        self.pendingInput = pending
        self.backgroundCount = count
        self.continuing = continuing
        self.writesLost = lost
        // 服务可能有独立 HOME。即使 Bridge 使用自己的默认目录，也要与本机 Desktop 目录比较。
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects").standardizedFileURL
        let file = (raw["path"] as? String).map { URL(fileURLWithPath: $0).standardizedFileURL }
        sharedHistory = file?.path.hasPrefix(root.path + "/") == true && file?.lastPathComponent == threadID + ".jsonl"
    }
}

struct ClaudeHandoffLease {
    let id: String
    let deadline: ContinuousClock.Instant
}

/// 从目录授权到释放保留始终使用同一个一次性连接。不得以其他连接的授权或旧版停止操作兜底。
struct ClaudeHandoffGateway {
    let call: (String, [String: Any]) async throws -> [String: Any]
    let close: () -> Void

    static func connect(session: DesktopSession, port: Int) async throws -> Self {
        let client = LocalGatewayClient()
        let token = try await client.claimToken(port: port)
        let channel = try await client.connect(runtime: .claude, port: port, token: token)
        do {
            try await LocalGatewayClient.authorizeThreadForLiveOperation(
                runtime: .claude, threadID: session.threadID, cwd: session.cwd,
                scopedPageBudget: 10, globalPageBudget: 20, call: channel.call
            )
            return Self(call: channel.call, close: channel.close)
        } catch {
            channel.close()
            throw error
        }
    }

    func read(_ id: String) async throws -> ClaudeHandoffSnapshot {
        let result = try await LocalGatewayClient.callWithHistoryRetry {
            try await call("thread/read", ["threadId": id, "includeTurns": false])
        }
        return try ClaudeHandoffSnapshot(result: result, threadID: id)
    }

    func prepare(_ state: ClaudeHandoffSnapshot, desktop: Bool) async throws -> ClaudeHandoffLease {
        var params: [String: Any] = [
            "threadId": state.session.threadID, "revision": state.revision, "target": desktop ? "desktop" : "terminal",
        ]
        if let id = state.turnID { params["turnId"] = id }
        // 从发出请求就开始保守计时，防止慢响应消耗掉真实保留期。
        let start = ContinuousClock.now
        let result = try await call("thread/handoff/prepare", params)
        guard result["released"] as? Bool == true, let id = result["handoffId"] as? String,
              UUID(uuidString: id) != nil, let ms = result["holdMs"] as? Int, ms > 0 else {
            throw LocalGatewayError.invalidResponse
        }
        return ClaudeHandoffLease(id: id, deadline: start.advanced(by: .milliseconds(min(ms, 20_000))))
    }

    func finish(_ id: String, lease: ClaudeHandoffLease) async throws {
        let result = try await call("thread/handoff/finish", ["threadId": id, "handoffId": lease.id])
        guard result["finished"] as? Bool == true else { throw LocalGatewayError.invalidResponse }
    }
}

struct ClaudeHandoffFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }

    static let upgrade = Self("当前服务不支持安全交接，请更新本机 Mimi Remote 和 Claude 适配器。")
    static let changed = Self("会话或当前回合已变化，已取消打开。请刷新后重新确认。")
    static let occupied = Self("其他 Claude 进程正在使用这条会话。请在原窗口继续，或退出后重试。")
    static let queued = Self("仍有排队输入，已取消交接。请等消息处理完再试。")

    static func message(for error: Error) -> String {
        if let failure = error as? Self { return failure.localizedDescription }
        if let launch = error as? TerminalLaunchError { return launch.localizedDescription }
        if case let LocalGatewayError.requestRejected(code, reason, _) = error {
            switch reason {
            case "handoff_unsupported": return upgrade.localizedDescription
            case "owned_elsewhere", "held_elsewhere": return occupied.localizedDescription
            case "holder_unknown": return "无法核实外部占用，已取消交接。请稍后刷新再试。"
            case "handoff_changed", "handoff_expired", "handoff_unauthorized": return changed.localizedDescription
            case "background_tasks": return "仍有后台任务运行，已取消交接。请等它们结束后再试。"
            case "queued_input": return queued.localizedDescription
            case "handoff_busy", "handoff_in_progress": return "会话正在处理其他操作，请稍后重试。"
            case "handoff_timeout": return "等待回合停止或写入释放超时，已取消交接。请检查会话状态。"
            case "desktop_provider": return "第三方模型服务可能不兼容，请在终端继续。"
            case "cwd_unavailable": return "原工作目录不可用或未授权，请检查目录。"
            case "transcript_unavailable": return "无法确认原会话记录完整可用，已取消交接。"
            case "read_only": return "这条 Claude 会话当前只允许查看。"
            default:
                if code == -32601 || (code == -32080 && reason == nil) { return upgrade.localizedDescription }
            }
        }
        return "无法确认 Claude 会话已安全释放。请检查本机服务并刷新后重试。"
    }
}
