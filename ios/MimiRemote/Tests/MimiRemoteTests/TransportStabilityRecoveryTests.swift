import Foundation
import XCTest
@testable import MimiRemote

@MainActor
final class TransportStabilityRecoveryTests: XCTestCase {

    // MARK: - 1. Main WebSocket Client Ping Keepalive & Read-Only RPC Timeout Self-Check

    func testIdleHeartbeatEvictsZombieConnectionWhenPingFails() async throws {
        let spy = PingSpyCodexAppServerTransport(pingHandler: { _ in
            throw URLError(.timedOut)
        })
        let connection = CodexAppServerConnection(
            transport: spy,
            requestTimeout: 2,
            heartbeatInterval: 0.08,
            pingTimeout: 0.05
        )
        let notifications = await connection.notifications()
        let streamEnded = expectation(description: "心跳失败后通知流必须结束以驱动上层重连")
        let drainTask = Task {
            for await _ in notifications {}
            streamEnded.fulfill()
        }
        defer { drainTask.cancel() }

        try await connectFakeAppServer(connection, transport: spy.inner)
        let initiallyReady = await connection.isReadyForRequests()
        XCTAssertTrue(initiallyReady)

        try await waitUntil(timeout: 2) {
            !(await connection.isReadyForRequests())
        }
        await fulfillment(of: [streamEnded], timeout: 2)

        let pingCount = await spy.pingCallCount()
        let closeCount = await spy.inner.closeCallCount()
        XCTAssertGreaterThanOrEqual(pingCount, 1)
        XCTAssertGreaterThanOrEqual(closeCount, 1)
    }

    func testIdleHeartbeatPreservesHealthyConnectionOnPongAndSuppressesWhileActive() async throws {
        let spy = PingSpyCodexAppServerTransport(pingHandler: { _ in })
        let connection = CodexAppServerConnection(
            transport: spy,
            requestTimeout: 2,
            heartbeatInterval: 0.12,
            pingTimeout: 0.05
        )
        try await connectFakeAppServer(connection, transport: spy.inner)

        // 持续有入站通知时，空闲计时不断重置，不应发出多余 Ping。
        for _ in 0..<3 {
            try await Task.sleep(nanoseconds: 55_000_000)
            spy.inner.enqueue(#"{"method":"thread/updated","params":{}}"#)
        }
        let pingsWhileActive = await spy.pingCallCount()
        XCTAssertEqual(pingsWhileActive, 0, "入站活跃期内不应产生多余空闲心跳")

        // 静默超过 heartbeatInterval 后应发出 Ping，且 Pong 成功后保持连接健康。
        try await waitUntil(timeout: 2) {
            await spy.pingCallCount() >= 1
        }
        let stillReady = await connection.isReadyForRequests()
        let closeCount = await spy.inner.closeCallCount()
        XCTAssertTrue(stillReady)
        XCTAssertEqual(closeCount, 0)
        await connection.disconnect()
    }

    func testMissedPongGraceIsBoundedByFirstPendingWriteWithoutBusyRetry() {
        let start = ContinuousClock.Instant.now
        var grace = CodexAppServerFrameGrace()
        let interval = Duration.seconds(25)
        XCTAssertFalse(grace.protectsPendingFrame(oldestWrite: nil, now: start))
        XCTAssertEqual(grace.retryDelay(interval: interval, now: start), .zero)
        let firstTimeout = start.advanced(by: .seconds(30))
        XCTAssertTrue(grace.protectsPendingFrame(oldestWrite: start, now: firstTimeout))
        XCTAssertEqual(grace.retryDelay(interval: interval, now: firstTimeout), interval)
        let laterWrite = start.advanced(by: .seconds(60))
        XCTAssertTrue(grace.protectsPendingFrame(oldestWrite: laterWrite, now: laterWrite))
        XCTAssertEqual(grace.retryDelay(interval: interval, now: laterWrite), .seconds(15))
        let limit = start.advanced(by: .seconds(75))
        XCTAssertFalse(grace.protectsPendingFrame(oldestWrite: laterWrite, now: limit))
        XCTAssertEqual(grace.retryDelay(interval: interval, now: limit), .zero)
    }

    func testHeartbeatTimeoutDoesNotInterruptPendingHistoryFrame() async throws {
        let release = AsyncGate()
        let spy = PingSpyCodexAppServerTransport { _ in
            await release.wait()
            throw URLError(.timedOut)
        }
        let connection = CodexAppServerConnection(transport: spy, heartbeatInterval: 0.08, pingTimeout: 0.05)
        try await connectFakeAppServer(connection, transport: spy.inner)
        let history = Task { try await connection.send(.init(method: "thread/turns/list"), timeout: 60) }
        let request = try await waitForFakeAppServerRequest(spy.inner, method: "thread/turns/list")
        await release.releaseAll()
        try await waitUntil {
            if await spy.pingCallCount() >= 2 { return true }
            return !(await connection.isReadyForRequests())
        }
        guard await connection.isReadyForRequests() else {
            return XCTFail("空闲心跳超时不应中断在途历史页")
        }
        transportResponse(spy.inner, id: request.id, result: #"{"data":[]}"#)
        let page = try await history.value
        XCTAssertNotNil(page)
        let closeCount = await spy.inner.closeCallCount()
        XCTAssertEqual(closeCount, 0)
        await connection.disconnect()
    }

    func testProbeRechecksNewRequestOnTimeoutAndCancellationRemovesProtection() async throws {
        let release = AsyncGate()
        let spy = PingSpyCodexAppServerTransport { _ in
            await release.wait()
            throw URLError(.timedOut)
        }
        let connection = CodexAppServerConnection(transport: spy, heartbeatInterval: nil)
        try await connectFakeAppServer(connection, transport: spy.inner)
        let probe = Task { await connection.checkLiveness(timeout: 0.2) }
        try await waitUntil { await spy.pingCallCount() == 1 }
        let history = Task { try await connection.send(.init(method: "thread/read"), timeout: 60) }
        _ = try await waitForFakeAppServerRequest(spy.inner, method: "thread/read")
        await release.releaseAll()
        let verified = await probe.value
        XCTAssertFalse(verified, "没有 Pong 不得把连接当作已验证")
        let ready = await connection.isReadyForRequests()
        XCTAssertTrue(ready, "探测途中发出的新请求可能正在收大帧")
        history.cancel()
        do {
            _ = try await history.value
            XCTFail("已发送的请求取消后应保留结果未知语义")
        } catch CodexAppServerConnectionError.outcomeUnknown(_, _, let cause) {
            XCTAssertEqual(cause, L10n.text("ui.request_cancelled_after_sending"))
        }
        _ = await connection.checkLiveness(timeout: 0.2)
        let stillReady = await connection.isReadyForRequests()
        XCTAssertFalse(stillReady, "已取消的请求不应继续保护死连接")
        let timeouts = await spy.recordedPingTimeouts()
        XCTAssertEqual(timeouts, [0.2, 0.2])
    }

    func testHistoryCompletesDuringPingBeforeDelayedTimeout() async throws {
        let release = AsyncGate()
        let spy = PingSpyCodexAppServerTransport { _ in
            await release.wait()
            throw URLError(.timedOut)
        }
        let connection = CodexAppServerConnection(transport: spy, heartbeatInterval: nil)
        try await connectFakeAppServer(connection, transport: spy.inner)
        let history = Task { try await connection.send(.init(method: "thread/read"), timeout: 60) }
        let request = try await waitForFakeAppServerRequest(spy.inner, method: "thread/read")
        let probe = Task { await connection.checkLiveness() }
        try await waitUntil { await spy.pingCallCount() == 1 }
        transportResponse(spy.inner, id: request.id, result: #"{"thread":{}}"#)
        let delivered = try await history.value
        XCTAssertNotNil(delivered)
        await release.releaseAll()
        let verified = await probe.value
        XCTAssertFalse(verified, "完整响应不是该次 Ping 的 Pong")
        let ready = await connection.isReadyForRequests()
        XCTAssertTrue(ready, "晚到的探测超时不应误杀刚完整收到历史页的连接")
        _ = await connection.checkLiveness()
        let stillReady = await connection.isReadyForRequests()
        XCTAssertFalse(stillReady, "后续没有新活动和在途请求时仍须淘汰死连接")
    }

    func testDefinitivePingFailureEvictsEvenWithPendingHistory() async throws {
        let spy = PingSpyCodexAppServerTransport { _ in throw URLError(.networkConnectionLost) }
        let connection = CodexAppServerConnection(transport: spy, heartbeatInterval: nil)
        try await connectFakeAppServer(connection, transport: spy.inner)
        let history = Task { try await connection.send(.init(method: "thread/read"), timeout: 60) }
        _ = try await waitForFakeAppServerRequest(spy.inner, method: "thread/read")
        _ = await connection.checkLiveness()
        let ready = await connection.isReadyForRequests()
        XCTAssertFalse(ready, "明确断链不能按等待大帧处理")
        history.cancel()
        _ = await history.result
    }

    func testReadOnlyTimeoutDoesNotEvictConcurrentHistoryRequest() async throws {
        let spy = PingSpyCodexAppServerTransport { _ in throw URLError(.timedOut) }
        let connection = CodexAppServerConnection(transport: spy, heartbeatInterval: nil)
        try await connectFakeAppServer(connection, transport: spy.inner)
        let history = Task { try await connection.send(.init(method: "thread/read"), timeout: 60) }
        let request = try await waitForFakeAppServerRequest(spy.inner, method: "thread/read")
        do {
            _ = try await connection.send(.init(method: "model/list"), timeout: 0.1)
            XCTFail("短请求仍应遵守调用方超时")
        } catch CodexAppServerConnectionError.outcomeUnknown(let method, _, _) {
            XCTAssertEqual(method, "model/list")
        }
        try await waitUntil { await spy.pingCallCount() >= 1 }
        _ = await connection.checkLiveness()
        guard await connection.isReadyForRequests() else {
            return XCTFail("另一只读请求超时不应中断在途历史页")
        }
        transportResponse(spy.inner, id: request.id, result: #"{"thread":{}}"#)
        let result = try await history.value
        XCTAssertNotNil(result)
        await connection.disconnect()
    }

    func testReadOnlyRPCTimeoutEvictsDeadSocketWhenLivenessProbeFails() async throws {
        let readOnlyMethods = [
            "thread/list",
            "thread/read",
            "model/list",
            "skills/list",
            "thread/turns/list",
            "thread/items/list"
        ]

        for method in readOnlyMethods {
            let spy = PingSpyCodexAppServerTransport(pingHandler: { _ in
                throw URLError(.timedOut)
            })
            let connection = CodexAppServerConnection(
                transport: spy,
                requestTimeout: 0.12,
                heartbeatInterval: nil,
                pingTimeout: 0.5,
                readOnlyTimeoutProbeTimeout: 0.08
            )
            try await connectFakeAppServer(connection, transport: spy.inner)

            do {
                _ = try await connection.send(CodexAppServerRequestSpec(method: method))
                XCTFail("\(method) 应按既有超时契约抛出错误")
            } catch CodexAppServerConnectionError.outcomeUnknown(let timedOutMethod, _, let cause) {
                XCTAssertEqual(timedOutMethod, method)
                XCTAssertEqual(cause, L10n.text("ui.request_timed_out_after_sending"))
            } catch CodexAppServerConnectionError.timeout(let timedOutMethod, _) {
                XCTAssertEqual(timedOutMethod, method)
            } catch {
                XCTFail("\(method) 抛出了非预期错误：\(error)")
            }

            try await waitUntil(timeout: 2) {
                // 探活失败先标记断开，再由独立任务关闭连接。
                guard !(await connection.isReadyForRequests()) else { return false }
                return await spy.inner.closeCallCount() >= 1
            }
            let pingTimeouts = await spy.recordedPingTimeouts()
            let closeCount = await spy.inner.closeCallCount()
            XCTAssertEqual(pingTimeouts.count, 1, "\(method) 超时应立即触发一次有界探活")
            XCTAssertEqual(pingTimeouts.first ?? 0, 0.08, accuracy: 0.001)
            XCTAssertGreaterThanOrEqual(closeCount, 1, "\(method) 探活失败后应立即关闭死连接")
        }
    }

    func testReadOnlyRPCTimeoutPreservesSlowButAliveConnectionWhenPingSucceeds() async throws {
        let spy = PingSpyCodexAppServerTransport(pingHandler: { _ in })
        let connection = CodexAppServerConnection(
            transport: spy,
            requestTimeout: 0.12,
            heartbeatInterval: nil,
            readOnlyTimeoutProbeTimeout: 0.1
        )
        try await connectFakeAppServer(connection, transport: spy.inner)

        do {
            _ = try await connection.send(CodexAppServerRequestSpec(method: "thread/list"))
            XCTFail("慢请求仍应向调用方返回超时错误")
        } catch CodexAppServerConnectionError.outcomeUnknown(let method, _, _) {
            XCTAssertEqual(method, "thread/list")
        } catch {
            XCTFail("非预期错误：\(error)")
        }

        try await waitUntil(timeout: 2) {
            await spy.pingCallCount() == 1
        }
        try await Task.sleep(nanoseconds: 50_000_000)

        let stillReady = await connection.isReadyForRequests()
        let closeCount = await spy.inner.closeCallCount()
        XCTAssertTrue(stillReady, "Ping 成功说明链路仍存活，不得误杀慢响应连接")
        XCTAssertEqual(closeCount, 0)
        await connection.disconnect()
    }

    func testMutatingRPCTimeoutDoesNotTriggerLivenessProbe() async throws {
        let spy = PingSpyCodexAppServerTransport(pingHandler: { _ in
            throw URLError(.timedOut)
        })
        let connection = CodexAppServerConnection(
            transport: spy,
            requestTimeout: 0.12,
            heartbeatInterval: nil,
            readOnlyTimeoutProbeTimeout: 0.08
        )
        try await connectFakeAppServer(connection, transport: spy.inner)

        do {
            _ = try await connection.send(CodexAppServerRequestSpec(method: "turn/start"))
            XCTFail("turn/start 应返回超时后的 outcomeUnknown")
        } catch CodexAppServerConnectionError.outcomeUnknown(let method, _, _) {
            XCTAssertEqual(method, "turn/start")
        } catch {
            XCTFail("非预期错误：\(error)")
        }

        try await Task.sleep(nanoseconds: 120_000_000)
        let pingCount = await spy.pingCallCount()
        let stillReady = await connection.isReadyForRequests()
        XCTAssertEqual(pingCount, 0, "写操作超时不应触发只读 RPC 探活淘汰路径")
        XCTAssertTrue(stillReady)
        await connection.disconnect()
    }

    func testSingleFlightLivenessProbeCoalescesConcurrentChecksAndAllowsSequentialProbes() async throws {
        let gate = AsyncGate()
        let spy = PingSpyCodexAppServerTransport(pingHandler: { _ in
            await gate.wait()
        })
        let connection = CodexAppServerConnection(
            transport: spy,
            requestTimeout: 2,
            heartbeatInterval: nil,
            pingTimeout: 1
        )
        try await connectFakeAppServer(connection, transport: spy.inner)

        let first = Task { await connection.checkLiveness(timeout: 1) }
        let second = Task { await connection.checkLiveness(timeout: 1) }
        try await waitUntil(timeout: 2) {
            await spy.pingCallCount() == 1
        }
        await gate.releaseAll()
        let firstAlive = await first.value
        let secondAlive = await second.value
        XCTAssertTrue(firstAlive)
        XCTAssertTrue(secondAlive)
        let coalescedCount = await spy.pingCallCount()
        XCTAssertEqual(coalescedCount, 1, "并发探活必须 single-flight 合并为一次 Ping")

        // 第一轮探活结束后，新一轮探活仍能正常发起并保持独立 single-flight 句柄。
        await gate.reset()
        let third = Task { await connection.checkLiveness(timeout: 1) }
        let fourth = Task { await connection.checkLiveness(timeout: 1) }
        try await waitUntil(timeout: 2) {
            await spy.pingCallCount() == 2
        }
        await gate.releaseAll()
        let thirdAlive = await third.value
        let fourthAlive = await fourth.value
        XCTAssertTrue(thirdAlive)
        XCTAssertTrue(fourthAlive)
        let secondRoundCount = await spy.pingCallCount()
        XCTAssertEqual(secondRoundCount, 2)
        await connection.disconnect()
    }

    // MARK: - 2. NWPath Interface / VPN Signature Change Awareness & Debouncing

    func testNetworkPathSignatureChangeDebouncesAndRecoversTailcatSocketAndSessions() async throws {
        let suiteName = "TransportStability.NWPath.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let profile = ConnectionProfile(
            id: "mac-nwpath",
            displayName: "NWPath Mac",
            endpoint: "http://127.0.0.1:8787",
            lastSuccessfulAt: nil,
            installationID: "install-nwpath",
            connectionRoute: .customTailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token-nwpath", profileID: profile.id)
        try tokenStore.saveTailcatAddress("tailcat:nwpath", profileID: profile.id)

        let appStore = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in },
            routeVersionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "1.0.0", installationID: "install-nwpath")
            }
        )
        let tailcatRuntime = TailcatDiscoSpyRuntime(endpoint: "http://127.0.0.1:49201")
        let tailcatController = TailcatExperimentController(
            appStore: appStore,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: tailcatRuntime,
            localEndpointProbe: { _ in true },
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "privkey:stub" },
                publicKey: { _ in "nodekey:stub" }
            )
        )
        let ready = await tailcatController.prepareRoute(appStore: appStore)
        XCTAssertTrue(ready)
        // prepareRoute 后台会发起一次 path diagnostic；等待它落定后再统计路径切换触发的次数。
        try await waitUntil(timeout: 2) {
            await tailcatRuntime.discoPingCount() >= 1
        }
        await tailcatRuntime.resetCounters()

        let project = makeProject(id: "proj_nwpath")
        let running = makeSession(
            id: "sess_nwpath_running",
            projectID: project.id,
            title: "切网恢复会话",
            status: "running",
            source: "codex"
        )
        var sessionsFetchCount = 0
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [running],
            messagesResult: []
        )
        client.workspacePageHandler = { _, _ in
            sessionsFetchCount += 1
            return SessionsPage(sessions: [running])
        }
        let pathSource = SignatureNetworkPathStatusSource(initialStatus: .unknown)
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            tailcatExperimentController: tailcatController,
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            },
            webSocketReconnectDelayNanoseconds: { _ in 60_000_000_000 },
            networkPathStatusSource: pathSource,
            networkPathChangeDebounceNanoseconds: 60_000_000
        )

        store.selectedProjectID = project.id
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        let initialSocket = try XCTUnwrap(sockets.first)
        initialSocket.emitStatus(.connected)
        try await waitUntil(timeout: 2) { store.webSocketStatus == .connected }

        // 冷启动首次 .unknown -> .satisfied 建立基线，不得误触发路径切换恢复。
        let wifi = NetworkPathSignature(
            status: .satisfied,
            usesWiFi: true,
            interfaceIdentifiers: ["en0#1"],
            gatewayIdentifiers: ["192.168.1.1"]
        )
        pathSource.emit(.satisfied, signature: wifi)
        try await waitUntil(timeout: 2) { store.networkReachabilityStatus == .satisfied }
        XCTAssertNil(store.networkRecoveryTask, "冷启动 .unknown -> .satisfied 不应误触发恢复")

        let baselineGeneration = store.networkPathGeneration
        let baselineFetchCount = sessionsFetchCount

        // 相同签名重复回调和仅 isConstrained 变化不应递增代次或触发恢复。
        pathSource.emit(.satisfied, signature: wifi)
        pathSource.emit(
            .satisfied,
            signature: NetworkPathSignature(
                status: .satisfied,
                usesWiFi: true,
                isConstrained: true,
                interfaceIdentifiers: ["en0#1"],
                gatewayIdentifiers: ["192.168.1.1"]
            )
        )
        try await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertEqual(store.networkPathGeneration, baselineGeneration)
        XCTAssertEqual(sessionsFetchCount, baselineFetchCount)
        let idlePings = await tailcatRuntime.discoPingCount()
        XCTAssertEqual(idlePings, 0)

        // 模拟会话 WS 已断且正处在长退避中；Wi-Fi -> Cellular -> Cellular+VPN 连续抖动应合并为一次防抖恢复。
        initialSocket.emitStatus(.disconnected)
        try await waitUntil(timeout: 2) {
            store.webSocketStatus != .connected && store.webSocketReconnectTask != nil
        }
        let socketsBeforeSwitch = sockets.count
        let fetchesBeforeSwitch = sessionsFetchCount

        let cellular = NetworkPathSignature(
            status: .satisfied,
            usesCellular: true,
            isExpensive: true,
            interfaceIdentifiers: ["pdp_ip0#2"],
            gatewayIdentifiers: ["10.0.0.1"]
        )
        let cellularVPN = NetworkPathSignature(
            status: .satisfied,
            usesCellular: true,
            usesOther: true,
            isExpensive: true,
            interfaceIdentifiers: ["pdp_ip0#2", "utun4#9"],
            gatewayIdentifiers: ["10.0.0.1"]
        )
        pathSource.emit(.satisfied, signature: cellular)
        try await Task.sleep(nanoseconds: 15_000_000)
        pathSource.emit(.satisfied, signature: cellularVPN)

        try await waitUntil(timeout: 2) {
            store.networkPathGeneration == baselineGeneration + 2 && store.networkRecoveryTask != nil
        }
        let recoveryTask = try XCTUnwrap(store.networkRecoveryTask)
        await recoveryTask.value

        let pingsAfterBurst = await tailcatRuntime.discoPingCount()
        XCTAssertEqual(pingsAfterBurst, 1, "连续抖动防抖后应只执行一次 Tailcat 链路校验")
        XCTAssertEqual(sessionsFetchCount, fetchesBeforeSwitch + 1, "路径切换后应绕过短缓存补刷一次当前工作区会话列表")
        XCTAssertEqual(sockets.count, socketsBeforeSwitch + 1, "路径切换后应立即重连处于退避中的活跃会话 WebSocket")

        // 凭据失效终态下，切网签名变化绝不触发自动恢复。
        appStore.markCredentialsInvalid()
        let generationBeforeRevokedSwitch = store.networkPathGeneration
        let fetchCountBeforeRevokedSwitch = sessionsFetchCount
        pathSource.emit(.satisfied, signature: wifi)
        try await waitUntil(timeout: 2) { store.networkPathGeneration == generationBeforeRevokedSwitch + 1 }
        try await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertNil(store.networkRecoveryTask)
        XCTAssertEqual(sessionsFetchCount, fetchCountBeforeRevokedSwitch)
    }

    func testPathChangeRechecksRebuiltTailcatOnReusedPort() async throws {
        try await checkTailcatRecovery(rebuiltPort: 49241)
    }

    func testPathChangeRechecksRebuiltTailcatOnDifferentPort() async throws {
        try await checkTailcatRecovery(rebuiltPort: 49242)
    }

    func testPathChangeDoesNotRefreshAfterRebuiltGatewayRejectsUpgrade() async throws {
        try await checkTailcatRecovery(rebuiltPort: 49241, rejection: .upgrade)
    }

    func testPathChangeDoesNotRefreshAfterRebuiltRouteFailsIdentityCheck() async throws {
        try await checkTailcatRecovery(rebuiltPort: 49242, rejection: .installation)
    }

    func testSecondNetworkChangeDoesNotResumeRejectedTunnel() async throws {
        try await checkTailcatRecovery(rebuiltPort: 49241, rejection: .upgrade, repeatAfterRejection: true)
    }

    func testNetworkReturnDoesNotResumeRejectedTailcatInstallation() async throws {
        try await checkTailcatRecovery(rebuiltPort: 49242, rejection: .installation, reconnectAfterRejection: true)
    }

    func testExistingReconnectTimersCannotResumeRejectedTailcatRoute() async throws {
        for phase in [ReconnectPhase.verifying, .rejected] {
            try await checkTailcatRecovery(rebuiltPort: 49242, rejection: .installation, reconnectPhase: phase)
        }
    }

    func testPathChangeKeepsHealthyVerifiedTailcatWithoutNewHandshake() async throws {
        try await checkTailcatRecovery(rebuiltPort: nil)
    }

    private enum ReconnectPhase { case verifying, rejected }

    private enum RebuiltRouteRejection: Equatable {
        case none
        case upgrade
        case installation
    }

    private func checkTailcatRecovery(
        rebuiltPort: Int?,
        rejection: RebuiltRouteRejection = .none,
        repeatAfterRejection: Bool = false,
        reconnectAfterRejection: Bool = false,
        reconnectPhase: ReconnectPhase? = nil
    ) async throws {
        let suite = "TransportStability.RebuiltRoute.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let installation = "test-installation"
        let profile = ConnectionProfile(
            id: "test-profile",
            displayName: "Mock",
            endpoint: "http://127.0.0.1:8787",
            lastSuccessfulAt: nil,
            installationID: installation,
            connectionRoute: .customTailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save(UUID().uuidString, profileID: profile.id)
        try tokenStore.saveTailcatAddress("tailcat:mock", profileID: profile.id)

        let gateways = TailcatRouteRecorder()
        let versions = TailcatRouteRecorder()
        let allowIdentityResult = AsyncGate()
        let app = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { endpoint, _, _ in
                await gateways.record(endpoint)
                if rejection == .upgrade, await gateways.endpoints.count > 1 {
                    throw CodexAppServerConnectionError.transport(
                        AgentAPIError.server(status: 426, message: "Upgrade Required")
                    )
                }
            },
            routeVersionProbe: { endpoint, _, _ in
                await versions.record(endpoint)
                let attempt = await versions.endpoints.count
                if reconnectPhase == .verifying, attempt == 2 { await allowIdentityResult.wait() }
                let wrongHost = attempt > 1 && rejection == .installation && (reconnectPhase == nil || attempt == 2)
                return VersionResponse(
                    name: "agentd", version: "1.0.0",
                    installationID: wrongHost ? "unexpected-installation" : installation
                )
            }
        )
        let original = "http://127.0.0.1:49241"
        let endpoints = [original] + (rebuiltPort.map { ["http://127.0.0.1:\($0)"] } ?? [])
        let runtime = TailcatExperimentRuntimeStub(startResults: endpoints.map { .success($0) })
        let previousRejection = CallCounter()
        let controller = TailcatExperimentController(
            appStore: app,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            localEndpointProbe: { _ in
                if rebuiltPort == nil { return true }
                return await previousRejection.value() > 0
            },
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { UUID().uuidString },
                publicKey: { _ in UUID().uuidString }
            ),
            networkKind: { .cellular }
        )
        let ready = await controller.recoverRouteFromForeground(
            appStore: app, refreshPathDiagnosticAfterPreparation: false
        )
        XCTAssertTrue(ready)
        let connected = await app.preflightConnection(force: true)
        XCTAssertTrue(connected)
        XCTAssertTrue(app.hasVerifiedActiveTailcatRoute)
        let oldGeneration = app.connectionGeneration

        let project = makeProject(id: "mock-project")
        let workspaces = RecentWorkspaceStore(defaults: defaults)
        workspaces.save([AgentWorkspace(project: project)], profileID: profile.id)
        let pages = CallCounter()
        let client = MockSessionStoreClient(projects: [project], sessions: [], messagesResult: [])
        client.workspacePageHandler = { _, _ in
            let verified = await MainActor.run { app.hasVerifiedActiveTailcatRoute }
            XCTAssertTrue(verified, "新线路通过握手和身份校验后才能补刷列表")
            await pages.increment()
            return SessionsPage(sessions: [])
        }
        let releaseTimers = AsyncGate()
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: app,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: workspaces,
            tailcatExperimentController: controller,
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            },
            webSocketReconnectSleep: { _ in await releaseTimers.wait() },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
            networkPathChangeDebounceNanoseconds: 0
        )
        store.reloadRecentWorkspaces()
        store.loadedWorkspaceCatalogScope = app.activeHostScope
        store.selectedProjectID = project.id
        var timers: [Task<Void, Never>] = []
        if reconnectPhase != nil {
            let selected = makeSession(
                id: "main", projectID: project.id, title: "前台", status: "running", source: "codex"
            )
            let queued = makeSession(
                id: "queue", projectID: project.id, title: "排队", status: "running", source: "codex"
            )
            store.upsert(selected)
            store.upsert(queued)
            store.setSelectedSessionID(selected.id)
            store.connectWebSocket(selected)
            store.queuedTurnAwaitingStartSessionIDs.insert(queued.id)
            store.ensureQueuedSessionMonitoring(sessionID: queued.id)
            XCTAssertEqual(sockets.count, 2)
            for socket in sockets { socket.emitStatus(.disconnected) }
            try await waitUntil {
                store.webSocketReconnectTask != nil && store.queuedSessionReconnectTasks[queued.id] != nil
            }
            timers = try [
                XCTUnwrap(store.webSocketReconnectTask),
                XCTUnwrap(store.queuedSessionReconnectTasks[queued.id])
            ]
        }
        store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(
            sequence: 1, status: .satisfied,
            pathSignature: NetworkPathSignature(status: .satisfied, usesWiFi: true)
        ))
        store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(
            sequence: 2, status: .satisfied,
            pathSignature: NetworkPathSignature(status: .satisfied, usesCellular: true)
        ))
        let recovery = try XCTUnwrap(store.networkRecoveryTask)
        if let reconnectPhase {
            if reconnectPhase == .verifying {
                try await waitUntil { await versions.endpoints.count == 2 }
            } else {
                await recovery.value
            }
            await releaseTimers.releaseAll()
            for timer in timers { await timer.value }
            XCTAssertTrue(client.requestedSessionIDs.isEmpty, "旧重连不得向未验明的线路读取会话")
            XCTAssertEqual(sockets.count, 2, "前台与队列都不能在验明前建立新订阅")
            await allowIdentityResult.releaseAll()
        }
        await recovery.value

        let starts = await runtime.startCallCount()
        let probed = await gateways.endpoints
        let versionChecks = await versions.endpoints
        let fetched = await pages.value()
        XCTAssertEqual(starts, endpoints.count)
        XCTAssertEqual(app.tailcatExperimentEndpoint, endpoints.last)
        XCTAssertEqual(app.connectionGeneration != oldGeneration, rebuiltPort != nil)
        XCTAssertEqual(probed, endpoints)
        if rejection != .upgrade {
            XCTAssertEqual(versionChecks, endpoints)
        }
        if rejection == .none {
            XCTAssertTrue(app.hasVerifiedActiveTailcatRoute)
            XCTAssertEqual(fetched, 1)
        } else {
            XCTAssertEqual(fetched, 0)
            app.markLiveConnectionEstablished()
            guard case .failed = app.connectionStatus else {
                return XCTFail("明确拒绝不能被旧连接迟到的成功覆盖")
            }
            XCTAssertFalse(app.hasVerifiedActiveTailcatRoute)
        }
        if reconnectPhase != nil {
            XCTAssertEqual(store.networkSuspendedSessionID, "main")
            await previousRejection.increment()
            store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(
                sequence: 3, status: .satisfied,
                pathSignature: NetworkPathSignature(status: .satisfied, usesWiFi: true)
            ))
            let retry = try XCTUnwrap(store.networkRecoveryTask)
            await retry.value
            XCTAssertTrue(app.hasVerifiedActiveTailcatRoute)
            XCTAssertNil(store.networkSuspendedSessionID)
            XCTAssertEqual(sockets.dropFirst(2).flatMap(\.connectedSessionIDs).sorted(), ["main", "queue"])
        }
        if reconnectAfterRejection {
            await previousRejection.increment()
            store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(sequence: 3, status: .unsatisfied))
            store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(
                sequence: 4, status: .satisfied,
                pathSignature: NetworkPathSignature(status: .satisfied, usesWiFi: true)
            ))
            let recovery = try XCTUnwrap(store.networkRecoveryTask)
            await recovery.value
            let totalPages = await pages.value()
            XCTAssertEqual(totalPages, 0, "断网再联网不能绕过安装身份拒绝")
            XCTAssertFalse(app.hasVerifiedActiveTailcatRoute)
            guard case .failed = app.connectionStatus else {
                return XCTFail("重新验明当前安装身份前，必须保留拒绝状态")
            }
        }
        if repeatAfterRejection {
            await previousRejection.increment()
            store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(
                sequence: 3, status: .satisfied,
                pathSignature: NetworkPathSignature(status: .satisfied, usesWiFi: true)
            ))
            let next = try XCTUnwrap(store.networkRecoveryTask)
            await next.value
            let secondCount = await pages.value()
            let totalStarts = await runtime.startCallCount()
            XCTAssertEqual(totalStarts, endpoints.count)
            XCTAssertEqual(secondCount, 0)
            XCTAssertFalse(app.hasVerifiedActiveTailcatRoute)
        }
    }

    func testNetworkPathChangeRecoversFailedStatusAndLibraryWhenNoProjectSelected() async throws {
        let suiteName = "TransportStability.NWPathNoProject.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let profile = ConnectionProfile(
            id: "mac-nwpath-noproject",
            displayName: "NWPath NoProject Mac",
            endpoint: "http://127.0.0.1:8787",
            lastSuccessfulAt: nil,
            installationID: "install-nwpath-noproject",
            connectionRoute: .customTailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token-nwpath-noproject", profileID: profile.id)
        try tokenStore.saveTailcatAddress("tailcat:nwpath-noproject", profileID: profile.id)

        let preflightCounter = CallCounter()
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in
                await preflightCounter.increment()
            },
            routeVersionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "1.0.0", installationID: "install-nwpath-noproject")
            }
        )
        let tailcatRuntime = TailcatDiscoSpyRuntime(endpoint: "http://127.0.0.1:49209")
        let tailcatController = TailcatExperimentController(
            appStore: appStore,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: tailcatRuntime,
            localEndpointProbe: { _ in true },
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "privkey:stub" },
                publicKey: { _ in "nodekey:stub" }
            )
        )
        let ready = await tailcatController.prepareRoute(appStore: appStore)
        XCTAssertTrue(ready)
        try await waitUntil(timeout: 2) {
            await tailcatRuntime.discoPingCount() >= 1
        }
        await tailcatRuntime.resetCounters()

        let project = makeProject(id: "proj_library_only")
        let session = makeSession(
            id: "sess_library_only",
            projectID: project.id,
            title: "全库会话",
            status: "completed",
            source: "codex"
        )
        var libraryFetchCount = 0
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [session],
            messagesResult: []
        )
        client.workspacePageHandler = { _, _ in
            libraryFetchCount += 1
            return SessionsPage(sessions: [session])
        }
        let wifi = NetworkPathSignature(
            status: .satisfied,
            usesWiFi: true,
            interfaceIdentifiers: ["en0#1"],
            gatewayIdentifiers: ["192.168.1.1"]
        )
        let pathSource = SignatureNetworkPathStatusSource(initialStatus: .satisfied, initialSignature: wifi)
        let workspaceStore = RecentWorkspaceStore(defaults: defaults)
        workspaceStore.save([AgentWorkspace(project: project)], profileID: profile.id)
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: workspaceStore,
            tailcatExperimentController: tailcatController,
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() },
            networkPathStatusSource: pathSource,
            networkPathChangeDebounceNanoseconds: 40_000_000
        )

        // 工作区目录已加载但未选中任何项目，且连接处于 .failed；Tailcat 原地保留同一端口恢复。
        store.reloadRecentWorkspaces()
        store.loadedWorkspaceCatalogScope = appStore.activeHostScope
        store.selectedProjectID = nil
        appStore.connectionStatus = .failed("切网前探测失败")
        appStore.lastError = "切网前探测失败"

        let cellular = NetworkPathSignature(
            status: .satisfied,
            usesCellular: true,
            isExpensive: true,
            interfaceIdentifiers: ["pdp_ip0#2"],
            gatewayIdentifiers: ["10.0.0.1"]
        )
        pathSource.emit(.satisfied, signature: cellular)
        try await waitUntil(timeout: 2) { store.networkRecoveryTask != nil }
        let recoveryTask = try XCTUnwrap(store.networkRecoveryTask)
        await recoveryTask.value

        let preflightCalls = await preflightCounter.value()
        XCTAssertEqual(preflightCalls, 1, "Tailcat 原地复用端口且状态为 .failed 时也必须执行 preflight 验证")
        XCTAssertTrue(appStore.connectionStatus.isConnected)
        XCTAssertGreaterThanOrEqual(libraryFetchCount, 1, "未选中项目时路径切换应刷新会话库索引")
    }

    // MARK: - 3. Preflight Timeout Alignment, Healthy Channel Reuse & Business Status Calibration

    func testGlobalRefreshOnRebuiltRouteDoesNotJoinRetiredJob() async throws {
        let app = makeLibraryRouteStore()
        let old = AsyncGate()
        let release = AsyncGate()
        let fresh = AsyncGate()
        let calls = CallCounter()
        let client = MockSessionStoreClient(projects: [], sessions: [], controlledGlobalSessionsHandler: { _, _ in
            await calls.increment()
            if await calls.value() == 1 {
                await old.releaseAll()
                await release.wait()
            } else {
                await fresh.releaseAll()
            }
            return SessionsPage(sessions: [])
        })
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let original = Task { await store.refreshSessionLibraryIndex(authoritative: true) }
        try await waitUntil { await old.isReleased() }
        let endpoint = app.tailcatExperimentEndpoint
        app.setTailcatExperimentEndpoint(nil)
        app.setTailcatExperimentEndpoint(endpoint)
        app.connectionStatus = .failed("timeout")
        let current = Task { await store.refreshSessionLibraryIndex() }
        // 旧请求不响应取消，新线路仍应立即发出自己的首屏。
        try await waitUntil { await fresh.isReleased() }
        await release.releaseAll()
        await original.value
        await current.value
        let total = await calls.value()
        XCTAssertEqual(total, 2)
        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertNotNil(store.lastSessionLibraryIndexRefreshAt)
        XCTAssertNil(store.sessionLibraryIndexRefreshJob)
    }

    func testPartiallySuccessfulGlobalRefreshCannotMarkRebuiltRouteFresh() async throws {
        let app = makeLibraryRouteStore()
        let started = AsyncGate()
        let release = AsyncGate()
        let client = MockSessionStoreClient(projects: [], sessions: [], controlledGlobalSessionsHandler: { cursor, _ in
            guard cursor != nil else { return SessionsPage(sessions: [], nextCursor: "next", hasMore: true) }
            await started.releaseAll()
            await release.wait()
            return SessionsPage(sessions: [])
        })
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let original = Task { await store.refreshSessionLibraryIndex() }
        try await waitUntil { await started.isReleased() }
        app.setTailcatExperimentEndpoint("http://127.0.0.1:49262")
        app.connectionStatus = .failed("timeout")
        await release.releaseAll()
        await original.value
        XCTAssertNil(store.lastSessionLibraryIndexRefreshAt, "旧线路首页成功不能推迟新线路的轮询")
        XCTAssertEqual(app.connectionStatus, .failed("timeout"))
    }

    private func makeLibraryRouteStore() -> AppStore {
        let app = makeIsolatedPreflightStore(
            routeProbeTimeout: 2, installationID: "global",
            routeProbe: { _, _, _ in },
            routeVersionProbe: { _, _, _ in VersionResponse(name: "agentd", version: "test", installationID: "global") }
        )
        app.setTailcatExperimentModeEnabled(true)
        app.setTailcatExperimentEndpoint("http://127.0.0.1:49261")
        return app
    }

    func testTailcatPreflightExtendsDefaultTimeoutAndPreservesSmallCustomTimeout() async throws {
        let defaultTimeouts = TimeoutRecorder()
        let defaultVersionTimeouts = TimeoutRecorder()
        let defaultStore = makeIsolatedPreflightStore(
            routeProbeTimeout: AppStore.defaultRouteProbeTimeout,
            installationID: "install-timeout",
            routeProbe: { _, _, timeout in await defaultTimeouts.record(timeout) },
            routeVersionProbe: { _, _, timeout in
                await defaultVersionTimeouts.record(timeout)
                return VersionResponse(name: "agentd", version: "1.0.0", installationID: "install-timeout")
            }
        )
        // 非 Tailcat 模式保持 5s 默认值。
        let normalOK = await defaultStore.preflightConnection(force: true)
        XCTAssertTrue(normalOK)
        let normalRecorded = await defaultTimeouts.snapshot()
        XCTAssertEqual(normalRecorded, [5])

        // Tailcat 模式下默认 5s 扩展到 12s，覆盖 forwarder 3s 探测 + 恢复窗口。
        defaultStore.setTailcatExperimentModeEnabled(true)
        defaultStore.setTailcatExperimentEndpoint("http://127.0.0.1:49202")
        let tailcatOK = await defaultStore.preflightConnection(force: true)
        XCTAssertTrue(tailcatOK)
        let tailcatRecorded = await defaultTimeouts.snapshot()
        let tailcatVersionRecorded = await defaultVersionTimeouts.snapshot()
        XCTAssertEqual(tailcatRecorded.last, AppStore.tailcatDefaultRouteProbeTimeout)
        XCTAssertEqual(tailcatVersionRecorded.last, AppStore.tailcatDefaultRouteProbeTimeout)

        // 单元测试显式注入的小超时（< 5s）在 Tailcat 模式下必须原样保留。
        let customTimeouts = TimeoutRecorder()
        let customStore = makeIsolatedPreflightStore(
            routeProbeTimeout: 0.2,
            installationID: "install-custom",
            routeProbe: { _, _, timeout in await customTimeouts.record(timeout) },
            routeVersionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "1.0.0", installationID: "install-custom")
            }
        )
        customStore.setTailcatExperimentModeEnabled(true)
        customStore.setTailcatExperimentEndpoint("http://127.0.0.1:49203")
        let customOK = await customStore.preflightConnection(force: true)
        XCTAssertTrue(customOK)
        let customRecorded = await customTimeouts.snapshot()
        XCTAssertEqual(customRecorded, [0.2])
    }

    func testNonForcedPreflightReusesHealthyActiveRuntimeConnectionWhileKeepingIdentityCheck() async throws {
        let suiteName = "TransportStability.ReuseChannel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let installationID = "install-reuse"
        let project = makeProject(id: "proj_reuse")
        let config = makeDirectAppServerConfig(project: project)

        let probeTransportCounter = CallCounter()
        let versionProbeCounter = CallCounter()
        var versionInstallationID = installationID

        let store = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            routeProbeTimeout: 2,
            prefersLocalConnection: false,
            routeVersionProbe: { _, _, _ in
                await versionProbeCounter.increment()
                return VersionResponse(name: "agentd", version: "1.0.0", installationID: versionInstallationID)
            },
            agentAPISession: Self.makeStubAppServerConfigSession(config: config),
            gatewayProbeTransportFactory: {
                Task { await probeTransportCounter.increment() }
                return AutoInitProbeTransport()
            }
        )

        let liveBundle = try await installReadyRuntime(
            in: store, config: config, installationID: installationID, endpoint: "http://100.64.0.42:8787"
        )

        // 模拟旧状态滞留在 .failed；非强制 preflight 应复用现有健康长连接，不新建一次性 WS，同时仍做身份校验。
        store.connectionStatus = .failed("stale failure")
        store.lastError = "stale failure"

        let reusedConnected = await store.preflightConnection(force: false)
        XCTAssertTrue(reusedConnected)
        XCTAssertTrue(store.connectionStatus.isConnected)
        XCTAssertNil(store.lastError)
        let probeWSCountAfterReuse = await probeTransportCounter.value()
        let versionCallsAfterReuse = await versionProbeCounter.value()
        XCTAssertEqual(probeWSCountAfterReuse, 0, "已有健康 Runtime 长连接时非强制预检不得再创建一次性探测 WebSocket")
        XCTAssertEqual(versionCallsAfterReuse, 1, "复用长连接时仍必须通过 versionProbe 校验安装身份与能力")

        // 安装身份不匹配时，即使存在活跃长连接，非强制 preflight 也必须拒绝并阻止业务成功将其洗白。
        versionInstallationID = "other-host-installation"
        store.connectionStatus = .failed("stale failure")
        let mismatchConnected = await store.preflightConnection(force: false)
        XCTAssertFalse(mismatchConnected)
        XCTAssertEqual(
            store.connectionStatus,
            .failed(ConnectionProfileError.installationIdentityMismatch(profileName: "Reuse Mac").localizedDescription)
        )
        store.reconcileStaleFailedConnectionStatusIfLive(expectedHostScope: store.activeHostScope)
        guard case .failed = store.connectionStatus else {
            return XCTFail("安装身份校验失败不能被业务成功响应覆盖为已连接")
        }
        // 强制预检（force: true）必须仍创建独立探测 WebSocket，不得被非强制复用逻辑绕过。
        versionInstallationID = installationID
        let forcedConnected = await store.preflightConnection(force: true)
        XCTAssertTrue(forcedConnected)
        try await waitUntil(timeout: 2) {
            await probeTransportCounter.value() == 1
        }
        await liveBundle.shutdownForHostSwitch()
    }

    func testFirstAutomaticSettingsProbeDoesNotHideGatewayUpgradeRejection() async throws {
        for status in [426, 503] {
            let (app, live, gateway) = try await makeGatewayRetestFixture()
            await gateway.respondWithStatus(status)
            XCTAssertTrue(app.connectionStatus.isConnected)
            let started = await app.testConnectionOnFirstSettingsAppearanceIfNeeded()
            XCTAssertTrue(started)
            XCTAssertEqual(app.lastConnectionTestReport?.failedStage?.kind, .appServerGateway)
            app.markLiveConnectionEstablished()
            XCTAssertEqual(app.connectionStatus.isConnected, status == 503)
            if status == 426 {
                let rechecked = await app.preflightConnection()
                XCTAssertFalse(rechecked, "旧连接仍可用也必须重新握手")
                let rejectedAttempts = await gateway.attempts
                XCTAssertGreaterThan(rejectedAttempts, 1)
                await gateway.respondWithStatus(nil)
                let restored = await app.preflightConnection(force: true)
                XCTAssertTrue(restored)
                XCTAssertTrue(app.connectionStatus.isConnected)
            }
            await live.shutdownForHostSwitch()
        }
    }

    func testAutomaticPreflightCannotClearUpgradeRejectionUsingOldRuntime() async throws {
        let (app, live, gateway) = try await makeGatewayRetestFixture()
        let scope = ConnectionProbeScope(app)
        let wasAlive = await live.hasVerifiedLiveConnection(freshWindow: 0, pingTimeout: 0.2)
        XCTAssertTrue(wasAlive)
        await app.testConnection(endpoint: app.connectionEndpoint, token: app.token)
        let rejection = app.connectionStatus
        guard case .failed(let reason) = rejection else { return XCTFail("设置页应收到握手拒绝") }
        XCTAssertEqual(app.lastConnectionTestReport?.stages.last?.kind, .appServerGateway)
        let rejectedAttempts = await gateway.attempts
        XCTAssertEqual(rejectedAttempts, 1)

        // 旧连接仍能响应 Ping，版本和安装身份正常，但任何新握手都仍然返回 426。
        let automatic = await app.preflightConnection()
        XCTAssertFalse(automatic)
        XCTAssertEqual(ConnectionProbeScope(app), scope)
        XCTAssertEqual(app.connectionStatus, rejection)
        XCTAssertEqual(app.lastError, reason)

        let attemptsBeforeRetry = await gateway.attempts
        await gateway.respondWithStatus(nil)
        let verified = await app.preflightConnection(force: true)
        let finalAttempts = await gateway.attempts
        XCTAssertEqual(finalAttempts, attemptsBeforeRetry + 1)
        XCTAssertTrue(verified)
        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertNil(app.lastError)
        await live.shutdownForHostSwitch()
    }

    func testDelayedSessionConnectionCannotClearUpgradeRejectionBeforeSettingsRetest() async throws {
        let (app, live, gateway) = try await makeGatewayRetestFixture()
        let scope = ConnectionProbeScope(app)
        let project = makeProject(id: "retest")
        let running = makeSession(
            id: "running", projectID: project.id, title: "等待订阅", status: "running", source: "codex"
        )
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [project], sessions: [running]) },
            webSocketFactory: { socket }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.connectWebSocket(running)
        XCTAssertEqual(store.webSocketStatus, .connecting)
        await app.testConnection(endpoint: app.connectionEndpoint, token: app.token)
        let rejection = app.connectionStatus
        guard case .failed(let reason) = rejection else { return XCTFail("设置页应收到握手拒绝") }
        XCTAssertEqual(app.lastConnectionTestReport?.stages.last?.kind, .appServerGateway)

        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)
        XCTAssertEqual(app.connectionStatus, rejection, "旧订阅的连接回调不能代替新握手")
        XCTAssertEqual(app.lastError, reason)

        await gateway.respondWithStatus(nil)
        await app.testConnection(endpoint: app.connectionEndpoint, token: app.token)
        let attempts = await gateway.attempts
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertNil(app.lastError)

        // 同一作用域重新握手成功后，暂时故障可再次由真实业务成功校正。
        await gateway.respondWithStatus(503)
        await app.testConnection(endpoint: app.connectionEndpoint, token: app.token)
        guard case .failed = app.connectionStatus else { return XCTFail("临时故障应显示失败") }
        XCTAssertEqual(ConnectionProbeScope(app), scope)
        let workspace = store.ensureWorkspace(for: project)
        let result = await store.sessionLibraryPage(workspace: workspace, consistency: .authoritative)
        XCTAssertNotNil(result.page)
        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertNil(app.lastError)
        await live.shutdownForHostSwitch()
    }

    func testAuthenticatedBusinessResponseCalibratesStaleFailedStatusAndRespectsGuardRails() async throws {
        let suiteName = "TransportStability.BusinessCalibration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )
        appStore.endpoint = "http://100.64.0.9:8787"
        appStore.token = "live-token"

        let project = makeProject(id: "proj_calibrate")
        let session = makeSession(
            id: "sess_calibrate",
            projectID: project.id,
            title: "在线会话",
            status: "completed",
            source: "codex"
        )
        var shouldFailSessionsWith503 = false
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [session],
            messagesResult: []
        )
        client.workspacePageHandler = { _, _ in
            if shouldFailSessionsWith503 {
                throw AgentAPIError.server(status: 503, message: "upstream unavailable")
            }
            return SessionsPage(sessions: [session])
        }
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )

        // 1. 网关返回 503 时（虽记录 CarStatus 触达），不能把 .failed 误校正为 .connected。
        shouldFailSessionsWith503 = true
        appStore.connectionStatus = .failed("冷启动探测失败")
        appStore.lastError = "冷启动探测失败"
        store.selectedProjectID = project.id
        await store.refreshAll(autoAttach: false)
        XCTAssertEqual(appStore.connectionStatus, .failed("冷启动探测失败"))

        // 2. projects() + 会话列表真正成功后，残留 .failed 应自动收敛为 .connected。
        shouldFailSessionsWith503 = false
        await store.refreshAll(autoAttach: false)
        XCTAssertEqual(appStore.connectionStatus, .connected(ActiveConnectionRoute.configured.statusTitle))
        XCTAssertNil(appStore.lastError)
        // 等待 refreshAll 延迟触发的后台会话库刷新完成，避免它与下一步的纯缓存命中测试并发竞态。
        try await Task.sleep(nanoseconds: 50_000_000)
        if let job = store.sessionLibraryIndexRefreshJob {
            await job.task.value
        }

        // 3. 2s 本地缓存命中不得把 .failed 误校正为 .connected；真实网络请求成功才应收敛。
        appStore.connectionStatus = .failed("偶发探测超时")
        appStore.lastError = "偶发探测超时"
        await store.refreshSessions(forProjectID: project.id, showLoading: false)
        XCTAssertEqual(
            appStore.connectionStatus,
            .failed("偶发探测超时"),
            "refreshSessions 命中本地 2s 短缓存时没有发生网络往返，不得校正 .failed"
        )
        let workspace = try XCTUnwrap(store.workspacesByID[project.id])
        _ = await store.sessionLibraryPage(workspace: workspace, consistency: .fastIndexed)
        XCTAssertEqual(
            appStore.connectionStatus,
            .failed("偶发探测超时"),
            "sessionLibraryPage 命中本地短缓存时不得校正 .failed"
        )

        // 绕过短缓存发出真实网络请求成功后，残留 .failed 收敛为 .connected。
        await store.refreshSessions(forProjectID: project.id, showLoading: false, reuseRecent: false)
        XCTAssertEqual(appStore.connectionStatus, .connected(ActiveConnectionRoute.configured.statusTitle))
        XCTAssertNil(appStore.lastError)

        // 4. 正在 .testing 时不干扰主动探测状态。
        appStore.connectionStatus = .testing
        await store.refreshSessions(forProjectID: project.id, showLoading: false, reuseRecent: false)
        XCTAssertEqual(appStore.connectionStatus, .testing)

        // 5. Tailcat 开启但缺少本地端口时保持 fail-closed，不误校正为 .connected。
        appStore.setTailcatExperimentModeEnabled(true)
        appStore.connectionStatus = .failed("tailcat pending")
        store.reconcileConnectionStatusAfterBusinessSuccess(hostScope: appStore.activeHostScope)
        XCTAssertEqual(appStore.connectionStatus, .failed("tailcat pending"))
        appStore.setTailcatExperimentModeEnabled(false)

        // 6. 凭据失效终态（401/403）绝不被业务成功响应覆盖。
        appStore.markCredentialsInvalid()
        store.reconcileConnectionStatusAfterBusinessSuccess(hostScope: appStore.activeHostScope)
        XCTAssertTrue(appStore.requiresRePairing)
        guard case .failed = appStore.connectionStatus else {
            return XCTFail("凭据失效终态绝不能被改写为已连接")
        }
    }

    func testDelayedListFromRemovedTunnelCannotClearRebuiltRouteFailureOnReusedPort() async throws {
        let calls = CallCounter()
        let app = makeIsolatedPreflightStore(
            routeProbeTimeout: 2, installationID: "same-host",
            routeProbe: { _, _, _ in
                await calls.increment()
                if await calls.value() > 1 { throw URLError(.timedOut) }
            },
            routeVersionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "test", installationID: "same-host")
            }
        )
        let endpoint = "http://127.0.0.1:49241"
        app.setTailcatExperimentModeEnabled(true)
        app.setTailcatExperimentEndpoint(endpoint)
        let ready = await app.preflightConnection(force: true)
        XCTAssertTrue(ready)
        XCTAssertTrue(app.hasVerifiedActiveTailcatRoute)
        let oldRoute = app.connectionGeneration
        let host = app.activeHostScope
        let project = makeProject(id: "same-host")
        let client = MockSessionStoreClient(projects: [project], sessions: [])
        let started = AsyncGate()
        let release = AsyncGate()
        client.workspacePageHandler = { _, _ in
            await started.releaseAll()
            await release.wait()
            return SessionsPage(sessions: [])
        }
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let workspace = store.ensureWorkspace(for: project)
        let fetch = Task { await store.sessionLibraryPage(workspace: workspace, consistency: .authoritative) }
        try await waitUntil { await started.isReleased() }

        app.setTailcatExperimentEndpoint(nil)
        app.setTailcatExperimentEndpoint(endpoint)
        let rechecked = await app.preflightConnection(force: true)
        XCTAssertFalse(rechecked)
        XCTAssertEqual(app.activeHostScope, host)
        XCTAssertNotEqual(app.connectionGeneration, oldRoute)
        let failure = app.connectionStatus
        let reason = app.lastError
        await release.releaseAll()
        _ = await fetch.value
        guard case .failed = failure else { return XCTFail("重建的隧道预检已超时") }
        XCTAssertEqual(app.connectionStatus, failure, "旧隧道的在途列表不能证明新隧道已连通")
        XCTAssertEqual(app.lastError, reason)
        XCTAssertFalse(app.hasVerifiedActiveTailcatRoute)
    }

    func testSessionLibraryPageCapturesHostScopeBeforeAwaitPreventingCrossHostCalibration() async throws {
        let suiteName = "TransportStability.CrossHostCalibration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.10:8787",
            token: "token-host-a",
            profileTarget: .newProfile(id: "host-a", displayName: "Host A"),
            installationID: "install-a"
        ))

        let projectA = makeProject(id: "proj_host_a")
        let sessionA = makeSession(
            id: "sess_host_a",
            projectID: projectA.id,
            title: "Host A 会话",
            status: "completed",
            source: "codex"
        )
        let requestStarted = AsyncGate()
        let releaseResponse = AsyncGate()
        let client = MockSessionStoreClient(projects: [projectA], sessions: [sessionA], messagesResult: [])
        client.workspacePageHandler = { _, _ in
            await requestStarted.releaseAll()
            await releaseResponse.wait()
            return SessionsPage(sessions: [sessionA])
        }
        let workspaceStore = RecentWorkspaceStore(defaults: defaults)
        workspaceStore.save([AgentWorkspace(project: projectA)], profileID: "host-a")
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: workspaceStore,
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let workspaceA = store.ensureWorkspace(for: projectA)

        // 省略显式 hostScope 参数，模拟在途请求跨越主机切换后才返回。
        let fetchTask = Task {
            await store.sessionLibraryPage(workspace: workspaceA, consistency: .authoritative)
        }
        try await waitUntil(timeout: 2) {
            await requestStarted.isReleased()
        }

        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787",
            token: "token-host-b",
            profileTarget: .newProfile(id: "host-b", displayName: "Host B"),
            installationID: "install-b"
        ))
        appStore.connectionStatus = .failed("Host B 不可达")
        appStore.lastError = "Host B 不可达"

        await releaseResponse.releaseAll()
        _ = await fetchTask.value

        XCTAssertEqual(appStore.activeConnectionProfileID, "host-b")
        XCTAssertEqual(
            appStore.connectionStatus,
            .failed("Host B 不可达"),
            "旧主机 A 的迟到业务成功绝不能把当前主机 B 的 .failed 误校正为 .connected"
        )
    }

    func testSettingsProbeRejectionSurvivesLateSessionListButTransientFailureRecovers() async throws {
        for status in [401, 426, 403, 503] {
            let suite = "TransportStability.Settings.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SettingsProbeURLProtocol.self]
            configuration.httpAdditionalHeaders = ["X-Test-Version-Status": String(status)]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let app = AppStore(
                defaults: defaults,
                tokenStore: TokenStore(keychain: TestKeychainOperations()),
                prefersLocalConnection: false,
                routeProbe: { _, _, _ in },
                agentAPISession: session
            )
            app.endpoint = "https://settings.example.invalid"
            app.token = "fixture"
            let project = makeProject(id: "settings")
            let client = MockSessionStoreClient(projects: [project], sessions: [])
            let started = AsyncGate()
            let release = AsyncGate()
            client.workspacePageHandler = { _, _ in
                await started.releaseAll()
                await release.wait()
                return SessionsPage(sessions: [])
            }
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            let workspace = store.ensureWorkspace(for: project)
            let fetch = Task { await store.sessionLibraryPage(workspace: workspace, consistency: .authoritative) }
            try await waitUntil { await started.isReleased() }
            await app.testConnection(endpoint: app.connectionEndpoint, token: app.token)
            let rejection = app.connectionStatus
            await release.releaseAll()
            let result = await fetch.value
            XCTAssertNotNil(result.page)
            XCTAssertEqual(app.lastConnectionTestReport?.stages.last?.kind, .version)
            guard case .failed(let reason) = rejection else { return XCTFail("设置页测速应失败") }
            if status == 401 || status == 426 {
                XCTAssertEqual(app.connectionStatus, rejection, "HTTP \(status) 不能被旧列表校正")
                XCTAssertEqual(app.lastError, reason)
            } else {
                XCTAssertTrue(app.connectionStatus.isConnected, "普通业务拒绝或暂时不可用允许校正")
                XCTAssertNil(app.lastError)
            }
        }
    }

    func testSelectedProjectRefreshDoesNotWaitForFirstPageOnRetiredRoute() async throws {
        let requests: [(SessionListConsistency, SessionListConsistency)] = [
            (.fastIndexed, .fastIndexed), (.authoritative, .fastIndexed), (.fastIndexed, .authoritative)
        ]
        for (previous, current) in requests {
            let (app, store, workspace, client) = makeListRouteFixture()
            let started = AsyncGate()
            let release = AsyncGate()
            let done = AsyncGate()
            let calls = CallCounter()
            client.workspacePageHandler = { _, _ in
                await calls.increment()
                let first = await calls.value() == 1
                if first {
                    await started.releaseAll()
                    await release.wait()
                }
                let id = first ? "retired" : "current"
                return SessionsPage(sessions: [
                    makeSession(id: id, projectID: workspace.id, title: id, status: "completed", source: "codex")
                ])
            }
            let old = Task {
                await store.refreshSessions(
                    forProjectID: workspace.id, showLoading: false, reuseRecent: false, consistency: previous
                )
            }
            try await waitUntil { await started.isReleased() }
            rebuildListRoute(app)
            let fresh = Task {
                await store.refreshSessions(
                    forProjectID: workspace.id, showLoading: false, reuseRecent: false, consistency: current
                )
                await done.releaseAll()
            }
            // 同键、弱等强、强等弱三条复用路径，均不能阻塞新线路。
            try await waitUntil { await done.isReleased() }
            XCTAssertNil(store.sessionPageLoadingTokenByProjectID[workspace.id])
            XCTAssertEqual(store.sessions(forProjectID: workspace.id).map(\.id), ["current"])
            await release.releaseAll()
            await old.value
            await fresh.value
            XCTAssertEqual(client.requestedWorkspaceIDs.count, 2)
            XCTAssertEqual(store.sessions(forProjectID: workspace.id).map(\.id), ["current"])
        }
    }

    func testFastIndexCacheIsReusedOnlyOnSameRoute() async {
        let (app, store, workspace, client) = makeListRouteFixture()
        client.workspacePageHandler = { _, _ in SessionsPage(sessions: []) }
        _ = await store.sessionLibraryPage(workspace: workspace, consistency: .authoritative)
        _ = await store.sessionLibraryPage(workspace: workspace)
        XCTAssertEqual(client.requestedWorkspaceIDs.count, 1)
        rebuildListRoute(app)
        _ = await store.sessionLibraryPage(workspace: workspace)
        _ = await store.sessionLibraryPage(workspace: workspace)
        XCTAssertEqual(client.requestedWorkspaceIDs.count, 2)
        XCTAssertEqual(store.sessionListFirstPageCacheByKey.count, 1)
    }

    func testRetiredDirectoryResponseCannotContinueOrConfirmRebuiltRoute() async throws {
        let (app, store, workspace, client) = makeListRouteFixture()
        let started = AsyncGate()
        let release = AsyncGate()
        client.workspacePageHandler = { _, _ in
            await started.releaseAll()
            await release.wait()
            return SessionsPage(sessions: [], nextCursor: "next", hasMore: true)
        }
        let old = Task {
            await store.sessionLibraryPage(
                workspace: workspace, runtimeProvider: "claude", consistency: .authoritative
            )
        }
        try await waitUntil { await started.isReleased() }
        rebuildListRoute(app)
        app.connectionStatus = .failed("timeout")
        await release.releaseAll()
        let result = await old.value
        XCTAssertNil(result.page)
        XCTAssertEqual(client.requestedWorkspaceIDs.count, 1)
        XCTAssertEqual(app.connectionStatus, .failed("timeout"))
        XCTAssertNil(store.carStatusLastSuccessfulHostObservationAt)
    }

    func testRuntimePageOnRebuiltRouteDoesNotQueueBehindRetiredRequest() async throws {
        let (app, store, workspace, client) = makeListRouteFixture()
        let started = AsyncGate()
        let release = AsyncGate()
        let calls = CallCounter()
        client.workspacePageHandler = { _, _ in
            await calls.increment()
            if await calls.value() == 1 {
                await started.releaseAll()
                await release.wait()
            }
            return SessionsPage(sessions: [])
        }
        let old = Task {
            try? await store.workspaceRuntimeSessionsPage(
                projectID: workspace.id, runtimeProvider: "claude", cursor: nil, limit: 20
            )
        }
        try await waitUntil { await started.isReleased() }
        rebuildListRoute(app)
        let current = Task {
            try await store.workspaceRuntimeSessionsPage(
                projectID: workspace.id, runtimeProvider: "claude", cursor: nil, limit: 20
            )
        }
        try await waitUntil { await calls.value() == 2 }
        await release.releaseAll()
        let discarded = await old.value
        XCTAssertNil(discarded)
        _ = try await current.value
        XCTAssertEqual(client.requestedWorkspaceIDs.count, 2)
    }

    func testRetiredListRateLimitCannotStartCooldownOnRebuiltRoute() async throws {
        let (app, store, workspace, client) = makeListRouteFixture()
        let started = AsyncGate()
        let release = AsyncGate()
        client.workspacePageHandler = { _, _ in
            await started.releaseAll()
            await release.wait()
            throw sessionListPolicyError(retryAfterMs: 30_000)
        }
        let old = Task {
            await store.refreshSessions(forProjectID: workspace.id, showLoading: false, reportErrorOnFailure: false)
        }
        try await waitUntil { await started.isReleased() }
        rebuildListRoute(app)
        await release.releaseAll()
        await old.value
        XCTAssertNil(store.sessionListCooldownDelayNanoseconds(for: workspace))
    }

    func testRetiredWorkspaceRefreshCannotRejectCurrentCredential() async throws {
        let (app, store, workspace, client) = makeListRouteFixture()
        let fingerprint = try XCTUnwrap(app.authenticatedCredentialFingerprint)
        let started = AsyncGate()
        let release = AsyncGate()
        client.workspacePageHandler = { _, _ in
            await started.releaseAll()
            await release.wait()
            throw AgentAPIError.credentialsInvalid(status: 401, credentialFingerprint: fingerprint)
        }
        let old = Task {
            try await store.refreshWorkspaceSessions(projectID: workspace.id, runtimeProvider: "codex")
        }
        try await waitUntil { await started.isReleased() }
        rebuildListRoute(app)
        await release.releaseAll()
        do {
            try await old.value
            XCTFail("过期刷新应退出")
        } catch is CancellationError {
            XCTAssertFalse(app.requiresRePairing)
            XCTAssertEqual(app.authenticatedCredentialFingerprint, fingerprint)
        }
    }

    private func makeListRouteFixture() -> (AppStore, SessionStore, AgentWorkspace, MockSessionStoreClient) {
        let app = makeIsolatedPreflightStore(
            routeProbeTimeout: 2, installationID: "list",
            routeProbe: { _, _, _ in },
            routeVersionProbe: { _, _, _ in VersionResponse(name: "agentd", version: "test", installationID: "list") }
        )
        app.setTailcatExperimentModeEnabled(true)
        app.setTailcatExperimentEndpoint("http://127.0.0.1:49271")
        let project = makeProject(id: "list")
        let client = MockSessionStoreClient(projects: [project], sessions: [])
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
            sessionListNow: { Date(timeIntervalSince1970: 100) }
        )
        return (app, store, store.ensureWorkspace(for: project), client)
    }

    private func rebuildListRoute(_ app: AppStore) {
        let endpoint = app.tailcatExperimentEndpoint
        app.setTailcatExperimentEndpoint(nil)
        app.setTailcatExperimentEndpoint(endpoint)
    }

    func testUpgradeRejectionAfterInitializeWriteSurvivesLateSessionList() async throws {
        for (status, onReceive) in [(426, false), (426, true), (503, false)] {
            let suite = "TransportStability.Upgrade.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let project = makeProject(id: "upgrade")
            let session = Self.makeStubAppServerConfigSession(config: makeDirectAppServerConfig(project: project))
            defer { session.invalidateAndCancel() }
            // config 成功后，URLSession 的 HTTP Upgrade 失败可在首个 send 或 receive 才暴露。
            let url = try XCTUnwrap(URL(string: "https://gateway.test/api/app-server/ws"))
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: status, httpVersion: nil, headerFields: nil
            ))
            let upgradeError = URLSessionCodexAppServerTransport.mappedTaskError(
                URLError(.badServerResponse), response: response
            )
            let app = AppStore(
                defaults: defaults,
                tokenStore: TokenStore(keychain: TestKeychainOperations()),
                prefersLocalConnection: false,
                agentAPISession: session,
                gatewayProbeTransportFactory: {
                    AutoInitProbeTransport(rejectInitialize: { transport in
                        if onReceive { transport.failReceive(upgradeError) } else { throw upgradeError }
                    })
                }
            )
            app.endpoint = "https://gateway.test"
            app.token = UUID().uuidString
            let client = MockSessionStoreClient(projects: [project], sessions: [])
            let started = AsyncGate()
            let release = AsyncGate()
            client.workspacePageHandler = { _, _ in
                await started.releaseAll()
                await release.wait()
                return SessionsPage(sessions: [])
            }
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            let workspace = store.ensureWorkspace(for: project)
            let fetch = Task { await store.sessionLibraryPage(workspace: workspace, consistency: .authoritative) }
            try await waitUntil { await started.isReleased() }
            let connected = await app.preflightConnection(force: true)
            let rejection = app.connectionStatus
            await release.releaseAll()
            let result = await fetch.value
            XCTAssertFalse(connected)
            XCTAssertNotNil(result.page)
            guard case .failed(let reason) = rejection else { return XCTFail("握手应失败") }
            XCTAssertTrue(reason.contains(upgradeError.localizedDescription))
            if status == 426 {
                XCTAssertEqual(app.connectionStatus, rejection, "握手协议拒绝不能被旧列表校正")
                XCTAssertEqual(app.lastError, reason)
            } else {
                XCTAssertTrue(app.connectionStatus.isConnected, "临时握手失败允许校正")
                XCTAssertNil(app.lastError)
            }
        }
    }

    func testTailcatPreflightProtectsOnlyCurrentRejectedCredentialUntilReverified() async throws {
        let app = makeIsolatedPreflightStore(
            routeProbeTimeout: 2,
            installationID: "test-installation",
            routeProbe: { _, _, _ in },
            routeVersionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "test", installationID: "test-installation")
            }
        )
        let current = try XCTUnwrap(app.authenticatedCredentialFingerprint)
        for fingerprint in ["retired", current] {
            let error = AgentAPIError.credentialsInvalid(status: 401, credentialFingerprint: fingerprint)
            XCTAssertFalse(app.finishConnectionPreflight(
                with: CodexAppServerConnectionError.transport(error),
                usesTailcatExperiment: true
            ))
            app.reconcileStaleFailedConnectionStatusIfLive(expectedHostScope: app.activeHostScope)
            XCTAssertEqual(app.connectionStatus.isConnected, fingerprint != current)
            XCTAssertFalse(app.requiresRePairing)
        }
        let verified = await app.preflightConnection(force: true)
        XCTAssertTrue(verified)
        app.connectionStatus = .failed("transient")
        app.reconcileStaleFailedConnectionStatusIfLive(expectedHostScope: app.activeHostScope)
        XCTAssertTrue(app.connectionStatus.isConnected)
    }

    func testProtocolIncompatibilityPreflightFailureBlocksBusinessSuccessCalibration() async throws {
        let protocolErrors: [Error] = [
            ProtocolCompatibilityError.serverTooOld(serverRevision: 1, minimumServerRevision: 2),
            AgentAPIError.server(status: 426, message: "protocol upgrade required"),
            CodexAppServerConnectionError.transport(AgentAPIError.server(status: 426, message: "ws 426"))
        ]
        for (index, failure) in protocolErrors.enumerated() {
            let store = makeIsolatedPreflightStore(
                routeProbeTimeout: 2,
                installationID: "install-proto-\(index)",
                routeProbe: { _, _, _ in throw failure },
                routeVersionProbe: { _, _, _ in
                    VersionResponse(name: "agentd", version: "1.0.0", installationID: "install-proto-\(index)")
                }
            )
            let connected = await store.preflightConnection(force: true)
            XCTAssertFalse(connected)
            guard case .failed = store.connectionStatus else {
                return XCTFail("协议不兼容预检应落到 .failed")
            }

            store.reconcileStaleFailedConnectionStatusIfLive(expectedHostScope: store.activeHostScope)
            guard case .failed = store.connectionStatus else {
                return XCTFail("协议不兼容（\(failure)）绝不能被业务成功响应洗白为已连接")
            }
        }
    }

    // MARK: - 4. Tailcat Runtime DiscoPing Timeout Budget Alignment

    func testTailcatRuntimeDiscoPingUses18SecondBudgetAndSupportsShortCustomTimeout() async throws {
        let proxy = RecordingTailcatProxy(localEndpoint: "http://127.0.0.1:49300")
        let runtime = TailcatExperimentRuntime(proxyFactory: { _, _, _ in proxy })
        let endpoint = try await runtime.start(address: "tailcat:budget-test", privateKey: "private-key")
        XCTAssertEqual(endpoint, "http://127.0.0.1:49300")

        let defaultPayload = try await runtime.discoPing()
        XCTAssertEqual(defaultPayload.path, "direct")
        XCTAssertEqual(defaultPayload.latencyMillis, 17)

        let fastPayload = try await runtime.discoPing(timeoutSeconds: 4)
        XCTAssertEqual(fastPayload.path, "direct")

        XCTAssertEqual(
            proxy.recordedDiscoPingTimeouts,
            [TailcatExperimentRuntime.defaultDiscoPingTimeoutSeconds, 4]
        )
        XCTAssertEqual(TailcatExperimentRuntime.defaultDiscoPingTimeoutSeconds, 18)
        try await runtime.stop()
    }

    // MARK: - Helpers

    private func makeGatewayRetestFixture() async throws -> (AppStore, AppServerRuntimeBundle, GatewayRetestScript) {
        let suite = "TransportStability.GatewayRetest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let config = makeDirectAppServerConfig(project: makeProject(id: "retest"))
        let session = Self.makeStubAppServerConfigSession(config: config)
        addTeardownBlock { session.invalidateAndCancel() }
        let gateway = GatewayRetestScript()
        let app = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            routeProbeTimeout: 2,
            prefersLocalConnection: false,
            agentAPISession: session,
            gatewayProbeTransportFactory: {
                AutoInitProbeTransport(beforeInitialize: { try await gateway.initialize() })
            }
        )
        let live = try await installReadyRuntime(
            in: app, config: config, installationID: "install-retest", endpoint: "https://gateway.example.invalid"
        )
        return (app, live, gateway)
    }

    private func installReadyRuntime(
        in store: AppStore, config: CodexAppServerConfigResponse, installationID: String, endpoint: String
    ) async throws -> AppServerRuntimeBundle {
        let token = UUID().uuidString
        let target = PreparedConnectionProfileTarget.newProfile(id: "host-reuse", displayName: "Reuse Mac")
        let liveBundle = AppServerRuntimeBundle(
            endpoint: endpoint,
            token: token,
            preparedConfig: config,
            transportFactory: { AutoInitProbeTransport() }
        )
        try await liveBundle.prepareForHostActivation(handshakeTimeout: 2)
        let prepared = PreparedConnectionSettings(
            endpoint: endpoint,
            token: token,
            profileTarget: target,
            installationID: installationID,
            hostContext: PreparedHostContext(
                lease: PreparedHostLease(
                    endpoint: endpoint,
                    installationID: installationID,
                    profileTarget: target,
                    profileRevision: nil,
                    tokenFingerprint: connectionCredentialFingerprint(token)
                ),
                runtimeBundle: liveBundle,
                expiresAt: Date().addingTimeInterval(60)
            )
        )
        _ = try await store.commitConnectionSettings(prepared)
        XCTAssertTrue(store.activeRuntimeBundle === liveBundle)
        return liveBundle
    }

    func testPathHandoffWhileVerifyingTailcatResumesAfterExistingProbe() async throws {
        try await checkBusyTailcatRecovery(changedPath: true)
    }

    func testNetworkReturnDoesNotReadBeforeExistingProbeCompletes() async throws {
        try await checkBusyTailcatRecovery(changedPath: false)
    }

    func testSecondPathTakesOverCancelledTailcatPreflightAfterDebounce() async throws {
        try await checkTailcatPreflightHandoff()
    }

    func testCancelledTailcatRecoveryCannotTakeOverPreflight() async throws {
        try await checkTailcatPreflightHandoff(cancelSuccessor: true)
    }

    func testNewerConnectionFailureBlocksCancelledTailcatPreflightHandoff() async throws {
        try await checkTailcatPreflightHandoff(newerFailure: true)
    }

    func testRetiredHostTimersReleaseTheirHandlesWithoutStartingSubscriptions() async throws {
        let app = makeIsolatedPreflightStore(
            routeProbeTimeout: 2, installationID: "old",
            routeProbe: { _, _, _ in },
            routeVersionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "test", installationID: "old")
            }
        )
        let project = makeProject(id: "retired-timers")
        let client = MockSessionStoreClient(projects: [project], sessions: [])
        let release = AsyncGate()
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            },
            webSocketReconnectSleep: { _ in await release.wait() },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let active = makeSession(id: "watch", projectID: project.id, title: "前台", status: "running", source: "codex")
        let queued = makeSession(id: "later", projectID: project.id, title: "排队", status: "running", source: "codex")
        _ = store.ensureWorkspace(for: project)
        store.selectedProjectID = project.id
        store.upsert(active)
        store.upsert(queued)
        store.setSelectedSessionID(active.id)
        store.connectWebSocket(active)
        store.queuedTurnAwaitingStartSessionIDs.insert(queued.id)
        store.ensureQueuedSessionMonitoring(sessionID: queued.id)
        XCTAssertEqual(sockets.count, 2)
        for socket in sockets { socket.emitStatus(.disconnected) }
        try await waitUntil {
            store.webSocketReconnectTask != nil && store.queuedSessionReconnectTasks[queued.id] != nil
        }
        let activeTimer = try XCTUnwrap(store.webSocketReconnectTask)
        let queuedTimer = try XCTUnwrap(store.queuedSessionReconnectTasks[queued.id])
        _ = try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://new.example.invalid", token: "fixture",
            profileTarget: .newProfile(id: "new", displayName: "New"), installationID: "new"
        ))
        await release.releaseAll()
        await activeTimer.value
        await queuedTimer.value
        XCTAssertNil(store.webSocketReconnectTask)
        XCTAssertNil(store.queuedSessionReconnectTasks[queued.id])
        XCTAssertTrue(client.requestedSessionIDs.isEmpty)
        XCTAssertEqual(sockets.count, 2)
    }

    func testTailcatPreflightFailureDuringCancellationNeverTriggersReplacement() async throws {
        let cases: [(Error, Bool)] = [
            (URLError(.timedOut), false),
            (AgentAPIError.server(status: 403, message: "workspace denied"), false),
            (AgentAPIError.server(status: 403, message: "forbidden"), true),
            (AgentAPIError.credentialsInvalid(status: 401), true),
            (AgentAPIError.server(status: 426, message: "upgrade"), true),
            (CodexAppServerConnectionError.transport(AgentAPIError.server(status: 426, message: "upgrade")), true),
            (ProtocolCompatibilityError.serverTooOld(serverRevision: 1, minimumServerRevision: 2), true),
            (ConnectionProfileError.installationIdentityMismatch(profileName: "test"), true)
        ]
        for (failure, mustKeepRejection) in cases {
            try await checkTailcatPreflightHandoff(failure: failure, mustKeepRejection: mustKeepRejection)
        }
    }

    func testCancelledTailcatWaiterLeavesOwnedProbeRunning() async throws {
        try await checkActiveTailcatWaiter(cancelWaiter: true)
    }

    func testSelectionChangeWhileWaitingBlocksTailcatPreflightHandoff() async throws {
        try await checkActiveTailcatWaiter(cancelWaiter: false)
    }

    private func checkActiveTailcatWaiter(cancelWaiter: Bool) async throws {
        let started = AsyncGate()
        let release = AsyncGate()
        let probes = CallCounter()
        let app = makeIsolatedPreflightStore(
            routeProbeTimeout: 2, installationID: "waiter",
            routeProbe: { _, _, _ in
                await probes.increment()
                await started.releaseAll()
                await release.wait()
                try Task.checkCancellation()
            },
            routeVersionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "test", installationID: "waiter")
            }
        )
        app.setTailcatExperimentModeEnabled(true)
        app.setTailcatExperimentEndpoint("http://127.0.0.1:49253")
        let project = makeProject(id: "waiter")
        let client = MockSessionStoreClient(projects: [project], sessions: [])
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        _ = store.ensureWorkspace(for: project)
        store.selectedProjectID = project.id
        store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(sequence: 1, status: .satisfied))
        let owner = Task { await app.preflightConnection(force: true) }
        try await waitUntil { await started.isReleased() }
        var entered = false
        var finished = false
        let waiter = Task { @MainActor in
            entered = true
            await store.recoverAfterNetworkBecameAvailable(
                pathGeneration: store.networkPathGeneration, hostScope: app.activeHostScope
            )
            finished = true
        }
        try await waitUntil { entered }
        if cancelWaiter {
            waiter.cancel()
            try await waitUntil { finished }
            XCTAssertFalse(owner.isCancelled)
            XCTAssertNotNil(app.runningPreflight)
        } else {
            _ = store.reserveSelectionIntent()
            owner.cancel()
        }
        await release.releaseAll()
        await waiter.value
        let connected = await owner.value
        let count = await probes.value()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(connected, cancelWaiter)
        XCTAssertNil(app.lastError)
        XCTAssertTrue(client.requestedWorkspaceIDs.isEmpty)
    }

    private func checkTailcatPreflightHandoff(
        failure: Error? = nil, mustKeepRejection: Bool = false,
        cancelSuccessor: Bool = false, newerFailure: Bool = false
    ) async throws {
        let started = AsyncGate()
        let releaseProbe = AsyncGate()
        let debouncing = AsyncGate()
        let releaseDebounce = AsyncGate()
        let probes = CallCounter()
        let pages = CallCounter()
        let app = makeIsolatedPreflightStore(
            routeProbeTimeout: 2, installationID: "handoff",
            routeProbe: { _, _, _ in
                await probes.increment()
                guard await probes.value() == 1 else { return }
                await started.releaseAll()
                await releaseProbe.wait()
                if let failure { throw failure }
                try Task.checkCancellation()
            },
            routeVersionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "test", installationID: "handoff")
            }
        )
        app.setTailcatExperimentModeEnabled(true)
        app.setTailcatExperimentEndpoint("http://127.0.0.1:49252")
        let project = makeProject(id: "handoff")
        let client = MockSessionStoreClient(projects: [project], sessions: [])
        client.workspacePageHandler = { _, _ in
            let verified = await MainActor.run { app.hasVerifiedActiveTailcatRoute }
            XCTAssertTrue(verified)
            await pages.increment()
            return SessionsPage(sessions: [])
        }
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
            networkPathChangeDebounceNanoseconds: 1,
            networkPathChangeSleep: { _ in
                await debouncing.releaseAll()
                await releaseDebounce.wait()
            }
        )
        _ = store.ensureWorkspace(for: project)
        store.loadedWorkspaceCatalogScope = app.activeHostScope
        store.selectedProjectID = project.id
        store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(sequence: 1, status: .unsatisfied))
        store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(
            sequence: 2, status: .satisfied,
            pathSignature: NetworkPathSignature(status: .satisfied, usesWiFi: true)
        ))
        let first = try XCTUnwrap(store.networkRecoveryTask)
        try await waitUntil { await started.isReleased() }
        store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(
            sequence: 3, status: .satisfied,
            pathSignature: NetworkPathSignature(status: .satisfied, usesCellular: true)
        ))
        let second = try XCTUnwrap(store.networkRecoveryTask)
        try await waitUntil { await debouncing.isReleased() }
        XCTAssertTrue(first.isCancelled)
        XCTAssertNotNil(app.runningPreflight)
        // 后一次恢复已观察到握手。让旧任务在防抖窗口内完整退出，覆盖只剩 observed 的路径。
        await releaseProbe.releaseAll()
        await first.value
        XCTAssertNil(app.runningPreflight)
        if failure == nil {
            XCTAssertNil(app.lastError)
            XCTAssertEqual(app.connectionStatus, .idle)
        }
        if cancelSuccessor { second.cancel() }
        if newerFailure {
            app.connectionStatus = .failed("newer")
            app.lastError = "newer"
        }
        await releaseDebounce.releaseAll()
        await second.value
        let count = await probes.value()
        let fetched = await pages.value()
        let shouldResume = failure == nil && !cancelSuccessor && !newerFailure
        XCTAssertEqual(count, shouldResume ? 2 : 1)
        XCTAssertEqual(fetched, shouldResume ? 1 : 0)
        XCTAssertEqual(app.hasVerifiedActiveTailcatRoute, shouldResume)
        if let failure {
            if mustKeepRejection {
                let rejected = app.connectionStatus
                guard case .failed = rejected else { return XCTFail("取消时丢失明确拒绝 \(failure)") }
                app.markLiveConnectionEstablished()
                XCTAssertEqual(app.connectionStatus, rejected, "旧连接不能解除拒绝")
            } else {
                XCTAssertEqual(app.connectionStatus, .idle)
                XCTAssertNil(app.lastError)
            }
        }
        if newerFailure {
            XCTAssertEqual(app.connectionStatus, .failed("newer"))
            XCTAssertEqual(app.lastError, "newer")
        } else if failure == nil {
            XCTAssertNil(app.lastError)
        }
    }

    private func checkBusyTailcatRecovery(changedPath: Bool) async throws {
        let started = AsyncGate()
        let release = AsyncGate()
        let probes = CallCounter()
        let app = makeIsolatedPreflightStore(
            routeProbeTimeout: 2, installationID: "busy",
            routeProbe: { _, _, _ in
                await probes.increment()
                await started.releaseAll()
                await release.wait()
            },
            routeVersionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "test", installationID: "busy")
            }
        )
        app.setTailcatExperimentModeEnabled(true)
        app.setTailcatExperimentEndpoint("http://127.0.0.1:49251")
        let project = makeProject(id: "busy")
        let pages = CallCounter()
        let client = MockSessionStoreClient(projects: [project], sessions: [])
        client.workspacePageHandler = { _, _ in
            let verified = await MainActor.run { app.hasVerifiedActiveTailcatRoute }
            XCTAssertTrue(verified, "握手返回前不恢复列表")
            await pages.increment()
            return SessionsPage(sessions: [])
        }
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
            networkPathChangeDebounceNanoseconds: 0
        )
        _ = store.ensureWorkspace(for: project)
        store.loadedWorkspaceCatalogScope = app.activeHostScope
        store.selectedProjectID = project.id
        store.applyNetworkReachabilityStatus(NetworkPathStatusUpdate(sequence: 1, status: .satisfied))
        let preflight = Task { await app.preflightConnection(force: true) }
        try await waitUntil { await started.isReleased() }
        XCTAssertFalse(app.hasVerifiedActiveTailcatRoute)
        // 外层请求已在主执行器开始。只有恢复任务让出主执行器后才允许握手结束。
        let finish = Task { @MainActor in await release.releaseAll() }
        let generation = store.networkPathGeneration
        let scope = app.activeHostScope
        if changedPath {
            await store.recoverAfterNetworkPathChange(pathGeneration: generation, hostScope: scope)
        } else {
            await store.recoverAfterNetworkBecameAvailable(pathGeneration: generation, hostScope: scope)
        }
        await finish.value
        let connected = await preflight.value
        XCTAssertTrue(connected)
        let count = await probes.value()
        let fetched = await pages.value()
        XCTAssertEqual(count, 1, "不重复并发握手")
        XCTAssertEqual(fetched, 1, "等待当前握手完成后应继续项目刷新")
    }

    private func makeIsolatedPreflightStore(
        routeProbeTimeout: TimeInterval,
        installationID: String,
        routeProbe: @escaping ConnectionRouteProbe,
        routeVersionProbe: @escaping ConnectionRouteVersionProbe
    ) -> AppStore {
        let suiteName = "TransportStability.Preflight.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let profile = ConnectionProfile(
            id: "profile-\(installationID)",
            displayName: "Timeout Mac",
            endpoint: "http://100.64.0.77:8787",
            lastSuccessfulAt: nil,
            installationID: installationID
        )
        defaults.set(try? JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try? tokenStore.save("token-\(installationID)", profileID: profile.id)
        return AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            routeProbeTimeout: routeProbeTimeout,
            prefersLocalConnection: false,
            routeProbe: routeProbe,
            routeVersionProbe: routeVersionProbe
        )
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("等待条件满足超时（\(timeout)s）", file: file, line: line)
    }

    private static func makeStubAppServerConfigSession(config: CodexAppServerConfigResponse) -> URLSession {
        StubAppServerConfigURLProtocol.setPayload(try? JSONEncoder().encode(config))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubAppServerConfigURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class SettingsProbeURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let status = request.value(forHTTPHeaderField: "X-Test-Version-Status").flatMap(Int.init),
              let response = HTTPURLResponse(
                  url: url, statusCode: url.path == "/healthz" ? 200 : status,
                  httpVersion: nil, headerFields: ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let body = url.path == "/healthz" ? #"{"ok":true,"version":"test"}"# : #"{"error":"workspace denied"}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class StubAppServerConfigURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var payloadStorage: Data?

    static func setPayload(_ data: Data?) {
        lock.withLock { payloadStorage = data }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let data: Data
        switch request.url?.path {
        case "/healthz":
            data = Data(#"{"ok":true,"version":"test"}"#.utf8)
        case "/api/version":
            let version = VersionResponse(name: "agentd", version: "test", installationID: "install-retest")
            data = (try? JSONEncoder().encode(version)) ?? Data()
        case "/api/app-server/config":
            data = Self.lock.withLock { Self.payloadStorage } ?? Data("{}".utf8)
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "http://127.0.0.1:8787")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Test Doubles

private actor PingSpyCounter {
    private var timeouts: [TimeInterval] = []

    func record(_ timeout: TimeInterval) {
        timeouts.append(timeout)
    }

    func snapshot() -> [TimeInterval] {
        timeouts
    }
}

private final class PingSpyCodexAppServerTransport: CodexAppServerTransport {
    let inner = FakeCodexAppServerTransport()
    private let counter = PingSpyCounter()
    private let pingHandler: @Sendable (TimeInterval) async throws -> Void

    init(pingHandler: @escaping @Sendable (TimeInterval) async throws -> Void) {
        self.pingHandler = pingHandler
    }

    func connect(url: URL, token: String) async throws {
        try await inner.connect(url: url, token: token)
    }

    func send(_ text: String) async throws {
        try await inner.send(text)
    }

    func receive() async throws -> String? {
        try await inner.receive()
    }

    func sendPing(timeout: TimeInterval) async throws {
        await counter.record(timeout)
        try await pingHandler(timeout)
    }

    func close() async {
        await inner.close()
    }

    func pingCallCount() async -> Int {
        await counter.snapshot().count
    }

    func recordedPingTimeouts() async -> [TimeInterval] {
        await counter.snapshot()
    }
}

private actor GatewayRetestScript {
    private(set) var attempts = 0
    private var status: Int? = 426

    func respondWithStatus(_ status: Int?) {
        self.status = status
    }

    func initialize() throws {
        attempts += 1
        if let status {
            throw AgentAPIError.server(status: status, message: "gateway upgrade rejected")
        }
    }
}

private final class AutoInitProbeTransport: CodexAppServerTransport {
    private let inner = FakeCodexAppServerTransport()
    private let rejectInitialize: ((FakeCodexAppServerTransport) throws -> Void)?
    private let beforeInitialize: (@Sendable () async throws -> Void)?

    init(
        rejectInitialize: ((FakeCodexAppServerTransport) throws -> Void)? = nil,
        beforeInitialize: (@Sendable () async throws -> Void)? = nil
    ) {
        self.rejectInitialize = rejectInitialize
        self.beforeInitialize = beforeInitialize
    }

    func connect(url: URL, token: String) async throws {
        try await inner.connect(url: url, token: token)
    }

    func send(_ text: String) async throws {
        try await inner.send(text)
        if let request = try? decodeAppServerRequest(text), request.method == "initialize" {
            try await beforeInitialize?()
            if let rejectInitialize {
                try rejectInitialize(inner)
                return
            }
            let response = CodexAppServerResponse(id: request.id, result: .object([:]), error: nil)
            if let data = try? JSONEncoder().encode(response) {
                inner.enqueue(String(decoding: data, as: UTF8.self))
            }
        }
    }

    func receive() async throws -> String? {
        try await inner.receive()
    }

    func sendPing(timeout: TimeInterval) async throws {}

    func close() async {
        await inner.close()
    }
}

private final class SignatureNetworkPathStatusSource: NetworkPathStatusSource {
    private(set) var currentStatus: NetworkReachabilityStatus
    private(set) var currentPathSignature: NetworkPathSignature?
    var onStatusChange: ((NetworkPathStatusUpdate) -> Void)?
    private var nextSequence: UInt64 = 0

    init(initialStatus: NetworkReachabilityStatus, initialSignature: NetworkPathSignature? = nil) {
        self.currentStatus = initialStatus
        self.currentPathSignature = initialSignature
    }

    func start() {}
    func stop() { onStatusChange = nil }

    func emit(_ status: NetworkReachabilityStatus, signature: NetworkPathSignature?) {
        currentStatus = status
        currentPathSignature = signature
        nextSequence &+= 1
        onStatusChange?(NetworkPathStatusUpdate(
            sequence: nextSequence,
            status: status,
            pathSignature: signature
        ))
    }
}

private actor TimeoutRecorder {
    private var values: [TimeInterval] = []
    func record(_ value: TimeInterval) { values.append(value) }
    func snapshot() -> [TimeInterval] { values }
}

private actor CallCounter {
    private var count = 0
    func increment() { count += 1 }
    func value() -> Int { count }
}

private actor AsyncGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func isReleased() -> Bool {
        released
    }

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func releaseAll() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    func reset() {
        released = false
    }
}
