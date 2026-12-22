import Foundation

struct DesktopQueueState: Equatable {
    var available = false
    var text = ""
    var pendingText = ""
    var pendingID: ClientMessageID?
    var delivery: DesktopQueueDelivery?
    var isChecking = false
    var queueWaitTimedOut = false
    var waitDeadline: ContinuousClock.Instant?
    var settings: DesktopQueueSettings?
    var latestTurnID: TurnID?

    var readyForNextMessage: DesktopQueueState {
        DesktopQueueState(available: true, settings: settings, latestTurnID: latestTurnID)
    }
    var isSending: Bool { pendingID != nil && delivery == nil }
    var canSend: Bool {
        available && pendingID == nil && delivery != .unsupported
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension SessionStore {
    // Claude 的接管入口仍由普通输入框托盘提供。
    var selectedWriterConflictLease: HostSessionLease? {
        guard let id = selectedSessionID, hasActiveWriterConflict(sessionID: id),
              selectedOwnershipNotice == nil else { return nil }
        return HostSessionLease(hostScope: appStore.activeHostScope, sessionID: id)
    }

    var isRetryingSelectedWriterConflict: Bool {
        guard let lease = selectedWriterConflictLease else { return false }
        return writerConflictRetryLease == lease
            && (isRefreshingSelectedSession || webSocketStatus == .connecting)
    }

    /// 本机共享模式下，已通过只读锁检测或历史冲突确认为电脑端占用的 Codex 会话，
    /// 打开、切回和回前台不再先发注定被拒的 `thread/resume`，直接进入电脑队列态，
    /// 由只读 `thread/read` 与 `codexExternalActivityWatcher` 负责同步和感知释放（#1600）。
    func shouldEnterDesktopHeldModeWithoutWriterAttach(_ session: AgentSession) -> Bool {
        guard supportsCodexThreadManagement(session),
              session.allowsDirectInput,
              !session.isSubagentThread,
              session.cwdMissing != true,
              !session.isRunning,
              !awaitingDesktopRecovery(session.id),
              !isConnectingForCodexTakeover(session)
        else { return false }
        let lease = HostSessionLease(hostScope: appStore.activeHostScope, sessionID: session.id)
        // 明确确认不支持桌面队列（如 SSH、Windows 或旧版 Codex）时，保留重入时的 thread/resume 探测。
        if desktopQueues[lease]?.delivery == .unsupported {
            return false
        }
        return session.writerHeldElsewhere == true
            || (hasActiveWriterConflict(sessionID: session.id) && desktopQueues[lease]?.available == true)
    }

    func activateDesktopHeldModeOnOpen(for session: AgentSession) {
        let lease = HostSessionLease(hostScope: appStore.activeHostScope, sessionID: session.id)
        if !hasActiveWriterConflict(sessionID: session.id) {
            setActiveWriterConflict(true, sessionID: session.id)
        }
        if desktopQueueVerifiedHostScopes.contains(lease.hostScope),
           desktopQueues[lease] == nil {
            var state = DesktopQueueState(available: true)
            migratePlainTextDraftIfNeeded(into: &state, for: session.id)
            desktopQueues[lease] = state
        }
        if selectedSessionID == session.id {
            reconcileExternalLiveSyncForSelectedSession()
        }
    }

    @discardableResult
    func enterDesktopHeldModeWithoutWriterAttachIfNeeded(
        for session: AgentSession,
        refreshInBackground: Bool = false
    ) -> Bool {
        guard shouldEnterDesktopHeldModeWithoutWriterAttach(session) else { return false }
        activateDesktopHeldModeOnOpen(for: session)
        if connectedSessionID != nil || webSocket != nil {
            disconnectWebSocket()
        }
        if refreshInBackground {
            let lease = HostSessionLease(hostScope: appStore.activeHostScope, sessionID: session.id)
            Task { [weak self] in
                await self?.refreshDesktopHeldSessionInBackground(for: lease)
            }
        }
        return true
    }

    func refreshDesktopHeldSessionInBackground(for lease: HostSessionLease) async {
        guard desktopQueueLease == lease else { return }
        if desktopQueues[lease]?.available == true {
            await refreshDesktopSettings(for: lease)
        } else if desktopQueues[lease]?.delivery != .unsupported {
            await prepareDesktopQueue(for: lease)
        }
    }

    private func migratePlainTextDraftIfNeeded(into state: inout DesktopQueueState, for sessionID: SessionID) {
        // 仅把纯文字普通草稿带入桌面队列；含附件的草稿原样保留在普通输入框，避免丢失附件。
        guard state.pendingID == nil && state.text.isEmpty else { return }
        let scope = ComposerDraftScopeKey.session(sessionID)
        let draft = composerDraft(for: scope)
        if draft.attachments.isEmpty && !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            state.text = draft.text
            removeComposerDraft(for: scope)
        }
    }

    var desktopQueueLease: HostSessionLease? {
        guard let session = selectedSession,
              supportsCodexThreadManagement(session), !session.isSubagentThread,
              let lease = selectedWriterConflictLease,
              isSessionActionHostCurrent(lease.hostScope),
              isEligibleForExternalLiveSync(session: session, hostScope: lease.hostScope),
              !duplicatingSessionIDs.contains(session.id), !isRetryingSelectedWriterConflict else { return nil }
        return lease
    }

    func retrySelectedSessionWriterAccess() async {
        guard let session = selectedSession, let lease = selectedWriterConflictLease,
              connectionTermination == nil, !appStore.requiresRePairing, !isNetworkUnavailable,
              !isRetryingSelectedWriterConflict, desktopQueues[lease]?.pendingID == nil else { return }

        let selection = currentSelectionLease()
        setErrorMessage(nil)
        disconnectWebSocket()
        writerConflictRetryLease = lease
        var startedReconnect = false
        defer {
            if !startedReconnect, writerConflictRetryLease == lease {
                writerConflictRetryLease = nil
            }
        }
        // 先对齐电脑上新增的消息，再用新的 thread/resume 确认能否恢复普通输入框。
        let didRefresh = await refreshSelectedSessionContent(session, successStatusMessage: nil, reason: .writerRetry)
        // 历史加载失败已有独立提示和重试入口。
        guard didRefresh, !Task.isCancelled, isSelectionLeaseCurrent(selection),
              selectedWriterConflictLease == lease else { return }
        startedReconnect = true
        connectWebSocket(sessionsByID[session.id] ?? session, replayBufferedEvents: false, allowNonRunning: true)
    }

    func prepareDesktopQueue(for lease: HostSessionLease) async {
        guard desktopQueueLease == lease else { return }
        if let state = desktopQueues[lease], state.available && state.delivery != .unsupported { return }
        do {
            guard let client = try clientFactory().desktopQueue(for: lease.sessionID) else {
                desktopQueueVerifiedHostScopes.remove(lease.hostScope)
                desktopQueues[lease, default: DesktopQueueState()].delivery = .unsupported
                return
            }
            try await client.probeDesktopQueue(sessionID: lease.sessionID)
            guard desktopQueueLease == lease else { return }
            desktopQueueVerifiedHostScopes.insert(lease.hostScope)
            var state = desktopQueues[lease] ?? DesktopQueueState()
            state.available = true
            if state.delivery == .unsupported { state.delivery = nil }
            migratePlainTextDraftIfNeeded(into: &state, for: lease.sessionID)
            desktopQueues[lease] = state
        } catch {
            guard desktopQueueLease == lease else { return }
            // 没有记录表示仍在探测，只有探测失败才显示恢复入口。
            if case CodexAppServerSessionRuntimeError.serverQueueUnavailable = error {
                desktopQueueVerifiedHostScopes.remove(lease.hostScope)
                desktopQueues[lease, default: DesktopQueueState()].delivery = .unsupported
            } else if desktopQueues[lease] == nil {
                desktopQueues[lease] = DesktopQueueState()
            }
        }
    }

    func refreshDesktopSettings(for lease: HostSessionLease) async {
        guard desktopQueueLease == lease, desktopQueues[lease]?.available == true else { return }
        let settings = try? await clientFactory().desktopQueue(for: lease.sessionID)?
            .desktopQueueSettings(sessionID: lease.sessionID)
        guard !Task.isCancelled, desktopQueueLease == lease, desktopQueues[lease]?.available == true,
              let settings else { return }
        desktopQueues[lease]?.settings = settings
    }

    func updateDesktopText(_ text: String, for lease: HostSessionLease) {
        guard desktopQueueLease == lease, var state = desktopQueues[lease], state.pendingID == nil else { return }
        state.text = text
        if state.delivery != .unsupported { state.delivery = nil }
        desktopQueues[lease] = state
    }

    func sendDesktopText(for lease: HostSessionLease) async {
        guard desktopQueueLease == lease, var state = desktopQueues[lease], state.canSend else { return }
        let id = UUID().uuidString
        let submittedText = state.text
        state.pendingID = id
        state.pendingText = submittedText
        state.text = ""
        state.delivery = nil
        state.isChecking = false
        state.queueWaitTimedOut = false
        state.waitDeadline = .now.advanced(by: .seconds(81))
        desktopQueues[lease] = state
        // 立刻插入待确认气泡，与普通发送保持一致的 0ms 响应手感；后续按同一 clientMessageID 原地收敛。
        conversationStore.appendLocalUser(
            submittedText,
            sessionID: lease.sessionID,
            clientMessageID: id,
            sendStatus: .sending,
            userDelivery: .desktopQueued
        )
        let result: DesktopQueueDelivery
        do {
            let client = try clientFactory().desktopQueue(for: lease.sessionID)
            result = await client?.enqueueDesktopText(sessionID: lease.sessionID, text: submittedText, id: id) ?? .rejected
        } catch {
            result = .rejected
        }
        guard isSessionActionHostCurrent(lease.hostScope), desktopQueues[lease]?.pendingID == id else { return }
        state = desktopQueues[lease] ?? state
        state.delivery = result
        switch result {
        case .queued:
            _ = conversationStore.updateSendStatus(clientMessageID: id, sessionID: lease.sessionID, status: .sent)
        case .started:
            _ = conversationStore.updateSendStatus(clientMessageID: id, sessionID: lease.sessionID, status: .confirmed)
        case .unconfirmed:
            _ = conversationStore.updateSendStatus(clientMessageID: id, sessionID: lease.sessionID, status: .uncertain)
        case .rejected, .unsupported:
            if result == .unsupported {
                desktopQueueVerifiedHostScopes.remove(lease.hostScope)
            }
            _ = conversationStore.removeUnconfirmedLocalUser(clientMessageID: id, sessionID: lease.sessionID)
            state.text = state.pendingText
            state.pendingText = ""
            state.pendingID = nil
        }
        desktopQueues[lease] = state
        if !hasActiveWriterConflict(sessionID: lease.sessionID) {
            releaseDesktopQueue(for: lease)
        } else {
            reconcileDesktopQueueHistory(for: lease)
        }
    }

    func reconcileDesktopQueueHistory(for lease: HostSessionLease) {
        guard let id = desktopQueues[lease]?.pendingID,
              appStore.activeHostScope == lease.hostScope,
              conversationStore.messages(for: lease.sessionID).contains(where: {
                  $0.role == .user && $0.clientMessageID == id && $0.sendStatus == .confirmed
              }) else { return }
        desktopQueues[lease] = desktopQueues[lease]?.readyForNextMessage
    }

    // 仅观察选中的前台会话。桌面空闲时也可能要等下一轮队列扫描，期间不一定有状态推送。
    func watchDesktopQueue(for lease: HostSessionLease, id: ClientMessageID) async {
        for seconds in [1, 4, 6, 10, 20, 40] {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard await checkDesktopQueue(for: lease, id: id) else { return }
        }
    }

    // 从首次提交计时。刷新耗时、切页和迟到的入队回执都不能重置期限。
    func waitForDesktopQueueDeadline(for lease: HostSessionLease, id: ClientMessageID) async {
        guard let state = desktopQueues[lease], state.pendingID == id, state.delivery == .queued,
              !state.queueWaitTimedOut, let deadline = state.waitDeadline else { return }
        do { try await ContinuousClock().sleep(until: deadline) } catch { return }
        guard !Task.isCancelled, desktopQueueLease == lease, desktopQueues[lease]?.pendingID == id,
              desktopQueues[lease]?.delivery == .queued else { return }
        desktopQueues[lease]?.queueWaitTimedOut = true
    }

    @discardableResult
    func checkDesktopQueue(for lease: HostSessionLease, id: ClientMessageID) async -> Bool {
        guard desktopQueueLease == lease,
              let current = desktopQueues[lease],
              current.pendingID == id,
              !current.isSending else { return false }
        // 手动检查与自动观察共享一次请求；忙碌时仅跳过这轮。
        if current.isChecking { return true }
        reconcileDesktopQueueHistory(for: lease)
        guard desktopQueues[lease]?.pendingID == id else { return false }
        desktopQueues[lease]?.isChecking = true
        defer {
            if desktopQueues[lease]?.pendingID == id {
                desktopQueues[lease]?.isChecking = false
            }
        }
        let result = try? await clientFactory().desktopQueue(for: lease.sessionID)?
            .desktopDelivery(sessionID: lease.sessionID, id: id)
        guard desktopQueueLease == lease, desktopQueues[lease]?.pendingID == id else { return false }
        if result == .started {
            // 服务端已在历史中确认相同 client id。即使本页没加载到该消息，也可以继续输入。
            _ = conversationStore.updateSendStatus(clientMessageID: id, sessionID: lease.sessionID, status: .confirmed)
            desktopQueues[lease] = desktopQueues[lease]?.readyForNextMessage
            refreshDesktopQueueHistory(for: lease)
            return false
        }
        if result == .queued {
            desktopQueues[lease]?.delivery = .queued
            _ = conversationStore.updateSendStatus(clientMessageID: id, sessionID: lease.sessionID, status: .sent)
        } else {
            refreshDesktopQueueHistory(for: lease)
        }
        return true
    }

    func dismissUnconfirmedDesktopText(for lease: HostSessionLease, id: ClientMessageID) {
        guard desktopQueueLease == lease, desktopQueues[lease]?.pendingID == id,
              desktopQueues[lease]?.delivery == .unconfirmed else { return }
        _ = conversationStore.removeUnconfirmedLocalUser(clientMessageID: id, sessionID: lease.sessionID)
        desktopQueues[lease] = desktopQueues[lease]?.readyForNextMessage
    }

    // 桌面端手动中断回合后会自动暂停队列消费。等待超时后允许用户解除底部锁定继续输入。
    func dismissStalledDesktopText(for lease: HostSessionLease, id: ClientMessageID) {
        guard desktopQueueLease == lease,
              let state = desktopQueues[lease],
              state.pendingID == id,
              state.delivery == .queued,
              state.queueWaitTimedOut else { return }
        desktopQueues[lease] = desktopQueues[lease]?.readyForNextMessage
    }

    // 清空连接前保留当前主机的输入。已提交的消息只能核对，不能变回可重复发送的草稿。
    func restoreDesktopQueues(_ queues: [HostSessionLease: DesktopQueueState], from previous: HostScope) {
        let current = appStore.activeHostScope
        guard previous.profileID == current.profileID, previous.installationID == current.installationID else { return }
        for (key, var state) in queues where key.hostScope == previous {
            let lease = HostSessionLease(hostScope: current, sessionID: key.sessionID)
            guard let id = state.pendingID else {
                if !state.text.isEmpty {
                    appendComposerDraftText(state.text, to: .session(key.sessionID))
                }
                continue
            }
            if state.isSending {
                state.delivery = .unconfirmed
                conversationStore.updateSendStatus(clientMessageID: id, sessionID: key.sessionID, status: .uncertain)
            }
            state.isChecking = false
            state.settings = nil
            desktopQueues[lease] = state
        }
    }

    func releaseDesktopQueue(for lease: HostSessionLease) {
        guard let state = desktopQueues[lease], !state.isSending else { return }
        desktopQueues.removeValue(forKey: lease)
        // 只带回明确未发出的文字，原草稿的附件和正文仍保留。
        if state.pendingID == nil && !state.text.isEmpty && appStore.activeHostScope == lease.hostScope {
            appendComposerDraftText(state.text, to: .session(lease.sessionID))
        }
    }
}
