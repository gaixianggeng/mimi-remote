import Foundation

enum IdleWriterStep: Equatable {
    case unsupported, busy, observing, desktop
}

extension DesktopQueueClient {
    func idleWriterStep(sessionID: SessionID) async throws -> IdleWriterStep { .unsupported }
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

    private func canYieldWriter(_ id: SessionID) -> Bool {
        guard let context = contextsBySessionID[id], context.activeTurnID == nil,
              context.session.canYieldIdleWriter, !hasTurnSubmissionInFlight(sessionID: id),
              threadResumeTasksBySessionID[id] == nil,
              idleWriterReleases[id] == nil, threadPermissionUpdateTasks[id] == nil,
              turnInterruptRecoveryTasksBySessionID[id] == nil, mimiTaskExpectedDeliveries[id] == nil,
              !mimiTaskRequests.keys.contains(where: { $0.threadID == id }),
              !pendingApprovalRequestsByID.values.contains(where: { approvalSessionID(for: $0) == id }),
              !pendingUserInputRequestsByID.values.contains(where: { approvalSessionID(for: $0) == id })
        else { return false }
        return true
    }

    // 只撤销当前线程的上游订阅，保留本地事件通道和页面租约。观察期间不重连、不抢 writer。
    func idleWriterStep(sessionID id: SessionID) async throws -> IdleWriterStep {
        guard let config, supportsIdleRelease(config) else { return .unsupported }
        guard let connection, let lease = threadSubscriptionLeaseBySessionID[id], lease.wantsEvents,
              let context = contextsBySessionID[id], canYieldWriter(id) else { return .busy }
        func stillIdle() -> Bool {
            !Task.isCancelled && self.connection === connection
                && threadSubscriptionLeaseBySessionID[id] == lease && canYieldWriter(id)
        }
        let builder = CodexAppServerRequestBuilder(
            allowlistedProjects: projectsIncludingSessionContext(config.projects, context: context)
        )
        let read = try await connection.send(builder.threadRead(threadID: id))
        guard stillIdle(), let thread = threadObject(from: read), thread["id"]?.stringValue == id,
              let status = thread["status"]?["type"]?.stringValue else { return .busy }

        if status == "notLoaded" {
            pendingIdleUnsubscribes.remove(id)
            threadsResumedOnConnection.remove(id)
            // 占用提示只是线索。必须由服务端明确拒绝 resume 才切到桌面队列。
            guard thread["writerHeldElsewhere"]?.boolValue == true else { return .observing }
            do {
                try await ensureThreadResumedOnConnection(
                    sessionID: id, cwd: context.cwd, builder: builder, connection: connection
                )
                return .busy
            } catch {
                guard stillIdle(), case CodexAppServerConnectionError.appServer(let response) = error,
                      response.code == -32600,
                      SessionStore.isCodexActiveWriterConflict(error.localizedDescription) else { throw error }
                return .desktop
            }
        }
        // 空白 thread/start 也会报告 idle 且已有 path，但尚无可恢复的 rollout。
        guard status == "idle", thread["preview"]?.stringValue?.isEmpty == false,
              threadsResumedOnConnection.contains(id) || pendingIdleUnsubscribes.contains(id)
        else { return .observing }
        let page = try await connection.send(builder.threadQueueList(threadID: id, limit: 1))
        guard page?["data"]?.arrayValue?.isEmpty == true,
              page?["nextCursor"]?.stringValue?.isEmpty != false, stillIdle(),
              threadsResumedOnConnection.contains(id) || pendingIdleUnsubscribes.contains(id) else { return .busy }

        // 从这里开始，页面取消也应让退订走完，避免迟到的 unsubscribe 覆盖下一次发送的 resume。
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
