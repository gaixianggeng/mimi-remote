import XCTest
@testable import MimiRemote

@MainActor
final class DesktopHandoffRuntimeTests: XCTestCase {
    func testDesktopDiscoveryOnlyUsesTheAuthorizedAppServerPage() async throws {
        let script = DesktopRPCScript()
        let task = Task { try await script.runtime.desktopSessionsPage() }
        try await script.initialize()
        let request = try await script.reply("thread/list", #"{"data":[],"nextCursor":"more"}"#)
        let page = try await task.value
        XCTAssertEqual(request.params?["mimiAppServerOnly"], .bool(true))
        XCTAssertEqual(request.params?["limit"], .int(40))
        XCTAssertEqual(request.params?["archived"], .bool(false))
        XCTAssertTrue(page.hasMore)
        await script.assertReadOnly()
    }

    func testOlderGatewayDoesNotFallBackToObservingOtherSessions() async throws {
        let script = DesktopRPCScript(supportsAppServerOnly: false)
        do {
            _ = try await script.runtime.desktopSessionsPage()
            XCTFail("Missing read capability")
        } catch DesktopContinuationError.unavailable {}
        do {
            _ = try await script.runtime.desktopSnapshot(sessionID: "original")
            XCTFail("Missing read capability")
        } catch DesktopContinuationError.unavailable {}
        let sent = await script.transport.sentMessages()
        XCTAssertTrue(sent.isEmpty)
    }

    func testOlderGatewayCanCheckForkBoundaryUsingOnlyTheAlreadyOpenThread() async throws {
        let script = DesktopRPCScript(supportsAppServerOnly: false)
        // The regular conversation was opened before the user tapped Fork.
        let opened = Task { try await script.runtime.session(id: "original", afterSeq: nil) }
        try await script.initialize()
        try await script.read(appServerOnly: false)
        _ = try await opened.value

        let fork = Task { try await script.runtime.latestCompletedTurn(sessionID: "original") }
        try await script.reply("thread/turns/list", #"{"data":[{"id":"last","status":"completed"}]}"#)
        let boundary = try await fork.value
        XCTAssertEqual(boundary, "last")
        let reads = await script.methods().filter { $0 == "thread/read" }
        XCTAssertEqual(reads.count, 1)
    }

    func testForkBoundaryReadsInDescendingOrderAndSkipsPartialAndFailedTurns() async throws {
        let script = DesktopRPCScript()
        let task = Task { try await script.runtime.latestCompletedTurn(sessionID: "original") }
        try await script.initialize()
        try await script.read()
        let first = try await script.reply("thread/turns/list", #"""
        {"data":[{"id":"live","status":"interrupted","completedAt":null},{"id":"retry","status":"failed"}],"nextCursor":"older"}
        """#)
        XCTAssertEqual(first.params?["itemsView"], .string("summary"))
        XCTAssertEqual(first.params?["sortDirection"], .string("desc"))
        let next = try await script.reply("thread/turns/list", #"""
        {"data":[{"id":"boundary","status":"completed"},{"id":"before","status":"completed"}],"nextCursor":null}
        """#)
        XCTAssertEqual(next.params?["cursor"], .string("older"))
        let id = try await task.value
        XCTAssertEqual(id, "boundary")
        await script.assertReadOnly()
    }

    func testUnsupportedGatewayDoesNotSendDesktopControlRequest() async throws {
        let script = DesktopRPCScript()
        let response = try await script.runtime.desktopHandoff(.init(threadID: "original"))
        XCTAssertEqual(response.state, "unavailable")
        XCTAssertNil(response.confirmationID)
        let sent = await script.transport.sentMessages()
        XCTAssertTrue(sent.isEmpty)
    }

    func testPreviewDoesNotResumeGoalsOrInspectAnOldUnrelatedQueue() async throws {
        let script = DesktopRPCScript()
        let live = Task { try await script.runtime.desktopSnapshot(sessionID: "original") }
        try await script.initialize()
        try await script.read()
        try await script.turns(ended: "null")
        try await script.goal(active: true)
        let running = try await live.value
        XCTAssertNil(running?.interruptedAt)
        XCTAssertEqual(running?.goal, .active)
        let old = Task { try await script.runtime.desktopSnapshot(sessionID: "original", includeInterrupted: false) }
        try await script.read()
        try await script.turns()
        let oldResult = try await old.value
        XCTAssertNil(oldResult)
        let methods = await script.methods()
        XCTAssertEqual(methods.filter { $0 == "thread/read" }.count, 2)
        XCTAssertEqual(methods.filter { $0 == "thread/goal/get" }.count, 1)
        XCTAssertFalse(methods.contains("thread/queue/list"))
        await script.assertReadOnly()
    }

    func testMalformedTimestampNeverCountsAsAnInterruptedTurn() async throws {
        let script = DesktopRPCScript()
        let task = Task { try await script.runtime.desktopSnapshot(sessionID: "original") }
        try await script.initialize()
        try await script.read()
        try await script.reply("thread/turns/list", #"{"data":[{"id":"old","status":"interrupted"}]}"#)
        do {
            _ = try await task.value
            XCTFail("Missing completion evidence")
        } catch AgentAPIError.invalidResponse {}
        await script.assertReadOnly()
    }

    func testOnlyExplicitlyChosenQueueHeadStartsAndIsNeverReenqueued() async throws {
        let script = DesktopRPCScript()
        let snapshot = try await script.snapshot()
        XCTAssertEqual(snapshot.firstQueued?.preview, "什么进度")
        XCTAssertTrue(snapshot.canStartFirstQueued)
        let task = Task { try await script.runtime.resumeDesktopTurn(snapshot, action: .startQueued) { true } }
        try await script.preflight()
        try await script.resume()
        try await script.verifyResumed()
        let start = try await script.reply("thread/queue/start", #"{"turn":{"id":"new","status":"inProgress"}}"#)
        XCTAssertEqual(start.params, .object(["threadId": .string("original"), "queuedSubmissionId": .string("first")]))
        let result = try await task.value
        XCTAssertEqual(result, .started("new"))
        let methods = await script.methods()
        XCTAssertEqual(methods.filter { $0 == "thread/queue/start" }.count, 1)
        XCTAssertFalse(methods.contains("turn/start"))
        XCTAssertFalse(methods.contains("thread/queue/add"))
        XCTAssertFalse(methods.contains("thread/queue/remove"))
    }

    func testContinueTaskPreservesPermissionsAndDoesNotSubmitQueuedPrompt() async throws {
        let script = DesktopRPCScript()
        let snapshot = try await script.snapshot()
        let task = Task { try await script.runtime.resumeDesktopTurn(snapshot, action: .continueTask) { true } }
        try await script.preflight()
        try await script.resume()
        try await script.verifyResumed()
        let start = try await script.reply("turn/start", #"{"turn":{"id":"new","status":"completed"}}"#)
        XCTAssertEqual(start.params?["threadId"], .string("original"))
        XCTAssertEqual(start.params?["mimiPreserveThreadPermissions"], .bool(true))
        XCTAssertNil(start.params?["approvalPolicy"])
        XCTAssertNil(start.params?["sandboxPolicy"])
        XCTAssertNil(start.params?["collaborationMode"])
        XCTAssertEqual(start.params?["input"]?.arrayValue?.first?["text"], .string(L10n.text("ui.desktop_continue_prompt")))
        let result = try await task.value
        XCTAssertEqual(result, .finished)
        let methods = await script.methods()
        XCTAssertFalse(methods.contains("thread/queue/start"))
        XCTAssertFalse(methods.contains("thread/queue/add"))
        XCTAssertEqual(methods.filter { $0 == "thread/turns/list" }.count, 2)
    }

    func testLateRecoveryReceiptNeverClaimsAnotherTurnOrReportsAnInterruptionAsSuccess() async throws {
        for status in ["completed", "interrupted", "failed", "superseded"] {
            let script = DesktopRPCScript()
            let snapshot = try await script.snapshot()
            let task = Task { try await script.runtime.resumeDesktopTurn(snapshot, action: .continueTask) { true } }
            try await script.preflight()
            try await script.resume()
            try await script.verifyResumed()
            let request = try await waitForFakeAppServerRequest(script.transport, method: "turn/start")
            await script.runtime.handle(CodexAppServerNotification(method: "turn/completed", params: .object([
                "threadId": .string("original"),
                "turn": .object(["id": .string("mine"), "status": .string(status == "superseded" ? "completed" : status)])
            ])))
            if status == "superseded" {
                await script.runtime.handle(CodexAppServerNotification(method: "turn/started", params: .object([
                    "threadId": .string("original"),
                    "turn": .object(["id": .string("another"), "status": .string("inProgress")])
                ])))
            }
            transportResponse(script.transport, id: request.id, result: #"{"turn":{"id":"mine","status":"inProgress"}}"#)
            let result = try await task.value
            XCTAssertEqual(result, status == "completed" ? .finished : .unknown, status)
            let methods = await script.methods()
            XCTAssertEqual(methods.filter { $0 == "turn/start" }.count, 1)
        }
    }

    func testChangedQueueBeforeAndAfterResumeNeverStartsAnotherMessage() async throws {
        for beforeResume in [true, false] {
            let script = DesktopRPCScript()
            let snapshot = try await script.snapshot()
            let task = Task { try await script.runtime.resumeDesktopTurn(snapshot, action: .startQueued) { true } }
            try await script.preflight(head: beforeResume ? "replaced" : "first")
            if beforeResume {
                do {
                    _ = try await task.value
                    XCTFail("Expected stale selection")
                } catch DesktopContinuationError.stale {}
                await script.assertReadOnly()
            } else {
                try await script.resume()
                try await script.verifyResumed(head: "replaced")
                let result = try await task.value
                XCTAssertEqual(result, .unknown)
            }
            let methods = await script.methods()
            XCTAssertFalse(methods.contains("thread/queue/start"))
            XCTAssertFalse(methods.contains("turn/start"))
        }
    }

    func testActiveGoalResumesByItselfEvenWhenItHasAQueue() async throws {
        let script = DesktopRPCScript()
        let snapshot = try await script.snapshot(active: true)
        XCTAssertFalse(snapshot.canStartFirstQueued)
        let task = Task { try await script.runtime.resumeDesktopTurn(snapshot, action: .continueTask) { true } }
        try await script.preflight(active: true)
        try await script.resume()
        script.transport.enqueue(#"""
        {"method":"turn/started","params":{"threadId":"original","turn":{"id":"goal-turn","items":[],"status":"inProgress","error":null}}}
        """#)
        let result = try await task.value
        XCTAssertEqual(result, .started("goal-turn"))
        let methods = await script.methods()
        XCTAssertEqual(methods.filter { $0 == "thread/resume" }.count, 1)
        XCTAssertFalse(methods.contains("turn/start"))
        XCTAssertFalse(methods.contains("thread/queue/start"))
        XCTAssertFalse(methods.contains("thread/goal/set"))
    }

    func testInvalidatedHostBeforeResumeDoesNotClaimWriter() async throws {
        let script = DesktopRPCScript()
        let snapshot = try await script.snapshot()
        let task = Task { try await script.runtime.resumeDesktopTurn(snapshot, action: .continueTask) { false } }
        try await script.preflight()
        do {
            _ = try await task.value
            XCTFail("Expected old host to be rejected")
        } catch DesktopContinuationError.stale {}
        await script.assertReadOnly()
    }
}

@MainActor
private final class DesktopRPCScript {
    let transport = FakeCodexAppServerTransport()
    private let project = AgentProject(id: "mobile", name: "Mobile", path: "/tmp/mobile")
    private var offset = 0
    private let supportsAppServerOnly: Bool

    init(supportsAppServerOnly: Bool = true) {
        self.supportsAppServerOnly = supportsAppServerOnly
    }

    lazy var runtime: CodexAppServerSessionRuntime = {
        let transport = self.transport
        let project = self.project
        let channel = CodexAppServerChannelMetadata(
            id: "codex", runtimeID: "codex", title: "Codex", provider: "openai", type: "codex_app_server",
            protocolName: "app_server_jsonrpc_ws", gatewayWSURL: "ws://localhost/api/app-server/ws",
            gatewayAvailable: true, managed: true, experimental: nil, lifecycle: "local", bridge: nil,
            methods: nil, capabilities: supportsAppServerOnly ? ["app_server_only_reads_v1": true] : nil
        )
        return CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:8787", token: "fixture", transportFactory: { transport },
            configProvider: {
                makeDirectAppServerConfig(
                    project: project, allowedMethods: [
                        "initialize", "initialized", "thread/list", "thread/read", "thread/turns/list", "thread/items/list",
                        "thread/resume", "thread/fork", "thread/goal/get", "thread/goal/set", "thread/goal/clear",
                        "thread/queue/add", "thread/queue/list", "thread/queue/start", "thread/unsubscribe", "turn/start"
                    ], transport: "local", channels: [channel]
                )
            }
        )
    }()

    func methods() async -> [String] {
        await transport.sentMessages().compactMap { try? decodeAppServerRequest($0).method }
    }

    func assertReadOnly() async {
        let allowed = ["initialize", "thread/list", "thread/read", "thread/turns/list", "thread/goal/get", "thread/queue/list"]
        let sent = await methods()
        XCTAssertTrue(sent.allSatisfy(allowed.contains), "Unexpected request \(sent)")
    }

    @discardableResult
    func reply(_ method: String, _ value: String) async throws -> CodexAppServerRequest {
        let request = try await waitForFakeAppServerRequest(transport, method: method, after: offset)
        offset = await transport.sentMessages().count
        transportResponse(transport, id: request.id, result: value)
        return request
    }

    func initialize() async throws {
        try await reply("initialize", #"{"userAgent":"fake-codex","platformFamily":"macos"}"#)
    }

    private func thread(_ status: String) -> String {
        appServerThreadJSON(id: "original", cwd: project.path, source: "appServer", updatedAt: 100, statusType: status)
    }

    func read(_ status: String = "notLoaded", appServerOnly: Bool = true) async throws {
        let request = try await reply("thread/read", #"{"thread":\#(thread(status))}"#)
        XCTAssertEqual(request.params?["mimiAppServerOnly"], appServerOnly ? .bool(true) : nil)
    }

    func turns(ended: String = "100") async throws {
        try await reply("thread/turns/list", #"{"data":[{"id":"old","status":"interrupted","completedAt":\#(ended)}]}"#)
    }

    func goal(active: Bool = false) async throws {
        let goal = active ? #"{"threadId":"original","status":"active"}"# : "null"
        try await reply("thread/goal/get", #"{"goal":\#(goal)}"#)
    }

    private func queue(_ head: String) async throws {
        try await reply("thread/queue/list", #"""
        {"data":[{"id":"\#(head)","clientUserMessageId":"mobile","input":[{"type":"text","text":"什么进度"}]}]}
        """#)
    }

    func preflight(active: Bool = false, head: String = "first") async throws {
        try await read()
        try await turns()
        try await goal(active: active)
        try await queue(head)
    }

    func snapshot(active: Bool = false) async throws -> DesktopTurnSnapshot {
        let task = Task { try await runtime.desktopSnapshot(sessionID: "original") }
        try await initialize()
        try await preflight(active: active)
        let snapshot = try await task.value
        return try XCTUnwrap(snapshot)
    }

    func resume() async throws {
        let request = try await reply("thread/resume", #"""
        {"thread":\#(thread("idle")),"initialTurnsPage":{"data":[{"id":"old","status":"interrupted","completedAt":100}]}}
        """#)
        XCTAssertEqual(request.params?["threadId"], .string("original"))
        XCTAssertEqual(request.params?["mimiPreserveThreadPermissions"], .bool(true))
    }

    func verifyResumed(head: String = "first") async throws {
        try await read("idle")
        try await goal()
        try await queue(head)
    }
}
