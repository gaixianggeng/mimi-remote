import Foundation

struct DesktopHandoffRequest: Encodable {
    let threadID: SessionID
    let action: String
    let confirmationID: String?
    let confirmed: Bool

    init(threadID: SessionID, confirming confirmationID: String? = nil) {
        self.threadID = threadID
        self.confirmationID = confirmationID
        confirmed = confirmationID != nil
        action = confirmed ? "quit" : "prepare"
    }

    init(threadID: SessionID, checking confirmationID: String) {
        self.threadID = threadID
        self.confirmationID = confirmationID
        confirmed = false
        action = "status"
    }

    enum CodingKeys: String, CodingKey {
        case threadID = "thread_id"
        case confirmationID = "confirmation_id"
        case action, confirmed
    }
}

struct DesktopHandoffResponse: Decodable {
    let state: String
    let confirmationID: String?

    enum CodingKeys: String, CodingKey {
        case state
        case confirmationID = "confirmation_id"
    }
}

struct DesktopTurnSnapshot: Equatable, Sendable {
    struct Queued: Equatable, Sendable {
        let id: String
        let clientID: String
        let preview: String
    }

    let sessionID: SessionID
    let cwd: String
    let turnID: TurnID
    let interruptedAt: Date?
    let goal: ThreadGoalStatus?
    let firstQueued: Queued?
    let supportsQueueStart: Bool

    var canStartFirstQueued: Bool {
        firstQueued != nil && supportsQueueStart && goal != .active && interruptedAt != nil
    }

    var canContinue: Bool {
        goal == nil || goal == .complete || goal == .active
    }

    func matchesTurn(_ other: Self) -> Bool {
        sessionID == other.sessionID && turnID == other.turnID && cwd == other.cwd
    }
}

enum DesktopResumeAction: Hashable, Sendable {
    case continueTask
    case startQueued
}

enum DesktopResumeResult: Equatable, Sendable {
    case started(TurnID)
    case finished
    case unknown
}

extension CodexAppServerSessionRuntime {
    func desktopHandoff(_ request: DesktopHandoffRequest) async throws -> DesktopHandoffResponse {
        let config = try await ensureConfig()
        guard runtimeProvider == "codex", !isRetired, config.runtime.transport.lowercased() == "local",
              supportsAppServerOnlyReads(config),
              runtimeGatewayChannel(in: config)?.capabilities?["desktop_handoff_v1"] == true else {
            return DesktopHandoffResponse(state: "unavailable", confirmationID: nil)
        }
        // Only a fresh, read-authorized thread can open the confirmation. Do
        // not retry the quit on a new connection if the HTTP receipt is lost.
        if request.action == "prepare" {
            _ = try await desktopContinuationBuilder(for: request.threadID, config: config)
        }
        try Task.checkCancellation()
        guard !isRetired else { throw CancellationError() }
        return try await AgentAPIClient(endpoint: endpoint, token: token).desktopHandoff(request)
    }

    /// Read-only throughout preview, selection, and recheck. Even a passive
    /// thread/resume may start an active goal or release a paused queue.
    func desktopSnapshot(sessionID id: SessionID, includeInterrupted: Bool = true) async throws -> DesktopTurnSnapshot? {
        let config = try await ensureConfig()
        try requireDesktopQueue(config)
        let methods = ["thread/read", "thread/turns/list", "thread/resume", "turn/start"]
        guard !isRetired, supportsAppServerOnlyReads(config),
              methods.allSatisfy({ runtimeSupportsMethod($0, in: config) }), supportsThreadGoals(in: config)
        else { throw DesktopContinuationError.unavailable }
        let builder = CodexAppServerRequestBuilder(allowlistedProjects: config.projects)
        let connection = try await ensureConnection()
        return try await readDesktopTurn(
            id, builder: builder, config: config, using: connection, resumed: false, includeInterrupted: includeInterrupted
        )
    }

    private func readDesktopTurn(
        _ id: SessionID, builder: CodexAppServerRequestBuilder, config: CodexAppServerConfigResponse,
        using connection: CodexAppServerConnection, resumed: Bool, includeInterrupted: Bool = true,
        initialTurns: [CodexAppServerJSONValue]? = nil
    ) async throws -> DesktopTurnSnapshot? {
        try Task.checkCancellation()
        let read = try await connection.send(builder.threadRead(threadID: id, appServerOnly: true))
        guard !isRetired, self.connection === connection else { throw CancellationError() }
        let current = try authorizeDesktopThread(read, sessionID: id, config: config)
        guard let thread = threadObject(from: read), thread["cwd"]?.stringValue == current.dir, !current.dir.isEmpty,
              let status = thread["status"]?["type"]?.stringValue else { throw AgentAPIError.invalidResponse }
        guard current.cwdMissing != true, status == (resumed ? "idle" : "notLoaded") else { return nil }
        let turns: [CodexAppServerJSONValue]
        if let initialTurns {
            turns = initialTurns
        } else {
            let page = try await connection.send(builder.threadTurnsList(threadID: id, limit: 1, itemsView: "summary"))
            guard let data = page?["data"]?.arrayValue else { throw AgentAPIError.invalidResponse }
            turns = data
        }
        guard let latest = turns.first, let turnID = latest["id"]?.stringValue, !turnID.isEmpty,
              let state = latest["status"]?.stringValue, ["interrupted", "inProgress"].contains(state)
        else { return nil }
        // Only an explicit null denotes a live turn in a foreign process.
        // An omitted or malformed timestamp is not evidence of a new interruption.
        guard let completedAt = latest["completedAt"] else { throw AgentAPIError.invalidResponse }
        let ended = date(from: completedAt)
        guard completedAt == .null || ended != nil else { throw AgentAPIError.invalidResponse }
        guard ended == nil || (includeInterrupted && state == "interrupted") else { return nil }
        guard supportsThreadGoals(in: config) else { throw DesktopContinuationError.unavailable }
        let response = try await connection.send(builder.threadGoalGet(threadID: id))
        let goal: ThreadGoalStatus?
        if response?["goal"] == .null {
            goal = nil
        } else {
            guard let value = response?["goal"], value["threadId"]?.stringValue == id,
                  let raw = value["status"]?.stringValue, let status = ThreadGoalStatus(rawValue: raw)
            else { throw AgentAPIError.invalidResponse }
            goal = status
        }
        var first: DesktopTurnSnapshot.Queued?
        if ended != nil {
            let queue = try await connection.send(builder.threadQueueList(threadID: id, limit: 1))
            guard let items = queue?["data"]?.arrayValue else { throw AgentAPIError.invalidResponse }
            if let item = items.first {
                guard let key = item["id"]?.stringValue, !key.isEmpty,
                      let client = item["clientUserMessageId"]?.stringValue, !client.isEmpty
                else { throw AgentAPIError.invalidResponse }
                let text = item["input"]?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined(separator: " ") ?? ""
                first = .init(id: key, clientID: client, preview: String(text.prefix(120)))
            }
        }
        return DesktopTurnSnapshot(
            sessionID: id, cwd: current.dir, turnID: turnID, interruptedAt: ended, goal: goal,
            firstQueued: first, supportsQueueStart: runtimeSupportsMethod("thread/queue/start", in: config)
        )
    }

    func resumeDesktopTurn(
        _ snapshot: DesktopTurnSnapshot, action: DesktopResumeAction,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> DesktopResumeResult {
        let id = snapshot.sessionID
        guard !Task.isCancelled, !isRetired, snapshot.interruptedAt != nil, snapshot.canContinue,
              action != .startQueued || snapshot.canStartFirstQueued,
              !hasTurnSubmissionInFlight(sessionID: id), threadPermissionUpdateTasks[id] == nil,
              threadResumeTasksBySessionID[id] == nil else { throw DesktopContinuationError.stale }
        writerOperationCounts[id, default: 0] += 1
        defer { finishWriterOperation(id) }
        let config = try await ensureConfig()
        try requireDesktopQueue(config)
        guard supportsAppServerOnlyReads(config) else { throw DesktopContinuationError.unavailable }
        let builder = CodexAppServerRequestBuilder(allowlistedProjects: config.projects)
        let connection = try await ensureConnection()
        guard try await readDesktopTurn(id, builder: builder, config: config, using: connection, resumed: false) == snapshot,
              await isCurrent(), !Task.isCancelled, !isRetired, self.connection === connection,
              !threadsResumedOnConnection.contains(id), threadResumeTasksBySessionID[id] == nil
        else { throw DesktopContinuationError.stale }

        // Background selections have no screen to unsubscribe when they finish.
        // The broker defers unsubscribe until the running turn has ended.
        if threadSubscriptionLeaseBySessionID[id] == nil {
            _ = replaceThreadSubscriptionLease(sessionID: id, wantsEvents: false)
        }
        let receipt: CodexAppServerJSONValue?
        do {
            receipt = try await ensureThreadResumedOnConnection(
                sessionID: id, cwd: snapshot.cwd, builder: builder, connection: connection
            )
        } catch {
            if SessionStore.isCodexActiveWriterConflict(error.localizedDescription) { throw DesktopContinuationError.busy }
            if case CodexAppServerConnectionError.appServer = error { throw error }
            return .unknown
        }
        guard !isRetired, self.connection === connection, await isCurrent(),
              receipt?["thread"]?["id"]?.stringValue == id, receipt?["thread"]?["cwd"]?.stringValue == snapshot.cwd
        else { return .unknown }

        // An active Goal is self-starting. Its own new turn is the receipt.
        // A second prompt would fork the user's intended work within the turn.
        if snapshot.goal == .active {
            for _ in 0..<10 {
                guard self.connection === connection, !isRetired, !Task.isCancelled else { return .unknown }
                if let latest = contextsBySessionID[id]?.activeTurnID, latest != snapshot.turnID {
                    return .started(latest)
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            // One fallback read if the live event stream was interrupted.
            let page = try? await connection.send(builder.threadTurnsList(threadID: id, limit: 1, itemsView: "summary"))
            guard let turn = page?["data"]?.arrayValue?.first, let latest = turn["id"]?.stringValue,
                  !latest.isEmpty, latest != snapshot.turnID else { return .unknown }
            switch turn["status"]?.stringValue {
            case "inProgress": return .started(latest)
            case "completed": return .finished
            default: return .unknown
            }
        }
        // Re-check after obtaining the writer. Another client may have made
        // progress between the confirmation and the successful resume.
        guard let current = try? await readDesktopTurn(
            id, builder: builder, config: config, using: connection, resumed: true,
            initialTurns: receipt?["initialTurnsPage"]?["data"]?.arrayValue
        ), current == snapshot, contextsBySessionID[id]?.activeTurnID == nil,
           await isCurrent(), !Task.isCancelled, !isRetired, self.connection === connection
        else { return .unknown }

        let request: CodexAppServerRequestSpec
        switch action {
        case .startQueued:
            guard let queue = current.firstQueued else { throw DesktopContinuationError.stale }
            request = CodexAppServerRequestSpec(method: "thread/queue/start", params: .object([
                "threadId": .string(id), "queuedSubmissionId": .string(queue.id)
            ]))
        case .continueTask:
            // Preserve model, sandbox, approvals and Plan mode. The regular
            // composer would reset collaborationMode or enqueue another item.
            let payload = CodexAppServerTurnPayload(prompt: L10n.text("ui.desktop_continue_prompt"))
            request = CodexAppServerRequestSpec(method: "turn/start", params: .object([
                "threadId": .string(id), "cwd": .string(current.cwd), "input": payload.appServerInput,
                "mimiPreserveThreadPermissions": .bool(true), "clientUserMessageId": .string(UUID().uuidString)
            ]))
        }
        let attempt = beginPendingTurnStartObservation(sessionID: id)
        let result: CodexAppServerJSONValue?
        do {
            result = try await connection.send(request, timeout: longRunningRequestTimeout)
        } catch {
            _ = takePendingTurnStartObservation(sessionID: id, attemptID: attempt)
            if case CodexAppServerConnectionError.appServer(let response) = error,
               response.code == -32600 || response.code == -32602 || response.code == -32080 ||
                response.data?["accepted"]?.boolValue == false { throw DesktopContinuationError.stale }
            return .unknown
        }
        guard let observation = takePendingTurnStartObservation(sessionID: id, attemptID: attempt),
              !observation.threadClosed, !observation.sawUnidentifiedTerminal,
              !isRetired, self.connection === connection,
              let turn = result?["turn"], let turnID = turn["id"]?.stringValue,
              !turnID.isEmpty, turnID != snapshot.turnID else { return .unknown }
        turnsStartedByThisRuntime.insert(turnID)
        // A later turn may belong to a different client. This receipt only
        // identifies the requested turn, and a terminal event may be a failure.
        if let active = contextsBySessionID[id]?.activeTurnID, active != turnID { return .unknown }
        if let status = observation.terminalStatusByTurnID[turnID] {
            return status == "completed" ? .finished : .unknown
        }
        switch turn["status"]?.stringValue {
        case "inProgress":
            _ = withUpdatedSession(id, emitting: .snapshot) { $0.status = "running"; $0.activeTurnID = turnID }
            return .started(turnID)
        case "completed": return .finished
        default: return .unknown
        }
    }
}
