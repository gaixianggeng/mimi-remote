import SwiftUI
import XCTest
@testable import MimiRemote

final class AgyReplayRecoveryTests: XCTestCase {
    private let endpoint = "http://localhost:7777"

    func testOnlyAppliedTerminalEventsResumeAndResetDiscardsOldAcknowledgements() async throws {
        let suite = "AgyReplayRecoveryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let runtime = CodexAppServerSessionRuntime(
            endpoint: endpoint, token: "", runtimeProvider: "agy", gatewayDefaults: defaults
        )
        func cursor(_ provider: String = "agy", host: String? = nil) throws -> String? {
            let url = try CodexAppServerSessionRuntime.gatewayURL(
                endpoint: host ?? endpoint, sessionID: "", runtimeProvider: provider, defaults: defaults
            )
            return URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "last_seen" }?.value
        }

        let thread = "mock-thread"
        let item = CodexAppServerNotification(method: "item/completed", params: .object([
            "threadId": .string(thread),
            "turnId": .string("turn-boundary"),
            "item": .object(["id": .string("message"), "type": .string("agentMessage"), "text": .string("ready")])
        ]), replaySequence: 1899)
        let isBoundary = await runtime.isReplayBoundaryNotification(item)
        XCTAssertFalse(isBoundary)
        await runtime.handle(item)
        await runtime.handle(CodexAppServerNotification(method: "turn/completed", params: .object([
            "threadId": .string(thread),
            "turn": .object(["id": .string("turn-boundary"), "status": .string("completed")])
        ]), replaySequence: 1900))
        let events = await runtime.bufferedEvents(sessionID: thread, replayPolicy: .all)
        let boundary = try XCTUnwrap(events.compactMap { event -> AgentEventMetadata? in
            guard case .turnCompleted(let metadata) = event else { return nil }
            return metadata
        }.last)
        XCTAssertEqual(boundary.replayBoundarySequence, 1900)
        XCTAssertNil(try cursor(), "收到通知不能代替界面确认")
        await runtime.acknowledgeAppliedReplayBoundary(1900, epoch: boundary.replayCursorEpoch)
        await runtime.acknowledgeAppliedReplayBoundary(1800, epoch: boundary.replayCursorEpoch)
        XCTAssertEqual(try cursor(), "1900")
        XCTAssertNil(try cursor("claude"))
        XCTAssertNil(try cursor(host: "http://localhost:7778"))

        await runtime.handle(CodexAppServerNotification(
            method: "_mimi/claudeReplayCursor/reset", params: .object(["sequence": .int(0)])
        ))
        await runtime.acknowledgeAppliedReplayBoundary(1901, epoch: boundary.replayCursorEpoch)
        XCTAssertEqual(try cursor(), "0")
        // A reset can arrive before the session starts observing its pending buffer.
        // A larger sequence from the previous epoch must not hide the new boundary.
        await runtime.handle(CodexAppServerNotification(method: "turn/completed", params: .object([
            "threadId": .string(thread),
            "turn": .object(["id": .string("turn-after-reset"), "status": .string("completed")])
        ]), replaySequence: 3))
        let fresh = await runtime.bufferedEvents(sessionID: thread, replayPolicy: .all)
        let session = makeSession(
            id: thread, projectID: "project", title: "AGY", status: "history", source: "agy", runtimeProvider: "agy"
        )
        let state = CodexAppServerBufferedEventReplay.stateOnly(
            events + fresh, currentSession: session, pendingInteractionIDs: []
        )
        guard case .sessionStatus(_, let status) = state.last else { return XCTFail("Missing applied boundary") }
        let sequence = try XCTUnwrap(status.replayBoundarySequence)
        XCTAssertEqual(sequence, 3)
        XCTAssertEqual(status.replayCursorEpoch, 1)
        await runtime.acknowledgeAppliedReplayBoundary(sequence, epoch: status.replayCursorEpoch)
        XCTAssertEqual(try cursor(), "3")
    }

    func testHandshakePreservesGatewayReasonRatherThanAmbiguousDelivery() async throws {
        let transport = FakeCodexAppServerTransport()
        let connection = CodexAppServerConnection(transport: transport, requestTimeout: 2)
        let url = try XCTUnwrap(URL(string: "ws://localhost:7777/api/app-server/ws?runtime=agy"))
        let task = Task { try await connection.connect(url: url, token: "") }
        _ = try await waitForFakeAppServerMessages(transport, count: 1)
        transport.enqueue(#"{"id":null,"error":{"code":-32081,"message":"unavailable","data":{"code":"AGY_ADAPTER_UNAVAILABLE","bridgeStatus":"agy_signed_out"}}}"#)
        do {
            try await task.value
            XCTFail("A rejected handshake cannot succeed")
        } catch CodexAppServerConnectionError.appServer(let reason) {
            XCTAssertEqual(reason.data?.objectValue?["bridgeStatus"]?.stringValue, "agy_signed_out")
            XCTAssertEqual(UserFacingError(reason).message, L10n.text("ui.runtime_diagnostic_agy_signed_out_message"))
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testAgyHandshakeFailureIsSharedOnlyWithinOneLibraryTraversal() async {
        let workspaces = ["first", "second", "third"].map { AgentWorkspace(project: makeProject(id: $0)) }
        let client = MockSessionStoreClient(
            projects: workspaces.map(\.project), sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true, "agy": true],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        client.workspacePageHandler = { _, provider in
            if provider == "agy" {
                throw CodexAppServerConnectionError.outcomeUnknown(method: "initialize", id: .int(1), cause: "timeout")
            }
            return SessionsPage(sessions: [])
        }
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = workspaces
        await store.refreshSessionLibraryIndex()
        XCTAssertEqual(client.requestedWorkspaceRuntimes.filter { $0 == "agy" }.count, 1)
        XCTAssertEqual(client.requestedWorkspaceRuntimes.filter { $0 == "claude" }.count, 3)
        XCTAssertFalse(client.requestedControlledGlobalRuntimes.contains("agy"))
        XCTAssertTrue(client.requestedControlledGlobalRuntimes.contains("claude"))

        client.workspacePageHandler = { workspace, provider in
            if provider == "agy", workspace.id == workspaces[0].id {
                throw CodexAppServerConnectionError.timeout(method: "thread/list", id: .int(2))
            }
            return SessionsPage(sessions: [])
        }
        await store.refreshSessionLibraryIndex()
        XCTAssertEqual(client.requestedWorkspaceRuntimes.filter { $0 == "agy" }.count, 4)
        XCTAssertTrue(client.requestedControlledGlobalRuntimes.contains("agy"))

        // 同文标志不能覆盖另一类 RPC 错误。单个目录失败不应阻断其他目录。
        for (number, detail) in [(-32602, "AGY_ADAPTER_LIMIT_EXCEEDED"), (-32081, "AGY_ADAPTER_OTHER")] {
            let before = client.requestedWorkspaceRuntimes.filter { $0 == "agy" }.count
            client.workspacePageHandler = { _, provider in
                if provider == "agy" {
                    throw CodexAppServerConnectionError.appServer(CodexAppServerError(
                        code: number, message: "request error", data: .object(["code": .string(detail)])
                    ))
                }
                return SessionsPage(sessions: [])
            }
            await store.refreshSessionLibraryIndex()
            XCTAssertEqual(client.requestedWorkspaceRuntimes.filter { $0 == "agy" }.count - before, 3, detail)
        }
    }
}

extension AgyReplayRecoveryTests {
    func testResumeDrainsOldTurnsWhenTheHistoryWasReadElsewhere() async throws {
        try await verifyOrderedReplay(readHistoryOnResident: false)
    }

    func testResidentSnapshotsWaitForOldTurnsAndKeepOnlyUncoveredLiveText() async throws {
        try await verifyOrderedReplay(readHistoryOnResident: true)
    }

    private func verifyOrderedReplay(readHistoryOnResident: Bool) async throws {
        let project = AgentProject(id: "ordered", name: "Ordered", path: "/tmp/ordered")
        let runtime = CodexAppServerSessionRuntime(
            endpoint: endpoint, token: "", runtimeProvider: "agy", longRunningRequestTimeout: 3,
            initialConfig: makeDirectAppServerConfig(project: project)
        )
        let transport = FakeCodexAppServerTransport()
        let connection = CodexAppServerConnection(transport: transport, requestTimeout: 3)
        // 手动转发同一 FIFO，固定复现回包已到、通知泵尚未消费的窗口。
        var incoming = await connection.notificationDeliveries(orderAgySnapshots: true).makeAsyncIterator()
        let (deliveries, pump) = AsyncStream<CodexAppServerNotificationDelivery>.makeStream()
        var replay = [
            #"{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"A"}}}"#,
            #"{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"A","status":"completed"}}}"#,
            #"{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"B"}}}"#
        ]
        if readHistoryOnResident {
            replay.append(#"{"method":"item/agentMessage/delta","params":{"threadId":"thread","turnId":"B","itemId":"msg","delta":"ABC"}}"#)
        }
        for frame in replay { await connection.ingestTextForTesting(frame) }
        try await connectFakeAppServer(connection, transport: transport)
        await runtime.installConnection(CodexAppServerPreparedConnection(
            connection: connection, notifications: deliveries, serverRequests: await connection.serverRequests()
        ))
        await runtime.handle(try decodeAppServerNotification(
            #"{"method":"thread/started","params":{"thread":{"id":"thread","cwd":"/tmp/ordered","source":"appServer","status":{"type":"active"}}}}"#
        ))
        let subscription = await runtime.attachEventsDeferringStateReplay(sessionID: "thread")
        func forwardReplay() async throws {
            for _ in replay {
                let delivery = await incoming.next()
                guard let delivery, case .notification = delivery else { throw AgentAPIError.invalidResponse }
                pump.yield(delivery)
            }
        }
        let increment = #"{"method":"item/agentMessage/delta","params":{"threadId":"thread","turnId":"B","itemId":"msg","delta":"D"}}"#
        var boundary: HistoryReplayBoundary?
        if readHistoryOnResident {
            let builder = CodexAppServerRequestBuilder(allowlistedProjects: [project])
            let history = Task {
                try await runtime.sendHistoryPage(
                    builder.threadTurnsList(threadID: "thread"), timeout: 3, firstPageSessionID: "thread"
                )
            }
            let page = try await waitForFakeAppServerRequest(transport, method: "thread/turns/list")
            await connection.ingestTextForTesting(#"""
            {"id":\#(try jsonFragment(for: page.id)),"result":{"data":[{"id":"B","status":"inProgress",
            "itemsView":"full","items":[{"id":"msg","type":"agentMessage","text":"ABC"}]}],"nextCursor":null}}
            """#)
            await connection.ingestTextForTesting(increment)
            try await forwardReplay()
            guard let snapshot = await incoming.next(), case .orderedResponse(page.id, .some) = snapshot else {
                return XCTFail("The history receipt must precede the live delta")
            }
            pump.yield(snapshot)
            let receipt = try await history.value
            boundary = try XCTUnwrap(receipt.boundary)
        } else {
            await connection.ingestTextForTesting(increment)
        }
        let connect = Task { try await runtime.connectForEvents(sessionID: "thread") }
        let resume = try await waitForFakeAppServerRequest(transport, method: "thread/resume")
        await connection.ingestTextForTesting(#"""
        {"id":\#(try jsonFragment(for: resume.id)),"result":{"thread":{"id":"thread","cwd":"/tmp/ordered",
        "source":"appServer","status":{"type":"active"},"turns":[{"id":"A","status":"completed","items":[]},
        {"id":"B","status":"inProgress","items":[]}]}}}
        """#)
        await connection.ingestTextForTesting(
            #"{"method":"item/agentMessage/delta","params":{"threadId":"thread","turnId":"B","itemId":"msg","delta":"E"}}"#
        )
        if !readHistoryOnResident {
            try await forwardReplay()
        }
        guard let delta = await incoming.next(), case .notification = delta,
              let barrier = await incoming.next(), case .orderedResponse(resume.id, nil) = barrier else {
            return XCTFail("The subscription must wait for queued notifications")
        }
        pump.yield(delta)
        pump.yield(barrier)
        try await connect.value
        await runtime.completeDeferredStateReplay(
            sessionID: "thread", token: subscription.token, historyReplayBoundary: boundary
        )
        guard case .notification(let live) = await incoming.next() else { return XCTFail("Lost live delta") }
        await runtime.handle(live, from: connection)
        await runtime.finishAttachedEventStreams(sessionID: "thread")
        var started: [String] = []
        var text = ""
        for await event in subscription.events {
            if case .turnStarted(let metadata) = event, let turn = metadata.turnID { started.append(turn) }
            if case .assistantDelta(let delta, _) = event { text += delta.text }
        }
        XCTAssertEqual(started, ["B"])
        XCTAssertEqual(text, "DE", "历史已有 ABC，只有屏障后的增量应继续拼接")
        let pending = await runtime.agyReads.historyPages.count
        XCTAssertEqual(pending, 0)
        await runtime.shutdownForHostSwitch()
    }

    func testCancelledOrDisconnectedSnapshotDoesNotWaitForTheNotificationPump() async throws {
        for cancel in [true, false] {
            let transport = FakeCodexAppServerTransport()
            let connection = CodexAppServerConnection(transport: transport, requestTimeout: 3)
            var incoming = await connection.notificationDeliveries(orderAgySnapshots: true).makeAsyncIterator()
            try await connectFakeAppServer(connection, transport: transport)
            let task = Task { try await connection.send(CodexAppServerRequestSpec(method: "thread/resume")) }
            let resume = try await waitForFakeAppServerRequest(transport, method: "thread/resume")
            await connection.ingestTextForTesting(#"{"id":\#(try jsonFragment(for: resume.id)),"result":{}}"#)
            await connection.ingestTextForTesting(#"{"method":"_mimi/orderedResponse","params":{}}"#)
            guard case .orderedResponse(resume.id, nil) = await incoming.next(),
                  case .notification = await incoming.next() else { return XCTFail("Expected a local barrier") }
            if cancel { task.cancel() } else { await connection.disconnect() }
            do {
                _ = try await task.value
                XCTFail("An abandoned snapshot cannot succeed")
            } catch CodexAppServerConnectionError.outcomeUnknown(_, _, let cause) {
                XCTAssertFalse(cause.contains(L10n.text("ui.request_timed_out_after_sending")))
            } catch is CancellationError {
                XCTAssertTrue(cancel)
            }
            await connection.releaseOrderedResponse(resume.id)
            await connection.disconnect()
        }
    }
}

private func agyAdapterStartError() -> CodexAppServerConnectionError {
    .appServer(CodexAppServerError(
        code: -32081, message: "adapter error", data: .object(["code": .string("AGY_ADAPTER_START_FAILED")])
    ))
}

private func agyAdapterLimitError() -> CodexAppServerConnectionError {
    .appServer(CodexAppServerError(
        code: -32081, message: "busy", data: .object(["code": .string("AGY_ADAPTER_LIMIT_EXCEEDED")])
    ))
}

extension AgyReplayRecoveryTests {
    @MainActor
    func testAgyFallbackCannotVerifyUnboundLegacyHost() async throws {
        let suite = "AgyUnbound.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = ConnectionProfile(
            id: "legacy", displayName: "Legacy", endpoint: "https://legacy.example.invalid:8787",
            lastSuccessfulAt: nil, installationID: nil
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let vault = TokenStore(keychain: TestKeychainOperations())
        try vault.save(UUID().uuidString, profileID: profile.id)
        for gatewayIsReady in [false, true] {
            let app = AppStore(
                defaults: defaults, tokenStore: vault, prefersLocalConnection: false,
                routeProbe: { _, _, _ in
                    if !gatewayIsReady { throw agyAdapterStartError() }
                },
                routeVersionProbe: { _, _, _ in
                    VersionResponse(name: "test", version: "1", installationID: nil, protocolRevision: 2)
                }
            )
            let connected = await app.preflightConnection(force: true)
            XCTAssertEqual(connected, gatewayIsReady, "旧档案可正常握手，但仅凭协议兼容不能把适配器故障当作主机就绪")
            XCTAssertEqual(app.connectionStatus.isConnected, gatewayIsReady)
            XCTAssertNil(app.currentAgyListError)
        }
    }

    @MainActor
    func testStartupFailureRequiresACompatibleVerifiedComputer() async throws {
        try await checkPreflight(agyAdapterStartError(), expectedKey: "ui.workspace_agy_adapter_start_failed")
        try await checkPreflight(agyAdapterLimitError(), expectedKey: "ui.workspace_agy_connection_limit")
    }

    @MainActor
    private func checkPreflight(_ rejection: CodexAppServerConnectionError, expectedKey: String) async throws {
        let suite = "AgyGateway.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = ConnectionProfile(
            id: "test-profile", displayName: "Local test", endpoint: "https://host.example.test",
            lastSuccessfulAt: nil, installationID: "expected-host"
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let vault = TokenStore(keychain: TestKeychainOperations())
        try vault.save(UUID().uuidString, profileID: profile.id)
        for (identity, revision, expected) in [("expected-host", 2, true), ("wrong-host", 2, false), ("expected-host", 0, false)] {
            let app = AppStore(
                defaults: defaults, tokenStore: vault, prefersLocalConnection: false,
                routeProbe: { _, _, _ in throw rejection },
                routeVersionProbe: { _, _, _ in
                    VersionResponse(name: "test", version: "1", installationID: identity, protocolRevision: revision)
                }
            )
            let connected = await app.preflightConnection(force: true)
            XCTAssertEqual(connected, expected)
            XCTAssertEqual(app.connectionStatus.isConnected, expected)
            XCTAssertEqual(app.currentAgyListError, expected ? L10n.text(expectedKey) : nil)
        }
    }

    @MainActor
    func testAgyDetailFailureStopsTransportRetryAndManualHistoryRestoresSubscription() async throws {
        try await checkDetailRetry(agyAdapterStartError(), key: "ui.workspace_agy_adapter_start_failed")
        try await checkDetailRetry(agyAdapterLimitError(), key: "ui.workspace_agy_connection_limit")
    }

    @MainActor
    private func checkDetailRetry(_ failure: CodexAppServerConnectionError, key: String) async throws {
        let project = makeProject(id: "agy-recovery")
        let session = makeSession(
            id: "recovery", projectID: project.id, title: "History", status: SessionStatus.history.rawValue,
            source: "agy", runtimeProvider: "agy", resumeID: "recovery"
        )
        let client = MockSessionStoreClient(
            projects: [project], sessions: [session], messagesResult: [], messagesError: failure,
            runtimeChannelAvailability: ["agy": true]
        )
        let app = makeIsolatedAppStore()
        app.endpoint = endpoint
        app.token = UUID().uuidString
        app.connectionStatus = .connected("test")
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            }
        )
        store.projects = [project]
        store.upsert(session)
        store.selectedSessionID = session.id
        store.connectWebSocket(session, allowNonRunning: true)
        store.webSocketReconnectAttemptBySessionID[session.id] = 1
        let socket = try XCTUnwrap(sockets.first)
        socket.emitStatus(.agyAdapterFailed(L10n.text(key)))
        try await waitForWebSocketStatus(.agyAdapterFailed(L10n.text(key)), store: store)
        XCTAssertNil(store.webSocketReconnectTask)
        XCTAssertNil(store.webSocketReconnectAttemptBySessionID[session.id])
        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertEqual(store.errorPresentation?.category, .described)
        _ = await store.loadHistory(for: session, force: true)
        let notice = try XCTUnwrap(store.historySavingsNoticesBySessionID[session.id])
        XCTAssertEqual(notice.message, L10n.text(key))
        XCTAssertEqual(notice.coveredErrorMessage, store.errorMessage)
        client.messagesPageHandler = { _ in HistoryMessagesPage(messages: []) }
        await store.loadFullHistoryForSelectedSession()
        XCTAssertEqual(sockets.count, 2)
        XCTAssertNil(store.historySavingsNoticesBySessionID[session.id])
        XCTAssertNil(store.errorMessage)
        store.disconnectWebSocket()
    }

    @MainActor
    func testWideListRetriesOnlyAgyAndClearsFailureOnlyOnLiveListSuccess() async throws {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true, "agy": true],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        let app = makeIsolatedAppStore()
        app.endpoint = endpoint
        app.token = UUID().uuidString
        app.connectionStatus = .connected("test")
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        let pages = WideWorkspaceSessionPages()
        func context(_ selection: WorkspaceSessionBrowseScope) -> WideSessionListContext {
            WideSessionListContext(
                selectedWorkspaceID: "all", selectedProject: nil, projectIcon: nil,
                browseScope: .constant(selection), enabledRuntimes: [.codex, .claude, .agy],
                onOpenGitChanges: nil, onCustomizeWorkspaceIcon: nil, onRemoveWorkspace: nil,
                onSelectWorkspace: { _ in }
            )
        }
        let early = app.beginAgyListObservation()
        do {
            _ = try await store.requestSessionListPage(scope: app.activeHostScope, workspace: nil, runtime: "agy") {
                throw agyAdapterStartError()
            }
            XCTFail("Unexpectedly loaded")
        } catch {}
        let agy = context(.single(.agy))
        let message = L10n.text("ui.workspace_agy_adapter_start_failed")
        XCTAssertEqual(agy.agyListNotice(store: store, pages: pages, directory: nil)?.message, message)
        XCTAssertNotNil(context(.all).agyListNotice(store: store, pages: pages, directory: nil))
        XCTAssertNil(context(.single(.claude)).agyListNotice(store: store, pages: pages, directory: nil))
        app.connectionStatus = .failed("offline")
        XCTAssertNil(agy.agyListNotice(store: store, pages: pages, directory: nil))
        app.connectionStatus = .connected("test")
        _ = try await store.requestSessionListPage(scope: app.activeHostScope, workspace: nil, runtime: "claude") {
            SessionsPage(sessions: [])
        }
        _ = await store.retryRuntimeAvailability("agy")
        XCTAssertEqual(app.currentAgyListError, message)
        await agy.retryAgyList(store: store, pages: pages, directory: nil)
        XCTAssertEqual(client.requestedControlledGlobalRuntimes, ["agy"])
        XCTAssertNil(app.currentAgyListError)
        app.finishAgyListObservation(early, message: message)
        XCTAssertNil(app.currentAgyListError)
        XCTAssertNil(store.lastSessionLibraryIndexRefreshAt)
    }

    @MainActor
    func testWideLibraryOffersAgyOnlyRetryAfterResidentConnectionLimit() async throws {
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            runtimeChannelAvailability: ["claude": true, "agy": true],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        let app = makeIsolatedAppStore()
        app.endpoint = endpoint
        app.token = UUID().uuidString
        app.connectionStatus = .connected("test")
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
        )
        let pages = WideWorkspaceSessionPages()
        func context(_ selection: WorkspaceSessionBrowseScope) -> WideSessionListContext {
            WideSessionListContext(
                selectedWorkspaceID: "all", selectedProject: nil, projectIcon: nil,
                browseScope: .constant(selection), enabledRuntimes: [.claude, .agy],
                onOpenGitChanges: nil, onCustomizeWorkspaceIcon: nil, onRemoveWorkspace: nil,
                onSelectWorkspace: { _ in }
            )
        }
        let failure = CodexAppServerConnectionError.appServer(CodexAppServerError(
            code: -32081, message: "busy", data: .object(["code": .string("AGY_ADAPTER_LIMIT_EXCEEDED")])
        ))
        do {
            _ = try await store.requestSessionListPage(scope: app.activeHostScope, workspace: nil, runtime: "agy") {
                throw failure
            }
            XCTFail("The resident connection should have been rejected")
        } catch CodexAppServerConnectionError.appServer(let rejection) {
            XCTAssertEqual(rejection.data?.objectValue?["code"]?.stringValue, "AGY_ADAPTER_LIMIT_EXCEEDED")
            XCTAssertTrue(CodexAppServerConnectionError.isAgyAdapterFailure(failure))
        }
        _ = try await store.requestSessionListPage(scope: app.activeHostScope, workspace: nil, runtime: "claude") {
            SessionsPage(sessions: [])
        }
        let all = context(.all)
        let key = "ui.workspace_agy_connection_limit"
        let expected = L10n.text(key)
        XCTAssertNotEqual(expected, key)
        XCTAssertEqual(all.agyListNotice(store: store, pages: pages, directory: nil)?.message, expected)
        XCTAssertEqual(context(.single(.agy)).agyListNotice(store: store, pages: pages, directory: nil)?.message, expected)
        XCTAssertNil(context(.single(.claude)).agyListNotice(store: store, pages: pages, directory: nil))
        XCTAssertTrue(app.connectionStatus.isConnected)
        await all.retryAgyList(store: store, pages: pages, directory: nil)
        XCTAssertEqual(client.requestedControlledGlobalRuntimes, ["agy"])
        XCTAssertNil(app.currentAgyListError)
    }

    @MainActor
    func testWideDirectoryAgyNoticeLeavesOtherFailuresAndTheirReloadAvailable() async throws {
        let project = makeProject(id: "multiple-failures")
        let client = MockSessionStoreClient(
            projects: [project], sessions: [],
            runtimeChannelAvailability: ["claude": true, "agy": true]
        )
        let failure = URLError(.cannotConnectToHost)
        client.workspacePageHandler = { _, runtime in
            if runtime == "agy" { throw agyAdapterLimitError() }
            throw failure
        }
        let app = makeIsolatedAppStore()
        app.endpoint = endpoint
        app.token = UUID().uuidString
        app.connectionStatus = .connected("test")
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.sidebarProjects = [project]
        store.recentWorkspaces = [AgentWorkspace(project: project)]
        store.availableRuntimeProviders = ["claude", "agy"]
        let context = WideSessionListContext(
            selectedWorkspaceID: project.id, selectedProject: project, projectIcon: nil,
            browseScope: .constant(.all), enabledRuntimes: [.claude, .agy],
            onOpenGitChanges: nil, onCustomizeWorkspaceIcon: nil, onRemoveWorkspace: nil,
            onSelectWorkspace: { _ in }
        )
        let pages = WideWorkspaceSessionPages()
        let key = try XCTUnwrap(context.directoryKey(hostScope: app.activeHostScope))
        await pages.select(key, in: store)
        XCTAssertNotNil(context.agyListNotice(store: store, pages: pages, directory: key))
        XCTAssertEqual(pages.failure(for: key, in: store, excludingAgy: true), UserFacingError(failure).message)
        client.workspacePageHandler = { _, runtime in
            if runtime == "agy" { throw agyAdapterLimitError() }
            return SessionsPage(sessions: [])
        }
        await pages.reload(key, in: store)
        XCTAssertNotNil(context.agyListNotice(store: store, pages: pages, directory: key))
        XCTAssertNil(pages.failure(for: key, in: store, excludingAgy: true))
    }

    @MainActor
    func testAgyRecoveryInSingleFilterUpdatesFailedMixedStreamWithoutLosingClaudePages() async throws {
        try await verifyMixedAgyRecovery(fromSingle: true)
    }

    @MainActor
    func testRetryFromMixedBannerKeepsExpandedClaudePagesAndOnlyReloadsAgy() async throws {
        try await verifyMixedAgyRecovery(fromSingle: false)
    }

    @MainActor
    private func verifyMixedAgyRecovery(fromSingle: Bool) async throws {
        let project = makeProject(id: "filter-recovery")
        let workspace = AgentWorkspace(project: project)
        func rows(_ runtime: String, count: Int) -> [AgentSession] {
            (0..<count).map {
                let id = "\(runtime)-\($0)"
                return makeSession(
                    id: id, projectID: project.id, title: id, status: SessionStatus.history.rawValue,
                    source: runtime, runtimeProvider: runtime, resumeID: id
                )
            }
        }
        let claude = rows("claude", count: SessionStore.initialSessionPageLimit + 1)
        let agy = rows("agy", count: 1)
        let client = MockSessionStoreClient(
            projects: [project], sessions: [],
            runtimeChannelAvailability: ["claude": true, "agy": true]
        )
        var claudeCount = 0
        client.workspacePageHandler = { _, runtime in
            if runtime == "agy" { throw agyAdapterStartError() }
            claudeCount += 1
            if claudeCount == 1 {
                return SessionsPage(sessions: Array(claude.dropLast()), nextCursor: "older", hasMore: true)
            }
            return SessionsPage(sessions: Array(claude.suffix(1)))
        }
        let app = makeIsolatedAppStore()
        app.endpoint = endpoint
        app.token = UUID().uuidString
        app.connectionStatus = .connected("test")
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.sidebarProjects = [project]
        store.recentWorkspaces = [workspace]
        store.availableRuntimeProviders = ["claude", "agy"]
        let coordinator = WorkspaceMergedSessionCoordinator()
        let mixed = WorkspaceMergedPresentationKey(
            hostScope: app.activeHostScope, workspaceID: project.id,
            workspacePath: project.path, enabledRuntimes: [.claude, .agy]
        )
        func projection() -> WorkspaceMergedProjection {
            coordinator.projection(for: mixed, sessionStore: store)
        }
        await coordinator.refresh(project: project, key: mixed, sessionStore: store)
        await coordinator.loadMore(project: project, key: mixed, sessionStore: store)
        XCTAssertEqual(projection().partialNotice?.unavailableRuntimes, [.agy])
        XCTAssertEqual(projection().visibleSessions.count, claude.count)
        client.workspacePageHandler = { _, runtime in
            if runtime == "agy" { return SessionsPage(sessions: agy) }
            return SessionsPage(sessions: Array(claude.dropLast()), nextCursor: "older", hasMore: true)
        }
        if !fromSingle {
            let start = client.requestedWorkspaceRuntimes.count
            await coordinator.reloadAfterFailure(project: project, key: mixed, sessionStore: store)
            XCTAssertEqual(Array(client.requestedWorkspaceRuntimes.dropFirst(start)), ["agy"])
            XCTAssertFalse(projection().partialNotice?.unavailableRuntimes.contains(.agy) == true)
            XCTAssertEqual(Set(projection().visibleSessions.map(\.id)), Set((claude + agy).map(\.id)))
            return
        }
        let page = try await store.workspaceRuntimeSessionsPage(
            projectID: project.id, runtimeProvider: "agy", cursor: nil,
            limit: SessionStore.initialSessionPageLimit, restartFromFirst: true
        )
        XCTAssertNil(app.currentAgyListError)
        let before = client.requestedWorkspaceRuntimes
        func apply(_ path: String, runtime: String = "agy") {
            let single = WorkspaceSessionPresentationKey(
                hostScope: app.activeHostScope, workspaceID: project.id, workspacePath: path, runtimeProvider: runtime
            )
            coordinator.applySingleRuntimeFirstPage(page, for: single, to: mixed, sessionStore: store)
        }
        apply(project.path + "/other")
        apply(project.path, runtime: "claude")
        XCTAssertEqual(projection().partialNotice?.unavailableRuntimes, [.agy])
        apply(project.path)
        await coordinator.reconcileAvailableRuntimeProviders(project: project, key: mixed, sessionStore: store)
        XCTAssertFalse(projection().partialNotice?.unavailableRuntimes.contains(.agy) == true)
        XCTAssertEqual(Set(projection().visibleSessions.map(\.id)), Set((claude + agy).map(\.id)))
        XCTAssertEqual(client.requestedWorkspaceRuntimes, before)
    }

    @MainActor
    func testWideDirectoryAgyRetryPreservesOtherStreamsAndRechecksDisabledProvider() async throws {
        let project = makeProject(id: "wide-recovery")
        let workspace = AgentWorkspace(project: project)
        func rows(_ runtime: String, count: Int) -> [AgentSession] {
            (0..<count).map {
                let id = "\(runtime)-\($0)"
                return makeSession(
                    id: id, projectID: project.id, title: id, status: SessionStatus.history.rawValue,
                    source: runtime, runtimeProvider: runtime, resumeID: id
                )
            }
        }
        let claude = rows("claude", count: SessionStore.initialSessionPageLimit)
        let agy = rows("agy", count: 1)
        let disabled = RuntimeChannelDiagnostic(
            provider: "agy", status: "agy_signed_out", cliVersion: nil, minimumCLIVersion: nil,
            lastProbeError: nil, fix: nil
        )
        for selection in [WorkspaceSessionBrowseScope.all, .single(.agy)] {
            let client = MockSessionStoreClient(
                projects: [project], sessions: [],
                runtimeChannelAvailability: ["claude": true, "agy": selection.isAll]
            )
            client.workspacePageHandler = { _, runtime in
                if runtime == "agy" { throw agyAdapterStartError() }
                return SessionsPage(sessions: claude, nextCursor: "older", hasMore: true)
            }
            let app = makeIsolatedAppStore()
            app.endpoint = endpoint
            app.token = UUID().uuidString
            app.connectionStatus = .connected("test")
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(), clientFactory: { client }
            )
            store.projects = [project]
            store.sidebarProjects = [project]
            store.recentWorkspaces = [workspace]
            store.availableRuntimeProviders = ["claude", "agy"]
            if !selection.isAll {
                client.runtimeChannelDiagnosticsHandler = { ["agy": disabled] }
                _ = await store.retryRuntimeAvailability("agy")
                XCTAssertTrue(store.confirmedUnavailableRuntimeProviders.contains("agy"))
            }
            let context = WideSessionListContext(
                selectedWorkspaceID: project.id, selectedProject: project, projectIcon: nil,
                browseScope: .constant(selection), enabledRuntimes: [.claude, .agy],
                onOpenGitChanges: nil, onCustomizeWorkspaceIcon: nil, onRemoveWorkspace: nil,
                onSelectWorkspace: { _ in }
            )
            let pages = WideWorkspaceSessionPages()
            let key = try XCTUnwrap(context.directoryKey(hostScope: app.activeHostScope))
            await pages.select(key, in: store)
            XCTAssertNotNil(context.agyListNotice(store: store, pages: pages, directory: key))
            let start = client.requestedWorkspaceRuntimes.count
            let original = pages.selectionID(for: key, in: store)
            client.runtimeChannelAvailability["agy"] = true
            client.runtimeChannelDiagnosticsHandler = { [:] }
            client.workspacePageHandler = { _, _ in SessionsPage(sessions: agy) }
            await context.retryAgyList(store: store, pages: pages, directory: key)
            await pages.select(key, in: store)
            XCTAssertEqual(pages.selectionID(for: key, in: store), original)
            XCTAssertEqual(Array(client.requestedWorkspaceRuntimes.dropFirst(start)), ["agy"])
            XCTAssertTrue(client.requestedControlledGlobalRuntimes.isEmpty)
            XCTAssertEqual(pages.status(for: key).hasMore, selection.isAll)
            XCTAssertNil(context.agyListNotice(store: store, pages: pages, directory: key))
            let ids = Set(store.sessionLibrarySessions(workspaceID: project.id).map(\.id))
            XCTAssertTrue(ids.contains(agy[0].id))
            if selection.isAll { XCTAssertTrue(ids.contains(claude[0].id)) }
        }
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testAgyScopedRetrySkipsUnrelatedWorkspaceAndGlobalChannels() async {
        let workspace = AgentWorkspace(project: makeProject(id: "stage-four"))
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true, "agy": true],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        client.workspacePageHandler = { _, _ in throw agyAdapterStartError() }
        await store.refreshSessionLibraryIndex(authoritative: true, onlyRuntime: "agy")
        XCTAssertNotNil(store.appStore.currentAgyListError)
        XCTAssertTrue(client.requestedControlledGlobalRuntimes.isEmpty)
        client.workspacePageHandler = { _, _ in SessionsPage(sessions: []) }
        await store.refreshSessionLibraryIndex(authoritative: true, onlyRuntime: "agy")
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["agy", "agy"])
        XCTAssertEqual(client.requestedControlledGlobalRuntimes, ["agy"])
        XCTAssertNil(store.appStore.currentAgyListError)
    }
}
