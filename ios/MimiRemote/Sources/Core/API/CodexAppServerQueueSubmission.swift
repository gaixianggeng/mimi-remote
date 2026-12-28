import Foundation

extension CodexAppServerSessionRuntime {
    func turnDeliveryMode() async throws -> TurnDeliveryMode {
        let config = try await ensureConfig()
        return runtimeProvider == "codex"
            && config.runtime.transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "ssh"
            ? .sharedServerQueue
            : .direct
    }

    func submitTurnOutcome(
        sessionID: SessionID,
        payload: CodexAppServerTurnPayload,
        clientMessageID: ClientMessageID?
    ) async throws -> CodexAppServerTurnSubmissionOutcome {
        guard try await turnDeliveryMode() == .sharedServerQueue else {
            return .direct(try await startTurnOutcome(
                sessionID: sessionID,
                payload: payload,
                clientMessageID: clientMessageID
            ))
        }
        let receipt = try await submitSharedServerQueuedTurn(
            sessionID: sessionID,
            payload: payload,
            clientMessageID: clientMessageID
        )
        return .serverQueued(
            submissionID: receipt.submissionID,
            startedTurnID: receipt.startedTurnID
        )
    }

    /// createSession 在 thread/start 或 resume 后先用 forceRunning 把会话投影成运行中，再发首个 turn。
    /// 首个 turn 确定没有发出时必须撤回这层乐观态：否则额度刷新等整会话重放会把它推回界面，
    /// 停在「运行中 / 思考中」却没有任何 turn（#722）。写出后才断线的 uncertain 仍保留运行态。
    func submitInitialTurnOutcome(
        sessionID: SessionID,
        payload: CodexAppServerTurnPayload,
        clientMessageID: ClientMessageID?,
        restingStatus: String
    ) async throws -> CodexAppServerTurnSubmissionOutcome {
        do {
            return try await submitTurnOutcome(sessionID: sessionID, payload: payload, clientMessageID: clientMessageID)
        } catch {
            if case .rejected = CodexAppServerSessionWebSocketClient.turnSendOutcome(for: error) {
                _ = withUpdatedSession(sessionID, emitting: .local) { item in
                    guard item.activeTurnID == nil else { return }
                    item.status = restingStatus
                }
            }
            throw error
        }
    }

    func submitSharedServerQueuedTurn(
        sessionID: SessionID,
        payload: CodexAppServerTurnPayload,
        clientMessageID: ClientMessageID?
    ) async throws -> (submissionID: String, startedTurnID: TurnID?) {
        guard let clientMessageID,
              !clientMessageID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CodexAppServerSessionRuntimeError.serverQueueUnavailable("clientUserMessageId")
        }
        guard payload.options.outputSchema == nil else {
            throw CodexAppServerSessionRuntimeError.serverQueueOutputSchemaUnsupported
        }
        guard let context = contextsBySessionID[sessionID] else {
            throw CodexAppServerSessionRuntimeError.sessionNotFound(sessionID)
        }
        guard serverQueueSubmissionSessionIDs.insert(sessionID).inserted else {
            throw CodexAppServerSessionRuntimeError.serverQueueSubmissionInFlight(sessionID)
        }
        defer {
            serverQueueSubmissionSessionIDs.remove(sessionID)
            scheduleThreadUnsubscribeAfterSubmissionIfNeeded(sessionID: sessionID)
        }

        let config = try await ensureConfig()
        let requiredMethods = [
            "thread/settings/update",
            "thread/queue/add",
            "thread/queue/list",
            "thread/items/list"
        ]
        for method in requiredMethods where !config.policy.allowedMethods.contains(method) {
            throw CodexAppServerSessionRuntimeError.serverQueueUnavailable(method)
        }

        let builder = CodexAppServerRequestBuilder(
            allowlistedProjects: projectsIncludingSessionContext(config.projects, context: context)
        )
        let connection = try await ensureConnection()
        try await ensureThreadResumedOnConnection(
            sessionID: sessionID,
            cwd: context.cwd,
            builder: builder,
            connection: connection
        )

        do {
            _ = try await connection.send(
                try builder.threadSettingsUpdate(
                    threadID: sessionID,
                    cwd: context.cwd,
                    options: payload.options
                ),
                timeout: longRunningRequestTimeout,
                confirmThreadPermissions: !payload.options.preservesThreadPermissionSettings
            )
        } catch {
            // 设置是幂等赋值，但 ACK 丢失时不能猜测结果后继续入队。终止本次发送，
            // 用户重试会再次写入同一设置，同时保证消息没有被重复提交。
            await retireCurrentConnectionAfterRecoverableError(connection, error: error)
            if let method = serverQueueUnavailableMethod(
                from: error,
                attemptedMethod: "thread/settings/update"
            ) {
                throw CodexAppServerSessionRuntimeError.serverQueueUnavailable(method)
            }
            throw error
        }

        do {
            let result = try await connection.send(
                try builder.threadQueueAdd(
                    threadID: sessionID,
                    cwd: context.cwd,
                    payload: payload,
                    clientMessageID: clientMessageID
                ),
                timeout: longRunningRequestTimeout
            )
            guard let submissionID = queueReceiptID(result, matching: clientMessageID) else {
                throw AgentAPIError.invalidResponse
            }
            return (submissionID, nil)
        } catch {
            if let method = serverQueueUnavailableMethod(
                from: error,
                attemptedMethod: "thread/queue/add"
            ) {
                throw CodexAppServerSessionRuntimeError.serverQueueUnavailable(method)
            }
            // queue/add 是写请求，任何错误都不能直接重发。只允许以同一 client id 做只读三段核对。
            await retireCurrentConnectionAfterRecoverableError(connection, error: error)
            if let reconciliation = try? await reconcileSharedServerQueueSubmission(
                sessionID: sessionID,
                cwd: context.cwd,
                clientMessageID: clientMessageID,
                projects: config.projects
            ) {
                switch reconciliation {
                case .queued(let submissionID):
                    return (submissionID, nil)
                case .started(let turnID):
                    return ("reconciled:\(clientMessageID)", turnID)
                case .notFound:
                    break
                }
            }
            throw error
        }
    }

    func queueReceiptID(_ result: CodexAppServerJSONValue?, matching id: ClientMessageID) -> String? {
        guard let submission = result?["queuedSubmission"]?.objectValue,
              let submissionID = submission["id"]?.stringValue,
              !submissionID.isEmpty,
              submission["clientUserMessageId"]?.stringValue == id else { return nil }
        return submissionID
    }

    func serverQueueUnavailableMethod(from error: Error, attemptedMethod: String) -> String? {
        guard case CodexAppServerConnectionError.appServer(let appError) = error else {
            return nil
        }
        let message = appError.message.lowercased()
        if appError.code == -32601
            || message.contains("experimentalapi")
            || message.contains("experimental api")
            || (message.contains(attemptedMethod)
                && (message.contains("unsupported")
                    || message.contains("not supported")
                    || message.contains("not found")
                    || message.contains("not allowed"))) {
            return attemptedMethod
        }
        return nil
    }

    func mimiTaskQueuedDeliveryTerminal(
        sessionID: SessionID,
        clientMessageID: ClientMessageID
    ) async throws -> Bool {
        guard let context = contextsBySessionID[sessionID] else {
            throw CodexAppServerSessionRuntimeError.sessionNotFound(sessionID)
        }
        let config = try await ensureConfig()
        for method in ["thread/queue/list", "thread/items/list", "thread/turns/list"]
        where !config.policy.allowedMethods.contains(method) {
            throw CodexAppServerSessionRuntimeError.serverQueueUnavailable(method)
        }
        let builder = CodexAppServerRequestBuilder(
            allowlistedProjects: projectsIncludingSessionContext(config.projects, context: context)
        )
        let connection = try await ensureConnection()
        try await ensureThreadResumedOnConnection(
            sessionID: sessionID,
            cwd: context.cwd,
            builder: builder,
            connection: connection
        )
        if try await queuedSubmissionID(
            sessionID: sessionID,
            clientMessageID: clientMessageID,
            builder: builder,
            connection: connection
        ) != nil {
            return false
        }
        guard let turnID = try await persistedUserItemTurnID(
            sessionID: sessionID,
            clientMessageID: clientMessageID,
            builder: builder,
            connection: connection
        ) else { return false }
        return try await listedTurnIsTerminal(
            sessionID: sessionID,
            turnID: turnID,
            builder: builder,
            connection: connection
        )
    }
}

private enum SharedServerQueueReconciliation {
    case queued(submissionID: String)
    case started(turnID: TurnID)
    case notFound
}

private extension CodexAppServerSessionRuntime {
    func reconcileSharedServerQueueSubmission(
        sessionID: SessionID,
        cwd: String,
        clientMessageID: ClientMessageID,
        projects: [AgentProject]
    ) async throws -> SharedServerQueueReconciliation {
        let builder = CodexAppServerRequestBuilder(allowlistedProjects: projects)
        let connection = try await ensureConnection()
        try await ensureThreadResumedOnConnection(
            sessionID: sessionID,
            cwd: cwd,
            builder: builder,
            connection: connection
        )
        if let submissionID = try await queuedSubmissionID(
            sessionID: sessionID,
            clientMessageID: clientMessageID,
            builder: builder,
            connection: connection
        ) {
            return .queued(submissionID: submissionID)
        }
        if let turnID = try await persistedUserItemTurnID(
            sessionID: sessionID,
            clientMessageID: clientMessageID,
            builder: builder,
            connection: connection
        ) {
            return .started(turnID: turnID)
        }
        if let submissionID = try await queuedSubmissionID(
            sessionID: sessionID,
            clientMessageID: clientMessageID,
            builder: builder,
            connection: connection
        ) {
            return .queued(submissionID: submissionID)
        }
        return .notFound
    }

    func queuedSubmissionID(
        sessionID: SessionID,
        clientMessageID: ClientMessageID,
        builder: CodexAppServerRequestBuilder,
        connection: CodexAppServerConnection
    ) async throws -> String? {
        var cursor: String?
        repeat {
            let result = try await connection.send(
                builder.threadQueueList(threadID: sessionID, cursor: cursor),
                timeout: longRunningRequestTimeout
            )
            let object = result?.objectValue ?? [:]
            for entry in object["data"]?.arrayValue?.compactMap(\.objectValue) ?? []
            where entry["clientUserMessageId"]?.stringValue == clientMessageID {
                return entry["id"]?.stringValue
            }
            cursor = object["nextCursor"]?.stringValue
        } while cursor?.isEmpty == false
        return nil
    }

    func persistedUserItemTurnID(
        sessionID: SessionID,
        clientMessageID: ClientMessageID,
        builder: CodexAppServerRequestBuilder,
        connection: CodexAppServerConnection
    ) async throws -> TurnID? {
        var cursor: String?
        repeat {
            let result = try await connection.send(
                builder.threadItemsList(threadID: sessionID, cursor: cursor),
                timeout: longRunningRequestTimeout
            )
            let object = result?.objectValue ?? [:]
            for entry in object["data"]?.arrayValue?.compactMap(\.objectValue) ?? [] {
                guard let item = entry["item"]?.objectValue,
                      item["type"]?.stringValue == "userMessage",
                      item["clientId"]?.stringValue == clientMessageID else { continue }
                guard let turnID = entry["turnId"]?.stringValue,
                      !turnID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AgentAPIError.invalidResponse
                }
                return turnID
            }
            cursor = object["nextCursor"]?.stringValue
        } while cursor?.isEmpty == false
        return nil
    }

    func listedTurnIsTerminal(
        sessionID: SessionID,
        turnID: TurnID,
        builder: CodexAppServerRequestBuilder,
        connection: CodexAppServerConnection
    ) async throws -> Bool {
        var cursor: String?
        repeat {
            let result = try await connection.send(
                builder.threadTurnsList(threadID: sessionID, cursor: cursor),
                timeout: longRunningRequestTimeout
            )
            let object = result?.objectValue ?? [:]
            for turn in object["data"]?.arrayValue?.compactMap(\.objectValue) ?? []
            where turn["id"]?.stringValue == turnID {
                let status = turn["status"]?.stringValue
                    ?? turn["status"]?.objectValue?["type"]?.stringValue
                    ?? ""
                return ["completed", "failed", "cancelled", "canceled", "interrupted"]
                    .contains(status.lowercased())
            }
            cursor = object["nextCursor"]?.stringValue
        } while cursor?.isEmpty == false
        return false
    }
}
