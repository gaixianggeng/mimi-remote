import XCTest
@testable import MimiRemote

/// #751：回合进行中本地丢了 activeTurnID 时，「排队」消息被当成空闲立即 turn/start，
/// Codex 0.163 把它插进当前回合，原任务的回复丢失。
@MainActor
final class QueuedTurnActiveTurnGapTests: XCTestCase {
    func testThreadListEmptyTurnsKeepsRuntimeActiveTurnOfRunningThread() async throws {
        let project = AgentProject(id: "turn-gap-runtime", name: "Turn gap", path: "/tmp/turn-gap-runtime")
        let transport = FakeCodexAppServerTransport()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "test-token",
            transportFactory: { transport },
            configProvider: { makeDirectAppServerConfig(project: project) }
        )
        // Codex 的 thread/list 恒带 `turns: []`：只有 resume/fork/read(includeTurns) 才填充。
        let runningRow = appServerThreadJSON(
            id: "thr_turn_gap",
            cwd: project.path,
            source: "appServer",
            updatedAt: 1_780_490_900,
            statusType: "active"
        )
        let firstList = Task { try await runtime.sessionsPage(projectID: project.id, cursor: nil, limit: 20) }
        let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initialize.id, result: #"{"userAgent":"fake","platformFamily":"macos"}"#)
        let list = try await waitForFakeAppServerRequest(transport, method: "thread/list")
        transportResponse(transport, id: list.id, result: appServerThreadListResult([runningRow], nextCursor: nil))
        _ = try await firstList.value

        await runtime.handle(try decodeAppServerNotification(
            #"{"method":"turn/started","params":{"threadId":"thr_turn_gap","turn":{"id":"turn_sleep","status":"inProgress"}}}"#
        ))
        let activeBeforeRefresh = await runtime.contextsBySessionID["thr_turn_gap"]?.activeTurnID
        XCTAssertEqual(activeBeforeRefresh, "turn_sleep")

        let sentBeforeRefresh = await transport.sentMessages().count
        let refresh = Task { try await runtime.sessionsPage(projectID: project.id, cursor: nil, limit: 20) }
        let relist = try await waitForFakeAppServerRequest(transport, method: "thread/list", after: sentBeforeRefresh)
        transportResponse(transport, id: relist.id, result: appServerThreadListResult([runningRow], nextCursor: nil))
        let page = try await refresh.value

        XCTAssertEqual(page.sessions.first?.status, SessionStatus.running.rawValue)
        XCTAssertEqual(page.sessions.first?.activeTurnID, "turn_sleep")
        let activeAfterRefresh = await runtime.contextsBySessionID["thr_turn_gap"]?.activeTurnID
        XCTAssertEqual(activeAfterRefresh, "turn_sleep", "运行时缓存丢 turn 后 turn/start 不再报 activeTurnConflict")
    }

    func testRunningListSnapshotKeepsConnectedActiveTurnSoQueuedTurnWaits() async throws {
        let fixture = try await makeConnectedFixture(suffix: "list", activeTurnID: "turn_sleep")
        let store = fixture.store
        let socket = fixture.socket

        store.mergeSessionPage([fixture.session.withActiveTurnID(nil)])
        XCTAssertEqual(store.selectedSession?.activeTurnID, "turn_sleep")

        let queued = await store.sendTurn(CodexAppServerTurnPayload(prompt: "Stop waiting and say hi."))
        XCTAssertTrue(queued)
        XCTAssertTrue(socket.sentTurns.isEmpty)
        XCTAssertEqual(store.selectedQueuedTurns.first?.expectedTurnID, "turn_sleep")
        XCTAssertEqual(store.statusMessage, L10n.text("ui.saved_to_this_machine_and_will_be_sent"))

        socket.emitEvent(.turnCompleted(turnMetadata(sessionID: fixture.session.id, turnID: "turn_sleep", seq: 1)))
        try await waitForSentTurnCount(1, socket: socket)
        XCTAssertEqual(socket.sentTurns.first?.payload.textPrompt, "Stop waiting and say hi.")
    }

    func testGuideQueuedTurnNowStillSteersAfterRunningListSnapshot() async throws {
        let fixture = try await makeConnectedFixture(suffix: "guide", activeTurnID: "turn_sleep")
        let store = fixture.store
        let socket = fixture.socket

        let queued = await store.sendTurn(CodexAppServerTurnPayload(prompt: "改成立即引导"))
        XCTAssertTrue(queued)
        store.mergeSessionPage([fixture.session.withActiveTurnID(nil)])
        let clientMessageID = try XCTUnwrap(store.selectedQueuedTurns.first?.clientMessageID)

        XCTAssertTrue(store.guideQueuedTurnNow(clientMessageID: clientMessageID))
        XCTAssertEqual(socket.sentGuidance.map(\.expectedTurnID), ["turn_sleep"])
        XCTAssertTrue(socket.sentTurns.isEmpty)
    }

    func testQueuedTurnWaitsForInProgressTurnWhenRunningSessionLostActiveTurn() async throws {
        let fixture = try await makeConnectedFixture(
            suffix: "in-progress",
            activeTurnID: nil,
            latestTurn: HistoryTurnState(id: "turn_sleep", lifecycle: .inProgress)
        )
        let store = fixture.store
        let socket = fixture.socket

        let queued = await store.sendTurn(CodexAppServerTurnPayload(prompt: "Stop waiting and say hi."))
        XCTAssertTrue(queued)
        XCTAssertEqual(store.statusMessage, L10n.text("ui.saved_to_this_machine_and_will_be_sent"))
        try await waitForSelectedActiveTurnID("turn_sleep", store: store)
        XCTAssertTrue(socket.sentTurns.isEmpty, "进行中的回合里不能发 turn/start")
        XCTAssertEqual(store.selectedQueuedTurns.first?.expectedTurnID, "turn_sleep")
        XCTAssertEqual(store.selectedQueuedTurns.first?.dispatchState, .waiting)

        socket.emitEvent(.turnCompleted(turnMetadata(sessionID: fixture.session.id, turnID: "turn_sleep", seq: 1)))
        try await waitForSentTurnCount(1, socket: socket)
        XCTAssertEqual(socket.sentTurns.first?.payload.textPrompt, "Stop waiting and say hi.")
    }

    func testQueuedTurnDispatchesWhenLostActiveTurnIsAuthoritativelyTerminal() async throws {
        let fixture = try await makeConnectedFixture(
            suffix: "terminal",
            activeTurnID: nil,
            latestTurn: HistoryTurnState(id: "turn_finished", lifecycle: .completed)
        )
        let store = fixture.store
        let socket = fixture.socket

        let queued = await store.sendTurn(CodexAppServerTurnPayload(prompt: "完成通知丢了也要继续"))
        XCTAssertTrue(queued)
        try await waitForSentTurnCount(1, socket: socket)
        XCTAssertEqual(socket.sentTurns.first?.payload.textPrompt, "完成通知丢了也要继续")
        XCTAssertEqual(store.selectedSession?.status, SessionStatus.completed.rawValue)
    }

    func testQueuedTurnKeepsIdleDispatchWhenRuntimeCannotReadLatestTurn() async throws {
        let fixture = try await makeConnectedFixture(
            suffix: "unsupported",
            activeTurnID: nil,
            supportsLatestTurnHistoryPage: false
        )

        let queued = await fixture.store.sendTurn(CodexAppServerTurnPayload(prompt: "无法确认时保持原行为"))
        XCTAssertTrue(queued)
        try await waitForSentTurnCount(1, socket: fixture.socket)
    }

    func testUnknownLatestTurnIsNotBoundAndIsProbedAgainUntilItIsInProgress() async throws {
        let fixture = try await makeConnectedFixture(
            suffix: "unknown-then-running",
            activeTurnID: nil,
            latestTurnSequence: [
                HistoryTurnState(id: "turn_unknown", lifecycle: .unknown),
                HistoryTurnState(id: "turn_sleep", lifecycle: .inProgress)
            ]
        )
        let store = fixture.store
        let socket = fixture.socket

        let queued = await store.sendTurn(CodexAppServerTurnPayload(prompt: "等状态明确后再决定"))
        XCTAssertTrue(queued)
        try await waitForSelectedActiveTurnID("turn_sleep", store: store)
        let probeCount = await fixture.latestTurnRequests.count
        XCTAssertEqual(probeCount, 2, "unknown 状态必须重新确认，不能直接绑定或派发")
        XCTAssertTrue(socket.sentTurns.isEmpty)
        XCTAssertEqual(store.selectedQueuedTurns.first?.expectedTurnID, "turn_sleep")

        socket.emitEvent(.turnCompleted(turnMetadata(sessionID: fixture.session.id, turnID: "turn_sleep", seq: 1)))
        try await waitForSentTurnCount(1, socket: socket)
    }

    func testUnknownLatestTurnWaitsForRetryInsteadOfDispatchingImmediately() async throws {
        let fixture = try await makeConnectedFixture(
            suffix: "unknown-pending",
            activeTurnID: nil,
            latestTurnSequence: [HistoryTurnState(id: "turn_unknown", lifecycle: .unknown)],
            retryDelays: [60_000_000_000]
        )
        let store = fixture.store
        defer { store.cancelAllTurnCompletionReconciliations() }

        let queued = await store.sendTurn(CodexAppServerTurnPayload(prompt: "不能直接插进可能仍在运行的回合"))
        XCTAssertTrue(queued)
        for _ in 0..<80 {
            if await fixture.latestTurnRequests.count >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(fixture.socket.sentTurns.isEmpty)
        XCTAssertNil(store.selectedSession?.activeTurnID)
        XCTAssertNil(store.selectedQueuedTurns.first?.expectedTurnID)
        XCTAssertEqual(store.selectedQueuedTurns.first?.dispatchState, .waiting)
    }

    func testUnknownLatestTurnFallsBackToIdleDispatchAfterBoundedRetries() async throws {
        let fixture = try await makeConnectedFixture(
            suffix: "unknown-forever",
            activeTurnID: nil,
            latestTurnSequence: [HistoryTurnState(id: "turn_old", lifecycle: .unknown)],
            retryDelays: [0, 0]
        )

        let queued = await fixture.store.sendTurn(CodexAppServerTurnPayload(prompt: "兼容 runtime 的旧 Turn 不能卡住队列"))
        XCTAssertTrue(queued)
        try await waitForSentTurnCount(1, socket: fixture.socket)
        let probeCount = await fixture.latestTurnRequests.count
        XCTAssertEqual(probeCount, 3, "首读加两次退避重试后才放弃")
        XCTAssertNil(fixture.store.selectedSession?.activeTurnID, "unknown Turn 不能被绑定为当前回合")
    }

    func testOfflineQueueAdvancesOnceViaReloadWithAStatusOnlyReceipt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let disk = FileQueuedTurnStore(directoryURL: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try await makeConnectedFixture(suffix: "receipt", activeTurnID: "original", queueStore: disk)
        let (store, socket) = (fixture.store, fixture.socket)
        let id = fixture.session.id
        let profile = store.appStore.notificationRoutingProfileID
        let first = await store.sendTurn(.init(prompt: "first"))
        let second = await store.sendTurn(.init(prompt: "second"))
        XCTAssertTrue(first && second)
        XCTAssertTrue(socket.sentTurns.isEmpty)
        let queue = try XCTUnwrap(try disk.load(profileID: profile).queuesBySessionID[id])
        XCTAssertEqual(queue.map(\.payload.textPrompt), ["first", "second"])
        let previous = turnMetadata(sessionID: id, turnID: "original", seq: 1)
        socket.emitEvent(.turnCompleted(previous))
        try await waitForSentTurnCount(1, socket: socket)
        socket.onTurnSendOutcome?(queue[0].id, .accepted(turnID: "accepted"))
        let limit = ContinuousClock.now + .seconds(3)
        while store.selectedQueuedTurns.first?.waitsForAcceptedTurnStart != true && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        let persisted = try XCTUnwrap(try disk.load(profileID: profile).queuesBySessionID[id]?.first)
        XCTAssertEqual(persisted.id, queue[1].id)
        XCTAssertEqual(persisted.expectedTurnID, "accepted")
        XCTAssertEqual(persisted.waitsForAcceptedTurnStart, true)
        func refresh(_ turn: String, _ lifecycle: ConversationTurnLifecycle) async throws {
            fixture.client.messagesPageHandler = { _ in
                .init(messages: [], turnStates: [.init(id: turn, lifecycle: lifecycle)])
            }
            let session = try XCTUnwrap(store.selectedSession)
            let didLoad = await store.loadHistory(for: session, force: true)
            XCTAssertTrue(didLoad)
        }
        socket.emitEvent(.turnCompleted(previous))
        try await refresh("original", .completed)
        try await refresh("accepted", .inProgress)
        XCTAssertEqual(socket.sentTurns.map(\.payload.textPrompt), ["first"])
        try await refresh("accepted", .completed)
        try await refresh("accepted", .completed)
        try await waitForSentTurnCount(2, socket: socket)
        XCTAssertEqual(socket.sentTurns.map(\.payload.textPrompt), ["first", "second"])
        XCTAssertEqual(socket.sentTurns.compactMap(\.clientMessageID), queue.map(\.id))
        let reloaded = try XCTUnwrap(try disk.load(profileID: profile).queuesBySessionID[id])
        XCTAssertEqual(reloaded.map(\.id), [queue[1].id])
        XCTAssertEqual(reloaded.first?.dispatchState, .dispatching)
    }

    private struct ConnectedFixture {
        let client: MockSessionStoreClient
        let session: AgentSession
        let store: SessionStore
        let socket: MockWebSocketClient
        let latestTurnRequests: LatestTurnRequestLog
    }

    private func makeConnectedFixture(
        suffix: String,
        activeTurnID: TurnID?,
        latestTurn: HistoryTurnState? = nil,
        latestTurnSequence: [HistoryTurnState]? = nil,
        retryDelays: [UInt64] = [0],
        supportsLatestTurnHistoryPage: Bool = true,
        queueStore: (any QueuedTurnPersisting)? = nil
    ) async throws -> ConnectedFixture {
        let project = makeProject(id: "proj-turn-gap-\(suffix)")
        let session = makeSession(
            id: "sess-turn-gap-\(suffix)",
            projectID: project.id,
            title: "Turn gap",
            status: SessionStatus.running.rawValue,
            source: "codex",
            activeTurnID: activeTurnID
        )
        let requestLog = LatestTurnRequestLog(turns: latestTurnSequence ?? (latestTurn.map { [$0] } ?? []))
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [session],
            messagesResult: [],
            supportsLatestTurnHistoryPage: supportsLatestTurnHistoryPage,
            latestTurnHistoryHandler: { _ in
                let turn = await requestLog.next()
                return HistoryMessagesPage(messages: [], turnStates: turn.map { [$0] } ?? [])
            }
        )
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            queuedTurnStore: queueStore,
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            }
        )
        store.turnCompletionReconciliationDelaysNanoseconds = retryDelays
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(session)
        await store.selectSession(session)
        let socket = try XCTUnwrap(sockets.first)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        return ConnectedFixture(
            client: client, session: session, store: store, socket: socket, latestTurnRequests: requestLog
        )
    }

    private func turnMetadata(sessionID: SessionID, turnID: TurnID, seq: EventSequence) -> AgentEventMetadata {
        AgentEventMetadata(
            seq: seq,
            sessionID: sessionID,
            turnID: turnID,
            itemID: nil,
            messageID: nil,
            clientMessageID: nil,
            revision: nil,
            createdAt: nil
        )
    }
}

/// 按顺序返回最新 Turn，用完后重复最后一个；同时记录探测次数。
private actor LatestTurnRequestLog {
    private let turns: [HistoryTurnState]
    private(set) var count = 0

    init(turns: [HistoryTurnState]) {
        self.turns = turns
    }

    func next() -> HistoryTurnState? {
        defer { count += 1 }
        guard !turns.isEmpty else { return nil }
        return turns[min(count, turns.count - 1)]
    }
}

private extension AgentSession {
    func withActiveTurnID(_ turnID: TurnID?) -> AgentSession {
        var copy = self
        copy.activeTurnID = turnID
        return copy
    }
}
