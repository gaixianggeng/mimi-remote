import Foundation

/// 时间线尾部“进行中”状态行的展示模型：`时长 · N tokens · 当前阶段…`。
///
/// 只保存与时间无关的输入；时长、无事件时长和警示态都在渲染时按当前时间计算，
/// 这样行视图可以用每秒一次的 TimelineView 刷新文字，而不必让整条时间线重算。
struct ConversationLiveStatus: Equatable {
    enum Phase: Equatable {
        case thinking
        case planning
        case exploring
        case runningCommand
        case editingFiles
        case callingTools
        case replying
        case waitingForApproval
        case waitingForInput

        var title: String {
            switch self {
            case .thinking:
                return L10n.text("ui.live_status_thinking")
            case .planning:
                return L10n.text("ui.live_status_planning")
            case .exploring:
                return L10n.text("ui.live_status_exploring")
            case .runningCommand:
                return L10n.text("ui.live_status_running_command")
            case .editingFiles:
                return L10n.text("ui.live_status_editing_files")
            case .callingTools:
                return L10n.text("ui.live_status_calling_tools")
            case .replying:
                return L10n.text("ui.live_status_replying")
            case .waitingForApproval:
                return L10n.text("ui.live_status_waiting_for_approval")
            case .waitingForInput:
                return L10n.text("ui.live_status_waiting_for_input")
            }
        }
    }

    /// 恢复/重开已缓存运行态时，尚未收到服务端确认前对外呈现的真实等待阶段。
    enum ResumingFeedback: Equatable {
        case connecting
        case syncing

        var title: String {
            switch self {
            case .connecting:
                return L10n.text("ui.connecting")
            case .syncing:
                return L10n.text("ui.live_status_syncing_progress")
            }
        }
    }

    let phase: Phase
    let startedAt: Date?
    let lastActivityAt: Date?
    let outputTokens: Int?
    let readiness: ConversationReadiness
    let resumingSince: Date?
    let resumingFeedback: ResumingFeedback?

    /// 连接正常但超过该时长没有任何 runtime 事件时转为警示态，与导航栏副标题同一阈值。
    static let staleThreshold = RuntimeActivityDisplay.staleThreshold

    /// 仅当本进程近期刚观察到该回合活动时，才允许在极短防闪窗口内沿用上一帧计时（#1423）。
    /// 超过该时长（如退后台数分钟或 1 小时后重开），缓存状态已不可信，首帧即如实提示同步/连接。
    static let resumingFreshCacheWindow: TimeInterval = 30

    /// 即使刚刚离开，只要本次恢复/重连耗时超过该防闪宽限期，也立即切为明确等待文案，
    /// 防止网络或历史读取偏慢时界面继续假装「思考中…」。
    static let resumingGraceInterval: TimeInterval = 1.5

    static func make(
        session: AgentSession?,
        messages: [ConversationMessage],
        foregroundActivity: SessionForegroundActivity?,
        runtimeActivity: RuntimeActivitySnapshot?,
        tokenCounter: TurnOutputTokenCounter?,
        readiness: ConversationReadiness,
        resumingSince: Date? = nil,
        resumingFeedback: ResumingFeedback? = nil
    ) -> ConversationLiveStatus? {
        let showsForExternalActivity = session.map {
            $0.isExternallyRunningOnComputer || $0.isExternallyWaitingOnComputer
        } ?? false
        guard let session, session.isRunning || showsForExternalActivity || readiness == .sending else {
            return nil
        }
        let phase = phase(session: session, messages: messages, foregroundActivity: foregroundActivity)
        let effectiveStartedAt: Date?
        if readiness == .observingComputerRunning {
            effectiveStartedAt = session.externalActivityStartedAt ?? startedAt(
                runtimeActivity: runtimeActivity,
                observedTurnStart: false,
                activeTurnID: session.activeTurnID,
                messages: messages
            )
        } else {
            effectiveStartedAt = startedAt(
                runtimeActivity: runtimeActivity,
                observedTurnStart: tokenCounter?.observedTurnStart == true
                    && tokenCounter?.turnID == session.activeTurnID,
                activeTurnID: session.activeTurnID,
                messages: messages
            )
        }
        return ConversationLiveStatus(
            phase: phase,
            startedAt: effectiveStartedAt,
            lastActivityAt: runtimeActivity?.lastActivityAt,
            outputTokens: readiness == .observingComputerRunning
                ? nil
                : tokenCounter?.displayOutputTokens(activeTurnID: session.activeTurnID),
            readiness: readiness,
            resumingSince: readiness == .resumingTurn ? resumingSince : nil,
            resumingFeedback: readiness == .resumingTurn ? (resumingFeedback ?? .syncing) : nil
        )
    }

    static func phase(
        session: AgentSession,
        messages: [ConversationMessage],
        foregroundActivity: SessionForegroundActivity?
    ) -> Phase {
        if session.pendingApproval != nil || session.status == SessionStatus.waitingForApproval.rawValue {
            return .waitingForApproval
        }
        if session.pendingUserInput != nil || session.status == SessionStatus.waitingForInput.rawValue {
            return .waitingForInput
        }
        if foregroundActivity == .receivingAssistant {
            return .replying
        }
        // 只看本轮：从尾部回溯到最近一条用户消息为止，取最新一条仍在进行的过程项。
        for message in messages.reversed() {
            if message.role == .user {
                break
            }
            if message.turnLifecycle?.isTerminal == true { continue }
            if let activeTurnID = session.activeTurnID, let turnID = message.turnID,
               turnID != activeTurnID { continue }
            if message.role == .assistant, message.kind == .message, message.sendStatus == .sending {
                return .replying
            }
            guard let payload = message.activityPayload, payload.isInProgress,
                  let phase = phase(for: payload) else {
                continue
            }
            return phase
        }
        return .thinking
    }

    private static func phase(for payload: ConversationActivityPayload) -> Phase? {
        switch payload.category {
        case .thinking:
            return .thinking
        case .plan:
            return .planning
        case .runCommand:
            return payload.commandPresentationKind == .exploration ? .exploring : .runningCommand
        case .editFile:
            return .editingFiles
        case .toolCall:
            return .callingTools
        case .error:
            return nil
        case .context:
            return nil
        }
    }

    /// 看到了本轮 `turn/started` 时直接用它的时间。冷启动时运行时快照只能用会话更新时间兜底，
    /// 此时若本轮用户消息更早，就用它更接近真实开始；上一轮或自主 turn 的用户消息不参与。
    private static func startedAt(
        runtimeActivity: RuntimeActivitySnapshot?,
        observedTurnStart: Bool,
        activeTurnID: TurnID?,
        messages: [ConversationMessage]
    ) -> Date? {
        if observedTurnStart, let turnStartedAt = runtimeActivity?.turnStartedAt {
            return turnStartedAt
        }
        let turnUserMessageAt = messages.last(where: { $0.role == .user })
            .flatMap { message -> Date? in
                guard !message.isTimestampFallback,
                      message.turnID == nil || activeTurnID == nil || message.turnID == activeTurnID else {
                    return nil
                }
                return message.createdAt
            }
        switch (runtimeActivity?.turnStartedAt, turnUserMessageAt) {
        case let (snapshot?, message?):
            return min(snapshot, message)
        case let (snapshot?, nil):
            return snapshot
        case let (nil, message?):
            return message
        case (nil, nil):
            return nil
        }
    }

    func idleDuration(at now: Date) -> TimeInterval? {
        lastActivityAt.map { max(0, now.timeIntervalSince($0)) }
    }

    func isWarning(at now: Date) -> Bool {
        readiness.isWarning || isStale(at: now)
    }

    /// 等审批、等输入时是在等用户，长时间没有事件是正常的，不算停滞。
    func isStale(at now: Date) -> Bool {
        guard readiness == .live else { return false }
        switch phase {
        case .waitingForApproval, .waitingForInput:
            return false
        default:
            return (idleDuration(at: now) ?? 0) > Self.staleThreshold
        }
    }

    /// 正常准备阶段也有进度；只读观察与连接故障不伪装成正在实时接收。
    var animates: Bool {
        readiness.animates
    }

    /// `.resumingTurn` 只有在「缓存仍新鲜」且「本次恢复未超防闪宽限期」时才沿用上一帧计时；
    /// 否则直接展示真实的连接/同步阶段，避免离屏很久后出现失真的 `1h 14m · 思考中…`。
    func resumingFeedbackTitle(at now: Date) -> String? {
        guard readiness == .resumingTurn else { return nil }
        let feedback = resumingFeedback ?? .syncing
        guard let lastActivityAt else { return feedback.title }
        let cacheAge = now.timeIntervalSince(lastActivityAt)
        if cacheAge > Self.resumingFreshCacheWindow || cacheAge < -300 {
            return feedback.title
        }
        if let resumingSince, now.timeIntervalSince(resumingSince) >= Self.resumingGraceInterval {
            return feedback.title
        }
        return nil
    }

    func text(at now: Date, includesTokens: Bool = true) -> String {
        // 创建、恢复历史和建立订阅时不展示缓存中上一轮的时长与 Token。
        if let title = readiness.title { return title }
        if let resumingTitle = resumingFeedbackTitle(at: now) { return resumingTitle }
        if readiness == .observingComputerRunning {
            let base = L10n.text("ui.live_status_computer_running_auto_sync")
            switch phase {
            case .planning, .exploring, .runningCommand, .editingFiles, .callingTools, .replying:
                return "\(base) · \(phase.title)"
            case .thinking, .waitingForApproval, .waitingForInput:
                return base
            }
        }
        var parts: [String] = []
        if let startedAt {
            parts.append(ConversationTimelineDurationText.format(max(0, now.timeIntervalSince(startedAt))))
        }
        if includesTokens, let outputTokens {
            parts.append(L10n.format("ui.live_status_tokens_value", Self.compactTokenCount(outputTokens)))
        }
        parts.append(phase.title)
        if isStale(at: now), let idle = idleDuration(at: now) {
            parts.append(L10n.format(
                "ui.live_status_no_new_events_value",
                ConversationTimelineDurationText.format(idle)
            ))
        }
        return parts.joined(separator: " · ")
    }

    static func compactTokenCount(_ count: Int) -> String {
        func scaled(_ value: Double, suffix: String) -> String {
            let rounded = (value * 10).rounded(.down) / 10
            let text = rounded.truncatingRemainder(dividingBy: 1) == 0
                ? String(Int(rounded))
                : String(format: "%.1f", rounded)
            return text + suffix
        }
        if count >= 1_000_000 {
            return scaled(Double(count) / 1_000_000, suffix: "M")
        }
        if count >= 1_000 {
            return scaled(Double(count) / 1_000, suffix: "k")
        }
        return String(max(0, count))
    }
}
