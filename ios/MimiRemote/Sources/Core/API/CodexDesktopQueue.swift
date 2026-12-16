import Foundation

enum DesktopQueueDelivery: Equatable {
    case queued, started, unconfirmed, rejected, unsupported
}

protocol DesktopQueueClient {
    func idleWriterStep(sessionID: SessionID) async throws -> IdleWriterStep
    func probeDesktopQueue(sessionID: SessionID) async throws
    func enqueueDesktopText(sessionID: SessionID, text: String, id: ClientMessageID) async -> DesktopQueueDelivery
    func desktopDelivery(sessionID: SessionID, id: ClientMessageID) async throws -> DesktopQueueDelivery
}

extension CodexAppServerSessionRuntime: DesktopQueueClient {
    private func desktopQueueBuilder(
        for sessionID: SessionID, refreshThread: Bool = false
    ) async throws -> CodexAppServerRequestBuilder {
        let config = try await ensureConfig()
        let methods = ["thread/queue/add", "thread/queue/list", "thread/items/list"]
        guard runtimeProvider == "codex",
              config.runtime.transport.lowercased() == "local",
              methods.allSatisfy({ runtimeSupportsMethod($0, in: config) }) else {
            throw CodexAppServerSessionRuntimeError.serverQueueUnavailable("thread/queue/add")
        }
        if refreshThread || contextsBySessionID[sessionID] == nil {
            // 只读请求可在重连后恢复工作区授权，也向网关登记桌面 transcript_growth 监听。
            let builder = CodexAppServerRequestBuilder(allowlistedProjects: config.projects)
            let read = try await sendRecoveringFromStaleInitialization(builder.threadRead(threadID: sessionID))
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
        }
        guard let context = contextsBySessionID[sessionID],
              context.session.allowsDirectInput, !context.session.isSubagentThread else {
            throw CodexAppServerSessionRuntimeError.serverQueueUnavailable("thread/queue/add")
        }
        return CodexAppServerRequestBuilder(
            allowlistedProjects: projectsIncludingSessionContext(config.projects, context: context)
        )
    }

    // 网关允许转发不代表所装的 Codex 实现了队列。先做只读探测，也能在换连接后恢复线程授权。
    func probeDesktopQueue(sessionID: SessionID) async throws {
        let builder = try await desktopQueueBuilder(for: sessionID)
        let page = try await sendRecoveringFromStaleInitialization(
            builder.threadQueueList(threadID: sessionID, limit: 1)
        )
        guard page?["data"]?.arrayValue != nil else { throw AgentAPIError.invalidResponse }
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
        let connection: CodexAppServerConnection
        let request: CodexAppServerRequestSpec
        do {
            let builder = try await desktopQueueBuilder(for: sessionID, refreshThread: true)
            guard let context = contextsBySessionID[sessionID] else { return .rejected }
            request = try builder.threadQueueAdd(
                threadID: sessionID, cwd: context.cwd, payload: payload, clientMessageID: id
            )
            connection = try await ensureConnection()
            try Task.checkCancellation()
        } catch {
            return .rejected
        }
        do {
            let result = try await connection.send(request, timeout: longRunningRequestTimeout)
            return queueReceiptID(result, matching: id) == nil ? .unconfirmed : .queued
        } catch {
            if serverQueueUnavailableMethod(from: error, attemptedMethod: request.method) != nil {
                return .unsupported
            }
            if case CodexAppServerConnectionError.appServer(let response) = error,
               response.code == -32080 || response.code == -32602 || response.data?["accepted"]?.boolValue == false {
                return .rejected
            }
            await retireCurrentConnectionAfterRecoverableError(connection, error: error)
            return .unconfirmed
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
