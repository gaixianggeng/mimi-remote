import Foundation

/// 页面可用阶段由发送、历史任务和当前会话订阅共同决定；未建立页面订阅不等于网络断开。
enum ConversationReadiness: Equatable {
    case sending
    case loadingHistory
    case connecting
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
        case .sending, .loadingHistory, .connecting, .live, .observing, .observingComputerRunning:
            return false
        }
    }

    var animates: Bool {
        switch self {
        case .sending, .loadingHistory, .connecting, .live, .observingComputerRunning:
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
        case .live: return nil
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
            case .failed: return .failed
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
        case .failed: return .failed
        case .terminated(let reason): return .unavailable(reason)
        }
    }
}
