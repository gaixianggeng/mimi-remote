import XCTest
@testable import MimiRemote

private actor ConnectionWaiterCompletionProbe {
    private(set) var completed = false
    func markCompleted() { completed = true }
}

private actor CancelBeforeWriteGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isWaiting = false

    func wait() async {
        isWaiting = true
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

/// 握手正常、但在指定方法写出时抛出凭证失效错误，用于验证"结果未知"包装不会吞掉凭证结论。
private final class CredentialRejectingTransport: CodexAppServerTransport {
    private let inner: FakeCodexAppServerTransport
    private let rejectingMethod: String

    init(inner: FakeCodexAppServerTransport, rejectingMethod: String) {
        self.inner = inner
        self.rejectingMethod = rejectingMethod
    }

    func connect(url: URL, token: String) async throws {
        try await inner.connect(url: url, token: token)
    }

    func send(_ text: String) async throws {
        if let request = try? decodeAppServerRequest(text), request.method == rejectingMethod {
            throw AgentAPIError.credentialsInvalid(status: 401, credentialFingerprint: "stale-token")
        }
        try await inner.send(text)
    }

    func receive() async throws -> String? {
        try await inner.receive()
    }

    func close() async {
        await inner.close()
    }
}

final class CodexAppServerConnectionReliabilityTests: XCTestCase {
    func testFullConfigurationRetriesAfterJoiningFailedForegroundDiscovery() async throws {
        let errors: [Error] = [
            AgentAPIError.server(status: 404, message: "unknown query"),
            URLError(.timedOut)
        ]
        for error in errors {
            let full = foregroundConfig(full: true)
            let fullProvider = SequencedDirectConfigProvider([full])
            let preferredGate = PreparedConnectionGate()
            let codex = CodexAppServerSessionRuntime(
                endpoint: "http://127.0.0.1:7777", token: "token", configProvider: { try await fullProvider.next() }
            )
            let claude = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:7777", token: "token")
            let bundle = AppServerRuntimeBundle(
                codexRuntime: codex,
                claudeRuntime: claude,
                foregroundConfigProvider: {
                    await preferredGate.wait()
                    throw error
                }
            )
            let prepared = Task { try await bundle.prepareForegroundRuntime() }
            await preferredGate.waitUntilStarted()
            let fullRead = Task { try await bundle.readConfiguration() }

            // Give the full caller a chance to join the in-flight preferred query while it is gated.
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual(fullProvider.callCount, 0)
            await preferredGate.release()

            if case .success = await prepared.result { XCTFail("Preferred preparation unexpectedly succeeded") }
            let snapshot = try await fullRead.value
            XCTAssertNil(snapshot.configScope)
            XCTAssertEqual(snapshot.channels.map(\.id), ["codex", "claude"])
            XCTAssertEqual(fullProvider.callCount, 1)
        }
    }

    func testInvalidatedRuntimeDoesNotReceiveLateFullSnapshot() async {
        let full = foregroundConfig(full: true)
        let gate = PreparedConnectionGate()
        let codex = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:7777",
            token: "token",
            configProvider: {
                await gate.wait()
                return full
            }
        )
        let claude = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:7777", token: "token")
        let bundle = AppServerRuntimeBundle(codexRuntime: codex, claudeRuntime: claude)
        let read = Task { try await bundle.readConfiguration() }
        await gate.waitUntilStarted()
        await claude.invalidateConfigSnapshot()
        await gate.release()

        guard case .failure(let error) = await read.result else {
            return XCTFail("An invalidated response must not be published")
        }
        XCTAssertTrue(error is CancellationError)
        let codexSnapshot = await codex.configSnapshot()
        let claudeSnapshot = await claude.configSnapshot()
        XCTAssertNil(codexSnapshot)
        XCTAssertNil(claudeSnapshot)
    }

    func testForegroundPreferredScopeDoesNotReplaceFullConfigAndAcceptsLegacyFullResponse() async throws {
        let full = foregroundConfig(full: true)
        for preferredResponseIsFull in [false, true] {
            let preferred = foregroundConfig(full: preferredResponseIsFull)
            let fullProvider = SequencedDirectConfigProvider([full])
            let pool = FakeCodexAppServerTransportPool()
            let codex = CodexAppServerSessionRuntime(
                endpoint: "http://127.0.0.1:7777", token: "token",
                transportFactory: { pool.make() }, configProvider: { try await fullProvider.next() }
            )
            let claude = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:7777", token: "token")
            let bundle = AppServerRuntimeBundle(
                codexRuntime: codex, claudeRuntime: claude, foregroundConfigProvider: { preferred }
            )
            let provider = try await bundle.prepareForegroundRuntime()
            XCTAssertEqual(provider, "codex")
            XCTAssertNil(pool.transport(at: 0), "Config discovery must not start a WebSocket")
            let connection = Task { try await codex.ensureConnection() }
            let transport = try await waitForFakeAppServerTransport(in: pool, index: 0)
            let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
            transportResponse(transport, id: initialize.id, result: #"{"userAgent":"fake"}"#)
            _ = try await connection.value
            XCTAssertNil(pool.transport(at: 1))
            XCTAssertEqual(fullProvider.callCount, 0)
            let claudeBeforeFullRead = await claude.configSnapshot()
            XCTAssertEqual(claudeBeforeFullRead != nil, preferredResponseIsFull)

            let snapshot = try await bundle.currentConfiguration()
            XCTAssertNil(snapshot.configScope)
            XCTAssertEqual(snapshot.channels.map(\.id), ["codex", "claude"])
            XCTAssertEqual(fullProvider.callCount, preferredResponseIsFull ? 0 : 1)
            await bundle.shutdownForHostSwitch()
        }
    }

    func testLateForegroundScopeDoesNotOverwriteFullConfigurationFromRuntime() async throws {
        let full = foregroundConfig(full: true)
        let preferred = foregroundConfig(full: false)
        let preferredGate = PreparedConnectionGate()
        let codex = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:7777", token: "token", configProvider: { full }
        )
        let claude = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:7777", token: "token")
        let bundle = AppServerRuntimeBundle(
            codexRuntime: codex,
            claudeRuntime: claude,
            foregroundConfigProvider: {
                await preferredGate.wait()
                return preferred
            }
        )
        let prepared = Task { try await bundle.prepareForegroundRuntime() }
        await preferredGate.waitUntilStarted()
        _ = try await codex.ensureConfig()
        await preferredGate.release()
        _ = try await prepared.value

        let snapshot = await codex.configSnapshot()
        XCTAssertNil(snapshot?.configScope)
        XCTAssertEqual(snapshot?.channels.map(\.id), ["codex", "claude"])
        await bundle.shutdownForHostSwitch()
    }

    func testRetiredBundleRejectsPendingAndLateForegroundConfiguration() async throws {
        let preferred = foregroundConfig(full: false)
        let preferredGate = PreparedConnectionGate()
        let pool = FakeCodexAppServerTransportPool()
        let codex = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:7777", token: "token",
            transportFactory: { pool.make() }, configProvider: { preferred }
        )
        let claude = CodexAppServerSessionRuntime(endpoint: "http://127.0.0.1:7777", token: "token")
        let bundle = AppServerRuntimeBundle(
            codexRuntime: codex,
            claudeRuntime: claude,
            foregroundConfigProvider: {
                await preferredGate.wait()
                return preferred
            }
        )
        let prepared = Task { try await bundle.prepareForegroundRuntime() }
        await preferredGate.waitUntilStarted()
        await bundle.shutdownForHostSwitch()
        await preferredGate.release()

        guard case .failure(let error) = await prepared.result else {
            return XCTFail("Late config must not survive retirement")
        }
        XCTAssertTrue(error is CancellationError)
        let snapshot = await codex.configSnapshot()
        XCTAssertNil(snapshot)
        do {
            _ = try await codex.ensureConnection()
            XCTFail("A retired runtime must not open a new connection")
        } catch is CancellationError {}
        XCTAssertNil(pool.transport(at: 0))
    }

    func testHostActivationFinishesHandshakeWhileFullRuntimeDiscoveryIsStillPending() async throws {
        let full = foregroundConfig(full: true)
        let (pending, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let pool = FakeCodexAppServerTransportPool()
        let discovering = expectation(description: "started full discovery")
        let activated = expectation(description: "ready before secondary channels")
        let bundle = AppServerRuntimeBundle(
            endpoint: "http://localhost:7777", token: "fixture", preparedConfig: foregroundConfig(full: false),
            configProvider: {
                discovering.fulfill()
                for await _ in pending { break }
                return full
            },
            transportFactory: { pool.make() }
        )
        let other = try bundle.runtime(for: "agy")
        let partial = await other.configSnapshot()
        XCTAssertNil(partial)
        let activation = Task {
            let message = try await bundle.prepareForHostActivation(handshakeTimeout: 2)
            activated.fulfill()
            return message
        }
        let server = try await waitForFakeAppServerTransport(in: pool, index: 0)
        let request = try await waitForFakeAppServerRequest(server, method: "initialize")
        transportResponse(server, id: request.id, result: #"{"userAgent":"synthetic"}"#)
        await fulfillment(of: [activated, discovering], timeout: 2)
        gate.finish()
        let warning = try await activation.value
        XCTAssertNil(warning)
        let snapshot = try await bundle.currentConfiguration()
        XCTAssertNil(snapshot.configScope)
        XCTAssertEqual(snapshot.channels.map(\.id), ["codex", "claude"])
        await bundle.shutdownForHostSwitch()
    }

    private func foregroundConfig(full: Bool) -> CodexAppServerConfigResponse {
        let project = AgentProject(id: "foreground", name: "Foreground", path: "/tmp/foreground")
        let baseline = makeDirectAppServerConfig(project: project)
        return CodexAppServerConfigResponse(
            gatewayWSURL: baseline.gatewayWSURL,
            runtime: baseline.runtime,
            channels: full ? [makeCodexChannelMetadata(), makeClaudeChannelMetadata()] : [makeCodexChannelMetadata()],
            projects: baseline.projects,
            policy: baseline.policy,
            configScope: full ? nil : "codex"
        )
    }

    func testCancellingOneConnectionWaiterDoesNotCancelSharedCandidate() async throws {
        let project = AgentProject(id: "reliability", name: "Reliability", path: "/tmp/reliability")
        let pool = FakeCodexAppServerTransportPool()
        let runtime = CodexAppServerSessionRuntime(
            endpoint: "http://127.0.0.1:7777",
            token: "token",
            transportFactory: { pool.make() },
            requestTimeout: 2,
            configProvider: { makeDirectAppServerConfig(project: project) }
        )

        let first = Task { try await runtime.ensureConnection() }
        let transport = try await waitForFakeAppServerTransport(in: pool, index: 0)
        _ = try await waitForFakeAppServerMessages(transport, count: 1)
        let second = Task { try await runtime.ensureConnection() }
        try await Task.sleep(nanoseconds: 20_000_000)
        first.cancel()

        let completionProbe = ConnectionWaiterCompletionProbe()
        let cancelledWaiter = Task {
            defer { Task { await completionProbe.markCompleted() } }
            return try await first.value
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        let didCompleteCancellation = await completionProbe.completed
        let closeCountBeforeInitialize = await transport.closeCallCount()
        XCTAssertTrue(didCompleteCancellation, "cancelled waiter must return before initialize completes")
        XCTAssertEqual(closeCountBeforeInitialize, 0, "another waiter still owns the candidate")
        XCTAssertNil(pool.transport(at: 1), "single-flight must create only one transport")

        let initialize = try decodeAppServerRequest((await transport.sentMessages())[0])
        transport.enqueue(#"{"id":\#(try jsonFragment(for: initialize.id)),"result":{}}"#)
        _ = try await second.value
        do {
            _ = try await cancelledWaiter.value
            XCTFail("Expected the cancelled waiter to stop")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Unexpected cancellation error: \(error)")
        }
        await runtime.cancelConnectionAttempt()
    }

    func testNullIDUpstreamErrorRetiresConnectionAndPreservesReason() async throws {
        let transport = FakeCodexAppServerTransport()
        let connection = CodexAppServerConnection(transport: transport, requestTimeout: 2)
        try await connectFakeAppServer(connection, transport: transport)

        let requestTask = Task {
            try await connection.send(CodexAppServerRequestSpec(method: "thread/list"))
        }
        _ = try await waitForFakeAppServerMessages(transport, count: 3)
        transport.enqueue(#"{"id":null,"error":{"code":-32098,"message":"upstream unavailable","data":{"reason":"codex_upstream_unavailable"}}}"#)

        do {
            _ = try await requestTask.value
            XCTFail("Expected uncertain request outcome")
        } catch CodexAppServerConnectionError.outcomeUnknown(let method, _, let cause) {
            XCTAssertEqual(method, "thread/list")
            XCTAssertTrue(cause.contains(L10n.text("ui.codex_upstream_unavailable")))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let isReady = await connection.isReadyForRequests()
        let closeCallCount = await transport.closeCallCount()
        XCTAssertFalse(isReady)
        XCTAssertGreaterThanOrEqual(closeCallCount, 1)
    }

    func testCancellationAfterWriteStartedReturnsOutcomeUnknownAndIgnoresLateResponse() async throws {
        let transport = FakeCodexAppServerTransport()
        let connection = CodexAppServerConnection(transport: transport, requestTimeout: 2)
        try await connectFakeAppServer(connection, transport: transport)

        let task = Task {
            try await connection.send(CodexAppServerRequestSpec(method: "turn/steer"))
        }
        let messages = try await waitForFakeAppServerMessages(transport, count: 3)
        let request = try decodeAppServerRequest(messages[2])
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected uncertain request outcome")
        } catch CodexAppServerConnectionError.outcomeUnknown(let method, let id, _) {
            XCTAssertEqual(method, "turn/steer")
            XCTAssertEqual(id, request.id)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        transport.enqueue(#"{"id":\#(try jsonFragment(for: request.id)),"result":{}}"#)
        try await Task.sleep(nanoseconds: 20_000_000)
        let isReady = await connection.isReadyForRequests()
        let sentCount = await transport.sentMessages().count
        XCTAssertTrue(isReady)
        XCTAssertEqual(sentCount, 3)
        await connection.disconnect()
    }

    func testCancellationBeforeWriteDoesNotSendRequest() async throws {
        let transport = FakeCodexAppServerTransport()
        let connection = CodexAppServerConnection(transport: transport, requestTimeout: 2)
        try await connectFakeAppServer(connection, transport: transport)

        let gate = CancelBeforeWriteGate()
        let task = Task {
            await gate.wait()
            return try await connection.send(CodexAppServerRequestSpec(method: "turn/steer"))
        }
        while !(await gate.isWaiting) {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        task.cancel()
        await gate.release()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation before write")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let sentCount = await transport.sentMessages().count
        XCTAssertEqual(sentCount, 2, "cancelled request must not reach the wire")
        await connection.disconnect()
    }

    func testCredentialRejectionAfterWriteStartedKeepsCredentialOutcome() async throws {
        let inner = FakeCodexAppServerTransport()
        let transport = CredentialRejectingTransport(inner: inner, rejectingMethod: "turn/steer")
        let connection = CodexAppServerConnection(transport: transport, requestTimeout: 2)
        try await connectFakeAppServer(connection, transport: inner)

        do {
            _ = try await connection.send(CodexAppServerRequestSpec(method: "turn/steer"))
            XCTFail("Expected credential rejection")
        } catch {
            // 凭证被拒必须保持可识别，否则上层会把过期 token 当成可重试的网关故障。
            // isRetryableGatewayInitializationError 正是按这个谓词放行重试，
            // 所以保住它就等于保住"过期 token 不进重试路径"。
            XCTAssertTrue(
                isCredentialInvalidatingError(error),
                "凭证失效不能被 outcomeUnknown 吞掉：\(error)"
            )
            XCTAssertEqual(
                credentialFingerprintRejectedByError(error),
                "stale-token",
                "被拒指纹必须一起保留，否则无法定位该作废哪份凭据"
            )
        }
        await connection.disconnect()
    }
}
