import Foundation

enum DesktopQueueDelivery: Equatable {
    case queued, started, unconfirmed, rejected, unsupported
}

struct DesktopQueueSettings: Equatable, Sendable {
    enum Access: String, Sendable {
        case readOnly, workspaceWrite, fullAccess, sandboxDisabled, managed
    }
    let model: String?
    let access: Access?
    var reasoningEffort: CodexAppServerReasoningEffort?
}

protocol DesktopQueueClient {
    func desktopQueueSettings(sessionID: SessionID) async throws -> DesktopQueueSettings
    func idleWriterStep(
        sessionID: SessionID, hasPersistedHistory: Bool, mayRelease: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> IdleWriterStep
    func probeDesktopQueue(sessionID: SessionID) async throws
    func enqueueDesktopText(sessionID: SessionID, text: String, id: ClientMessageID) async -> DesktopQueueDelivery
    func desktopDelivery(sessionID: SessionID, id: ClientMessageID) async throws -> DesktopQueueDelivery
}

extension CodexAppServerSessionRuntime: DesktopQueueClient {
    private static func isGatewayThreadNotAuthorizedError(_ error: Error) -> Bool {
        guard case CodexAppServerConnectionError.appServer(let response) = error,
              response.code == -32080 else { return false }
        return response.message.contains("未由当前 gateway 连接授权")
    }

    func requireDesktopQueue(_ config: CodexAppServerConfigResponse) throws {
        let methods = ["thread/queue/add", "thread/queue/list", "thread/items/list"]
        guard runtimeProvider == "codex",
              config.runtime.transport.lowercased() == "local",
              methods.allSatisfy({ runtimeSupportsMethod($0, in: config) }) else {
            throw CodexAppServerSessionRuntimeError.serverQueueUnavailable("thread/queue/add")
        }
    }

    @discardableResult
    func authorizeDesktopThread(
        _ read: CodexAppServerJSONValue?, sessionID: SessionID, config: CodexAppServerConfigResponse
    ) throws -> AgentSession {
        guard let thread = threadObject(from: read), thread["id"]?.stringValue == sessionID else {
            throw AgentAPIError.invalidResponse
        }
        let session = try agentSession(from: thread, projects: config.projects, fallbackProject: nil)
        guard session.allowsDirectInput, !session.isSubagentThread else {
            throw CodexAppServerSessionRuntimeError.serverQueueUnavailable("thread/queue/add")
        }
        if let context = contextsBySessionID[sessionID] {
            guard session.dir == context.cwd else { throw AgentAPIError.invalidResponse }
        } else {
            contextsBySessionID[sessionID] = CodexAppServerSessionContext(
                session: session, cwd: session.dir, activeTurnID: session.activeTurnID
            )
        }
        desktopQueueAuthorizedThreads.insert(sessionID)
        return session
    }

    func desktopQueueBuilder(
        for sessionID: SessionID, refreshThread: Bool = false
    ) async throws -> CodexAppServerRequestBuilder {
        let config = try await ensureConfig()
        try requireDesktopQueue(config)
        if refreshThread || contextsBySessionID[sessionID] == nil {
            // 只读请求可在重连后恢复工作区授权，也向网关登记桌面 transcript_growth 监听。
            let builder = CodexAppServerRequestBuilder(allowlistedProjects: config.projects)
            let read = try await sendRecoveringFromStaleInitialization(builder.threadRead(threadID: sessionID))
            try authorizeDesktopThread(read, sessionID: sessionID, config: config)
        }
        guard let context = contextsBySessionID[sessionID],
              context.session.allowsDirectInput, !context.session.isSubagentThread else {
            throw CodexAppServerSessionRuntimeError.serverQueueUnavailable("thread/queue/add")
        }
        return CodexAppServerRequestBuilder(
            allowlistedProjects: projectsIncludingSessionContext(config.projects, context: context)
        )
    }

    // 外部进程持有 writer 时只能读取最近保存的设置，不能用本地偏好或旧 resume 结果推断。
    func desktopQueueSettings(sessionID: SessionID) async throws -> DesktopQueueSettings {
        let builder = try await desktopQueueBuilder(for: sessionID)
        let result = try await sendRecoveringFromStaleInitialization(builder.threadRead(threadID: sessionID))
        guard let thread = threadObject(from: result), thread["id"]?.stringValue == sessionID,
              let context = contextsBySessionID[sessionID], thread["cwd"]?.stringValue == context.cwd else {
            throw AgentAPIError.invalidResponse
        }
        // 同时将只读 thread/read 带回的占用、外部活跃度与释放状态回传给 Store，
        // 让重入或回前台的电脑端锁定会话无需发阻塞的 thread/resume 即可感知解锁（#1600）。
        if let session = try? agentSession(
            from: thread,
            projects: (try? projectsFromCache()) ?? [],
            fallbackProject: nil
        ) {
            contextsBySessionID[sessionID] = CodexAppServerSessionContext(
                session: session,
                cwd: session.dir,
                activeTurnID: session.activeTurnID
            )
            if session.allowsDirectInput && !session.isSubagentThread {
                desktopQueueAuthorizedThreads.insert(sessionID)
            }
            emit(.session(session))
        }
        let saved = thread["mimiLastDesktopSettings"]
        let model = [thread["model"]?.stringValue, saved?["model"]?.stringValue]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0.utf8.count <= 96 && $0.rangeOfCharacter(from: .controlCharacters) == nil }
        let access = saved?["access"]?.stringValue.flatMap(DesktopQueueSettings.Access.init(rawValue:))
        let effort = thread["reasoningEffort"]?.stringValue.flatMap(CodexAppServerReasoningEffort.init(rawValue:))
        return DesktopQueueSettings(model: model, access: access, reasoningEffort: effort)
    }

    // 网关允许转发不代表所装的 Codex 实现了队列。先做只读探测，也能在换连接后恢复线程授权。
    func probeDesktopQueue(sessionID: SessionID) async throws {
        var refresh = false
        while true {
            let builder = try await desktopQueueBuilder(for: sessionID, refreshThread: refresh)
            let request = builder.threadQueueList(threadID: sessionID, limit: 1)
            do {
                let page = try await sendRecoveringFromStaleInitialization(request)
                guard page?["data"]?.arrayValue != nil else { throw AgentAPIError.invalidResponse }
                desktopQueueAuthorizedThreads.insert(sessionID)
                return
            } catch where !refresh && Self.isGatewayThreadNotAuthorizedError(error) {
                desktopQueueAuthorizedThreads.remove(sessionID)
                refresh = true
            } catch {
                if let method = serverQueueUnavailableMethod(from: error, attemptedMethod: request.method) {
                    throw CodexAppServerSessionRuntimeError.serverQueueUnavailable(method)
                }
                throw error
            }
        }
    }

    // 当前 writer 的模型、审批与沙箱设置均由电脑决定。禁止 resume、更新设置或重放写请求。
    func enqueueDesktopText(sessionID: SessionID, text: String, id: ClientMessageID) async -> DesktopQueueDelivery {
        let payload = CodexAppServerTurnPayload(prompt: text)
        guard !payload.isEmpty, !id.isEmpty,
              serverQueueSubmissionSessionIDs.insert(sessionID).inserted else { return .rejected }
        defer {
            serverQueueSubmissionSessionIDs.remove(sessionID)
            scheduleThreadUnsubscribeAfterSubmissionIfNeeded(sessionID: sessionID)
        }
        var didRefreshThread = false
        while true {
            let needsRefresh = didRefreshThread || !desktopQueueAuthorizedThreads.contains(sessionID)
            let connection: CodexAppServerConnection
            let request: CodexAppServerRequestSpec
            do {
                let builder = try await desktopQueueBuilder(for: sessionID, refreshThread: needsRefresh)
                didRefreshThread = didRefreshThread || needsRefresh
                guard let context = contextsBySessionID[sessionID] else { return .rejected }
                request = try builder.threadQueueAdd(
                    threadID: sessionID, cwd: context.cwd, payload: payload, clientMessageID: id
                )
                connection = try await ensureConnection()
                try Task.checkCancellation()
            } catch CodexAppServerSessionRuntimeError.serverQueueUnavailable {
                return .unsupported
            } catch {
                return .rejected
            }
            do {
                let result = try await connection.send(request, timeout: longRunningRequestTimeout)
                desktopQueueAuthorizedThreads.insert(sessionID)
                return queueReceiptID(result, matching: id) == nil ? .unconfirmed : .queued
            } catch {
                if !didRefreshThread && Self.isGatewayThreadNotAuthorizedError(error) {
                    // 网关在转发前直接拦截未授权请求，不会写入上游队列；补一次只读授权后再发。
                    desktopQueueAuthorizedThreads.remove(sessionID)
                    didRefreshThread = true
                    continue
                }
                if serverQueueUnavailableMethod(from: error, attemptedMethod: request.method) != nil {
                    return .unsupported
                }
                if isStaleInitializationError(error) {
                    // 未初始化时服务端明确未受理。淘汰失效连接，交由用户在新连接手动发送。
                    await retireCurrentConnectionAfterRecoverableError(connection, error: error)
                    return .rejected
                }
                if case CodexAppServerConnectionError.appServer(let response) = error,
                   response.code == -32080 || response.code == -32602 || response.code == -32600
                   || response.data?["accepted"]?.boolValue == false {
                    return .rejected
                }
                await retireCurrentConnectionAfterRecoverableError(connection, error: error)
                return .unconfirmed
            }
        }
    }

    // 已出队和写入历史之间存在空窗。查不到只能表示待核对，不能据此重投。
    func desktopDelivery(sessionID: SessionID, id: ClientMessageID) async throws -> DesktopQueueDelivery {
        let builder = try await desktopQueueBuilder(for: sessionID)
        var cursor: String?
        var seen = Set<String>()
        repeat {
            let page = try await sendRecoveringFromStaleInitialization(
                builder.threadQueueList(threadID: sessionID, cursor: cursor)
            )
            guard let entries = page?["data"]?.arrayValue else { throw AgentAPIError.invalidResponse }
            if entries.contains(where: { $0["clientUserMessageId"]?.stringValue == id }) { return .queued }
            cursor = page?["nextCursor"]?.stringValue
            if let cursor, !cursor.isEmpty, !seen.insert(cursor).inserted { throw AgentAPIError.invalidResponse }
        } while cursor?.isEmpty == false

        // 只补查最新一页，老消息由会话历史按同一个 client id 收敛。
        let items = try await sendRecoveringFromStaleInitialization(builder.threadItemsList(threadID: sessionID))
        guard let entries = items?["data"]?.arrayValue else { throw AgentAPIError.invalidResponse }
        return entries.contains { entry in
            let item = entry["item"]
            return item?["type"]?.stringValue == "userMessage" && item?["clientId"]?.stringValue == id
        } ? .started : .unconfirmed
    }
}
