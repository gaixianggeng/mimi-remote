import XCTest
@testable import MimiRemote

@MainActor
extension GuidanceSendLifecycleTests {
    func testSeededGuidanceAndHistoryInterleavings() async throws {
        // PR 始终使用固定种子。包含前台/后台投递、先回显/先 ACK 和迟到的历史首屏。
        for seed: UInt64 in [1, 476, 639, 743, 783] {
            try await Replay(seed: seed).run()
        }
    }
}

// ConversationDataFlowTests 仅指定方法进入 PR，其余方法随每晚的全量集合执行。
// 单独运行扩量用例时，传 TEST_RUNNER_MIMI_REPLAY_SEED=<日志中的 seed> 可只重放一次。
@MainActor
extension ConversationDataFlowTests {
    func testExtendedGuidanceAndHistoryInterleavings() async throws {
        for seed in try extendedSessionReplaySeeds() {
            try await Replay(seed: seed).run()
        }
    }
}

func extendedSessionReplaySeeds() throws -> [UInt64] {
    guard let raw = ProcessInfo.processInfo.environment["MIMI_REPLAY_SEED"] else {
        return Array(1_000..<1_032)
    }
    return [try XCTUnwrap(UInt64(raw), "MIMI_REPLAY_SEED 需要十进制 UInt64")]
}

private enum Step: String {
    case guide, back, openHistory, leaveHistory, historyPage, previousUsage
    case fallback, ack, notification, turnStarted, echo, replayEcho, interrupt, staleCompletion
    case interrupted, sendAgain, backAgain

    static func schedule(seed: UInt64) -> [Step] {
        // 只规定因果关系。用户导航、旧回合的用量补发、历史读取和发送回执可以互相超越。
        seededSessionSteps(seed: seed, pending: [
            (.guide, []), (.back, []), (.openHistory, [.back]),
            (.leaveHistory, [.openHistory]), (.historyPage, [.openHistory]), (.previousUsage, [.openHistory]),
            (.fallback, [.guide]), (.ack, [.fallback]), (.notification, [.leaveHistory, .fallback]),
            (.turnStarted, [.notification]), (.echo, [.turnStarted]), (.replayEcho, [.echo]),
            (.interrupt, [.turnStarted]), (.staleCompletion, [.turnStarted]),
            // 保留前一段重放的顺序。中断真正落地后，普通续聊的提交和返回列表可互相超越。
            (.interrupted, [.interrupt, .staleCompletion, .replayEcho, .ack, .historyPage, .previousUsage]),
            (.sendAgain, [.interrupted]), (.backAgain, [.interrupted])
        ])
    }
}

func seededSessionSteps<Operation: Equatable>(
    seed: UInt64, pending: [(step: Operation, requires: [Operation])]
) -> [Operation] {
    var state = seed
    var pending = pending
    var result: [Operation] = []
    while !pending.isEmpty {
        // 固定候选顺序和取样算法，避免依赖 Set 遍历顺序或标准库 shuffle 的实现。
        let ready = pending.indices.filter { pending[$0].requires.allSatisfy(result.contains) }
        precondition(!ready.isEmpty, "时序依赖成环")
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let index = ready[Int((state >> 32) % UInt64(ready.count))]
        result.append(pending.remove(at: index).step)
    }
    return result
}

@MainActor
private final class Replay {
    private let seed: UInt64
    private let store: SessionStore
    private let client: MockSessionStoreClient
    private let runtime: CodexAppServerSessionRuntime
    private let chat: AgentSession
    private let history: AgentSession
    private let page = AsyncStream<HistoryMessagesPage>.makeStream()
    private var opening: Task<Bool, Never>?
    private let sockets: () -> [MockWebSocketClient]
    private var sender: MockWebSocketClient?
    private var clientID: ClientMessageID?
    private var trace: [Step] = []
    private var nextSubmission: TurnSubmissionContext?
    private let nextPrompt = "请换个角度回答"
    private let nextTurn = "turn-after-interrupt"
    private let prompt = "继续回答"
    private let newTurn = "turn-new"
    private let oldTurn = "turn-old"
    private let rows = [
        CodexHistoryMessage(id: "question", role: "user", content: "历史问题",
                            createdAt: Date(timeIntervalSince1970: 10), turnID: "finished", turnLifecycle: .completed),
        CodexHistoryMessage(id: "answer", role: "assistant", content: "历史回答",
                            createdAt: Date(timeIntervalSince1970: 20), turnID: "finished", turnLifecycle: .completed)
    ]

    private var context: String {
        "seed=\(seed) steps=\(trace.map(\.rawValue).joined(separator: " → "))"
    }

    init(seed: UInt64) {
        self.seed = seed
        let project = makeProject(id: "replay")
        chat = makeSession(id: "chat", projectID: project.id, title: "对话",
                           status: "running", source: "codex", resumeID: "chat", activeTurnID: oldTurn)
        history = makeSession(id: "archive", projectID: project.id, title: "历史",
                              status: "history", source: "codex", resumeID: "archive")
        let client = MockSessionStoreClient(projects: [project], sessions: [chat, history])
        self.client = client
        client.messagesPageHandler = { [history, stream = page.stream] id in
            guard id == history.id else { return HistoryMessagesPage(messages: []) }
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() ?? HistoryMessagesPage(messages: [])
        }

        var createdSockets: [MockWebSocketClient] = []
        sockets = { createdSockets }
        store = makeSessionReplayStore(
            clientFactory: { _ in client },
            webSocketFactory: { _ in
                let socket = MockWebSocketClient()
                createdSockets.append(socket)
                return socket
            }
        )
        runtime = CodexAppServerSessionRuntime(
            endpoint: "https://fixture.invalid", token: "",
            transportFactory: { FakeCodexAppServerTransport() },
            configProvider: { makeDirectAppServerConfig(project: project) }
        )
        store.projects = [project]
        store.mergeSessionPage([chat, history])
    }

    func run() async throws {
        defer {
            page.continuation.finish()
            opening?.cancel()
            store.returnToSessionList()
        }
        await runtime.rememberForkedSession(history)
        store.takeOverSession(chat)
        let opened = await store.selectSession(chat)
        XCTAssertTrue(opened, context)
        try await connectChat()
        // 模拟 Composer 在点击时捕获目标，异步提交可能落在返回列表或打开另一会话之后。
        let submission = store.captureTurnSubmissionContext()
        for step in Step.schedule(seed: seed) {
            trace.append(step)
            try await perform(step, submission: submission)
            assertInvariants()
        }
    }

    private func perform(_ step: Step, submission: TurnSubmissionContext) async throws {
        switch step {
        case .guide:
            let accepted = await store.sendTurn(
                CodexAppServerTurnPayload(prompt: prompt), runningDelivery: .guided, submissionContext: submission
            )
            XCTAssertTrue(accepted, context)
            if trace.contains(.back) {
                let background = try XCTUnwrap(store.queuedSessionSockets[chat.id] as? MockWebSocketClient, context)
                background.emitStatus(.connected)
            }
            try await waitForSessionReplay("原会话收到引导", context) { sockets().contains { !$0.sentGuidance.isEmpty } }
            let socket = try XCTUnwrap(sockets().first { !$0.sentGuidance.isEmpty }, context)
            sender = socket
            clientID = try XCTUnwrap(socket.sentGuidance.first?.clientMessageID, context)
            XCTAssertEqual(socket.connectedSessionIDs, [chat.id], context)
            XCTAssertEqual(socket.sentGuidance.first?.expectedTurnID, oldTurn, context)
            XCTAssertEqual(socket.sentGuidance.first?.payload.textPrompt, prompt, context)
        case .back, .leaveHistory, .backAgain:
            store.returnToSessionList()
        case .openHistory:
            opening = Task { await store.selectSession(history) }
            try await waitForSessionReplay("历史首屏请求发出", context) { client.requestedMessageSessionIDs.contains(history.id) }
        case .historyPage:
            page.continuation.yield(HistoryMessagesPage(messages: rows))
            page.continuation.finish()
            let task = try XCTUnwrap(opening, context)
            let stillSelected = await task.value
            XCTAssertEqual(stillSelected, !trace.contains(.leaveHistory), context)
        case .previousUsage:
            await replayPreviousUsage()
        case .fallback:
            // #639：服务端发现旧回合已结束，steer 在发 RPC 前改为新 turn。
            sender?.onGuidanceFallbackToTurnStart?(clientID)
            try await waitForSessionReplay("本地引导解除旧回合绑定", context) {
                chatMessages.first?.userDelivery == nil && chatMessages.first?.turnID == nil
            }
        case .ack:
            sender?.onTurnSendOutcome?(clientID, .accepted(turnID: newTurn))
            try await waitForSessionReplay("原连接的回执完成", context) { store.pendingGuidanceBySessionID[chat.id] == nil }
        case .notification:
            let result = await store.openSessionFromNotification(.current(
                profileID: store.appStore.notificationRoutingProfileID, projectID: chat.projectID, sessionID: chat.id
            ))
            XCTAssertEqual(result, .opened, context)
            try await connectChat()
        case .turnStarted:
            await deliver(.turnStarted(metadata(turn: newTurn, sequence: 1)))
        case .echo, .replayEcho:
            let id = try XCTUnwrap(clientID, context)
            let message = AgentMessage(
                id: "appserver:turn-new:item", sessionID: chat.id, clientMessageID: id,
                turnID: newTurn, itemID: "item", role: .user, content: prompt,
                createdAt: Date(timeIntervalSince1970: 30), revision: 1, sendStatus: .confirmed
            )
            await deliver(.messageCompleted(message, metadata(turn: newTurn, sequence: 2, clientID: id)))
        case .interrupt:
            store.interruptSelectedTurn()
        case .staleCompletion:
            await deliver(.turnCompleted(metadata(turn: oldTurn, sequence: 3)))
        case .interrupted:
            await deliver(.turnCompleted(AgentEventMetadata(
                seq: 4, sessionID: chat.id, turnID: newTurn, itemID: nil, messageID: nil,
                clientMessageID: nil, revision: nil, createdAt: nil, turnLifecycle: .interrupted
            )))
            XCTAssertNotEqual(store.statusMessage, L10n.text("ui.stopping_current_reply"), context)
            nextSubmission = store.captureTurnSubmissionContext()
        case .sendAgain:
            let target = try XCTUnwrap(nextSubmission, context)
            var resumed = chat
            resumed.activeTurnID = nextTurn
            client.createSessionResults = [.success(CreateSessionResponse(session: resumed, wsURL: ""))]
            let accepted = await store.sendTurn(CodexAppServerTurnPayload(prompt: nextPrompt), submissionContext: target)
            XCTAssertTrue(accepted, context)
        }
    }

    // #618：经过真实的 Codex 通知投影。仅在 Store 注入一条预制的 context 会漏掉误回填 activeTurnID 的回归。
    private func replayPreviousUsage() async {
        await runtime.handle(CodexAppServerNotification(method: "thread/tokenUsage/updated", params: .object([
            "threadId": .string(history.id), "turnId": .string("finished"),
            "tokenUsage": .object([
                "total": .object(["totalTokens": .int(450)]),
                "last": .object(["totalTokens": .int(150)]),
                "modelContextWindow": .int(200_000)
            ])
        ])))
        let events = await runtime.bufferedEvents(sessionID: history.id, replayPolicy: .all)
        let lease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: history.id)
        for event in events {
            await store.applyRuntimeEvent(event, lease: lease, sendsNotification: false)
        }
        XCTAssertEqual(store.contextWindowUsage(for: history)?.usedTokens, 150, context)
        XCTAssertNil(store.contextWindowUsage(for: chat), context)
        let projected = await runtime.contextsBySessionID[history.id]?.session
        XCTAssertEqual(projected?.isRunning, false, context)
        XCTAssertNil(projected?.activeTurnID, context)
    }

    private func connectChat() async throws {
        let socket = try XCTUnwrap(store.webSocket as? MockWebSocketClient, context)
        XCTAssertEqual(socket.connectedSessionIDs, [chat.id], context)
        socket.emitStatus(.connected)
        try await waitForSessionReplay("会话已连接", context) { store.webSocketStatus == .connected }
    }

    private func deliver(_ event: AgentEvent) async {
        (store.webSocket as? MockWebSocketClient)?.emitEvent(event)
        await store.flushRuntimeEvents(lease: HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: chat.id))
    }

    private func metadata(turn: TurnID, sequence: EventSequence, clientID: ClientMessageID? = nil) -> AgentEventMetadata {
        AgentEventMetadata(
            seq: sequence, sessionID: chat.id, turnID: turn, itemID: clientID == nil ? nil : "item",
            messageID: nil, clientMessageID: clientID, revision: nil, createdAt: nil
        )
    }

    private var chatMessages: [ConversationMessage] {
        store.conversationStore.messages(for: chat.id).filter { $0.role == .user }
    }

    private func assertInvariants() {
        let selected: SessionID?
        if trace.contains(.backAgain) {
            selected = nil
        } else if trace.contains(.notification) || !trace.contains(.back) {
            selected = chat.id
        } else if trace.contains(.openHistory) && !trace.contains(.leaveHistory) {
            selected = history.id
        } else {
            selected = nil
        }
        XCTAssertEqual(store.selectedSessionID, selected, context)
        XCTAssertEqual(store.sessionsByID[history.id]?.status, "history", context)
        XCTAssertEqual(store.sessionsByID[history.id]?.isRunning, false, context)
        XCTAssertNil(store.sessionsByID[history.id]?.activeTurnID, context)
        let sentAgain = trace.contains(.sendAgain)
        let interrupted = trace.contains(.interrupted)
        let expectedTurn: TurnID? = interrupted ? (sentAgain ? nextTurn : nil) : (trace.contains(.turnStarted) ? newTurn : oldTurn)
        XCTAssertEqual(store.sessionsByID[chat.id]?.isRunning, expectedTurn != nil, context)
        XCTAssertEqual(store.sessionsByID[chat.id]?.activeTurnID, expectedTurn, context)
        XCTAssertEqual(store.conversationStore.messages(for: history.id).map(\.content),
                       trace.contains(.historyPage) ? rows.map(\.content) : [], context)
        let sockets = sockets()
        XCTAssertEqual(sockets.flatMap(\.sentCtrlCTurnIDs), trace.contains(.interrupt) ? [newTurn] : [], context)

        let sent = trace.contains(.guide)
        XCTAssertEqual(client.createPayloads.map(\.prompt), sentAgain ? [nextPrompt] : [], context)
        if sentAgain {
            let request = client.createPayloads.first
            XCTAssertEqual(request?.resumeID, chat.id, context)
            XCTAssertNotNil(request?.clientMessageID, context)
            XCTAssertNotEqual(request?.clientMessageID, clientID, context)
            XCTAssertEqual(chatMessages.last?.clientMessageID, request?.clientMessageID, context)
            XCTAssertEqual(chatMessages.last?.sendStatus, .sent, context)
            XCTAssertTrue(store.queuedTurns(sessionID: chat.id).isEmpty, context)
        }
        XCTAssertTrue(sockets.allSatisfy { $0.sentTurns.isEmpty && $0.sentInputs.isEmpty }, context)
        XCTAssertEqual(sockets.flatMap(\.sentGuidance).count, sent ? 1 : 0, context)
        let expectedPrompts = sentAgain ? [prompt, nextPrompt] : (sent ? [prompt] : [])
        XCTAssertEqual(chatMessages.map(\.content), expectedPrompts, context)
        guard sent else { return }
        XCTAssertTrue(chatMessages.first?.clientMessageID == clientID, context)
        XCTAssertEqual(store.pendingGuidanceBySessionID[chat.id]?.count ?? 0, trace.contains(.ack) ? 0 : 1, context)
        if trace.contains(.echo) || trace.contains(.ack) {
            XCTAssertEqual(chatMessages.first?.turnID, newTurn, context)
            XCTAssertEqual(chatMessages.first?.sendStatus, trace.contains(.echo) ? .confirmed : .sent, context)
        }
    }
}

@MainActor
func waitForSessionReplay(_ description: String, _ context: String, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            XCTFail("等待超时：\(description) \(context)")
            throw MockError.timeout
        }
        await Task.yield()
    }
}

// 重放不需要持久化。两组测试都让真实 Store 的读写只落在本轮种子的内存中。
@MainActor
func makeSessionReplayStore(
    networkPath: TestNetworkPathStatusSource? = nil,
    clientFactory: @escaping (AppStore) -> any SessionStoreAPIClient,
    webSocketFactory: @escaping (AppStore) -> MockWebSocketClient
) -> SessionStore {
    let defaults = ReplayDefaults()
    let app = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()))
    app.token = "fixture"
    return SessionStore(
        appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
        recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
        workspaceAppearanceStore: WorkspaceAppearanceStore(defaults: defaults),
        sessionListPreferenceStore: SessionListPreferenceStore(defaults: defaults),
        sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults),
        sessionControlStateStore: SessionControlStateStore(defaults: defaults),
        sessionReminderStore: SessionReminderStore(defaults: defaults),
        carStatusSnapshotCoordinator: CarStatusSnapshotCoordinator(
            selectionDefaults: defaults, sharedDefaults: nil, reloadTimelines: {}
        ),
        historySavingsNoticeStore: HistorySavingsNoticeStore(defaults: defaults),
        queuedTurnStore: ReplayQueue(),
        clientFactory: { clientFactory(app) }, webSocketFactory: { webSocketFactory(app) },
        networkPathStatusSource: networkPath
    )
}

private final class ReplayDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    override func removeObject(forKey key: String) { lock.withLock { values[key] = nil } }
}

private final class ReplayQueue: QueuedTurnPersisting {
    private var snapshots: [String: QueuedTurnProfileSnapshot] = [:]

    func load(profileID: String) -> QueuedTurnProfileSnapshot {
        snapshots[profileID] ?? QueuedTurnProfileSnapshot(profileID: profileID, queuesBySessionID: [:])
    }

    func save(_ snapshot: QueuedTurnProfileSnapshot) { snapshots[snapshot.profileID] = snapshot }
    func remove(profileID: String) { snapshots[profileID] = nil }
}
