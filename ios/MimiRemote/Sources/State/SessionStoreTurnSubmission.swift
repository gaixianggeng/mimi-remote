import Foundation

/// 用户点击提交时的不可变目标。selectionLease 只决定异步完成后能否更新前台，
/// session/project 则持续作为本次已接受发送的目标，避免返回列表后被当前选择改写。
struct TurnSubmissionContext {
    let hostScope: HostScope
    let selectionLease: SessionSelectionLease
    let projectID: String?
    let session: AgentSession?
    var piBranchID: String?
}

enum PendingGuidanceDispatchState: Equatable {
    case waitingForSocket
    case awaitingAcknowledgement
}

/// guided 消息不进入持久队列；这里只保留切页后从建连到 ACK 的短生命周期状态。
struct PendingGuidanceSubmission {
    let hostScope: HostScope
    let payload: CodexAppServerTurnPayload
    let clientMessageID: ClientMessageID
    let expectedTurnID: TurnID
    var state: PendingGuidanceDispatchState
}

extension SessionStore {
    // 没有投递标识的旧消息需要新 ID，后续重试都复用这次创建的气泡。
    func retryLegacyUserMessage(
        _ id: UUID,
        sessionID: SessionID,
        payload: CodexAppServerTurnPayload,
        context: TurnSubmissionContext
    ) async -> Bool {
        let replacementID = UUID().uuidString
        let accepted = await sendTurn(payload, retryClientMessageID: replacementID, submissionContext: context)
        if isSubmissionHostCurrent(context) {
            conversationStore.removeRetriedLegacyMessage(
                id: id, sessionID: sessionID, replacementID: replacementID, accepted: accepted
            )
        }
        return accepted
    }

    func showQueuedRetry(_ item: QueuedTurnEntry) {
        conversationStore.appendLocalUser(
            item.previewText,
            sessionID: item.sessionID,
            clientMessageID: item.clientMessageID,
            sendStatus: .local,
            turnPayload: item.payload,
            userDelivery: .queued
        )
    }

    var canSendInSelectedSession: Bool {
        canControlSession(selectedSession)
            && !isAwaitingSessionCreation(selectedSession)
            && selectedQuotaNotice?.blocksSending != true
            && selectedSendBlocker == nil
    }

    /// 在真正发出 `sendTurn` / `startGoalTurn` 前拦截主机断线、本地草稿缺目录与确认不可用的助手。
    /// 未配对电脑已由 `canSendInSelectedSession` 在入口禁用，此处避免阻断依赖注入 mock client 的历史单测。
    func submissionBlockerErrorMessage(for targetSession: AgentSession?) -> String? {
        if isHostDisconnectedForSending {
            return hostDisconnectedMessageForSending ?? L10n.text("ui.connection_failed")
        }
        guard let session = targetSession, session.isLocalDraft else {
            return nil
        }
        if !localDraftHasValidWorkspace(session) {
            return L10n.text("ui.please_select_the_project_first")
        }
        if isLocalDraftRuntimeConfirmedUnavailable(session) {
            return LocalDraftRuntimeAvailability.unavailableMessage(
                for: localDraftRuntimeProvider(session),
                diagnosticsByProvider: runtimeChannelDiagnosticsByProvider
            )
        }
        return nil
    }

    func isAwaitingSessionCreation(_ session: AgentSession?) -> Bool {
        guard let session else { return false }
        if session.isLocalDraft,
           submittingLocalDrafts.contains(HostSessionLease(hostScope: appStore.activeHostScope, sessionID: session.id)) {
            return true
        }
        let current = sessionsByID[session.id] ?? session
        // running 的 local 占位尚无可派发的远端 ID；切页只解除页面 loading，
        // 不能让重入占位的后续消息进入一个随后会被删除的临时队列。
        return current.id.hasPrefix("local:")
            && current.source == Self.optimisticSessionSource
            && current.resumeID == nil
            && current.isRunning
    }

    func clearSessionCreationLoading() {
        // 创建请求可以后台完成，但切换选择后不能继续禁用新会话的输入框。
        guard let lease = sessionCreationLoadingLease else { return }
        sessionCreationLoadingLease = nil
        if appStore.activeHostScope == lease.hostScope {
            isLoading = false
        }
    }

    func captureTurnSubmissionContext() -> TurnSubmissionContext {
        TurnSubmissionContext(
            hostScope: appStore.activeHostScope,
            selectionLease: currentSelectionLease(),
            projectID: selectedSession?.projectID ?? selectedProjectID,
            session: selectedSession,
            piBranchID: selectedSessionID.flatMap { historyFirstPageMarkers[$0]?.piBranchID }
        )
    }

    // 发送准备期间可以切换页面。只复核原会话的当前能力，不把请求改投到新选择。
    func isReadOnlyForSubmission(_ captured: AgentSession) -> Bool {
        if isProtocolReadOnlySession(captured) { return true }
        guard let current = sessionsByID[captured.id] else { return false }
        return isProtocolReadOnlySession(current)
    }

    func isSubmissionHostCurrent(_ context: TurnSubmissionContext) -> Bool {
        appStore.activeHostScope == context.hostScope
    }

    func runtimeProviderForTurn(session: AgentSession?) -> String? {
        guard let session else {
            return nil
        }
        if session.source == "local", session.runtimeProvider == nil {
            return nil
        }
        return Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source)
    }

    func payloadResolvingRequiredModel(
        _ payload: CodexAppServerTurnPayload,
        submissionContext: TurnSubmissionContext? = nil
    ) async -> CodexAppServerTurnPayload {
        var resolved = payload
        resolved.options.piBranchID = submissionContext?.piBranchID
        let session = submissionContext.map(\.session) ?? selectedSession
        let lockedRuntimeProvider = runtimeProviderForTurn(session: session)
        if let lockedRuntimeProvider {
            let requestedRuntimeProvider = Self.normalizedRuntimeProvider(resolved.options.runtimeProvider)
            if requestedRuntimeProvider != lockedRuntimeProvider {
                // 已有会话的 thread 授权只属于创建它的 runtime。历史 Codex/Claude 会话里如果残留了
                // 另一条渠道的模型选择，必须清掉并回到当前会话 runtime 的默认模型，避免 resume 到错误 gateway。
                resolved.options.runtimeProvider = Self.payloadRuntimeProvider(lockedRuntimeProvider)
                resolved.options.model = nil
                resolved.options.modelProvider = nil
                resolved.options.pendingModelOptionID = nil
            } else if resolved.options.runtimeProvider?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                resolved.options.runtimeProvider = Self.payloadRuntimeProvider(lockedRuntimeProvider)
            }
        }
        if RuntimeFeatureSupport.isPi(resolved.options.runtimeProvider) || RuntimeFeatureSupport.inheritsHarnessModel(resolved.options, for: session) {
            resolved.options = resolved.options.sanitizedForRuntimePolicy()
            return resolved
        }
        if resolved.options.modelSelectionPolicy == .allowUnlisted,
           let model = resolved.options.model?.trimmingCharacters(in: .whitespacesAndNewlines),
           !model.isEmpty {
            // 开发者模式明确允许未列入 model/list 的自定义模型；普通模式才执行目录校验和回落。
            resolved.options = resolved.options.sanitizedForRuntimePolicy()
            return resolved
        }
        let isLocalDraft = session?.isLocalDraft == true
        // 草稿的 nil 是 Codex 的兼容写法；部分目录不能把它隐式改成其他 Runtime。
        // 草稿仍允许用户显式选择 Runtime，没有会话的新入口保留原有默认项推断。
        let targetRuntimeProvider = lockedRuntimeProvider
            ?? Self.explicitRuntimeProvider(resolved.options.runtimeProvider)
            ?? (isLocalDraft ? "codex" : nil)
        if appServerModelOptions.isEmpty || targetRuntimeProvider != nil {
            await prepareTurnModelOptions(
                runtimeProvider: targetRuntimeProvider ?? "codex",
                hostScope: submissionContext?.hostScope ?? appStore.activeHostScope
            )
        }
        DefaultModelPreferences.resolvePendingModelPin(in: &resolved.options, allOptions: appServerModelOptions)
        let unavailableHarnessPin = RuntimeFeatureSupport.isDeepSeek(targetRuntimeProvider)
            && resolved.options.pendingModelOptionID != nil
        resolved.options.pendingModelOptionID = nil
        let requestedHarnessProvider = RuntimeFeatureSupport.isDeepSeek(targetRuntimeProvider)
            ? resolved.options.modelProvider?.trimmedNonEmpty : nil
        let candidateOptions: [CodexAppServerModelOption]
        if let targetRuntimeProvider {
            candidateOptions = DefaultModelPreferences.options(
                for: targetRuntimeProvider, allOptions: appServerModelOptions, session: session
            )
        } else {
            // 没有关联会话且未指定助手的入口，沿用聚合目录给出的默认助手。
            let visible = appServerModelOptions.filter { !$0.hidden }
            candidateOptions = visible.isEmpty ? CodexAppServerModelOption.builtInFallback : visible
        }
        if candidateOptions.isEmpty || unavailableHarnessPin {
            // 无目录或固定供应商失效时交给提交校验，不能转到其他助手或同名路由。
            resolved.options.model = nil
            resolved.options.modelProvider = requestedHarnessProvider
            resolved.options.reasoningEffort = nil
            resolved.options = resolved.options.sanitizedForRuntimePolicy()
            return resolved
        }

        if let requestedModel = resolved.options.model?.trimmingCharacters(in: .whitespacesAndNewlines),
           !requestedModel.isEmpty,
           let matched = candidateOptions.first(where: {
               $0.model.caseInsensitiveCompare(requestedModel) == .orderedSame
                   && (!RuntimeFeatureSupport.isDeepSeek(targetRuntimeProvider)
                       || resolved.options.modelProvider == nil
                       || $0.provider == resolved.options.modelProvider)
           }) {
            // 目录命中后使用服务端返回的 canonical id/provider，避免旧草稿或跨渠道残留
            // 把不可识别 UUID/alias 直接送进 turn/start。
            resolved.options.model = matched.model
            resolved.options.modelProvider = matched.provider
            validateReasoningEffort(&resolved.options, model: matched)
            resolved.options = resolved.options.sanitizedForRuntimePolicy()
            return resolved
        }

        guard requestedHarnessProvider == nil,
              let selected = CodexAppServerModelOption.catalogDefault(in: candidateOptions) else {
            // 只保留明确选择的 provider，校验就能区分目录失配和双空值的会话继承。
            if requestedHarnessProvider != nil { resolved.options.model = nil }
            resolved.options = resolved.options.sanitizedForRuntimePolicy()
            return resolved
        }

        // app-server 的 turn/start 目前要求顶层 model 必填；模型来源必须优先使用
        // model/list 的账号默认值，只有列表不可用时才使用内置兜底，避免 iPad 硬编码旧模型踩 rollout。
        if resolved.options.runtimeProvider?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            resolved.options.runtimeProvider = Self.payloadRuntimeProvider(Self.normalizedRuntimeProvider(selected.runtimeProvider))
        }
        resolved.options.model = selected.model
        resolved.options.modelProvider = selected.provider
        validateReasoningEffort(&resolved.options, model: selected)
        resolved.options = resolved.options.sanitizedForRuntimePolicy()
        return resolved
    }

    private func validateReasoningEffort(
        _ options: inout CodexAppServerTurnOptions,
        model: CodexAppServerModelOption
    ) {
        // 只在最终型号不支持当前档位时回落，保留合法的高级选择。
        if let effort = options.reasoningEffort, ModelReasoningGridCatalog.supports(effort, option: model) { return }
        let runtime = Self.normalizedRuntimeProvider(model.runtimeProvider ?? options.runtimeProvider)
        if runtime == "codex", options.reasoningEffort == nil { return }
        let layout = ModelReasoningGridCatalog.layout(runtimeProvider: runtime, options: [model])
        options.reasoningEffort = ModelReasoningGridCatalog.preferredDefaultEffort(
            runtimeProvider: runtime, option: model, layout: layout
        )
    }

    @discardableResult
    func stagePendingGuidance(
        _ payload: CodexAppServerTurnPayload,
        sessionID: SessionID,
        clientMessageID: ClientMessageID,
        expectedTurnID: TurnID,
        hostScope: HostScope
    ) -> Bool {
        pendingGuidanceBySessionID[sessionID, default: []].append(PendingGuidanceSubmission(
            hostScope: hostScope,
            payload: payload,
            clientMessageID: clientMessageID,
            expectedTurnID: expectedTurnID,
            state: .waitingForSocket
        ))
        ensureQueuedSessionMonitoring(sessionID: sessionID)
        if let socket = socketForQueuedDispatch(sessionID: sessionID) {
            dispatchPendingGuidance(sessionID: sessionID, socket: socket)
        }
        guard queuedSessionSockets[sessionID] != nil else {
            failPendingGuidance(
                clientMessageID: clientMessageID,
                sessionID: sessionID,
                message: L10n.text("ui.websocket_is_reconnecting_please_try_again_later")
            )
            return false
        }
        return true
    }

    func trackSubmittedGuidance(
        _ payload: CodexAppServerTurnPayload,
        sessionID: SessionID,
        clientMessageID: ClientMessageID,
        expectedTurnID: TurnID,
        hostScope: HostScope
    ) {
        pendingGuidanceBySessionID[sessionID, default: []].append(PendingGuidanceSubmission(
            hostScope: hostScope,
            payload: payload,
            clientMessageID: clientMessageID,
            expectedTurnID: expectedTurnID,
            state: .awaitingAcknowledgement
        ))
    }

    /// 已提交的引导改发 turn/start 时只调整本地回显归属；pending 记录仍等待最终 outcome 收尾。
    func handleGuidanceFallbackToTurnStart(clientMessageID: ClientMessageID, sessionID: SessionID) {
        conversationStore.releaseGuidanceForTurnStart(clientMessageID: clientMessageID, sessionID: sessionID)
    }

    func hasPendingGuidance(
        clientMessageID: ClientMessageID,
        sessionID: SessionID,
        hostScope: HostScope
    ) -> Bool {
        guard appStore.activeHostScope == hostScope else { return false }
        return pendingGuidanceBySessionID[sessionID]?.contains {
            $0.clientMessageID == clientMessageID && $0.hostScope == hostScope
        } == true
    }

    func dispatchPendingGuidance(
        sessionID: SessionID,
        socket: any SessionWebSocketClient
    ) {
        let waitingClientMessageIDs = (pendingGuidanceBySessionID[sessionID] ?? []).compactMap { item in
            item.state == .waitingForSocket ? item.clientMessageID : nil
        }
        for clientMessageID in waitingClientMessageIDs {
            guard let index = pendingGuidanceBySessionID[sessionID]?.firstIndex(where: {
                $0.clientMessageID == clientMessageID
            }) else { continue }
            let item = pendingGuidanceBySessionID[sessionID]![index]
            guard item.hostScope == appStore.activeHostScope else {
                pendingGuidanceBySessionID[sessionID]?.remove(at: index)
                continue
            }
            // 先标记为等待 ACK，防止同步失败回调与 sendGuidance 返回值重复派发。
            pendingGuidanceBySessionID[sessionID]![index].state = .awaitingAcknowledgement
            guard socket.sendGuidance(
                item.payload,
                clientMessageID: item.clientMessageID,
                expectedTurnID: item.expectedTurnID
            ) else {
                failPendingGuidance(
                    clientMessageID: item.clientMessageID,
                    sessionID: sessionID,
                    message: L10n.text("ui.sending_failed_websocket_not_connected")
                )
                continue
            }
            freshEmptyHistorySignatureBySessionID.removeValue(forKey: sessionID)
        }
        if pendingGuidanceBySessionID[sessionID]?.isEmpty == true {
            pendingGuidanceBySessionID.removeValue(forKey: sessionID)
        }
    }

    @discardableResult
    func finishPendingGuidance(
        clientMessageID: ClientMessageID,
        sessionID: SessionID
    ) -> Bool {
        guard let index = pendingGuidanceBySessionID[sessionID]?.firstIndex(where: {
            $0.clientMessageID == clientMessageID
        }) else { return false }
        pendingGuidanceBySessionID[sessionID]?.remove(at: index)
        if pendingGuidanceBySessionID[sessionID]?.isEmpty == true {
            pendingGuidanceBySessionID.removeValue(forKey: sessionID)
        }
        return true
    }

    @discardableResult
    func acceptPendingGuidance(
        clientMessageID: ClientMessageID,
        sessionID: SessionID
    ) -> Bool {
        guard finishPendingGuidance(clientMessageID: clientMessageID, sessionID: sessionID) else {
            return false
        }
        conversationStore.updateSendStatus(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            status: .sent
        )
        conversationStore.compactTurnPayloadAfterSendAccepted(
            clientMessageID: clientMessageID,
            sessionID: sessionID
        )
        stopQueuedSessionMonitoringIfIdle(sessionID: sessionID)
        return true
    }

    @discardableResult
    func failPendingGuidance(
        clientMessageID: ClientMessageID,
        sessionID: SessionID,
        message: String
    ) -> Bool {
        guard finishPendingGuidance(clientMessageID: clientMessageID, sessionID: sessionID) else {
            return false
        }
        conversationStore.updateSendStatus(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            status: .failed
        )
        clearSessionListProjection(sessionID: sessionID, clientMessageID: clientMessageID)
        clearSessionRecentActivityProjection(sessionID: sessionID, clientMessageID: clientMessageID)
        clearForegroundActivity(sessionID: sessionID)
        setErrorMessage(L10n.format("ui.sending_failed_value", message), sessionID: sessionID)
        stopQueuedSessionMonitoringIfIdle(sessionID: sessionID)
        return true
    }

    @discardableResult
    func failPendingGuidanceConnection(sessionID: SessionID, message: String) -> Bool {
        let items = pendingGuidanceBySessionID[sessionID] ?? []
        for item in items where item.hostScope == appStore.activeHostScope {
            switch item.state {
            case .waitingForSocket:
                _ = failPendingGuidance(
                    clientMessageID: item.clientMessageID,
                    sessionID: sessionID,
                    message: message
                )
            case .awaitingAcknowledgement:
                guard finishPendingGuidance(
                    clientMessageID: item.clientMessageID,
                    sessionID: sessionID
                ) else { continue }
                conversationStore.updateSendStatus(
                    clientMessageID: item.clientMessageID,
                    sessionID: sessionID,
                    status: .uncertain
                )
                clearForegroundActivity(sessionID: sessionID)
                setErrorMessage(nil)
                setStatusMessage(L10n.text("ui.sending_result_pending_confirmation"))
                stopQueuedSessionMonitoringIfIdle(sessionID: sessionID)
            }
        }
        return !items.isEmpty
    }

    func failAllPendingGuidance() {
        let sessionIDs = Array(pendingGuidanceBySessionID.keys)
        for sessionID in sessionIDs {
            _ = failPendingGuidanceConnection(
                sessionID: sessionID,
                message: L10n.text("ui.sending_failed_websocket_not_connected")
            )
        }
        // 切电脑后当前 namespace 已改变；剩余项必须按捕获的 Profile 回写旧消息，
        // 不能留下永久 sending，也不能污染新电脑中相同 session/clientMessageID 的消息。
        for (sessionID, items) in pendingGuidanceBySessionID {
            for item in items {
                conversationStore.updateSendStatus(
                    clientMessageID: item.clientMessageID,
                    scopedSessionID: ScopedSessionID(profileID: item.hostScope.profileID, sessionID: sessionID),
                    status: item.state == .waitingForSocket ? .failed : .uncertain
                )
            }
        }
        pendingGuidanceBySessionID.removeAll()
    }
}
