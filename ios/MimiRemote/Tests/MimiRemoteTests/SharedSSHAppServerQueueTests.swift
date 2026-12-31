import XCTest
@testable import MimiRemote

@MainActor
extension ConversationDataFlowTests {
    func testClaudeDirectTurnUsesRuntimePolicyWhenDraftHasNoProvider() async throws {
        let project = AgentProject(id: "claude", name: "Claude", path: "/tmp/claude")
        let pool = FakeCodexAppServerTransportPool()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787", token: "test", runtimeProvider: "claude",
            transportFactory: { pool.make() },
            configProvider: { makeDirectAppServerConfig(project: project, channels: [makeClaudeChannelMetadata()]) }
        )
        let transport = try await prepareEmptySharedThread(runtime: runtime, pool: pool, project: project)
        // #496 起 Claude 与 Codex 都把“完全访问”当作显式免审批，默认草稿已无法区分两边策略；
        // 这里用未指定 provider 的工作区草稿（approval never）验证 Claude 运行时仍套用自己的审批规则。
        var options = CodexAppServerTurnOptions.default
        options.approvalPolicy = .never
        options.sandboxMode = .workspaceWrite
        let send = Task {
            try await runtime.startTurnOutcome(sessionID: "thread-reconcile",
                                              payload: CodexAppServerTurnPayload(prompt: "Claude", options: options),
                                              clientMessageID: "claude-message")
        }
        let resume = try await waitForFakeAppServerRequest(transport, method: "thread/resume")
        transportResponse(transport, id: resume.id, result: sharedIdleThreadJSON(id: "thread-reconcile", cwd: project.path))
        let turn = try await waitForFakeAppServerRequest(transport, method: "turn/start")
        XCTAssertEqual(turn.params?["approvalPolicy"]?.stringValue, "on-request")
        XCTAssertEqual(turn.params?["sandboxPolicy"]?["type"]?.stringValue, "workspaceWrite")
        transportResponse(transport, id: turn.id, result: #"{"turn":{"id":"claude-turn","status":"inProgress","items":[]}}"#)
        _ = try await send.value
        await runtime.shutdownForHostSwitch()
    }

    func testSSHComposerUsesDesktopTurnStartWithPermissionsAfterSettingsACK() async throws {
        for mode in ComposerPermissionMode.allCases {
            let project = AgentProject(id: "desktop", name: "Desktop", path: "/tmp/desktop")
            let pool = FakeCodexAppServerTransportPool()
            let runtime = CodexAppServerSessionRuntime(
                endpoint: "http://127.0.0.1:8787", token: "test",
                transportFactory: { pool.make() }, configProvider: { makeSharedSSHConfig(project: project) }
            )
            let transport = try await prepareEmptySharedThread(runtime: runtime, pool: pool, project: project)
            let socket = CodexAppServerSessionWebSocketClient(runtime: runtime)
            let connected = expectation(description: "composer connected")
            socket.onStatus = { if $0 == .connected { connected.fulfill() } }
            socket.connect(sessionID: "thread-reconcile")
            let resume = try await waitForFakeAppServerRequest(transport, method: "thread/resume")
            transportResponse(transport, id: resume.id, result: sharedIdleThreadJSON(id: "thread-reconcile", cwd: project.path))
            await fulfillment(of: [connected], timeout: 2)
            XCTAssertEqual(socket.turnDeliveryMode, .direct)

            var options = CodexAppServerTurnOptions.default
            mode.apply(to: &options)
            // 现场旧草稿曾保存这个组合；最终请求必须和 Desktop 一样是 never。
            if mode == .fullAccess { options.approvalPolicy = .onRequest }
            let update = Task { try await runtime.updateThreadPermissions(threadID: "thread-reconcile", options: options) }
            let settings = try await waitForFakeAppServerRequest(transport, method: "thread/settings/update")
            XCTAssertNil(settings.params?["model"])
            XCTAssertNil(settings.params?["collaborationMode"])
            XCTAssertEqual(settings.params?["approvalPolicy"]?.stringValue, mode.approvalPolicy.rawValue)

            let accepted = expectation(description: "composer turn accepted")
            socket.onTurnSendOutcome = { _, outcome in
                XCTAssertEqual(outcome, .accepted(turnID: "desktop-turn"))
                accepted.fulfill()
            }
            XCTAssertTrue(socket.sendTurn(CodexAppServerTurnPayload(prompt: "next", options: options), clientMessageID: "desktop-message"))
            try await Task.sleep(nanoseconds: 30_000_000)
            let beforeACK = await appServerRequests(transport)
            XCTAssertFalse(beforeACK.contains { $0.method == "turn/start" || $0.method == "thread/queue/add" })
            // 故意不发送 settings/updated；Desktop 的发送路径只等 ACK。
            transportResponse(transport, id: settings.id, result: #"{}"#)
            try await update.value
            let turn = try await waitForFakeAppServerRequest(transport, method: "turn/start")
            XCTAssertEqual(turn.params?["approvalPolicy"]?.stringValue, mode.approvalPolicy.rawValue)
            XCTAssertEqual(turn.params?["approvalsReviewer"]?.stringValue, mode.approvalsReviewer)
            XCTAssertEqual(turn.params?["sandboxPolicy"]?["type"]?.stringValue, mode.sandboxMode.rawValue)
            XCTAssertEqual(turn.params?["clientUserMessageId"]?.stringValue, "desktop-message")
            transportResponse(transport, id: turn.id, result: #"{"turn":{"id":"desktop-turn","status":"inProgress","items":[]}}"#)
            await fulfillment(of: [accepted], timeout: 2)
            let requests = await appServerRequests(transport)
            XCTAssertFalse(requests.contains { $0.method == "thread/queue/add" })
            socket.disconnect()
            await runtime.shutdownForHostSwitch()
        }
    }

    func testDesktopPermissionChangesAreSerializedWithoutWaitingForNotifications() async throws {
        let project = AgentProject(id: "desktop", name: "Desktop", path: "/tmp/desktop")
        let pool = FakeCodexAppServerTransportPool()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787", token: "test",
            transportFactory: { pool.make() }, configProvider: { makeSharedSSHConfig(project: project) }
        )
        let transport = try await prepareEmptySharedThread(runtime: runtime, pool: pool, project: project)
        var firstOptions = CodexAppServerTurnOptions.default
        ComposerPermissionMode.fullAccess.apply(to: &firstOptions)
        let first = Task { try await runtime.updateThreadPermissions(threadID: "thread-reconcile", options: firstOptions) }
        let resume = try await waitForFakeAppServerRequest(transport, method: "thread/resume")
        transportResponse(transport, id: resume.id, result: sharedIdleThreadJSON(id: "thread-reconcile", cwd: project.path))
        let firstRequest = try await waitForFakeAppServerRequest(transport, method: "thread/settings/update")
        let nextIndex = await transport.sentMessages().count
        var nextOptions = CodexAppServerTurnOptions.default
        ComposerPermissionMode.requestApproval.apply(to: &nextOptions)
        let next = Task { try await runtime.updateThreadPermissions(threadID: "thread-reconcile", options: nextOptions) }
        try await Task.sleep(nanoseconds: 30_000_000)
        let beforeACK = await appServerRequests(transport)
        XCTAssertEqual(beforeACK.filter { $0.method == "thread/settings/update" }.count, 1)
        transportResponse(transport, id: firstRequest.id, result: #"{}"#)
        try await first.value
        let nextRequest = try await waitForFakeAppServerRequest(transport, method: "thread/settings/update", after: nextIndex)
        XCTAssertEqual(nextRequest.params?["approvalPolicy"]?.stringValue, "on-request")
        transportResponse(transport, id: nextRequest.id, result: #"{}"#)
        try await next.value
        await runtime.shutdownForHostSwitch()
    }

    func testComposerQueueTrayHidesDispatchingTurnButKeepsRecoverableEntries() {
        let sessionID = "composer-queue-tray"
        let conversationStore = ConversationStore()
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: conversationStore,
            logStore: LogStore()
        )
        store.selectedSessionID = sessionID
        store.queuedRunningTurnsBySessionID[sessionID] = [
            QueuedTurnEntry(
                sessionID: sessionID,
                payload: CodexAppServerTurnPayload(prompt: "waiting"),
                clientMessageID: "waiting",
                intent: .standard
            ),
            QueuedTurnEntry(
                sessionID: sessionID,
                payload: CodexAppServerTurnPayload(prompt: "dispatching"),
                clientMessageID: "dispatching",
                intent: .standard,
                dispatchState: .dispatching
            ),
            QueuedTurnEntry(
                sessionID: sessionID,
                payload: CodexAppServerTurnPayload(prompt: "needs confirmation"),
                clientMessageID: "needs-confirmation",
                intent: .standard,
                dispatchState: .needsConfirmation
            ),
        ]

        XCTAssertEqual(
            store.selectedComposerTrayQueuedTurns.map(\.clientMessageID),
            ["waiting", "dispatching", "needs-confirmation"],
            "尚未进入对话气泡的派发项仍需保持可见"
        )
        conversationStore.applyAssistantDelta(
            AgentDelta(text: "runtime replay", role: .assistant, kind: .message),
            metadata: AgentEventMetadata(
                seq: 1,
                sessionID: sessionID,
                turnID: "runtime-turn",
                itemID: "runtime-item",
                messageID: "runtime-message",
                clientMessageID: "dispatching",
                revision: 1,
                createdAt: nil
            ),
            fallbackSessionID: sessionID
        )
        XCTAssertEqual(
            store.selectedComposerTrayQueuedTurns.map(\.clientMessageID),
            ["waiting", "dispatching", "needs-confirmation"],
            "非用户消息即使复用 clientMessageID，也不能提前隐藏派发项"
        )

        conversationStore.appendLocalUser(
            "dispatching",
            sessionID: sessionID,
            clientMessageID: "dispatching"
        )

        XCTAssertEqual(
            store.selectedQueuedTurns.map(\.clientMessageID),
            ["waiting", "dispatching", "needs-confirmation"],
            "完整队列必须继续保留正在派发的消息，供管理和重连对账使用"
        )
        XCTAssertEqual(
            store.selectedComposerTrayQueuedTurns.map(\.clientMessageID),
            ["waiting", "needs-confirmation"]
        )
    }

    func testMimiTaskCreateThreadRegistersToolsAndQueuesInitialPromptOnce() async throws {
        let project = AgentProject(id: "shared-tools", name: "Shared Tools", path: "/tmp/shared-tools")
        let transport = FakeCodexAppServerTransport()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "outer-token",
            transportFactory: { transport },
            configProvider: { makeSharedSSHConfig(project: project) }
        )
        let pageTask = Task {
            try await runtime.sessionsPage(projectID: project.id, cursor: nil, limit: 20)
        }
        try await initializeFakeTransport(transport)
        let list = try await waitForFakeAppServerRequest(transport, method: "thread/list")
        let caller = sharedIdleThreadJSON(id: "caller-tools", cwd: project.path)
        let callerObject = try XCTUnwrap(
            AgentAPIClient.decoder.decode(CodexAppServerJSONValue.self, from: Data(caller.utf8))["thread"]
        )
        let listResult = CodexAppServerJSONValue.object([
            "data": .array([callerObject]),
            "nextCursor": .null,
        ])
        transportResponse(
            transport,
            id: list.id,
            result: String(decoding: try JSONEncoder().encode(listResult), as: UTF8.self)
        )
        _ = try await pageTask.value

        transport.enqueue(#"{"id":"tool-create","method":"item/tool/call","params":{"namespace":"mimi_tasks","tool":"create_thread","callId":"call-create","threadId":"caller-tools","turnId":"turn-caller","arguments":{"prompt":"实现任务"}}}"#)
        let start = try await waitForFakeAppServerRequest(transport, method: "thread/start")
        XCTAssertNotNil(start.params?.objectValue?["dynamicTools"])
        transportResponse(transport, id: start.id, result: sharedIdleThreadJSON(id: "child-tools", cwd: project.path))
        // 当前共享队列必须先确认设置更新；确认前不能派发初始消息。
        try await respondToSharedSettingsUpdate(transport)
        let add = try await waitForFakeAppServerRequest(transport, method: "thread/queue/add")
        XCTAssertEqual(add.params?.objectValue?["clientUserMessageId"]?.stringValue, "mimi-task-call-create")
        transportResponse(
            transport,
            id: add.id,
            result: #"{"queuedSubmission":{"id":"submission-tools","clientUserMessageId":"mimi-task-call-create"}}"#
        )

        let response = try await waitForFakeAppServerResponse(transport, id: .string("tool-create"))
        XCTAssertEqual(response.result?.objectValue?["success"]?.boolValue, true)
        let requests = await appServerRequests(transport)
        XCTAssertEqual(requests.filter { $0.method == "thread/queue/add" }.count, 1)

        let pendingTask = Task {
            try await runtime.mimiTaskQueuedDeliveryTerminal(
                sessionID: "child-tools",
                clientMessageID: "mimi-task-call-create"
            )
        }
        let pendingQueue = try await waitForFakeAppServerRequest(transport, method: "thread/queue/list")
        transportResponse(
            transport,
            id: pendingQueue.id,
            result: #"{"data":[{"id":"submission-tools","clientUserMessageId":"mimi-task-call-create"}],"nextCursor":null}"#
        )
        let pending = try await pendingTask.value
        XCTAssertFalse(pending)

        let terminalCursor = await transport.sentMessages().count
        let terminalTask = Task {
            try await runtime.mimiTaskQueuedDeliveryTerminal(
                sessionID: "child-tools",
                clientMessageID: "mimi-task-call-create"
            )
        }
        let queueList = try await waitForFakeAppServerRequest(
            transport,
            method: "thread/queue/list",
            after: terminalCursor
        )
        transportResponse(transport, id: queueList.id, result: #"{"data":[],"nextCursor":null}"#)
        let itemsList = try await waitForFakeAppServerRequest(transport, method: "thread/items/list")
        transportResponse(
            transport,
            id: itemsList.id,
            result: #"{"data":[{"turnId":"child-turn","item":{"type":"userMessage","clientId":"mimi-task-call-create"}}],"nextCursor":null}"#
        )
        let turnsList = try await waitForFakeAppServerRequest(transport, method: "thread/turns/list")
        transportResponse(
            transport,
            id: turnsList.id,
            result: #"{"data":[{"id":"child-turn","status":"completed","items":[]}],"nextCursor":null}"#
        )
        let terminal = try await terminalTask.value
        XCTAssertTrue(terminal)
    }

    func testSharedSSHOpeningIdleThreadResumesToValidateWriter() async throws {
        try await assertOpeningIdleThreadValidatesWriter(transportName: "ssh")
    }

    func testDesktopQueueSendsTextOnceWhileAnotherProcessOwnsWriter() async throws {
        try await assertOpeningIdleThreadValidatesWriter(transportName: "local", exerciseDesktopQueue: true)
    }

    func testIdleWriterYieldsOnceAndConfirmsDesktopBeforeSwitchingToQueue() async throws {
        try await exerciseIdleRelease(.desktop)
    }

    func testIdleWriterRapidSendWaitsForUnsubscribeThenResumesOnce() async throws {
        try await exerciseIdleRelease(.send)
    }

    func testIdleWriterRetriesFailedReleaseAndResumesBeforeCompaction() async throws {
        try await exerciseIdleRelease(.compact)
    }

    func testIdleWriterRebindsWhenSharedBackendBecomesActive() async throws {
        try await exerciseIdleRelease(.rebound)
        try await exerciseIdleRelease(.lostResponse)
    }

    func testIdleWriterRecoversWhenListUpdatesBeforeObservation() async throws {
        try await exerciseIdleRelease(.listRunning)
        try await exerciseIdleRelease(.listWaiting)
        try await exerciseIdleRelease(.retryResume)
        try await exerciseIdleRelease(.leaveWhileReading)
    }

    private enum AfterIdleRelease {
        case desktop, send, compact, rebound, lostResponse
        case listRunning, listWaiting, retryResume, leaveWhileReading
    }

    private func exerciseIdleRelease(_ action: AfterIdleRelease) async throws {
        let rapidSend = action == .send
        let project = AgentProject(id: "p", name: "P", path: "/tmp/handoff")
        let pool = FakeCodexAppServerTransportPool()
        let id = "thread-reconcile"
        let idle = sharedIdleThreadJSON(id: id, cwd: project.path)
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787", token: "test", transportFactory: { pool.make() },
            configProvider: { makeSharedSSHConfig(project: project, transportName: "local", idleRelease: !rapidSend) }
        )
        let transport = try await prepareEmptySharedThread(runtime: runtime, pool: pool, project: project)
        let start = try await waitForFakeAppServerRequest(transport, method: "thread/start")
        XCTAssertEqual(start.params?["mimiReleaseWriterWhenIdle"]?.boolValue, rapidSend ? nil : true)
        let originalStream = action == .listWaiting ? await runtime.attachEvents(sessionID: id) : nil
        var observer: Task<Void, Never>?
        defer { observer?.cancel() }
        let connected = Task { try await runtime.connectForEvents(sessionID: id) }
        let resume = try await waitForFakeAppServerRequest(transport, method: "thread/resume")
        XCTAssertEqual(resume.params?["mimiReleaseWriterWhenIdle"]?.boolValue, rapidSend ? nil : true)
        transportResponse(transport, id: resume.id, result: idle)
        try await connected.value

        func refreshList(_ response: String, expecting status: String) async throws {
            let index = await transport.sentMessages().count
            let pageTask = Task {
                try await runtime.sessionsPage(workspace: AgentWorkspace(project: project), cursor: nil, limit: 20)
            }
            let list = try await waitForFakeAppServerRequest(transport, method: "thread/list", after: index)
            let thread = try XCTUnwrap(
                AgentAPIClient.decoder.decode(CodexAppServerJSONValue.self, from: Data(response.utf8))["thread"]
            )
            let result = CodexAppServerJSONValue.object(["data": .array([thread]), "nextCursor": .null])
            transportResponse(transport, id: list.id, result: String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
            let page = try await pageTask.value
            XCTAssertEqual(page.sessions.first?.id, id)
            XCTAssertEqual(page.sessions.first?.status, status)
            let cached = await runtime.contextsBySessionID[id]?.session.status
            XCTAssertEqual(cached, status)
        }

        func step(
            read result: String,
            queue: String? = nil,
            hasPersistedHistory: Bool = false
        ) async throws -> Task<IdleWriterStep, Error> {
            let index = await transport.sentMessages().count
            let task = Task {
                try await runtime.idleWriterStep(sessionID: id, hasPersistedHistory: hasPersistedHistory)
            }
            let read = try await waitForFakeAppServerRequest(transport, method: "thread/read", after: index)
            transportResponse(transport, id: read.id, result: result)
            if let queue {
                let list = try await waitForFakeAppServerRequest(transport, method: "thread/queue/list", after: index)
                transportResponse(transport, id: list.id, result: queue)
            }
            return task
        }

        let blank = idle.replacingOccurrences(of: #""preview":"idle""#, with: #""preview":"""#)
        let empty = try await step(read: blank).value
        XCTAssertEqual(empty, .observing)
        let blocked = try await step(read: idle, queue: #"{"data":[{"id":"pending"}]}"#).value
        XCTAssertEqual(blocked, .busy)
        let before = await appServerRequests(transport)
        XCTAssertFalse(before.contains { $0.method == "thread/unsubscribe" })
        if action == .compact {
            let failed = try await step(read: idle, queue: #"{"data":[]}"#)
            let first = try await waitForFakeAppServerRequest(transport, method: "thread/unsubscribe")
            transportErrorResponse(transport, id: first.id, code: -32000, message: "busy")
            if case .success = await failed.result { XCTFail("failed release was accepted") }
            let blocked = try await step(read: idle, queue: #"{"data":[],"nextCursor":"next"}"#).value
            XCTAssertEqual(blocked, .busy)
        }
        let after = await transport.sentMessages().count
        // rebound 分支顺带覆盖纯图片首轮（preview 为空但已有确认历史）也能退订释放写锁。
        let release = try await step(
            read: action == .rebound ? blank : idle,
            queue: #"{"data":[],"nextCursor":null}"#,
            hasPersistedHistory: action == .rebound
        )
        let leave = try await waitForFakeAppServerRequest(transport, method: "thread/unsubscribe", after: after)
        XCTAssertEqual(leave.params?["threadId"]?.stringValue, id)
        let sent = await transport.sentMessages().count
        if action == .compact {
            transportResponse(transport, id: leave.id, result: #"{"status":"unsubscribed"}"#)
            _ = try await release.value
            let compact = Task { try await runtime.compactThread(threadID: id) }
            let rebind = try await waitForFakeAppServerRequest(transport, method: "thread/resume", after: sent)
            transportResponse(transport, id: rebind.id, result: idle)
            let operation = try await waitForFakeAppServerRequest(transport, method: "thread/compact/start")
            let busy = try await runtime.idleWriterStep(sessionID: id)
            XCTAssertEqual(busy, .busy)
            transportResponse(transport, id: operation.id, result: #"{}"#)
            try await compact.value
        } else if rapidSend {
            let send = Task {
                try await runtime.createSession(CreateSessionRequest(
                    projectID: project.id, prompt: "continue", resumeID: id, clientMessageID: "next"
                ))
            }
            try await Task.sleep(for: .milliseconds(40))
            let messages = await transport.sentMessages()
            XCTAssertEqual(messages.count, sent)
            transportResponse(transport, id: leave.id, result: #"{"status":"unsubscribed"}"#)
            _ = try await release.value
            let rebind = try await waitForFakeAppServerRequest(transport, method: "thread/resume", after: sent)
            transportResponse(transport, id: rebind.id, result: idle)
            let turn = try await waitForFakeAppServerRequest(transport, method: "turn/start")
            transportResponse(transport, id: turn.id, result: #"{"turn":{"id":"next","status":"inProgress","items":[]}}"#)
            _ = try await send.value
            let busy = try await runtime.idleWriterStep(sessionID: id)
            XCTAssertEqual(busy, .busy)
        } else if action == .lostResponse {
            transportResponse(transport, id: leave.id, result: #"{}"#)
            if case .success = await release.result { XCTFail("missing release confirmation") }
            let active = idle.replacingOccurrences(of: #""type":"idle""#, with: #""type":"active""#)
            let check = try await step(read: active)
            let rebind = try await waitForFakeAppServerRequest(transport, method: "thread/resume", after: sent)
            transportResponse(transport, id: rebind.id, result: active)
            let outcome = try await check.value
            XCTAssertEqual(outcome, .rebound)
        } else if action != .desktop {
            transportResponse(transport, id: leave.id, result: #"{"status":"unsubscribed"}"#)
            let released = try await release.value
            XCTAssertEqual(released, .observing)
            // 同共享后台另一客户端（如终端 / Desktop SSH）完成一轮后回到 idle，时间推进须触发历史对齐。
            let newerIdle = idle.replacingOccurrences(of: #""updatedAt":2"#, with: #""updatedAt":4102444800"#)
            if action == .listRunning {
                try await refreshList(newerIdle, expecting: "history")
            }
            let advanced = try await step(read: newerIdle).value
            XCTAssertEqual(advanced, .historyAdvanced)
            if action == .listRunning {
                let unchanged = try await step(read: newerIdle).value
                XCTAssertEqual(unchanged, .observing)
            }
            // 随后另一客户端再次激活同一会话，Mimi 必须立刻恢复订阅（thread/resume）避免失聪。
            let status = action == .listWaiting ? "waiting_for_approval" : "running"
            let activeType = action == .listWaiting
                ? #""type":"active","activeFlags":["waitingOnApproval"]"# : #""type":"active""#
            let active = newerIdle.replacingOccurrences(of: #""type":"idle""#, with: activeType)
            if action != .rebound {
                try await refreshList(active, expecting: status)
            }
            if action == .leaveWhileReading {
                let index = await transport.sentMessages().count
                let check = Task { try await runtime.idleWriterStep(sessionID: id) }
                let read = try await waitForFakeAppServerRequest(transport, method: "thread/read", after: index)
                _ = try await runtime.unsubscribeThread(threadID: id)
                transportResponse(transport, id: read.id, result: active)
                let stale = try await check.value
                XCTAssertEqual(stale, .busy)
                let requests = await appServerRequests(transport)
                XCTAssertEqual(requests.filter { $0.method == "thread/resume" }.count, 1)
                await runtime.shutdownForHostSwitch()
                return
            }
            if action == .retryResume {
                let first = try await step(read: active)
                let attempted = try await waitForFakeAppServerRequest(transport, method: "thread/resume", after: sent)
                transportErrorResponse(transport, id: attempted.id, code: -32000, message: "temporarily busy")
                if case .success = await first.result { XCTFail("failed resume was accepted") }
            }
            let beforeResume = await transport.sentMessages().count
            let checkActive = try await step(read: active)
            let rebind = try await waitForFakeAppServerRequest(transport, method: "thread/resume", after: beforeResume)
            if action != .rebound {
                let inFlight = try await runtime.idleWriterStep(sessionID: id)
                XCTAssertEqual(inFlight, .busy)
            }
            transportResponse(transport, id: rebind.id, result: active)
            let rebound = try await checkActive.value
            XCTAssertEqual(rebound, .rebound)
            if action != .rebound {
                try await refreshList(active, expecting: status)
                let attached = try await runtime.idleWriterStep(sessionID: id)
                XCTAssertEqual(attached, .busy)
            }
            if let originalStream {
                // 本地事件泵不能随上游退订一起丢失。恢复后原观察者应直接收到正文和待处理审批。
                let message = expectation(description: "收到恢复后的正文")
                let approval = expectation(description: "收到恢复后的审批")
                observer = Task {
                    for await event in originalStream {
                        if case .assistantDelta(let delta, let metadata) = event,
                           metadata.sessionID == id, delta.text == "continued" { message.fulfill() }
                        if case .approvalRequest(let request, let metadata) = event,
                           metadata.sessionID == id, request.id == "approval" { approval.fulfill() }
                    }
                }
                transport.enqueue(#"{"method":"item/agentMessage/delta","params":{"threadId":"\#(id)","turnId":"next","itemId":"answer","delta":"continued"}}"#)
                transport.enqueue(#"{"id":71,"method":"item/commandExecution/requestApproval","params":{"threadId":"\#(id)","turnId":"next","itemId":"approval","command":"pwd"}}"#)
                await fulfillment(of: [message, approval], timeout: 3)
            }
        } else {
            transportResponse(transport, id: leave.id, result: #"{"status":"unsubscribed"}"#)
            let released = try await release.value
            XCTAssertEqual(released, .observing)
            let unloaded = idle.replacingOccurrences(of: #""type":"idle""#, with: #""type":"notLoaded""#)
            let observing = try await step(read: unloaded).value
            XCTAssertEqual(observing, .observing)
            let held = unloaded.replacingOccurrences(of: #""turns":[]"#, with: #""turns":[],"writerHeldElsewhere":true"#)
            let check = try await step(read: held)
            let rebind = try await waitForFakeAppServerRequest(transport, method: "thread/resume", after: sent)
            transportErrorResponse(transport, id: rebind.id, code: -32600, message: "thread already has an active writer")
            let outcome = try await check.value
            XCTAssertEqual(outcome, .desktop)
        }
        let requests = await appServerRequests(transport)
        XCTAssertEqual(requests.filter { $0.method == "thread/unsubscribe" }.count, action == .compact ? 2 : 1)
        XCTAssertEqual(requests.filter { $0.method == "thread/resume" }.count, action == .retryResume ? 3 : 2)
        XCTAssertEqual(requests.filter { $0.method == "turn/start" }.count, rapidSend ? 1 : 0)
        XCTAssertFalse(requests.contains { $0.method == "thread/queue/add" })
        await runtime.shutdownForHostSwitch()
    }

    func testSharedLocalOpeningIdleThreadResumesToValidateWriter() async throws {
        try await assertOpeningIdleThreadValidatesWriter(transportName: "local")
    }

    private func assertOpeningIdleThreadValidatesWriter(
        transportName: String, exerciseDesktopQueue: Bool = false
    ) async throws {
        let project = AgentProject(id: "shared-open", name: "Shared Open", path: "/tmp/shared-open")
        let transport = FakeCodexAppServerTransport()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "outer-token",
            transportFactory: { transport },
            configProvider: { makeSharedSSHConfig(project: project, transportName: transportName) }
        )
        let socket = CodexAppServerSessionWebSocketClient(runtime: runtime)
        defer { socket.disconnect() }
        var statuses: [WebSocketStatus] = []
        socket.onStatus = { statuses.append($0) }

        socket.connect(sessionID: "thread-shared-open")
        let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initialize.id, result: #"{"userAgent":"fake-codex","platformFamily":"macos"}"#)
        let read = try await waitForFakeAppServerRequest(transport, method: "thread/read", after: 1)
        transportResponse(
            transport,
            id: read.id,
            result: sharedIdleThreadJSON(id: "thread-shared-open", cwd: project.path)
        )

        let resume = try await waitForFakeAppServerRequest(transport, method: "thread/resume", after: 2)
        XCTAssertEqual(resume.params?.objectValue?["threadId"]?.stringValue, "thread-shared-open")
        transportErrorResponse(
            transport,
            id: resume.id,
            code: -32600,
            message: "thread thread-shared-open already has an active writer"
        )

        for _ in 0..<100 where !statuses.contains(where: {
            if case .failed(let message) = $0 {
                return SessionStore.isCodexActiveWriterConflict(message)
            }
            return false
        }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(statuses.count, 2)
        XCTAssertEqual(statuses.first, .connecting)
        guard case .failed(let failureMessage) = statuses.last else {
            XCTFail("\(transportName) writer 检查失败必须以 failed 结束，当前为 \(statuses)")
            return
        }
        XCTAssertTrue(SessionStore.isCodexActiveWriterConflict(failureMessage))
        XCTAssertFalse(statuses.contains(.connected), "writer 冲突确认前不能把 Composer 误判为可发送")
        guard exerciseDesktopQueue else { return }
        let threadID = "thread-shared-open"
        let baseline = await transport.sentMessages().count
        let probe = Task { try await runtime.probeDesktopQueue(sessionID: threadID) }
        let list = try await waitForFakeAppServerRequest(transport, method: "thread/queue/list")
        transportResponse(transport, id: list.id, result: #"{"data":[]}"#)
        try await probe.value

        // 明确 -32600 业务拒绝（例如会话已归档）应返回 .rejected 且不拆断当前连接。
        let archivedAttempt = Task { await runtime.enqueueDesktopText(sessionID: threadID, text: "archived", id: "m0") }
        let archivedAdd = try await waitForFakeAppServerRequest(transport, method: "thread/queue/add", after: baseline)
        transportErrorResponse(transport, id: archivedAdd.id, code: -32600, message: "session is archived")
        let archivedOutcome = await archivedAttempt.value
        XCTAssertEqual(archivedOutcome, .rejected)

        // 若网关提示当前连接尚未授权该会话（-32080），自动补发一次 thread/read 后重试一次入队。
        let beforeReauth = await transport.sentMessages().count
        let reauthAttempt = Task { await runtime.enqueueDesktopText(sessionID: threadID, text: "reauth", id: "m1") }
        let staleAdd = try await waitForFakeAppServerRequest(transport, method: "thread/queue/add", after: beforeReauth)
        transportErrorResponse(transport, id: staleAdd.id, code: -32080, message: "线程未由当前 gateway 连接授权")
        let refresh = try await waitForFakeAppServerRequest(transport, method: "thread/read", after: beforeReauth)
        XCTAssertEqual(refresh.params?["includeTurns"]?.boolValue, false)
        let afterRefresh = await transport.sentMessages().count
        transportResponse(transport, id: refresh.id, result: sharedIdleThreadJSON(id: threadID, cwd: project.path))
        let retryAdd = try await waitForFakeAppServerRequest(transport, method: "thread/queue/add", after: afterRefresh)
        transportResponse(transport, id: retryAdd.id, result: #"{"queuedSubmission":{"id":"q1","clientUserMessageId":"m1"}}"#)
        let reauthOutcome = await reauthAttempt.value
        XCTAssertEqual(reauthOutcome, .queued)

        // 授权已刷新且连接未重连时，后续直接发 thread/queue/add，省去多余的串行 thread/read。
        let beforeSecondWrite = await transport.sentMessages().count
        let write = Task { await runtime.enqueueDesktopText(sessionID: threadID, text: "hello", id: "mobile") }
        let add = try await waitForFakeAppServerRequest(transport, method: "thread/queue/add", after: beforeSecondWrite)
        let params = try XCTUnwrap(add.params?.objectValue)
        XCTAssertEqual(Set(params.keys), ["threadId", "input", "clientUserMessageId"])
        XCTAssertEqual(params["threadId"]?.stringValue, threadID)
        XCTAssertEqual(params["clientUserMessageId"]?.stringValue, "mobile")
        XCTAssertEqual(params["input"]?.arrayValue?.first?["text"]?.stringValue, "hello")
        let duplicate = await runtime.enqueueDesktopText(sessionID: threadID, text: "hello", id: "mobile")
        XCTAssertEqual(duplicate, .rejected)
        // 不匹配的回执不能当作失败，更不能再次提交。
        transportResponse(transport, id: add.id, result: #"{"queuedSubmission":{"id":"q","clientUserMessageId":"other"}}"#)
        let result = await write.value
        XCTAssertEqual(result, .unconfirmed)
        let offset = await transport.sentMessages().count
        let check = Task { try await runtime.desktopDelivery(sessionID: threadID, id: "mobile") }
        let checkList = try await waitForFakeAppServerRequest(transport, method: "thread/queue/list", after: offset)
        transportResponse(transport, id: checkList.id, result: #"{"data":[]}"#)
        let items = try await waitForFakeAppServerRequest(transport, method: "thread/items/list", after: offset)
        transportResponse(transport, id: items.id, result: #"{"data":[{"turnId":"t","item":{"type":"userMessage","clientId":"mobile"}}]}"#)
        let status = try await check.value
        XCTAssertEqual(status, .started)
        let methods = await transport.sentMessages().dropFirst(baseline).compactMap { try? decodeAppServerRequest($0).method }
        XCTAssertEqual(
            methods,
            ["thread/queue/list", "thread/queue/add", "thread/queue/add", "thread/read", "thread/queue/add", "thread/queue/add", "thread/queue/list", "thread/items/list"]
        )
        final class ObservedSessionBox: @unchecked Sendable {
            private let lock = NSLock()
            private var latest: AgentSession?
            func record(_ session: AgentSession) { lock.withLock { latest = session } }
            var value: AgentSession? { lock.withLock { latest } }
        }
        let observedSessions = ObservedSessionBox()
        await runtime.setSessionIndexObserver { observedSessions.record($0) }
        let settingsTask = Task { try await runtime.desktopQueueSettings(sessionID: threadID) }
        let settingsRead = try await waitForFakeAppServerRequest(transport, method: "thread/read", after: offset)
        let saved = sharedIdleThreadJSON(id: threadID, cwd: project.path)
            .replacingOccurrences(of: #""turns":[]"#, with: #""turns":[],"writerHeldElsewhere":false,"model":"desktop","reasoningEffort":"high","mimiLastDesktopSettings":{"access":"readOnly"}"#)
        transportResponse(transport, id: settingsRead.id, result: saved)
        let settings = try await settingsTask.value
        XCTAssertEqual(settings, DesktopQueueSettings(model: "desktop", access: .readOnly, reasoningEffort: .high))
        XCTAssertEqual(observedSessions.value?.writerHeldElsewhere, false)

        let startProbe = await transport.sentMessages().count
        let oldServer = Task { try await runtime.probeDesktopQueue(sessionID: threadID) }
        let unsupported = try await waitForFakeAppServerRequest(transport, method: "thread/queue/list", after: startProbe)
        transportErrorResponse(transport, id: unsupported.id, code: -32601, message: "method not found")
        do {
            try await oldServer.value
            XCTFail("unsupported queue was accepted")
        } catch CodexAppServerSessionRuntimeError.serverQueueUnavailable(let method) {
            XCTAssertEqual(method, "thread/queue/list")
        }

        let stale = Task { await runtime.enqueueDesktopText(sessionID: threadID, text: "retry", id: "m2") }
        let last = try await waitForFakeAppServerRequest(transport, method: "thread/queue/add", after: startProbe)
        transportErrorResponse(transport, id: last.id, code: -32600, message: "Not initialized")
        let rejected = await stale.value
        let ready = await runtime.hasReadyConnectionForTesting()
        XCTAssertEqual(rejected, .rejected)
        XCTAssertFalse(ready)
        let writes = await appServerRequests(transport).filter { $0.method == "thread/queue/add" }
        XCTAssertEqual(writes.count, 5)
    }

    func testSharedSSHResumeActiveThreadQueuesFirstPromptWithoutTurnStart() async throws {
        let project = AgentProject(id: "shared-active", name: "Shared Active", path: "/tmp/shared-active")
        let transport = FakeCodexAppServerTransport()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "outer-token",
            transportFactory: { transport },
            configProvider: { makeSharedSSHConfig(project: project) }
        )
        let createTask = Task {
            try await runtime.createSession(CreateSessionRequest(
                projectID: project.id,
                prompt: "排进共享队列",
                resumeID: "thread-active",
                clientMessageID: "client-first"
            ))
        }

        let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initialize.id, result: #"{"userAgent":"fake-codex","platformFamily":"macos"}"#)
        let resume = try await waitForFakeAppServerRequest(transport, method: "thread/resume")
        XCTAssertEqual(
            Set(try XCTUnwrap(resume.params?.objectValue).keys),
            ["threadId", "cwd", "excludeTurns", "initialTurnsPage", "mimiPreserveThreadPermissions"]
        )
        XCTAssertEqual(resume.params?.objectValue?["cwd"]?.stringValue, project.path)
        XCTAssertEqual(resume.params?.objectValue?["mimiPreserveThreadPermissions"]?.boolValue, true)
        transportResponse(
            transport,
            id: resume.id,
            result: #"{"thread":{"id":"thread-active","sessionId":"thread-active","preview":"active","ephemeral":false,"modelProvider":"openai","createdAt":1,"updatedAt":2,"status":{"type":"active"},"cwd":"/tmp/shared-active","source":"appServer","threadSource":"user","turns":[{"id":"external-turn","status":"inProgress","items":[]}]}}"#
        )

        let created = try await createTask.value
        XCTAssertEqual(created.session.activeTurnID, "external-turn")
        XCTAssertEqual(created.requiresQueuedInitialInput, true)
        let createRequests = await appServerRequests(transport)
        XCTAssertFalse(createRequests.contains { $0.method == "turn/start" })

        var queueOptions = CodexAppServerTurnOptions.default
        ComposerPermissionMode.requestApproval.apply(to: &queueOptions)
        queueOptions.model = "gpt-5.6-luna"
        queueOptions.reasoningEffort = .high
        queueOptions.collaborationMode = .plan
        let submitTask = Task {
            try await runtime.submitTurnOutcome(
                sessionID: "thread-active",
                payload: CodexAppServerTurnPayload(prompt: "排进共享队列", options: queueOptions),
                clientMessageID: "client-first"
            )
        }
        let settings = try await waitForFakeAppServerRequest(transport, method: "thread/settings/update")
        let settingsParams = try XCTUnwrap(settings.params?.objectValue)
        XCTAssertEqual(Set(settingsParams.keys), [
            "threadId", "model", "effort", "collaborationMode", "cwd",
            "approvalPolicy", "approvalsReviewer", "sandboxPolicy",
        ])
        XCTAssertEqual(settingsParams["threadId"]?.stringValue, "thread-active")
        XCTAssertEqual(settingsParams["cwd"]?.stringValue, project.path)
        XCTAssertEqual(settingsParams["approvalPolicy"]?.stringValue, "on-request")
        XCTAssertEqual(settingsParams["approvalsReviewer"]?.stringValue, "user")
        XCTAssertEqual(settingsParams["sandboxPolicy"]?["type"]?.stringValue, "workspaceWrite")
        XCTAssertEqual(settingsParams["sandboxPolicy"]?["writableRoots"]?.arrayValue, [.string(project.path)])
        XCTAssertEqual(settingsParams["model"]?.stringValue, "gpt-5.6-luna")
        XCTAssertEqual(settingsParams["effort"]?.stringValue, "high")
        let collaborationMode = try XCTUnwrap(settingsParams["collaborationMode"]?.objectValue)
        XCTAssertEqual(collaborationMode["mode"]?.stringValue, "plan")
        let collaborationSettings = try XCTUnwrap(collaborationMode["settings"]?.objectValue)
        XCTAssertEqual(Set(collaborationSettings.keys), ["model", "reasoning_effort", "developer_instructions"])
        XCTAssertEqual(collaborationSettings["model"]?.stringValue, "gpt-5.6-luna")
        XCTAssertEqual(collaborationSettings["reasoning_effort"]?.stringValue, "high")
        XCTAssertEqual(collaborationSettings["developer_instructions"], .null)
        let requestsBeforeSettingsACK = await appServerRequests(transport)
        XCTAssertEqual(requestsBeforeSettingsACK.last?.method, "thread/settings/update")
        XCTAssertFalse(requestsBeforeSettingsACK.contains { $0.method == "thread/queue/add" })
        transportResponse(transport, id: settings.id, result: #"{}"#)
        try emitSharedPermissionSettings(transport, request: settings)
        let add = try await waitForFakeAppServerRequest(transport, method: "thread/queue/add")
        let params = try XCTUnwrap(add.params?.objectValue)
        XCTAssertEqual(Set(params.keys), ["threadId", "input", "clientUserMessageId"])
        XCTAssertEqual(params["clientUserMessageId"]?.stringValue, "client-first")
        transportResponse(
            transport,
            id: add.id,
            result: #"{"queuedSubmission":{"id":"submission-first","clientUserMessageId":"client-first"}}"#
        )
        let submitOutcome = try await submitTask.value
        XCTAssertEqual(submitOutcome, .serverQueued(submissionID: "submission-first", startedTurnID: nil))
        let requestsAfterSubmit = await appServerRequests(transport)
        let settingsIndex = try XCTUnwrap(requestsAfterSubmit.firstIndex { $0.method == "thread/settings/update" })
        let addIndex = try XCTUnwrap(requestsAfterSubmit.firstIndex { $0.method == "thread/queue/add" })
        XCTAssertLessThan(settingsIndex, addIndex)
        XCTAssertFalse(requestsAfterSubmit.contains { $0.method == "turn/start" })

        let beforeUnsupported = await transport.sentMessages().count
        let unsupportedTask = Task {
            try await runtime.submitTurnOutcome(
                sessionID: "thread-active",
                payload: CodexAppServerTurnPayload(prompt: "unsupported"),
                clientMessageID: "client-unsupported"
            )
        }
        let unsupportedSettings = try await waitForFakeAppServerRequest(
            transport,
            method: "thread/settings/update",
            after: beforeUnsupported
        )
        transportResponse(transport, id: unsupportedSettings.id, result: #"{}"#)
        try emitSharedPermissionSettings(transport, request: unsupportedSettings)
        let unsupportedAdd = try await waitForFakeAppServerRequest(
            transport,
            method: "thread/queue/add",
            after: beforeUnsupported
        )
        transportErrorResponse(transport, id: unsupportedAdd.id, code: -32601, message: "method not found")
        do {
            _ = try await unsupportedTask.value
            XCTFail("queue API 缺失必须明确拒绝")
        } catch CodexAppServerSessionRuntimeError.serverQueueUnavailable(let method) {
            XCTAssertEqual(method, "thread/queue/add")
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        let unsupportedRequests = Array((await appServerRequests(transport)).dropFirst(beforeUnsupported))
        XCTAssertFalse(unsupportedRequests.contains { $0.method == "thread/queue/list" })
        XCTAssertFalse(unsupportedRequests.contains { $0.method == "thread/items/list" })
    }

    func testSharedSSHSettingsFailureDoesNotQueueAndClearsSubmissionInFlight() async throws {
        let project = AgentProject(id: "shared-settings-error", name: "Shared Settings Error", path: "/tmp/shared-settings-error")
        let pool = FakeCodexAppServerTransportPool()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "outer-token",
            transportFactory: { pool.make() },
            configProvider: { makeSharedSSHConfig(project: project) }
        )
        let first = try await prepareEmptySharedThread(
            runtime: runtime,
            pool: pool,
            project: project,
            id: "thread-settings-error"
        )
        var permissionOptions = CodexAppServerTurnOptions.default
        ComposerPermissionMode.requestApproval.apply(to: &permissionOptions)
        let firstSubmit = Task {
            try await runtime.submitTurnOutcome(
                sessionID: "thread-settings-error",
                payload: CodexAppServerTurnPayload(prompt: "first", options: permissionOptions),
                clientMessageID: "client-settings-error"
            )
        }
        let firstResume = try await waitForFakeAppServerRequest(first, method: "thread/resume")
        transportResponse(
            first,
            id: firstResume.id,
            result: sharedIdleThreadJSON(id: "thread-settings-error", cwd: project.path)
        )
        let failedSettings = try await waitForFakeAppServerRequest(first, method: "thread/settings/update")
        XCTAssertEqual(failedSettings.params?["approvalPolicy"]?.stringValue, "on-request")
        XCTAssertEqual(failedSettings.params?["sandboxPolicy"]?["type"]?.stringValue, "workspaceWrite")
        transportErrorResponse(first, id: failedSettings.id, code: -32600, message: "settings rejected")
        do {
            _ = try await firstSubmit.value
            XCTFail("settings/update 失败时必须终止提交")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("settings rejected"))
        }
        let failedRequests = await appServerRequests(first)
        XCTAssertFalse(failedRequests.contains { $0.method == "thread/queue/add" })
        let retryStartIndex = await first.sentMessages().count

        let retrySubmit = Task {
            try await runtime.submitTurnOutcome(
                sessionID: "thread-settings-error",
                payload: CodexAppServerTurnPayload(prompt: "retry", options: permissionOptions),
                clientMessageID: "client-settings-retry"
            )
        }
        try await respondToSharedSettingsUpdate(first, after: retryStartIndex)
        let retryAdd = try await waitForFakeAppServerRequest(
            first,
            method: "thread/queue/add",
            after: retryStartIndex
        )
        transportResponse(
            first,
            id: retryAdd.id,
            result: #"{"queuedSubmission":{"id":"submission-retry","clientUserMessageId":"client-settings-retry"}}"#
        )
        let retryOutcome = try await retrySubmit.value
        XCTAssertEqual(
            retryOutcome,
            .serverQueued(submissionID: "submission-retry", startedTurnID: nil)
        )
    }

    func testSharedSSHPermissionSelectionSurvivesCreationAndResume() async throws {
        let modes: [(ComposerPermissionMode, String, String, String, String)] = [
            (.requestApproval, "on-request", "user", "workspace-write", "workspaceWrite"),
            (.readOnly, "on-request", "user", "read-only", "readOnly"),
            (.autoApprove, "on-request", "auto_review", "workspace-write", "workspaceWrite"),
            (.fullAccess, "never", "user", "danger-full-access", "dangerFullAccess"),
        ]
        for resumesExistingThread in [false, true] {
            for (mode, policy, reviewer, threadSandbox, turnSandbox) in modes {
                var options = CodexAppServerTurnOptions.default
                mode.apply(to: &options)
                try await assertSharedPermissionSubmission(
                    options: options,
                    resumesExistingThread: resumesExistingThread,
                    policy: policy,
                    reviewer: reviewer,
                    threadSandbox: threadSandbox,
                    turnSandbox: turnSandbox
                )
            }
            var profileOptions = CodexAppServerTurnOptions.default
            profileOptions.permissionProfileID = "project-restricted"
            try await assertSharedPermissionSubmission(
                options: profileOptions,
                resumesExistingThread: resumesExistingThread,
                policy: "on-request",
                reviewer: "user",
                profileID: "project-restricted"
            )
        }
    }

    func testSharedSSHUnchangedPermissionsDoNotRequireAnotherSettingsNotification() async throws {
        for resumesExistingThread in [false, true] {
            var options = CodexAppServerTurnOptions.default
            ComposerPermissionMode.requestApproval.apply(to: &options)
            try await assertSharedPermissionSubmission(
                options: options,
                resumesExistingThread: resumesExistingThread,
                policy: "on-request",
                reviewer: "user",
                threadSandbox: "workspace-write",
                turnSandbox: "workspaceWrite",
                hasConfirmedPermissions: true
            )
        }
    }

    func testSharedSSHPermissionConfirmationEndsOnTimeoutCancellationAndDisconnect() async throws {
        for ending in ["timeout", "cancel", "disconnect"] {
            let transport = FakeCodexAppServerTransport()
            let connection = CodexAppServerConnection(transport: transport)
            let connect = Task { try await connection.connect(url: URL(string: "ws://localhost/app-server")!, token: "test") }
            try await initializeFakeTransport(transport)
            try await connect.value
            let update = Task {
                try await connection.send(CodexAppServerRequestSpec(method: "thread/settings/update", params: .object([
                    "threadId": .string("thread-confirmation"),
                    "approvalPolicy": .string("on-request"),
                    "approvalsReviewer": .string("user"),
                ])), timeout: ending == "timeout" ? 0.15 : 2, confirmThreadPermissions: true)
            }
            let request = try await waitForFakeAppServerRequest(transport, method: "thread/settings/update")
            transportResponse(transport, id: request.id, result: #"{}"#)
            try await Task.sleep(nanoseconds: 30_000_000)
            if ending == "cancel" { update.cancel() }
            if ending == "disconnect" { await connection.disconnect() }
            do {
                _ = try await update.value
                XCTFail("只有 ACK 时，\(ending) 必须终止权限确认")
            } catch CodexAppServerConnectionError.outcomeUnknown(let method, _, _) {
                XCTAssertEqual(method, "thread/settings/update")
            }
            await connection.disconnect()
        }
    }

    func testSharedSSHPreservingPermissionsDoesNotSubmitLocalDefaults() async throws {
        var options = CodexAppServerTurnOptions.default
        // 故意保留危险的本地默认，证明沿用线程权限时不会把它提交为覆盖值。
        ComposerPermissionMode.fullAccess.apply(to: &options)
        options.preservesThreadPermissionSettings = true
        try await assertSharedPermissionSubmission(
            options: options,
            resumesExistingThread: true,
            policy: nil,
            reviewer: nil
        )
    }

    func testSharedSSHQueueACKLossReconcilesQueueItemsQueueWithFullPagination() async throws {
        let project = AgentProject(id: "shared-reconcile", name: "Shared Reconcile", path: "/tmp/shared-reconcile")
        let pool = FakeCodexAppServerTransportPool()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "outer-token",
            transportFactory: { pool.make() },
            configProvider: { makeSharedSSHConfig(project: project) }
        )
        let first = try await prepareEmptySharedThread(runtime: runtime, pool: pool, project: project)

        let submitTask = Task {
            try await runtime.submitTurnOutcome(
                sessionID: "thread-reconcile",
                payload: CodexAppServerTurnPayload(prompt: "只写一次"),
                clientMessageID: "client-reconcile"
            )
        }
        let initialResume = try await waitForFakeAppServerRequest(first, method: "thread/resume")
        transportResponse(
            first,
            id: initialResume.id,
            result: sharedIdleThreadJSON(id: "thread-reconcile", cwd: project.path)
        )
        try await respondToSharedSettingsUpdate(first)
        _ = try await waitForFakeAppServerRequest(first, method: "thread/queue/add")
        first.failReceive()

        let second = try await waitForFakeAppServerTransport(in: pool, index: 1)
        try await initializeFakeTransport(second)
        let resume = try await waitForFakeAppServerRequest(second, method: "thread/resume")
        transportResponse(second, id: resume.id, result: sharedIdleThreadJSON(id: "thread-reconcile", cwd: project.path))

        var offset = await second.sentMessages().count
        let queue1 = try await waitForFakeAppServerRequest(second, method: "thread/queue/list", after: offset)
        transportResponse(second, id: queue1.id, result: #"{"data":[],"nextCursor":"queue-2"}"#)
        offset = await second.sentMessages().count
        let queue2 = try await waitForFakeAppServerRequest(second, method: "thread/queue/list", after: offset)
        XCTAssertEqual(queue2.params?.objectValue?["cursor"]?.stringValue, "queue-2")
        transportResponse(second, id: queue2.id, result: #"{"data":[],"nextCursor":null}"#)

        offset = await second.sentMessages().count
        let items1 = try await waitForFakeAppServerRequest(second, method: "thread/items/list", after: offset)
        XCTAssertEqual(items1.params?.objectValue?["sortDirection"]?.stringValue, "desc")
        transportResponse(second, id: items1.id, result: #"{"data":[],"nextCursor":"items-2"}"#)
        offset = await second.sentMessages().count
        let items2 = try await waitForFakeAppServerRequest(second, method: "thread/items/list", after: offset)
        XCTAssertEqual(items2.params?.objectValue?["cursor"]?.stringValue, "items-2")
        transportResponse(second, id: items2.id, result: #"{"data":[],"nextCursor":null}"#)

        offset = await second.sentMessages().count
        let queue3 = try await waitForFakeAppServerRequest(second, method: "thread/queue/list", after: offset)
        transportResponse(second, id: queue3.id, result: #"{"data":[],"nextCursor":"queue-4"}"#)
        offset = await second.sentMessages().count
        let queue4 = try await waitForFakeAppServerRequest(second, method: "thread/queue/list", after: offset)
        transportResponse(
            second,
            id: queue4.id,
            result: #"{"data":[{"id":"submission-recovered","clientUserMessageId":"client-reconcile"}],"nextCursor":null}"#
        )

        let recoveredOutcome = try await submitTask.value
        XCTAssertEqual(recoveredOutcome, .serverQueued(submissionID: "submission-recovered", startedTurnID: nil))
        let allRequests = await appServerRequests(first) + appServerRequests(second)
        XCTAssertEqual(allRequests.filter { $0.method == "thread/queue/add" }.count, 1)
        XCTAssertEqual(allRequests.filter { $0.method == "thread/queue/list" }.count, 4)
        XCTAssertEqual(allRequests.filter { $0.method == "thread/items/list" }.count, 2)
    }

    func testSharedSSHQueueACKLossNotFoundDoesNotRepeatWrite() async throws {
        let project = AgentProject(id: "shared-not-found", name: "Shared Not Found", path: "/tmp/shared-not-found")
        let pool = FakeCodexAppServerTransportPool()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "outer-token",
            transportFactory: { pool.make() },
            configProvider: { makeSharedSSHConfig(project: project) }
        )
        let first = try await prepareEmptySharedThread(runtime: runtime, pool: pool, project: project, id: "thread-not-found")
        let submitTask = Task {
            try await runtime.submitTurnOutcome(
                sessionID: "thread-not-found",
                payload: CodexAppServerTurnPayload(prompt: "结果未知"),
                clientMessageID: "client-not-found"
            )
        }
        let initialResume = try await waitForFakeAppServerRequest(first, method: "thread/resume")
        transportResponse(
            first,
            id: initialResume.id,
            result: sharedIdleThreadJSON(id: "thread-not-found", cwd: project.path)
        )
        try await respondToSharedSettingsUpdate(first)
        _ = try await waitForFakeAppServerRequest(first, method: "thread/queue/add")
        first.failReceive()

        let second = try await waitForFakeAppServerTransport(in: pool, index: 1)
        try await initializeFakeTransport(second)
        let resume = try await waitForFakeAppServerRequest(second, method: "thread/resume")
        transportResponse(second, id: resume.id, result: sharedIdleThreadJSON(id: "thread-not-found", cwd: project.path))
        for method in ["thread/queue/list", "thread/items/list", "thread/queue/list"] {
            let offset = await second.sentMessages().count
            let request = try await waitForFakeAppServerRequest(second, method: method, after: offset)
            transportResponse(second, id: request.id, result: #"{"data":[],"nextCursor":null}"#)
        }

        do {
            _ = try await submitTask.value
            XCTFail("ACK 丢失且两处均未找到时必须保持结果不确定")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("fake app-server receive failed"))
        }
        let allRequests = await appServerRequests(first) + appServerRequests(second)
        XCTAssertEqual(allRequests.filter { $0.method == "thread/queue/add" }.count, 1)
    }

    func testSharedSSHQueueACKLossRecoversStartedItemWithTurnID() async throws {
        let project = AgentProject(id: "shared-items", name: "Shared Items", path: "/tmp/shared-items")
        let pool = FakeCodexAppServerTransportPool()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787",
            token: "outer-token",
            transportFactory: { pool.make() },
            configProvider: { makeSharedSSHConfig(project: project) }
        )
        let first = try await prepareEmptySharedThread(runtime: runtime, pool: pool, project: project, id: "thread-items")
        let submitTask = Task {
            try await runtime.submitTurnOutcome(
                sessionID: "thread-items",
                payload: CodexAppServerTurnPayload(prompt: "从持久化 item 恢复"),
                clientMessageID: "client-items"
            )
        }
        let initialResume = try await waitForFakeAppServerRequest(first, method: "thread/resume")
        transportResponse(first, id: initialResume.id, result: sharedIdleThreadJSON(id: "thread-items", cwd: project.path))
        try await respondToSharedSettingsUpdate(first)
        _ = try await waitForFakeAppServerRequest(first, method: "thread/queue/add")
        first.failReceive()

        let second = try await waitForFakeAppServerTransport(in: pool, index: 1)
        try await initializeFakeTransport(second)
        let resume = try await waitForFakeAppServerRequest(second, method: "thread/resume")
        transportResponse(second, id: resume.id, result: sharedIdleThreadJSON(id: "thread-items", cwd: project.path))
        let queue = try await waitForFakeAppServerRequest(second, method: "thread/queue/list")
        transportResponse(second, id: queue.id, result: #"{"data":[],"nextCursor":null}"#)
        let items = try await waitForFakeAppServerRequest(second, method: "thread/items/list")
        transportResponse(
            second,
            id: items.id,
            result: #"{"data":[{"turnId":"turn-items","item":{"id":"user-items","type":"userMessage","clientId":"client-items","content":[]}}],"nextCursor":null}"#
        )

        let outcome = try await submitTask.value
        XCTAssertEqual(
            outcome,
            .serverQueued(
                submissionID: "reconciled:client-items",
                startedTurnID: "turn-items"
            )
        )
        let allRequests = await appServerRequests(first) + appServerRequests(second)
        XCTAssertEqual(allRequests.filter { $0.method == "thread/queue/add" }.count, 1)
        XCTAssertEqual(allRequests.filter { $0.method == "thread/queue/list" }.count, 1)
        XCTAssertEqual(allRequests.filter { $0.method == "thread/items/list" }.count, 1)
    }

    func testServerQueueEarlyMatchingStartedWaitsForAddOutcomeBeforeNextFIFO() async throws {
        let project = makeProject(id: "shared-early-started")
        let session = makeSession(
            id: "shared-early-started-thread",
            projectID: project.id,
            title: "Shared Early Started",
            status: SessionStatus.running.rawValue,
            source: "codex",
            activeTurnID: "external-running-turn"
        )
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let client = MockSessionStoreClient(projects: [project], sessions: [session], messagesResult: [])
        let conversationStore = ConversationStore()
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                socket.turnDeliveryMode = .sharedServerQueue
                sockets.append(socket)
                return socket
            }
        )
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(session)
        await store.selectSession(session)
        sockets[0].emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)

        let sentFirst = await store.sendTurn(CodexAppServerTurnPayload(prompt: "first"))
        XCTAssertTrue(sentFirst)
        try await waitForSentTurnCount(1, socket: sockets[0])
        let firstID = try XCTUnwrap(sockets[0].sentTurns.first?.clientMessageID)
        let sentSecond = await store.sendTurn(CodexAppServerTurnPayload(prompt: "second"))
        XCTAssertTrue(sentSecond)
        let secondID = try XCTUnwrap(store.selectedQueuedTurns.last?.clientMessageID)
        XCTAssertEqual(sockets[0].sentTurns.count, 1)

        var projector = CodexAppServerEventProjector()
        let userItemStarted = try XCTUnwrap(projector.project(CodexAppServerNotification(
            method: "item/started",
            params: .object([
                "threadId": .string(session.id),
                "turnId": .string("turn-first"),
                "item": .object([
                    "id": .string("user-first"),
                    "type": .string("userMessage"),
                    "clientId": .string(firstID),
                    "content": .array([.object(["type": .string("text"), "text": .string("first")])])
                ])
            ])
        )))
        sockets[0].emitEvent(userItemStarted)
        try await waitForSelectedQueueHead(secondID, store: store)
        XCTAssertEqual(sockets[0].sentTurns.count, 1, "queue/add outcome 前不能派发第二条")
        XCTAssertEqual(
            conversationStore.messages(for: session.id).first(where: {
                $0.clientMessageID == firstID
            })?.sendStatus,
            .confirmed
        )

        sockets[0].onTurnSendOutcome?(
            firstID,
            .serverQueued(submissionID: "submission-first", startedTurnID: nil)
        )
        try await waitForSentTurnCount(2, socket: sockets[0])
        XCTAssertEqual(sockets[0].sentTurns.last?.clientMessageID, secondID)
        XCTAssertEqual(store.selectedQueuedTurns.first?.dispatchState, .dispatching)
        XCTAssertNil(store.selectedQueuedTurns.first?.lastError)
        XCTAssertNotEqual(
            conversationStore.messages(for: session.id).first(where: {
                $0.clientMessageID == secondID
            })?.sendStatus,
            .failed
        )
    }

    func testServerQueueLateMatchingStartedResolvesNeedsConfirmationAndContinuesFIFO() async throws {
        let project = makeProject(id: "shared-receipt")
        let session = makeSession(
            id: "shared-receipt-thread",
            projectID: project.id,
            title: "Shared Receipt",
            status: SessionStatus.running.rawValue,
            source: "codex",
            activeTurnID: "external-running-turn"
        )
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let client = MockSessionStoreClient(projects: [project], sessions: [session], messagesResult: [])
        let conversationStore = ConversationStore()
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                socket.turnDeliveryMode = .sharedServerQueue
                sockets.append(socket)
                return socket
            }
        )
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(session)
        await store.selectSession(session)
        sockets[0].emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)

        let sentFirst = await store.sendTurn(CodexAppServerTurnPayload(prompt: "first"))
        XCTAssertTrue(sentFirst)
        try await waitForSentTurnCount(1, socket: sockets[0])
        let firstID = try XCTUnwrap(sockets[0].sentTurns.first?.clientMessageID)
        var projector = CodexAppServerEventProjector()
        let bareTurnStarted = try XCTUnwrap(projector.project(CodexAppServerNotification(
            method: "turn/started",
            params: .object([
                "threadId": .string(session.id),
                "turn": .object(["id": .string("turn-first"), "status": .string("inProgress")])
            ])
        )))
        sockets[0].emitEvent(bareTurnStarted)
        await Task.yield()
        XCTAssertNil(store.selectedQueuedTurns.first?.serverStartedTurnID)

        let userItemStarted = try XCTUnwrap(projector.project(CodexAppServerNotification(
            method: "item/started",
            params: .object([
                "threadId": .string(session.id),
                "turnId": .string("turn-first"),
                "item": .object([
                    "id": .string("user-first"),
                    "type": .string("userMessage"),
                    "clientId": .string(firstID),
                    "content": .array([.object(["type": .string("text"), "text": .string("first")])])
                ])
            ])
        )))
        sockets[0].emitEvent(userItemStarted)
        try await waitForSelectedQueueToBecomeEmpty(store: store)
        XCTAssertEqual(
            conversationStore.messages(for: session.id).first(where: {
                $0.clientMessageID == firstID
            })?.sendStatus,
            .confirmed
        )
        // 精确 started 已经完成队首，迟到的 ACK 不得重新加入队列。
        store.handleTurnSendOutcome(
            clientMessageID: firstID,
            sessionID: session.id,
            outcome: .serverQueued(submissionID: "submission-first", startedTurnID: nil)
        )
        XCTAssertTrue(store.selectedQueuedTurns.isEmpty)

        let sentSecond = await store.sendTurn(CodexAppServerTurnPayload(prompt: "second"))
        XCTAssertTrue(sentSecond)
        try await waitForSentTurnCount(2, socket: sockets[0])
        let secondID = try XCTUnwrap(sockets[0].sentTurns.last?.clientMessageID)
        XCTAssertTrue(store.handleQueuedSendFailure(
            clientMessageID: secondID,
            sessionID: session.id,
            message: "queue/add ACK 丢失且 reconciliation 未找到"
        ))
        XCTAssertEqual(store.selectedQueuedTurns.first?.dispatchState, .needsConfirmation)

        let sentThird = await store.sendTurn(CodexAppServerTurnPayload(prompt: "third"))
        XCTAssertTrue(sentThird)
        XCTAssertEqual(sockets[0].sentTurns.count, 2)
        let thirdID = try XCTUnwrap(store.selectedQueuedTurns.last?.clientMessageID)
        XCTAssertFalse(store.handleServerQueueTurnStarted(
            clientMessageID: "external-client",
            sessionID: session.id,
            turnID: "external-turn"
        ))
        XCTAssertEqual(store.selectedQueuedTurns.first?.clientMessageID, secondID)
        XCTAssertEqual(sockets[0].sentTurns.count, 2)
        XCTAssertTrue(store.handleServerQueueTurnStarted(
            clientMessageID: secondID,
            sessionID: session.id,
            turnID: "turn-second"
        ))
        try await waitForSentTurnCount(3, socket: sockets[0])
        XCTAssertEqual(sockets[0].sentTurns.last?.clientMessageID, thirdID)
        XCTAssertEqual(store.selectedQueuedTurns.first?.clientMessageID, thirdID)
        XCTAssertEqual(
            conversationStore.messages(for: session.id).first(where: {
                $0.clientMessageID == secondID
            })?.sendStatus,
            .sent
        )
    }

    func testPersistedServerQueueReceiptSurvivesRestartForItemsReconciliation() throws {
        let appStore = makeIsolatedAppStore()
        let sessionID = "shared-restart-thread"
        let entry = QueuedTurnEntry(
            sessionID: sessionID,
            payload: CodexAppServerTurnPayload(prompt: "persisted"),
            clientMessageID: "client-persisted",
            intent: .standard,
            dispatchState: .dispatching,
            serverSubmissionID: "submission-persisted"
        )
        let queuedStore = SharedQueueTestStore(snapshot: QueuedTurnProfileSnapshot(
            profileID: appStore.notificationRoutingProfileID,
            queuesBySessionID: [sessionID: [entry]]
        ))
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            queuedTurnStore: queuedStore
        )

        let restored = try XCTUnwrap(store.queuedRunningTurnsBySessionID[sessionID]?.first)
        XCTAssertEqual(restored.dispatchState, .dispatching)
        XCTAssertEqual(restored.serverSubmissionID, "submission-persisted")
        XCTAssertEqual(queuedStore.saveCallCount, 0)
    }

    func testPersistedServerQueueReceiptReconciliationPagesUntilClientID() async throws {
        let project = makeProject(id: "shared-restart-pages")
        let session = makeSession(
            id: "shared-restart-pages-thread",
            projectID: project.id,
            title: "Shared Restart Pages",
            status: SessionStatus.completed.rawValue,
            source: "codex"
        )
        let clientMessageID = "client-on-older-page"
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        let queuedStore = SharedQueueTestStore(snapshot: QueuedTurnProfileSnapshot(
            profileID: appStore.notificationRoutingProfileID,
            queuesBySessionID: [session.id: [QueuedTurnEntry(
                sessionID: session.id,
                projectID: project.id,
                payload: CodexAppServerTurnPayload(prompt: "older persisted message"),
                clientMessageID: clientMessageID,
                intent: .standard,
                dispatchState: .dispatching,
                serverSubmissionID: "submission-on-older-page"
            )]]
        ))
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [session],
            historyPages: [session.id: HistoryMessagesPage(
                messages: [CodexHistoryMessage(
                    role: "assistant",
                    content: "newer page",
                    createdAt: Date(timeIntervalSince1970: 2),
                    turnID: "turn-newer"
                )],
                previousCursor: "older-page",
                hasMoreBefore: true
            )],
            historyCursorPages: ["older-page": HistoryMessagesPage(messages: [
                CodexHistoryMessage(
                    role: "user",
                    content: "older persisted message",
                    createdAt: Date(timeIntervalSince1970: 1),
                    clientMessageID: clientMessageID,
                    turnID: "turn-older"
                )
            ])]
        )
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            queuedTurnStore: queuedStore,
            clientFactory: { client }
        )
        store.sessions = [session]

        await store.reconcilePersistedQueuedTurns()

        XCTAssertTrue((store.queuedRunningTurnsBySessionID[session.id] ?? []).isEmpty)
        XCTAssertEqual(client.requestedMessageCursors.count, 2)
        XCTAssertNil(client.requestedMessageCursors[0])
        XCTAssertEqual(client.requestedMessageCursors[1], "older-page")
    }

    func testServerQueueACKDoesNotMarkSentWhenReceiptPersistenceFails() throws {
        let appStore = makeIsolatedAppStore()
        let sessionID = "shared-save-failure"
        let clientMessageID = "client-save-failure"
        let queuedStore = SharedQueueTestStore(
            snapshot: QueuedTurnProfileSnapshot(
                profileID: appStore.notificationRoutingProfileID,
                queuesBySessionID: [:]
            ),
            saveError: SharedQueueTestStoreError.saveFailed
        )
        let conversationStore = ConversationStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore(),
            queuedTurnStore: queuedStore
        )
        conversationStore.appendLocalUser(
            "must remain sending",
            sessionID: sessionID,
            clientMessageID: clientMessageID,
            sendStatus: .sending
        )
        store.queuedRunningTurnsBySessionID[sessionID] = [QueuedTurnEntry(
            sessionID: sessionID,
            payload: CodexAppServerTurnPayload(prompt: "must remain sending"),
            clientMessageID: clientMessageID,
            intent: .standard,
            dispatchState: .dispatching
        )]

        store.handleTurnSendOutcome(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            outcome: .serverQueued(submissionID: "submission-not-persisted", startedTurnID: nil)
        )
        XCTAssertNil(store.queuedRunningTurnsBySessionID[sessionID]?.first?.serverSubmissionID)
        XCTAssertEqual(conversationStore.messages(for: sessionID).first?.sendStatus, .sending)
    }

    func testMatchingStartedCompletesAfterACKReceiptPersistenceFailure() throws {
        let appStore = makeIsolatedAppStore()
        let sessionID = "shared-save-recovery"
        let clientMessageID = "client-save-recovery"
        let queuedStore = SharedQueueTestStore(
            snapshot: QueuedTurnProfileSnapshot(
                profileID: appStore.notificationRoutingProfileID,
                queuesBySessionID: [:]
            ),
            saveError: SharedQueueTestStoreError.saveFailed,
            saveErrorCallNumbers: [1]
        )
        let conversationStore = ConversationStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore(),
            queuedTurnStore: queuedStore
        )
        conversationStore.appendLocalUser(
            "started is stronger than ACK",
            sessionID: sessionID,
            clientMessageID: clientMessageID,
            sendStatus: .sending
        )
        store.queuedRunningTurnsBySessionID[sessionID] = [QueuedTurnEntry(
            sessionID: sessionID,
            payload: CodexAppServerTurnPayload(prompt: "started is stronger than ACK"),
            clientMessageID: clientMessageID,
            intent: .standard,
            dispatchState: .dispatching
        )]

        store.handleTurnSendOutcome(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            outcome: .serverQueued(submissionID: "submission-not-persisted", startedTurnID: nil)
        )
        XCTAssertNil(store.queuedRunningTurnsBySessionID[sessionID]?.first?.serverSubmissionID)
        XCTAssertEqual(conversationStore.messages(for: sessionID).first?.sendStatus, .sending)
        XCTAssertFalse(store.handleServerQueueTurnStarted(
            clientMessageID: "another-client",
            sessionID: sessionID,
            turnID: "another-turn"
        ))
        XCTAssertTrue(store.handleServerQueueTurnStarted(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            turnID: "turn-save-recovery"
        ))

        XCTAssertTrue((store.queuedRunningTurnsBySessionID[sessionID] ?? []).isEmpty)
        let message = try XCTUnwrap(conversationStore.messages(for: sessionID).first)
        XCTAssertEqual(message.sendStatus, .sent)
        XCTAssertEqual(message.turnID, "turn-save-recovery")
        XCTAssertEqual(queuedStore.saveCallCount, 2)
    }

    func testReconciledStartedReceiptFinishesQueueAfterDurableSave() throws {
        let appStore = makeIsolatedAppStore()
        let sessionID = "shared-reconciled-start"
        let clientMessageID = "client-reconciled-start"
        let queuedStore = SharedQueueTestStore(snapshot: QueuedTurnProfileSnapshot(
            profileID: appStore.notificationRoutingProfileID,
            queuesBySessionID: [:]
        ))
        let conversationStore = ConversationStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversationStore,
            logStore: LogStore(),
            queuedTurnStore: queuedStore
        )
        conversationStore.appendLocalUser(
            "already persisted by app-server",
            sessionID: sessionID,
            clientMessageID: clientMessageID,
            sendStatus: .sending
        )
        store.queuedRunningTurnsBySessionID[sessionID] = [QueuedTurnEntry(
            sessionID: sessionID,
            payload: CodexAppServerTurnPayload(prompt: "already persisted by app-server"),
            clientMessageID: clientMessageID,
            intent: .standard,
            dispatchState: .dispatching
        )]

        store.handleTurnSendOutcome(
            clientMessageID: clientMessageID,
            sessionID: sessionID,
            outcome: .serverQueued(
                submissionID: "reconciled:client-reconciled-start",
                startedTurnID: "turn-reconciled-start"
            )
        )

        XCTAssertTrue((store.queuedRunningTurnsBySessionID[sessionID] ?? []).isEmpty)
        let message = try XCTUnwrap(conversationStore.messages(for: sessionID).first)
        XCTAssertEqual(message.sendStatus, .sent)
        XCTAssertEqual(message.turnID, "turn-reconciled-start")
        XCTAssertEqual(queuedStore.saveCallCount, 1)
    }

    func testQueuedInitialInputContinuesAfterSelectionChangesDuringCreate() async throws {
        let project = makeProject(id: "shared-create-switch")
        let selected = makeSession(
            id: "selected-thread",
            projectID: project.id,
            title: "Selected",
            status: "history",
            source: "codex"
        )
        let created = makeSession(
            id: "created-shared-thread",
            projectID: project.id,
            title: "Created",
            status: "running",
            source: "codex"
        )
        let client = DelayedCreateSessionClient(projects: [project], sessions: [selected])
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                socket.turnDeliveryMode = .sharedServerQueue
                sockets.append(socket)
                return socket
            }
        )
        store.selectedProjectID = project.id
        await store.refreshAll(autoAttach: false)
        await store.selectSession(selected)

        let createTask = Task {
            await store.createSession(
                projectID: project.id,
                prompt: "queued after switch",
                resume: nil,
                clientMessageID: "client-create-switch"
            )
        }
        await client.waitForCreateRequestCount(1)
        await store.selectSession(selected)
        client.resolveCreate(with: .success(CreateSessionResponse(
            session: created,
            wsURL: "/api/app-server/ws?thread_id=\(created.id)",
            requiresQueuedInitialInput: true
        )))
        let didCreate = await createTask.value
        XCTAssertTrue(didCreate)
        XCTAssertEqual(store.selectedSessionID, selected.id)

        let queueSocket = try await waitForSocketConnected(to: created.id, sockets: sockets)
        func firstInput() -> ConversationMessage? {
            store.conversationStore.messages(for: created.id).first { $0.clientMessageID == "client-create-switch" }
        }
        XCTAssertEqual(firstInput()?.sendStatus, .sending, "建会话还不是首条输入的回执")
        queueSocket.emitStatus(.connected)
        try await waitForSentTurnCount(1, socket: queueSocket)
        XCTAssertEqual(queueSocket.sentTurns.first?.clientMessageID, "client-create-switch")
        XCTAssertEqual(firstInput()?.sendStatus, .sending)
        XCTAssertEqual(firstInput()?.userDelivery, .queued)
        store.handleTurnSendOutcome(
            clientMessageID: "client-create-switch", sessionID: created.id,
            outcome: .serverQueued(submissionID: "submission-first", startedTurnID: nil)
        )
        XCTAssertEqual(firstInput()?.sendStatus, .sent)
    }

    func testUnknownPrivateRequestAndResolutionDoNotCloseKnownApproval() async throws {
        let runtime = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:8787", token: "test")
        let known = CodexAppServerServerRequest(
            id: .string("known-request"),
            method: "item/commandExecution/requestApproval",
            params: .object([
                "threadId": .string("thread-approval"),
                "turnId": .string("turn-known"),
                "itemId": .string("known-item")
            ])
        )
        await runtime.rememberPendingApprovalRequest(known)
        let privateRequest = CodexAppServerServerRequest(
            id: .string("private-request"),
            method: "codexDesktop/privateRequest",
            params: .object(["threadId": .string("thread-approval")])
        )
        await runtime.handle(privateRequest)

        let unknownResolved = CodexAppServerNotification(
            method: "serverRequest/resolved",
            params: .object([
                "threadId": .string("thread-approval"),
                "requestId": .string("private-request")
            ])
        )
        let clearedUnknown = await runtime.clearResolvedServerRequest(from: unknownResolved)
        XCTAssertTrue(clearedUnknown.approvalSessionIDs.isEmpty)
        XCTAssertTrue(clearedUnknown.userInputSessionIDs.isEmpty)
        let pendingAfterUnknown = await runtime.pendingApprovalRequestsByID
        XCTAssertFalse(pendingAfterUnknown.isEmpty)

        let knownResolved = CodexAppServerNotification(
            method: "serverRequest/resolved",
            params: .object([
                "threadId": .string("thread-approval"),
                "requestId": .string("known-request")
            ])
        )
        let clearedKnown = await runtime.clearResolvedServerRequest(from: knownResolved)
        XCTAssertEqual(clearedKnown.approvalSessionIDs, ["thread-approval"])
        let pendingAfterKnown = await runtime.pendingApprovalRequestsByID
        XCTAssertTrue(pendingAfterKnown.isEmpty)
    }

    func testHistoryAndQueueBuildersUseOnlyPaginatedPublicMethods() throws {
        let project = AgentProject(id: "builder", name: "Builder", path: "/tmp/builder")
        let builder = CodexAppServerRequestBuilder(allowlistedProjects: [project])
        XCTAssertEqual(builder.threadRead(threadID: "thread").params?.objectValue?["includeTurns"]?.boolValue, false)
        let turns = builder.threadTurnsList(threadID: "thread", cursor: "turn-cursor")
        XCTAssertEqual(turns.method, "thread/turns/list")
        XCTAssertEqual(turns.params?.objectValue?["cursor"]?.stringValue, "turn-cursor")
        let items = builder.threadItemsList(threadID: "thread", cursor: "item-cursor")
        XCTAssertEqual(items.method, "thread/items/list")
        XCTAssertEqual(items.params?.objectValue?["cursor"]?.stringValue, "item-cursor")
        XCTAssertEqual(items.params?.objectValue?["sortDirection"]?.stringValue, "desc")
    }

    func testSharedResumeBuilderValidatesCWDAndPreservesThreadPermissions() throws {
        let project = AgentProject(id: "builder", name: "Builder", path: "/tmp/builder")
        let builder = CodexAppServerRequestBuilder(allowlistedProjects: [project])

        let resume = try builder.threadResumePreservingSharedState(
            threadID: "thread",
            cwd: project.path,
            includeInitialTurnsPage: false
        )
        let params = try XCTUnwrap(resume.params?.objectValue)
        XCTAssertEqual(
            Set(params.keys),
            ["threadId", "cwd", "excludeTurns", "mimiPreserveThreadPermissions"]
        )
        XCTAssertEqual(params["cwd"]?.stringValue, project.path)
        XCTAssertEqual(params["mimiPreserveThreadPermissions"]?.boolValue, true)
        XCTAssertThrowsError(try builder.threadResumePreservingSharedState(
            threadID: "thread",
            cwd: "/tmp/not-allowlisted"
        )) { error in
            XCTAssertEqual(
                error as? CodexAppServerRequestBuilderError,
                .pathNotAllowlisted("/tmp/not-allowlisted")
            )
        }
    }
}

private func makeSharedSSHConfig(
    project: AgentProject, transportName: String = "ssh", idleRelease: Bool = false
) -> CodexAppServerConfigResponse {
    let channel = CodexAppServerChannelMetadata(
        id: "codex", runtimeID: "codex", title: "Codex", provider: "openai", type: "codex_app_server",
        protocolName: nil, gatewayWSURL: "ws://127.0.0.1:7777/api/app-server/ws", gatewayAvailable: true,
        managed: false, experimental: nil, lifecycle: nil, bridge: nil, methods: nil,
        capabilities: ["release_writer_when_idle": true]
    )
    return CodexAppServerConfigResponse(
        gatewayWSURL: "ws://127.0.0.1:7777/api/app-server/ws",
        runtime: CodexAppServerRuntimeMetadata(
            type: "codex_app_server",
            transport: transportName,
            managed: false,
            gatewayAvailable: true,
            upstreamConfigured: true,
            running: true,
            initialized: false,
            pendingRequests: 0
        ),
        channels: idleRelease ? [channel] : [],
        projects: [project],
        policy: CodexAppServerPolicyMetadata(
            allowedMethods: [
                "initialize", "initialized", "thread/start", "thread/resume", "thread/read", "thread/unsubscribe",
                "thread/turns/list", "thread/items/list", "thread/settings/update",
                "thread/queue/add", "thread/queue/list"
            ],
            projectsSource: "agentd_allowlist"
        )
    )
}

private func appServerRequests(_ transport: FakeCodexAppServerTransport) async -> [CodexAppServerRequest] {
    await transport.sentMessages().compactMap { try? decodeAppServerRequest($0) }
}

private func emitSharedPermissionSettings(
    _ transport: FakeCodexAppServerTransport,
    request: CodexAppServerRequest,
    mismatched: Bool = false
) throws {
    var settings = request.params?.objectValue ?? [:]
    if let profile = settings.removeValue(forKey: "permissions") {
        settings["activePermissionProfile"] = .object(["id": profile])
    }
    if var sandbox = settings["sandboxPolicy"]?.objectValue {
        // 使用真实执行器的规范化格式：cwd 隐含可写，full access 没有网络字段。
        if sandbox["type"] == .string("workspaceWrite") { sandbox["writableRoots"] = .array([]) }
        if sandbox["type"] == .string("dangerFullAccess") { sandbox["networkAccess"] = nil }
        settings["sandboxPolicy"] = .object(sandbox)
    }
    if mismatched { settings["approvalsReviewer"] = .string("different-reviewer") }
    let notification = CodexAppServerNotification(method: "thread/settings/updated", params: .object([
        "threadId": settings.removeValue(forKey: "threadId") ?? .null,
        "threadSettings": .object(settings),
    ]))
    transport.enqueue(String(decoding: try JSONEncoder().encode(notification), as: UTF8.self))
}

private func respondToSharedSettingsUpdate(
    _ transport: FakeCodexAppServerTransport,
    after startIndex: Int = 0
) async throws {
    let settings = try await waitForFakeAppServerRequest(
        transport,
        method: "thread/settings/update",
        after: startIndex
    )
    let requestsBeforeSettingsACK = await appServerRequests(transport)
    XCTAssertFalse(requestsBeforeSettingsACK.contains { request in
        request.method == "thread/queue/add"
    })
    transportResponse(transport, id: settings.id, result: #"{}"#)
    try emitSharedPermissionSettings(transport, request: settings)
}

@MainActor
private func waitForSelectedQueueToBecomeEmpty(store: SessionStore) async throws {
    for _ in 0..<80 {
        if store.selectedQueuedTurns.isEmpty {
            return
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("精确 userMessage item/started 未完成 server queue 队首")
}

@MainActor
private func waitForSelectedQueueHead(
    _ clientMessageID: ClientMessageID,
    store: SessionStore
) async throws {
    for _ in 0..<80 {
        if store.selectedQueuedTurns.first?.clientMessageID == clientMessageID {
            return
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("server queue 队首未在超时前变为 \(clientMessageID)")
}

@MainActor
private func waitForSocketConnected(
    to sessionID: SessionID,
    sockets: [MockWebSocketClient]
) async throws -> MockWebSocketClient {
    for _ in 0..<80 {
        if let socket = sockets.first(where: { $0.connectedSessionIDs.contains(sessionID) }) {
            return socket
        }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("未为已切离的新会话建立队列监听")
    throw MockError.timeout
}

private enum SharedQueueTestStoreError: Error {
    case saveFailed
}

private final class SharedQueueTestStore: QueuedTurnPersisting {
    private let snapshot: QueuedTurnProfileSnapshot
    private let saveError: Error?
    private let saveErrorCallNumbers: Set<Int>?
    private(set) var saveCallCount = 0

    init(
        snapshot: QueuedTurnProfileSnapshot,
        saveError: Error? = nil,
        saveErrorCallNumbers: Set<Int>? = nil
    ) {
        self.snapshot = snapshot
        self.saveError = saveError
        self.saveErrorCallNumbers = saveErrorCallNumbers
    }

    func load(profileID: String) throws -> QueuedTurnProfileSnapshot {
        snapshot
    }

    func save(_ snapshot: QueuedTurnProfileSnapshot) throws {
        saveCallCount += 1
        if let saveError,
           saveErrorCallNumbers?.contains(saveCallCount) ?? true {
            throw saveError
        }
    }

    func remove(profileID: String) throws {}
}

@MainActor
private func assertSharedPermissionSubmission(
    options: CodexAppServerTurnOptions,
    resumesExistingThread: Bool,
    policy: String?,
    reviewer: String?,
    threadSandbox: String? = nil,
    turnSandbox: String? = nil,
    profileID: String? = nil,
    hasConfirmedPermissions: Bool = false
) async throws {
    let project = AgentProject(id: "permission-scope", name: "Permission Scope", path: "/tmp/permission-scope")
    let transport = FakeCodexAppServerTransport()
    let runtime = CodexAppServerSessionRuntime(
        endpoint: "http://127.0.0.1:8787",
        token: "outer-token",
        transportFactory: { transport },
        configProvider: { makeSharedSSHConfig(project: project) }
    )
    let threadID = "thread-permissions"
    let permissionKeys: Set<String> = ["approvalPolicy", "approvalsReviewer", "sandbox", "sandboxPolicy", "permissions"]
    let createTask = Task {
        try await runtime.createSession(CreateSessionRequest(
            projectID: project.id,
            prompt: "run with selected permissions",
            turnOptions: options,
            resumeID: resumesExistingThread ? threadID : "",
            clientMessageID: "client-permissions"
        ))
    }
    try await initializeFakeTransport(transport)
    let threadRequest = try await waitForFakeAppServerRequest(
        transport,
        method: resumesExistingThread ? "thread/resume" : "thread/start"
    )
    let threadParams = try XCTUnwrap(threadRequest.params?.objectValue)
    if resumesExistingThread {
        XCTAssertTrue(permissionKeys.isDisjoint(with: threadParams.keys))
        XCTAssertEqual(threadParams["mimiPreserveThreadPermissions"]?.boolValue, true)
    } else {
        XCTAssertEqual(threadParams["approvalPolicy"]?.stringValue, policy)
        XCTAssertEqual(threadParams["approvalsReviewer"]?.stringValue, reviewer)
        XCTAssertEqual(threadParams["sandbox"]?.stringValue, threadSandbox)
        XCTAssertEqual(threadParams["permissions"]?.stringValue, profileID)
    }
    if hasConfirmedPermissions {
        var result = try XCTUnwrap(JSONDecoder().decode(
            CodexAppServerJSONValue.self,
            from: Data(sharedIdleThreadJSON(id: threadID, cwd: project.path).utf8)
        ).objectValue)
        result["cwd"] = .string(project.path)
        result["approvalPolicy"] = policy.map(CodexAppServerJSONValue.string)
        result["approvalsReviewer"] = reviewer.map(CodexAppServerJSONValue.string)
        result["sandbox"] = .object(["type": .string("workspaceWrite"), "writableRoots": .array([]), "networkAccess": .bool(false)])
        transportResponse(transport, id: threadRequest.id, result: String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
    } else {
        transportResponse(transport, id: threadRequest.id, result: sharedIdleThreadJSON(id: threadID, cwd: project.path))
    }
    let created = try await createTask.value
    XCTAssertEqual(created.requiresQueuedInitialInput, true)
    let beforeSubmission = await transport.sentMessages().count
    let submitTask = Task {
        try await runtime.submitTurnOutcome(
            sessionID: threadID,
            payload: CodexAppServerTurnPayload(prompt: "run with selected permissions", options: options),
            clientMessageID: "client-permissions"
        )
    }
    let settings = try await waitForFakeAppServerRequest(transport, method: "thread/settings/update", after: beforeSubmission)
    let params = try XCTUnwrap(settings.params?.objectValue)
    if options.preservesThreadPermissionSettings {
        XCTAssertTrue(permissionKeys.isDisjoint(with: params.keys))
        XCTAssertNil(params["cwd"])
    } else {
        XCTAssertEqual(params["cwd"]?.stringValue, project.path)
        XCTAssertEqual(params["approvalPolicy"]?.stringValue, policy)
        XCTAssertEqual(params["approvalsReviewer"]?.stringValue, reviewer)
        XCTAssertEqual(params["sandboxPolicy"]?["type"]?.stringValue, turnSandbox)
        XCTAssertEqual(params["permissions"]?.stringValue, profileID)
        if turnSandbox == "workspaceWrite" {
            XCTAssertEqual(params["sandboxPolicy"]?["writableRoots"]?.arrayValue, [.string(project.path)])
        }
        if turnSandbox != nil {
            XCTAssertEqual(params["sandboxPolicy"]?["networkAccess"]?.boolValue, false)
        }
    }
    XCTAssertNil(params["sandbox"], "线程设置更新使用 sandboxPolicy，不接受创建线程用的 sandbox")
    XCTAssertNil(params["mimiPreserveThreadPermissions"], "沿用标记不属于上游 settings/update 参数")
    let beforeSettingsACK = await appServerRequests(transport)
    XCTAssertFalse(beforeSettingsACK.contains { $0.method == "thread/queue/add" })
    if !options.preservesThreadPermissionSettings && !hasConfirmedPermissions {
        try emitSharedPermissionSettings(transport, request: settings, mismatched: true)
        if resumesExistingThread { transportResponse(transport, id: settings.id, result: #"{}"#) }
        try await Task.sleep(nanoseconds: 30_000_000)
        let waitingForSettings = await appServerRequests(transport)
        XCTAssertFalse(waitingForSettings.contains { $0.method == "thread/queue/add" }, "ACK 或不匹配的权限快照不能放行消息")
        try emitSharedPermissionSettings(transport, request: settings)
        if !resumesExistingThread { transportResponse(transport, id: settings.id, result: #"{}"#) }
    } else {
        transportResponse(transport, id: settings.id, result: #"{}"#)
    }
    let add = try await waitForFakeAppServerRequest(transport, method: "thread/queue/add", after: beforeSubmission)
    XCTAssertEqual(add.params?["clientUserMessageId"]?.stringValue, "client-permissions")
    transportResponse(
        transport,
        id: add.id,
        result: #"{"queuedSubmission":{"id":"submission-permissions","clientUserMessageId":"client-permissions"}}"#
    )
    let outcome = try await submitTask.value
    XCTAssertEqual(outcome, .serverQueued(submissionID: "submission-permissions", startedTurnID: nil))
    if !options.preservesThreadPermissionSettings {
        // 连续发送相同权限时，Codex 只返回 ACK，不再发送 settings/updated。
        let beforeRepeat = await transport.sentMessages().count
        let repeatTask = Task {
            try await runtime.submitTurnOutcome(
                sessionID: threadID,
                payload: CodexAppServerTurnPayload(prompt: "same permissions again", options: options),
                clientMessageID: "client-permissions-repeat"
            )
        }
        let repeatSettings = try await waitForFakeAppServerRequest(transport, method: "thread/settings/update", after: beforeRepeat)
        transportResponse(transport, id: repeatSettings.id, result: #"{}"#)
        let repeatAdd = try await waitForFakeAppServerRequest(transport, method: "thread/queue/add", after: beforeRepeat)
        transportResponse(transport, id: repeatAdd.id, result: #"{"queuedSubmission":{"id":"submission-repeat","clientUserMessageId":"client-permissions-repeat"}}"#)
        let repeated = try await repeatTask.value
        XCTAssertEqual(repeated, .serverQueued(submissionID: "submission-repeat", startedTurnID: nil))
    }
    let requests = await appServerRequests(transport)
    XCTAssertFalse(requests.contains { $0.method == "turn/start" || $0.method == "turn/steer" })
}

private func initializeFakeTransport(_ transport: FakeCodexAppServerTransport) async throws {
    let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
    assertInitializeEnablesExperimentalAPI(initialize)
    transportResponse(transport, id: initialize.id, result: #"{"userAgent":"fake-codex","platformFamily":"macos"}"#)
}

private func sharedIdleThreadJSON(id: String, cwd: String) -> String {
    #"{"thread":{"id":"\#(id)","sessionId":"\#(id)","preview":"idle","ephemeral":false,"modelProvider":"openai","createdAt":1,"updatedAt":2,"status":{"type":"idle"},"cwd":"\#(cwd)","source":"appServer","threadSource":"user","turns":[]}}"#
}

@MainActor
private func prepareEmptySharedThread(
    runtime: CodexAppServerSessionRuntime,
    pool: FakeCodexAppServerTransportPool,
    project: AgentProject,
    id: String = "thread-reconcile"
) async throws -> FakeCodexAppServerTransport {
    let createTask = Task {
        try await runtime.createSession(CreateSessionRequest(
            projectID: project.id,
            prompt: "",
            resumeID: "",
            clientMessageID: nil
        ))
    }
    let transport = try await waitForFakeAppServerTransport(in: pool, index: 0)
    try await initializeFakeTransport(transport)
    let start = try await waitForFakeAppServerRequest(transport, method: "thread/start")
    transportResponse(transport, id: start.id, result: sharedIdleThreadJSON(id: id, cwd: project.path))
    _ = try await createTask.value
    return transport
}

extension SessionIndexDiskCacheTests {
    func testForgottenWorkspaceCannotBeReinsertedByPendingPreviewRecovery() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "queue-recovery")
        let workspace = AgentWorkspace(id: "root", name: "Root", path: "/tmp/root")
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profileID)
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let id = "queued"
        XCTAssertTrue(cache.save(profileID: profileID, records: [
            makeCachedRecord(id: id, projectID: workspace.id, status: "running", recencyAt: Date())
        ]))
        let disk = FileQueuedTurnStore(directoryURL: makeTempDirectory())
        let waiting = QueuedTurnEntry(
            sessionID: id, projectID: workspace.id, payload: CodexAppServerTurnPayload(prompt: "next"),
            clientMessageID: "queued-next", intent: .standard, expectedTurnID: "prior"
        )
        try disk.save(.init(profileID: app.notificationRoutingProfileID, queuesBySessionID: [id: [waiting]]))
        var live = makeSession(id: id, projectID: workspace.id, title: "Live", status: "history", source: "codex")
        live.canAcceptDirectInput = true
        let socket = MockWebSocketClient()
        // 忘记工作区只移除本地记录，服务器仍能返回详情。
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [], sessionResponses: [id: SessionResponse(session: live)]
        )
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, queuedTurnStore: disk,
            clientFactory: { client }, webSocketFactory: { socket },
            networkPathStatusSource: TestNetworkPathStatusSource(initialStatus: .satisfied),
            sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        XCTAssertTrue(store.isCachedPreviewSession(id))
        store.mergeSessionPage([live])
        XCTAssertTrue(store.queuedPreviewRecoveryIDs.contains(id))
        // 用户的移除操作已在主线程排队，先于本轮确认安排的恢复 Task 生效。
        store.forgetWorkspace(workspace.project)
        XCTAssertNil(store.sessionsByID[id])
        await store.sessionIndexDiskCachePersistTask?.value
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while store.queuedPreviewRecoveryIDs.contains(id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(store.queuedPreviewRecoveryIDs.contains(id))
        XCTAssertNil(store.sessionsByID[id], "旧预览触发的恢复不应重新插入已忘记的会话")
        XCTAssertTrue(client.requestedSessionIDs.isEmpty)
        XCTAssertTrue(socket.connectedSessionIDs.isEmpty)
        XCTAssertEqual(store.queuedTurns(sessionID: id).first?.expectedTurnID, "prior")
    }

    func testPreviewQueueIgnoresAccountQuotaUntilThreadStatusPush() async throws {
        try await checkPreviewQueueMetadata(.background)
    }

    func testPreviewQueueIgnoresBufferedQuotaAfterFailedHistory() async throws {
        try await checkPreviewQueueMetadata(.buffered)
    }

    func testPreviewQueueIgnoresQuotaWhileSubscribed() async throws {
        try await checkPreviewQueueMetadata(.subscribed)
    }

    func testPreviewQueueIgnoresClearedGoalUntilThreadStatusPush() async throws {
        try await checkPreviewQueueMetadata(.background, .goalLookup)
    }

    func testPreviewQueueIgnoresRenamedThreadUntilThreadStatusPush() async throws {
        try await checkPreviewQueueMetadata(.background, .title)
    }

    func testPreviewQueueAppliesBufferedNameWithoutConfirmingSession() async throws {
        try await checkPreviewQueueMetadata(.buffered, .title)
    }

    func testPreviewQueueAppliesSubscribedGoalWithoutConfirmingSession() async throws {
        try await checkPreviewQueueMetadata(.subscribed, .goalUpdate)
    }

    func testRenamingOnlineThreadWithoutDirectoryDoesNotReplayIdleContext() async throws {
        let app = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        let live = makeSession(
            id: "rename-thread", projectID: "shown", title: "Before", status: "running",
            source: "codex", runtimeProvider: "codex", activeTurnID: "current"
        )
        store.sessions = [live]
        let runtime = CodexAppServerSessionRuntime(endpoint: "", token: "")
        await runtime.rememberForkedSession(AgentSession(
            id: live.id, projectID: "original", project: "Fixture", dir: "", title: "Before",
            status: "history", source: "codex", runtimeProvider: "codex", resumeID: live.id,
            createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2)
        ))
        await runtime.handle(CodexAppServerNotification(method: "thread/name/updated", params: .object([
            "threadId": .string(live.id), "threadName": .string("After")
        ])))
        let subscription = await runtime.attachEvents(sessionID: live.id)
        defer { subscription.cancel() }
        let events = subscription.takeOpeningEvents()
        XCTAssertFalse(events.isEmpty)
        await store.applyRuntimeEventBatch(
            events, lease: HostSessionLease(hostScope: app.activeHostScope, sessionID: live.id)
        )
        let row = try XCTUnwrap(store.sessionsByID[live.id])
        XCTAssertEqual(row.title, "After")
        XCTAssertEqual(row.projectID, live.projectID)
        XCTAssertEqual(row.dir, live.dir)
        XCTAssertTrue(row.isRunning)
        XCTAssertEqual(row.activeTurnID, live.activeTurnID)
        await runtime.shutdownForHostSwitch()
    }

    func testSubscribedPreviewAcceptsRootProjectInMatchingChildDirectory() async throws {
        let (app, profileID) = try await makeConfiguredAppStore(profileID: "child-preview")
        let root = makeProject(id: "root")
        let ws = AgentWorkspace(
            id: "child", name: "Nested", path: root.path + "/nested",
            rootProjectID: root.id, rootProjectName: root.name, rootProjectPath: root.path, lastOpenedAt: Date()
        )
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([ws], profileID: profileID)
        let disk = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        let id = "nested-session"
        XCTAssertTrue(disk.save(profileID: profileID, records: [
            makeCachedRecord(id: id, projectID: ws.id, recencyAt: Date())
        ], capturedAt: Date()))
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            sessionIndexDiskCache: disk, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        store.selectedSessionID = id
        store.connectedSessionID = id
        let lease = HostSessionLease(hostScope: app.activeHostScope, sessionID: id)
        let row = AgentSession(
            id: id, projectID: root.id, project: root.name, dir: ws.path, title: "Nested session",
            status: "history", source: "codex", runtimeProvider: "codex", resumeID: id,
            createdAt: nil, updatedAt: Date()
        )
        XCTAssertTrue(store.isCachedPreviewSession(id))
        await store.applyRuntimeEvent(.session(row), lease: lease, sendsNotification: false)
        XCTAssertFalse(store.isCachedPreviewSession(id))
        let confirmed = try XCTUnwrap(store.sessionsByID[id])
        XCTAssertEqual(confirmed.projectID, ws.id)
        XCTAssertEqual(confirmed.dir, ws.path)
        XCTAssertEqual(confirmed.title, "Nested session")
        await store.sessionIndexDiskCachePersistTask?.value
    }

    func testSubscribedIdleFromAnotherDirectoryCannotWakePreviewQueue() async throws {
        try await checkPreviewQueueMetadata(.subscribed, .foreignIdle)
    }

    func testSubscribedRowFromAnotherDirectoryCannotWakePreviewQueue() async throws {
        try await checkPreviewQueueMetadata(.subscribed, .foreignRow)
    }

    private enum MetadataDelivery { case background, buffered, subscribed }
    private enum PreviewMetadata { case quota, goalLookup, goalUpdate, title, foreignIdle, foreignRow }

    private func checkPreviewQueueMetadata(
        _ delivery: MetadataDelivery, _ metadata: PreviewMetadata = .quota
    ) async throws {
        // 走真实 bundle、列表观察者与恢复流程，只替换 RPC 传输。
        let app = makeIsolatedAppStore()
        let project = makeProject(id: "quota-root")
        let workspace = AgentWorkspace(project: project)
        let profile = "quota-host"
        let id = "quota-preview"
        let endpoint = "https://preview.example.test"
        let credential = UUID().uuidString
        let target = PreparedConnectionProfileTarget.newProfile(id: profile, displayName: "Fixture")
        let transport = FakeCodexAppServerTransport()
        let bundle = AppServerRuntimeBundle(
            endpoint: endpoint, token: credential,
            preparedConfig: makeDirectAppServerConfig(project: project, allowedMethods: [
                "initialize", "initialized", "thread/list", "thread/read", "thread/resume", "account/rateLimits/read", "turn/start"
            ] + (metadata == .goalLookup ? ["thread/goal/get", "thread/goal/set", "thread/goal/clear"] : [])),
            transportFactory: { transport }
        )
        let lease = PreparedHostLease(
            endpoint: endpoint, installationID: profile, profileTarget: target,
            profileRevision: nil, tokenFingerprint: connectionCredentialFingerprint(credential)
        )
        try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: endpoint, activeEndpoint: endpoint, token: credential, profileTarget: target,
            installationID: profile,
            hostContext: PreparedHostContext(lease: lease, runtimeBundle: bundle, expiresAt: Date().addingTimeInterval(60)),
            capabilityNegotiation: .init(wasNegotiated: true, declared: [], statuses: [])
        ))
        addTeardownBlock { await bundle.shutdownForHostSwitch() }
        let recent = RecentWorkspaceStore(defaults: makeIsolatedDefaults())
        recent.save([workspace], profileID: profile)
        let cache = SessionIndexDiskCache(directoryURL: makeTempDirectory())
        XCTAssertTrue(cache.save(profileID: profile, records: [
            makeCachedRecord(id: id, projectID: workspace.id, status: "running", recencyAt: Date())
        ], capturedAt: Date()))
        let disk = FileQueuedTurnStore(directoryURL: makeTempDirectory())
        let waiting = QueuedTurnEntry(
            sessionID: id, projectID: workspace.id, payload: CodexAppServerTurnPayload(prompt: "next"),
            clientMessageID: "queued", intent: .standard, expectedTurnID: "prior"
        )
        try disk.save(.init(profileID: app.notificationRoutingProfileID, queuesBySessionID: [id: [waiting]]))
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, queuedTurnStore: disk,
            clientFactory: { CodexAppServerRuntimeRoutingSessionAPIClient(bundle: bundle) },
            webSocketFactory: { MultiRuntimeSessionWebSocketClient(bundle: bundle) },
            sessionIndexDiskCache: cache, sessionIndexDiskCacheDebounceNanoseconds: 0
        )
        XCTAssertTrue(app.activeRuntimeBundle === bundle)
        XCTAssertTrue(store.isCachedPreviewSession(id))
        let recovery = Task { @MainActor in await store.reconcilePersistedQueuedTurns() }
        try await initializeFakeTransport(transport)
        let read = try await waitForFakeAppServerRequest(transport, method: "thread/read")
        let foreignPath = makeProject(id: "another-root").path
        let thread = appServerThreadJSON(
            id: id, cwd: metadata == .foreignIdle ? foreignPath : project.path,
            source: "appServer", updatedAt: 1_780_490_700
        )
        transportResponse(transport, id: read.id, result: #"{"thread":\#(thread)}"#)
        let quota = try await waitForFakeAppServerRequest(transport, method: "account/rateLimits/read")
        await recovery.value
        let observer = await bundle.codex.sessionIndexObserver
        XCTAssertNotNil(observer)
        XCTAssertTrue(store.isCachedPreviewSession(id))
        XCTAssertNil(store.queuedSessionSockets[id])
        // 历史读取失败时会订阅并回放全部事件；也覆盖先订阅、后收到额度的顺序。
        func subscribe() async throws -> CodexAppServerEventStream {
            _ = store.commitSelection(projectID: workspace.id, sessionID: id, reason: .userOpen)
            let events = await bundle.codex.attachEvents(sessionID: id, replayPolicy: .all)
            try await bundle.codex.connectForEvents(sessionID: id)
            return events
        }
        var subscription: CodexAppServerEventStream?
        defer { subscription?.cancel() }
        if delivery == .subscribed { subscription = try await subscribe() }
        let refresh = await bundle.codex.rateLimitRefreshTask
        transportResponse(transport, id: quota.id, result: #"{"rateLimits":{"limitId":"codex","primary":{"usedPercent":42}}}"#)
        let summary = await refresh?.value
        XCTAssertEqual(summary?.primaryUsedPercent, 42)
        switch metadata {
        case .quota, .foreignRow:
            break
        case .foreignIdle:
            await bundle.codex.handle(CodexAppServerNotification(method: "thread/status/changed", params: .object([
                "threadId": .string(id), "status": .object(["type": .string("idle")])
            ])))
        case .goalLookup:
            let lookup = Task { try await bundle.codex.threadGoal(threadID: id) }
            let request = try await waitForFakeAppServerRequest(transport, method: "thread/goal/get")
            transportResponse(transport, id: request.id, result: #"{"goal":null}"#)
            let goal = try await lookup.value
            XCTAssertNil(goal)
        case .goalUpdate:
            await bundle.codex.handle(CodexAppServerNotification(method: "thread/goal/updated", params: .object([
                "threadId": .string(id),
                "goal": .object([
                    "threadId": .string(id), "objective": .string("Fixture goal"), "status": .string("active"),
                    "tokensUsed": .int(0), "timeUsedSeconds": .int(0), "createdAt": .int(1), "updatedAt": .int(2)
                ])
            ])))
        case .title:
            await bundle.codex.handle(CodexAppServerNotification(method: "thread/name/updated", params: .object([
                "threadId": .string(id), "threadName": .string("Fixture title")
            ])))
        }
        // 等待上面已经投递的主线程列表回调执行，再打开真正的状态推送。
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        if delivery == .buffered { subscription = try await subscribe() }
        if let subscription {
            var opening = subscription.takeOpeningEvents()
            if metadata == .foreignIdle {
                XCTAssertTrue(opening.contains { event in
                    guard case let .session(row) = event else { return false }
                    return row.id == id && row.dir == foreignPath && row.eventContent == .snapshot
                })
            } else if metadata == .foreignRow {
                let row = try JSONDecoder().decode(DataFlowSessionRow.self, from: JSONSerialization.data(
                    withJSONObject: ["id": id, "project_id": workspace.id, "project_path": foreignPath]
                ))
                opening.append(.sessionRow(row, AgentEventMetadata(
                    seq: 1, sessionID: id, turnID: nil, itemID: nil, messageID: nil,
                    clientMessageID: nil, revision: nil, createdAt: nil
                )))
            }
            XCTAssertTrue(opening.contains { event in
                guard case let .session(row) = event else { return false }
                return row.id == id && row.rateLimit?.primaryUsedPercent == 42
            })
            let requests = await appServerRequests(transport)
            XCTAssertEqual(requests.filter { $0.method == "thread/read" }.count, 1)
            XCTAssertFalse(requests.contains { $0.method == "thread/resume" || $0.method == "thread/list" })
            await store.applyRuntimeEventBatch(
                opening, lease: HostSessionLease(hostScope: app.activeHostScope, sessionID: id)
            )
            if metadata == .title {
                XCTAssertEqual(store.sessionsByID[id]?.title, "Fixture title")
            } else if metadata == .goalUpdate {
                XCTAssertEqual(store.sessionsByID[id]?.goal?.objective, "Fixture goal")
            }
            if metadata == .foreignRow || metadata == .foreignIdle {
                XCTAssertNil(store.queuedSessionSockets[id])
                let after = await appServerRequests(transport)
                XCTAssertFalse(after.contains { $0.method == "thread/resume" || $0.method == "turn/start" })
            }
            XCTAssertTrue(store.isCachedPreviewSession(id), "局部事件或异目录通知不能确认待同步行")
            XCTAssertEqual(store.queuedTurns(sessionID: id).first?.expectedTurnID, "prior")
            return
        }
        // 只在局部更新没有误唤醒队列时补发真正的线程状态，否则一路观察是否已经发出 turn/start。
        let stillPreview = store.isCachedPreviewSession(id)
        if stillPreview {
            XCTAssertNil(store.queuedSessionSockets[id])
            XCTAssertEqual(store.queuedTurns(sessionID: id).first?.expectedTurnID, "prior")
            transport.enqueue(#"{"method":"thread/status/changed","params":{"threadId":"\#(id)","status":{"type":"idle"}}}"#)
        }
        let resume = try await waitForFakeAppServerRequest(transport, method: "thread/resume")
        transportResponse(transport, id: resume.id, result: #"{"thread":\#(thread)}"#)
        let turn = try await waitForFakeAppServerRequest(transport, method: "turn/start")
        XCTAssertEqual(turn.params?["threadId"]?.stringValue, id)
        XCTAssertEqual(turn.params?["clientUserMessageId"]?.stringValue, waiting.clientMessageID)
        transportResponse(transport, id: turn.id, result: #"{"turn":{"id":"next-turn","status":"inProgress","items":[]}}"#)
        try await waitForSessionReplay("恢复项已收到发送回执", id) { store.queuedTurns(sessionID: id).isEmpty }
        let requests = await appServerRequests(transport)
        XCTAssertEqual(requests.filter { $0.method == "turn/start" }.count, 1)
        XCTAssertFalse(requests.contains { $0.method == "thread/list" })
        XCTAssertTrue(stillPreview, "仅收到局部更新、还没有线程状态推送时已触发 turn/start")
        XCTAssertFalse(store.isCachedPreviewSession(id))
        await store.sessionIndexDiskCachePersistTask?.value
    }
}
