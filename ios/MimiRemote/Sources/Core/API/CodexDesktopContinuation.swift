import Foundation

protocol DesktopContinuationClient: DesktopQueueClient {
    func desktopSessionsPage() async throws -> SessionsPage
    func latestCompletedTurn(sessionID: SessionID) async throws -> TurnID?
    func desktopHandoff(_ request: DesktopHandoffRequest) async throws -> DesktopHandoffResponse
    func desktopSnapshot(sessionID: SessionID, includeInterrupted: Bool) async throws -> DesktopTurnSnapshot?
    func resumeDesktopTurn(
        _ snapshot: DesktopTurnSnapshot, action: DesktopResumeAction,
        isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> DesktopResumeResult
}

extension CodexAppServerSessionRuntime: DesktopContinuationClient {
    func supportsAppServerOnlyReads(_ config: CodexAppServerConfigResponse) -> Bool {
        runtimeGatewayChannel(in: config)?.capabilities?["app_server_only_reads_v1"] == true
    }

    /// Fetch a single authorized page without updating sidebar state, probing
    /// writer files or registering background observers for unrelated threads.
    func desktopSessionsPage() async throws -> SessionsPage {
        let config = try await ensureConfig()
        try requireDesktopQueue(config)
        guard !isRetired, supportsAppServerOnlyReads(config), runtimeSupportsMethod("thread/list", in: config)
        else { throw DesktopContinuationError.unavailable }
        let builder = CodexAppServerRequestBuilder(allowlistedProjects: config.projects)
        let connection = try await ensureConnection()
        let result = try await connection.send(builder.controlledGlobalThreadList(limit: 40, appServerOnly: true))
        guard !isRetired, self.connection === connection, result?["data"]?.arrayValue != nil
        else { throw AgentAPIError.invalidResponse }
        return threadListPage(from: result, projects: config.projects, fallbackProject: nil)
    }

    func desktopContinuationBuilder(
        for id: SessionID, config: CodexAppServerConfigResponse
    ) async throws -> CodexAppServerRequestBuilder {
        try requireDesktopQueue(config)
        guard !isRetired else { throw CancellationError() }
        let builder = CodexAppServerRequestBuilder(allowlistedProjects: config.projects)
        if supportsAppServerOnlyReads(config) {
            let connection = try await ensureConnection()
            let read = try await connection.send(builder.threadRead(threadID: id, appServerOnly: true))
            guard !isRetired, self.connection === connection else { throw CancellationError() }
            try authorizeDesktopThread(read, sessionID: id, config: config)
        } else {
            // An old gateway can still fork an already authorized, visible
            // thread. Never issue an ordinary thread/read as a fallback.
            guard let context = contextsBySessionID[id], context.session.allowsDirectInput,
                  !context.session.isSubagentThread else { throw DesktopContinuationError.unavailable }
        }
        return builder
    }

    /// A live desktop turn can look interrupted to a second process. Never use
    /// the last visible message, a cached turn ID, or a boundary-less fork.
    func latestCompletedTurn(sessionID: SessionID) async throws -> TurnID? {
        let config = try await ensureConfig()
        guard runtimeSupportsMethod("thread/fork", in: config),
              runtimeSupportsMethod("thread/turns/list", in: config) else {
            throw DesktopContinuationError.unavailable
        }
        let builder = try await desktopContinuationBuilder(for: sessionID, config: config)
        var cursor: String?
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            let page = try await sendRecoveringFromStaleInitialization(
                builder.threadTurnsList(threadID: sessionID, cursor: cursor, limit: 20, itemsView: "summary")
            )
            guard let turns = page?["data"]?.arrayValue else { throw AgentAPIError.invalidResponse }
            if let completed = turns.first(where: { $0["status"]?.stringValue == "completed" }) {
                guard let id = completed["id"]?.stringValue,
                      !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AgentAPIError.invalidResponse
                }
                return id
            }
            cursor = page?["nextCursor"]?.stringValue
            if let cursor, !cursor.isEmpty, !seen.insert(cursor).inserted { throw AgentAPIError.invalidResponse }
        } while cursor?.isEmpty == false
        return nil
    }
}

enum DesktopContinuationError: LocalizedError {
    case unavailable, noCompleteTurn, stale, uncertain, busy, worktreeCreated

    var errorDescription: String? {
        switch self {
        case .unavailable: L10n.text("ui.desktop_continue_unavailable")
        case .noCompleteTurn: L10n.text("ui.desktop_fork_wait")
        case .stale: L10n.text("ui.desktop_continue_changed")
        case .uncertain: L10n.text("ui.desktop_continue_unknown")
        case .busy: L10n.text("ui.desktop_continue_busy")
        case .worktreeCreated: L10n.text("ui.desktop_fork_worktree_created")
        }
    }
}
