import Foundation

/// 电脑端外部持有会话的活跃状态（跨 AGY / Claude / Codex 统一）。
enum ExternalSessionActivity: String, Codable, Hashable, Sendable {
    case busy
    case waiting
    case idle
}

/// 服务端在 `thread/status/changed` 中标明的外部同步触发原因。
enum ExternalSessionSyncReason: String, Codable, Hashable, Sendable {
    case ownership
    case transcriptGrowth = "transcript_growth"
    case released
}

/// 服务端随 `thread/status/changed`（或 `thread/read`/`thread/list`）附带的轻量外部同步元数据。
/// 仅驻留内存态，不持久化，也不参与授权判断。
struct ExternalSessionSyncState: Hashable, Sendable {
    var activity: ExternalSessionActivity?
    var transcriptRevision: String?
    var transcriptUpdatedAt: Date?
    var lastSyncReason: ExternalSessionSyncReason?

    var isEmpty: Bool {
        activity == nil
            && transcriptRevision == nil
            && transcriptUpdatedAt == nil
            && lastSyncReason == nil
    }

    /// `ExternalSessionSyncState` 仅由服务端真实下发的新协议字段构造（绝不从旧版 `claudeOwner`
    /// 本地派生）；存在任一新协议字段即表示主机支持事件驱动的 `transcript_growth` 推送。
    var supportsServerDrivenSync: Bool {
        !isEmpty
    }
}

extension AgentSession {
    /// Codex 非共享模式下，会话 writer 正被电脑上另一个 Codex 进程占用。
    var isWriterHeldElsewhere: Bool {
        writerHeldElsewhere == true
    }

    /// 跨 AGY / Claude / Codex 统一判定：会话当前被电脑端外部进程持有/占用。
    var isExternallyHeldOnComputer: Bool {
        isHeldOnComputer || writerHeldElsewhere == true
    }

    /// 统一解析电脑端外部活跃分层：优先采用新协议 `externalActivity`，
    /// 旧主机缺失字段时平滑回退到 `claudeOwner` 状态；Codex 静态占锁默认 `.idle`（绝不假转圈）。
    var effectiveExternalActivity: ExternalSessionActivity? {
        guard isExternallyHeldOnComputer else {
            return nil
        }
        if isHeldOnComputer {
            if claudeOwner?.waitingReason != nil || externalSyncState?.activity == .waiting {
                return .waiting
            }
            if externalSyncState?.activity == .busy || claudeOwner?.isBusy == true {
                return .busy
            }
            return .idle
        }
        if codexStateConnection != nil {
            if case .running = desktopTurn { return .busy }
            return .idle
        }
        // Earlier gateways only provide an activity hint.
        return externalSyncState?.activity ?? .idle
    }

    /// 电脑端正在运行/写入（覆盖 AGY、Claude 以及 Codex 非共享模式）。
    var isExternallyRunningOnComputer: Bool {
        effectiveExternalActivity == .busy
    }

    /// 电脑端正在等待审批或用户输入。
    var isExternallyWaitingOnComputer: Bool {
        effectiveExternalActivity == .waiting
    }

    /// 电脑端外部等待的具体原因（Codex 无细分原因时回退 `.other`）。
    var externalWaitingReason: ClaudeSessionOwner.WaitingKind? {
        guard isExternallyWaitingOnComputer else {
            return nil
        }
        return claudeOwner?.waitingReason ?? .other
    }

    /// 电脑端最近一次进入运行或落盘增长的时间戳。
    var externalActivityStartedAt: Date? {
        claudeOwner?.statusUpdatedAt ?? externalSyncState?.transcriptUpdatedAt
    }
}
