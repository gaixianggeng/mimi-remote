import XCTest
@testable import MimiRemote

final class AgyReplayReadConnectionTests: XCTestCase {
    private let project = AgentProject(id: "agy-reader", name: "Reader", path: "/tmp/agy-reader")
    private let endpoint = "http://localhost:8787"

    private func fixture(supportsFork: Bool = false) -> (CodexAppServerSessionRuntime, FakeCodexAppServerTransportPool) {
        let pool = FakeCodexAppServerTransportPool()
        let channel = CodexAppServerChannelMetadata(
            id: "agy", runtimeID: "agy", title: "Antigravity", provider: "agy",
            type: "agy_acp_adapter", protocolName: "app_server_jsonrpc_stdio_v1",
            gatewayWSURL: "ws://localhost:8787/api/app-server/ws?runtime=agy",
            gatewayAvailable: true, managed: false, experimental: true, lifecycle: nil, bridge: nil,
            methods: ["initialize", "initialized", "thread/list", "thread/read", "thread/turns/list", "thread/items/list"]
                + (supportsFork ? ["thread/fork"] : []),
            capabilities: nil
        )
        let config = makeDirectAppServerConfig(project: project, channels: [channel])
        let runtime = CodexAppServerSessionRuntime(
            endpoint: endpoint, token: "fixture", runtimeProvider: "agy", transportFactory: { pool.make() },
            initialConfig: config, configProvider: { config }
        )
        return (runtime, pool)
    }

    func testForkRequiresCapabilityAndCopiesOnlyWholeSessionWithFreshPermissions() async throws {
        let workspace = AgentWorkspace(project: project)
        for supportsFork in [false, true] {
            let (runtime, pool) = fixture(supportsFork: supportsFork)
            do {
                _ = try await runtime.forkSession(
                    threadID: "source", workspace: workspace, reason: .duplicate, lastTurnID: supportsFork ? "old" : nil
                )
                XCTFail("Old hosts and point-in-time forks must be rejected before connecting")
            } catch CodexAppServerSessionRuntimeError.gatewayUnavailable {}
            XCTAssertNil(pool.transport(at: 0))
            guard supportsFork else { continue }

            let task = Task {
                try await runtime.forkSession(threadID: "source", workspace: workspace, reason: .duplicate)
            }
            let server = try await waitForFakeAppServerTransport(in: pool, index: 0)
            try await initialize(server)
            let copy = try await waitForFakeAppServerRequest(server, method: "thread/fork")
            XCTAssertEqual(copy.params?["threadId"]?.stringValue, "source")
            XCTAssertEqual(copy.params?["cwd"]?.stringValue, project.path)
            XCTAssertNil(copy.params?["lastTurnId"])
            XCTAssertNil(copy.params?["mimiPreserveThreadPermissions"])
            XCTAssertEqual(copy.params?["approvalPolicy"]?.stringValue, "on-request")
            let row = appServerThreadJSON(id: "copy", cwd: project.path, source: "cli", updatedAt: 1780490300, statusType: "idle")
            transportResponse(server, id: copy.id, result: #"{"thread":\#(row)}"#)
            let result = try await task.value
            XCTAssertEqual(result.id, "copy")
            XCTAssertEqual(result.runtimeProvider, "agy")
            XCTAssertEqual(result.sessionOrigin, "cli")
            await runtime.handle(CodexAppServerNotification(method: "_mimi/agy/modelChanged", params: .object([
                "threadId": .string("copy"), "model": .string("Hydrogen"), "reasoningEffort": .string("max"),
                "supportedReasoningEfforts": .array([.string("none"), .string("max")])
            ])))
            let sessions = await runtime.contextsBySessionID
            XCTAssertEqual(sessions["copy"]?.session.agyModel?.effort, .max)
            XCTAssertNil(sessions["source"]?.session.agyModel)
            await runtime.shutdownForHostSwitch()
        }
    }

    @MainActor
    func testDuplicateMenuOnlyForAvailableWritableCLISessions() {
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
        var session = AgentSession(
            id: "cli", projectID: project.id, project: project.name, dir: project.path,
            title: "Copy me", status: "completed", source: "agy", runtimeProvider: "agy",
            resumeID: "cli", createdAt: nil, updatedAt: nil, canAcceptDirectInput: true, sessionOrigin: "cli"
        )
        store.availableRuntimeProviders.insert("agy")
        XCTAssertFalse(SessionRowActionState(session: session, sessionStore: store).supportsDuplicate)
        store.agyDuplicateAvailable = true
        XCTAssertTrue(SessionRowActionState(session: session, sessionStore: store).supportsDuplicate)
        XCTAssertFalse(store.supportsCodexThreadManagement(session))
        session.status = "waiting_for_input"
        XCTAssertFalse(SessionRowActionState(session: session, sessionStore: store).canDuplicate)
        session.status = "completed"
        session.canAcceptDirectInput = false
        XCTAssertFalse(store.supportsSessionDuplicate(session))
        session.canAcceptDirectInput = true
        session.cwdMissing = true
        XCTAssertFalse(store.supportsSessionDuplicate(session))
        session.cwdMissing = false
        for origin in ["other", nil] {
            session.sessionOrigin = origin
            XCTAssertFalse(store.supportsSessionDuplicate(session))
        }
        session.sessionOrigin = "cli"
        store.availableRuntimeProviders.remove("agy")
        XCTAssertFalse(store.supportsSessionDuplicate(session))
    }

    @MainActor
    func testLiveModelSwitchUsesActualLevelsAndPreservesANewerComposerChoice() throws {
        let levels = ["none", "low", "medium", "high", "xhigh", "max"]
        let catalog = ["Carbon", "Hydrogen"].map {
            CodexAppServerModelOption(id: $0, runtimeProvider: "agy", supportedReasoningEfforts: ["low", "high"])
        }
        let current = try XCTUnwrap(AgySessionModel(.object([
            "model": .string("Hydrogen"), "reasoningEffort": .string("max"),
            "supportedReasoningEfforts": .array(levels.map { .string($0) })
        ])))
        let menu = catalog.map(current.menuOption)
        let layout = ModelReasoningGridCatalog.layout(runtimeProvider: "agy", options: menu)
        XCTAssertEqual(layout.efforts.map(\.rawValue), levels)
        XCTAssertEqual(ModelReasoningGridCatalog.preferredDefaultEffort(
            runtimeProvider: "agy", option: menu[1], layout: layout
        ), .max)
        XCTAssertEqual(menu[0], catalog[0])
        var options = CodexAppServerTurnOptions.default
        options.runtimeProvider = "agy"
        options.model = nil
        current.synchronize(&options, previous: nil, catalog: menu)
        XCTAssertEqual(options.model, "Hydrogen")
        XCTAssertEqual(options.reasoningEffort, .max)
        let next = try XCTUnwrap(AgySessionModel(.object([
            "model": .string("Carbon"), "reasoningEffort": .string("low")
        ])))
        options.reasoningEffort = .high
        next.synchronize(&options, previous: current, catalog: menu)
        XCTAssertEqual(options.model, "Hydrogen")
        XCTAssertEqual(options.reasoningEffort, .high)
        options.reasoningEffort = .max
        next.synchronize(&options, previous: current, catalog: menu)
        XCTAssertEqual(options.model, "Carbon")
        XCTAssertEqual(options.reasoningEffort, .low)
    }

    @MainActor
    func testSubmissionUsesTheCapturedSessionEffortsWithoutChangingTheCatalog() async throws {
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
        store.appServerModelOptions = [CodexAppServerModelOption(
            id: "Carbon", runtimeProvider: "agy", isDefault: true,
            supportedReasoningEfforts: ["low", "high"], defaultReasoningEffort: "low"
        )]
        var session = AgentSession(
            id: "cli", projectID: project.id, project: project.name, dir: project.path,
            title: "A", status: "completed", source: "agy", runtimeProvider: "agy",
            resumeID: "cli", createdAt: nil, updatedAt: nil, canAcceptDirectInput: true, sessionOrigin: "cli"
        )
        session.agyModel = try XCTUnwrap(AgySessionModel(.object([
            "model": .string("Carbon"), "reasoningEffort": .string("none"),
            "supportedReasoningEfforts": .array([.string("none"), .string("max")])
        ])))
        let context = TurnSubmissionContext(
            hostScope: store.appStore.activeHostScope, selectionLease: store.currentSelectionLease(),
            projectID: project.id, session: session
        )
        var options = CodexAppServerTurnOptions.default
        options.runtimeProvider = "agy"
        options.model = "Carbon"
        options.reasoningEffort = .max
        let explicit = CodexAppServerTurnPayload(prompt: "Test", options: options)
        let sent = await store.payloadResolvingRequiredModel(explicit, submissionContext: context)
        XCTAssertEqual(sent.options.reasoningEffort, .max)
        options.model = nil
        options.reasoningEffort = .high
        let fallback = await store.payloadResolvingRequiredModel(.init(prompt: "Test", options: options), submissionContext: context)
        XCTAssertEqual(fallback.options.reasoningEffort?.rawValue, "none")
        let draft = await store.payloadResolvingRequiredModel(explicit)
        XCTAssertEqual(draft.options.reasoningEffort, .low)
        XCTAssertEqual(store.appServerModelOptions.first?.supportedReasoningEfforts, ["low", "high"])
    }

    func testAgyQuestionsKeepRequiredValuesAndMultipleSelections() async throws {
        let request = CodexAppServerServerRequest(
            id: .string("form"), method: "mcpServer/elicitation/request",
            params: .object([
                "threadId": .string("source"), "turnId": .string("turn"), "mode": .string("form"),
                "serverName": .string("Antigravity"), "mimiAgyForm": .bool(true),
                "requestedSchema": .object([
                    "type": .string("object"), "required": .array([.string("count"), .string("tags")]),
                    "properties": .object([
                        "count": .object(["type": .string("integer"), "minimum": .int(1), "maximum": .int(3)]),
                        "tags": .object(["type": .string("array"), "minItems": .int(2), "items": .object([
                            "enum": .array([.string("Blue"), .string("Grey")]),
                            "enumNames": .array([.string("Ocean"), .string("Stone")])
                        ])]),
                        "note": .object(["type": .string("string")])
                    ])
                ])
            ]))
        var projector = CodexAppServerEventProjector()
        guard case .userInputRequest(let input, _) = projector.project(request) else {
            return XCTFail("Form should request user input")
        }
        let count = try XCTUnwrap(input.questions.first { $0.id == "count" })
        let tags = try XCTUnwrap(input.questions.first { $0.id == "tags" })
        XCTAssertTrue(tags.allowsMultipleSelection)
        XCTAssertFalse(tags.isOther)
        XCTAssertEqual(tags.options.compactMap(\.description), ["Ocean", "Stone"])
        var draft = PendingUserInputDraft()
        for value in ["4", "3.5", "abc"] {
            draft.setFreeformAnswer(value, for: count)
            XCTAssertFalse(draft.isValid(count))
        }
        draft.setFreeformAnswer("2", for: count)
        draft.toggleOption("Grey", for: tags)
        XCTAssertFalse(draft.canSubmit(input))
        draft.toggleOption("Blue", for: tags)
        XCTAssertTrue(draft.canSubmit(input))
        let (runtime, _) = fixture()
        let response = await runtime.userInputResponse(for: request, answers: draft.answerPayload(for: input))
        XCTAssertEqual(response["content"]?["tags"], .array([.string("Blue"), .string("Grey")]))
        XCTAssertEqual(response["content"]?["count"], .int(2))
        XCTAssertNil(response["content"]?["note"])
        let declined = await runtime.userInputResponse(for: request, answers: [:])
        XCTAssertEqual(declined["action"], .string("decline"))
    }

    func testAgyRequiredArrayPreservesAllowedEmptySelection() async throws {
        let (runtime, _) = fixture()
        for minimum in [nil, 0, 1] as [Int64?] {
            var schema: [String: CodexAppServerJSONValue] = [
                "type": .string("array"),
                "items": .object(["type": .string("string"), "enum": .array([.string("Blue")])])
            ]
            if let minimum { schema["minItems"] = .int(minimum) }
            let request = CodexAppServerServerRequest(
                id: .string("empty-form"), method: "mcpServer/elicitation/request",
                params: .object([
                    "threadId": .string("source"), "turnId": .string("turn"), "mode": .string("form"),
                    "serverName": .string("Antigravity"), "mimiAgyForm": .bool(true),
                    "requestedSchema": .object([
                        "type": .string("object"), "required": .array([.string("tags")]),
                        "properties": .object(["tags": .object(schema), "optional": .object(schema)])
                    ])
                ]))
            var projector = CodexAppServerEventProjector()
            guard case .userInputRequest(let input, _) = projector.project(request) else {
                return XCTFail("Expected an agy form")
            }
            let tags = try XCTUnwrap(input.questions.first { $0.id == "tags" })
            var draft = PendingUserInputDraft()
            let allowsEmpty = minimum != 1
            XCTAssertEqual(draft.hasAnswer(for: tags), allowsEmpty)
            XCTAssertEqual(draft.canSubmit(input), allowsEmpty)
            draft.toggleOption("Blue", for: tags)
            XCTAssertTrue(draft.canSubmit(input))
            draft.toggleOption("Blue", for: tags)
            XCTAssertEqual(draft.canSubmit(input), allowsEmpty)
            let payload = draft.answerPayload(for: input)
            XCTAssertNil(payload["optional"])
            XCTAssertEqual(payload["tags"], allowsEmpty ? [] : nil)
            let response = await runtime.userInputResponse(for: request, answers: payload)
            XCTAssertEqual(response["action"], .string(allowsEmpty ? "accept" : "decline"))
            XCTAssertEqual(response["content"]?["tags"], allowsEmpty ? .array([]) : nil)
            let skipped = await runtime.userInputResponse(for: request, answers: ["optional": []])
            XCTAssertEqual(skipped["action"], .string("decline"))
            let decline = await runtime.userInputResponse(for: request, answers: [:])
            XCTAssertEqual(decline["action"], .string("decline"))
        }
    }

    private func replay(_ transport: FakeCodexAppServerTransport, count: Int) {
        for index in 1...count {
            transport.enqueue(#"{"method":"account/rateLimits/updated","params":{},"_alleycat_seq":\#(index)}"#)
        }
    }

    private func initialize(_ transport: FakeCodexAppServerTransport) async throws {
        let request = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: request.id, result: #"{"userAgent":"fixture"}"#)
    }

    @MainActor
    func testEventClientKeepsAgyStartupFailureDistinctFromTransportLoss() async throws {
        try await verifyHandshakeError("AGY_ADAPTER_START_FAILED", key: "ui.workspace_agy_adapter_start_failed")
        try await verifyHandshakeError("AGY_ADAPTER_LIMIT_EXCEEDED", key: "ui.workspace_agy_connection_limit")
    }

    @MainActor
    func testAgyUnavailableWithoutBridgeStatusNamesTheAffectedAssistant() async throws {
        try await verifyHandshakeError("AGY_ADAPTER_UNAVAILABLE", key: "ui.workspace_agy_connection_failed")
    }

    @MainActor
    private func verifyHandshakeError(_ code: String, key: String) async throws {
        let (runtime, pool) = fixture()
        let socket = CodexAppServerSessionWebSocketClient(runtime: runtime)
        defer { socket.disconnect() }
        var statuses: [WebSocketStatus] = []
        socket.onStatus = { statuses.append($0) }
        socket.connect(sessionID: "agy-recovery")
        let transport = try await waitForFakeAppServerTransport(in: pool, index: 0)
        _ = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transport.enqueue(#"{"id":null,"error":{"code":-32081,"message":"adapter failed","data":{"code":"\#(code)"}}}"#)
        try await waitForStatus(.agyAdapterFailed(L10n.text(key)), in: { statuses })
        XCTAssertEqual(statuses.last, .agyAdapterFailed(L10n.text(key)))
    }

    func testReaderOmitsBothNamesAndIsLimitedToReads() throws {
        let url = try CodexAppServerSessionRuntime.gatewayURL(
            endpoint: endpoint, sessionID: "fallback-name", runtimeProvider: "agy", purpose: .agyRead
        )
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "runtime", value: "agy")])
        for method in ["thread/list", "thread/read", "thread/turns/list", "thread/items/list"] {
            XCTAssertTrue(AgyReplayReads.allows(method))
        }
        for method in ["thread/resume", "turn/start", "turn/steer", "turn/interrupt", "thread/start"] {
            XCTAssertFalse(AgyReplayReads.allows(method))
        }
    }

    func testBacklogDoesNotBlockListAndHistoryAndHostSwitchClosesReader() async throws {
        let (runtime, pool) = fixture()
        let list = Task {
            try await runtime.sessionsPage(projectID: project.id, cursor: nil, limit: 20, consistency: .authoritative)
        }
        let resident = try await waitForFakeAppServerTransport(in: pool, index: 0)
        _ = try await waitForFakeAppServerRequest(resident, method: "initialize")
        replay(resident, count: 1_900)
        let reader = try await waitForFakeAppServerTransport(in: pool, index: 1)
        try await initialize(reader)
        let query = try await waitForFakeAppServerRequest(reader, method: "thread/list")
        let row = appServerThreadJSON(id: "reader-thread", cwd: project.path, source: "cli", updatedAt: 1780490300)
        transportResponse(reader, id: query.id, result: appServerThreadListResult([row], nextCursor: nil))
        let page = try await list.value
        XCTAssertEqual(page.sessions.map(\.id), ["reader-thread"])

        let history = Task { try await runtime.messagesPage(sessionID: "reader-thread", before: nil, limit: 20) }
        let read = try await waitForFakeAppServerRequest(reader, method: "thread/read")
        transportResponse(reader, id: read.id, result: #"{"thread":\#(row)}"#)
        let turns = try await waitForFakeAppServerRequest(reader, method: "thread/turns/list")
        let result = """
        {"data":[{"id":"turn","status":"completed","startedAt":1780490300,"completedAt":1780490301,
        "itemsView":"full","items":[{"id":"answer","type":"agentMessage","text":"recovered"}]}],"nextCursor":null}
        """
        transportResponse(reader, id: turns.id, result: result)
        let body = try await history.value
        XCTAssertTrue(body.messages.contains { $0.content == "recovered" })
        XCTAssertNil(pool.transport(at: 2))
        await runtime.shutdownForHostSwitch()
        let closes = await reader.closeCallCount()
        XCTAssertGreaterThanOrEqual(closes, 1)
    }

    func testLiveFirstPageReconcilesOldReaderBeforeApplyingNewDeltas() async throws {
        let (runtime, pool) = fixture()
        let id = "reader-thread"
        let history = Task { try await runtime.messagesPage(sessionID: id, before: nil, limit: 20) }
        let resident = try await waitForFakeAppServerTransport(in: pool, index: 0)
        _ = try await waitForFakeAppServerRequest(resident, method: "initialize")
        replay(resident, count: 80)
        let reader = try await waitForFakeAppServerTransport(in: pool, index: 1)
        try await initialize(reader)
        let read = try await waitForFakeAppServerRequest(reader, method: "thread/read")
        let row = appServerThreadJSON(id: id, cwd: project.path, source: "cli", updatedAt: 1780490300, statusType: "active")
        transportResponse(reader, id: read.id, result: #"{"thread":\#(row)}"#)
        let turns = try await waitForFakeAppServerRequest(reader, method: "thread/turns/list")
        let result = """
        {"data":[{"id":"turn","status":"inProgress","startedAt":1780490300,
        "itemsView":"full","items":[{"id":"answer","type":"agentMessage","text":"ABC"}]}],"nextCursor":null}
        """
        transportResponse(reader, id: turns.id, result: result)
        func delta(_ text: String, _ seq: Int) {
            resident.enqueue("""
            {"method":"item/agentMessage/delta","params":{"threadId":"reader-thread","turnId":"turn",
            "itemId":"answer","delta":"\(text)"},"_alleycat_seq":\(seq)}
            """)
        }
        resident.enqueue(#"{"method":"turn/started","params":{"threadId":"reader-thread","turn":{"id":"turn"}},"_alleycat_seq":81}"#)
        delta("A", 82)
        delta("B", 83)
        delta("C", 84)
        try await initialize(resident)
        let ordered = try await waitForFakeAppServerRequest(resident, method: "thread/turns/list")
        transportResponse(resident, id: ordered.id, result: result)
        delta("D", 85)
        let page = try await history.value
        let message = try XCTUnwrap(page.messages.first { $0.content == "ABC" })
        let attachment = await runtime.attachEventsDeferringStateReplay(
            sessionID: id, historyReplayBoundary: try XCTUnwrap(page.replayBoundary)
        )
        await runtime.completeDeferredStateReplay(sessionID: id, token: attachment.token)
        // 再读一次作为有序栅栏，不依赖通知泵与测试任务的调度先后。
        let offset = await resident.sentMessages().count
        let sync = Task { try await runtime.latestTurnHistoryPage(sessionID: id) }
        let next = try await waitForFakeAppServerRequest(resident, method: "thread/turns/list", after: offset)
        transportResponse(resident, id: next.id, result: result)
        _ = try await sync.value
        await runtime.finishAttachedEventStreams(sessionID: id)
        var text = message.content
        for await event in attachment.events {
            if case .assistantDelta(let value, _) = event { text += value.text }
        }
        XCTAssertEqual(text, "ABCD")
        XCTAssertNil(pool.transport(at: 2))
        await runtime.shutdownForHostSwitch()
    }

    func testNoSpareSlotWaitsForOriginalHandshakeWithoutTryingAnotherSocket() async throws {
        let (runtime, pool) = fixture()
        let list = Task { try await runtime.controlledGlobalSessionsPage(cursor: nil, limit: 20) }
        let resident = try await waitForFakeAppServerTransport(in: pool, index: 0)
        _ = try await waitForFakeAppServerRequest(resident, method: "initialize")
        replay(resident, count: 80)
        let reader = try await waitForFakeAppServerTransport(in: pool, index: 1)
        let request = try await waitForFakeAppServerRequest(reader, method: "initialize")
        let encoded = try jsonFragment(for: request.id)
        reader.enqueue(#"{"id":\#(encoded),"error":{"code":-32081,"message":"busy","data":{"code":"AGY_ADAPTER_LIMIT_EXCEEDED"}}}"#)
        try await initialize(resident)
        let query = try await waitForFakeAppServerRequest(resident, method: "thread/list")
        transportResponse(resident, id: query.id, result: appServerThreadListResult([], nextCursor: nil))
        _ = try await list.value
        XCTAssertNil(pool.transport(at: 2))
        await runtime.shutdownForHostSwitch()
    }

    func testUnrelatedReaderErrorWithLimitDetailCannotMoveListToResident() async throws {
        let (runtime, pool) = fixture()
        let list = Task { try await runtime.controlledGlobalSessionsPage(cursor: nil, limit: 20) }
        let resident = try await waitForFakeAppServerTransport(in: pool, index: 0)
        _ = try await waitForFakeAppServerRequest(resident, method: "initialize")
        replay(resident, count: 80)
        let reader = try await waitForFakeAppServerTransport(in: pool, index: 1)
        let request = try await waitForFakeAppServerRequest(reader, method: "initialize")
        let encoded = try jsonFragment(for: request.id)
        reader.enqueue(#"{"id":\#(encoded),"error":{"code":-32602,"message":"busy","data":{"code":"AGY_ADAPTER_LIMIT_EXCEEDED"}}}"#)
        try await initialize(resident)
        let reply = Task {
            while !Task.isCancelled {
                for text in await resident.sentMessages() {
                    guard let request = try? decodeAppServerRequest(text), request.method == "thread/list" else { continue }
                    transportResponse(resident, id: request.id, result: appServerThreadListResult([], nextCursor: nil))
                    return
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { reply.cancel() }
        do {
            _ = try await list.value
            XCTFail("不同类型的错误不应切换连接")
        } catch CodexAppServerConnectionError.appServer(let rejection) {
            XCTAssertEqual(rejection.code, -32602)
        }
        let sent = await resident.sentMessages()
        XCTAssertFalse(sent.contains { (try? decodeAppServerRequest($0))?.method == "thread/list" })
        await runtime.shutdownForHostSwitch()
    }

    func testSamePageSearchRetryKeepsReaderBusyUntilItCompletes() async throws {
        let (runtime, pool) = fixture()
        addTeardownBlock { await runtime.shutdownForHostSwitch() }
        let search = Task { try await runtime.globalThreadListSearchPage(query: "latest", limit: 20) }
        defer { search.cancel() }
        let resident = try await waitForFakeAppServerTransport(in: pool, index: 0)
        _ = try await waitForFakeAppServerRequest(resident, method: "initialize")
        replay(resident, count: 80)
        let reader = try await waitForFakeAppServerTransport(in: pool, index: 1)
        try await initialize(reader)
        let first = try await waitForFakeAppServerRequest(reader, method: "thread/list")
        let offset = await reader.sentMessages().count
        transportResponse(reader, id: first.id, result: """
        {"data":[],"nextCursor":"retry","listMeta":{"schemaVersion":1,"complete":true,"pageDisposition":"same_page_retry"}}
        """)
        let retry = try await waitForFakeAppServerRequest(reader, method: "thread/list", after: offset)
        XCTAssertEqual(retry.params?.objectValue?["cursor"]?.stringValue, "retry")
        // 不等待真实的空闲计时。若仍挂着首个请求的释放任务，立即模拟它到期。
        let prematureRelease = await runtime.agyReads.releaseID
        XCTAssertTrue(prematureRelease == nil, "同页搜索重试仍在进行时，读连接不应进入空闲倒计时")
        if let prematureRelease { await runtime.closeAgyReader(ifIdle: prematureRelease) }
        let row = appServerThreadJSON(id: "latest", cwd: project.path, source: "cli", updatedAt: 1780490300)
        transportResponse(reader, id: retry.id, result: appServerThreadListResult([row], nextCursor: nil))
        let page = try await search.value
        XCTAssertEqual(page.sessions.map(\.id), ["latest"])
        XCTAssertEqual(page.unavailableRuntimeProviders, [])
        let released = await runtime.agyReads.releaseID
        XCTAssertNotNil(released)
        XCTAssertNil(pool.transport(at: 2))
    }

    func testSmallReplayStaysOnResidentConnection() async throws {
        let (runtime, pool) = fixture()
        let list = Task { try await runtime.controlledGlobalSessionsPage(cursor: nil, limit: 20) }
        let resident = try await waitForFakeAppServerTransport(in: pool, index: 0)
        _ = try await waitForFakeAppServerRequest(resident, method: "initialize")
        replay(resident, count: 3)
        try await initialize(resident)
        let query = try await waitForFakeAppServerRequest(resident, method: "thread/list")
        transportResponse(resident, id: query.id, result: appServerThreadListResult([], nextCursor: nil))
        _ = try await list.value
        XCTAssertNil(pool.transport(at: 1))
        await runtime.shutdownForHostSwitch()
    }

    func testResidentWaiterSurvivesAndGlobalCursorStaysOnIssuingReader() async throws {
        let (runtime, pool) = fixture()
        let live = Task { try await runtime.ensureConnection() }
        let resident = try await waitForFakeAppServerTransport(in: pool, index: 0)
        _ = try await waitForFakeAppServerRequest(resident, method: "initialize")
        replay(resident, count: 80)
        let first = Task { try await runtime.controlledGlobalSessionsPage(cursor: nil, limit: 20) }
        let reader = try await waitForFakeAppServerTransport(in: pool, index: 1)
        try await initialize(reader)
        let query = try await waitForFakeAppServerRequest(reader, method: "thread/list")
        transportResponse(reader, id: query.id, result: appServerThreadListResult([], nextCursor: "page2"))
        let page = try await first.value
        XCTAssertEqual(page.nextCursor, "page2")
        try await initialize(resident)
        let active = try await live.value
        let ready = await active.isReadyForRequests()
        XCTAssertTrue(ready)
        let offset = await reader.sentMessages().count
        let next = Task { try await runtime.controlledGlobalSessionsPage(cursor: "page2", limit: 20) }
        let continuation = try await waitForFakeAppServerRequest(reader, method: "thread/list", after: offset)
        XCTAssertEqual(continuation.params?.objectValue?["cursor"]?.stringValue, "page2")
        transportResponse(reader, id: continuation.id, result: appServerThreadListResult([], nextCursor: nil))
        _ = try await next.value
        let scheduledID = await runtime.agyReads.releaseID
        let lease = try XCTUnwrap(scheduledID)
        let refresh = Task { try await runtime.controlledGlobalSessionsPage(cursor: nil, limit: 20) }
        let refreshed = try await waitForFakeAppServerRequest(resident, method: "thread/list")
        transportResponse(resident, id: refreshed.id, result: appServerThreadListResult([], nextCursor: nil))
        _ = try await refresh.value
        let afterRefresh = await runtime.agyReads.releaseID
        XCTAssertEqual(afterRefresh, lease, "常驻连接上的刷新不应延长匿名连接占用")
        await runtime.closeAgyReader(ifIdle: lease)
        do {
            _ = try await runtime.controlledGlobalSessionsPage(cursor: "page2", limit: 20)
            XCTFail("Retired reader cursor must not be replayed on the resident connection")
        } catch is ControlledGlobalListCursorExpiredError {}
        let stillReady = await active.isReadyForRequests()
        XCTAssertTrue(stillReady)
        await runtime.shutdownForHostSwitch()
    }
}
