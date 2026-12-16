import Foundation

enum IdleWriterStep: Equatable {
    case unsupported, busy, observing, desktop, rebound, historyAdvanced
}

extension CodexAppServerSessionRuntime {
    func supportsIdleRelease(_ config: CodexAppServerConfigResponse) -> Bool {
        let methods = ["thread/read", "thread/unsubscribe", "thread/queue/list", "thread/queue/add", "thread/items/list"]
        return runtimeProvider == "codex" && config.runtime.transport.lowercased() == "local"
            && methods.allSatisfy { runtimeSupportsMethod($0, in: config) }
    }

    func configuringIdleRelease(
        _ request: CodexAppServerRequestSpec, config: CodexAppServerConfigResponse
    ) -> CodexAppServerRequestSpec {
        guard supportsIdleRelease(config),
              runtimeGatewayChannel(in: config)?.capabilities?["release_writer_when_idle"] == true,
              var params = request.params?.objectValue else { return request }
        if request.method == "thread/resume" {
            guard let id = params["threadId"]?.stringValue, let session = contextsBySessionID[id]?.session,
                  session.allowsDirectInput, !session.isSubagentThread else { return request }
        } else if request.method != "thread/start" {
            return request
        }
        params["mimiReleaseWriterWhenIdle"] = .bool(true)
        return CodexAppServerRequestSpec(method: request.method, params: .object(params))
    }

    func finishWriterOperation(_ id: SessionID) {
        let remaining = writerOperationCounts[id, default: 1] - 1
        writerOperationCounts[id] = remaining > 0 ? remaining : nil
        scheduleThreadUnsubscribeAfterSubmissionIfNeeded(sessionID: id)
    }

    // 压缩、审查、目标等操作也可能启动新一轮。已让出的前台线程必须先恢复监听。
    func sendThreadOperation(_ request: CodexAppServerRequestSpec) async throws -> CodexAppServerJSONValue? {
        guard let config, supportsIdleRelease(config), let id = request.params?["threadId"]?.stringValue,
              let context = contextsBySessionID[id], threadSubscriptionLeaseBySessionID[id]?.wantsEvents == true,
              context.session.allowsDirectInput, !context.session.isSubagentThread else {
            return try await sendRecoveringFromStaleInitialization(request)
        }
        writerOperationCounts[id, default: 0] += 1
        defer { finishWriterOperation(id) }
        let builder = CodexAppServerRequestBuilder(
            allowlistedProjects: projectsIncludingSessionContext(config.projects, context: context)
        )
        try await ensureThreadResumedOnConnection(
            sessionID: id, cwd: context.cwd, builder: builder, connection: try await ensureConnection()
        )
        return try await sendRecoveringFromStaleInitialization(request)
    }

    func waitForIdleWriterRelease(_ id: SessionID) async throws {
        // 退订结果未知时也必须重新 resume，不能沿用可能已失效的绑定。
        if let task = idleWriterReleases[id] { _ = await task.result }
        try Task.checkCancellation()
    }

    private func canCheckIdleWriter(_ id: SessionID, observingOnly: Bool) -> Bool {
        guard let context = contextsBySessionID[id], !hasTurnSubmissionInFlight(sessionID: id),
              threadResumeTasksBySessionID[id] == nil,
              idleWriterReleases[id] == nil, threadPermissionUpdateTasks[id] == nil,
              turnInterruptRecoveryTasksBySessionID[id] == nil, mimiTaskExpectedDeliveries[id] == nil,
              !mimiTaskRequests.keys.contains(where: { $0.threadID == id }),
              !pendingApprovalRequestsByID.values.contains(where: { approvalSessionID(for: $0) == id }),
              !pendingUserInputRequestsByID.values.contains(where: { approvalSessionID(for: $0) == id })
        else { return false }
        // 列表可能先于 thread/read 报告运行或等待审批。只允许已让权的线程继续确认上游状态，
        // 不能用这条例外退订，也不能把已恢复的订阅再次当成让权状态。
        if observingOnly {
            return idleWriterObservedAt[id] != nil && !threadsResumedOnConnection.contains(id)
                && context.session.allowsDirectInput && !context.session.isSubagentThread
        }
        return context.activeTurnID == nil && context.session.canYieldIdleWriter
    }

    // 只撤销当前线程的上游订阅，保留本地事件通道和页面租约。观察期间不重连、不抢 writer；
    // 若同共享后台上的其他客户端重新激活了会话，则自动恢复实时订阅并同步增量历史。
    func idleWriterStep(
        sessionID id: SessionID,
        hasPersistedHistory: Bool = false,
        mayRelease: @escaping @MainActor @Sendable () -> Bool = { true }
    ) async throws -> IdleWriterStep {
        guard let config, supportsIdleRelease(config) else { return .unsupported }
        let observingOnly = idleWriterObservedAt[id] != nil
        guard let connection, let lease = threadSubscriptionLeaseBySessionID[id], lease.wantsEvents,
              let context = contextsBySessionID[id], !Task.isCancelled,
              canCheckIdleWriter(id, observingOnly: observingOnly) else { return .busy }
        func stillWatching() -> Bool {
            !Task.isCancelled && self.connection === connection
                && threadSubscriptionLeaseBySessionID[id] == lease
                && canCheckIdleWriter(id, observingOnly: observingOnly)
        }
        func stillIdle() -> Bool {
            stillWatching() && canCheckIdleWriter(id, observingOnly: false)
        }
        let builder = CodexAppServerRequestBuilder(
            allowlistedProjects: projectsIncludingSessionContext(config.projects, context: context)
        )
        let read = try await connection.send(builder.threadRead(threadID: id))
        guard stillWatching(), let thread = threadObject(from: read), thread["id"]?.stringValue == id,
              let status = thread["status"]?["type"]?.stringValue else { return .busy }
        if context.session.allowsDirectInput, !context.session.isSubagentThread {
            desktopQueueAuthorizedThreads.insert(id)
        }
        let remoteUpdatedAt = date(from: thread["updatedAt"])
        let observedAt = idleWriterObservedAt[id] ?? context.session.updatedAt ?? .distantPast
        let remoteAdvanced = remoteUpdatedAt.map { $0 > observedAt } ?? false
        func recordUpdatedAt() {
            guard let remoteUpdatedAt else { return }
            if let previous = idleWriterObservedAt[id], remoteUpdatedAt > previous {
                idleWriterObservedAt[id] = remoteUpdatedAt
            }
            guard var current = contextsBySessionID[id],
                  remoteUpdatedAt > (current.session.updatedAt ?? .distantPast) else { return }
            current.session.updatedAt = remoteUpdatedAt
            contextsBySessionID[id] = current
        }

        if status == "notLoaded" {
            pendingIdleUnsubscribes.remove(id)
            threadsResumedOnConnection.remove(id)
            idleWriterObservedAt[id] = observedAt
            // 占用提示只是线索。必须由服务端明确拒绝 resume 才切到桌面队列。
            guard thread["writerHeldElsewhere"]?.boolValue == true else {
                if remoteAdvanced {
                    recordUpdatedAt()
                    return .historyAdvanced
                }
                return .observing
            }
            do {
                try await ensureThreadResumedOnConnection(
                    sessionID: id, cwd: context.cwd, builder: builder, connection: connection
                )
                recordUpdatedAt()
                return remoteAdvanced ? .rebound : .busy
            } catch {
                guard stillWatching(), case CodexAppServerConnectionError.appServer(let response) = error,
                      response.code == -32600,
                      SessionStore.isCodexActiveWriterConflict(error.localizedDescription) else { throw error }
                return .desktop
            }
        }

        // 退订响应丢失时，不能假定仍在监听。共享后台活跃时先恢复，空闲时才补退订。
        if !threadsResumedOnConnection.contains(id)
            && (status != "idle" || !pendingIdleUnsubscribes.contains(id) || remoteAdvanced) {
            // Mimi 已主动退订，但共享后台中该线程仍被加载：说明同后台其他客户端（如终端 / Desktop SSH）
            // 正在使用或刚完成一轮。活跃时立刻恢复实时订阅和审批推送，空闲但时间推进时补拉历史。
            if status != "idle" {
                do {
                    try await ensureThreadResumedOnConnection(
                        sessionID: id, cwd: context.cwd, builder: builder, connection: connection
                    )
                    recordUpdatedAt()
                    return .rebound
                } catch {
                    guard stillWatching(), case CodexAppServerConnectionError.appServer(let response) = error,
                          response.code == -32600,
                          SessionStore.isCodexActiveWriterConflict(error.localizedDescription) else { throw error }
                    return .desktop
                }
            }
            if remoteAdvanced {
                recordUpdatedAt()
                return .historyAdvanced
            }
            return .observing
        }

        // 空白 thread/start 也会报告 idle 且已有 path，但尚无可恢复的 rollout；
        // 纯图片首轮可能没有文本 preview，因此同时接受已确认历史或已落盘 turns 作为依据。
        let hasPersistedTurn = hasPersistedHistory
            || thread["preview"]?.stringValue?.isEmpty == false
            || thread["turns"]?.arrayValue?.isEmpty == false
        guard status == "idle", hasPersistedTurn else { return .observing }
        guard await mayRelease(), stillIdle() else { return .busy }
        let page = try await connection.send(builder.threadQueueList(threadID: id, limit: 1))
        guard page?["data"]?.arrayValue?.isEmpty == true,
              page?["nextCursor"]?.stringValue?.isEmpty != false, await mayRelease(), stillIdle(),
              threadsResumedOnConnection.contains(id) || pendingIdleUnsubscribes.contains(id) else { return .busy }

        // 从这里开始，页面取消也应让退订走完，避免迟到的 unsubscribe 覆盖下一次发送的 resume。
        idleWriterObservedAt[id] = observedAt
        threadsResumedOnConnection.remove(id)
        let task = Task {
            defer { idleWriterReleases[id] = nil }
            do {
                let result = try await connection.send(builder.threadUnsubscribe(threadID: id))
                guard let status = result?["status"]?.stringValue,
                      CodexAppServerThreadUnsubscribeStatus(rawValue: status) != nil else {
                    throw AgentAPIError.invalidResponse
                }
                if self.connection === connection { pendingIdleUnsubscribes.remove(id) }
            } catch {
                // 下次仍须重新确认本线程空闲、队列为空，才能补退订。发送路径始终重新 resume。
                if self.connection === connection && threadSubscriptionLeaseBySessionID[id] == lease {
                    pendingIdleUnsubscribes.insert(id)
                }
                throw error
            }
        }
        idleWriterReleases[id] = task
        try await task.value
        return .observing
    }
}

extension AgentSession {
    var canYieldIdleWriter: Bool {
        allowsDirectInput && !isSubagentThread && !isRunning && activeTurnID == nil
            && pendingApproval == nil && pendingUserInput == nil && goal?.status != .active
    }
}
