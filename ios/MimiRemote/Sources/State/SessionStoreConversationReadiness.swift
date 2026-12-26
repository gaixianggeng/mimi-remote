import Foundation

struct ConversationTimelineFrame {
    let selection: SessionSelectionLease
    let connectionGeneration: Int
    let source: ConversationTimelineSourceSnapshot
    let session: AgentSession
    let status: ConversationLiveStatus?
}

/// 页面可用阶段由发送、历史任务和当前会话订阅共同决定；未建立页面订阅不等于网络断开。
enum ConversationReadiness: Equatable {
    case sending
    case loadingHistory
    case connecting
    case resumingTurn
    case live
    case observing
    case observingComputerRunning
    case observingComputerWaiting(ClaudeSessionOwner.WaitingKind)
    case reconnecting
    case disconnected
    case failed
    case unavailable(ConnectionTerminationStatus)

    var isWarning: Bool {
        switch self {
        case .observingComputerWaiting, .reconnecting, .disconnected, .failed, .unavailable:
            return true
        case .sending, .loadingHistory, .connecting, .resumingTurn, .live, .observing, .observingComputerRunning:
            return false
        }
    }

    var animates: Bool {
        switch self {
        case .sending, .loadingHistory, .connecting, .resumingTurn, .live, .observingComputerRunning:
            return true
        case .observing, .observingComputerWaiting, .reconnecting, .disconnected, .failed, .unavailable:
            return false
        }
    }

    var title: String? {
        switch self {
        case .sending: return L10n.text("ui.sending")
        case .loadingHistory: return L10n.text("ui.live_status_restoring_history")
        case .connecting: return L10n.text("ui.connecting")
        case .resumingTurn, .live: return nil
        case .observing: return L10n.text("ui.read_only")
        case .observingComputerRunning: return nil
        case .observingComputerWaiting(let reason): return reason.title
        case .reconnecting: return L10n.text("ui.live_status_reconnecting")
        case .disconnected: return L10n.text("ui.live_status_disconnected")
        case .failed: return L10n.text("ui.connection_failed")
        case .unavailable(let reason): return reason.title
        }
    }
}

extension SessionStore {
    func beginRecoveryHistoryGeneration() -> UInt64 {
        recoveryHistoryGeneration &+= 1
        return recoveryHistoryGeneration
    }

    /// 列表重开、App 回前台或网络恢复时，不能复用“签名没变化”的旧快照。Claude 自主 turn 可能在
    /// detached 期间完成，而 thread/list 的 revision 尚未及时更新；每个恢复代次必须绕过缓存
    /// 拉一次完整历史。成功后只需状态回放，失败时由调用方保留 full replay 兜底。
    /// 与列表刷新并行的调用方传 `reconcilesSessionState: false`，等列表落地后再自行校准状态。
    func reconcileHistoryForRecovery(
        sessionID: SessionID,
        generation: UInt64,
        reconcilesSessionState: Bool = true
    ) async -> Bool {
        if reconciledRecoveryGenerationBySessionID[sessionID] == generation {
            // 必须返回本代请求结果，不能用旧 full snapshot 冒充本次成功。
            return recoveryHistorySucceededBySessionID[sessionID] == true
        }
        guard generation == recoveryHistoryGeneration,
              let session = sessionsByID[sessionID] else {
            return false
        }
        if session.isLocalDraft {
            reconciledRecoveryGenerationBySessionID[sessionID] = generation
            recoveryHistorySucceededBySessionID[sessionID] = true
            return true
        }
        let selection = currentSelectionLease()
        // Codex 最后一个观察者离开时会退订。先建立监听再取首屏，否则在取得快照与
        // thread/resume 之间产生的增量既不在历史里，也进不了实时邮箱。
        if Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == "codex",
           session.isRunning, hasCachedRunningTurn(session), canControlSession(session),
           session.cwdMissing != true, selectedSessionID == sessionID, connectedSessionID == nil,
           !isAppInBackground, !isNetworkUnavailable, connectionTermination == nil, !appStore.requiresRePairing,
           let socket = (sessionWebSocketFactory?(session) ?? webSocketFactory()) as? any HistoryRecoverySocket {
            let connection = webSocketConnectionGeneration
            let preparationError: Error?
            do {
                try await socket.prepareForRecovery(sessionID: sessionID)
                preparationError = nil
            } catch {
                preparationError = error
            }
            guard generation == recoveryHistoryGeneration, isSelectionLeaseCurrent(selection),
                  webSocketConnectionGeneration == connection, !Task.isCancelled else { return false }
            if let preparationError {
                // 确定的凭据失败立即终止；临时错误仍读取首屏，由正常建连链路重试。
                if isCredentialInvalidatingError(preparationError) {
                    terminateConnection(.credentialsInvalid)
                    return false
                }
            } else {
                preparedRecoverySocket = (sessionID, socket)
            }
        }
        let didLoad = await loadHistory(
            for: session,
            quiet: true,
            loadMode: .full,
            force: true,
            reason: .automatic,
            recoveryGeneration: generation
        )
        guard generation == recoveryHistoryGeneration else {
            return false
        }
        // full 首屏的状态已对账时，未完成的 Item 明细由既有分页任务继续补齐；
        // 不能把 enriching 当作读取失败，否则正文先出现后又逐条回放旧生命周期。
        // summary 没有完整基线，仍须保留内容回放，不能静默丢掉离线输出。
        let quality = historyLoadedQualityBySessionID[sessionID]
        let didLoadHistorySnapshot = didLoad && (quality == .full || quality == .enriching)
        reconciledRecoveryGenerationBySessionID[sessionID] = generation
        recoveryHistorySucceededBySessionID[sessionID] = didLoadHistorySnapshot
        if didLoadHistorySnapshot, reconcilesSessionState, let refreshed = sessionsByID[sessionID] {
            // 历史内容和 thread 状态是两个权威面；随后再校准一次状态，清除陈旧 running。
            await reconcileSessionStateAfterHistoryRefresh(refreshed, selection: selection)
        }
        return didLoadHistorySnapshot
    }
}

extension SessionStore {
    /// 在首批积压入队前固定画面。空队列不触发回调，之后真正的实时事件无需等待。
    func observeOpeningEvents(on socket: any SessionWebSocketClient, lease: HostSessionLease, generation: Int) {
        socket.onWillReplayEvents = { [weak self] in
            guard let self, self.isCurrentWebSocketConnection(
                sessionID: lease.sessionID, generation: generation, hostScope: lease.hostScope
            ), let session = self.selectedSession, session.id == lease.sessionID, session.isRunning else { return }
            self.openingTimeline = self.timelineFrame(
                for: session.id, source: self.conversationStore.timelineSource(for: session.id)
            )
        }
    }

    /// 业务事件仍逐条处理，保留日志、审批、正文及游标的原有顺序。旧连接的排空任务
    /// 不能提前释放新订阅的画面。
    func applyRuntimeEventBatch(_ events: [AgentEvent], lease: HostSessionLease) async {
        let generation = openingTimeline?.session.id == lease.sessionID ? openingTimeline?.connectionGeneration : nil
        defer {
            if let generation, openingTimeline?.connectionGeneration == generation {
                // 最后一段正文通常还在等待合并计时器，与过程项一起发布。
                conversationStore.flushPendingAssistantDelta(sessionID: lease.sessionID)
                openingTimeline = nil
            }
        }
        for event in events {
            guard appStore.activeHostScope == lease.hostScope else { return }
            await applyRuntimeEvent(event, lease: lease)
        }
    }

    func timelineFrame(for sessionID: SessionID?, source: ConversationTimelineSourceSnapshot) -> ConversationTimelineFrame? {
        if let openingTimeline, openingTimeline.session.id == sessionID,
           isSelectionLeaseCurrent(openingTimeline.selection) {
            return openingTimeline
        }
        guard let sessionID, let session = sessionsByID[sessionID] else { return nil }
        let readiness = conversationReadiness(for: session)
        let status = ConversationLiveStatus.make(
            session: session, messages: source.messages,
            foregroundActivity: foregroundActivity(for: session.id),
            runtimeActivity: runtimeActivitySnapshot(for: session.id),
            tokenCounter: turnOutputTokensBySessionID[session.id],
            readiness: readiness,
            resumingSince: readiness == .resumingTurn ? resumingTurnStartedAtBySessionID[session.id] : nil,
            resumingFeedback: readiness == .resumingTurn ? resumingFeedback(for: session) : nil
        )
        return ConversationTimelineFrame(
            selection: currentSelectionLease(), connectionGeneration: webSocketConnectionGeneration,
            source: source, session: session, status: status
        )
    }

    func markResumingTurnWaitStarted(
        for sessionID: SessionID?,
        at now: Date = Date(),
        overwrite: Bool = false
    ) {
        guard let sessionID else { return }
        if !overwrite, resumingTurnStartedAtBySessionID[sessionID] != nil {
            return
        }
        resumingTurnStartedAtBySessionID[sessionID] = now
    }

    /// 前台恢复开始时（包括 Tailcat 唤醒前与凭据恢复前）立刻记下本轮等待起点，
    /// 保证久置重开或恢复耗时偏长时，尾部状态行按真实阶段提示而不是伪装「思考中…」。
    func noteForegroundResumeStarting(at now: Date = Date()) {
        guard let suspendedID = appLifecycleSuspendedSessionID ?? networkSuspendedSessionID else { return }
        markResumingTurnWaitStarted(for: suspendedID, at: now, overwrite: true)
    }

    func clearResumingTurnWait(for sessionID: SessionID? = nil) {
        if let sessionID {
            guard resumingTurnStartedAtBySessionID[sessionID] != nil else { return }
            resumingTurnStartedAtBySessionID.removeValue(forKey: sessionID)
        } else if !resumingTurnStartedAtBySessionID.isEmpty {
            resumingTurnStartedAtBySessionID.removeAll()
        }
    }

    func resumingFeedback(for session: AgentSession) -> ConversationLiveStatus.ResumingFeedback {
        if historyLoadJobsBySessionID[session.id] != nil {
            return .syncing
        }
        let ownsSocket = connectedSessionID == session.id && connectedHostScope == appStore.activeHostScope
        if isEstablishingConnection
            || networkSuspendedSessionID == session.id
            || (ownsSocket && webSocketStatus == .connecting) {
            return .connecting
        }
        return .syncing
    }

    func hasHistoryConfirmedInProgressTurn(for session: AgentSession) -> Bool {
        guard let confirmedTurnID = historyConfirmedInProgressTurnIDBySessionID[session.id] else {
            return false
        }
        if let activeTurnID = session.activeTurnID, !activeTurnID.isEmpty {
            return confirmedTurnID == activeTurnID
        }
        return true
    }

    func isLoadingEarlierHistory(sessionID: SessionID?) -> Bool {
        guard let sessionID else {
            return false
        }
        return loadingEarlierHistorySessionIDs.contains(sessionID)
    }

    /// 只表示可见加载反馈；quiet 请求仍由共享 HistoryLoadJob 独立管理。
    func isShowingHistoryLoading(sessionID: SessionID?) -> Bool {
        guard let sessionID else {
            return false
        }
        return visibleHistoryLoadingSessionIDs.contains(sessionID)
    }

    func showHistoryLoading(sessionID: SessionID) {
        // 界面只需要开始/结束；重复 waiter 不应再次发布全局 Store 更新。
        guard !visibleHistoryLoadingSessionIDs.contains(sessionID) else { return }
        visibleHistoryLoadingSessionIDs.insert(sessionID)
    }

    func hideHistoryLoading(sessionID: SessionID) {
        guard visibleHistoryLoadingSessionIDs.contains(sessionID) else { return }
        visibleHistoryLoadingSessionIDs.remove(sessionID)
    }

    func conversationReadiness(for session: AgentSession) -> ConversationReadiness {
        // 确定的故障优先，不能被仍挂起的创建/历史请求伪装成正常加载。
        if let connectionTermination { return .unavailable(connectionTermination) }
        if appStore.requiresRePairing { return .unavailable(.credentialsInvalid) }
        if isNetworkUnavailable { return .disconnected }

        let ownsSocket = connectedSessionID == session.id && connectedHostScope == appStore.activeHostScope
        let ownsStatus = webSocketStatusLease == HostSessionLease(hostScope: appStore.activeHostScope, sessionID: session.id)
        if ownsStatus, case .terminated(let reason) = webSocketStatus {
            return .unavailable(reason)
        }
        // 电脑端持有/占用的会话走旁观态分层：
        // - AGY / Claude 外部持有即使保留只读订阅 Socket 接收 `transcript_growth`，也必须显示旁观态分层而非 `.live`；
        // - Codex 非共享模式即使曾因单 writer 冲突把 socket 标成 failed，也不能误报“连接失败”。
        let hasLiveSocket = ownsSocket && webSocketStatus == .connected
        if session.isHeldOnComputer || (session.isWriterHeldElsewhere && !hasLiveSocket) {
            if historyLoadJobsBySessionID[session.id] != nil,
               !conversationStore.hasLoadedHistory(sessionID: session.id) {
                return .loadingHistory
            }
            if let waitingReason = session.externalWaitingReason {
                return .observingComputerWaiting(waitingReason)
            }
            if session.isExternallyRunningOnComputer {
                return .observingComputerRunning
            }
            return .observing
        }
        if ownsStatus {
            switch webSocketStatus {
            case .failed, .agyAdapterStartFailed: return .failed
            case .terminated(let reason): return .unavailable(reason)
            default: break
            }
        }
        if ownsStatus, webSocketReconnectAttemptBySessionID[session.id] != nil { return .reconnecting }
        // 重入创建中的占位时，页面 loading 租约已释放，但远端身份仍在等待首发确认。
        if isAwaitingSessionCreation(session) { return .sending }
        if let lease = sessionCreationLoadingLease,
           lease.sessionID == session.id, isSelectionLeaseCurrent(lease) {
            return .sending
        }
        // 列表重开和前台恢复都沿用已显示的本轮进度，
        // 但尚未接入实时流，不能用旧的最后活动时间触发停滞警示。
        if !hasLiveSocket, selectedSessionID == session.id, session.isRunning,
           appLifecycleSuspendedSessionID == session.id || networkSuspendedSessionID == session.id
            || (ownsSocket && webSocketStatus == .connecting) || resumingTurnSessionID == session.id,
           hasCachedRunningTurn(session) {
            return .resumingTurn
        }
        // 缓存先可读，首次历史补齐期间尚未订阅；加载更早的历史不改变实时运行状态。
        if historyLoadJobsBySessionID[session.id] != nil,
           !ownsSocket || webSocketStatus != .connected {
            return .loadingHistory
        }
        guard ownsStatus else {
            // 只读会话和侧边阅读区没有前台可写订阅，不能套用另一会话的 Socket 状态。
            return selectedSessionID == session.id && canControlSession(session) ? .connecting : .observing
        }
        switch webSocketStatus {
        case .connected: return .live
        case .connecting: return webSocketReconnectTask == nil ? .connecting : .reconnecting
        case .disconnected: return .disconnected
        case .failed, .agyAdapterStartFailed: return .failed
        case .terminated(let reason): return .unavailable(reason)
        }
    }

    func hasCachedRunningTurn(_ session: AgentSession) -> Bool {
        let messages = conversationStore.messages(for: session.id)
        guard let latest = messages.last(where: { $0.turnID != nil || $0.role == .user }),
              latest.turnLifecycle?.isTerminal != true else { return false }
        if let turnID = session.activeTurnID {
            return latest.turnID == turnID
        }
        return latest.turnLifecycle == .inProgress
    }

    var resumingTurnSessionID: SessionID? {
        guard let selection = resumingTurnSelection, isSelectionLeaseCurrent(selection) else { return nil }
        return selection.sessionID
    }

    /// 退出详情会取消订阅，列表的时间戳和版本可能仍与离开时相同。立即显示缓存，
    /// 后台沿用前台恢复的读取边界，避免把快照已包含的正文再当作增量追加。
    func resumeCachedTurn(_ session: AgentSession, selection: SessionSelectionLease) {
        resumingTurnSelection = selection
        markResumingTurnWaitStarted(for: session.id, overwrite: true)
        let generation = beginRecoveryHistoryGeneration()
        let connection = webSocketConnectionGeneration
        Task { [weak self] in
            guard let self else { return }
            defer {
                if self.resumingTurnSelection == selection { self.resumingTurnSelection = nil }
            }
            guard self.isSelectionLeaseCurrent(selection), self.webSocketConnectionGeneration == connection else { return }
            let refreshed = await self.reconcileHistoryForRecovery(
                sessionID: session.id, generation: generation, reconcilesSessionState: false
            )
            guard self.isSelectionLeaseCurrent(selection), self.recoveryHistoryGeneration == generation,
                  self.webSocketConnectionGeneration == connection else { return }
            // 权威首屏若未能通过 turnStates 确认仍在运行（例如未带 turnStates 的旧通道），
            // 立即做一次状态点读，避免已结束会话继续卡到后续 WebSocket 建连后才收敛。
            if refreshed,
               let current = self.selectedSession,
               current.isRunning,
               !self.hasHistoryConfirmedInProgressTurn(for: current) {
                await self.reconcileSessionStateAfterHistoryRefresh(current, selection: selection)
            }
            guard self.isSelectionLeaseCurrent(selection), self.recoveryHistoryGeneration == generation,
                  self.webSocketConnectionGeneration == connection, self.connectedSessionID == nil,
                  let current = self.selectedSession,
                  !current.isRunning || self.canControlSession(current) || current.isHeldOnComputer else { return }
            self.connectWebSocket(current, replayBufferedEvents: !refreshed, allowNonRunning: true)
        }
    }
}
