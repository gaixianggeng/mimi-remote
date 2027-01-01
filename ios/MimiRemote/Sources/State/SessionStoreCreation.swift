import Foundation

/// 新会话与本地草稿共用的目标偏好键，保证宽屏弹窗与紧凑端直达草稿同步记忆最近项目和助手。
enum NewSessionTargetPreferences {
    static let lastWorkspaceIDKey = "newSession.lastWorkspaceID"
    static let lastRuntimeIDKey = "newSession.lastRuntime"
}

// 创建会话、维护本地草稿，并在确认后迁移临时会话的活动状态。
extension SessionStore {
    /// 主机尚无已打开目录时，本地草稿用空字符串标识“待选目录”占位。
    static let unassignedDraftProjectID = ""
    @discardableResult
    func createSession(
        projectID: String,
        prompt: String,
        resume: AgentSession?,
        clientMessageID: ClientMessageID? = nil,
        runtimeProvider: String? = nil
    ) async -> Bool {
        var payload = CodexAppServerTurnPayload(prompt: prompt)
        if let runtimeProvider, !runtimeProvider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload.options.runtimeProvider = runtimeProvider
        }
        return await createSession(projectID: projectID, payload: payload, resume: resume, clientMessageID: clientMessageID)
    }

    @discardableResult
    func createSession(
        projectID: String,
        payload: CodexAppServerTurnPayload,
        resume: AgentSession?,
        clientMessageID: ClientMessageID? = nil,
        permissionSelection: ComposerPermissionSelectionSnapshot? = nil,
        initialGoalObjective: String? = nil,
        replacingLocalDraft localDraft: AgentSession? = nil,
        submissionContext suppliedSubmissionContext: TurnSubmissionContext? = nil,
        ifCurrent expectedSelectionLease: SessionSelectionLease? = nil,
        mimiTaskProposal: MimiTaskProposalRequest? = nil,
        modelAlreadyResolved: Bool = false
    ) async -> Bool {
        let createIntent = expectedSelectionLease
            ?? suppliedSubmissionContext?.selectionLease
            ?? reserveSelectionIntent()
        let hostScope = suppliedSubmissionContext?.hostScope ?? createIntent.hostScope
        guard appStore.activeHostScope == hostScope else { return false }
        let submissionContext = suppliedSubmissionContext ?? TurnSubmissionContext(
            hostScope: hostScope,
            selectionLease: createIntent,
            projectID: projectID,
            session: localDraft ?? resume
        )
        let draftLease = localDraft.map { HostSessionLease(hostScope: hostScope, sessionID: $0.id) }
        if let draftLease {
            guard submittingLocalDrafts.insert(draftLease).inserted else { return false }
        }
        defer {
            if let draftLease { submittingLocalDrafts.remove(draftLease) }
        }
        // 空会话只执行 thread/start，没有 turn/start；提前拉 model/list 既不会影响线程创建，
        // 还会在远程链路上平白增加一次串行往返。只有真正要发送首轮输入时才解析模型。
        let payload = payload.isEmpty || modelAlreadyResolved
            ? payload
            : await payloadResolvingRequiredModel(payload, submissionContext: submissionContext)
        guard appStore.activeHostScope == hostScope else { return false }
        if !payload.isEmpty, let resume, isReadOnlyForSubmission(resume) {
            if isSelectionLeaseCurrent(createIntent) { setErrorMessage(L10n.text("ui.read_only")) }
            return false
        }
        if !payload.isEmpty, let error = RuntimeFeatureSupport.submissionError(for: payload, session: submissionContext.session) {
            if isSelectionLeaseCurrent(createIntent) { setErrorMessage(error) }
            return false
        }
        if !payload.isEmpty,
           let notice = CodexQuotaNotice.make(
               rateLimit: submissionContext.session?.rateLimit,
               errorMessage: errorMessage
           ),
           notice.blocksSending {
            if isSelectionLeaseCurrent(createIntent) {
                setErrorMessage(notice.message)
            }
            return false
        }
        var projectID = projectID
        guard let workspace = ensureWorkspaceForKnownProjectID(projectID) else {
            if isSelectionLeaseCurrent(createIntent) {
                setErrorMessage(L10n.text("ui.the_workspace_has_expired_please_reopen_it"))
            }
            return false
        }
        projectID = workspace.id
        if resume == nil, payload.isEmpty {
            return createLocalDraftSession(
                projectID: projectID,
                runtimeProvider: payload.options.runtimeProvider,
                ifCurrent: createIntent
            )
        }
        let requestedLocalDraft = localDraft
        let localDraft = requestedLocalDraft.flatMap { draft -> AgentSession? in
            guard draft.isLocalDraft,
                  draft.projectID == projectID else {
                return nil
            }
            return draft
        }
        if requestedLocalDraft != nil, localDraft == nil {
            return false
        }
        let prompt = payload.previewText
        let optimisticSessionID = localDraft?.id ?? optimisticSessionID(
            projectID: projectID,
            resume: resume,
            clientMessageID: clientMessageID,
            prompt: prompt
        )
        var registeredPermissionBoundaryClientMessageID: ClientMessageID?
        if permissionSelection?.requiresNewTurn == true,
           let permissionSelection,
           let clientMessageID,
           let optimisticSessionID {
            guard mutateAndPersistQueuedTurns({
                pendingPermissionTurnBoundariesBySessionID[optimisticSessionID, default: []].append(
                    PendingPermissionTurnBoundary(
                        sessionID: optimisticSessionID,
                        clientMessageID: clientMessageID,
                        permissionSelection: permissionSelection
                    )
                )
            }) else {
                return false
            }
            registeredPermissionBoundaryClientMessageID = clientMessageID
        }
        defer {
            if appStore.activeHostScope == hostScope,
               let registeredPermissionBoundaryClientMessageID {
                _ = mutateAndPersistQueuedTurns {
                    guard let location = pendingPermissionTurnBoundaryLocation(
                        clientMessageID: registeredPermissionBoundaryClientMessageID
                    ) else {
                        return
                    }
                    _ = removePendingPermissionTurnBoundary(
                        sessionID: location.sessionID,
                        clientMessageID: registeredPermissionBoundaryClientMessageID
                    )
                }
            }
        }
        var optimisticSelectionLease: SessionSelectionLease?
        if let optimisticSessionID {
            // 本地草稿或带首轮输入的新会话先发布运行态占位；服务端确认后再用
            // client_message_id 合并本地气泡并迁移到真实 session_id。
            if resume == nil {
                upsert(makeOptimisticSession(
                    id: optimisticSessionID,
                    projectID: projectID,
                    prompt: prompt,
                    runtimeProvider: payload.options.runtimeProvider
                ))
            }
            optimisticSelectionLease = commitSelection(
                projectID: projectID,
                sessionID: optimisticSessionID,
                reason: .userOpen,
                ifCurrent: createIntent
            )
            insertExpandedProjectID(projectID)
            if let clientMessageID {
                conversationStore.appendLocalUser(prompt, sessionID: optimisticSessionID, clientMessageID: clientMessageID, sendStatus: .sending, turnPayload: payload)
                setSessionListProjection(sessionID: optimisticSessionID, preview: prompt, source: .localUser, clientMessageID: clientMessageID)
                setForegroundActivity(.waitingForAssistant, sessionID: optimisticSessionID)
            } else if resume == nil {
                // 新建空会话同样属于用户最近操作；没有消息投影时单独建立排序保护。
                setSessionRecentActivityProjection(sessionID: optimisticSessionID, clientMessageID: nil)
            }
        }

        let creationLoadingLease = optimisticSelectionLease ?? createIntent
        if isSelectionLeaseCurrent(creationLoadingLease) {
            sessionCreationLoadingLease = creationLoadingLease
            isLoading = true
        }
        defer {
            // 旧请求的 ACK 不能清除用户切换后启动的新请求的 loading。
            if appStore.activeHostScope == hostScope,
               sessionCreationLoadingLease == creationLoadingLease {
                sessionCreationLoadingLease = nil
                isLoading = false
            }
        }

        do {
            guard appStore.activeHostScope == hostScope else { return false }
            let client = try clientFactory()
            // 旧版缓存的 Harness 历史项没有 resumeID；原生 sessionId 本身就是续聊身份。
            let nativeResumeID = resume.flatMap { session in
                Self.normalizedRuntimeProvider(session.runtimeProvider ?? session.source) == Self.nativeHarnessRuntimeProvider
                    ? session.id : nil
            }
            let request = CreateSessionRequest(
                projectID: projectID,
                projectPath: workspace.path,
                projectName: workspace.name,
                rootProjectID: workspace.rootProjectID,
                prompt: prompt,
                input: payload.input,
                turnOptions: payload.options,
                initialGoalObjective: initialGoalObjective,
                resumeID: resume?.resumeID ?? nativeResumeID ?? "",
                clientMessageID: clientMessageID,
                mimiTaskProposal: mimiTaskProposal
            )
            let response: CreateSessionResponse
            var initialTurnError: Error?
            do {
                response = try await client.createSession(request)
            } catch let failure as PiInitialTurnFailure {
                // thread/start 已成功，先按正常流程迁移选择与回显；不能把它退回可再次新建的草稿。
                response = failure.response
                initialTurnError = failure.underlying
            }
            guard appStore.activeHostScope == hostScope else { return false }
            var responseSession = self.session(response.session, in: workspace)
            if responseSession.id == nativeResumeID, responseSession.harnessModelSelection == nil {
                responseSession.harnessModelSelection = sessionsByID[responseSession.id]?.harnessModelSelection
                    ?? resume?.harnessModelSelection
            }
            let queuesInitialInput = response.requiresQueuedInitialInput == true
            let initialInputAlreadyStarted = response.initialInputAlreadyStarted == true
            if let clientMessageID {
                migratePendingPermissionTurnBoundary(
                    clientMessageID: clientMessageID,
                    to: responseSession.id
                )
            }

            if let optimisticSessionID,
               optimisticSessionID != responseSession.id {
                // 新建会话会从 local:<project>:<client_message_id> 切换到后端 session_id，
                // 这里迁移前台活动和本地气泡，保持列表/对话 store 解耦。
                if let clientMessageID, !initialInputAlreadyStarted {
                    conversationStore.moveLocalEcho(clientMessageID: clientMessageID, from: optimisticSessionID, to: responseSession.id)
                    moveSessionListProjection(from: optimisticSessionID, to: responseSession.id, clientMessageID: clientMessageID)
                    migrateForegroundActivity(from: optimisticSessionID, to: responseSession.id)
                    migrateRuntimeActivity(from: optimisticSessionID, to: responseSession.id)
                } else if initialInputAlreadyStarted {
                    // Bridge 已有活动 turn 或 transcript 时，这次请求只负责重新打开 child。
                    // 丢弃重试期间的占位回显，不能把原 prompt 再伪装成一条新消息。
                    clearForegroundActivity(sessionID: optimisticSessionID)
                } else {
                    moveSessionRecentActivityProjection(
                        from: optimisticSessionID,
                        to: responseSession.id,
                        clientMessageID: nil
                    )
                }
                if resume == nil {
                    // 先让真实 ID 入库，再删临时 ID。否则 sessions 的 didSet 裁剪会把刚迁移到
                    // 真实 ID 的预览/最近活动投影当成孤儿清掉，造成新会话瞬间回跳或消失。
                    upsert(responseSession)
                    let draftLease = HostSessionLease(hostScope: hostScope, sessionID: optimisticSessionID)
                    if let origin = desktopOrigins.removeValue(forKey: draftLease) {
                        desktopOrigins[HostSessionLease(hostScope: hostScope, sessionID: responseSession.id)] = origin
                    }
                    removeSession(optimisticSessionID)
                    conversationStore.reset(sessionID: optimisticSessionID)
                    logStore.reset(sessionID: optimisticSessionID)
                }
            }
            upsert(responseSession)
            if resume == nil {
                // 创建成功时工作区和 runtime 都已由服务端确认。全局发现随后会把这个 ID 纳入
                // controlledGlobalSessionIDs，此后目录归属只认 cwd 查询登记；而普通刷新会跳过
                // “当前且已有会话”的工作区，登记永远补不上，新会话就会从工作区列表消失。
                // 这里直接用创建结果登记归属，不放宽任何授权判断。
                recordWorkspaceCreatedSession(
                    responseSession,
                    in: workspace,
                    runtimeProvider: responseSession.runtimeProvider ?? responseSession.source
                )
            }
            setSessionControlState(resume == nil ? .ipadOwned : .takenOver, sessionID: responseSession.id)
            insertExpandedProjectID(responseSession.projectID)

            if queuesInitialInput, let clientMessageID {
                let intent: QueuedTurnIntent = payload.options.collaborationMode == .plan
                    ? .plan
                    : .standard
                let item = QueuedTurnEntry(
                    sessionID: responseSession.id,
                    projectID: responseSession.projectID,
                    payload: payload,
                    clientMessageID: clientMessageID,
                    intent: intent,
                    expectedTurnID: responseSession.activeTurnID,
                    requiresFreshTurn: permissionSelection?.requiresNewTurn == true ? true : nil
                )
                guard mutateAndPersistQueuedTurns({
                    if queuedRunningTurnsBySessionID[responseSession.id]?.contains(where: {
                        $0.clientMessageID == clientMessageID
                    }) != true {
                        queuedRunningTurnsBySessionID[responseSession.id, default: []].append(item)
                    }
                }) else {
                    throw AgentAPIError.invalidResponse
                }
            }

            // 用户重入同一个占位时，身份迁移应跟随当前选择；仍停在其他会话时不抢回页面。
            let completionSelectionLease = resume == nil && optimisticSessionID != nil
                && selectedSessionID == optimisticSessionID
                ? currentSelectionLease() : optimisticSelectionLease
            let responseSelectionLease: SessionSelectionLease?
            if let optimisticSessionID, let optimisticSelectionLease = completionSelectionLease {
                if optimisticSessionID == responseSession.id {
                    responseSelectionLease = isSelectionLeaseCurrent(optimisticSelectionLease)
                        ? optimisticSelectionLease
                        : nil
                } else {
                    responseSelectionLease = replaceSelectionIfCurrent(
                        from: optimisticSessionID,
                        to: responseSession,
                        lease: optimisticSelectionLease
                    )
                }
            } else {
                responseSelectionLease = commitSelection(
                    projectID: responseSession.projectID,
                    sessionID: responseSession.id,
                    reason: .userOpen,
                    ifCurrent: createIntent
                )
            }

            if let initialTurnError {
                // 只有线程身份得到确认，原消息仍须可重试。已到达的真实 turn 事件继续由订阅对账。
                if let clientMessageID {
                    conversationStore.updateSendStatus(clientMessageID: clientMessageID, sessionID: responseSession.id, status: .failed)
                    clearSessionListProjection(sessionID: responseSession.id, clientMessageID: clientMessageID)
                    clearSessionRecentActivityProjection(sessionID: responseSession.id, clientMessageID: clientMessageID)
                }
                clearForegroundActivity(sessionID: responseSession.id)
                if let responseSelectionLease, isSelectionLeaseCurrent(responseSelectionLease) {
                    if responseSession.isRunning { connectWebSocket(responseSession) }
                    setErrorMessage(for: initialTurnError)
                }
                return false
            }

            // 非队列发送在 create/resume 响应中已经拿到 turn ACK，历史补拉不应延迟确认。
            // 原生队列响应只代表会话已准备好，仍须等待真正发送输入后的 ACK。
            if !prompt.isEmpty, !queuesInitialInput, !initialInputAlreadyStarted {
                if let clientMessageID {
                    conversationStore.updateSendStatus(clientMessageID: clientMessageID, sessionID: responseSession.id, status: .sent)
                    conversationStore.compactTurnPayloadAfterSendAccepted(clientMessageID: clientMessageID, sessionID: responseSession.id)
                } else {
                    conversationStore.appendLocalUser(
                        prompt,
                        sessionID: responseSession.id,
                        clientMessageID: nil,
                        sendStatus: .sent,
                        turnPayload: payload.retainedAfterAcceptedSend()
                    )
                }
                setForegroundActivity(.waitingForAssistant, sessionID: responseSession.id)
            }

            // 历史 resume 仍先建立 canonical 快照，再订阅实时事件，保持 snapshot/live 对账顺序。
            // 新线程的首轮内容由本地回显和 buffered event replay 承接；turn/start 刚 ACK 时 rollout
            // 可能尚未可读，此时同步请求完整历史只会制造 no-rollout/超时竞态。
            let didLoadInitialHistory: Bool
            if responseSelectionLease == nil {
                // 用户已经切走：保留服务端创建结果和本地投影，历史在再次打开时按需补拉。
                didLoadInitialHistory = false
            } else if hasLoadedFullHistorySnapshot(sessionID: responseSession.id) {
                // 用户刚从历史列表进入时可复用已有快照，避免同一会话立刻再打一次 full。
                didLoadInitialHistory = true
            } else if resume != nil {
                didLoadInitialHistory = await loadHistoryIfNeeded(for: responseSession)
            } else if initialInputAlreadyStarted, !responseSession.isRunning {
                // 已完成的首次任务有 transcript，重试只打开同一 child，并立即恢复其权威历史。
                didLoadInitialHistory = await loadHistoryIfNeeded(for: responseSession)
            } else if payload.isEmpty {
                // 新建空 thread 在首个 turn 前没有 rollout。把当前空快照标成已加载，前台恢复时
                // 就不会误打 thread/turns/list 并把 no-rollout 错报成“大历史加载失败”；首个 turn
                // 会改变 updatedAt/revision/lastSeq，届时签名自然失效并允许正常补拉。
                markEmptyHistoryLoaded(for: responseSession)
                didLoadInitialHistory = true
            } else {
                // 非空新线程不能标成“已加载空历史”，否则重新进入时可能跳过真正的历史补拉。
                // 保持未加载状态，当前首轮直接连接事件流，后续刷新或重新进入再做权威对账。
                didLoadInitialHistory = false
            }
            guard appStore.activeHostScope == hostScope else { return false }
            if prompt.isEmpty {
                conversationStore.appendSystem(L10n.text("ui.an_interactive_session_has_been_started"), sessionID: responseSession.id)
            }
            if let firstMessage = response.firstMessage {
                conversationStore.completeMessage(firstMessage, metadata: .empty, fallbackSessionID: responseSession.id)
                if firstMessage.role == .assistant {
                    setSessionListProjection(sessionID: responseSession.id, preview: firstMessage.content, source: .localAssistant, clientMessageID: nil)
                    clearForegroundActivity(sessionID: responseSession.id)
                }
            }
            // 历史已成为 canonical 快照后，WS 只需要补连接状态；否则 buffered content replay
            // 会把同一 turn 的过程卡再次 append 到时间线。历史加载失败时仍保留 replay，避免漏消息。
            if let responseSelectionLease,
               isSelectionLeaseCurrent(responseSelectionLease) {
                let shouldReplayBufferedEvents = resume == nil || !didLoadInitialHistory
                connectWebSocket(
                    responseSession,
                    replayBufferedEvents: shouldReplayBufferedEvents,
                    allowNonRunning: resume == nil && !payload.isEmpty
                )
                // 恢复反馈属于页面生命周期状态，不是服务端 transcript 内容，避免它参与历史排序。
                setStatusMessage(
                    resume == nil ? L10n.text("ui.session_started") : L10n.text("ui.this_historical_conversation_has_been_continued"),
                    presentation: .silent
                )
                setErrorMessage(nil)
            }
            if queuesInitialInput {
                // thread/start 等待期间即使用户切换了会话，首条输入也已持久化，
                // 必须用独立会话监听继续 queue/add，不能依赖当前 selection。
                ensureQueuedSessionMonitoring(sessionID: responseSession.id)
                dispatchNextQueuedRunningTurnIfIdle(sessionID: responseSession.id)
            }
            registeredPermissionBoundaryClientMessageID = nil
            return true
        } catch {
            guard appStore.activeHostScope == hostScope else { return false }
            if case CodexAppServerSessionRuntimeError.activeTurnConflict(
                let authoritativeSession,
                let activeTurnID
            ) = error,
               resume != nil {
                // resume 快照已经证明旧 turn 仍在运行。这里只回滚本次未送达的新消息，
                // 不能把复用原 ID 的真实会话写成 failed，也不能清掉原审批/补充问题。
                var recoveredSession = authoritativeSession
                recoveredSession.status = "running"
                recoveredSession.activeTurnID = activeTurnID
                recoveredSession = sessionPreservingActiveApproval(recoveredSession)
                // 电脑端开始的新一轮要压过本机上一轮的完成标记，下一条消息才会排队；
                // 等待期间这一轮已在本地完成时，冲突快照是旧的，仍按已完成写入（#805）。
                let conflictIsCurrent = releaseLocalCompletionMark(forConflict: recoveredSession)
                upsert(recoveredSession)
                if let optimisticSessionID, let clientMessageID {
                    conversationStore.updateSendStatus(
                        clientMessageID: clientMessageID,
                        sessionID: optimisticSessionID,
                        status: .failed
                    )
                    clearSessionListProjection(
                        sessionID: optimisticSessionID,
                        clientMessageID: clientMessageID
                    )
                    clearSessionRecentActivityProjection(
                        sessionID: optimisticSessionID,
                        clientMessageID: clientMessageID
                    )
                }
                if let optimisticSelectionLease,
                   isSelectionLeaseCurrent(optimisticSelectionLease) {
                    connectWebSocket(recoveredSession, replayBufferedEvents: true)
                    setStatusMessage(conflictIsCurrent
                        ? L10n.text("ui.a_reply_is_still_in_progress_this_message_was_not_sent")
                        : L10n.text("ui.the_reply_just_finished_this_message_was_not_sent_please_retry"))
                    setErrorMessage(nil)
                }
                return false
            }
            if let optimisticSessionID {
                if let clientMessageID {
                    conversationStore.updateSendStatus(clientMessageID: clientMessageID, sessionID: optimisticSessionID, status: .failed)
                    clearSessionListProjection(sessionID: optimisticSessionID, clientMessageID: clientMessageID)
                }
                clearSessionRecentActivityProjection(sessionID: optimisticSessionID, clientMessageID: clientMessageID)
                if let localDraft {
                    // 首发失败不销毁草稿，也不能把它改成普通 failed 会话；用户修正配置或
                    // 网络恢复后应能直接重试，且重试仍然是 thread/start 而不是 thread/resume。
                    upsert(localDraft)
                    setSessionRecentActivityProjection(sessionID: localDraft.id, clientMessageID: nil)
                } else {
                    updateSession(optimisticSessionID) { item in
                        item.status = "failed"
                    }
                }
                clearForegroundActivity(sessionID: optimisticSessionID)
            }
            if let optimisticSelectionLease,
               isSelectionLeaseCurrent(optimisticSelectionLease) {
                // 保留协议原始错误进入统一出口。若先翻译成提示文案，writer 冲突标记会丢失，
                // Composer 仍会错误地保持可发送状态。
                setErrorMessage(for: error)
            }
            return false
        }
    }

    func optimisticSessionID(
        projectID: String,
        resume: AgentSession?,
        clientMessageID: ClientMessageID?,
        prompt: String
    ) -> SessionID? {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let clientMessageID else {
            return nil
        }
        if let resume {
            return resume.id
        }
        return "local:\(projectID):\(clientMessageID)"
    }

    /// 紧凑端「新建」统一入口：直接创建单活 `local:*` 草稿并推进选择，不静默失败。
    /// 当主机刚连上尚无打开目录（或未配对电脑）时创建“待选目录”本地草稿，交由草稿空态引导补选目录或连接电脑。
    @discardableResult
    func beginCompactDraftSession(
        preferredProjectID: String? = nil,
        preferredRuntimeProvider: String? = nil,
        defaults: UserDefaults = .standard
    ) -> SessionID? {
        let selectionIntent = reserveSelectionIntent()
        let resolvedProjectID = resolveCompactDraftProjectID(
            preferredProjectID: preferredProjectID,
            defaults: defaults
        )
        let resolvedRuntimeProvider = resolveCompactDraftRuntimeProvider(
            preferredRuntimeProvider: preferredRuntimeProvider,
            defaults: defaults
        )
        if let resolvedProjectID {
            _ = ensureWorkspaceForKnownProjectID(resolvedProjectID)
            defaults.set(resolvedProjectID, forKey: NewSessionTargetPreferences.lastWorkspaceIDKey)
        }
        defaults.set(resolvedRuntimeProvider, forKey: NewSessionTargetPreferences.lastRuntimeIDKey)
        guard createLocalDraftSession(
            optionalProjectID: resolvedProjectID,
            runtimeProvider: resolvedRuntimeProvider,
            ifCurrent: selectionIntent
        ) else {
            return nil
        }
        return selectedSessionID
    }

    /// 仅在本地草稿尚未发送首条消息前允许原地切换工作区与助手，保持同一个 `draft.id` 与输入草稿作用域不丢失已输入内容。
    @discardableResult
    func updateLocalDraftSession(
        sessionID: SessionID,
        projectID: String? = nil,
        runtimeProvider: String? = nil,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard let existing = sessionsByID[sessionID],
              let index = sessionIndexByID[sessionID],
              existing.isLocalDraft,
              !isAwaitingSessionCreation(existing),
              !conversationStore.messages(for: sessionID).contains(where: {
                  $0.role == .user && $0.sendStatus != .failed
              }) else {
            return false
        }

        var nextProjectID = existing.projectID
        var nextProjectName = existing.project
        var nextDir = existing.dir
        var didUpdateProject = false
        if let requestedProjectID = projectID {
            let trimmed = requestedProjectID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !unavailableWorkspaceIDs.contains(trimmed),
                  let workspace = ensureWorkspaceForKnownProjectID(trimmed),
                  !unavailableWorkspaceIDs.contains(workspace.id) else {
                return false
            }
            nextProjectID = workspace.id
            nextProjectName = workspace.name
            nextDir = workspace.path
            didUpdateProject = true
        }

        var nextRuntimeProvider = existing.runtimeProvider
        var didUpdateRuntime = false
        if let requestedRuntime = runtimeProvider {
            let trimmed = requestedRuntime.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return false
            }
            nextRuntimeProvider = Self.normalizedRuntimeProvider(trimmed)
            didUpdateRuntime = true
        }

        guard didUpdateProject || didUpdateRuntime else {
            return true
        }

        let updated = AgentSession(
            id: existing.id,
            projectID: nextProjectID,
            project: nextProjectName,
            dir: nextDir,
            title: existing.title,
            status: "draft",
            source: Self.optimisticSessionSource,
            runtimeProvider: nextRuntimeProvider,
            resumeID: nil,
            createdAt: existing.createdAt,
            updatedAt: Date()
        )
        // 不走 `upsert` 里的 `alignSessionToKnownWorkspace`：原地切项目时旧 ID 仍映射旧工作区，
        // 必须保留刚刚解析的新工作区并同步覆盖路由表。
        let prepared = sessionPreparedForStorage(updated)
        contextStore.upsert(from: prepared)
        var nextSessions = sessions
        nextSessions[index] = prepared
        sessions = nextSessions
        appStore.runtimeRoutesForActiveHost().remember(prepared)

        if didUpdateProject, !nextProjectID.isEmpty {
            defaults.set(nextProjectID, forKey: NewSessionTargetPreferences.lastWorkspaceIDKey)
            insertExpandedProjectID(nextProjectID)
            if selectedSessionID == sessionID {
                setSelectedProjectID(nextProjectID)
            }
        }
        if didUpdateRuntime, let runtime = nextRuntimeProvider {
            defaults.set(runtime, forKey: NewSessionTargetPreferences.lastRuntimeIDKey)
            if selectedSessionID == sessionID {
                invalidateNativePromptSuggestion()
            }
        }
        return true
    }

    /// 草稿断线态点击「重新连接」时先重验当前主机链路，连通后再刷新工作区与助手可用性，保留当前草稿上下文。
    func reconnectHostForCurrentDraft() async {
        guard !appStore.hasNoConfiguredHost, selectedSession?.isLocalDraft == true else { return }
        let selection = currentSelectionLease()
        if let controller = tailcatExperimentController,
           appStore.isTailcatExperimentModeEnabled,
           appStore.tailcatExperimentEndpoint == nil {
            _ = await controller.recoverRouteFromForeground(appStore: appStore)
        }
        // 重连期间用户可能已切走，旧请求不能清掉新页面的错误或替它发起刷新。
        guard isSelectionLeaseCurrent(selection) else { return }
        let connected = await appStore.preflightConnection(force: true)
        guard connected, isSelectionLeaseCurrent(selection) else { return }
        setErrorMessage(nil)
        await refreshAll(autoAttach: false)
        guard isSelectionLeaseCurrent(selection) else { return }
        _ = await checkRuntimeAvailability(expectedHostScope: selection.hostScope, now: Date())
    }

    private func resolveCompactDraftProjectID(
        preferredProjectID: String?,
        defaults: UserDefaults
    ) -> String? {
        guard !appStore.hasNoConfiguredHost else { return nil }
        // 显式项目失效时保留待选状态，只有「全部」等未指定项目的入口才可使用最近偏好。
        if let preferred = preferredProjectID?.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard !preferred.isEmpty, !unavailableWorkspaceIDs.contains(preferred),
                  let workspace = ensureWorkspaceForKnownProjectID(preferred),
                  !unavailableWorkspaceIDs.contains(workspace.id) else { return nil }
            return workspace.id
        }
        let candidates = sidebarProjects.filter { !unavailableWorkspaceIDs.contains($0.id) }
        if let lastSaved = defaults.string(forKey: NewSessionTargetPreferences.lastWorkspaceIDKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !lastSaved.isEmpty,
           candidates.contains(where: { $0.id == lastSaved }) {
            return lastSaved
        }
        if let selectedProjectID,
           candidates.contains(where: { $0.id == selectedProjectID }) {
            return selectedProjectID
        }
        return candidates.first?.id
    }

    private func resolveCompactDraftRuntimeProvider(
        preferredRuntimeProvider: String?,
        defaults: UserDefaults
    ) -> String {
        if let explicit = preferredRuntimeProvider?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            let normalized = Self.normalizedRuntimeProvider(explicit)
            if WorkspaceSessionRuntimeChoice(rawValue: normalized) != nil {
                return normalized
            }
        }
        let enabledRawValue = defaults.string(forKey: WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
        let preferredRawValue = defaults.string(forKey: WorkspaceSessionRuntimeChoice.preferenceKey)
        let lastRuntimeRawValue = defaults.string(forKey: NewSessionTargetPreferences.lastRuntimeIDKey)
        let enabledRuntimes = WorkspaceSessionRuntimeChoice.enabledRuntimeSet(from: enabledRawValue)
        let lastChoice = lastRuntimeRawValue.flatMap(WorkspaceSessionRuntimeChoice.init(rawValue:))
        let preferredChoice = WorkspaceSessionRuntimeChoice.resolvedPreferred(
            preferredRawValue: preferredRawValue,
            enabledRawValue: enabledRawValue
        )

        let confirmedAvailable = WorkspaceSessionRuntimeChoice.confirmedAvailable(
            runtimeProviders: confirmedRuntimeProviders,
            enabledRuntimes: enabledRuntimes
        )
        if !confirmedAvailable.isEmpty {
            if let lastChoice, confirmedAvailable.contains(lastChoice) {
                return lastChoice.runtimeProvider
            }
            if confirmedAvailable.contains(preferredChoice) {
                return preferredChoice.runtimeProvider
            }
            return confirmedAvailable[0].runtimeProvider
        }

        let nonUnavailable = WorkspaceSessionRuntimeChoice.allCases.filter {
            enabledRuntimes.contains($0) && !confirmedUnavailableRuntimeProviders.contains($0.runtimeProvider)
        }
        if !nonUnavailable.isEmpty {
            if let lastChoice, nonUnavailable.contains(lastChoice) {
                return lastChoice.runtimeProvider
            }
            if nonUnavailable.contains(preferredChoice) {
                return preferredChoice.runtimeProvider
            }
            return nonUnavailable[0].runtimeProvider
        }

        if let lastChoice, enabledRuntimes.contains(lastChoice) {
            return lastChoice.runtimeProvider
        }
        return preferredChoice.runtimeProvider
    }

    @discardableResult
    func createLocalDraftSession(
        projectID: String,
        runtimeProvider: String?,
        ifCurrent selectionIntent: SessionSelectionLease
    ) -> Bool {
        createLocalDraftSession(
            optionalProjectID: projectID,
            runtimeProvider: runtimeProvider,
            ifCurrent: selectionIntent
        )
    }

    @discardableResult
    func createLocalDraftSession(
        optionalProjectID: String?,
        runtimeProvider: String?,
        ifCurrent selectionIntent: SessionSelectionLease
    ) -> Bool {
        guard isSelectionLeaseCurrent(selectionIntent) else {
            return false
        }
        let normalizedProjectID = optionalProjectID?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let draftProjectID = normalizedProjectID.isEmpty
            ? Self.unassignedDraftProjectID
            : normalizedProjectID
        let draftIDPrefix = draftProjectID.isEmpty ? "pending-workspace" : draftProjectID
        // 单窗口只保留一个尚未发送的草稿。切换工作区或再次点击新建时直接丢弃旧草稿，
        // 避免侧栏积累永远无法从服务端恢复的 local:* 项。
        discardLocalDraftSessions()
        let draft = makeLocalDraftSession(
            id: "local:\(draftIDPrefix):\(UUID().uuidString)",
            projectID: draftProjectID,
            runtimeProvider: runtimeProvider
        )
        upsert(draft)
        setSessionRecentActivityProjection(sessionID: draft.id, clientMessageID: nil)
        guard commitSelection(
            projectID: draftProjectID.isEmpty ? nil : draftProjectID,
            sessionID: draft.id,
            reason: .userOpen,
            ifCurrent: selectionIntent
        ) != nil else {
            discardLocalDraft(draft)
            return false
        }
        if !draftProjectID.isEmpty {
            insertExpandedProjectID(draftProjectID)
        }
        disconnectWebSocket()
        setStatusMessage(L10n.text("ui.session_started"), presentation: .silent)
        setErrorMessage(nil)
        return true
    }

    func makeLocalDraftSession(id: SessionID, projectID: String, runtimeProvider: String?) -> AgentSession {
        let project = projectID.isEmpty ? nil : (sidebarProjectsByID[projectID] ?? projectsByID[projectID])
        return AgentSession(
            id: id,
            projectID: projectID,
            project: projectID.isEmpty ? "" : (project?.name ?? projectID),
            dir: project?.path ?? "",
            title: L10n.text("ui.new_session"),
            status: "draft",
            source: Self.optimisticSessionSource,
            runtimeProvider: runtimeProvider,
            resumeID: nil,
            createdAt: Date(),
            updatedAt: Date()
        )
    }

    func makeOptimisticSession(id: SessionID, projectID: String, prompt: String, runtimeProvider: String?) -> AgentSession {
        let project = sidebarProjectsByID[projectID] ?? projectsByID[projectID]
        let title = Self.promptTitle(prompt)
        return AgentSession(
            id: id,
            projectID: projectID,
            project: project?.name ?? projectID,
            dir: project?.path ?? "",
            title: title,
            status: "running",
            source: Self.optimisticSessionSource,
            runtimeProvider: runtimeProvider,
            resumeID: nil,
            createdAt: Date(),
            updatedAt: Date(),
            preview: prompt
        )
    }

    func discardLocalDraftSessions(except retainedSessionID: SessionID? = nil) {
        let drafts = sessions.filter { $0.isLocalDraft && $0.id != retainedSessionID }
        for draft in drafts {
            discardLocalDraft(draft)
        }
    }

    func discardLocalDraft(_ draft: AgentSession) {
        guard draft.isLocalDraft else {
            return
        }
        photoPreparations.cancel(.session(draft.id))
        conversationStore.reset(sessionID: draft.id)
        logStore.reset(sessionID: draft.id)
        removeSession(draft.id)
    }

    func removeSession(_ id: SessionID) {
        guard let index = sessionIndexByID[id] else {
            return
        }
        var next = sessions
        if !desktopOrigins.isEmpty {
            desktopOrigins = desktopOrigins.filter { $0.key.sessionID != id && $0.value != id }
        }
        next.remove(at: index)
        sessions = next
        listProjectionBySessionID.removeValue(forKey: id)
        recentActivityProjectionBySessionID.removeValue(forKey: id)
        clearRuntimeActivity(sessionID: id)
    }

    func migrateForegroundActivity(from sourceSessionID: SessionID, to targetSessionID: SessionID) {
        guard sourceSessionID != targetSessionID,
              let activity = foregroundActivityBySessionID[sourceSessionID] else {
            return
        }
        foregroundActivityBySessionID.removeValue(forKey: sourceSessionID)
        foregroundActivityBySessionID[targetSessionID] = activity
        foregroundActivityClearTasks[targetSessionID]?.cancel()
        foregroundActivityClearTasks[targetSessionID] = foregroundActivityClearTasks.removeValue(forKey: sourceSessionID)
    }

    func migrateRuntimeActivity(from sourceSessionID: SessionID, to targetSessionID: SessionID) {
        guard sourceSessionID != targetSessionID,
              let activity = runtimeActivityBySessionID[sourceSessionID] else {
            return
        }
        runtimeActivityBySessionID.removeValue(forKey: sourceSessionID)
        runtimeActivityBySessionID[targetSessionID] = activity
    }
}
