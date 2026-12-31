import XCTest
@testable import MimiRemote

@MainActor
extension GuidanceSendLifecycleTests {
    func testSeededHostSwitchAndForegroundReplay() async throws {
        // 618：A 的旧回执早于 B 的有效回执。161：切回 A 并重新打开后才收到旧分页和回执。
        for seed: UInt64 in [1, 161, 417, 618, 743] {
            try await HostReplay(seed: seed).run()
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testExtendedHostSwitchAndForegroundReplay() async throws {
        for seed in try extendedSessionReplaySeeds() {
            try await HostReplay(seed: seed).run()
        }
    }
}

private enum HostStep: String {
    case pageA, guideA, requestEarlierA, switchB, notificationB, wrongHostNotification
    case guideB, ackB, background, foreground, retiredEventB, switchA, notificationA, lateAckA, latePageA

    case offlineB, onlineB

    static func schedule(seed: UInt64) -> [HostStep] {
        let steps: [HostStep] = seededSessionSteps(seed: seed, pending: [
            (.pageA, []), (.guideA, []), (.requestEarlierA, [.pageA]),
            (.switchB, [.requestEarlierA, .guideA]),
            (.notificationB, [.switchB]), (.wrongHostNotification, [.switchB]),
            (.guideB, [.switchB]), (.ackB, [.guideB]),
            (.background, [.notificationB, .ackB, .wrongHostNotification]), (.foreground, [.background]),
            (.retiredEventB, [.background]), (.switchA, [.foreground]), (.notificationA, [.switchA]),
            (.lateAckA, [.guideB]), (.latePageA, [.switchB])
        ])
        // 保留原有种子下切机、迟到回执和分页的相对顺序，只在回前台时交错断网和恢复。
        return steps.flatMap { step -> [HostStep] in
            guard step == .foreground else { return [step] }
            return seededSessionSteps(seed: seed, pending: [
                (.offlineB, []), (.onlineB, [.offlineB]), (.foreground, [])
            ])
        }
    }
}

// 两台电脑复用项目、会话、历史条目和发送 ID，仅内容和活跃回合可区分来源。
@MainActor
private final class ReplayHost {
    let id: String
    let project = makeProject(id: "replay")
    let chat: AgentSession
    let archive: AgentSession
    let rows: [CodexHistoryMessage]
    var sockets: [MockWebSocketClient] = []
    lazy var client: any SessionStoreAPIClient = makeClient(expanded: false)

    init(_ id: String) {
        self.id = id
        chat = makeSession(id: "chat", projectID: project.id, title: "\(id) 对话",
                           status: "running", source: "codex", activeTurnID: "\(id)-turn")
        archive = makeSession(id: "archive", projectID: project.id, title: "\(id) 历史",
                              status: "history", source: "codex", resumeID: "archive")
        rows = (0..<4).map { index in
            CodexHistoryMessage(
                id: "row-\(index)", role: index.isMultiple(of: 2) ? "user" : "assistant",
                content: "\(id) 第 \(index) 条", createdAt: Date(timeIntervalSince1970: Double(index + 10)),
                turnID: "finished-\(index / 2)", turnLifecycle: .completed
            )
        }
    }

    func makeClient(expanded: Bool) -> MockSessionStoreClient {
        let page = HistoryMessagesPage(
            messages: Array(rows.prefix(expanded ? 4 : 2)), previousCursor: "\(id)-older", hasMoreBefore: true
        )
        return MockSessionStoreClient(
            projects: [project], sessions: [chat, archive],
            sessionResponses: [archive.id: SessionResponse(session: archive), chat.id: SessionResponse(session: chat)],
            messagesResult: [], historyPages: [archive.id: page]
        )
    }

    func socket() -> MockWebSocketClient {
        let socket = MockWebSocketClient()
        sockets.append(socket)
        return socket
    }
}

@MainActor
private final class HostReplay {
    private let seed: UInt64
    private let a = ReplayHost("host-a")
    private let b = ReplayHost("host-b")
    private let store: SessionStore
    private let clientID = "same-client-id"
    private var trace: [HostStep] = []
    private var older: Task<Void, Never>?
    private let delayed = OrderedHistoryPageClient(projects: [], page: SessionsPage(sessions: []))
    private let path = TestNetworkPathStatusSource(initialStatus: .satisfied)
    private var archiveConnectionsAtLoss = 0
    private var archiveConnectionsB: Int {
        b.sockets.flatMap(\.connectedSessionIDs).filter { $0 == b.archive.id }.count
    }
    private var retiredSocket: MockWebSocketClient?
    private var retiredLease: HostSessionLease?

    private var context: String {
        "seed=\(seed) steps=\(trace.map(\.rawValue).joined(separator: " → "))"
    }

    init(seed: UInt64) {
        self.seed = seed
        store = makeSessionReplayStore(
            networkPath: path,
            clientFactory: { [a, b] app in (app.activeHostScope.profileID == b.id ? b : a).client },
            webSocketFactory: { [a, b] app in (app.activeHostScope.profileID == b.id ? b : a).socket() }
        )
    }

    func run() async throws {
        defer {
            if older != nil, !delayed.requestedMessageCursors.isEmpty {
                delayed.failHistoryRequest(at: 0, with: CancellationError())
            }
            older?.cancel()
            store.returnToSessionList()
            store.stopAllQueuedSessionMonitoring()
        }
        do {
            try await activate(a)
            for step in HostStep.schedule(seed: seed) {
                trace.append(step)
                try await perform(step)
                assertInvariants()
            }
        } catch {
            XCTFail("重放中止 \(context)")
            throw error
        }
    }

    private func perform(_ step: HostStep) async throws {
        switch step {
        case .pageA:
            let loaded = await store.loadHistory(for: a.archive, force: true)
            XCTAssertTrue(loaded, context)
        case .guideA, .guideB:
            try await guide(step == .guideA ? a : b)
        case .requestEarlierA:
            // 翻页已发出，直到 latePageA 才完成。其间允许别的主机正常读取同名会话。
            let client = a.client
            a.client = delayed
            defer { a.client = client }
            older = Task { await store.loadEarlierHistory(sessionID: a.archive.id) }
            try await waitForSessionReplay("A 已请求上一页", context) { !delayed.requestedMessageCursors.isEmpty }
            XCTAssertEqual(delayed.requestedMessageCursors, ["\(a.id)-older"], context)
        case .switchB:
            try await activate(b)
        case .switchA:
            try await activate(a, returning: true)
        case .notificationA, .notificationB, .wrongHostNotification:
            let target = step == .notificationB ? b : a
            let result = await store.openSessionFromNotification(.current(
                profileID: target.id, projectID: target.project.id, sessionID: target.archive.id
            ))
            if step == .wrongHostNotification {
                XCTAssertEqual(result, .requiresProfileSwitch(displayName: a.id), context)
            } else {
                XCTAssertEqual(result, .opened, context)
                try await connectArchive()
            }
        case .ackB, .lateAckA:
            let host = step == .ackB ? b : a
            let ack = try XCTUnwrap(host.sockets.first { !$0.sentGuidance.isEmpty }?.onSendAccepted, context)
            ack(clientID)
            if step == .ackB {
                try await waitForSessionReplay("B 收到自己的回执", context) { store.pendingGuidanceBySessionID.isEmpty }
            } else {
                // 回调把结果排到 MainActor，等同一执行器处理完前面排入的回执再核对消息。
                await Task { @MainActor in }.value
            }
        case .latePageA:
            let task = try XCTUnwrap(older, context)
            delayed.resolveHistoryRequest(at: 0, with: HistoryMessagesPage(messages: [
                CodexHistoryMessage(id: "old", role: "assistant", content: "A 旧连接的上一页",
                                    createdAt: Date(timeIntervalSince1970: 1))
            ]))
            older = nil
            await task.value
        case .background:
            retiredSocket = try XCTUnwrap(store.webSocket as? MockWebSocketClient, context)
            retiredLease = HostSessionLease(hostScope: store.appStore.activeHostScope, sessionID: b.archive.id)
            store.suspendForBackground()
        case .foreground:
            b.client = b.makeClient(expanded: true)
            await store.resumeFromForeground()
            if !store.isNetworkUnavailable { try await verifyRecovery() }
        case .offlineB:
            archiveConnectionsAtLoss = archiveConnectionsB
            path.emit(.unsatisfied)
            try await waitForSessionReplay("网络已断开", context) { store.isNetworkUnavailable }
            XCTAssertNil(store.webSocket, context)
            XCTAssertEqual(store.networkSuspendedSessionID, b.archive.id, context)
        case .onlineB:
            path.emit(.satisfied)
            path.emit(.satisfied)
            try await waitForSessionReplay("收到重复的在线通知", context) { store.lastAppliedNetworkPathSequence == 3 }
            if !store.isAppInBackground {
                let recovery = try XCTUnwrap(store.networkRecoveryTask, context)
                await recovery.value
                try await verifyRecovery()
            }
        case .retiredEventB:
            let socket = try XCTUnwrap(retiredSocket, context)
            let lease = try XCTUnwrap(retiredLease, context)
            socket.emitEvent(.turnStarted(AgentEventMetadata(
                seq: 1, sessionID: b.archive.id, turnID: "retired-turn", itemID: nil,
                messageID: nil, clientMessageID: nil, revision: nil, createdAt: nil
            )))
            await store.flushRuntimeEvents(lease: lease)
        }
    }

    private func activate(_ host: ReplayHost, returning: Bool = false) async throws {
        let switched = try await store.commitPreparedConnection(PreparedConnectionSettings(
            endpoint: "https://\(host.id).invalid", token: "fixture",
            profileTarget: returning ? .existingProfile(id: host.id) : .newProfile(id: host.id, displayName: host.id)
        ))
        XCTAssertTrue(switched, context)
        // 首屏补齐前也要核对暖快照，避免后续同 ID 的正常列表覆盖串入的旧记录。
        XCTAssertTrue(store.sessions.allSatisfy {
            ($0.id == host.archive.id && $0.title == host.archive.title) ||
                ($0.id == host.chat.id && $0.activeTurnID == host.chat.activeTurnID)
        }, context)
        store.settleInitialSessionLibrary(profileID: host.id)
        store.projects = [host.project]
        store.mergeSessionPage([host.chat, host.archive])
        store.takeOverSession(host.chat)
    }

    private func guide(_ host: ReplayHost) async throws {
        let turn = try XCTUnwrap(host.chat.activeTurnID, context)
        let prompt = "\(host.id) 继续"
        store.conversationStore.appendLocalUser(prompt, sessionID: host.chat.id, clientMessageID: clientID)
        XCTAssertTrue(store.stagePendingGuidance(
            CodexAppServerTurnPayload(prompt: prompt), sessionID: host.chat.id,
            clientMessageID: clientID, expectedTurnID: turn, hostScope: store.appStore.activeHostScope
        ), context)
        let socket = try XCTUnwrap(store.queuedSessionSockets[host.chat.id] as? MockWebSocketClient, context)
        socket.emitStatus(.connected)
        try await waitForSessionReplay("引导已发送", context) { !socket.sentGuidance.isEmpty }
        XCTAssertEqual(socket.connectedSessionIDs, [host.chat.id], context)
        XCTAssertEqual(socket.sentGuidance.first?.expectedTurnID, turn, context)
        XCTAssertEqual(socket.sentGuidance.first?.clientMessageID, clientID, context)
    }

    private func connectArchive() async throws {
        let socket = try XCTUnwrap(store.webSocket as? MockWebSocketClient, context)
        socket.emitStatus(.connected)
        try await waitForSessionReplay("历史会话恢复订阅", context) { store.webSocketStatus == .connected }
    }

    private func verifyRecovery() async throws {
        try await connectArchive()
        let socket = try XCTUnwrap(store.webSocket as? MockWebSocketClient, context)
        XCTAssertFalse(socket === retiredSocket, context)
        XCTAssertEqual(socket.connectedSessionIDs, [b.archive.id], context)
        XCTAssertEqual(socket.replayBufferedEventsByConnect, [false], context)
        XCTAssertNil(store.networkSuspendedSessionID, context)
    }

    private func assertInvariants() {
        let host = trace.contains(.switchB) && !trace.contains(.switchA) ? b : a
        let opened = trace.contains(host === a ? .notificationA : .notificationB)
        let background = trace.contains(.background) && !trace.contains(.foreground)
        let offline = trace.contains(.offlineB) && !trace.contains(.onlineB)
        let subscribed = opened && !background && !offline
        let recovered = trace.contains(.foreground) && trace.contains(.onlineB)
        let refreshedBeforeLoss = trace.prefix { $0 != .offlineB }.contains(.foreground)
        XCTAssertEqual(store.networkReachabilityStatus, offline ? .unsatisfied : .satisfied, context)
        if trace.contains(.offlineB) {
            XCTAssertEqual(archiveConnectionsB, archiveConnectionsAtLoss + (recovered ? 1 : 0), context)
        }
        XCTAssertEqual(store.appStore.activeHostScope.profileID, host.id, context)
        XCTAssertEqual(store.conversationStore.activeProfileID, host.id, context)
        XCTAssertEqual(store.isAppInBackground, background, context)
        XCTAssertEqual(store.selectedSessionID, opened ? host.archive.id : nil, context)
        XCTAssertEqual(store.connectedSessionID, subscribed ? host.archive.id : nil, context)
        XCTAssertEqual(store.connectedHostScope, subscribed ? store.appStore.activeHostScope : nil, context)
        XCTAssertEqual(store.sessionsByID[host.archive.id]?.title, host.archive.title, context)
        XCTAssertEqual(store.sessionsByID[host.archive.id]?.isRunning, false, context)
        XCTAssertNil(store.sessionsByID[host.archive.id]?.activeTurnID, context)
        XCTAssertEqual(store.sessionsByID[host.chat.id]?.isRunning, true, context)
        XCTAssertEqual(store.sessionsByID[host.chat.id]?.activeTurnID, host.chat.activeTurnID, context)
        let hasCursor = opened || (trace.contains(.pageA) && !trace.contains(.switchB))
        XCTAssertEqual(store.historyPreviousCursorBySessionID[host.archive.id], hasCursor ? "\(host.id)-older" : nil, context)
        XCTAssertEqual(store.loadingEarlierHistorySessionIDs.contains(host.archive.id),
                       trace.contains(.requestEarlierA) && !trace.contains(.switchB), context)

        let sendingA = trace.contains(.guideA) && !trace.contains(.switchB)
        let sendingB = trace.contains(.guideB) && !trace.contains(.ackB)
        let pending = store.pendingGuidanceBySessionID[host.chat.id] ?? []
        XCTAssertEqual(pending.map(\.hostScope), sendingA || sendingB ? [store.appStore.activeHostScope] : [], context)
        assertHost(a, rowCount: trace.contains(.pageA) ? 2 : 0,
                   status: trace.contains(.guideA) ? (sendingA ? .sending : .uncertain) : nil)
        assertHost(b, rowCount: (refreshedBeforeLoss || recovered) ? 4 : (trace.contains(.notificationB) ? 2 : 0),
                   status: trace.contains(.guideB) ? (sendingB ? .sending : .sent) : nil)
    }

    private func assertHost(_ host: ReplayHost, rowCount: Int, status: MessageSendStatus?) {
        let cache = store.conversationStore.messagesByScopedSessionID
        let archive = cache[ScopedSessionID(profileID: host.id, sessionID: host.archive.id)] ?? []
        let chat = cache[ScopedSessionID(profileID: host.id, sessionID: host.chat.id)] ?? []
        if host.id == store.appStore.activeHostScope.profileID {
            XCTAssertEqual(store.conversationStore.messages(for: host.archive.id).map(\.id), archive.map(\.id), context)
            XCTAssertEqual(store.conversationStore.messages(for: host.chat.id).map(\.id), chat.map(\.id), context)
        }
        XCTAssertEqual(archive.map(\.content), host.rows.prefix(rowCount).map(\.content), context)
        let expected = status == nil ? [] : ["\(host.id) 继续"]
        XCTAssertEqual(chat.map(\.content), expected, context)
        XCTAssertEqual(chat.first?.clientMessageID, status == nil ? nil : clientID, context)
        XCTAssertEqual(chat.first?.sendStatus, status, context)
        XCTAssertEqual(host.sockets.flatMap(\.sentGuidance).map { $0.payload.textPrompt }, expected, context)
        XCTAssertTrue(host.sockets.allSatisfy { $0.sentTurns.isEmpty && $0.sentInputs.isEmpty }, context)
    }
}
