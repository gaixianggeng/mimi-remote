import Foundation

// WebSocket 生命周期、事件投影与通知保持在同一 MainActor 隔离域。
extension SessionStore {
    func connectWebSocket(
        _ session: AgentSession,
        isReconnectAttempt: Bool = false,
        replayBufferedEvents: Bool = true,
        allowNonRunning: Bool = false
    ) {
        // 自动重连不得绕开用户对中断会话的选择。历史仍可通过只读接口查看。
        guard !awaitingDesktopRecovery(session.id),
              !isReconnectAttempt || !hasRejectedSessionConnection(sessionID: session.id) else { return }
        // 本地草稿尚无远端 thread id，任何 history/resume/WebSocket 请求都会把 local: id
        // 误送给 app-server。首条消息创建真实 thread 后再按正常路径连接。
        guard !session.isLocalDraft else {
            disconnectWebSocket()
            return
        }
        // 原工作目录已移动或删除的会话只允许通过历史接口只读查看，绝不发起写端 thread/resume（C14/C15）。
        guard session.cwdMissing != true else {
            disconnectWebSocket()
            return
        }
        guard connectionTermination == nil, !appStore.requiresRePairing else {
            setWebSocketStatus(.terminated(.credentialsInvalid))
            return
        }
        guard !isAppInBackground else {
            // 后台前已启动的 refresh/bootstrap 可能稍后才走到 attach；不能让它在退役连接后
            // 又创建新 socket，否则系统挂起时仍会留下第二条幽灵连接。
            appLifecycleSuspendedSessionID = session.id
            setWebSocketStatus(.disconnected)
            return
        }
        guard !isNetworkUnavailable else {
            networkSuspendedSessionID = session.id
            setWebSocketStatus(.disconnected)
            setStatusMessage(L10n.text("ui.the_network_is_unavailable_and_will_automatically_reconnect_682354fa"), presentation: .silent)
            return
        }
        guard let credentialFingerprint = appStore.authenticatedCredentialFingerprint else {
            setWebSocketStatus(.disconnected)
            return
        }
        // allowNonRunning：非运行会话的订阅同样有价值——thread/resume 会带回权威状态
        // 纠正被误降级的会话，后续 turn 事件也能实时推进来。
        guard session.isRunning || allowNonRunning else {
            return
        }
        if !isReconnectAttempt {
            cancelWebSocketReconnect(resetAttempts: true)
        }
        if connectedSessionID == session.id,
           connectedHostScope == appStore.activeHostScope,
           case .connected = webSocketStatus {
            return
        }
        contextStore.clearLiveApprovals(parent: session.id)
        let prepared = preparedRecoverySocket.flatMap { $0.sessionID == session.id ? $0.socket : nil }
        disconnectWebSocket(cancelReconnect: !isReconnectAttempt)

        let hostScope = appStore.activeHostScope
        let eventLease = HostSessionLease(hostScope: hostScope, sessionID: session.id)
        rejectedSessionConnectionLeases.remove(eventLease)
        webSocketConnectionGeneration += 1
        let connectionGeneration = webSocketConnectionGeneration
        let socket: any SessionWebSocketClient = prepared ?? sessionWebSocketFactory?(session) ?? webSocketFactory()
        socket.onStatus = { [weak self] status in
            Task { @MainActor in
                guard self?.isCurrentWebSocketConnection(
                    sessionID: session.id,
                    generation: connectionGeneration,
                    hostScope: hostScope
                ) == true else {
                    return
                }
                switch status {
                case .failed, .agyAdapterFailed, .disconnected, .terminated:
                    self?.pendingCodexTakeover = nil
                    await self?.flushRuntimeEvents(lease: eventLease)
                    // 排空遗留事件期间可能已经切换主机或替换为新连接，必须重新核对所有权。
                    guard self?.isCurrentWebSocketConnection(
                        sessionID: session.id,
                        generation: connectionGeneration,
                        hostScope: hostScope
                    ) == true else {
                        return
                    }
                default:
                    break
                }
                self?.applyWebSocketStatus(
                    status,
                    sessionID: session.id,
                    credentialFingerprint: credentialFingerprint
                )
                if status == .connected, self?.pendingCodexTakeover != nil {
                    await self?.flushRuntimeEvents(lease: eventLease)
                }
            }
        }
        let terminalStreamStore = terminalStreamStore
        observeOpeningEvents(on: socket, lease: eventLease, generation: connectionGeneration)
        var urgency = RuntimeEventUrgency()
        socket.onEvent = { [weak self, terminalStreamStore] event in
            guard let self,
                  self.isCurrentWebSocketConnection(
                      sessionID: session.id,
                      generation: connectionGeneration,
                      hostScope: hostScope
            ) else {
                return
            }
            HostSwitchSignpost.event("runtime_event_app_received")
            let scopedEvent = event.bindingPromptSuggestion(to: connectionGeneration)
            switch scopedEvent {
            case .promptSuggestion:
                break
            default:
                if let metadata = self.metadata(for: scopedEvent) {
                    self.recordEventWatermark(metadata, fallbackSessionID: session.id)
                }
            }
            let full = terminalStreamStore.append(scopedEvent, lease: eventLease)
            let shouldFlushImmediately = urgency.shouldWake(for: scopedEvent) || full
            HostSwitchSignpost.event("runtime_event_mailbox_enqueued")
            self.scheduleRuntimeEventFlush(lease: eventLease, immediately: shouldFlushImmediately)
        }
        socket.onSendAccepted = { [weak self] clientMessageID in
            Task { @MainActor in
                guard let clientMessageID else {
                    return
                }
                guard let self else { return }
                let isCurrentConnection = self.isCurrentWebSocketConnection(
                    sessionID: session.id,
                    generation: connectionGeneration,
                    hostScope: hostScope
                )
                let isPendingGuidance = self.hasPendingGuidance(
                    clientMessageID: clientMessageID,
                    sessionID: session.id,
                    hostScope: hostScope
                )
                guard isCurrentConnection || isPendingGuidance else {
                    return
                }
                AppDiagnostics.record(
                    stage: .messageAcknowledgement,
                    result: .succeeded,
                    correlation: self.beginTurnDiagnostics(sessionID: session.id)
                )
                if isPendingGuidance,
                   self.acceptPendingGuidance(clientMessageID: clientMessageID, sessionID: session.id) {
                    return
                }
                if self.handleQueuedSendAccepted(
                    clientMessageID: clientMessageID,
                    sessionID: session.id
                ) {
                    return
                }
                self.conversationStore.updateSendStatus(clientMessageID: clientMessageID, sessionID: session.id, status: .sent)
                self.conversationStore.compactTurnPayloadAfterSendAccepted(clientMessageID: clientMessageID, sessionID: session.id)
            }
        }
        socket.onSendFailure = { [weak self] clientMessageID, message in
            Task { @MainActor in
                guard let self else { return }
                let isCurrentConnection = self.isCurrentWebSocketConnection(
                    sessionID: session.id,
                    generation: connectionGeneration,
                    hostScope: hostScope
                )
                let isPendingGuidance = clientMessageID.map {
                    self.hasPendingGuidance(
                        clientMessageID: $0,
                        sessionID: session.id,
                        hostScope: hostScope
                    )
                } ?? false
                guard isCurrentConnection || isPendingGuidance else {
                    return
                }
                AppDiagnostics.record(
                    stage: .messageAcknowledgement,
                    result: .failed,
                    reason: .transport,
                    correlation: self.diagnosticCorrelation(sessionID: session.id)
                )
                if let clientMessageID {
                    if isPendingGuidance,
                       self.failPendingGuidance(
                           clientMessageID: clientMessageID,
                           sessionID: session.id,
                           message: message
                       ) {
                        return
                    }
                    if self.handleQueuedSendFailure(
                        clientMessageID: clientMessageID,
                        sessionID: session.id,
                        message: message
                    ) {
                        return
                    }
                    guard self.conversationStore.updateSendStatus(clientMessageID: clientMessageID, sessionID: session.id, status: .failed) else {
                        return
                    }
                }
                self.clearForegroundActivity(sessionID: session.id)
                self.setErrorMessage(L10n.format("ui.sending_failed_value", message))
            }
        }
        socket.onTurnSendOutcome = { [weak self] clientMessageID, outcome in
            Task { @MainActor in
                guard let self else {
                    return
                }
                let isCurrentConnection = self.isCurrentWebSocketConnection(
                    sessionID: session.id,
                    generation: connectionGeneration,
                    hostScope: hostScope
                )
                let isPendingGuidance = clientMessageID.map {
                    self.hasPendingGuidance(
                        clientMessageID: $0,
                        sessionID: session.id,
                        hostScope: hostScope
                    )
                } ?? false
                // 仅放行同 HostScope、同 client ID 的已提交 guidance；普通旧连接回调仍丢弃。
                guard isCurrentConnection || isPendingGuidance else {
                    return
                }
                if isPendingGuidance, let clientMessageID {
                    _ = self.finishPendingGuidance(
                        clientMessageID: clientMessageID,
                        sessionID: session.id
                    )
                }
                self.handleTurnSendOutcome(
                    clientMessageID: clientMessageID,
                    sessionID: session.id,
                    outcome: outcome
                )
                if isPendingGuidance {
                    self.stopQueuedSessionMonitoringIfIdle(sessionID: session.id)
                }
            }
        }
        socket.onGuidanceFallbackToTurnStart = { [weak self] clientMessageID in
            Task { @MainActor in
                guard let self, let clientMessageID else { return }
                // 与 outcome 同一放行条件；这里不结束 pending guidance，最终 outcome 仍会到达。
                guard self.isCurrentWebSocketConnection(
                    sessionID: session.id,
                    generation: connectionGeneration,
                    hostScope: hostScope
                ) || self.hasPendingGuidance(
                    clientMessageID: clientMessageID,
                    sessionID: session.id,
                    hostScope: hostScope
                ) else { return }
                self.handleGuidanceFallbackToTurnStart(clientMessageID: clientMessageID, sessionID: session.id)
            }
        }
        socket.onApprovalDecisionFailure = { [weak self] approvalID, message in
            Task { @MainActor in
                guard self?.isCurrentWebSocketConnection(
                    sessionID: session.id,
                    generation: connectionGeneration,
                    hostScope: hostScope
                ) == true else {
                    return
                }
                self?.clearPendingApprovalDecision(sessionID: session.id, approvalID: approvalID)
                AppDiagnostics.record(
                    stage: .approval,
                    result: .failed,
                    reason: .transport,
                    correlation: self?.diagnosticCorrelation(sessionID: session.id)
                )
                self?.setErrorMessage(L10n.format("ui.approval_sending_failed_value", message))
            }
        }
        socket.onUserInputResponseFailure = { [weak self] requestID, message, expired in
            Task { @MainActor in
                guard self?.isCurrentWebSocketConnection(
                    sessionID: session.id,
                    generation: connectionGeneration,
                    hostScope: hostScope
                ) == true else {
                    return
                }
                let request = self?.clearPendingUserInputResponse(sessionID: session.id, requestID: requestID)
                guard !expired else {
                    // resolved 或 turn/completed 已结算的请求，其迟到回调不能改写后续状态。
                    guard let request else { return }
                    self?.discardExpiredUserInputRequest(request, sessionID: session.id)
                    self?.setErrorMessage(L10n.text("ui.supplemental_information_request_expired"))
                    return
                }
                if let request {
                    self?.restoreUserInputRequestAfterFailure(request, sessionID: session.id)
                }
                self?.setErrorMessage(L10n.format("ui.failed_to_send_supplementary_information_value", message))
            }
        }
        socket.onControlFailure = { [weak self] failure in
            Task { @MainActor in
                guard let self, self.isCurrentWebSocketConnection(
                    sessionID: session.id,
                    generation: connectionGeneration,
                    hostScope: hostScope
                ) else {
                    return
                }
                // 远端已经不认识这条控制命令的目标（thread / turn 不存在，或该轮次已经结束）。
                // 本地不会再收到匹配的 turn/completed，必须自己收敛运行态；只弹一条错误会让
                // 会话永久停在执行中并保留停止控件（gh-509）。
                if failure.isStaleTarget {
                    await self.convergeStaleControlTarget(
                        sessionID: session.id,
                        hostScope: hostScope,
                        expectedTurnID: failure.expectedTurnID
                    )
                    return
                }
                if let expectedTurnID = failure.expectedTurnID,
                   self.sessionsByID[session.id]?.activeTurnID != expectedTurnID {
                    return
                }
                self.clearTurnInterrupt(lease: eventLease)
                if self.statusMessage == L10n.text("ui.stopping_current_reply") {
                    self.setStatusMessage(nil)
                }
                self.setErrorMessage(L10n.format("ui.failed_to_send_control_command_value", failure.message))
            }
        }
        webSocket = socket
        connectedSessionID = session.id
        connectedHostScope = hostScope
        connectedCredentialFingerprint = credentialFingerprint
        webSocketStatusLease = eventLease
        // 先同步发布建连阶段，再启动异步订阅；避免本轮身份已切换而状态还属于旧连接。
        setWebSocketStatus(.connecting)
        if session.isRunning {
            markResumingTurnWaitStarted(for: session.id)
        }
        conversationStore.resetLiveTranscript(sessionID: session.id)
        syncRuntimeActivity(with: session)
        runtimeEventFlushTasks[eventLease]?.cancel()
        runtimeEventFlushTasks[eventLease] = nil
        socket.connect(
            sessionID: session.id,
            replayBufferedEvents: replayBufferedEvents,
            afterSequence: historySnapshotSeqBySessionID[session.id],
            historyReplayBoundary: historyReplayBoundaryBySessionID[session.id]
        )
    }

    func replayWatermark(for sessionID: SessionID) -> EventSequence? {
        // WS/REST 的 last_seen_seq 取四处最大值：结构化事件、历史快照、对话投影和日志，
        // 避免某一侧 store 清理或重置后造成事件重放/漏拉。
        [
            lastSeenEventSeqBySessionID[sessionID],
            historySnapshotSeqBySessionID[sessionID],
            conversationStore.lastSeenSeq(for: sessionID),
            logStore.lastSeq(for: sessionID)
        ]
        .compactMap { $0 }
        .max()
    }

    func readyWebSocket(
        for session: AgentSession,
        allowNonRunning: Bool = false
    ) -> (any SessionWebSocketClient)? {
        // 凭据失效是确定性终态，即使设备同时离线，也必须优先引导用户重新配对。
        if let termination = connectionTermination {
            setErrorMessage(termination.message)
            return nil
        }
        if appStore.requiresRePairing {
            setErrorMessage(ConnectionTerminationStatus.credentialsInvalid.message)
            return nil
        }
        guard !isNetworkUnavailable else {
            setErrorMessage(L10n.text("ui.the_network_is_unavailable_and_will_automatically_reconnect"))
            return nil
        }
        let shouldReconnect: Bool
        switch webSocketStatus {
        case .failed, .agyAdapterFailed, .disconnected:
            shouldReconnect = true
        case .connecting, .connected, .terminated:
            shouldReconnect = false
        }
        if connectedSessionID != session.id ||
            connectedHostScope != appStore.activeHostScope ||
            webSocket == nil ||
            shouldReconnect {
            connectWebSocket(session, allowNonRunning: allowNonRunning)
        }
        guard let webSocket,
              connectedSessionID == session.id,
              connectedHostScope == appStore.activeHostScope else {
            setErrorMessage(L10n.text("ui.websocket_is_reconnecting_please_try_again_later"))
            return nil
        }
        guard webSocketStatus == .connected else {
            if case .terminated(let reason) = webSocketStatus {
                setErrorMessage(reason.message)
            } else {
                setErrorMessage(L10n.text("ui.websocket_is_connecting_please_wait_and_send_again"))
            }
            return nil
        }
        return webSocket
    }

    func applyWebSocketStatus(
        _ status: WebSocketStatus,
        sessionID: String,
        credentialFingerprint: String? = nil
    ) {
        let correlation = diagnosticCorrelation(sessionID: sessionID)
        switch status {
        case .failed, .agyAdapterFailed, .terminated, .disconnected:
            clearTurnInterrupt(lease: HostSessionLease(hostScope: appStore.activeHostScope, sessionID: sessionID))
        case .connected, .connecting:
            break
        }
        if writerConflictRetryLease == HostSessionLease(hostScope: appStore.activeHostScope, sessionID: sessionID),
           status != .connecting {
            writerConflictRetryLease = nil
        }
        switch status {
        case .connected:
            AppDiagnostics.record(stage: .connection, result: .succeeded, correlation: correlation)
            guard !isNetworkUnavailable else {
                suspendWebSocketForNetworkLoss(sessionID: sessionID)
                return
            }
            clearResumingTurnWait(for: sessionID)
            cancelWebSocketReconnect(resetAttempts: false)
            webSocketReconnectAttemptBySessionID.removeValue(forKey: sessionID)
            setActiveWriterConflict(false, sessionID: sessionID)
            if sessionsByID[sessionID]?.isHeldOnComputer == true {
                reconcileExternalLiveSyncForSelectedSession()
            } else {
                // 同一会话重连不代表已读到电脑端最后一条记录，保留 AGY 终态对账和重试间隔。
                stopPollingPreservingAgyRelease(sessionID: sessionID, hostScope: appStore.activeHostScope)
            }
            setWebSocketStatus(.connected)
            if selectedSessionID == sessionID {
                HostSwitchSignpost.event("conversation_realtime_ready")
            }
            setErrorMessage(nil)
            // 真实会话通道连上了，就是「已连接」的事实；用它覆盖冷启动首个 preflight 遗留的
            // 失败值，设备页不再把过程当结论。
            appStore.markLiveConnectionEstablished()
            dispatchNextQueuedRunningTurnIfIdle(sessionID: sessionID)
        case .failed, .agyAdapterFailed:
            guard let message = status.failureMessage else { return }
            if isNetworkUnavailable {
                AppDiagnostics.record(
                    stage: .connection,
                    result: .cancelled,
                    reason: .networkUnavailable,
                    correlation: correlation
                )
                suspendWebSocketForNetworkLoss(sessionID: sessionID)
                setStatusMessage(L10n.text("ui.the_network_is_unavailable_and_will_automatically_reconnect_682354fa"), presentation: .silent)
                return
            }
            let policyRejected = Self.isDeterministicGatewayPolicyFailure(message)
            let activeWriterConflict = Self.isCodexActiveWriterConflict(message)
            AppDiagnostics.record(
                stage: .connection,
                result: .failed,
                reason: activeWriterConflict ? .writerConflict : (policyRejected ? .policyRejected : .transport),
                correlation: correlation
            )
            if activeWriterConflict {
                setActiveWriterConflict(true, sessionID: sessionID)
            }
            // 电脑持有 writer 时改走原会话队列，同参数重连只会重复失败。
            let canReconnect = shouldAutoReconnectWebSocket(sessionID: sessionID)
                && !status.requiresAgyRetry
                && !policyRejected
                && !activeWriterConflict
            if connectedSessionID == sessionID {
                connectedSessionID = nil
                connectedHostScope = nil
                connectedCredentialFingerprint = nil
                webSocket = nil
            }
            markDispatchingQueuedTurnsNeedsConfirmation(
                sessionID: sessionID,
                message: L10n.text("ui.the_connection_has_been_interrupted_sending_results_requires")
            )
            conversationStore.markSendingUserMessagesUncertain(sessionID: sessionID)
            clearPendingApprovalDecisions(sessionID: sessionID)
            clearPendingUserInputResponses(sessionID: sessionID)
            clearForegroundActivity(sessionID: sessionID)
            if canReconnect {
                scheduleWebSocketReconnect(sessionID: sessionID, reason: message)
            } else {
                setWebSocketStatus(status)
                if status.requiresAgyRetry {
                    // 主机可以访问。保留当前会话的人工重试，撤销同一会话之前的断线退避。
                    cancelWebSocketReconnect(resetAttempts: false)
                    webSocketReconnectAttemptBySessionID.removeValue(forKey: sessionID)
                    setErrorMessage(
                        message, sessionID: sessionID,
                        presentation: UserFacingError(category: .described, message: message)
                    )
                } else if activeWriterConflict {
                    if queuedRunningTurnsBySessionID[sessionID]?.isEmpty == false {
                        stopAutomaticSessionConnection(sessionID: sessionID, message: L10n.text("ui.codex_active_writer_conflict"))
                    }
                    setErrorMessage(L10n.text("ui.codex_active_writer_conflict"), origin: .writerConflict)
                    reconcileExternalLiveSyncForSelectedSession()
                } else if policyRejected {
                    // 自动重连已停止：不能显示成「正在重连」，也不给只会重复被拒的重新连接按钮。
                    stopAutomaticSessionConnection(sessionID: sessionID, message: L10n.text("ui.error_connection_policy_rejected"))
                    setErrorMessage(
                        L10n.format("ui.the_connection_was_rejected_by_server_policy_and", message),
                        presentation: UserFacingError(
                            category: .policyRejected,
                            message: L10n.text("ui.error_connection_policy_rejected"),
                            technicalDetail: message
                        )
                    )
                } else {
                    setErrorMessage(message)
                }
            }
        case .terminated(let reason):
            AppDiagnostics.record(
                stage: .connection,
                result: .failed,
                reason: reason == .credentialsInvalid ? .credentialsInvalid : .server,
                correlation: correlation
            )
            setActiveWriterConflict(false, sessionID: sessionID)
            if reason == .credentialsInvalid,
               !appStore.isCurrentCredentialFingerprint(credentialFingerprint ?? connectedCredentialFingerprint) {
                // 旧 Runtime/空 Token 的迟到拒绝不是当前凭据结论；按普通断线交给现有恢复链路。
                if connectedSessionID == sessionID {
                    connectedSessionID = nil
                    connectedHostScope = nil
                    connectedCredentialFingerprint = nil
                    webSocket = nil
                }
                setWebSocketStatus(.disconnected)
                scheduleWebSocketReconnect(
                    sessionID: sessionID,
                    reason: L10n.text("ui.the_connection_has_been_lost")
                )
                return
            }
            terminateConnection(reason)
        case .disconnected:
            if isNetworkUnavailable {
                AppDiagnostics.record(
                    stage: .connection,
                    result: .cancelled,
                    reason: .networkUnavailable,
                    correlation: correlation
                )
                suspendWebSocketForNetworkLoss(sessionID: sessionID)
                setStatusMessage(L10n.text("ui.the_network_is_unavailable_and_will_automatically_reconnect_682354fa"), presentation: .silent)
                return
            }
            let canReconnect = shouldAutoReconnectWebSocket(sessionID: sessionID)
            AppDiagnostics.record(
                stage: .connection,
                result: canReconnect ? .failed : .cancelled,
                reason: .disconnected,
                correlation: correlation
            )
            if connectedSessionID == sessionID {
                connectedSessionID = nil
                connectedHostScope = nil
                connectedCredentialFingerprint = nil
                webSocket = nil
            }
            markDispatchingQueuedTurnsNeedsConfirmation(
                sessionID: sessionID,
                message: L10n.text("ui.the_connection_has_been_interrupted_sending_results_requires")
            )
            conversationStore.markSendingUserMessagesUncertain(sessionID: sessionID)
            clearPendingApprovalDecisions(sessionID: sessionID)
            clearForegroundActivity(sessionID: sessionID)
            if canReconnect {
                scheduleWebSocketReconnect(sessionID: sessionID, reason: L10n.text("ui.the_connection_has_been_lost"))
            } else {
                setWebSocketStatus(.disconnected)
            }
        case .connecting:
            AppDiagnostics.record(stage: .connection, result: .started, correlation: correlation)
            setWebSocketStatus(.connecting)
        }
    }

    /// 明确的 writer 拒绝和成功连接都是权威结论，先于下一次列表刷新反映到会话行；
    /// 没有锁目录可查的主机（Windows、SSH）也靠这里得到提示。
    func syncWriterHeldElsewhere(_ isHeld: Bool, sessionID: SessionID) {
        // 连接成功对每条会话都会走一遍，从未被标记的不必产生一次发布。
        guard isHeld || sessionsByID[sessionID]?.writerHeldElsewhere == true else {
            return
        }
        updateSession(sessionID) { $0.writerHeldElsewhere = isHeld }
    }

    /// 只识别 app-server 已知的单 writer 拒绝；其他 -32600（例如 no rollout found、
    /// 参数不兼容）仍沿原有错误与恢复路径处理，不能被这个 UX 映射吞掉。
    nonisolated static func isCodexActiveWriterConflict(_ message: String) -> Bool {
        guard message.contains("-32600") else {
            return false
        }
        let lowerMessage = message.lowercased()
        return lowerMessage.contains("already has an active writer")
            || lowerMessage.contains("external_thread_active")
            || (lowerMessage.contains("thread is active") && lowerMessage.contains("codex desktop"))
    }

    /// 控制命令的目标在远端已经不存在：thread / turn 被回收，或者该轮次已经结束。
    ///
    /// 本地不会再等到匹配的 turn/completed，所以复用同一条收敛路径，让 active turn、前台活动、
    /// 待办卡片和流式消息一起收口，而不是只清一个字段。只收敛运行态：对话历史、已发送消息和
    /// 待发送队列都不删除（gh-509）。
    ///
    /// `expectedTurnID` 是下发命令时针对的轮次。中断失败是**异步**投递的，回调到达时活跃轮次
    /// 可能已经正常结束、并被队列里的下一个轮次取代；此时若照常合成一次 turn/completed，
    /// 就会把仍在远端运行的新轮次误标为中断并清掉它的运行态（PR #517 评审）。
    /// 因此只有「当前活跃轮次仍是当初那个」才允许收敛；`nil` 表示命令以 thread 为目标，不限定轮次。
    func convergeStaleControlTarget(
        sessionID: SessionID,
        hostScope: HostScope,
        expectedTurnID: TurnID? = nil
    ) async {
        guard let turnID = sessionsByID[sessionID]?.activeTurnID else {
            // 没有活跃轮次时，只清理可能残留的停止提示。
            if statusMessage == L10n.text("ui.stopping_current_reply") {
                setStatusMessage(nil)
            }
            return
        }
        guard expectedTurnID == nil || expectedTurnID == turnID else { return }
        await applyRuntimeEvent(
            .turnCompleted(AgentEventMetadata(
                seq: nil,
                sessionID: sessionID,
                turnID: turnID,
                itemID: nil,
                messageID: nil,
                clientMessageID: nil,
                revision: nil,
                createdAt: nil,
                turnLifecycle: .interrupted
            )),
            lease: HostSessionLease(hostScope: hostScope, sessionID: sessionID)
        )
    }

    @discardableResult
    func terminateConnectionIfCredentialsInvalid(_ error: Error) -> Bool {
        guard appStore.acceptsCredentialInvalidation(error) else {
            return false
        }
        terminateConnection(.credentialsInvalid)
        return true
    }

    func terminateConnection(_ reason: ConnectionTerminationStatus) {
        // 认证失败是确定性终止态：保留 projects、sessions、选择和本地消息，只退役无法再使用的
        // 网络连接并取消重试。新凭据提交成功后 commitPreparedConnection 会显式解除该状态。
        connectionTermination = reason
        cancelRemoteSessionSearchRequestsPreservingResults()
        // AppStore 的同步观察者同时处理这里与预检直接报告的凭据失效。
        appStore.markCredentialsInvalid()
        appLifecycleSuspendedSessionID = nil
        networkSuspendedSessionID = nil
        clearResumingTurnWait()
        historyConfirmedInProgressTurnIDBySessionID.removeAll()
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
        cancelWebSocketReconnect(resetAttempts: true)
        webSocketConnectionGeneration += 1
        if let connectedSessionID {
            markDispatchingQueuedTurnsNeedsConfirmation(
                sessionID: connectedSessionID,
                message: L10n.text("ui.the_connection_credentials_have_expired_confirmation_is_required")
            )
        }
        stopAllQueuedSessionMonitoring()
        stopAllExternalLiveSync()
        let socket = webSocket
        webSocket = nil
        connectedSessionID = nil
        connectedHostScope = nil
        connectedCredentialFingerprint = nil
        runtimeEventFlushTasks.values.forEach { $0.cancel() }
        runtimeEventFlushTasks.removeAll(keepingCapacity: false)
        terminalStreamStore.removeAll(profileID: appStore.activeHostScope.profileID)
        socket?.disconnect()
        setWebSocketStatus(.terminated(reason))
        setErrorMessage(reason.message)
        setStatusMessage(reason.message, presentation: .silent)
    }

    func disconnectWebSocket(cancelReconnect: Bool = true) {
        webSocketStatusLease = nil
        if cancelReconnect {
            cancelWebSocketReconnect(resetAttempts: true)
        }
        var leasesToFlush = Set(runtimeEventFlushTasks.keys)
        if let connectedSessionID, let connectedHostScope {
            leasesToFlush.insert(HostSessionLease(
                hostScope: connectedHostScope,
                sessionID: connectedSessionID
            ))
        }
        for lease in leasesToFlush {
            runtimeEventFlushTasks[lease]?.cancel()
            runtimeEventFlushTasks[lease] = nil
            if lease.hostScope == appStore.activeHostScope {
                Task { [weak self] in
                    // 同一 HostScope 内手动切会话时保留最后一个合并窗口；跨主机/代次时明确丢弃。
                    await self?.flushRuntimeEvents(lease: lease)
                }
            } else {
                terminalStreamStore.removeAll(lease: lease)
            }
        }
        webSocketConnectionGeneration += 1
        let previousSessionID = connectedSessionID
        let socket = webSocket
        webSocket = nil
        connectedSessionID = nil
        connectedHostScope = nil
        connectedCredentialFingerprint = nil
        socket?.disconnect()
        if let previousSessionID {
            contextStore.clearLiveApprovals(parent: previousSessionID)
            markDispatchingQueuedTurnsNeedsConfirmation(
                sessionID: previousSessionID,
                message: L10n.text("ui.the_connection_has_been_interrupted_sending_results_requires")
            )
            conversationStore.markSendingUserMessagesUncertain(sessionID: previousSessionID)
        }
        pendingApprovalDecisionIDsBySessionID.removeAll()
        pendingSubagentDecisions.removeAll()
        pendingUserInputResponseIDsBySessionID.removeAll()
        pendingUserInputRequestsBySessionID.removeAll()
        setWebSocketStatus(.disconnected)
    }

    func isCurrentWebSocketConnection(
        sessionID: SessionID,
        generation: Int,
        hostScope: HostScope? = nil
    ) -> Bool {
        connectedSessionID == sessionID &&
            webSocketConnectionGeneration == generation &&
            (hostScope == nil || connectedHostScope == hostScope) &&
            (hostScope == nil || appStore.activeHostScope == hostScope)
    }

    func shouldAutoReconnectWebSocket(sessionID: SessionID) -> Bool {
        // 状态可能刚被瞬时 idle 误读降级，但 gateway 连接本身仍可重连。
        guard connectionTermination == nil,
              !awaitingDesktopRecovery(sessionID),
              !appStore.requiresRePairing,
              !isNetworkUnavailable,
              connectedSessionID == sessionID,
              connectedHostScope == appStore.activeHostScope,
              selectedSessionID == sessionID,
              sessionsByID[sessionID] != nil,
              appStore.isConfigured else {
            return false
        }
        return true
    }

    func scheduleWebSocketReconnect(sessionID: SessionID, reason: String) {
        // 终态不能被迟到的断线回调覆盖成普通失败，否则 UI 会丢失重新配对入口。
        if let termination = connectionTermination {
            setWebSocketStatus(.terminated(termination))
            setErrorMessage(termination.message)
            return
        }
        if appStore.requiresRePairing {
            let termination = ConnectionTerminationStatus.credentialsInvalid
            setWebSocketStatus(.terminated(termination))
            setErrorMessage(termination.message)
            return
        }
        guard selectedSessionID == sessionID,
              sessionsByID[sessionID] != nil else {
            setWebSocketStatus(.failed(reason))
            setErrorMessage(reason)
            return
        }
        guard !isNetworkUnavailable else {
            suspendWebSocketForNetworkLoss(sessionID: sessionID)
            setStatusMessage(L10n.text("ui.the_network_is_unavailable_and_will_automatically_reconnect_682354fa"), presentation: .silent)
            return
        }

        let attempt = webSocketReconnectAttemptBySessionID[sessionID, default: 0] + 1
        AppDiagnostics.record(
            stage: .reconnection,
            result: .scheduled,
            reason: .disconnected,
            correlation: diagnosticCorrelation(sessionID: sessionID)
        )
        webSocketReconnectTask?.cancel()
        webSocketReconnectGeneration &+= 1
        let reconnectGeneration = webSocketReconnectGeneration
        webSocketReconnectAttemptBySessionID[sessionID] = attempt
        let delay = webSocketReconnectDelayNanoseconds(attempt)
        setWebSocketStatus(.connecting)
        setErrorMessage(L10n.format("ui.websocket_disconnected_and_reconnecting_automatically_value", reason))
        setStatusMessage(L10n.format("ui.websocket_value_th_reconnection", attempt), presentation: .silent)
        let reconnectSleep = webSocketReconnectSleep
        let hostScope = appStore.activeHostScope

        // 重连任务只服务当前选中的会话；切项目/停止/返回列表都会取消它。
        webSocketReconnectTask = Task { [weak self] in
            defer {
                if self?.webSocketReconnectGeneration == reconnectGeneration {
                    self?.webSocketReconnectTask = nil
                }
            }
            if delay > 0 {
                do {
                    try await reconnectSleep(delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else {
                return
            }

            guard self?.appStore.activeHostScope == hostScope else { return }
            // 查询能力或快照时也保留任务引用，退后台与断网仍能接管尚未恢复的订阅。
            await self?.runScheduledWebSocketReconnect(
                sessionID: sessionID,
                attempt: attempt,
                reconnectGeneration: reconnectGeneration
            )
        }
    }

    func cancelWebSocketReconnect(resetAttempts: Bool) {
        webSocketReconnectTask?.cancel()
        webSocketReconnectTask = nil
        // attempt 在 reset 后可能复用同一个整数；单调租约确保已经越过 sleep 的旧任务
        // 也无法在切会话/连通后继续执行 preflight。
        webSocketReconnectGeneration &+= 1
        if resetAttempts {
            webSocketReconnectAttemptBySessionID.removeAll()
        }
    }

    func runScheduledWebSocketReconnect(
        sessionID: SessionID,
        attempt: Int,
        reconnectGeneration: UInt64
    ) async {
        let scope = ConnectionProbeScope(appStore)
        func canContinue() -> Bool {
            guard !Task.isCancelled, !isAppInBackground, !isNetworkUnavailable,
                  connectionTermination == nil, !appStore.requiresRePairing,
                  webSocketReconnectGeneration == reconnectGeneration,
                  webSocketReconnectAttemptBySessionID[sessionID] == attempt,
                  selectedSessionID == sessionID, sessionsByID[sessionID] != nil,
                  !hasRejectedSessionConnection(sessionID: sessionID),
                  scope.host == appStore.activeHostScope else { return false }
            // 旧 socket 退役会独立排重连。验证期间先保留包括 idle 在内的订阅意图，
            // 交给验明线路后的 resumeNetworkTraffic 取走，不能用另一条线路的凭据或回包。
            guard appStore.allowsAutomaticSessionTraffic else {
                if connectedSessionID == nil {
                    networkSuspendedSessionID = sessionID
                    setWebSocketStatus(.disconnected)
                }
                return false
            }
            return scope.canVerify(appStore)
        }
        guard canContinue() else { return }
        await refreshHostCapabilitiesIfApplicable()
        guard canContinue(), let currentSession = sessionsByID[sessionID] else { return }
        let refreshedSession = await refreshSessionSnapshotBeforeReconnect(
            sessionID: sessionID,
            reconnectGeneration: reconnectGeneration
        ) ?? currentSession
        guard canContinue() else { return }
        // 快照可能在上游刚恢复时把运行中的 turn 误读成 idle；不能据此一次性放弃重连。
        // 连接会在发送前由 gateway 按当前状态重新建立写入路径。
        connectWebSocket(refreshedSession, isReconnectAttempt: true, allowNonRunning: true)
    }

    func refreshSessionSnapshotBeforeReconnect(
        sessionID: SessionID,
        reconnectGeneration: UInt64
    ) async -> AgentSession? {
        let scope = ConnectionProbeScope(appStore)
        func isCurrent() -> Bool {
            !Task.isCancelled && !isAppInBackground && !isNetworkUnavailable
                && webSocketReconnectGeneration == reconnectGeneration && selectedSessionID == sessionID
                && scope.canVerify(appStore) && appStore.allowsAutomaticSessionTraffic
        }
        guard isCurrent(), let current = sessionsByID[sessionID] else { return nil }
        do {
            let client = try clientFactory()
            try await authorizeClaudeSessionBeforeReconnect(
                current,
                client: client,
                reconnectGeneration: reconnectGeneration
            )
            guard isCurrent() else { return nil }
            // 以 preflight 开始时刻判断短缓存，不能等 thread/read 返回后再算；弱网下 read
            // 自身可能跨过 4 秒 TTL，导致明明刚加载成功的首屏仍被重复下载。
            let hadRecentAppliedFullAtPreflightStart = hasRecentFullHistoryFirstPage(sessionID: sessionID)
            let response = try await client.session(id: sessionID, afterSeq: replayWatermark(for: sessionID))
            guard isCurrent() else { return nil }
            let refreshed = self.session(response.session, in: workspaceForSession(current))
            upsert(refreshed)
            if let recentOutput = response.recentOutput, !recentOutput.isEmpty {
                // 重连前只补诊断日志；结构化消息由 history 和 app-server event 补齐。
                logStore.append(recentOutput, sessionID: sessionID, seq: response.lastSeq)
            }
            // 重连前先刷新一次消息页，用 cursor/id/revision 合并可能错过的结构化消息。
            guard isCurrent() else { return nil }
            // 首屏刚完成后，底层事件订阅若短暂结束，会在约 1 秒内进入 reconnect。
            // thread/read 更新 metadata signature 后普通 loadHistory 会绕过短缓存，造成同一
            // 10-turn 大页立刻再传一次。缓存窗内依赖 replay/resume；真正较长断线仍补拉历史。
            // 若 thread/read 期间旧连接才送达 A2UI 失效并清空已加载签名，仍须补拉历史重签卡片。
            if !hadRecentAppliedFullAtPreflightStart
                || historyLoadedSignatureBySessionID[sessionID] == nil
                || !hasLoadedFullHistorySnapshot(sessionID: sessionID) {
                await loadHistory(for: refreshed)
            }
            return refreshed
        } catch {
            guard isCurrent() else { return nil }
            if terminateConnectionIfCredentialsInvalid(error) {
                return nil
            }
            reportOperationFailure(error, presentation: .silent) { L10n.format("ui.snapshot_refresh_failed_before_reconnection_value", $0) }
            return current
        }
    }

    /// agentd 重启后 gateway 的内存授权会清空。Claude 旧会话必须先由当前连接的
    /// thread/list 返回，之后 thread/read 和 thread/resume 才能通过同一套能力校验。
    func authorizeClaudeSessionBeforeReconnect(
        _ session: AgentSession,
        client: SessionStoreAPIClient,
        reconnectGeneration: UInt64
    ) async throws {
        guard Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == "claude",
              let workspace = workspaceForSession(session) else {
            return
        }

        let read = beginIndependentSessionListRequest(
            for: workspace, hostScope: appStore.activeHostScope, runtimeProvider: "claude"
        )
        defer { pendingSessionListReads.remove(read) }
        let scope = ConnectionProbeScope(appStore)
        var cursor: String?
        var visitedCursors = Set<String>()
        while true {
            guard !Task.isCancelled, !isAppInBackground, !isNetworkUnavailable,
                  scope.canVerify(appStore), appStore.allowsAutomaticSessionTraffic else {
                throw CancellationError()
            }
            let page = try await client.sessionsPage(
                workspace: workspace,
                runtimeProvider: "claude",
                cursor: cursor,
                limit: 50,
                consistency: cursor == nil ? .authoritative : .fastIndexed
            )
            guard !Task.isCancelled,
                  webSocketReconnectGeneration == reconnectGeneration,
                  selectedSessionID == session.id,
                  read.key.hostScope == appStore.activeHostScope, read.canSeed(session.id),
                  connectionTermination == nil, !appStore.requiresRePairing else {
                throw CancellationError()
            }
            if let match = page.sessions.first(where: { $0.id == session.id }) {
                // 重连授权页也是新联机依据。仅恢复此条，不能把授权分页当作列表末页。
                if invalidatedSessionPreviewIDs.contains(session.id) {
                    guard !unavailableWorkspaceIDs.contains(workspace.id),
                          let current = workspacesByID[workspace.id],
                          standardizedSessionListPath(current.path) == read.key.workspacePath,
                          SessionIndexStore.isSession(match, inRuntime: "claude"),
                          match.cwdMissing != true, matchesSessionIndexDirectory(match.dir, current.path)
                    else { throw AgentAPIError.invalidResponse }
                    mergeSessionPage([self.session(match, in: current)])
                }
                return
            }
            guard page.hasMore else {
                throw AgentAPIError.invalidResponse
            }
            guard let nextCursor = page.nextCursor,
                  !nextCursor.isEmpty,
                  visitedCursors.insert(nextCursor).inserted else {
                throw AgentAPIError.invalidResponse
            }
            cursor = nextCursor
        }
    }

    func scheduleRuntimeEventFlush(lease: HostSessionLease, immediately: Bool = false) {
        // 一个 session 同时只能有一个“等待 flush”或“正在 drain”的 owner。
        // applyRuntimeEvent 会跨 actor await；仅靠 runtimeEventFlushTasks 不能覆盖那段重入窗口。
        guard !runtimeEventDrainingLeases.contains(lease) else { return }
        if let pending = runtimeEventFlushTasks[lease] {
            // 只提升一次。即使连续涌入大量关键事件，也不能反复重排已就绪的消费者。
            guard immediately, !pending.immediate else { return }
            pending.cancel()
        }
        let delay = immediately ? 0 : runtimeEventFlushDelayNanoseconds
        let task = Task { [weak self] in
            if delay > 0 {
                do {
                    try await Task.sleep(nanoseconds: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            // 主动排空可以取消等待任务，按时唤醒时则先移除自身，避免取消后续异步处理。
            self.runtimeEventFlushTasks[lease] = nil
            await self.flushRuntimeEvents(lease: lease)
        }
        runtimeEventFlushTasks[lease] = ScheduledRuntimeEventFlush(immediate: immediately, task: task)
    }

    func flushRuntimeEvents(lease: HostSessionLease) async {
        // 主动 flush（断线/终止）可以抢掉尚在 sleep 的合并任务，但不能和已经进入
        // applyRuntimeEvent 的消费者并发。MainActor 在 await 处可重入，所以消费权必须
        // 独立于 Task 句柄一直持有到 mailbox 真正排空。
        runtimeEventFlushTasks[lease]?.cancel()
        runtimeEventFlushTasks[lease] = nil
        guard runtimeEventDrainingLeases.insert(lease).inserted else {
            return
        }
        defer {
            runtimeEventDrainingLeases.remove(lease)
            confirmPendingCodexTakeover(afterDraining: lease)
        }

        while appStore.activeHostScope == lease.hostScope {
            let events = terminalStreamStore.drain(lease: lease)
            guard !events.isEmpty else {
                return
            }
            HostSwitchSignpost.event("runtime_event_mailbox_drained")
            await applyRuntimeEventBatch(events, lease: lease)
            // applyRuntimeEvent 的 await 窗口里到达的新事件不会另起消费者；
            // 回到这里继续 drain，保持同一 lease 的网络到达顺序与 Store 提交顺序一致。
        }
    }

    func applyRuntimeEvent(
        _ event: AgentEvent,
        lease: HostSessionLease,
        sendsNotification: Bool = true,
        isCurrentTransport: @MainActor () -> Bool = { true }
    ) async {
        guard appStore.activeHostScope == lease.hostScope, isCurrentTransport() else { return }
        if case .piBranchChanged(let id) = event {
            if id == lease.sessionID { piBranchChanged(sessionID: id) }
            return
        }
        if case .promptSuggestion = event {
            observeNativePromptSuggestion(event, lease: lease)
            return
        }
        guard let event = eventForSessionProjection(event, sessionID: lease.sessionID) else { return }
        let sessionID = lease.sessionID
        let replayAckSocket = replayBoundarySocket(for: event, fallbackSessionID: sessionID)
        defer {
            replayAckSocket?.acknowledgeAppliedEvent(event)
        }
        if let metadata = metadata(for: event) {
            recordEventWatermark(metadata, fallbackSessionID: sessionID)
        }
        if case .turnCompleted(let metadata) = event,
           shouldIgnoreStaleTurnCompletion(metadata, fallbackSessionID: sessionID) {
            // 历史回放可能晚于新 turn 到达。旧完成事件既不能把新 turn 标成 completed，
            // 也不能清掉或放行绑定到另一 turn 的本地队列。
            return
        }
        if shouldIgnoreResolvedWaitStateAfterTerminal(event, fallbackSessionID: sessionID) {
            // completion 已经清掉审批/补充输入。它之后迟到的 resolved 只属于旧 turn，
            // 不能再把 completed 会话写回 running；新 turn 会先由 turnStarted 建立 activeTurnID。
            return
        }
        observeNativePromptSuggestion(event, lease: lease)
        if case .turnCompleted(let metadata) = event {
            cancelTurnCompletionReconciliation(
                sessionID: metadata.sessionID ?? sessionID
            )
        } else if case .turnStarted(let metadata) = event {
            let id = metadata.sessionID ?? sessionID
            if let job = turnCompletionReconciliationJobsBySessionID[id],
               job.expectedTurnID != metadata.turnID {
                cancelTurnCompletionReconciliation(sessionID: id)
            }
        } else if case .error(_, let metadata) = event {
            cancelTurnCompletionReconciliation(
                sessionID: metadata.sessionID ?? sessionID
            )
        }
        recordRuntimeActivity(for: event, fallbackSessionID: sessionID)
        if case .permissionProfileUpdated(let profile, let metadata) = event {
            let id = metadata.sessionID ?? sessionID
            if let profile {
                activePermissionProfileBySessionID[id] = profile
            } else {
                activePermissionProfileBySessionID.removeValue(forKey: id)
            }
        }
        if case .collaborationModeUpdated(let mode, let metadata) = event {
            setActiveCollaborationMode(mode, for: metadata.sessionID ?? sessionID)
        }
        let runtimeNotification = runtimeNotification(for: event, fallbackSessionID: sessionID)
        // 电脑端持有方的状态变化先以会话快照落地（随后才是 sessionStatus），这里在快照落地前
        // 记下变化前的会话，落地后统一交由旁观态增量同步协调器处理（开始、增长、空闲与释放）。
        let previousSessionBeforeEvent: AgentSession? = {
            guard case .session(let session) = event else {
                return nil
            }
            return sessionsByID[session.id]
        }()
        let incomingSessionSyncState: (SessionID, ExternalSessionSyncState?)? = {
            guard case .session(let session) = event else {
                return nil
            }
            return (session.id, session.externalSyncState)
        }()
        HostSwitchSignpost.event("runtime_event_reducer_started")
        let output = await eventReducer.reduce(
            event,
            fallbackSessionID: sessionID,
            outputIdleClearDelay: foregroundOutputIdleClearDelay
        )
        HostSwitchSignpost.event("runtime_event_reducer_finished")
        guard appStore.activeHostScope == lease.hostScope, isCurrentTransport() else { return }
        // 订阅快照经 actor 返回时可能已失去目录依据。保留正文事件，不采纳失效的行及其附带状态。
        if output.upsertSessions.contains(where: { invalidatedSessionPreviewIDs.contains($0.id) }) { return }
        // reducer 的 actor 跳转期间可能已收到新轮次。落地前重新校验，确保旧完成
        // 既不会清新 activeTurnID，也不会单独把新轮次的状态覆写为 completed。
        if case .turnCompleted(let metadata) = event,
           shouldIgnoreStaleTurnCompletion(metadata, fallbackSessionID: sessionID) { return }
        // 诊断必须遵守与业务状态相同的 stale 过滤，否则旧完成事件会提前结束新 turn 的关联。
        // assistantDelta 是逐 token 热路径；首响应在 foreground activity 首次切换时记录。
        if case .assistantDelta = event {
            // no-op
        } else {
            recordRuntimeDiagnostic(event, fallbackSessionID: sessionID)
        }
        applyEventReducerOutput(output)
        HostSwitchSignpost.event("runtime_event_store_committed")
        noteAppReviewSignals(for: event, fallbackSessionID: sessionID)
        if let (eventSessionID, syncState) = incomingSessionSyncState,
           let updated = sessionsByID[eventSessionID] {
            handleExternalSessionStatusUpdate(
                sessionID: eventSessionID,
                previous: previousSessionBeforeEvent,
                updated: updated,
                syncState: syncState
            )
        }
        if case .turnCompleted(let metadata) = event {
            scheduleMissingAssistantReplyBackfillIfNeeded(
                turnMetadata: metadata,
                fallbackSessionID: sessionID,
                hostScope: lease.hostScope
            )
        }
        if case .messageCompleted(let message, let metadata) = event {
            scheduleTurnCompletionReconciliationIfNeeded(
                message: message,
                metadata: metadata,
                hostScope: lease.hostScope
            )
            if message.role == .user,
               let clientMessageID = metadata.clientMessageID {
                _ = handleServerQueueTurnStarted(
                    clientMessageID: clientMessageID,
                    sessionID: metadata.sessionID ?? sessionID,
                    turnID: metadata.turnID
                )
            }
        }
        if case .turnStarted(let metadata) = event {
            let id = metadata.sessionID ?? sessionID
            applyQueuedTurnStart(
                sessionID: id,
                clientMessageID: metadata.clientMessageID
            )
            if let turnID = metadata.turnID {
                let hasPendingServerQueueReceipt = serverQueueDeliveryActive(sessionID: id)
                    && queuedRunningTurnsBySessionID[id]?.contains(where: {
                        $0.dispatchState == .dispatching
                    }) == true
                if !hasPendingServerQueueReceipt {
                    queuedTurnAwaitingStartSessionIDs.remove(id)
                    queuedTurnBlockedCompletionIDBySessionID.removeValue(forKey: id)
                }
                queuedTurnStartedIDBySessionID[id] = turnID
                updateQueuedTurnBindings(sessionID: id, event: .started(turnID))
                stopQueuedSessionMonitoringIfIdle(sessionID: id)
            }
        }
        if case .turnCompleted(let metadata) = event {
            let id = metadata.sessionID ?? sessionID
            if let turn = metadata.turnID, metadata.turnLifecycle == .completed {
                saveNotificationReply(sessionID: id, completedTurn: turn)
            }
            if id == selectedSessionID,
               statusMessage == L10n.text("ui.stopping_current_reply") {
                setStatusMessage(nil)
            }
            if let projectID = sessionsByID[id]?.projectID {
                scheduleSessionListReconciliation(
                    projectID: projectID,
                    hostScope: lease.hostScope
                )
            }
            scheduleGitRefreshAfterTurnCompletion(
                sessionID: id,
                hostScope: lease.hostScope
            )
            if let completedTurnID = metadata.turnID {
                reconcileQueuedTurnsAfterTurnCompletion(
                    sessionID: id,
                    completedTurnID: completedTurnID
                )
            }
            scheduleDeferredFullHistoryReloadAfterTurnCompletion(sessionID: id)
        }
        guard appStore.activeHostScope == lease.hostScope, sendsNotification else { return }
        await scheduleRuntimeNotificationIfNeeded(
            runtimeNotification,
            hostScope: lease.hostScope
        )
    }

    func replayBoundarySocket(
        for event: AgentEvent,
        fallbackSessionID: SessionID
    ) -> (any SessionWebSocketClient)? {
        guard metadata(for: event)?.replayBoundarySequence != nil else { return nil }
        let sessionID = metadata(for: event)?.sessionID ?? fallbackSessionID
        if connectedSessionID == sessionID, let webSocket {
            return webSocket
        }
        if let queued = queuedSessionSockets[sessionID] {
            return queued
        }
        return relatedSessionSocketID == sessionID ? relatedSessionSocket : nil
    }

    func shouldIgnoreStaleTurnCompletion(
        _ metadata: AgentEventMetadata,
        fallbackSessionID: SessionID
    ) -> Bool {
        guard let completedTurnID = metadata.turnID else {
            return false
        }
        let sessionID = metadata.sessionID ?? fallbackSessionID
        if let activeTurnID = sessionsByID[sessionID]?.activeTurnID,
           activeTurnID != completedTurnID {
            return true
        }
        return false
    }

    func shouldIgnoreResolvedWaitStateAfterTerminal(
        _ event: AgentEvent,
        fallbackSessionID: SessionID
    ) -> Bool {
        let metadata: AgentEventMetadata
        switch event {
        case .approvalResolved(let value):
            metadata = value
        case .userInputResolved(let value, _):
            metadata = value
        default:
            return false
        }
        let sessionID = metadata.sessionID ?? fallbackSessionID
        guard locallyCompletedSessionIDs.contains(sessionID),
              sessionsByID[sessionID]?.activeTurnID == nil else {
            return false
        }
        return true
    }


    func scheduleSessionListReconciliation(
        projectID: String,
        hostScope: HostScope? = nil
    ) {
        let capturedHostScope = hostScope ?? appStore.activeHostScope
        sessionListReconciliationTasksByProjectID[projectID]?.cancel()
        sessionListReconciliationTasksByProjectID[projectID] = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: self.sessionListReconciliationDelayNanoseconds)
            } catch {
                return
            }
            guard self.appStore.activeHostScope == capturedHostScope else {
                return
            }
            await self.refreshSessions(
                forProjectID: projectID,
                showLoading: false,
                clearErrorOnSuccess: false,
                updateStatusMessage: false,
                reportErrorOnFailure: false,
                reuseRecent: false,
                activatesProject: false
            )
            guard self.appStore.activeHostScope == capturedHostScope else {
                return
            }
            self.sessionListReconciliationTasksByProjectID.removeValue(forKey: projectID)
        }
    }

    func scheduleRuntimeNotificationIfNeeded(
        _ notification: SessionRuntimeNotification?,
        hostScope: HostScope
    ) async {
        guard appStore.activeHostScope == hostScope else {
            return
        }
        guard let notification else {
            return
        }
        guard notification.kind != .approval && runtimeCompletionNotificationsEnabled else {
            return
        }
        let profileID = hostScope.profileID
        let deliveryKey = "\(profileID.utf8.count):\(profileID):\(notification.id)"
        guard !deliveredRuntimeNotificationIDs.contains(deliveryKey) else {
            return
        }
        deliveredRuntimeNotificationIDs.insert(deliveryKey)
        do {
            // 运行态通知不持久化：它只是实时提示，不应该在会话列表状态里留下“待处理任务”的假象。
            guard let session = sessionsByID[notification.sessionID] else {
                setStatusMessage(L10n.text("ui.notification_scheduling_failed_the_corresponding_session_cannot_be"), presentation: .silent)
                return
            }
            let route = SessionNotificationRoute.current(
                profileID: profileID,
                projectID: session.projectID,
                sessionID: session.id
            )
            try await sessionReminderScheduler.notify(notification, route: route)
        } catch {
            guard appStore.activeHostScope == hostScope else {
                return
            }
            reportOperationFailure(error, presentation: .silent) { L10n.format("ui.notification_scheduling_failed_value", $0) }
        }
    }

    func applyEventReducerOutput(_ output: EventReducerOutput) {
        if isPublishingEventReducerSessions {
            deferredEventReducerOutputs.append(output)
            return
        }
        let ownsSessionMutationBatch = beginEventReducerSessionMutationBatch()
        for session in output.upsertSessions {
            guard !invalidatedSessionPreviewIDs.contains(session.id) else { continue }
            // applyRuntimeEvent 已在归并前后核对主机和传输。Claude、AGY 和旧 Codex
            // 没有共享回执连接，当前订阅返回的真实行同样可以确认预览。普通本地 upsert 仍不确认。
            if isCachedPreviewSession(session.id) {
                guard let preview = sessionsByID[session.id],
                      canConfirmSessionPreview(session, replacing: preview) else { continue }
                if let connection = session.codexStateConnection {
                    guard appStore.activeRuntimeBundle?.codex.isCurrentReceiptConnection(connection) == true else { continue }
                }
                eventReducerSessionMutationBatch?.confirmedPreviewIDs.insert(session.id)
            }
            recordPiSnapshotIfNeeded(session)
            upsert(session)
        }
        for (id, status) in output.statusUpdates {
            updateSession(id) { item in
                item.status = status
            }
            if status == SessionStatus.completed.rawValue {
                // 完成时间由运行时随终态 session 快照带来；这里的 Store 时间可能是本地预览投影。
                markSessionLocallyCompleted(
                    id,
                    completedTurnIDs: [sessionsByID[id]?.activeTurnID, Self.clearedTurnID(in: output, sessionID: id)],
                    updatedAt: nil
                )
            } else if Self.isRunningStatus(status) {
                clearLocalCompletionMark(id)
            }
            if !Self.isRunningStatus(status) {
                clearRuntimeActivity(sessionID: id)
                clearResumingTurnWait(for: id)
            }
            contextStore.updateStatus(sessionID: id, status: status)
        }
        for mutation in output.activeTurnMutations {
            applyActiveTurnMutation(mutation)
        }
        for (id, approval) in output.pendingApprovalUpdates {
            if approval == nil {
                clearPendingApprovalDecisions(sessionID: id)
            }
            let previousID = sessionsByID[id]?.pendingApproval?.id
            var attributedApproval = approval
            updateSession(id) { item in
                if let approval {
                    attributedApproval = approval.attributed(
                        owningSessionID: approval.owningSessionID ?? id,
                        parentSessionID: approval.parentSessionID ?? item.parentThreadID,
                        nickname: approval.sourceSubagentNickname ?? item.agentNickname,
                        role: approval.sourceSubagentRole ?? item.agentRole
                    )
                    item.pendingApproval = attributedApproval
                } else {
                    item.pendingApproval = nil
                }
            }
            let session = sessionsByID[id]
            let parentID = attributedApproval?.parentSessionID
                ?? session?.parentThreadID
                ?? contextStore.context(for: id)?.parentThreadID
            if let parentID, !parentID.isEmpty, parentID != id {
                contextStore.setSubagentPendingApproval(
                    parentSessionID: parentID,
                    childSessionID: id,
                    approval: attributedApproval,
                    nickname: attributedApproval?.sourceSubagentNickname ?? session?.agentNickname,
                    role: attributedApproval?.sourceSubagentRole ?? session?.agentRole,
                    resolvedApprovalID: previousID
                )
            }
        }
        for (id, userInput) in output.pendingUserInputUpdates {
            if userInput == nil {
                clearPendingUserInputResponses(sessionID: id)
            }
            updateSession(id) { item in
                item.pendingUserInput = userInput
            }
        }
        for (context, fallbackSessionID) in output.contextUpdates {
            reconcileSubagentDecisions(context.subagents)
            applyLiveContext(context, fallbackSessionID: fallbackSessionID)
        }
        for (id, goal) in output.goalUpdates {
            if let goal {
                applyThreadGoal(goal, fallbackSessionID: id)
            } else {
                clearThreadGoal(sessionID: id)
            }
        }
        for id in output.pendingApprovalTaskClears {
            contextStore.clearPendingApprovalTasks(sessionID: id)
        }
        for (id, activity, delay) in output.foregroundUpdates {
            setForegroundActivity(activity, sessionID: id, autoClearAfter: delay)
        }
        for id in output.foregroundClears {
            clearForegroundActivity(sessionID: id)
        }
        for append in output.logAppends {
            logStore.append(append.text, sessionID: append.sessionID, seq: append.seq)
        }
        for mutation in output.messageMutations {
            applyMessageMutation(mutation)
        }
        // message mutation 可能通过 assistant preview 再次更新 session；必须等这里
        // 完成后才提交，确保整个 reducer output 只发布一次且前序 mutation 彼此可见。
        if ownsSessionMutationBatch {
            commitEventReducerSessionMutationBatch()
        }
        if let statusMessage = output.statusMessage {
            setStatusMessage(statusMessage)
        }
        if let errorMessage = output.errorMessage {
            setErrorMessage(errorMessage, presentation: output.errorPresentation)
        }
        if output.disconnectWebSocket {
            disconnectWebSocket()
        }
    }

    private func beginEventReducerSessionMutationBatch() -> Bool {
        // @Published 的同步订阅者可能在副作用阶段重入 applyEventReducerOutput。
        // 内层输出复用同一 working copy，但只有最外层拥有提交权，避免提前发布并清空外层批次。
        guard eventReducerSessionMutationBatch == nil else {
            return false
        }
        eventReducerSessionMutationBatch = EventReducerSessionMutationBatch(
            sessions: sessions
        )
        return true
    }

    private func commitEventReducerSessionMutationBatch() {
        guard let batch = eventReducerSessionMutationBatch else {
            return
        }
        // 先退出 batch，再赋值 canonical sessions，保证 didSet 走正常的唯一重建路径。
        eventReducerSessionMutationBatch = nil
        guard !batch.confirmedPreviewIDs.isEmpty || batch.sessions != sessions else {
            // 中间 mutation 最终抵消时保持 no-op：不发布，也不触发昂贵索引重建。
            return
        }
        isPublishingEventReducerSessions = true
        if batch.confirmedPreviewIDs.isEmpty {
            sessions = batch.sessions
        } else {
            commitLiveSessionIndex(batch.sessions, liveIDs: batch.confirmedPreviewIDs)
        }
        isPublishingEventReducerSessions = false
        // 订阅 sessions/didSet 派生状态时到达的 output 必须紧跟本次 canonical 提交，
        // 再继续当前 output 的 status/error/disconnect 副作用，保持同步观察顺序。
        drainDeferredEventReducerOutputs()
    }

    private func drainDeferredEventReducerOutputs() {
        guard !isDrainingDeferredEventReducerOutputs else {
            return
        }
        isDrainingDeferredEventReducerOutputs = true
        defer { isDrainingDeferredEventReducerOutputs = false }

        // 每轮整体取出，避免 removeFirst 的 O(n) 搬移；处理过程中再次排队的 output
        // 会在下一轮继续按到达顺序执行。
        while !deferredEventReducerOutputs.isEmpty {
            let outputs = deferredEventReducerOutputs
            deferredEventReducerOutputs.removeAll(keepingCapacity: true)
            for output in outputs {
                applyEventReducerOutput(output)
            }
        }
    }

    func applyActiveTurnMutation(_ mutation: EventReducerActiveTurnMutation) {
        switch mutation {
        case .set(let sessionID, let turnID):
            updateSession(sessionID) { item in
                guard item.isRunning else {
                    return
                }
                item.activeTurnID = turnID
            }
        case .clear(let sessionID, let completedTurnID):
            updateSession(sessionID) { item in
                // 完成事件可能延迟到达；带 turn id 时只清理对应的活跃回合，避免误伤随后开始的新回合。
                guard completedTurnID == nil || item.activeTurnID == nil || item.activeTurnID == completedTurnID else {
                    return
                }
                item.activeTurnID = nil
            }
        }
    }

    func applyMessageMutation(_ mutation: EventReducerMessageMutation) {
        switch mutation {
        case .turnLifecycle(let lifecycle, let metadata, let fallbackSessionID):
            conversationStore.updateTurnLifecycle(
                lifecycle,
                metadata: metadata,
                fallbackSessionID: fallbackSessionID
            )
        case .assistantDelta(let delta, let metadata, let fallbackSessionID):
            conversationStore.applyAssistantDelta(delta, metadata: metadata, fallbackSessionID: fallbackSessionID)
        case .completed(let message, let metadata, let fallbackSessionID):
            conversationStore.completeMessage(message, metadata: metadata, fallbackSessionID: fallbackSessionID)
            if message.role == .assistant {
                setSessionListProjection(
                    sessionID: metadata.sessionID ?? message.sessionID,
                    preview: message.content,
                    source: .localAssistant,
                    clientMessageID: nil
                )
            }
        case .system(let text, let sessionID, let kind, let metadata):
            conversationStore.appendSystem(text, sessionID: sessionID, kind: kind, metadata: metadata)
        case .resolveLatestPendingApproval(let sessionID):
            conversationStore.resolveLatestPendingApproval(sessionID: sessionID)
        case .resolveLatestPendingUserInput(let sessionID, let skipped):
            conversationStore.resolveLatestPendingUserInput(sessionID: sessionID, skipped: skipped)
        case .markCurrentAssistantCompleted(let metadata, let fallbackSessionID, let errorMessage):
            conversationStore.markCurrentAssistantCompleted(metadata: metadata, fallbackSessionID: fallbackSessionID, errorMessage: errorMessage)
        }
    }

    func metadata(for event: AgentEvent) -> AgentEventMetadata? {
        switch event {
        case .session, .piBranchChanged:
            return nil
        case .sessionRow(_, let metadata),
             .sessionStatus(_, let metadata),
             .sessionContext(_, let metadata),
             .permissionProfileUpdated(_, let metadata),
             .collaborationModeUpdated(_, let metadata),
             .goalUpdated(_, let metadata),
             .goalCleared(let metadata),
             .promptSuggestion(_, let metadata),
             .turnStarted(let metadata),
             .assistantDelta(_, let metadata),
             .messageCompleted(_, let metadata),
             .processItemCompleted(_, _, let metadata),
             .logDelta(_, let metadata),
             .diffUpdated(_, let metadata),
             .approvalRequest(_, let metadata),
             .approvalResolved(let metadata),
             .userInputRequest(_, let metadata),
             .userInputResolved(let metadata, _),
             .turnCompleted(let metadata),
             .warning(_, let metadata),
             .error(_, let metadata):
            return metadata
        case .unknown:
            return nil
        }
    }

    func runtimeNotification(for event: AgentEvent, fallbackSessionID: SessionID) -> SessionRuntimeNotification? {
        switch event {
        case .approvalRequest, .userInputRequest:
            // 待办只留在会话内，不能再排入本地通知队列。
            return nil
        case .turnCompleted(let metadata):
            let sessionID = metadata.sessionID ?? fallbackSessionID
            // 还有下一轮待发送时，这只是队列中的中间完成点，不应通知用户“会话已完成”。
            guard queuedRunningTurnsBySessionID[sessionID]?.isEmpty != false else {
                return nil
            }
            let token = metadata.turnID ?? metadata.messageID ?? metadata.seq.map(String.init) ?? "latest"
            let notification: (prefix: String, titleKey: String, kind: SessionRuntimeNotification.Kind)
            switch metadata.turnLifecycle {
            case .failed:
                notification = ("failed", "ui.session_failed", .failed)
            case .interrupted:
                notification = ("stopped", "ui.session_stopped", .interrupted)
            default:
                notification = ("completed", "ui.session_completed", .completed)
            }
            return SessionRuntimeNotification(
                id: "\(notification.prefix):\(sessionID):\(token)",
                sessionID: sessionID,
                title: L10n.text(notification.titleKey),
                body: sessionDisplayTitle(sessionID: sessionID),
                kind: notification.kind
            )
        // 带轮次终态的失败状态是从持久记录恢复的旧结局（Harness 冷开会话），这一轮的提醒
        // 已由实时 turnCompleted 负责；重开会话时再弹一次「会话失败」是误报（#861）。
        case .sessionStatus(let status, let metadata) where status == "failed" && metadata.turnLifecycle == nil:
            let sessionID = metadata.sessionID ?? fallbackSessionID
            let token = metadata.turnID ?? metadata.seq.map(String.init) ?? "latest"
            return SessionRuntimeNotification(
                id: "failed:\(sessionID):\(token)",
                sessionID: sessionID,
                title: L10n.text("ui.session_failed"),
                body: sessionDisplayTitle(sessionID: sessionID),
                kind: .failed
            )
        case .error(let payload, let metadata):
            let sessionID = metadata.sessionID ?? fallbackSessionID
            let isClaudeAuthenticationFailure = ClaudeAuthenticationRecovery.matches(payload)
            return SessionRuntimeNotification(
                id: "failed:\(sessionID):\(payload.message)",
                sessionID: sessionID,
                title: isClaudeAuthenticationFailure
                    ? ClaudeAuthenticationRecovery.title
                    : L10n.text("ui.session_error"),
                body: isClaudeAuthenticationFailure
                    ? ClaudeAuthenticationRecovery.recoveryMessage
                    : payload.message,
                kind: .failed
            )
        default:
            return nil
        }
    }

    func sessionDisplayTitle(sessionID: SessionID) -> String {
        if let title = sessionsByID[sessionID]?.title.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            return title
        }
        return L10n.text("ui.current_session")
    }

    func recordEventWatermark(_ metadata: AgentEventMetadata, fallbackSessionID: SessionID) {
        guard let seq = metadata.seq else {
            return
        }
        let sessionID = metadata.sessionID ?? fallbackSessionID
        if let last = lastSeenEventSeqBySessionID[sessionID], seq <= last {
            return
        }
        lastSeenEventSeqBySessionID[sessionID] = seq
    }

    func recordHistorySnapshotSeq(_ seq: EventSequence?, sessionID: SessionID) {
        guard let seq else {
            return
        }
        if let last = historySnapshotSeqBySessionID[sessionID], seq <= last {
            return
        }
        historySnapshotSeqBySessionID[sessionID] = seq
    }

    func recordRuntimeActivity(for event: AgentEvent, fallbackSessionID: SessionID) {
        let now = Date()
        switch event {
        case .turnStarted(let metadata):
            let sessionID = metadata.sessionID ?? fallbackSessionID
            recordRuntimeActivity(sessionID: sessionID, turnStartedAt: metadata.createdAt ?? now, activityAt: now)
            turnOutputTokensBySessionID[sessionID] = .started(
                turnID: metadata.turnID,
                previous: turnOutputTokensBySessionID[sessionID]
            )
        case .assistantDelta(_, let metadata),
             .messageCompleted(_, let metadata),
             .processItemCompleted(_, _, let metadata),
             .logDelta(_, let metadata),
             .diffUpdated(_, let metadata),
             .approvalRequest(_, let metadata),
             .approvalResolved(let metadata),
             .userInputRequest(_, let metadata),
             .userInputResolved(let metadata, _),
             .warning(_, let metadata):
            recordRuntimeActivity(sessionID: metadata.sessionID ?? fallbackSessionID, activityAt: now)
        case .turnCompleted(let metadata):
            clearRuntimeActivity(sessionID: metadata.sessionID ?? fallbackSessionID)
        case .sessionStatus(let status, let metadata):
            guard let sessionID = metadata.sessionID else {
                return
            }
            if Self.isRunningStatus(status), runtimeActivityBySessionID[sessionID] != nil {
                recordRuntimeActivity(sessionID: sessionID, activityAt: now)
            } else if !Self.isRunningStatus(status) {
                clearRuntimeActivity(sessionID: sessionID)
            }
        case .error(_, let metadata):
            clearRuntimeActivity(sessionID: metadata.sessionID ?? fallbackSessionID)
        case .session(let session):
            syncRuntimeActivity(with: session)
        case .sessionRow(let row, _):
            syncRuntimeActivity(with: AgentSession(row: row))
        case .sessionContext(let context, let metadata):
            guard let sample = context.tokenUsage else {
                return
            }
            let sessionID = metadata.sessionID ?? fallbackSessionID
            recordContextWindowUsage(sample, sessionID: sessionID)
            let next = TurnOutputTokenCounter.applying(
                sample,
                turnID: metadata.turnID,
                to: turnOutputTokensBySessionID[sessionID]
            )
            if turnOutputTokensBySessionID[sessionID] != next {
                turnOutputTokensBySessionID[sessionID] = next
            }
        case .permissionProfileUpdated, .collaborationModeUpdated,
             .goalUpdated, .goalCleared, .promptSuggestion, .piBranchChanged, .unknown:
            return
        }
    }

    func recordRuntimeActivity(
        sessionID: SessionID,
        turnStartedAt: Date? = nil,
        activityAt: Date
    ) {
        let existing = runtimeActivityBySessionID[sessionID]
        let resolvedStart = turnStartedAt ?? existing?.turnStartedAt ?? activityAt
        let next = RuntimeActivitySnapshot(turnStartedAt: resolvedStart, lastActivityAt: activityAt)
        if let existing, existing.turnStartedAt == resolvedStart {
            let elapsed = activityAt.timeIntervalSince(existing.lastActivityAt)
            // 流式事件可能几十毫秒一次。活动时间只用于“仍在运行”的视觉提示，
            // 合并短间隔更新可避免 Debug/-Onone 下反复刷新整棵 SessionStore 观察树。
            if elapsed >= 0, elapsed < 1 {
                return
            }
        }
        guard existing != next else {
            return
        }
        runtimeActivityBySessionID[sessionID] = next
    }

    func syncRuntimeActivity(with session: AgentSession) {
        guard session.isRunning else {
            clearRuntimeActivity(sessionID: session.id)
            return
        }
        guard session.activeTurnID != nil, runtimeActivityBySessionID[session.id] == nil else {
            return
        }
        let activityAt = session.updatedAt ?? Date()
        // 列表/快照只告诉我们“有活跃 turn”，不保证携带 turn 开始时间；
        // 这里用最近更新时间兜底，让用户至少能看到当前连接是否持续有事件。
        recordRuntimeActivity(sessionID: session.id, turnStartedAt: activityAt, activityAt: activityAt)
    }

    func clearRuntimeActivity(sessionID: SessionID) {
        clearResumingTurnWait(for: sessionID)
        guard runtimeActivityBySessionID[sessionID] != nil else {
            return
        }
        runtimeActivityBySessionID.removeValue(forKey: sessionID)
    }

    static func isRunningStatus(_ status: String?) -> Bool {
        switch status {
        case .some(SessionStatus.running.rawValue),
             .some(SessionStatus.waitingForApproval.rawValue),
             .some(SessionStatus.waitingForInput.rawValue):
            return true
        default:
            return false
        }
    }

    func isNoOpHistorySelection(_ session: AgentSession) -> Bool {
        // 历史会话的稳态是"已订阅事件 + 已加载缓存"；重复点选同一会话时不再重建连接、
        // 也不重复静默刷新（订阅本身会把新内容推进来）。
        selectedSessionID == session.id
            && selectedProjectID == session.projectID
            && !session.isRunning
            && conversationStore.hasLoadedHistory(sessionID: session.id)
            && errorMessage == nil
            && connectedSessionID == session.id
            && webSocket != nil
            && webSocketStatus == .connected
    }

    func setProjectsIfChanged(_ value: [AgentProject]) {
        guard projects != value else {
            return
        }
        projects = value
    }

    func setRecentWorkspacesIfChanged(_ value: [AgentWorkspace]) {
        guard recentWorkspaces != value else {
            return
        }
        recentWorkspaces = value
    }

    func setManagedWorktreesIfChanged(_ value: [WorktreeListItem]) {
        guard managedWorktrees != value else {
            return
        }
        managedWorktrees = value
    }

    func setSidebarProjectsIfChanged(_ value: [AgentProject]) {
        guard sidebarProjects != value else {
            return
        }
        sidebarProjects = value

        var byID: [String: AgentProject] = [:]
        byID.reserveCapacity(value.count)
        for project in value {
            byID[project.id] = project
        }
        sidebarProjectsByID = byID
        if let sessionWorkspaceIDs {
            setSessionWorkspaceIDs(sessionWorkspaceIDs)
        }
    }

    func reloadRecentWorkspaces() {
        applyRecentWorkspaceReconciliation(
            recentWorkspaceStore.loadReconciled(
                profileID: appStore.notificationRoutingProfileID,
                legacyEndpoint: appStore.endpoint,
                profiles: appStore.connectionProfiles
            )
        )
        reloadSessionListPreferences()
        reloadHistoryReadStates()
        reloadSessionControlStates()
        reloadSessionReminders()
    }

    /// 最近工作区合并后，所有仍在内存中的 workspace ID 引用必须在同一个 MainActor
    /// 事务里一起迁移。否则卡片虽然去重，当前选择、已加载会话或头像仍会留在旧 ID。
    func applyRecentWorkspaceReconciliation(
        _ reconciliation: RecentWorkspaceReconciliation
    ) {
        let replacements = reconciliation.replacedWorkspaceIDs
        let previousSessionWorkspaceIDs = sessionWorkspaceIDs.map {
            remappedWorkspaceIDs($0, replacements: replacements)
        }
        let previousSelectedProjectID = selectedProjectID.map {
            replacements[$0] ?? $0
        }
        let migratedExpandedProjectIDs = remappedWorkspaceIDs(
            expandedProjectIDs,
            replacements: replacements
        )
        let migratedShowingAllProjectIDs = remappedWorkspaceIDs(
            showingAllSessionProjectIDs,
            replacements: replacements
        )
        let migratedVisibleLimits = remappedWorkspaceValues(
            sessionVisibleLimitByProjectID,
            replacements: replacements
        )

        for (oldID, newID) in replacements.sorted(by: { $0.key < $1.key }) {
            let chainedOldIDs = workspaceIdentityReplacementByOldID.compactMap {
                existingOldID,
                existingNewID in
                existingNewID == oldID ? existingOldID : nil
            }
            for chainedOldID in chainedOldIDs {
                workspaceIdentityReplacementByOldID[chainedOldID] = newID
            }
            workspaceIdentityReplacementByOldID[oldID] = newID
            workspaceAppearanceStore.migrateProjectIdentity(
                profileID: appStore.notificationRoutingProfileID,
                from: oldID,
                to: newID
            )
        }

        setRecentWorkspacesIfChanged(reconciliation.workspaces)
        guard !replacements.isEmpty else {
            return
        }

        setSelectedProjectID(previousSelectedProjectID)
        setExpandedProjectIDs(migratedExpandedProjectIDs)
        setShowingAllSessionProjectIDs(migratedShowingAllProjectIDs)
        sessionVisibleLimitByProjectID = migratedVisibleLimits.filter {
            migratedShowingAllProjectIDs.contains($0.key)
        }
        setSessionWorkspaceIDs(previousSessionWorkspaceIDs)

        unavailableWorkspaceIDs = remappedWorkspaceIDs(
            unavailableWorkspaceIDs,
            replacements: replacements
        )
        sessionPageCursorByProjectID = remappedWorkspaceValues(
            sessionPageCursorByProjectID,
            replacements: replacements
        )
        sessionHasMoreByProjectID = remappedWorkspaceValues(
            sessionHasMoreByProjectID,
            replacements: replacements
        )
        sessionProjectsWithAdditionalPages = remappedWorkspaceIDs(
            sessionProjectsWithAdditionalPages,
            replacements: replacements
        )

        // 旧 identity 下正在进行的列表请求不能改名后继续回写；取消并丢弃即可，
        // 随后的显式 open/refresh 会针对保留 ID 建立新请求。
        for oldID in replacements.keys {
            sessionPageRequestTokenByProjectID.removeValue(forKey: oldID)
            sessionPageLoadingTokenByProjectID.removeValue(forKey: oldID)
            sessionFirstPageLoadingConsistencyByProjectID.removeValue(forKey: oldID)
            sessionFirstPageWaiterCountByProjectID.removeValue(forKey: oldID)
            sessionListReconciliationTasksByProjectID.removeValue(forKey: oldID)?.cancel()
        }
        let obsoleteFirstPageRequestKeys = sessionListFirstPageInFlightByKey.keys.filter {
            replacements[$0.workspaceID] != nil
        }
        for key in obsoleteFirstPageRequestKeys {
            sessionListFirstPageInFlightByKey[key]?.task.cancel()
            sessionListFirstPageInFlightByKey.removeValue(forKey: key)
        }
        sessionListFirstPageCacheByKey = sessionListFirstPageCacheByKey.filter {
            replacements[$0.key.workspaceID] == nil
        }
        let retainedWorkspaceCompletions = workspaceSessionFirstPageCompletionByKey.filter {
            replacements[$0.key.workspaceID] == nil
        }
        if retainedWorkspaceCompletions != workspaceSessionFirstPageCompletionByKey {
            workspaceSessionFirstPageCompletionByKey = retainedWorkspaceCompletions
        }
        observedWorkspaceSessionFirstPageAdvancedPagesByKey = observedWorkspaceSessionFirstPageAdvancedPagesByKey.filter {
            replacements[$0.key.workspaceID] == nil
        }

        let workspacesByID = Dictionary(
            uniqueKeysWithValues: reconciliation.workspaces.map { ($0.id, $0) }
        )
        let migratedSessions = sessions.map { item in
            guard let newID = replacements[item.projectID],
                  let workspace = workspacesByID[newID] else {
                return item
            }
            return session(item, in: workspace)
        }
        if migratedSessions != sessions {
            sessions = migratedSessions
        }

        let migratedRemoteSessions = remoteSessionSearchResults.map { item in
            guard let newID = replacements[item.projectID],
                  let workspace = workspacesByID[newID] else {
                return item
            }
            return session(item, in: workspace)
        }
        if migratedRemoteSessions != remoteSessionSearchResults {
            remoteSessionSearchResults = migratedRemoteSessions
        }

        missingRunningSessionStateByID = missingRunningSessionStateByID.mapValues { state in
            MissingRunningSessionState(
                projectID: replacements[state.projectID] ?? state.projectID,
                consecutiveRefreshMisses: state.consecutiveRefreshMisses
            )
        }
    }

    func retainedWorkspaceID(for workspaceID: String) -> String {
        workspaceIdentityReplacementByOldID[workspaceID] ?? workspaceID
    }

    func reloadSessionListPreferences() {
        let preferences = sessionListPreferenceStore.load(
            profileID: appStore.notificationRoutingProfileID,
            legacyEndpoint: appStore.endpoint,
            profiles: appStore.connectionProfiles
        )
        // 冷启动升级时 recent workspace 会先完成去重，筛选偏好随后才读取。
        // 在校验有效 ID 前先迁移，否则旧 ID 会被误判为已删除并静默丢失。
        let migratedSessionWorkspaceIDs = preferences.sessionWorkspaceIDs.map { workspaceIDs in
            Set(workspaceIDs.map(retainedWorkspaceID))
        }
        let loadedSessionWorkspaceIDs = normalizedSessionWorkspaceIDs(migratedSessionWorkspaceIDs)
        guard pinnedSessionIDs != preferences.pinnedSessionIDs
            || archivedSessionIDs != preferences.archivedSessionIDs
            || sessionWorkspaceIDs != loadedSessionWorkspaceIDs
        else {
            return
        }
        pinnedSessionIDs = preferences.pinnedSessionIDs
        archivedSessionIDs = preferences.archivedSessionIDs
        sessionWorkspaceIDs = loadedSessionWorkspaceIDs
        if loadedSessionWorkspaceIDs != preferences.sessionWorkspaceIDs {
            saveSessionListPreferences()
        }
        rebuildSessionIndexes(trigger: "preferences_reload")
    }

    func saveSessionListPreferences() {
        let profileID = appStore.notificationRoutingProfileID
        sessionListPreferenceStore.save(committedSessionListPreferences(profileID: profileID), profileID: profileID)
    }

    func committedSessionListPreferences(profileID: String) -> SessionListPreferences {
        var preferences = SessionListPreferences(
            pinnedSessionIDs: pinnedSessionIDs,
            archivedSessionIDs: archivedSessionIDs,
            sessionWorkspaceIDs: sessionWorkspaceIDs
        )
        // 远端归档在内存中先乐观展示，但磁盘只能保存服务端已确认状态。
        // 这里逐个还原当前 Profile 的 pending 快照，避免其他偏好保存把乐观值泄漏到重启状态。
        for (key, mutation) in sessionArchiveMutationsByKey where key.profileID == profileID {
            if mutation.before.isPinned {
                preferences.pinnedSessionIDs.insert(key.sessionID)
            } else {
                preferences.pinnedSessionIDs.remove(key.sessionID)
            }
            if mutation.before.isArchived {
                preferences.archivedSessionIDs.insert(key.sessionID)
            } else {
                preferences.archivedSessionIDs.remove(key.sessionID)
            }
        }
        return preferences
    }

    func reloadHistoryReadStates() {
        let loaded = sessionHistoryReadStateStore.load(
            profileID: appStore.notificationRoutingProfileID,
            legacyEndpoint: appStore.endpoint,
            profiles: appStore.connectionProfiles
        )
        if historyReadStateBySessionID != loaded {
            historyReadStateBySessionID = loaded
        }
        synchronizeHistoryReadStates()
    }

    /// 把会话快照归并到本机已读水位。初次见到的旧历史直接建立已读基线，避免升级后
    /// 所有旧会话一起亮点；只有观察到运行结束或稳定完成版本前进时才产生未读。
    func synchronizeHistoryReadStates(releasedDesktopEnd: (id: SessionID, turnID: TurnID)? = nil) {
        #if DEBUG
        historyReadSyncCountForTesting += 1
        #endif
        var next = historyReadStateBySessionID
        var didChange = false
        // 同一份 sessions 快照里的完成共享观察时间，避免循环顺序制造虚假的先后关系。
        lazy var snapshotCompletionObservedAt = sessionListNow()

        for session in sessions where !session.isLocalDraft && !cachedPreviewSessionIDs.contains(session.id) {
            var state = next[session.id] ?? SessionHistoryReadState()
            let previousState = state

            // 释放探测已核对同一轮的终态，清除占用前列表行仍可能显示运行或等待复核。
            let releasedTurn = releasedDesktopEnd?.id == session.id ? releasedDesktopEnd?.turnID : nil
            if session.desktopTurn == .unknown, releasedTurn == nil { continue }
            if session.blocksHistoryRead, releasedTurn == nil {
                state.observedRunning = true
                // 新一轮运行开始后，上一轮“刚完成”立即失效；终态快照不完整时也不能让旧时间重新泄漏。
                state.completionObservedAt = nil
                state.pendingExternalTurn = nil
                if case let .running(turnID) = session.desktopTurn {
                    state.pendingExternalTurn = true
                    state.pendingTurnID = turnID
                } else if let activeTurnID = normalizedCompletionTurnID(session.activeTurnID) {
                    state.pendingTurnID = activeTurnID
                }
            } else {
                let readOnSelection = readsHistoryOnSelection(session)
                let desktopEnd = releasedTurn ?? session.completedDesktopTurnID
                // 列表可能先带回下一轮的时间，仍沿用上次探测的终态。保留上轮水位，
                // 以便下一次直接释放占用而没探测到新终态时，仍能比较到这次进展。
                if let desktopEnd, desktopEnd == state.latestCompletion?.turnID,
                   !state.observedRunning, releasedTurn == nil {
                    continue
                }
                let completedAfterObservedRunning = state.observedRunning
                    && (state.pendingExternalTurn != true || (desktopEnd != nil && desktopEnd == state.pendingTurnID))
                let version = SessionCompletionVersion(
                    session: session,
                    completedTurnID: completedAfterObservedRunning ? state.pendingTurnID : desktopEnd
                )
                guard version.hasStableSignal else {
                    continue
                }

                if let latest = state.latestCompletion {
                    let isSameCompletion = latest.representsSameCompletion(as: version)
                    // 没观察到运行、时间也没前进（#653 升级后 Mac 端把 mtime 纠正回真实对话时间）时
                    // 按同一次完成归并：沿用已读与手动未读；纠正后不晚于已读水位的也算已读。
                    let isBackdated = !isSameCompletion
                        && !completedAfterObservedRunning
                        && version.hasNoNewActivity(since: latest)
                    if isSameCompletion || isBackdated {
                        let wasRead = state.readCompletion.map { read in
                            read.representsSameCompletion(as: latest)
                                || (isBackdated && version.hasNoNewActivity(since: read))
                        } == true
                        let wasManuallyUnread = state.manualUnreadCompletion?
                            .representsSameCompletion(as: latest) == true
                        let merged = latest.merging(version)
                        state.latestCompletion = merged
                        if wasManuallyUnread {
                            state.manualUnreadCompletion = merged
                            state.readCompletion = nil
                        } else if readOnSelection || wasRead {
                            state.readCompletion = merged
                        }
                        if completedAfterObservedRunning {
                            // running → terminal 本身就是可靠完成事件；即使轻量快照尚未推进版本字段，
                            // 也只在这次转换上记录一次，不让后续普通轮询刷新时间。
                            state.completionObservedAt = snapshotCompletionObservedAt
                        }
                    } else {
                        state.latestCompletion = version
                        state.manualUnreadCompletion = nil
                        // 冷启动或离线期间只能确认“版本不同”，无法确认它刚刚完成；
                        // 没观察到运行态就明确清空，避免把旧结果放进刚完成。
                        state.completionObservedAt = completedAfterObservedRunning
                            ? snapshotCompletionObservedAt
                            : nil
                        if readOnSelection {
                            state.readCompletion = version
                        }
                    }
                } else {
                    state.latestCompletion = version
                    state.manualUnreadCompletion = nil
                    // 旧历史首次进入索引时视为已读；从已观察运行态进入终态才是新结果。
                    state.completionObservedAt = completedAfterObservedRunning
                        ? snapshotCompletionObservedAt
                        : nil
                    if !completedAfterObservedRunning || readOnSelection {
                        state.readCompletion = version
                    }
                }
                state.observedRunning = false
                state.pendingTurnID = nil
                state.pendingExternalTurn = nil
            }

            if state != previousState {
                next[session.id] = state
                didChange = true
            }
        }

        if didChange {
            historyReadStateBySessionID = next
            sessionHistoryReadStateStore.save(
                next,
                profileID: appStore.notificationRoutingProfileID
            )
        }
        publishHistoryIndicators(from: next)
    }

    func readsHistoryOnSelection(_ session: AgentSession) -> Bool {
        selectedSessionID == session.id && session.codexStateConnection == nil
            && !isCachedPreviewSession(session.id)
            && notificationNavigation.reading == nil && deferredNotificationRead?.lease != currentSelectionLease()
    }

    func isHistorySessionUnread(_ session: AgentSession) -> Bool {
        !session.blocksHistoryRead && unreadHistorySessionIDs.contains(session.id)
    }

    func canChangeHistoryReadState(_ session: AgentSession) -> Bool {
        guard !session.blocksHistoryRead,
              !session.defersDesktopReceipt(historyReadStateBySessionID[session.id]) else { return false }
        if let receipt = session.codexReceipt {
            return receipt.connectionID == session.codexStateConnection && session.allowsDirectInput
        }
        return historyReadStateBySessionID[session.id]?.latestCompletion != nil
    }

    func markHistorySessionRead(_ sessionID: SessionID) {
        guard let session = sessionsByID[sessionID],
              !session.blocksHistoryRead, session.codexReceipt == nil else {
            return
        }
        synchronizeHistoryReadStates()
        guard var state = historyReadStateBySessionID[sessionID],
              let latest = state.latestCompletion,
              state.readCompletion?.representsSameCompletion(as: latest) != true else {
            return
        }
        if deferredNotificationRead?.lease.sessionID == sessionID { deferredNotificationRead = nil }
        // 主动读回只解除这次停留的本机标记，后续回复仍须经过可见性校验。
        if codexSessionSync.manualUnread[sessionID] == currentSelectionLease() {
            codexSessionSync.manualUnread[sessionID] = nil
        }
        state.readCompletion = latest
        state.manualUnreadCompletion = nil
        historyReadStateBySessionID[sessionID] = state
        sessionHistoryReadStateStore.save(
            historyReadStateBySessionID,
            profileID: appStore.notificationRoutingProfileID
        )
        publishHistoryIndicators(from: historyReadStateBySessionID)
    }

    /// “标为未读”回退的是持久化 completion 已读水位，而不是直接修改派生 Set。
    /// 因此后续刷新、重启和同一完成版本的重复快照都会保持未读语义。
    func markHistorySessionUnread(_ sessionID: SessionID) {
        guard let session = sessionsByID[sessionID],
              !session.blocksHistoryRead, session.codexReceipt == nil else {
            return
        }
        synchronizeHistoryReadStates()
        guard var state = historyReadStateBySessionID[sessionID],
              state.latestCompletion != nil,
              state.readCompletion != nil else {
            return
        }
        state.readCompletion = nil
        if selectedSessionID == sessionID, !readsHistoryOnSelection(session) {
            codexSessionSync.manualUnread[sessionID] = currentSelectionLease()
        }
        state.manualUnreadCompletion = state.latestCompletion
        historyReadStateBySessionID[sessionID] = state
        sessionHistoryReadStateStore.save(
            historyReadStateBySessionID,
            profileID: appStore.notificationRoutingProfileID
        )
        publishHistoryIndicators(from: historyReadStateBySessionID)
    }

    private func publishHistoryIndicators(from states: [SessionID: SessionHistoryReadState]) {
        // 用归并完成后的同一份水位生成两种标记，重复 ID 也以最终状态为准。
        var unread = Set<SessionID>()
        var completed: [SessionID: Date] = [:]
        for session in sessions where !session.blocksHistoryRead {
            let state = states[session.id]
            if session.defersDesktopReceipt(state) { continue }
            if session.codexReceipt?.unread ?? state?.isUnread ?? false { unread.insert(session.id) }
            if let date = state?.completionObservedAt { completed[session.id] = date }
        }
        setUnreadHistorySessionIDs(unread)
        setHistoryCompletionObservedAtBySessionID(completed)
    }

    private func normalizedCompletionTurnID(_ value: TurnID?) -> TurnID? {
        let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized?.isEmpty == false ? normalized : nil
    }

    func setSessionWorkspaceIDs(_ value: Set<String>?) {
        let normalized = normalizedSessionWorkspaceIDs(value)
        guard sessionWorkspaceIDs != normalized else {
            return
        }
        sessionWorkspaceIDs = normalized
        saveSessionListPreferences()
        rebuildProjectSessionListSnapshots()
        reconcileSelectedProjectAfterSessionWorkspaceChange()
    }

    func normalizedSessionWorkspaceIDs(_ value: Set<String>?) -> Set<String>? {
        let validProjectIDs = Set(sidebarProjects.map(\.id))
        guard let value else {
            return nil
        }
        // SessionStore 初始化时 recent workspaces 尚未加载；此时不能把持久化筛选当作
        // 无效 ID 清空。等工作区索引就绪后再做交集和“全选 = nil”归一化。
        guard !validProjectIDs.isEmpty else {
            return value.isEmpty ? nil : value
        }
        let selectedIDs = value.intersection(validProjectIDs)
        // 全选和默认显示全部是同一个语义，归一成 nil，避免 UI 出现多余的“恢复全部显示”按钮。
        return selectedIDs == validProjectIDs ? nil : selectedIDs
    }

    func reconcileSelectedProjectAfterSessionWorkspaceChange() {
        guard let selectedProjectID,
              !isWorkspaceShownInSessions(selectedProjectID),
              selectedSessionID == nil
        else {
            return
        }
        setSelectedProjectID(sessionSidebarProjects.first?.id)
        setSelectedSessionID(nil)
        disconnectWebSocket()
    }

    func reloadSessionControlStates() {
        let states = sessionControlStateStore.load(
            profileID: appStore.notificationRoutingProfileID,
            legacyEndpoint: appStore.endpoint,
            profiles: appStore.connectionProfiles
        )
        guard sessionControlStateByID != states else {
            return
        }
        sessionControlStateByID = states
    }

    func saveSessionControlStates() {
        sessionControlStateStore.save(
            sessionControlStateByID,
            profileID: appStore.notificationRoutingProfileID
        )
    }

    func setSessionControlState(_ state: SessionControlState, sessionID: SessionID) {
        guard sessionControlStateByID[sessionID] != state else {
            return
        }
        sessionControlStateByID[sessionID] = state
        saveSessionControlStates()
    }

    func reloadSessionReminders() {
        let loaded = sessionReminderStore.load(
            profileID: appStore.notificationRoutingProfileID,
            legacyEndpoint: appStore.endpoint,
            profiles: appStore.connectionProfiles
        )
        let now = sessionReminderNow()
        var reminders: [SessionID: SessionReminder] = [:]
        reminders.reserveCapacity(loaded.count)
        var expiredSessionIDs: [SessionID] = []
        for (sessionID, reminder) in loaded {
            if reminder.isDue(now: now) {
                expiredSessionIDs.append(sessionID)
            } else {
                reminders[sessionID] = reminder
            }
        }
        if reminders != loaded {
            // 提醒触发后只需在加载/回前台时收敛持久化状态；不为精确秒级 UI 增加后台 timer。
            sessionReminderStore.save(
                reminders,
                profileID: appStore.notificationRoutingProfileID
            )
            for sessionID in expiredSessionIDs {
                sessionReminderScheduler.cancel(
                    sessionID: sessionID,
                    profileID: appStore.notificationRoutingProfileID
                )
            }
        }
        guard sessionRemindersByID != reminders else {
            return
        }
        sessionRemindersByID = reminders
    }

    func saveSessionReminders() {
        sessionReminderStore.save(
            sessionRemindersByID,
            profileID: appStore.notificationRoutingProfileID
        )
    }

    func clearSessionReminders(forProjectID projectID: String) {
        let sessionIDs = sessions
            .filter { $0.projectID == projectID }
            .map(\.id)
        guard !sessionIDs.isEmpty else {
            return
        }
        for sessionID in sessionIDs {
            sessionRemindersByID.removeValue(forKey: sessionID)
            sessionReminderScheduler.cancel(
                sessionID: sessionID,
                profileID: appStore.notificationRoutingProfileID
            )
        }
        saveSessionReminders()
    }

    @discardableResult
    func rememberWorkspace(
        _ workspace: AgentWorkspace,
        equivalentPaths: [String] = [],
        prefersIncomingIdentity: Bool = true
    ) -> AgentWorkspace {
        let reconciliation = recentWorkspaceStore.upsertReconciled(
            workspace,
            profileID: appStore.notificationRoutingProfileID,
            equivalentPaths: equivalentPaths,
            prefersIncomingIdentity: prefersIncomingIdentity
        )
        applyRecentWorkspaceReconciliation(reconciliation)

        let matchingPaths = Set(
            ([workspace.path] + equivalentPaths)
                .map(WorkspacePathIdentity.normalizedPath)
        )
        return reconciliation.workspaces.first {
            $0.id == workspace.id
                || matchingPaths.contains(WorkspacePathIdentity.normalizedPath($0.path))
        } ?? workspace
    }

    func upsertManagedWorktree(_ item: WorktreeListItem) {
        var next = managedWorktrees.filter { $0.id != item.id }
        next.insert(item, at: 0)
        setManagedWorktreesIfChanged(next)
    }

    func normalizedWorktreeCleanupPath(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    func forgetManagedWorktreeAfterDeletion(_ workspace: AgentWorkspace) {
        forgetWorkspaceAfterWorktreeDeletion(workspace)
        gitStatusByPath.removeValue(forKey: workspace.path)
        gitStatusErrorByPath.removeValue(forKey: workspace.path)
        workspaceGitSummaryByPath.removeValue(forKey: workspace.path)
        workspaceGitSummaryUpdatedAtByPath.removeValue(forKey: workspace.path)
        refreshingWorkspaceGitSummaryPaths.remove(workspace.path)
        gitActionErrorByPath.removeValue(forKey: workspace.path)
        commandActionsByPath.removeValue(forKey: workspace.path)
        commandActionErrorByPath.removeValue(forKey: workspace.path)
        commandActionResultByPath.removeValue(forKey: workspace.path)
        commandActionHistoryByPath.removeValue(forKey: workspace.path)
        queuedCommandActionRuns.removeAll { $0.path == workspace.path }
        queuedCommandActionIDsByPath.removeValue(forKey: workspace.path)
        worktreeBranchesByPath.removeValue(forKey: workspace.path)
        worktreeBranchErrorByPath.removeValue(forKey: workspace.path)
        pullRequestURLByPath.removeValue(forKey: workspace.path)
        pullRequestStatusByPath.removeValue(forKey: workspace.path)
        pullRequestStatusErrorByPath.removeValue(forKey: workspace.path)
    }

    func forgetWorkspaceAfterWorktreeDeletion(_ workspace: AgentWorkspace) {
        let project = workspace.project
        let next = recentWorkspaceStore.forget(
            id: project.id,
            profileID: appStore.notificationRoutingProfileID
        )
        setRecentWorkspacesIfChanged(next)
        removeExpandedProjectID(project.id)
        removeShowingAllSessionProjectID(project.id)
        sessionPageCursorByProjectID.removeValue(forKey: project.id)
        sessionHasMoreByProjectID.removeValue(forKey: project.id)
        sessionProjectsWithAdditionalPages.remove(project.id)
        sessionPageRequestTokenByProjectID.removeValue(forKey: project.id)
        sessionPageLoadingTokenByProjectID.removeValue(forKey: project.id)
        sessionFirstPageLoadingConsistencyByProjectID.removeValue(forKey: project.id)
        sessionFirstPageWaiterCountByProjectID.removeValue(forKey: project.id)
        let retainedWorkspaceCompletions = workspaceSessionFirstPageCompletionByKey.filter {
            $0.key.workspaceID != project.id
        }
        if retainedWorkspaceCompletions != workspaceSessionFirstPageCompletionByKey {
            workspaceSessionFirstPageCompletionByKey = retainedWorkspaceCompletions
        }
        observedWorkspaceSessionFirstPageAdvancedPagesByKey = observedWorkspaceSessionFirstPageAdvancedPagesByKey.filter {
            $0.key.workspaceID != project.id
        }
        clearSessionReminders(forProjectID: project.id)
        removeWorkspaceFromSessionIndexDiskCache(projectID: project.id)
        sessions = sessions.filter { $0.projectID != project.id }
        clearWorkspaceUnavailable(project.id)
        if selectedProjectID == project.id {
            _ = commitSelection(
                projectID: nil,
                sessionID: nil,
                reason: .invalidation
            )
            disconnectWebSocket()
        }
    }

    func ensureWorkspace(for project: AgentProject) -> AgentWorkspace {
        if let workspace = workspacesByID[project.id] {
            return workspace
        }
        let workspace = AgentWorkspace(project: project)
        return rememberWorkspace(workspace, prefersIncomingIdentity: false)
    }

    func ensureWorkspaceForKnownProjectID(_ projectID: String) -> AgentWorkspace? {
        if let workspace = workspacesByID[projectID] {
            return workspace
        }
        if let project = sidebarProjectsByID[projectID] ?? projectsByID[projectID] {
            return ensureWorkspace(for: project)
        }
        return nil
    }

    enum WorkspaceAvailability {
        case available
        case unavailable(String)
        case indeterminate
    }

    // 会话加载失败时，用 resolve 复核这个工作区到底是“真没了”还是“暂时连不上”：
    // - resolve 成功 → 路径仍在 allowlist 内，原失败多半是网关冷启动等瞬时问题。
    // - resolve 返回 4xx → agentd 明确判定路径不可用（被删 / 掉出 allowlist）。
    // - resolve 抛传输层错误（连不上 agentd） → 无法判定，按瞬时处理，不冤枉标记。
    func evaluateWorkspaceAvailability(_ workspace: AgentWorkspace) async -> WorkspaceAvailability {
        do {
            let client = try workspaceHostClientFactory()
            _ = try await client.resolveWorkspace(path: workspace.path)
            return .available
        } catch let error as AgentAPIError {
            if case let .server(status, _) = error, (400..<500).contains(status) {
                return .unavailable(L10n.format("ui.value_is_no_longer_allowed_or_has_been", workspace.name))
            }
            return .indeterminate
        } catch {
            return .indeterminate
        }
    }

    func handleWorkspaceLoadFailure(
        workspace: AgentWorkspace,
        error: Error,
        runtime: String? = nil,
        consistency: SessionListConsistency = .fastIndexed,
        reportForeground: Bool = true,
        canApplyAfterAvailabilityCheck: () -> Bool = { true }
    ) async {
        // 页面生命周期、凭据后台挂起和旧 host waiter 的取消都不是工作区故障；
        // 这里必须先静默收口，不能二次 resolve 后把 Swift.CancellationError 写入全局错误。
        guard !isCancellationError(error) else {
            return
        }
        if terminateConnectionIfCredentialsInvalid(error) {
            return
        }
        // 网关已明确指向 AGY 适配器，目录和其余助手仍可用。
        if CodexAppServerConnectionError.isAgyAdapterFailure(error) { return }
        if let policyFailure = sessionListPolicyFailure(from: error) {
            // 在底层请求失败时已登记一次截止时间，合并请求的各个等待者不重复延长。
            let message = L10n.plural(
                "ui.session_list_retry_seconds_count",
                count: policyFailure.retryAfterSeconds
            )
            guard reportForeground else { return }
            if sessions(forProjectID: workspace.id).isEmpty {
                // 首屏还没有可展示数据时保留一个友好错误标记，让 bootstrap 按 cooldown 继续自愈。
                setStatusMessage(message, presentation: .silent)
                setErrorMessage(message, origin: .connectionProbe)
            } else {
                // 已有列表时继续展示旧数据，同时给出准确等待时间；不能让旧缓存看起来像已刷新成功。
                setStatusMessage(message)
                setErrorMessage(nil)
            }
            if let runtime, !isConnectionWarmUpActive || !sessions(forProjectID: workspace.id).isEmpty {
                scheduleSessionListRecovery(
                    workspace: workspace, runtime: runtime, consistency: consistency,
                    message: message, failure: policyFailure
                )
            }
            return
        }
        // 复查可能迟于切机、同 ID 目录迁移或下一次首屏。旧 4xx 不能清掉新目录的缓存。
        let host = appStore.activeHostScope
        let generation = appStore.connectionGeneration
        let request = sessionPageRequestTokenByProjectID[workspace.id]
        let availability = await evaluateWorkspaceAvailability(workspace)
        guard !Task.isCancelled, appStore.connectionGeneration == generation,
              isCurrentWorkspaceIdentity(workspace, hostScope: host),
              sessionPageRequestTokenByProjectID[workspace.id] == request,
              canApplyAfterAvailabilityCheck() else { return }
        switch availability {
        case .unavailable(let message):
            markWorkspaceUnavailable(workspace.id)
            // 明确的不可用态：清掉全局错误，bootstrap 的退避重试不再死磕一个已失效的目录。
            if reportForeground {
                setErrorMessage(nil)
                setStatusMessage(message)
            }
        case .available, .indeterminate:
            clearWorkspaceUnavailable(workspace.id)
            if reportForeground {
                setErrorMessage(for: error, origin: .connectionProbe)
            }
        }
    }

    func markWorkspaceUnavailable(_ id: String) {
        if !unavailableWorkspaceIDs.contains(id) {
            unavailableWorkspaceIDs.insert(id)
        }
        handleWorkspaceMarkedUnavailableForSessionIndexCache(projectID: id)
    }

    func clearWorkspaceUnavailable(_ id: String) {
        guard unavailableWorkspaceIDs.contains(id) else {
            return
        }
        unavailableWorkspaceIDs.remove(id)
    }

    func sessionForExplicitSelection(_ item: AgentSession) -> AgentSession? {
        if let origin = item.sessionIndexPreviewOrigin {
            guard origin == sessionIndexPreviewOrigin else { return nil }
            return currentSessionMatchingPreview(item)
        }
        if invalidatedSessionPreviewIDs.contains(item.id) {
            return recoverSearchedPreview(item)
        }
        if let workspace = workspaceForSession(item) {
            let aligned = session(item, in: workspace)
            upsert(aligned)
            return aligned
        }
        if let project = sidebarProjectsByID[item.projectID] ?? projectsByID[item.projectID] {
            let workspace = ensureWorkspace(for: project)
            let aligned = session(item, in: workspace)
            upsert(aligned)
            return aligned
        }
        let aligned = alignSessionToKnownWorkspace(item)
        upsert(aligned)
        return aligned
    }

    func setExpandedProjectIDs(_ value: Set<String>) {
        guard expandedProjectIDs != value else {
            return
        }
        expandedProjectIDs = value
        rebuildProjectSessionListSnapshots()
    }

    func insertExpandedProjectID(_ value: String) {
        guard !expandedProjectIDs.contains(value) else {
            return
        }
        expandedProjectIDs.insert(value)
        rebuildProjectSessionListSnapshot(forProjectID: value)
    }

    func removeExpandedProjectID(_ value: String) {
        guard expandedProjectIDs.contains(value) else {
            return
        }
        expandedProjectIDs.remove(value)
        rebuildProjectSessionListSnapshot(forProjectID: value)
    }

    func revealProjectInSidebar(_ projectID: String) {
        // 选中历史会话、恢复前台或 create 成功后，只展开所属项目这一支。
        // snapshot 按项目增量重建，避免右侧高频会话内容变化时牵动整个侧栏列表。
        insertExpandedProjectID(projectID)
    }

    func setShowingAllSessionProjectIDs(_ value: Set<String>) {
        guard showingAllSessionProjectIDs != value else {
            return
        }
        showingAllSessionProjectIDs = value
        sessionVisibleLimitByProjectID = sessionVisibleLimitByProjectID.filter { value.contains($0.key) }
        rebuildProjectSessionListSnapshots()
    }

    func removeShowingAllSessionProjectID(_ value: String) {
        setSessionVisibleLimit(nil, forProjectID: value)
    }

    func sessionVisibleLimit(forProjectID projectID: String) -> Int {
        max(Self.sessionPreviewLimit, sessionVisibleLimitByProjectID[projectID] ?? Self.sessionPreviewLimit)
    }

    func setSessionVisibleLimit(_ limit: Int?, forProjectID projectID: String) {
        let normalized = limit.map { max(Self.sessionPreviewLimit, $0) }
        let current = sessionVisibleLimitByProjectID[projectID]
        let next = normalized.flatMap { $0 > Self.sessionPreviewLimit ? $0 : nil }
        guard current != next else {
            return
        }
        if let next {
            sessionVisibleLimitByProjectID[projectID] = next
            showingAllSessionProjectIDs.insert(projectID)
        } else {
            sessionVisibleLimitByProjectID.removeValue(forKey: projectID)
            showingAllSessionProjectIDs.remove(projectID)
        }
        rebuildProjectSessionListSnapshot(forProjectID: projectID)
    }

    func currentSelectionLease() -> SessionSelectionLease {
        SessionSelectionLease(
            hostScope: appStore.activeHostScope,
            generation: selectionGeneration,
            projectID: selectedProjectID,
            sessionID: selectedSessionID
        )
    }

    func isSelectionLeaseCurrent(_ lease: SessionSelectionLease) -> Bool {
        lease == currentSelectionLease()
    }

    /// 为“点击通知后加载”“创建 Worktree 后打开”等延迟导航预留一次意图。
    /// 后续任何用户选择都会推进代次，使旧请求完成时无法再提交导航。
    @discardableResult
    func reserveSelectionIntent() -> SessionSelectionLease {
        let previous = currentSelectionLease()
        selectionGeneration &+= 1
        let intent = currentSelectionLease()
        // 预留意图尚未离开当前页面。新目标补入索引或解析失败时，原页面的未读保护仍有效。
        if deferredNotificationRead?.lease == previous { deferredNotificationRead?.lease = intent }
        if let id = previous.sessionID, codexSessionSync.manualUnread[id] == previous {
            codexSessionSync.manualUnread[id] = intent
        }
        return intent
    }

    @discardableResult
    func commitSelection(
        projectID: String?,
        sessionID: SessionID?,
        reason: SessionSelectionCommit.Reason,
        ifCurrent lease: SessionSelectionLease? = nil
    ) -> SessionSelectionLease? {
        if let lease, !isSelectionLeaseCurrent(lease) {
            return nil
        }

        selectionGeneration &+= 1
        if selectedProjectID != projectID {
            selectedProjectID = projectID
        }
        if selectedSessionID != sessionID {
            selectedSessionID = sessionID
        } else {
            sessionVisitStartedAt = DispatchTime.now().uptimeNanoseconds
        }
        let committedLease = currentSelectionLease()
        deferredNotificationRead = reason == .notification && notificationNavigation.reading != nil ? (committedLease, nil) : nil
        lastSelectionCommit = SessionSelectionCommit(
            sequence: committedLease.generation,
            projectID: projectID,
            sessionID: sessionID,
            reason: reason
        )
        resumeMissingAssistantReplyBackfillIfNeeded()
        reconcileExternalLiveSyncForSelectedSession()
        return committedLease
    }

    /// optimistic/resume ID 只能替换自己持有的当前选择。数据迁移不依赖该结果，
    /// 因而用户已经切走时仍可完成后台归档，但不会抢回页面或 WebSocket。
    @discardableResult
    func replaceSelectionIfCurrent(
        from previousID: SessionID,
        to session: AgentSession,
        lease: SessionSelectionLease
    ) -> SessionSelectionLease? {
        guard isSelectionLeaseCurrent(lease),
              selectedSessionID == previousID else {
            return nil
        }
        guard previousID != session.id else {
            return lease
        }
        return commitSelection(
            projectID: session.projectID,
            sessionID: session.id,
            reason: .identityReplacement(previousID: previousID),
            ifCurrent: lease
        )
    }

    func setSelectedProjectID(_ value: String?) {
        guard selectedProjectID != value else {
            return
        }
        selectionGeneration &+= 1
        selectedProjectID = value
    }

    func setSelectedSessionID(_ value: SessionID?) {
        guard selectedSessionID != value else {
            return
        }
        selectionGeneration &+= 1
        selectedSessionID = value
        stopExternalLiveSync(exceptSessionID: value)
    }

    func setStatusMessage(_ value: String?, presentation: StatusFeedbackPresentation = .toast) {
        publishStatusFeedback(value, presentation: presentation)
        guard statusMessage != value else {
            return
        }
        statusMessage = value
    }

    enum SessionErrorOrigin: Equatable {
        /// 用户主动操作的结果，任何时候都必须让用户看见。
        case userAction
        /// 连接/列表探测的失败，预热窗口内仍会自动重试，还不是给用户的结论。
        case connectionProbe
        /// 电脑正在持有会话，能否继续发送由输入区的队列探测决定。
        case writerConflict
    }

    func setErrorMessage(
        _ value: String?,
        origin: SessionErrorOrigin = .userAction,
        sessionID: SessionID? = nil,
        presentation: UserFacingError? = nil
    ) {
        // active writer 既可能在连接阶段返回，也可能在已连接后的
        // thread/resume / turn/start 发送回调中返回。统一在用户错误出口映射，
        // 避免不同传输路径泄漏原始 -32600 协议错误。
        let activeWriterConflict = value.map(Self.isCodexActiveWriterConflict) == true
        if activeWriterConflict, let errorSessionID = sessionID ?? selectedSessionID {
            setActiveWriterConflict(true, sessionID: errorSessionID)
            if errorSessionID == selectedSessionID {
                reconcileExternalLiveSyncForSelectedSession()
            }
        }
        // 后台提交的业务错误属于原会话，不能借当前选择误禁用另一个会话或覆盖其提示。
        guard sessionID == nil || sessionID == selectedSessionID else { return }
        if value != nil { errorMessageRevision &+= 1 }
        let userFacingValue: String?
        if activeWriterConflict {
            userFacingValue = L10n.text("ui.codex_active_writer_conflict")
        } else {
            userFacingValue = value
        }
        // 来源要先于去重更新：同一条文案可能先由探测写入、随后由用户操作再次触发，
        // 此时它已经是用户在等的结果，不能继续按探测失败静默处理。
        // 只在值变化时写入，避免重复刷新清空错误时空发布 objectWillChange。
        let nextOrigin: SessionErrorOrigin = activeWriterConflict ? .writerConflict : (value == nil ? .userAction : origin)
        if errorMessageOrigin != nextOrigin { errorMessageOrigin = nextOrigin }
        let nextPresentation = resolvedErrorPresentation(
            for: userFacingValue, isActiveWriterConflict: activeWriterConflict, explicit: presentation
        )
        if errorPresentation != nextPresentation { errorPresentation = nextPresentation }
        guard errorMessage != userFacingValue else {
            return
        }
        errorMessage = userFacingValue
    }

    func setWebSocketStatus(_ value: WebSocketStatus) {
        guard webSocketStatus != value else {
            return
        }
        webSocketStatus = value
    }

    func clearConnectionData() {
        // 主机已经切换，旧发送 lease 的常规清理不会再更新页面；在退役边界释放其 loading。
        if sessionCreationLoadingLease != nil {
            sessionCreationLoadingLease = nil
            isLoading = false
        }
        invalidateCarStatusHostObservation()
        controlledGlobalDiscoveryUnavailable = false
        controlledGlobalSessionIDs = []
        stopRelatedSessionObservation()
        networkRecoveryTask?.cancel()
        networkRecoveryTask = nil
        networkSuspendedSessionID = nil
        appLifecycleSuspendedSessionID = nil
        clearResumingTurnWait()
        historyConfirmedInProgressTurnIDBySessionID.removeAll()
        sessionSearchTask?.cancel()
        sessionSearchTask = nil
        sessionSearchGeneration &+= 1
        resetRemoteSessionSearchState()
        // 搜索词属于当前 Mac 的浏览上下文；切换 endpoint 后直接清空，避免新 Mac 展示旧查询却未发首屏请求。
        // didSet 会再次同步失效代次，但空查询只 reset，不会启动异步搜索。
        if !sessionSearchQuery.isEmpty {
            sessionSearchQuery = ""
        }
        // endpoint 切换后 session/project ID 可能重复；旧 Mac 的草稿不能恢复到新连接。
        clearFileUploadsForConnectionChange()
        desktopRecovery = nil
        desktopHandoffInFlight = nil
        writerConflictRetryLease = nil
        desktopQueueVerifiedHostScopes.removeAll()
        desktopProgressCheckIDs.removeAll()
        desktopQueues.removeAll()
        composerDraftCache.removeAll()
        invalidateNativePromptSuggestion()
        composerModelSelectionCache.removeAll()
        composerPermissionSelectionCache.removeAll()
        composerSendModeCache.removeAll()
        composerDeliverySelectionCache.clear()
        stopAllQueuedSessionMonitoring()
        cancelAllTurnCompletionReconciliations()
        rejectedSessionConnectionLeases.removeAll()
        cancelAllMissingAssistantReplyBackfills()
        stopAllExternalLiveSync()
        queuedRunningTurnsBySessionID.removeAll()
        pendingPermissionTurnBoundariesBySessionID.removeAll()
        permissionTurnRetryRequirementsByClientMessageID.removeAll()
        latestSatisfiedPermissionTurnBoundary = nil
        queuedTurnStartedIDBySessionID.removeAll()
        queuedTurnAwaitingStartSessionIDs.removeAll()
        queuedTurnBlockedCompletionIDBySessionID.removeAll()
        queuedGuidanceDispatchClientMessageIDs.removeAll()
        _ = commitSelection(
            projectID: nil,
            sessionID: nil,
            reason: .invalidation
        )
        setProjectsIfChanged([])
        setRecentWorkspacesIfChanged([])
        workspaceIdentityReplacementByOldID = [:]
        setSidebarProjectsIfChanged([])
        sessionWorkspaceIDs = nil
        // 归档 HTTP 请求没有服务端 generation，连接切换也不能证明旧请求已取消。
        // 保留按 Profile+Session 的 pending，阻止回切同一 Profile 后发出乱序的第二次写入。
        pinnedSessionIDs = []
        archivedSessionIDs = []
        sessionVisibleLimitByProjectID = [:]
        worktreeBranchesByPath = [:]
        worktreeBranchErrorByPath = [:]
        managedWorktrees = []
        worktreeErrorMessage = nil
        isCreatingWorktree = false
        duplicatingSessionIDs = []
        isRefreshingWorktreeBranches = false
        isRefreshingWorktrees = false
        isDeletingWorktree = false
        isPruningWorktrees = false
        gitStatusByPath = [:]
        gitStatusErrorByPath = [:]
        workspaceGitSummaryByPath = [:]
        workspaceGitSummaryUpdatedAtByPath = [:]
        refreshingWorkspaceGitSummaryPaths = []
        gitRefreshTasksByPath.values.forEach { $0.cancel() }
        gitRefreshTasksByPath = [:]
        gitRefreshRevisionByPath = [:]
        isRefreshingGitStatus = false
        gitActionErrorByPath = [:]
        commandActionsByPath = [:]
        commandActionErrorByPath = [:]
        commandActionResultByPath = [:]
        commandActionHistoryByPath = [:]
        queuedCommandActionRuns = []
        queuedCommandActionIDsByPath = [:]
        runningCommandActionPath = nil
        runningCommandActionID = nil
        isRefreshingCommandActions = false
        isRunningGitAction = false
        isCommittingGitChanges = false
        isPushingGitBranch = false
        isQuickPublishingGitChanges = false
        gitQuickPublishResultByPath = [:]
        gitTestFlightStatusByPath = [:]
        gitTestFlightErrorByPath = [:]
        isRefreshingGitTestFlightStatus = false
        isStartingGitTestFlightRelease = false
        pullRequestURLByPath = [:]
        pullRequestStatusByPath = [:]
        pullRequestStatusErrorByPath = [:]
        isCreatingPullRequest = false
        isRefreshingPullRequestStatus = false
        unavailableWorkspaceIDs = []
        clearCachedSessionIndexPreviewState()
        sessions = []
        setExpandedProjectIDs([])
        setShowingAllSessionProjectIDs([])
        sessionPageCursorByProjectID = [:]
        sessionHasMoreByProjectID = [:]
        sessionProjectsWithAdditionalPages = []
        sessionPageRequestTokenByProjectID = [:]
        sessionPageLoadingTokenByProjectID = [:]
        sessionFirstPageLoadingConsistencyByProjectID = [:]
        sessionFirstPageWaiterCountByProjectID = [:]
        sessionListFirstPageInFlightByKey.values.forEach { $0.task.cancel() }
        sessionListFirstPageInFlightByKey = [:]
        sessionListFirstPageCacheByKey = [:]
        sessionListRequestLineageByWorkspaceKey = [:]
        if !workspaceSessionFirstPageCompletionByKey.isEmpty {
            workspaceSessionFirstPageCompletionByKey = [:]
        }
        observedWorkspaceSessionFirstPageAdvancedPagesByKey = [:]
        workspaceDirectorySessionIDsByKey = [:]
        workspaceCreatedSessionIDsByKey = [:]
        sessionListRecovery?.task.cancel()
        sessionListRecovery = nil
        sessionListCooldownUntilByBudgetKey = [:]
        sessionLibraryIndexRefreshJob?.task.cancel()
        sessionLibraryIndexRefreshJob = nil
        lastSessionLibraryIndexRefreshAt = nil
        deferredSessionLibraryCommits.removeAll()
        codexSessionSync.deferredNotices.removeAll()
        scrollingConversationOwners.removeAll()
        scrollingSessionListOwners.removeAll()
        isWorkspaceHorizontalScrollActive = false
        sessionListReconciliationTasksByProjectID.values.forEach { $0.cancel() }
        sessionListReconciliationTasksByProjectID = [:]
        missingRunningSessionReconciliationTasksByID.values.forEach { $0.cancel() }
        missingRunningSessionReconciliationTasksByID = [:]
        missingRunningSessionStateByID = [:]
        historyPreviousCursorBySessionID = [:]
        historyHasMoreBeforeBySessionID = [:]
        historySeenPreviousCursorsBySessionID = [:]
        historySessionsWithAdditionalPages = []
        historySnapshotSeqBySessionID = [:]
        historyReplayBoundaryBySessionID = [:]
        historyPageRequestTokenBySessionID = [:]
        historyFirstPageInFlightByKey.values.forEach { $0.task.cancel() }
        historyFirstPageInFlightByKey = [:]
        historyFirstPageCacheByKey = [:]
        historyLoadJobsBySessionID.values.forEach { $0.task.cancel() }
        historyLoadJobsBySessionID = [:]
        historyLoadJobTokenBySessionID = [:]
        historyLoadedSignatureBySessionID = [:]
        historyReadEvidenceBySessionID = [:]
        historyLoadedQualityBySessionID = [:]
        cancelAllHistoryItemEnrichment()
        deferredFullHistorySessionIDs = []
        freshEmptyHistorySignatureBySessionID = [:]
        initialHistoryLoadingSessionIDs = []
        visibleHistoryLoadingSessionIDs = []
        historySavingsNoticesBySessionID = [:]
        loadingEarlierHistorySessionIDs = []
        lastSeenEventSeqBySessionID = [:]
        resetSessionListProjections()
        pendingApprovalDecisionIDsBySessionID = [:]
        pendingSubagentDecisions = [:]
        pendingUserInputResponseIDsBySessionID = [:]
        pendingUserInputRequestsBySessionID = [:]
        pendingUserInputFormStateCache.resetForSessionChange()
        deliveredRuntimeNotificationIDs = []
        resetThreadGoalOperations()
        appServerModelOptions = []
        appServerModelOptionsLastRefresh = nil
        turnModelTasksByRuntime.values.forEach { $0.task.cancel() }
        turnModelTasksByRuntime = [:]
        turnModelRefreshByRuntime = [:]
        retainedModelCatalogProviders = []
        appServerPermissionProfiles = []
        activePermissionProfileBySessionID = [:]
        clearActiveCollaborationModes()
        permissionProfilesCWD = nil
        permissionProfilesRefreshGeneration += 1
        permissionProfilesRefreshRequestedCWD = nil
        isRefreshingPermissionProfiles = false
        cancelNativeHarnessRecovery()
        runtimeCapabilityProbeHistory.retire()
        interruptedNativeHarnessProbeScope = nil
        nativeHarnessAvailabilityObservation = nil
        availableRuntimeProviders = ["codex"]
        runtimeChannelDiagnosticsByProvider = [:]
        threadGoalRuntimeProviders = ["codex"]
        preserveThreadPermissionRuntimeProviders = ["codex", "agy"]
        turnSteerRuntimeProviders = ["codex", "claude"]
        agyDuplicateAvailable = false
        accountRateLimitsByRuntime = [:]
        accountTokenUsage = nil
        accountTokenActivity = .idle
        isRefreshingAccountTokenActivity = false
        accountTokenUsageRefreshHostScope = nil
        refreshingUsageRuntimeProviders = []
        appServerModelRefreshLease = nil
        capabilityListOrigin = nil
        capabilityRefreshRequest = nil
        claudeSkillCatalogs = [:]
        capabilityList = nil
        capabilityErrorMessage = nil
        isRefreshingCapabilities = false
        reloadSessionListPreferences()
        reloadHistoryReadStates()
        reloadSessionControlStates()
        reloadSessionReminders()
        foregroundActivityBySessionID = [:]
        runtimeActivityBySessionID = [:]
        turnOutputTokensBySessionID = [:]
        contextWindowUsageBySessionID = [:]
        dismissedContextWindowNoticeSessionIDs = []
        locallyCompletedSessionIDs = []
        locallyCompletedSessionMarks = [:]
        locallyCompletedGoalThreadIDs = []
        runtimeEventFlushTasks.values.forEach { $0.cancel() }
        runtimeEventFlushTasks = [:]
        foregroundActivityClearTasks.values.forEach { $0.cancel() }
        foregroundActivityClearTasks = [:]
        rebuildProjectSessionListSnapshots()
    }

    func upsert(_ session: AgentSession) {
        guard !invalidatedSessionPreviewIDs.contains(session.id) else { return }
        var session = sessionPreparedForStorage(alignSessionToKnownWorkspace(session))
        if isCachedPreviewSession(session.id) {
            // 当前订阅已确认的行可跨切机恢复。仅本地更新的行仍须拒绝旧代次点击。
            let confirmed = eventReducerSessionMutationBatch?.confirmedPreviewIDs.contains(session.id) == true
            session.sessionIndexPreviewOrigin = confirmed ? nil : sessionIndexPreviewOrigin
        }
        syncRuntimeActivity(with: session)
        contextStore.upsert(from: session)
        if let batch = eventReducerSessionMutationBatch {
            if let index = sessionIndexByID[session.id] {
                guard batch.replace(at: index, with: session) else {
                    return
                }
                sessionsByID[session.id] = session
            } else {
                batch.insert(session)
                sessionsByID[session.id] = session
                // 插入头部会改变所有后续位置；这是批内唯一需要 O(n) 的 lookup 更新，
                // 与既有 upsert 的数组语义保持一致。
                sessionIndexByID = Dictionary(
                    batch.sessions.enumerated().map { ($0.element.id, $0.offset) },
                    uniquingKeysWith: { _, latest in latest }
                )
            }
            return
        }
        if let index = sessionIndexByID[session.id] {
            guard sessions[index] != session else {
                return
            }
            var next = sessions
            next[index] = session
            // 单次赋值让 @Published 只通知一次，也让派生索引只重建一次。
            sessions = next
            return
        }
        sessions = [session] + sessions
    }

    func ingestSessionContexts(_ items: [AgentSession]) {
        contextStore.upsertSessions(items)
    }

    func ingestHistoryContext(_ context: SessionContextSnapshot?, fallbackSessionID: SessionID) {
        guard let context else {
            return
        }
        contextStore.upsert(context, fallbackSessionID: fallbackSessionID)
    }

    func updateSession(_ id: String, mutate: (inout AgentSession) -> Void) {
        if let batch = eventReducerSessionMutationBatch {
            guard let index = sessionIndexByID[id], batch.sessions.indices.contains(index) else {
                return
            }
            let oldValue = batch.sessions[index]
            var next = oldValue
            mutate(&next)
            guard next != oldValue else {
                return
            }
            batch.sessions[index] = next
            sessionsByID[id] = next
            return
        }
        guard let index = sessionIndexByID[id] else {
            return
        }
        // 先在单条会话上合并。对数组元素取 inout 会在判等前复制整个共享数组。
        var snapshot = sessions
        var updated = snapshot[index]
        mutate(&updated)
        guard updated != snapshot[index] else {
            return
        }
        snapshot[index] = updated
        sessions = snapshot
    }

    func applyThreadGoal(
        _ goal: ThreadGoal,
        fallbackSessionID: SessionID? = nil,
        respectsLocalCompletion: Bool = true
    ) {
        let sessionID = fallbackSessionID ?? goal.threadID
        let goal = normalizedThreadGoalForApply(goal, sessionID: sessionID, respectsLocalCompletion: respectsLocalCompletion)
        updateSession(sessionID) { item in
            item.goal = goal
        }
        if sessionID != goal.threadID {
            updateSession(goal.threadID) { item in
                item.goal = goal
            }
        }
        contextStore.upsert(
            SessionContextSnapshot(
                sessionID: sessionID,
                threadID: goal.threadID,
                goal: goal,
                updatedAt: Date()
            ),
            fallbackSessionID: sessionID
        )
    }

    func clearThreadGoal(sessionID: SessionID) {
        locallyCompletedGoalThreadIDs.remove(sessionID)
        updateSession(sessionID) { item in
            if let goal = item.goal {
                clearLocalCompletedGoalMark(goal, sessionID: sessionID)
            }
            item.goal = nil
        }
        contextStore.clearGoal(sessionID: sessionID)
    }

    func sessionPreservingLocalCompletedGoal(_ incoming: AgentSession) -> AgentSession {
        guard let goal = incoming.goal else {
            return incoming
        }
        var next = incoming
        next.goal = normalizedThreadGoalForApply(goal, sessionID: incoming.id, respectsLocalCompletion: true)
        return next
    }

    func normalizedThreadGoalForApply(
        _ goal: ThreadGoal,
        sessionID: SessionID,
        respectsLocalCompletion: Bool
    ) -> ThreadGoal {
        if respectsLocalCompletion,
           goal.status == .active,
           hasLocalCompletedGoalMark(goal, sessionID: sessionID) {
            return completedGoal(from: goal)
        }
        if goal.status == .complete {
            markLocalCompletedGoal(goal, sessionID: sessionID)
        } else if respectsLocalCompletion, goal.status != .active {
            clearLocalCompletedGoalMark(goal, sessionID: sessionID)
        } else if !respectsLocalCompletion {
            clearLocalCompletedGoalMark(goal, sessionID: sessionID)
        }
        return goal
    }

    func completedGoal(from goal: ThreadGoal) -> ThreadGoal {
        ThreadGoal(
            threadID: goal.threadID,
            objective: goal.objective,
            status: .complete,
            tokenBudget: goal.tokenBudget,
            tokensUsed: goal.tokensUsed,
            timeUsedSeconds: goal.timeUsedSeconds,
            createdAt: goal.createdAt,
            updatedAt: Date()
        )
    }

    func markLocalCompletedGoal(_ goal: ThreadGoal, sessionID: SessionID) {
        locallyCompletedGoalThreadIDs.formUnion(goalIdentityCandidates(goal, sessionID: sessionID))
    }

    func clearLocalCompletedGoalMark(_ goal: ThreadGoal, sessionID: SessionID) {
        locallyCompletedGoalThreadIDs.subtract(goalIdentityCandidates(goal, sessionID: sessionID))
    }

    func hasLocalCompletedGoalMark(_ goal: ThreadGoal, sessionID: SessionID) -> Bool {
        !locallyCompletedGoalThreadIDs.isDisjoint(with: goalIdentityCandidates(goal, sessionID: sessionID))
    }

    func goalIdentityCandidates(_ goal: ThreadGoal, sessionID: SessionID) -> Set<SessionID> {
        var candidates: Set<SessionID> = []
        for value in [sessionID, goal.threadID, sessionsByID[sessionID]?.resumeID, contextStore.context(for: sessionID)?.threadID] {
            if let identity = Self.nonEmptyThreadIdentity(value) {
                candidates.insert(identity)
            }
        }
        return candidates
    }

    func markApprovalDecisionPending(_ approvalID: String, sessionID: SessionID) {
        var ids = pendingApprovalDecisionIDsBySessionID[sessionID] ?? []
        ids.insert(approvalID)
        pendingApprovalDecisionIDsBySessionID[sessionID] = ids
    }

    func clearPendingApprovalDecision(sessionID: SessionID, approvalID: String) {
        guard var ids = pendingApprovalDecisionIDsBySessionID[sessionID] else {
            return
        }
        ids.remove(approvalID)
        if ids.isEmpty {
            pendingApprovalDecisionIDsBySessionID.removeValue(forKey: sessionID)
        } else {
            pendingApprovalDecisionIDsBySessionID[sessionID] = ids
        }
    }

    func clearPendingApprovalDecisions(sessionID: SessionID) {
        pendingApprovalDecisionIDsBySessionID.removeValue(forKey: sessionID)
    }

    func isApprovalDecisionPending(_ approval: ApprovalSummary, sessionID: SessionID) -> Bool {
        pendingApprovalDecisionIDsBySessionID[sessionID]?.contains(approval.id) == true
    }

    func markUserInputResponsePending(_ request: AgentUserInputRequest, sessionID: SessionID) {
        var ids = pendingUserInputResponseIDsBySessionID[sessionID] ?? []
        ids.insert(request.id)
        pendingUserInputResponseIDsBySessionID[sessionID] = ids
        var requests = pendingUserInputRequestsBySessionID[sessionID] ?? [:]
        requests[request.id] = request
        pendingUserInputRequestsBySessionID[sessionID] = requests
    }

    @discardableResult
    func clearPendingUserInputResponse(sessionID: SessionID, requestID: String) -> AgentUserInputRequest? {
        let request = pendingUserInputRequestsBySessionID[sessionID]?[requestID]
        pendingUserInputRequestsBySessionID[sessionID]?[requestID] = nil
        if pendingUserInputRequestsBySessionID[sessionID]?.isEmpty == true {
            pendingUserInputRequestsBySessionID.removeValue(forKey: sessionID)
        }
        guard var ids = pendingUserInputResponseIDsBySessionID[sessionID] else {
            return request
        }
        ids.remove(requestID)
        if ids.isEmpty {
            pendingUserInputResponseIDsBySessionID.removeValue(forKey: sessionID)
        } else {
            pendingUserInputResponseIDsBySessionID[sessionID] = ids
        }
        return request
    }

    func clearPendingUserInputResponses(sessionID: SessionID) {
        pendingUserInputResponseIDsBySessionID.removeValue(forKey: sessionID)
        pendingUserInputRequestsBySessionID.removeValue(forKey: sessionID)
    }

    func isUserInputResponsePending(_ request: AgentUserInputRequest, sessionID: SessionID) -> Bool {
        pendingUserInputResponseIDsBySessionID[sessionID]?.contains(request.id) == true
    }

    func acceptUserInputResponseLocally(_ request: AgentUserInputRequest, sessionID: SessionID) {
        updateSession(sessionID) { item in
            if let currentInput = item.pendingUserInput, currentInput.id != request.id {
                return
            }
            // 服务端确认事件可能要等一会；本地先把阻塞点收起，避免用户看到一个置灰的旧表单。
            item.status = "running"
            item.pendingUserInput = nil
        }
        contextStore.upsert(
            SessionContextSnapshot(sessionID: sessionID, status: SessionContextStatus(type: "active"), updatedAt: Date()),
            fallbackSessionID: sessionID
        )
        conversationStore.resolveLatestPendingUserInput(sessionID: sessionID, skipped: false, itemID: request.itemID)
    }

    /// 对端已经不认识这条补充信息请求时收起卡片。
    ///
    /// 与 `acceptUserInputResponseLocally` 的区别只有一个：答案从没送达 Agent，
    /// 所以时间线要标成「已失效」，不能让用户以为自己答过了。
    func discardExpiredUserInputRequest(_ request: AgentUserInputRequest, sessionID: SessionID) {
        if let newer = sessionsByID[sessionID]?.pendingUserInput,
           newer != request, newer.itemID == request.itemID { return }
        conversationStore.markUserInputExpired(itemID: request.itemID, sessionID: sessionID)
        // 乐观提交已经撤卡。只有同一请求被再次投影时才需要清理状态，不能影响新的阻塞点。
        guard sessionsByID[sessionID]?.pendingUserInput?.id == request.id else {
            return
        }
        updateSession(sessionID) { item in
            item.status = "running"
            item.pendingUserInput = nil
        }
        contextStore.upsert(
            SessionContextSnapshot(sessionID: sessionID, status: SessionContextStatus(type: "active"), updatedAt: Date()),
            fallbackSessionID: sessionID
        )
    }

    func restoreUserInputRequestAfterFailure(_ request: AgentUserInputRequest, sessionID: SessionID) {
        if let newer = sessionsByID[sessionID]?.pendingUserInput, newer != request { return }
        updateSession(sessionID) { item in
            item.status = "waiting_for_input"
            item.pendingUserInput = request
        }
        contextStore.upsert(
            SessionContextSnapshot(
                sessionID: sessionID,
                status: SessionContextStatus(type: "active", activeFlags: ["waitingOnUserInput"]),
                tasks: [SessionContextTask(id: request.id, kind: "user_input", title: request.title, subtitle: nil, status: "waiting")],
                updatedAt: Date()
            ),
            fallbackSessionID: sessionID
        )
        conversationStore.restorePendingUserInput(request, sessionID: sessionID)
    }

    static func normalizedSession(_ session: AgentSession) -> AgentSession {
        var next = session
        if next.status != "waiting_for_approval" {
            next.pendingApproval = nil
        }
        if next.status != "waiting_for_input" {
            next.pendingUserInput = nil
        }
        return next
    }

    func sessionPreservingActiveApproval(_ incoming: AgentSession) -> AgentSession {
        sessionPreservingActiveApproval(incoming, existing: sessionsByID[incoming.id])
    }

    func sessionPreservingActiveApproval(_ incoming: AgentSession, existing: AgentSession?) -> AgentSession {
        var next = Self.normalizedSession(incoming)
        if let existing, shouldPreserveConnectedRunningSessionAgainstHistorySnapshot(incoming: next, existing: existing) {
            next.status = existing.status
            next.activeTurnID = existing.activeTurnID ?? next.activeTurnID
            next.pendingApproval = existing.pendingApproval ?? next.pendingApproval
            next.pendingUserInput = existing.pendingUserInput ?? next.pendingUserInput
            if existing.runtimeProvider == "agy", existing.isRunningOnComputer, !next.isHeldOnComputer {
                // 滞后或缺字段的快照不能把外部执行变成本端 running，否则后续交还输入权时无法识别。
                next.canAcceptDirectInput = existing.canAcceptDirectInput
                next.claudeOwner = existing.claudeOwner
                next.externalSyncState = existing.externalSyncState
                next.externalSyncState?.lastSyncReason = nil
                if let updatedAt = existing.updatedAt, updatedAt > (next.updatedAt ?? .distantPast) {
                    next.updatedAt = updatedAt
                }
            }
        } else if next.activeTurnID == nil,
                  Self.isRunningStatus(next.status),
                  let existingTurnID = existing?.activeTurnID,
                  receivesLiveTurnEvents(for: next.id) {
            // 运行中快照（thread/list、不带 turns 的 thread/read）只说明线程还在跑，不说明当前
            // turn 已结束。仍在接收实时事件时，turn 只由 turn/completed 等事件结束（#751）。
            next.activeTurnID = existingTurnID
        }
        if let userInput = next.pendingUserInput,
           isUserInputResponsePending(userInput, sessionID: next.id) {
            // 列表刷新可能读到补充信息提交前的旧快照；已在本地提交中的 request 不应重新顶回可见表单。
            next.status = "running"
            next.pendingUserInput = nil
        }
        // goal 是 thread 级元数据；列表刷新或上下文回填时必须按当前 thread 身份校验，
        // 否则同项目内切换对话会短暂显示另一个 thread 的目标状态。
        next.goal = Self.matchingThreadGoal(
            for: next,
            existingGoal: existing?.goal,
            context: contextStore.context(for: next.id)
        )
        if next.pendingApproval == nil,
           let existingApproval = existing?.pendingApproval,
           Self.canPreservePendingApproval(whileStatusIs: next.status) {
            // 列表/历史刷新拿到的 session 可能只是通用 running 快照；本地已有明确 approval_request 时，
            // 以实时事件为准保留审批入口，直到 approval_resolved/turn_completed/error 显式清理。
            next.status = "waiting_for_approval"
            next.pendingApproval = existingApproval
            return next
        }
        if next.pendingUserInput == nil,
           let existingInput = existing?.pendingUserInput,
           !isUserInputResponsePending(existingInput, sessionID: next.id),
           Self.canPreservePendingApproval(whileStatusIs: next.status) {
            next.status = "waiting_for_input"
            next.pendingUserInput = existingInput
        }
        return next
    }

    func shouldPreserveConnectedRunningSessionAgainstHistorySnapshot(incoming: AgentSession, existing: AgentSession?) -> Bool {
        guard incoming.status == SessionStatus.history.rawValue,
              let existing,
              existing.isRunning,
              incoming.id == selectedSessionID,
              connectedSessionID == incoming.id,
              webSocket != nil
        else {
            return false
        }
        switch webSocketStatus {
        case .connecting, .connected:
            // AGY 的外部执行只建立旁观订阅。电脑已明确交还输入权时，连接本身不能延续旧的忙碌状态。
            if existing.runtimeProvider == "agy", incoming.runtimeProvider == "agy",
               existing.activityState.isRunningOnComputer, existing.activeTurnID == nil,
               incoming.canAcceptDirectInput == true, incoming.claudeOwner == nil, incoming.activeTurnID == nil,
               let updatedAt = incoming.updatedAt, updatedAt >= (existing.updatedAt ?? .distantPast) {
                return false
            }
            // 长任务运行中，thread/list 偶尔会返回滞后的 idle/notLoaded 快照。
            // 当前 iPad 仍有活动实时连接时，以本地运行态为准，避免下一次发送误走历史 resume。
            return true
        case .disconnected, .failed, .agyAdapterFailed, .terminated:
            return false
        }
    }

    /// 本端仍在实时接收该会话的事件：选中会话的前台连接，或排队消息的后台监听连接。
    func receivesLiveTurnEvents(for sessionID: SessionID) -> Bool {
        if queuedSessionReadyIDs.contains(sessionID) {
            return true
        }
        guard sessionID == selectedSessionID,
              connectedSessionID == sessionID,
              webSocket != nil
        else {
            return false
        }
        switch webSocketStatus {
        case .connecting, .connected:
            return true
        case .disconnected, .failed, .agyAdapterFailed, .terminated:
            return false
        }
    }

    static func matchingThreadGoal(
        for session: AgentSession,
        existingGoal: ThreadGoal? = nil,
        context: SessionContextSnapshot?
    ) -> ThreadGoal? {
        if let goal = session.goal, threadGoal(goal, belongsTo: session, context: context) {
            return goal
        }
        if let goal = existingGoal, threadGoal(goal, belongsTo: session, context: context) {
            return goal
        }
        if let goal = context?.goal, threadGoal(goal, belongsTo: session, context: context) {
            return goal
        }
        return nil
    }

    static func threadGoal(
        _ goal: ThreadGoal,
        belongsTo session: AgentSession,
        context: SessionContextSnapshot?
    ) -> Bool {
        guard let goalThreadID = nonEmptyThreadIdentity(goal.threadID) else {
            return false
        }
        return threadIdentityCandidates(for: session, context: context).contains(goalThreadID)
    }

    static func threadIdentityCandidates(
        for session: AgentSession,
        context: SessionContextSnapshot?
    ) -> Set<SessionID> {
        var candidates: Set<SessionID> = []
        for value in [session.id, session.resumeID, context?.threadID] {
            if let identity = nonEmptyThreadIdentity(value) {
                candidates.insert(identity)
            }
        }
        return candidates
    }

    static func nonEmptyThreadIdentity(_ value: String?) -> SessionID? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    static func canPreservePendingApproval(whileStatusIs status: String) -> Bool {
        switch status {
        case "running", "waiting_for_approval", "waiting_for_input":
            return true
        default:
            return false
        }
    }

    func setForegroundActivity(
        _ activity: SessionForegroundActivity,
        sessionID: SessionID,
        autoClearAfter delay: UInt64? = nil
    ) {
        // 流式输出时每个 app-server 分片都会调到这里。@Published 字典即使赋同值也会触发
        // objectWillChange，进而让整张边栏 List 反复重绘、抢占主线程，导致点击发涩。
        // 因此仅在活动真正变化时才写回；计时器仍每次重置（它不是 @Published）。
        if foregroundActivityBySessionID[sessionID] != activity {
            foregroundActivityBySessionID[sessionID] = activity
            if activity == .receivingAssistant,
               AppDiagnostics.isDetailedLoggingEnabled,
               let correlation = AppDiagnosticTraceRegistry.shared.takeFirstResponse(
                   key: diagnosticTraceKey(sessionID: sessionID)
               ) {
                AppDiagnostics.record(stage: .firstResponse, result: .received, correlation: correlation)
            }
        }
        foregroundActivityClearTasks[sessionID]?.cancel()
        guard let delay else {
            foregroundActivityClearTasks[sessionID] = nil
            return
        }
        // 部分 app-server 流式事件可能缺少完成事件，用空闲超时兜底，避免输出结束后仍一直显示正在回复。
        foregroundActivityClearTasks[sessionID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else {
                return
            }
            await MainActor.run {
                guard self?.foregroundActivityBySessionID[sessionID] == activity else {
                    return
                }
                self?.clearForegroundActivity(sessionID: sessionID)
            }
        }
    }

    func clearForegroundActivity(sessionID: SessionID) {
        foregroundActivityClearTasks[sessionID]?.cancel()
        foregroundActivityClearTasks.removeValue(forKey: sessionID)
        if foregroundActivityBySessionID[sessionID] != nil {
            foregroundActivityBySessionID.removeValue(forKey: sessionID)
        }
    }
}

private func remappedWorkspaceIDs(
    _ ids: Set<String>,
    replacements: [String: String]
) -> Set<String> {
    Set(ids.map { replacements[$0] ?? $0 })
}

/// 目标 ID 已有状态时保留目标值；只有目标为空才承接旧 ID 的值。
private func remappedWorkspaceValues<Value>(
    _ values: [String: Value],
    replacements: [String: String]
) -> [String: Value] {
    var remapped = values.filter { replacements[$0.key] == nil }
    for (oldID, newID) in replacements.sorted(by: { $0.key < $1.key }) {
        if remapped[newID] == nil, let value = values[oldID] {
            remapped[newID] = value
        }
    }
    return remapped
}
