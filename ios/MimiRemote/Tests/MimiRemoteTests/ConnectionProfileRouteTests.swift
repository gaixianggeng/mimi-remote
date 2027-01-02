import XCTest
@testable import MimiRemote

@MainActor
final class ConnectionProfileRouteTests: XCTestCase {
    func testLegacyTailcatMigratesToFreeCustomRoute() throws {
        let profile = try decodeLegacyProfile(
            endpoint: "http://100.64.0.10:8787",
            route: "tailcat"
        )
        XCTAssertEqual(profile.connectionRoute, .customTailcat)
    }

    func testLegacyConfiguredRouteUsesSavedEndpointWithoutChangingIt() throws {
        let tailscale = try decodeLegacyProfile(
            endpoint: "http://100.64.0.10:8787",
            route: "configured"
        )
        let lan = try decodeLegacyProfile(
            endpoint: "http://192.168.1.20:8787",
            route: "configured"
        )
        let https = try decodeLegacyProfile(
            endpoint: "https://mac.example.com",
            route: "configured"
        )

        XCTAssertEqual(tailscale.connectionRoute, .tailscale)
        XCTAssertEqual(lan.connectionRoute, .lan)
        XCTAssertEqual(https.connectionRoute, .https)
        XCTAssertEqual(tailscale.endpoint, "http://100.64.0.10:8787")
        XCTAssertEqual(lan.endpoint, "http://192.168.1.20:8787")
        XCTAssertEqual(https.endpoint, "https://mac.example.com")
    }

    func testManagedAndCustomPairingProduceDifferentPersistentTypes() async throws {
        let suiteName = "ConnectionProfileRouteTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )

        let managed = try await store.prepareRoutedConnectionSettings(
            endpoint: "http://100.64.0.10:8787",
            activeEndpoint: "http://127.0.0.1:49152",
            tailcatAddress: "tailcat:managed",
            managed: true,
            token: "token",
            selection: .specified(.newProfile(id: "managed", displayName: "Managed"))
        )
        let custom = try await store.prepareRoutedConnectionSettings(
            endpoint: "http://100.64.0.20:8787",
            activeEndpoint: "http://127.0.0.1:49153",
            tailcatAddress: "tailcat:custom",
            token: "token",
            selection: .specified(.newProfile(id: "custom", displayName: "Custom"))
        )

        XCTAssertEqual(managed.route.profileRoute, .managedTailcat)
        XCTAssertEqual(custom.route.profileRoute, .customTailcat)
    }

    func testTemporaryFallbackProbeDoesNotChangeManagedDefault() async throws {
        let suiteName = "ConnectionProfileRouteTests.Fallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        let profile = ConnectionProfile(
            id: "managed-mac",
            displayName: "Managed Mac",
            endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: nil,
            installationID: "10000000-0000-4000-8000-000000000001",
            connectionRoute: .managedTailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        try tokenStore.save("token", profileID: profile.id)
        let store = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )

        let connected = await store.preflightConnection(
            force: true,
            preferredProfileRoute: .tailscale
        )

        XCTAssertTrue(connected)
        XCTAssertEqual(store.activeConnectionProfile?.connectionRoute, .managedTailcat)
        XCTAssertEqual(store.savedFallbackConnectionRoute, .tailscale)
    }

    /// 「连接方式」里「已保存线路」那一项必须报出档案真实的传输方式。
    /// 局域网和 HTTPS 配对的电脑一律显示 Tailscale，等于把当前连接方式说错。
    func testConnectionMethodChoiceReportsSavedRouteTransport() {
        let cases: [(ConnectionProfileRoute?, String)] = [
            (.tailscale, "Tailscale"),
            (.lan, L10n.text("ui.local_network")),
            (.https, "HTTPS")
        ]
        for (route, expected) in cases {
            let options = ConnectionMethodChoice.options(savedRoute: route)
            XCTAssertEqual(options.count, 2)
            XCTAssertEqual(options[0].kind, .saved)
            XCTAssertEqual(options[0].choiceTitle, expected, "\(String(describing: route)) 应显示自身传输方式")
            XCTAssertEqual(options[1].kind, .tailcat)
            XCTAssertEqual(options[1].choiceTitle, L10n.text("ui.custom_tailcat"))
        }

        // 档案尚未落盘时没有可展示的线路名，与设备首页那一行的兜底保持一致。
        XCTAssertEqual(ConnectionMethodChoice.options(savedRoute: nil)[0].choiceTitle, "Tailscale")
    }

    /// 选中态按种类比对：换电脑会换掉标题，但「当前用的是已保存线路」这件事不变。
    func testConnectionMethodChoiceMatchesByKindNotTitle() {
        let lan = ConnectionMethodChoice.options(savedRoute: .lan)[0]
        let https = ConnectionMethodChoice.options(savedRoute: .https)[0]
        XCTAssertNotEqual(lan.choiceTitle, https.choiceTitle)
        XCTAssertEqual(lan, https)
        XCTAssertNotEqual(lan, ConnectionMethodChoice.options(savedRoute: .lan)[1])
    }

    func testDefaultPreflightRetriesSavedRouteWithClaudeOnlyGateway() async throws {
        let suiteName = "ConnectionProfileRouteTests.ClaudeRetry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        let profile = ConnectionProfile(
            id: "claude-managed-mac",
            displayName: "Claude Managed Mac",
            endpoint: "http://100.64.0.10:8787",
            tailscaleDNSName: "claude-managed.tailnet.ts.net",
            lastSuccessfulAt: nil,
            installationID: "10000000-0000-4000-8000-000000000042",
            connectionRoute: .managedTailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        try tokenStore.save("token", profileID: profile.id)
        let fixture = ConnectionProbeHTTPFixture(
            installationID: try XCTUnwrap(profile.installationID),
            failingConfigHosts: ["claude-managed.tailnet.ts.net"]
        )
        defer { fixture.invalidate() }
        let recorder = GatewayProbeURLRecorder()
        let store = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            agentAPISession: fixture.session,
            gatewayProbeTransportFactory: { AutoInitializingGatewayProbeTransport(recorder: recorder) }
        )

        let connected = await store.preflightConnection(force: true, preferredProfileRoute: .tailscale)

        XCTAssertTrue(connected)
        XCTAssertEqual(fixture.configRequestHosts, ["claude-managed.tailnet.ts.net", "100.64.0.10"])
        let probeURLs = await recorder.snapshot()
        XCTAssertEqual(probeURLs.count, 1)
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(probeURLs.first), resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "runtime" })?.value, "claude")
        XCTAssertFalse(probeURLs.contains { $0.absoluteString.contains("runtime=codex") })
    }

    func testDefaultPreflightDistinguishesCancelledHandshakeFromNetworkFailure() async throws {
        let fixture = ConnectionProbeHTTPFixture(installationID: "10000000-0000-4000-8000-000000000043")
        defer { fixture.invalidate() }
        let transports = FakeCodexAppServerTransportPool()
        let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: transports)
        let previousStatus = store.connectionStatus
        let previousError = store.lastError

        // 外层任务仍在运行，只有握手的底层传输被取消。
        let first = Task { await store.preflightConnection(force: true) }
        defer { first.cancel() }
        let cancelled = try await waitForFakeAppServerTransport(in: transports, index: 0)
        _ = try await waitForFakeAppServerRequest(cancelled, method: "initialize")
        cancelled.failReceive(NSError(domain: "ProbeFixture", code: 1, userInfo: [
            NSUnderlyingErrorKey: URLError(.cancelled)
        ]))
        let firstResult = await first.value
        XCTAssertFalse(firstResult)
        XCTAssertEqual(store.connectionStatus, previousStatus)
        XCTAssertEqual(store.lastError, previousError)
        let closes = await cancelled.closeCallCount()
        XCTAssertEqual(closes, 1)

        let second = Task { await store.preflightConnection(force: true) }
        defer { second.cancel() }
        let failed = try await waitForFakeAppServerTransport(in: transports, index: 1)
        _ = try await waitForFakeAppServerRequest(failed, method: "initialize")
        failed.failReceive(URLError(.networkConnectionLost))
        let secondResult = await second.value
        XCTAssertFalse(secondResult)
        let failedCloses = await failed.closeCallCount()
        XCTAssertEqual(failedCloses, 1)
        guard case .failed(let message) = store.connectionStatus else {
            return XCTFail("真实的握手故障仍应在设备页显示")
        }
        XCTAssertEqual(store.lastError, message)
    }

    func testReceiveFailureDuringInitializedClosesOnlyFailedConnection() async throws {
        let transport = ReconnectingGatewayTransport()
        let connection = CodexAppServerConnection(transport: transport, requestTimeout: 10)
        let url = try XCTUnwrap(URL(string: "ws://localhost/"))
        let first = Task { try await connection.connect(url: url, token: "fixture") }
        defer { first.cancel() }
        addTeardownBlock { await transport.finishFirstWrite() }
        let request = try await waitForFakeAppServerRequest(transport.first, method: "initialize")
        transportResponse(transport.first, id: request.id, result: "{}")
        await fulfillment(of: [transport.writingInitialized], timeout: 2)
        transport.first.failReceive(URLError(.networkConnectionLost))
        await fulfillment(of: [transport.firstClosed], timeout: 2)

        // 同一个 connection 和 transport 上先完成重连，再让第一代的 initialized 写入迟到失败。
        try await connectFakeAppServer(connection, transport: transport.second)
        await transport.finishFirstWrite()
        do {
            try await first.value
            XCTFail("旧握手不应成功")
        } catch CodexAppServerConnectionError.transport(let error) {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }
        let firstCloses = await transport.first.closeCallCount()
        let secondCloses = await transport.second.closeCallCount()
        XCTAssertEqual(firstCloses, 1)
        XCTAssertEqual(secondCloses, 0)
        let list = Task { try await connection.send(.init(method: "thread/list"), timeout: 2) }
        let retry = try await waitForFakeAppServerRequest(transport.second, method: "thread/list")
        transportResponse(transport.second, id: retry.id, result: #"{"data":[]}"#)
        let page = try await list.value
        XCTAssertNotNil(page)
        transport.second.failReceive()
        await fulfillment(of: [transport.secondClosed], timeout: 2)
        await connection.disconnect()
        let finalCloses = await transport.second.closeCallCount()
        XCTAssertEqual(finalCloses, 1)
    }

    func testGatewayProbeHonorsItsInitializeTimeoutAndClosesTransport() async throws {
        let transport = FakeCodexAppServerTransport()
        let fixture = ConnectionProbeHTTPFixture(installationID: "10000000-0000-4000-8000-000000000043")
        defer { fixture.invalidate() }
        let finished = expectation(description: "短连接在探测预算内结束")
        let probe = Task {
            defer { finished.fulfill() }
            try await AppStore.defaultConnectionRouteProbe(
                endpoint: "http://127.0.0.1:8787", token: "token", timeout: 0.2,
                session: fixture.session, transportFactory: { transport }
            )
        }
        _ = try await waitForFakeAppServerRequest(transport, method: "initialize")
        await fulfillment(of: [finished], timeout: 3)
        probe.cancel()
        switch await probe.result {
        case .failure(let error):
            guard case let CodexAppServerConnectionError.outcomeUnknown(method, _, cause) = error else {
                return XCTFail("预期已发送的 initialize 握手超时，实际为 \(error)")
            }
            XCTAssertEqual(method, "initialize")
            XCTAssertEqual(cause, L10n.text("ui.request_timed_out_after_sending"))
        case .success:
            XCTFail("未应答的握手不能通过")
        }
        let closes = await transport.closeCallCount()
        XCTAssertGreaterThanOrEqual(closes, 1)
    }

    func testRejectedSettingsRetestKeepsNumberedHostMismatchUntilVerifiedHandshake() async throws {
        let suite = "ConnectionProfileRouteTests.Retest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = ConnectionProbeHTTPFixture(installationID: "first")
        defer { fixture.invalidate() }
        let recorder = GatewayProbeURLRecorder()
        let store = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false, agentAPISession: fixture.session,
            gatewayProbeTransportFactory: { AutoInitializingGatewayProbeTransport(recorder: recorder) }
        )
        for id in ["first", "second"] {
            try await store.commitConnectionSettings(PreparedConnectionSettings(
                endpoint: "https://\(id).example.invalid", token: UUID().uuidString,
                profileTarget: .newProfile(id: id, displayName: "Studio"), installationID: id
            ))
        }
        let rejection = AgentAPIError.server(status: 426, message: "upgrade required")
        XCTAssertFalse(store.finishConnectionPreflight(with: rejection, usesTailcatExperiment: false))

        await store.testConnection(endpoint: store.connectionEndpoint, token: store.token)
        let mismatch = ConnectionProfileError.installationIdentityMismatch(profileName: "Studio (2)")
        XCTAssertEqual(store.lastConnectionTestReport?.stages.last?.kind, .version)
        XCTAssertEqual(store.connectionStatus, .failed(mismatch.localizedDescription))
        XCTAssertTrue(fixture.configRequestHosts.isEmpty)
        store.reconcileStaleFailedConnectionStatusIfLive(expectedHostScope: store.activeHostScope)
        XCTAssertEqual(store.connectionStatus, .failed(mismatch.localizedDescription))
        XCTAssertEqual(store.lastError, mismatch.localizedDescription)
        XCTAssertFalse(store.allowsAutomaticSessionTraffic)

        fixture.respondWithInstallationID("second")
        await store.testConnection(endpoint: store.connectionEndpoint, token: store.token)
        let handshakes = await recorder.snapshot()
        XCTAssertEqual(handshakes.count, 1)
        XCTAssertTrue(store.connectionStatus.isConnected)
        XCTAssertNil(store.lastError)
        XCTAssertTrue(store.allowsAutomaticSessionTraffic)
    }

    func testValidateConnectionUsesClaudeOnlyGateway() async throws {
        let suiteName = "ConnectionProfileRouteTests.Validate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fixture = ConnectionProbeHTTPFixture(
            installationID: "10000000-0000-4000-8000-000000000043"
        )
        defer { fixture.invalidate() }
        let recorder = GatewayProbeURLRecorder()
        let store = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            agentAPISession: fixture.session,
            gatewayProbeTransportFactory: { AutoInitializingGatewayProbeTransport(recorder: recorder) }
        )

        let endpoint = try await store.validateConnection(
            endpoint: "http://100.64.0.11:8787",
            token: "token",
            route: .tailscale
        )

        XCTAssertEqual(endpoint, "http://100.64.0.11:8787")
        let probeURLs = await recorder.snapshot()
        XCTAssertEqual(probeURLs.count, 1)
        XCTAssertTrue(try XCTUnwrap(probeURLs.first).absoluteString.contains("runtime=claude"))
        XCTAssertFalse(probeURLs.contains { $0.absoluteString.contains("runtime=codex") })
    }

    func testCancelledSettingsGatewayHandshakeLeavesNoSampleAndRetriesOnReentry() async throws {
        let fixture = ConnectionProbeHTTPFixture(installationID: "10000000-0000-4000-8000-000000000043")
        defer { fixture.invalidate() }
        let transports = FakeCodexAppServerTransportPool()
        let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: transports)

        let revision = store.connectionStatusRevision
        let firstTest = Task { await store.testConnectionOnFirstSettingsAppearanceIfNeeded() }
        defer { firstTest.cancel() }
        let firstTransport = try await waitForFakeAppServerTransport(in: transports, index: 0)
        _ = try await waitForFakeAppServerRequest(firstTransport, method: "initialize")
        XCTAssertTrue(store.connectionStatus.isConnected)
        XCTAssertEqual(store.connectionStatusRevision, revision)
        firstTest.cancel()
        let attempted = await firstTest.value
        XCTAssertTrue(attempted)
        XCTAssertNil(store.lastConnectionTestReport)
        XCTAssertNil(store.lastConnectionTestDurationMillis)
        XCTAssertTrue(store.recentConnectionTestReports.isEmpty)

        let repeatedTest = Task { await store.testConnectionOnFirstSettingsAppearanceIfNeeded() }
        defer { repeatedTest.cancel() }
        let secondTransport = try await waitForFakeAppServerTransport(in: transports, index: 1)
        let initialize = try await waitForFakeAppServerRequest(secondTransport, method: "initialize")
        transportResponse(secondTransport, id: initialize.id, result: #"{"userAgent":"fixture"}"#)
        let retried = await repeatedTest.value
        XCTAssertTrue(retried)
        let acceptedReport = try XCTUnwrap(store.lastConnectionTestReport)
        XCTAssertNil(acceptedReport.failedStage)
        XCTAssertEqual(store.lastConnectionTestDurationMillis, acceptedReport.totalMillis)
        XCTAssertEqual(store.recentConnectionTestReports, [acceptedReport])
        XCTAssertEqual(store.connectionStatusRevision, revision)
    }

    func testSettingsMeasurementDistinguishesTimeoutFromCredentialRejection() async throws {
        for rejection in [false, true] {
            let fixture = ConnectionProbeHTTPFixture(installationID: UUID().uuidString)
            defer { fixture.invalidate() }
            let transports = FakeCodexAppServerTransportPool()
            let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: transports)
            let test = Task { await store.testConnectionOnFirstSettingsAppearanceIfNeeded() }
            defer { test.cancel() }
            let transport = try await waitForFakeAppServerTransport(in: transports, index: 0)
            _ = try await waitForFakeAppServerRequest(transport, method: "initialize")
            XCTAssertTrue(store.connectionStatus.isConnected)
            if rejection {
                transport.failReceive(AgentAPIError.credentialsInvalid(status: 401))
            } else {
                transport.failReceive(URLError(.timedOut))
            }
            _ = await test.value
            XCTAssertEqual(store.connectionStatus.isConnected, !rejection)
            XCTAssertNotNil(store.lastConnectionTestReport?.failedStage)
        }
    }

    func testWrappedConnectionDiagnosticCancellationDoesNotReplacePreviousReport() async throws {
        let fixture = ConnectionProbeHTTPFixture(installationID: "10000000-0000-4000-8000-000000000043")
        defer { fixture.invalidate() }
        let transports = FakeCodexAppServerTransportPool()
        let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: transports)
        let previousReport = ConnectionTestReport(startedAt: .distantPast, totalMillis: 45, stages: [])
        store.lastConnectionTestReport = previousReport
        store.lastConnectionTestDurationMillis = previousReport.totalMillis
        store.recentConnectionTestReports = [previousReport]

        let test = Task { await store.testConnection(endpoint: store.endpoint, token: store.token) }
        defer { test.cancel() }
        let transport = try await waitForFakeAppServerTransport(in: transports, index: 0)
        _ = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transport.failReceive(NSError(domain: "DiagnosticFixture", code: 1, userInfo: [
            NSUnderlyingErrorKey: URLError(.cancelled)
        ]))
        guard case .cancelled = await test.value else {
            return XCTFail("包装后的传输层取消不能当作失败")
        }
        XCTAssertEqual(store.lastConnectionTestReport, previousReport)
        XCTAssertEqual(store.lastConnectionTestDurationMillis, previousReport.totalMillis)
        XCTAssertEqual(store.recentConnectionTestReports, [previousReport])
    }

    func testConnectionDiagnosticPublishesGenuineGatewayFailure() async throws {
        let fixture = ConnectionProbeHTTPFixture(installationID: "10000000-0000-4000-8000-000000000043")
        defer { fixture.invalidate() }
        let transports = FakeCodexAppServerTransportPool()
        let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: transports)

        let test = Task { await store.testConnection(endpoint: store.endpoint, token: store.token) }
        defer { test.cancel() }
        let transport = try await waitForFakeAppServerTransport(in: transports, index: 0)
        _ = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transport.failReceive(URLError(.networkConnectionLost))
        guard case .finished(let result) = await test.value else {
            return XCTFail("真实链路失败应完成诊断")
        }
        let report = try XCTUnwrap(result)
        XCTAssertEqual(report.failedStage?.kind, .appServerGateway)
        XCTAssertEqual(store.lastConnectionTestReport, report)
        XCTAssertEqual(store.lastConnectionTestDurationMillis, report.totalMillis)
        XCTAssertEqual(store.recentConnectionTestReports, [report])
        guard case .failed = store.connectionStatus else {
            return XCTFail("设备状态应反映真实失败")
        }
    }

    func testCancelledDiagnosticStillRecordsKnownCredentialFailureForCurrentHost() async throws {
        try await withGatedGatewayCredentialFailure { store, test in
            test.cancel()
            guard case .finished(let result) = await test.value else {
                return XCTFail("取消补充诊断不能覆盖当前主机已经收到的 401")
            }
            let report = try XCTUnwrap(result)
            XCTAssertEqual(report.failedStage?.kind, .appServerGateway)
            XCTAssertEqual(store.lastConnectionTestReport, report)
            XCTAssertEqual(store.recentConnectionTestReports, [report])
            guard case .failed(let message) = store.connectionStatus else {
                return XCTFail("当前主机应保留明确的凭据错误")
            }
            XCTAssertTrue(message.contains(ConnectionTerminationStatus.credentialsInvalid.message))
            XCTAssertEqual(store.lastError, message)
        }
    }

    func testCancelledDiagnosticCannotPublishKnownFailureAfterHostSwitch() async throws {
        try await withGatedGatewayCredentialFailure { store, test in
            let sourceScope = store.activeHostScope
            _ = try await store.commitConnectionSettings(PreparedConnectionSettings(
                endpoint: "http://100.64.0.12:8787",
                token: "second-fixture-token",
                profileTarget: .newProfile(id: "fixture-host-b", displayName: "Fixture B"),
                installationID: "10000000-0000-4000-8000-000000000044"
            ))
            XCTAssertNotEqual(store.activeHostScope, sourceScope)
            let connectedStatus = store.connectionStatus
            let previousReport = ConnectionTestReport(startedAt: .distantPast, totalMillis: 45, stages: [])
            store.lastConnectionTestReport = previousReport
            store.lastConnectionTestDurationMillis = previousReport.totalMillis
            store.recentConnectionTestReports = [previousReport]
            test.cancel()
            guard case .cancelled = await test.value else {
                return XCTFail("切换主机后应丢弃旧连接诊断")
            }
            XCTAssertEqual(store.connectionStatus, connectedStatus)
            XCTAssertNil(store.lastError)
            XCTAssertEqual(store.lastConnectionTestReport, previousReport)
            XCTAssertEqual(store.lastConnectionTestDurationMillis, previousReport.totalMillis)
            XCTAssertEqual(store.recentConnectionTestReports, [previousReport])
        }
    }

    private func withGatedGatewayCredentialFailure(
        verify: (AppStore, Task<ConnectionTestOutcome, Never>) async throws -> Void
    ) async throws {
        let installationID = "10000000-0000-4000-8000-000000000043"
        let fixture = ConnectionProbeHTTPFixture(installationID: installationID)
        defer { fixture.invalidate() }
        let transports = FakeCodexAppServerTransportPool()
        let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: transports)
        _ = try await store.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: store.endpoint,
            token: store.token,
            profileTarget: .newProfile(id: "fixture-host-a", displayName: "Fixture A"),
            installationID: installationID
        ))
        let test = Task { await store.testConnection(endpoint: store.endpoint, token: store.token) }
        defer { test.cancel() }
        let transport = try await waitForFakeAppServerTransport(in: transports, index: 0)
        _ = try await waitForFakeAppServerRequest(transport, method: "initialize")
        let collectingDiagnostics = expectation(description: "收到网关错误后等待补充诊断")
        fixture.holdNextRelayProbe(collectingDiagnostics)
        transport.failReceive(AgentAPIError.credentialsInvalid(status: 401))
        await fulfillment(of: [collectingDiagnostics], timeout: 3)
        try await verify(store, test)
    }

    private func agyChannel(available: Bool) -> CodexAppServerChannelMetadata {
        CodexAppServerChannelMetadata(
            id: "agy", runtimeID: "agy", title: "Antigravity", provider: "agy",
            type: "agy_acp_adapter", protocolName: "app_server_jsonrpc_stdio_v1",
            enabled: true, gatewayWSURL: "ws://localhost:8787/api/app-server/ws?runtime=agy",
            gatewayAvailable: available, managed: false, experimental: true, lifecycle: nil, bridge: nil,
            methods: ["initialize", "initialized", "thread/list", "thread/read", "thread/turns/list", "thread/items/list"],
            capabilities: nil
        )
    }

    private func agyProbeFixture(
        installationID: String, withNative: Bool, withClaude: Bool = false
    ) -> ConnectionProbeHTTPFixture {
        let agy = agyChannel(available: true)
        var channels = [agy]
        if withClaude { channels.append(makeClaudeChannelMetadata()) }
        if withNative { channels.append(makeNativeChannel(enabled: true)) }
        let fixture = ConnectionProbeHTTPFixture(installationID: installationID, channels: channels)
        addTeardownBlock { fixture.invalidate() }
        return fixture
    }

    private func rejectAgyHandshake(_ transports: FakeCodexAppServerTransportPool) async throws {
        let gateway = try await waitForFakeAppServerTransport(in: transports, index: 0)
        _ = try await waitForFakeAppServerRequest(gateway, method: "initialize")
        gateway.enqueue(#"{"id":null,"error":{"code":-32081,"message":"busy","data":{"code":"AGY_ADAPTER_LIMIT_EXCEEDED"}}}"#)
    }

    func testVerifiedHostActivationCanUseNativeAssistantWhenAgyIsFull() async throws {
        let fixture = agyProbeFixture(installationID: "test-installation", withNative: true)
        let gateway = FakeCodexAppServerTransportPool()
        let native = FakeHarnessSessionClient()
        let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: gateway, harness: native)
        let task = Task {
            try await store.prepareConnectionSettings(
                endpoint: store.endpoint, token: store.token, selection: .specified(.newProfile(id: "b", displayName: "Test"))
            )
        }
        defer { task.cancel() }
        try await rejectAgyHandshake(gateway)
        let prepared = try await task.value
        XCTAssertEqual(native.channelAvailableCallCount, 1)
        XCTAssertNil(store.currentAgyListError, "候选的故障不能提前发布到当前电脑")
        _ = try await store.commitConnectionSettings(prepared)
        XCTAssertTrue(store.connectionStatus.isConnected)
        XCTAssertEqual(store.activeConnectionProfile?.installationID, "test-installation")
        XCTAssertEqual(store.currentAgyListError, L10n.text("ui.workspace_agy_connection_limit"))
        XCTAssertNil(store.lastError)
    }

    func testHostActivationRequiresWorkingAlternativeAfterAgyFailure() async throws {
        let fixture = agyProbeFixture(installationID: "test-installation", withNative: true)
        let gateway = FakeCodexAppServerTransportPool()
        let native = FakeHarnessSessionClient()
        native.channelAvailableResult = .success(false)
        let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: gateway, harness: native)
        let task = Task { try await store.prepareConnectionSettings(endpoint: store.endpoint, token: store.token) }
        defer { task.cancel() }
        try await rejectAgyHandshake(gateway)
        do {
            let prepared = try await task.value
            await prepared.hostContext?.discard()
            XCTFail("替代助手离线时不能激活")
        } catch {
            XCTAssertEqual(native.channelAvailableCallCount, 1)
            XCTAssertNil(store.currentAgyListError)
        }
    }

    func testHostActivationInitializesAvailableClaudeAfterAgyFailure() async throws {
        let fixture = agyProbeFixture(installationID: "test-installation", withNative: false, withClaude: true)
        try await checkClaudeFallbackAfterAgyFailure(fixture)
    }

    func testHostActivationUsesProviderWhenLegacyClaudeChannelHasOpaqueID() async throws {
        let channel = makeClaudeChannelMetadata(id: "legacy-channel", runtimeID: nil)
        let fixture = ConnectionProbeHTTPFixture(
            installationID: "first", channels: [agyChannel(available: true), channel]
        )
        defer { fixture.invalidate() }
        try await checkClaudeFallbackAfterAgyFailure(fixture)
    }

    private func checkClaudeFallbackAfterAgyFailure(_ fixture: ConnectionProbeHTTPFixture) async throws {
        let gateway = FakeCodexAppServerTransportPool()
        let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: gateway)
        let task = Task { try await store.prepareConnectionSettings(endpoint: store.endpoint, token: store.token) }
        defer { task.cancel() }
        try await rejectAgyHandshake(gateway)
        let alternate = try await waitForFakeAppServerTransport(in: gateway, index: 1)
        let initialize = try await waitForFakeAppServerRequest(alternate, method: "initialize")
        transportResponse(alternate, id: initialize.id, result: #"{"userAgent":"fixture"}"#)
        let prepared = try await task.value
        XCTAssertNotNil(prepared.hostContext?.agyFailureMessage)
        XCTAssertNil(store.currentAgyListError)
        await prepared.hostContext?.discard()
    }

    func testAgyOnlyHostCannotClaimAReadyAlternative() async throws {
        let fixture = agyProbeFixture(installationID: "test-installation", withNative: false)
        let gateway = FakeCodexAppServerTransportPool()
        let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: gateway, harness: FakeHarnessSessionClient())
        let task = Task { try await store.prepareConnectionSettings(endpoint: store.endpoint, token: store.token) }
        defer { task.cancel() }
        try await rejectAgyHandshake(gateway)
        do {
            let prepared = try await task.value
            await prepared.hostContext?.discard()
            XCTFail("没有其他可用助手时不能误报预热成功")
        } catch {
            XCTAssertTrue(CodexAppServerConnectionError.isAgyAdapterFailure(error))
        }
        XCTAssertNil(store.currentAgyListError)
    }

    func testManualTestPreservesVerifiedHostAndKeepsAgyGatewayDiagnostic() async throws {
        for verified in [true, false] {
            let fixture = agyProbeFixture(installationID: verified ? "original" : "different", withNative: true)
            let gateway = FakeCodexAppServerTransportPool()
            let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: gateway)
            _ = try await store.commitConnectionSettings(PreparedConnectionSettings(
                endpoint: store.endpoint, token: store.token,
                profileTarget: .newProfile(id: "fixture", displayName: "Test"), installationID: "original"
            ))
            let task = Task { await store.testConnection(endpoint: store.endpoint, token: store.token) }
            defer { task.cancel() }
            try await rejectAgyHandshake(gateway)
            guard case .finished(let report) = await task.value else { return XCTFail("应保留诊断") }
            XCTAssertEqual(report?.failedStage?.kind, .appServerGateway)
            XCTAssertEqual(store.connectionStatus.isConnected, verified)
            XCTAssertEqual(store.currentAgyListError, verified ? L10n.text("ui.workspace_agy_connection_limit") : nil)
        }
    }

    func testSpeedTestUsesActiveDNSAndRetainsTheVerifiedHostWhenAgyIsFull() async throws {
        let fixture = agyProbeFixture(installationID: "original", withNative: true)
        let gateway = FakeCodexAppServerTransportPool()
        let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: gateway)
        let dns = "studio.example.ts.net"
        let activeEndpoint = "http://\(dns):8787"
        _ = try await store.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: store.endpoint, activeEndpoint: activeEndpoint, token: store.token,
            profileTarget: .newProfile(id: "fixture", displayName: "Test"), installationID: "original",
            tailscaleDNSName: dns
        ))
        XCTAssertNotEqual(store.endpoint, store.connectionEndpoint)
        let endpoint = try XCTUnwrap(ConnectionTestRoute.tailscale.probeEndpoint(in: store, tailcatEnabled: false))
        XCTAssertNil(ConnectionTestRoute.tailcat.probeEndpoint(in: store, tailcatEnabled: false))
        XCTAssertEqual(endpoint, activeEndpoint)
        let task = Task { await store.testConnection(endpoint: endpoint, token: store.token) }
        defer { task.cancel() }
        try await rejectAgyHandshake(gateway)
        guard case .finished(let report) = await task.value else { return XCTFail("应保留测速结果") }
        XCTAssertEqual(report?.failedStage?.kind, .appServerGateway)
        XCTAssertTrue(store.connectionStatus.isConnected)
        XCTAssertEqual(store.currentAgyListError, L10n.text("ui.workspace_agy_connection_limit"))
        XCTAssertEqual(fixture.configRequestHosts, [dns])
    }

    func testRetryReadsFreshAgyConfigOnCommittedWarmConnection() async throws {
        let claude = makeClaudeChannelMetadata()
        let fixture = ConnectionProbeHTTPFixture(
            installationID: "first", channels: [agyChannel(available: false), claude]
        )
        defer { fixture.invalidate() }
        let gateway = FakeCodexAppServerTransportPool()
        let store = try makeConnectionDiagnosticStore(fixture: fixture, transports: gateway)
        let task = Task { try await store.prepareConnectionSettings(endpoint: store.endpoint, token: store.token) }
        defer { task.cancel() }
        let active = try await waitForFakeAppServerTransport(in: gateway, index: 0)
        let initialize = try await waitForFakeAppServerRequest(active, method: "initialize")
        transportResponse(active, id: initialize.id, result: #"{"userAgent":"fixture"}"#)
        let prepared = try await task.value
        _ = try await store.commitConnectionSettings(prepared)
        let bundle = try XCTUnwrap(store.activeRuntimeBundle)
        let before = try await bundle.channelAvailable(runtimeProvider: "agy")
        XCTAssertFalse(before)
        XCTAssertEqual(fixture.configRequestHosts.count, 1, "激活应复用预热配置")

        fixture.setChannels([agyChannel(available: true), claude])
        try await bundle.refreshConfiguration()
        let available = try await bundle.channelAvailable(runtimeProvider: "agy")
        XCTAssertEqual(fixture.configRequestHosts.count, 2)
        guard available else { return XCTFail("重试必须反映刚恢复的通道") }
        let runtime = try bundle.runtime(for: "agy")
        let list = Task { try await runtime.sessionsPage(projectID: "claude-only-probe", cursor: nil, limit: 10) }
        defer { list.cancel() }
        let recovered = try await waitForFakeAppServerTransport(in: gateway, index: 1)
        let start = try await waitForFakeAppServerRequest(recovered, method: "initialize")
        transportResponse(recovered, id: start.id, result: #"{"userAgent":"fixture"}"#)
        let request = try await waitForFakeAppServerRequest(recovered, method: "thread/list")
        transportResponse(recovered, id: request.id, result: #"{"data":[],"nextCursor":null}"#)
        let page = try await list.value
        XCTAssertTrue(page.sessions.isEmpty)
        XCTAssertTrue(store.connectionStatus.isConnected)
    }

    func testOfflineAgyAndUnavailableNativeDoNotActivateEmptyHost() async throws {
        try await checkOfflineAgyWithUnavailableNative(enabled: true)
    }

    func testOfflineAgyWithoutLegacyEnabledFlagRequiresWorkingNative() async throws {
        try await checkOfflineAgyWithUnavailableNative(enabled: nil)
    }

    func testExplicitlyDisabledAgyDoesNotRequireNativeFallbackProbe() async throws {
        try await checkOfflineAgyWithUnavailableNative(enabled: false)
    }

    private func checkOfflineAgyWithUnavailableNative(enabled: Bool?) async throws {
        var agy = agyChannel(available: false)
        agy.enabled = enabled
        let fixture = ConnectionProbeHTTPFixture(
            installationID: "first", channels: [agy, makeNativeChannel(enabled: true)]
        )
        defer { fixture.invalidate() }
        let native = FakeHarnessSessionClient()
        native.channelAvailableResult = .success(false)
        let store = try makeConnectionDiagnosticStore(
            fixture: fixture, transports: FakeCodexAppServerTransportPool(), harness: native
        )
        do {
            let candidate = try await store.prepareConnectionSettings(endpoint: store.endpoint, token: store.token)
            await candidate.hostContext?.discard()
            XCTAssertEqual(enabled, false, "仅有原生入口不代表电脑可用")
        } catch {
            if enabled == false { throw error }
        }
        XCTAssertEqual(native.channelAvailableCallCount, enabled == false ? 0 : 1)
        XCTAssertNil(store.currentAgyListError)
    }

    private func makeConnectionDiagnosticStore(
        fixture: ConnectionProbeHTTPFixture,
        transports: FakeCodexAppServerTransportPool,
        harness: FakeHarnessSessionClient? = nil
    ) throws -> AppStore {
        let suiteName = "ConnectionDiagnostic.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            routeProbeTimeout: 10,
            prefersLocalConnection: false,
            agentAPISession: fixture.session,
            gatewayProbeTransportFactory: { transports.make() },
            gatewayTransportFactory: { transports.make() },
            nativeHarnessFactory: { _, _ in harness }
        )
        store.endpoint = "http://100.64.0.11:8787"
        store.token = "fixture-token"
        store.connectionStatus = .connected("fixture")
        return store
    }

    private func decodeLegacyProfile(endpoint: String, route: String) throws -> ConnectionProfile {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": "legacy",
            "displayName": "Legacy Mac",
            "endpoint": endpoint,
            "connectionRoute": route,
            "revision": 0,
        ])
        return try JSONDecoder().decode(ConnectionProfile.self, from: data)
    }
}

private final class ConnectionProbeHTTPFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var requestedConfigHosts: [String] = []
    private var heldRelayProbe: XCTestExpectation?
    private var installationID: String
    private var channels: [CodexAppServerChannelMetadata]

    func setChannels(_ value: [CodexAppServerChannelMetadata]) {
        lock.withLock { channels = value }
    }
    private let failingConfigHosts: Set<String>
    private let fixtureID: String
    let session: URLSession

    init(
        installationID: String, failingConfigHosts: Set<String> = [],
        channels: [CodexAppServerChannelMetadata] = [makeClaudeChannelMetadata()]
    ) {
        self.channels = channels
        self.installationID = installationID
        self.failingConfigHosts = failingConfigHosts
        let configuration = URLSessionConfiguration.ephemeral
        fixtureID = UUID().uuidString
        configuration.protocolClasses = [ConnectionProbeURLProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Mimi-Probe-Fixture": fixtureID]
        session = URLSession(configuration: configuration)
        ConnectionProbeURLProtocol.register(fixtureID: fixtureID, fixture: self)
    }

    func invalidate() {
        ConnectionProbeURLProtocol.unregister(fixtureID: fixtureID)
        session.invalidateAndCancel()
    }

    var configRequestHosts: [String] {
        lock.withLock { requestedConfigHosts }
    }

    func respondWithInstallationID(_ value: String) {
        lock.withLock { installationID = value }
    }

    func holdNextRelayProbe(_ began: XCTestExpectation) {
        lock.withLock { heldRelayProbe = began }
    }

    func shouldHold(_ request: URLRequest) -> Bool {
        guard request.url?.path == "/api/diagnostics/relay" else { return false }
        let held = lock.withLock {
            let pending = heldRelayProbe
            heldRelayProbe = nil
            return pending
        }
        held?.fulfill()
        return held != nil
    }

    func response(for request: URLRequest) throws -> (Int, Data) {
        let url = try XCTUnwrap(request.url)
        let host = url.host ?? ""
        switch url.path {
        case "/healthz":
            return (200, try JSONEncoder().encode(HealthResponse(ok: true, version: "0.1.0")))
        case "/api/version":
            return (200, try JSONEncoder().encode(VersionResponse(
                name: "agentd",
                version: "0.1.0",
                installationID: lock.withLock { installationID },
                platform: "macos"
            )))
        case "/api/app-server/config":
            lock.withLock { requestedConfigHosts.append(host) }
            guard !failingConfigHosts.contains(host) else {
                return (503, Data(#"{"error":"route unavailable"}"#.utf8))
            }
            let project = makeProject(id: "claude-only-probe")
            return (200, try JSONEncoder().encode(makeDirectAppServerConfig(
                project: project,
                gatewayAvailable: false,
                channels: lock.withLock { channels }
            )))
        default:
            return (404, Data(#"{"error":"not found"}"#.utf8))
        }
    }
}

private final class ConnectionProbeURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var fixtures: [String: ConnectionProbeHTTPFixture] = [:]

    static func register(fixtureID: String, fixture: ConnectionProbeHTTPFixture) {
        lock.withLock { fixtures[fixtureID] = fixture }
    }

    static func unregister(fixtureID: String) {
        _ = lock.withLock { fixtures.removeValue(forKey: fixtureID) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let fixtureID = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Mimi-Probe-Fixture"))
            // invalidateAndCancel 不等待已排队的 startLoading。注销后的请求属于上一轮测试。
            guard let fixture = Self.lock.withLock({ Self.fixtures[fixtureID] }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
                return
            }
            if fixture.shouldHold(request) { return }
            let (status, data) = try fixture.response(for: request)
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url),
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

func makeAutoInitializingGatewayTransport() -> CodexAppServerTransport {
    AutoInitializingGatewayProbeTransport(recorder: GatewayProbeURLRecorder())
}

private actor GatewayProbeURLRecorder {
    private var urls: [URL] = []

    func record(_ url: URL) { urls.append(url) }
    func snapshot() -> [URL] { urls }
}

private actor ReconnectingGatewayTransport: CodexAppServerTransport {
    nonisolated let first = FakeCodexAppServerTransport()
    nonisolated let second = FakeCodexAppServerTransport()
    nonisolated let writingInitialized = XCTestExpectation(description: "旧握手正在发送 initialized")
    nonisolated let firstClosed = XCTestExpectation(description: "接收失败应立即关闭旧传输")
    nonisolated let secondClosed = XCTestExpectation(description: "已就绪的连接接收失败也要关闭")
    private var firstWrite: CheckedContinuation<Void, Never>?
    private var current: FakeCodexAppServerTransport?

    func connect(url: URL, token: String) async throws {
        current = current == nil ? first : second
    }

    func send(_ text: String) async throws {
        let socket = try XCTUnwrap(current)
        try await socket.send(text)
        if socket === first, (try? decodeAppServerNotification(text))?.method == "initialized" {
            await withCheckedContinuation { continuation in
                firstWrite = continuation
                writingInitialized.fulfill()
            }
            throw URLError(.networkConnectionLost)
        }
    }

    func finishFirstWrite() {
        firstWrite?.resume()
        firstWrite = nil
    }

    func receive() async throws -> String? {
        try await current?.receive()
    }

    func close() async {
        let socket = current
        await socket?.close()
        if socket === first { firstClosed.fulfill() }
        if socket === second { secondClosed.fulfill() }
    }
}

private final class AutoInitializingGatewayProbeTransport: CodexAppServerTransport {
    private let recorder: GatewayProbeURLRecorder
    private let continuation: AsyncThrowingStream<String, Error>.Continuation
    private var iterator: AsyncThrowingStream<String, Error>.Iterator

    init(recorder: GatewayProbeURLRecorder) {
        self.recorder = recorder
        var captured: AsyncThrowingStream<String, Error>.Continuation?
        let stream = AsyncThrowingStream<String, Error> { captured = $0 }
        continuation = captured!
        iterator = stream.makeAsyncIterator()
    }

    func connect(url: URL, token: String) async throws {
        await recorder.record(url)
    }

    func send(_ text: String) async throws {
        guard let request = try? decodeAppServerRequest(text), request.method == "initialize" else { return }
        continuation.yield(#"{"id":\#(try jsonFragment(for: request.id)),"result":{"userAgent":"fake-claude","platformFamily":"macos"}}"#)
    }

    func receive() async throws -> String? { try await iterator.next() }
    func close() async { continuation.finish() }
}
