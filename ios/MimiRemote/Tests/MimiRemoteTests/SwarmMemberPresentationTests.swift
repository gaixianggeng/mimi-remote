import XCTest
@testable import MimiRemote

final class SwarmMemberPresentationTests: XCTestCase {
    func testExtractsSwarmMemberAttributionFromApprovalTexts() {
        XCTAssertEqual(
            SwarmMemberPresentation.memberLabel(
                from: "Agent requests command",
                "[Swarm @explorer] pwd"
            ),
            "@explorer"
        )
        XCTAssertEqual(
            SwarmMemberPresentation.memberLabel(from: "plain approval"),
            nil
        )
        XCTAssertEqual(
            SwarmMemberPresentation.firstAttribution(in: "[Swarm explorer] Run tests"),
            "@explorer"
        )
    }

    func testDisplayNamePrefersRealNameAndRejectsToolOrProvisionalID() {
        XCTAssertEqual(SwarmMemberPresentation.preferredNickname(nickname: "@coder", statusMessage: "@other busy"), "@coder")
        XCTAssertEqual(SwarmMemberPresentation.preferredNickname(nickname: "spawnAgent", statusMessage: "@other busy"), "@other")
        XCTAssertNil(SwarmMemberPresentation.firstAttribution(in: "echo [Swarm @other]"))
        XCTAssertEqual(SubagentStatusPresentation.collapseThreshold, 3)
    }

    private func member(_ status: String, dispatch: String = "start", source: String = "roster",
                        count: Int64 = 0, resultSource: String? = nil) throws -> SessionContextSubagent {
        var facts: CodexSubagentItemProjection.Object = [
            "nickname": .string("@worker"), "role": .string("review"), "task": .string("check changes"),
            "status": .string("completed"), "memberStatus": .string(status), "statusSource": .string(source),
            "activity": .string("inspect"), "activityStatus": .string("completed"), "dispatchItemId": .string(dispatch),
            "pendingApprovalCount": .int(count), "selected": .bool(true)
        ]
        if let resultSource {
            facts["resultSourceItemId"] = .string(resultSource)
            facts["result"] = .string("report")
        }
        let item: CodexSubagentItemProjection.Object = [
            "id": .string("turn:swarm-roster"), "type": .string("collabAgentToolCall"), "tool": .string("spawnAgent"),
            "status": .string("completed"), "senderThreadId": .string("main"),
            "receiverThreadIds": .array([.string("worker"), .string("main"), .string("swarm-pending:unknown")]),
            "agentsStates": .object(["worker": .object(facts)])
        ]
        let rows = CodexSubagentItemProjection.contextSubagents(from: item, parentThreadID: "main")
        XCTAssertEqual(rows.map(\.id), ["worker"])
        return try XCTUnwrap(rows.first)
    }

    func testStructuredStatusWinsOverToolAndLegacyStatus() throws {
        for status in [SubagentProductStatus.dispatched, .running, .parked, .stopped, .completed, .failed, .cancelled, .unknown] {
            let row = try member(status.rawValue)
            XCTAssertEqual(SubagentStatusPresentation.productStatus(for: row), status)
            XCTAssertEqual(row.nickname, "@worker")
            XCTAssertEqual(row.statusMessage, "inspect")
            XCTAssertEqual(row.assignment, "check changes")
            XCTAssertEqual(row.canAcceptDirectInput, false)
            XCTAssertEqual(row.swarm?.selected, false)
        }
        let finished = try member("completed", resultSource: "board")
        let roundTrip = try JSONDecoder().decode(SessionContextSubagent.self, from: JSONEncoder().encode(finished))
        XCTAssertEqual(roundTrip.swarm?.selected, true)
        XCTAssertEqual(roundTrip.swarm?.result, "report")
        var delayed = try member("unknown", source: "timeout")
        delayed.supplement(from: try member("running"))
        XCTAssertEqual(SubagentStatusPresentation.productStatus(for: delayed), .unconfirmed)
        var restart = try member("dispatched", dispatch: "start-2")
        restart.supplement(from: finished)
        XCTAssertEqual(SubagentStatusPresentation.productStatus(for: restart), .dispatched)
        XCTAssertNil(restart.swarm?.result)
        var same = try member("running", dispatch: "start-2")
        same.isHistory = true
        same.supplement(from: restart)
        XCTAssertEqual(same.priorExecutions.map(\.detail), ["report"])
        var old = try member("running")
        old.supplement(from: same)
        XCTAssertEqual(old.swarm?.dispatchID, "start-2")
        XCTAssertEqual(old.priorExecutions.map(\.status), [.completed])
    }

    @MainActor
    func testLatePagesCannotReopenOrFinishNewerWorkAndReconnectCanRefresh() throws {
        let store = SessionContextStore()
        func apply(_ value: SessionContextSubagent) {
            store.upsert(SessionContextSnapshot(sessionID: "main", subagents: [value]), fallbackSessionID: nil)
        }
        for (order, state) in [("running", "completed"), ("completed", "running")] {
            var newer = try member(order, dispatch: "new")
            newer.isHistory = true
            newer.historyPosition = MemberHistoryPosition(page: 0, turn: 2, offset: 20)
            apply(newer)
            for position in [MemberHistoryPosition(page: -1, turn: 8, offset: 100),
                             MemberHistoryPosition(page: 0, turn: 1, offset: 40),
                             MemberHistoryPosition(page: 0, turn: 2, offset: 0)] {
                var older = try member(state, dispatch: "old")
                older.isHistory = true
                older.historyPosition = position
                apply(older)
                XCTAssertEqual(store.context(for: "main")?.subagents.first?.status, order)
            }
            store.activate(profileID: "next")
        }
        apply(try member("running", dispatch: "current"))
        var done = try member("completed", dispatch: "current")
        done.isHistory = true
        apply(done)
        XCTAssertEqual(store.context(for: "main")?.subagents.first?.status, "running")
        store.clearLiveApprovals(parent: "main")
        apply(done)
        XCTAssertEqual(store.context(for: "main")?.subagents.first?.status, "completed")
        apply(try member("running", dispatch: "next"))
        apply(done)
        XCTAssertEqual(store.context(for: "main")?.subagents.first?.status, "running")
    }

    func testRosterIsNotPermissionAndOldCountsCannotReopenQueue() throws {
        var row = try member("parked", count: 2)
        XCTAssertEqual(row.pendingRequestCount, 2)
        XCTAssertEqual(SubagentStatusPresentation.productStatus(for: row), .awaitingApproval)
        XCTAssertNil(row.liveApprovals)
        row.isHistory = true
        XCTAssertEqual(row.pendingRequestCount, 0)
        row.isHistory = false
        row.liveApprovals = []
        XCTAssertEqual(SubagentStatusPresentation.productStatus(for: row), .parked)
    }
}

extension ConversationDataFlowTests {
    func testSwarmApprovalsKeepOriginalCoordinatorAndIndependentQueues() async throws {
        try await exerciseMemberApprovals(provider: "agy")
    }

    func testClaudeApprovalsKeepOriginalCoordinatorAndIndependentQueues() async throws {
        try await exerciseMemberApprovals(provider: "claude")
    }

    private func exerciseMemberApprovals(provider: String) async throws {
        let claude = provider == "claude"
        let project = AgentProject(id: "project", name: "Project", path: "/workspace")
        let transport = FakeCodexAppServerTransport()
        let channel = claude ? makeClaudeChannelMetadata(methods: ["initialize", "initialized"]) : CodexAppServerChannelMetadata(
            id: "agy", runtimeID: "agy", title: "Antigravity", provider: "google", type: "agy_acp",
            protocolName: "app_server_jsonrpc_stdio_v1",
            gatewayWSURL: "ws://127.0.0.1:7777/api/app-server/ws?runtime=agy",
            gatewayAvailable: true, managed: false, experimental: true, lifecycle: "resident", bridge: nil,
            methods: ["initialize", "initialized"], capabilities: ["history": true]
        )
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1", token: "test", runtimeProvider: provider,
            transportFactory: { transport },
            configProvider: { makeDirectAppServerConfig(project: project, allowedMethods: ["initialize", "initialized"], channels: [channel]) }
        )
        let opening = Task { try await runtime.ensureConnection() }
        let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initialize.id, result: #"{"userAgent":"fake-agy","platformFamily":"macos"}"#)
        let source = try await opening.value
        func handle(_ name: String) -> String { claude ? "subagent-" + name : name }
        func request(_ id: CodexAppServerRequestID, _ member: String?) -> CodexAppServerServerRequest {
            var params: CodexSubagentItemProjection.Object = [
                "threadId": .string("main"), "itemId": .string("shared"),
                "command": .string("[Swarm @text] echo"), "availableDecisions": .array([.string("accept"), .string("decline")])
            ]
            if let member {
                params["sourceKind"] = .string(claude ? "claude_agent" : "swarm_member")
                params[claude ? "claudeMemberId" : "swarmMemberId"] = .string(handle(member))
                params[claude ? "claudeMemberNickname" : "swarmMember"] = .string("@same")
            }
            return CodexAppServerServerRequest(id: id, method: "item/commandExecution/requestApproval", params: .object(params))
        }
        let stream = await runtime.attachEvents(sessionID: "main")
        await runtime.handle(request(.int(1), nil), from: source)
        for (id, member) in [(CodexAppServerRequestID.int(2), "a"), (.int(3), "a"), (.string("2"), "b")] {
            await runtime.handle(request(id, member), from: source)
        }
        let pending = await runtime.activeApprovalTickets
        XCTAssertEqual(pending.count, 3)
        let main = await runtime.pendingApproval(sessionID: "main", approvalID: "shared")
        XCTAssertEqual(main?.id, .int(1))
        let replay = await runtime.pendingInteractionEvents(sessionID: "main")
        XCTAssertEqual(replay.count, 1)
        let first = try XCTUnwrap(pending[CodexPendingRequestKey(sessionID: "main", rpcID: .int(2))])
        XCTAssertEqual(first.memberID, handle("a"))
        XCTAssertEqual(first.approval.owningSessionID, "main")
        XCTAssertEqual(first.approval.parentSessionID, "main")
        XCTAssertEqual(first.approval.availableDecisions, ["accept", "decline"])
        var forged = first
        forged.sourceMemberID = handle("b")
        do {
            try await runtime.respondToSubagentApproval(parent: "main", ticket: forged, decision: "accept")
            XCTFail("Wrong member")
        } catch CodexAppServerSessionRuntimeError.approvalNotFound { }
        try await runtime.respondToSubagentApproval(parent: "main", ticket: first, decision: "decline")
        let reply = try await waitForFakeAppServerResponse(transport, id: .int(2))
        XCTAssertEqual(reply.result, .object(["decision": .string("decline")]))
        await runtime.handle(CodexAppServerNotification(method: "serverRequest/resolved", params: .object([
            "threadId": .string("main"), "requestId": .int(2)
        ])))
        let remaining = await runtime.activeApprovalTickets
        XCTAssertEqual(remaining.values.compactMap(\.memberID).sorted(), [handle("a"), handle("b")])
        let after = await runtime.pendingApproval(sessionID: "main", approvalID: "shared")
        XCTAssertEqual(after?.id, .int(1))
        await runtime.retireConnection(source)
        await runtime.finishAttachedEventStreams(sessionID: "main")
        var snapshots: [String: [Int]] = [:]
        for await event in stream {
            if case .sessionContext(let context, _) = event,
               let row = context.subagents.first, let tickets = row.liveApprovals {
                snapshots[row.id, default: []].append(tickets.count)
            }
        }
        XCTAssertEqual(snapshots[handle("a")], [1, 2, 2, 1, 0])
        XCTAssertEqual(snapshots[handle("b")], [1, 0])
        let expired = await runtime.activeApprovalTickets
        XCTAssertTrue(expired.isEmpty)
    }

    func testSwarmMemberCannotFallThroughToAnUnrelatedRuntime() async throws {
        try await exerciseLocalMember(provider: "agy")
    }

    func testClaudeMemberHandleCannotOpenAnIndependentSession() async throws {
        try await exerciseLocalMember(provider: "claude")
    }

    private func exerciseLocalMember(provider: String) async throws {
        let project = makeProject(id: "project")
        let parent = makeSession(id: "main", projectID: project.id, title: "Main", status: "running",
                                 source: provider, runtimeProvider: provider)
        let client = MockSessionStoreClient(projects: [project], sessions: [parent], messagesResult: [])
        let app = makeIsolatedAppStore()
        app.token = "test-token"
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                                 clientFactory: { client }, webSocketFactory: { MockWebSocketClient() })
        await store.refreshAll(autoAttach: false)
        await store.selectSession(parent)
        let relation = SessionContextSubagent(id: "subagent-member", parentThreadID: parent.id)
        XCTAssertTrue(store.usesLocalMemberDetails(relation, parent: parent.id))
        let result = await store.prepareRelatedSession(relation, parentSessionID: parent.id)
        XCTAssertNil(result)
        XCTAssertFalse(client.requestedSessionIDs.contains(relation.id))
    }
}
