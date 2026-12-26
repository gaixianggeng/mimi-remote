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
        await runtime.acknowledgeAppliedReplayBoundary(3, epoch: 1)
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
    }
}
