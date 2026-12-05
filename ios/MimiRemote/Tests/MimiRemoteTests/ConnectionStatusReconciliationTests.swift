import XCTest
@testable import MimiRemote

/// 设备页显示的连接状态必须收敛到事实：探测被取消不算「未连接」，
/// 会话通道连上就是「已连接」，首页线路行只写直连/中转和延迟。
@MainActor
final class ConnectionStatusReconciliationTests: XCTestCase {
    func testDeviceStatusTracksStartupAndForegroundWithoutADeadline() throws {
        let suite = "DeviceConnectionPresentation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = ConnectionProfile(
            id: "test-mac", displayName: "Mac", endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: nil, connectionRoute: .customTailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let vault = TokenStore(keychain: TestKeychainOperations())
        try vault.save("token", profileID: profile.id)
        let app = AppStore(defaults: defaults, tokenStore: vault, prefersLocalConnection: false)
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        func card(_ phase: DeviceConnectionPhase) -> DeviceConnectionPresentation {
            DeviceConnectionPresentation(appStore: app, sessionStore: store, phase: phase)
        }

        XCTAssertFalse(store.isConnectionWarmUpActive)
        XCTAssertEqual(card(.startup).status, .testing, "Root 启动任务之前的第一帧")
        let warmUp = store.beginConnectionWarmUp()
        app.connectionStatus = .failed("HTTP 请求失败")
        app.lastError = "HTTP 请求失败"
        XCTAssertEqual(card(.settled).status, .testing, "只要实际的启动重试还在运行，就继续显示连接中")
        XCTAssertNotNil(card(.settled).pendingRouteTitle)
        app.markLiveConnectionEstablished()
        XCTAssertTrue(card(.startup).status.isConnected, "首屏数据加载中也立即显示已验证的成功")
        XCTAssertNil(card(.startup).pendingRouteTitle)
        XCTAssertEqual(card(.restoringRoute).status, .testing, "回前台选路期间不采用后台前的连接结论")
        store.endConnectionWarmUp(warmUp)
        app.connectionStatus = .failed("unreachable")
        XCTAssertEqual(card(.settled).status, .failed("unreachable"))
        XCTAssertNil(card(.settled).pendingRouteTitle)

        store.networkReachabilityStatus = .unsatisfied
        XCTAssertEqual(card(.startup).title, L10n.text("ui.offline"))
        XCTAssertEqual(card(.restoringRoute).terminalExplanation, L10n.text("ui.connection_diagnosis_no_network"))
        XCTAssertEqual(card(.restoringRoute).blockingDiagnosis?.steps.map(\.status), [.failed, .unknown, .unknown])
        app.markCredentialsInvalid()
        XCTAssertEqual(card(.startup).title, ConnectionTerminationStatus.credentialsInvalid.title)
        XCTAssertEqual(card(.startup).terminalExplanation, ConnectionTerminationStatus.credentialsInvalid.message)
        XCTAssertEqual(card(.startup).blockingDiagnosis?.steps, [])
    }

    func testLiveConnectionCannotOverrideFailedInstallationVerification() async throws {
        let suite = "LateInstallationCheck.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = ConnectionProfile(
            id: "test-mac", displayName: "Mac", endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: nil, installationID: "expected"
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token", profileID: profile.id)
        let gateway = AsyncStream<Void>.makeStream()
        let identity = AsyncStream<Void>.makeStream()
        let gatewayStarted = expectation(description: "已发出网关握手")
        let identityStarted = expectation(description: "网关仍在握手时已发出身份请求")
        let store = AppStore(
            defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false,
            routeProbe: { _, _, _ in
                gatewayStarted.fulfill()
                for await _ in gateway.stream { break }
            }, routeVersionProbe: { _, _, _ in
                identityStarted.fulfill()
                for await _ in identity.stream { break }
                return VersionResponse(name: "agentd", version: "test", installationID: "different")
            }
        )
        let preflight = Task { await store.preflightConnection() }
        await fulfillment(of: [gatewayStarted, identityStarted], timeout: 2)
        XCTAssertEqual(store.connectionStatus, .testing)
        gateway.continuation.finish()
        store.markLiveConnectionEstablished()
        identity.continuation.finish()

        let connected = await preflight.value
        XCTAssertFalse(connected)
        let mismatch = ConnectionProfileError.installationIdentityMismatch(profileName: "Mac")
        XCTAssertEqual(store.connectionStatus, .failed(mismatch.localizedDescription))
    }

    func testRouteChangeDoesNotLeaveAnAbandonedPreflightTesting() async throws {
        let gate = TailcatLocalProbeGate()
        let store = AppStore(
            defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
            tokenStore: TokenStore(keychain: TestKeychainOperations()), prefersLocalConnection: false,
            routeProbe: { _, _, _ in _ = await gate.probe() }
        )
        store.endpoint = "http://100.64.0.10:8787"
        store.token = "token"
        store.connectionStatus = .connected("previous route")
        let preflight = Task { await store.preflightConnection(force: true) }
        await gate.waitForProbe()
        store.setTailcatExperimentModeEnabled(true)
        await gate.finish(true)
        let connected = await preflight.value
        XCTAssertFalse(connected)
        XCTAssertEqual(store.connectionStatus, .idle)
    }

    func testDeviceRouteProbeHandsOffAfterOlderMeasurementFinishes() async throws {
        let draft = ConnectionSettingsDraft()
        let store = makeIsolatedAppStore()
        let gate = TailcatLocalProbeGate()
        func result(_ latency: Int) -> DeviceRouteMeasurement {
            .fallback(FallbackRouteProbe(
                checkedAt: Date(), pathKind: nil, relayRegion: nil, httpMillis: latency, failureMessage: nil
            ))
        }
        let first = Task {
            await draft.runRouteProbe(appStore: store) {
                _ = await gate.probe()
                return result(100)
            }
        }
        await gate.waitForProbe()
        let firstID = draft.activeRouteProbeID
        store.setTailcatExperimentModeEnabled(true)
        let second = Task { await draft.runRouteProbe(appStore: store) { result(20) } }
        try await waitUntil { draft.activeRouteProbeID != firstID }
        XCTAssertNil(draft.fallbackRouteProbe)
        await gate.finish(true)
        await first.value
        await second.value
        XCTAssertNil(draft.activeRouteProbeID)
        XCTAssertEqual(draft.fallbackRouteProbe?.httpMillis, 20)
        XCTAssertEqual(draft.measuredRouteGeneration, store.connectionGeneration)
    }

    func testReturningDeviceCanRemeasureWhileCancelledManualRefreshFinishes() async throws {
        let app = try makeConnectedLANStore()
        let draft = ConnectionSettingsDraft()
        let gate = TailcatLocalProbeGate()
        let manual = Task {
            await draft.runRouteProbe(appStore: app, manual: true) {
                _ = await gate.probe()
                return nil
            }
        }
        await gate.waitForProbe()
        manual.cancel()
        let automatic = Task {
            await draft.runRouteProbe(appStore: app) {
                .fallback(FallbackRouteProbe(
                    checkedAt: Date(), pathKind: .direct, relayRegion: nil, httpMillis: 9, failureMessage: nil
                ))
            }
        }
        try await waitUntil { !draft.isManuallyProbingRoute }
        await gate.finish(true)
        await manual.value
        await automatic.value
        XCTAssertEqual(draft.fallbackRouteProbe?.httpMillis, 9)
    }

    func testVisibleDeviceRechecksFallbackRouteAfterAgentStops() async throws {
        let store = try makeConnectedLANStore { _, _, _ in throw URLError(.cannotConnectToHost) }
        let sessionStore = SessionStore(
            appStore: store, conversationStore: ConversationStore(), logStore: LogStore(),
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let draft = ConnectionSettingsDraft()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TailcatUnavailableHealthURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = AgentAPIClient(endpoint: store.connectionEndpoint, token: store.token, session: session)
        let offline = expectation(description: "设备页停留期间再次测量")
        var checks = 0
        let monitor = Task {
            await FallbackRouteProbe.pollWhileVisible(interval: .milliseconds(10)) {
                checks += 1
                await draft.runRouteProbe(appStore: store) {
                    if checks == 1 {
                        return .fallback(FallbackRouteProbe(
                            checkedAt: Date(), pathKind: .direct, relayRegion: nil, httpMillis: 17, failureMessage: nil
                        ))
                    }
                    return await FallbackRouteProbe.measure(using: client, appStore: store)
                }
                if checks == 1 {
                    XCTAssertEqual(draft.fallbackRouteProbe?.httpMillis, 17)
                    XCTAssertTrue(store.connectionStatus.isConnected)
                } else if checks == 2 {
                    offline.fulfill()
                }
            }
        }
        await fulfillment(of: [offline], timeout: 2)
        monitor.cancel()
        await monitor.value

        let card = DeviceConnectionPresentation(appStore: store, sessionStore: sessionStore, phase: .settled)
        let result = try XCTUnwrap(draft.fallbackRouteProbe)
        XCTAssertEqual(card.title, L10n.text("ui.connection_failed"))
        XCTAssertEqual(draft.routeProbeProfileID, store.activeConnectionProfileID)
        XCTAssertEqual(ConnectionRouteFormatting.briefSummary(result), L10n.text("ui.route_probe_failed"))
        XCTAssertNil(result.httpMillis)
        XCTAssertEqual(draft.measuredStatusRevision, store.connectionStatusRevision)
    }

    func testManualFallbackProbeRecoversOnlyWithVerifiedGateway() async throws {
        var gatewayAvailable = false
        var gatewayChecks = 0
        let store = try makeConnectedLANStore { _, _, _ in
            gatewayChecks += 1
            if !gatewayAvailable { throw URLError(.cannotConnectToHost) }
        }
        let draft = ConnectionSettingsDraft()
        let failure = URLError(.cannotConnectToHost).localizedDescription
        func refresh(failureMessage: String?) async {
            await draft.runRouteProbe(appStore: store, manual: true) {
                .fallback(FallbackRouteProbe(
                    checkedAt: Date(), pathKind: nil, relayRegion: nil,
                    httpMillis: failureMessage == nil ? 4 : nil, failureMessage: failureMessage
                ))
            }
        }
        await refresh(failureMessage: failure)
        XCTAssertEqual(store.connectionStatus, .failed(failure))
        XCTAssertEqual(draft.fallbackRouteProbe?.succeeded, false)
        await refresh(failureMessage: nil)
        XCTAssertFalse(store.connectionStatus.isConnected, "health 成功并不能证明网关已连上")
        XCTAssertEqual(draft.fallbackRouteProbe?.succeeded, false)
        XCTAssertNil(draft.fallbackRouteProbe?.httpMillis)
        gatewayAvailable = true
        await refresh(failureMessage: nil)
        XCTAssertEqual(gatewayChecks, 3)
        XCTAssertTrue(store.connectionStatus.isConnected)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(draft.fallbackRouteProbe?.httpMillis, 4)
    }

    func testFallbackTimeoutAndFailedGatewayRecoveryKeepWorkingSession() async throws {
        var gatewayChecks = 0
        let app = try makeConnectedLANStore { _, _, _ in
            gatewayChecks += 1
            throw URLError(.timedOut)
        }
        let socket = MockWebSocketClient()
        let sessions = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            webSocketFactory: { socket }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let session = makeSession(id: "running", projectID: "project", title: "Test", status: "running", source: "codex")
        sessions.connectWebSocket(session)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: sessions)
        let bundle = app.runtimeBundle(endpoint: app.connectionEndpoint, token: app.token)
        let revision = app.connectionStatusRevision

        let draft = ConnectionSettingsDraft()
        for recovered in [false, true] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = recovered
                ? [StubHealthURLProtocol.self, TailcatUnavailableHealthURLProtocol.self]
                : [TimedOutHealthURLProtocol.self]
            let transport = URLSession(configuration: config)
            defer { transport.invalidateAndCancel() }
            let client = AgentAPIClient(endpoint: app.connectionEndpoint, token: app.token, session: transport)
            await draft.runRouteProbe(appStore: app, sessionStore: sessions) {
                socket.lastPeerResponseAt = .now
                return await FallbackRouteProbe.measure(using: client, appStore: app)
            }
            if recovered {
                XCTAssertNotNil(draft.fallbackRouteProbe?.httpMillis)
            } else {
                XCTAssertNil(draft.fallbackRouteProbe)
            }
            XCTAssertEqual(app.connectionStatusRevision, revision)
            XCTAssertTrue(app.connectionStatus.isConnected)
            XCTAssertNil(app.lastError)
            XCTAssertTrue(app.activeRuntimeBundle === bundle)
        }
        XCTAssertEqual(gatewayChecks, 2)
        let original = try XCTUnwrap(sessions.readyWebSocket(for: session))
        XCTAssertTrue(original.sendInput("still connected", clientMessageID: nil))
        XCTAssertEqual(socket.sentInputs.map(\.text), ["still connected"])
        XCTAssertEqual(socket.connectedSessionIDs, [session.id])
        XCTAssertEqual(socket.disconnectCallCount, 0)
    }

    func testSilentConnectedCodexSocketCannotMaskFailedDeviceProbes() async throws {
        let timeout = URLError(.timedOut)
        let app = try makeConnectedLANStore { _, _, _ in throw timeout }
        let transport = FakeCodexAppServerTransport()
        let project = makeProject(id: "device-probe")
        let bundle = AppServerRuntimeBundle(
            endpoint: app.connectionEndpoint, token: app.token, preparedConfig: makeDirectAppServerConfig(project: project),
            transportFactory: { transport }
        )
        addTeardownBlock { await bundle.shutdownForHostSwitch() }
        let connect = Task { try await bundle.codex.ensureConnection() }
        let initialize = try await waitForFakeAppServerRequest(transport, method: "initialize")
        transportResponse(transport, id: initialize.id, result: "{}")
        _ = try await connect.value
        let running = makeSession(id: "running", projectID: project.id, title: "Test", status: "running", source: "codex")
        await bundle.codex.rememberForkedSession(running)
        bundle.routes.remember(running)
        let socket = MultiRuntimeSessionWebSocketClient(bundle: bundle)
        let sessions = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            webSocketFactory: { socket }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        sessions.connectWebSocket(running)
        try await waitForWebSocketStatus(.connected, store: sessions)
        let handshake = await socket.lastPeerResponseAt
        XCTAssertNotNil(handshake)
        let draft = ConnectionSettingsDraft()
        for manual in [false, true] {
            await draft.runRouteProbe(appStore: app, sessionStore: sessions, manual: manual) {
                .fallback(FallbackRouteProbe(checkedAt: Date(), pathKind: nil, relayRegion: nil, httpMillis: nil,
                                             failureMessage: timeout.localizedDescription))
            }
            let card = DeviceConnectionPresentation(appStore: app, sessionStore: sessions, phase: .settled)
            XCTAssertEqual(card.title, L10n.text("ui.connection_failed"))
            XCTAssertEqual(draft.fallbackRouteProbe?.succeeded, false)
            XCTAssertEqual(draft.measuredStatusRevision, app.connectionStatusRevision)
            XCTAssertEqual(sessions.webSocketStatus, .connected)
            XCTAssertTrue(sessions.webSocket === socket)
            let lastResponse = await socket.lastPeerResponseAt
            XCTAssertEqual(lastResponse, handshake)
        }
        let closeCount = await transport.closeCallCount()
        XCTAssertEqual(closeCount, 0)
    }

    func testDeviceRefreshRecoversOnVerifiedIPAfterDNSTimeoutOrUnauthorized() async throws {
        let profile = savedDNSProfile
        let cases: [(manual: Bool, dnsError: Error)] = [
            (false, URLError(.timedOut)), (true, AgentAPIError.credentialsInvalid(status: 401))
        ]
        for (manual, dnsError) in cases {
            var gateways: [String] = []
            let app = try makeDeviceStore(profile: profile, routeProbe: { endpoint, _, _ in
                gateways.append(endpoint)
                if endpoint == profile.preferredEndpoint { throw dnsError }
            }, routeVersionProbe: { endpoint, _, _ in
                VersionResponse(name: "agentd", version: "test",
                                installationID: endpoint == profile.endpoint ? profile.installationID : "another-mac")
            })
            app.connectionStatus = .failed(URLError(.timedOut).localizedDescription)
            let draft = ConnectionSettingsDraft()
            var measured: [String] = []
            await draft.runRouteProbe(appStore: app, manual: manual) {
                measured.append(app.connectionEndpoint)
                // 指错主机的 DNS 也能返回健康响应和耗时，不能沿用到 IP 的线路行。
                let onIP = app.connectionEndpoint == profile.endpoint
                let failedHealth = !onIP && !manual
                return .fallback(FallbackRouteProbe(
                    checkedAt: Date(), pathKind: nil, relayRegion: nil,
                    httpMillis: failedHealth ? nil : (onIP ? 8 : 40),
                    failureMessage: failedHealth ? dnsError.localizedDescription : nil
                ))
            }
            XCTAssertEqual(gateways, profile.connectionCandidates)
            XCTAssertEqual(measured, profile.connectionCandidates)
            XCTAssertEqual(try app.client().endpoint, profile.endpoint)
            XCTAssertTrue(app.connectionStatus.isConnected)
            XCTAssertNil(app.connectionTermination)
            XCTAssertNil(app.lastError)
            XCTAssertEqual(draft.fallbackRouteProbe?.httpMillis, 8)
            XCTAssertEqual(draft.measuredStatusRevision, app.connectionStatusRevision)
        }
    }

    func testConnectedDNSPathRejectionRemeasuresOnlyAfterIPVerification() async throws {
        let profile = savedDNSProfile
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HarnessRPCStubURLProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer {
            transport.invalidateAndCancel()
            HarnessRPCStubURLProtocol.reset()
        }
        for manual in [false, true] {
            HarnessRPCStubURLProtocol.reset()
            HarnessRPCStubURLProtocol.responder = { request in
                if request.url?.path == "/healthz" {
                    XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                    return (200, Data(#"{"ok":true,"version":"test"}"#.utf8))
                }
                XCTAssertEqual(request.url?.path, "/api/diagnostics/tailscale-path")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
                if request.url?.host == profile.tailscaleDNSName { return (401, Data()) }
                return (200, Data(#"{"kind":"direct","observed_at":"2026-01-01T00:00:00Z"}"#.utf8))
            }
            var gateways: [String] = []
            var identities: [String] = []
            let app = try makeDeviceStore(profile: profile, routeProbe: { endpoint, _, _ in
                gateways.append(endpoint)
                if endpoint == profile.preferredEndpoint {
                    if manual { throw URLError(.timedOut) }
                    throw AgentAPIError.credentialsInvalid(status: 401)
                }
            }, routeVersionProbe: { endpoint, _, _ in
                identities.append(endpoint)
                return VersionResponse(name: "agentd", version: "test",
                                       installationID: endpoint == profile.endpoint ? profile.installationID : "another-mac")
            })
            let socket = MockWebSocketClient()
            let sessions = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                webSocketFactory: { socket }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            let running = makeSession(id: "running", projectID: "project", title: "Test", status: "running", source: "codex")
            sessions.connectWebSocket(running)
            socket.emitStatus(.connected)
            try await waitForWebSocketStatus(.connected, store: sessions)
            XCTAssertTrue(app.connectionStatus.isConnected)
            let draft = ConnectionSettingsDraft()
            await draft.runRouteProbe(appStore: app, sessionStore: sessions, manual: manual) {
                if app.connectionEndpoint == profile.endpoint {
                    XCTAssertEqual(gateways, profile.connectionCandidates)
                    XCTAssertTrue(identities.contains(profile.endpoint))
                    XCTAssertNil(draft.fallbackRouteProbe)
                } else {
                    // 旧会话仍有响应，也不能抵消这次新地址解析后的鉴权拒绝。
                    socket.lastPeerResponseAt = .now
                }
                let client = AgentAPIClient(endpoint: app.connectionEndpoint, token: app.token, session: transport)
                return await FallbackRouteProbe.measure(using: client, appStore: app)
            }
            let urls = HarnessRPCStubURLProtocol.recordedRequests().compactMap { $0.url?.absoluteString }
            XCTAssertEqual(urls, profile.connectionCandidates.flatMap { [$0 + "/healthz", $0 + "/api/diagnostics/tailscale-path"] })
            XCTAssertEqual(app.connectionEndpoint, profile.endpoint)
            XCTAssertTrue(app.connectionStatus.isConnected)
            XCTAssertNil(app.connectionTermination)
            XCTAssertEqual(draft.fallbackRouteProbe?.pathKind, .direct)
            XCTAssertNotNil(draft.fallbackRouteProbe?.httpMillis)
            XCTAssertEqual(draft.measuredStatusRevision, app.connectionStatusRevision)
        }
    }

    func testIPSessionResponseWhileAlternateDNSRejectsCredentialsKeepsSession() async throws {
        let profile = savedDNSProfile
        let dnsStarted = expectation(description: "IP 超时后开始验证备用 DNS")
        let dnsReply = AsyncStream<Void>.makeStream()
        var gateways: [String] = []
        let app = try makeDeviceStore(profile: profile, routeProbe: { endpoint, _, _ in
            gateways.append(endpoint)
            if endpoint == profile.endpoint { throw URLError(.timedOut) }
            dnsStarted.fulfill()
            for await _ in dnsReply.stream { break }
            throw AgentAPIError.credentialsInvalid(status: 401)
        }, routeVersionProbe: { _, _, _ in
            VersionResponse(name: "agentd", version: "test", installationID: profile.installationID)
        })
        app.activateConnectionRoute(.configured, endpoint: profile.endpoint)
        let socket = MockWebSocketClient()
        let sessions = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            webSocketFactory: { socket }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let running = makeSession(id: "running", projectID: "project", title: "Test", status: "running", source: "codex")
        sessions.connectWebSocket(running)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: sessions)
        let bundle = app.runtimeBundle(endpoint: app.connectionEndpoint, token: app.token)
        let draft = ConnectionSettingsDraft()
        let refresh = Task {
            await draft.runRouteProbe(appStore: app, sessionStore: sessions) {
                .fallback(.failed(URLError(.timedOut).localizedDescription))
            }
        }
        await fulfillment(of: [dnsStarted], timeout: 2)
        XCTAssertEqual(gateways, [profile.endpoint, profile.preferredEndpoint])
        socket.lastPeerResponseAt = .now
        dnsReply.continuation.finish()
        await refresh.value

        XCTAssertEqual(app.connectionEndpoint, profile.endpoint)
        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertNil(app.connectionTermination)
        XCTAssertNil(app.lastError)
        XCTAssertNil(draft.fallbackRouteProbe)
        XCTAssertEqual(draft.measuredStatusRevision, app.connectionStatusRevision)
        XCTAssertTrue(app.activeRuntimeBundle === bundle)
        let original = try XCTUnwrap(sessions.readyWebSocket(for: running))
        XCTAssertTrue(original.sendInput("ping", clientMessageID: nil))
        XCTAssertEqual(socket.sentInputs.map(\.text), ["ping"])
        XCTAssertEqual(socket.disconnectCallCount, 0)
    }

    func testDevicePollRetriesTimedOutIPAfterForegroundPreflightWithUnauthorizedDNS() async throws {
        try await checkTimedOutIPRecovery(dnsGatewayError: AgentAPIError.credentialsInvalid(status: 401))
    }

    func testDevicePollAndForegroundPreflightKeepIPWhenDNSIdentityMismatches() async throws {
        try await checkTimedOutIPRecovery(dnsGatewayError: nil)
    }

    func testDevicePollAndForegroundPreflightKeepIPWhenDNSProtocolIsIncompatible() async throws {
        try await checkTimedOutIPRecovery(dnsGatewayError: ProtocolCompatibilityError.serverTooOld(
            serverRevision: 1, minimumServerRevision: 2
        ))
    }

    private func checkTimedOutIPRecovery(dnsGatewayError: Error?) async throws {
        let profile = savedDNSProfile
        let timeout = URLError(.timedOut)
        var ipAvailable = false
        var gateways: [String] = []
        let app = try makeDeviceStore(profile: profile, routeProbe: { endpoint, token, _ in
            gateways.append(endpoint)
            XCTAssertEqual(token, "token")
            if endpoint == profile.preferredEndpoint {
                if let dnsGatewayError { throw dnsGatewayError }
            } else if !ipAvailable {
                throw timeout
            }
        }, routeVersionProbe: { endpoint, _, _ in
            VersionResponse(name: "agentd", version: "test",
                            installationID: endpoint == profile.endpoint ? profile.installationID : "another-mac")
        })
        app.activateConnectionRoute(.configured, endpoint: profile.endpoint)
        app.markLiveConnectionEstablished()
        let sessions = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let draft = ConnectionSettingsDraft()
        func refresh() async {
            await draft.runRouteProbe(appStore: app, sessionStore: sessions) {
                guard ipAvailable else { return .fallback(.failed(timeout.localizedDescription)) }
                return .fallback(FallbackRouteProbe(checkedAt: Date(), pathKind: .direct, relayRegion: nil,
                                                    httpMillis: 8, failureMessage: nil))
            }
        }

        await refresh()
        XCTAssertNil(sessions.webSocket)
        XCTAssertEqual(gateways, [profile.endpoint, profile.preferredEndpoint])
        XCTAssertEqual(app.connectionStatus, .failed(timeout.localizedDescription))
        XCTAssertEqual(draft.fallbackRouteProbe?.failureMessage, timeout.localizedDescription)
        XCTAssertEqual(app.connectionEndpoint, profile.endpoint)
        XCTAssertNil(app.connectionTermination)

        app.suspendCredentialsForBackground()
        try await app.restoreCredentialsForForeground()
        gateways.removeAll()
        let connected = await app.preflightConnection()
        XCTAssertFalse(connected)
        XCTAssertEqual(gateways, profile.connectionCandidates)
        XCTAssertEqual(app.connectionStatus, .failed(timeout.localizedDescription))
        XCTAssertEqual(app.connectionEndpoint, profile.endpoint)
        XCTAssertNil(app.connectionTermination)

        gateways.removeAll()
        let monitor = Task {
            await FallbackRouteProbe.pollWhileVisible(interval: .milliseconds(10)) {
                await refresh()
                ipAvailable = true
            }
        }
        defer { monitor.cancel() }
        try await waitUntil { draft.fallbackRouteProbe?.httpMillis == 8 }
        monitor.cancel()
        await monitor.value
        XCTAssertEqual(gateways, [profile.endpoint, profile.preferredEndpoint, profile.endpoint])
        XCTAssertEqual(app.connectionEndpoint, profile.endpoint)
        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertNil(app.lastError)

        ipAvailable = false
        let timedOut = await app.preflightConnection(force: true)
        XCTAssertFalse(timedOut)
        XCTAssertEqual(app.connectionEndpoint, profile.endpoint)
        ipAvailable = true
        let recovered = await app.preflightConnection()
        XCTAssertTrue(recovered)
        XCTAssertEqual(app.connectionEndpoint, profile.endpoint)
        XCTAssertNil(app.lastError)
    }

    func testLateDNSWorkspaceAndSocketRejectionsKeepPollingVerifiedIP() async throws {
        let profile = savedDNSProfile
        let app = try makeDeviceStore(profile: profile, routeProbe: { endpoint, _, _ in
            if endpoint == profile.preferredEndpoint { throw URLError(.timedOut) }
        }, routeVersionProbe: { _, _, _ in
            VersionResponse(name: "agentd", version: "test", installationID: profile.installationID)
        })
        let started = expectation(description: "工作区请求已发往 DNS")
        let reply = AsyncStream<Void>.makeStream()
        let socket = MockWebSocketClient()
        let sessions = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: {
                let client = try app.client()
                return MockSessionStoreClient(projects: [], sessions: [], projectsHandler: {
                    XCTAssertEqual(client.endpoint, profile.preferredEndpoint)
                    started.fulfill()
                    for await _ in reply.stream { break }
                    throw AgentAPIError.credentialsInvalid(status: 401,
                        credentialFingerprint: connectionCredentialFingerprint(client.token), endpoint: client.endpoint)
                })
            }, webSocketFactory: { socket }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let running = makeSession(id: "running", projectID: "project", title: "Test", status: "running", source: "codex")
        sessions.connectWebSocket(running)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: sessions)
        let workspaceRefresh = Task { await sessions.refreshAll() }
        await fulfillment(of: [started], timeout: 2)

        let draft = ConnectionSettingsDraft()
        var latency = 8
        func measure() async {
            await draft.runRouteProbe(appStore: app, sessionStore: sessions) {
                if app.connectionEndpoint == profile.preferredEndpoint { return .fallback(.failed("timeout")) }
                return .fallback(FallbackRouteProbe(checkedAt: Date(), pathKind: .direct, relayRegion: nil,
                                                    httpMillis: latency, failureMessage: nil))
            }
        }
        let monitor = Task {
            await FallbackRouteProbe.pollWhileVisible(interval: .milliseconds(10)) { await measure() }
        }
        defer { monitor.cancel() }
        try await waitUntil { draft.fallbackRouteProbe?.httpMillis == 8 }
        XCTAssertEqual(app.connectionEndpoint, profile.endpoint)
        func handshakeRejection(at endpoint: String) -> Error {
            CodexAppServerConnectionError.transport(AgentAPIError.credentialsInvalid(
                status: 401, credentialFingerprint: connectionCredentialFingerprint(app.token), endpoint: endpoint
            ))
        }
        XCTAssertFalse(app.acceptsCredentialInvalidation(handshakeRejection(at: profile.preferredEndpoint)))
        XCTAssertTrue(app.acceptsCredentialInvalidation(handshakeRejection(at: profile.endpoint)))

        reply.continuation.finish()
        await workspaceRefresh.value
        XCTAssertNil(sessions.errorMessage)
        XCTAssertNil(sessions.connectionTermination)
        socket.emitStatus(.terminated(.credentialsInvalid))
        try await waitUntil { sessions.webSocket == nil }
        latency = 11
        try await waitUntil { draft.fallbackRouteProbe?.httpMillis == 11 }
        monitor.cancel()
        await monitor.value
        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertEqual(app.connectionEndpoint, profile.endpoint)
        XCTAssertNil(app.connectionTermination)
        XCTAssertNil(sessions.connectionTermination)
        XCTAssertFalse(app.requiresRePairing)
    }

    func testLateDNSProjectsKeepVerifiedIPSelectionAndHostObservation() async throws {
        let profile = savedDNSProfile
        let app = try makeDeviceStoreWithIPFallback(profile)
        let generation = app.connectionGeneration
        let started = expectation(description: "DNS 工作区列表已挂起")
        let reply = AsyncStream<Void>.makeStream()
        let client = MockSessionStoreClient(projects: [], sessions: [], projectsHandler: {
            started.fulfill()
            for await _ in reply.stream { break }
            return []
        })
        let socket = MockWebSocketClient()
        let sessions = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { socket },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let project = makeProject(id: "current")
        let running = makeSession(id: "running", projectID: project.id, title: "Test", status: "running", source: "codex")
        sessions.setProjectsIfChanged([project])
        sessions.sessions = [running]
        sessions.setSelectedProjectID(project.id)
        sessions.setSelectedSessionID(running.id)

        XCTAssertEqual(app.connectionEndpoint, profile.preferredEndpoint)
        let refresh = Task { await sessions.refreshAll() }
        await fulfillment(of: [started], timeout: 2)
        let draft = ConnectionSettingsDraft()
        await draft.runRouteProbe(appStore: app, sessionStore: sessions) {
            if app.connectionEndpoint == profile.preferredEndpoint { return .fallback(.failed("timeout")) }
            return .fallback(FallbackRouteProbe(
                checkedAt: Date(), pathKind: .direct, relayRegion: nil, httpMillis: 8, failureMessage: nil
            ))
        }
        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertEqual(draft.measuredRouteEndpoint, profile.endpoint)
        XCTAssertEqual(app.connectionEndpoint, profile.endpoint)
        XCTAssertEqual(app.connectionGeneration, generation)
        sessions.connectWebSocket(running)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: sessions)
        let observation = sessions.carStatusLastSuccessfulHostObservationAt
        reply.continuation.finish()
        await refresh.value

        XCTAssertEqual(sessions.projects, [project])
        XCTAssertEqual(sessions.selectedProjectID, project.id)
        XCTAssertEqual(sessions.selectedSessionID, running.id)
        XCTAssertTrue(sessions.webSocket === socket)
        XCTAssertEqual(sessions.carStatusLastSuccessfulHostObservationAt, observation)
    }

    func testLateDNSSessionPageCannotReplaceVerifiedIPPage() async throws {
        let profile = savedDNSProfile
        let app = try makeDeviceStoreWithIPFallback(profile)
        let project = makeProject(id: "project")
        let stale = makeSession(id: "dns", projectID: project.id, title: "DNS", status: "history", source: "codex")
        let current = makeSession(id: "ip", projectID: project.id, title: "IP", status: "history", source: "codex")
        let dnsPage = SessionsPage(sessions: [stale])
        let dns = MutableSessionPageClient(projects: [project], page: dnsPage)
        let started = expectation(description: "DNS 会话列表已挂起")
        let reply = AsyncStream<Void>.makeStream()
        dns.sessionPageHandler = { _ in
            started.fulfill()
            for await _ in reply.stream { break }
            return dnsPage
        }
        let ip = MockSessionStoreClient(projects: [project], sessions: [current], workspaceSessions: [project.id: [current]])
        let sessions = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: {
                if app.connectionEndpoint == profile.endpoint { return ip }
                return dns
            },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        sessions.setSelectedProjectID(project.id)
        let dnsRefresh = Task { await sessions.refreshAll() }
        await fulfillment(of: [started], timeout: 2)
        let verified = await app.preflightConnection()
        XCTAssertTrue(verified)
        XCTAssertEqual(app.connectionEndpoint, profile.endpoint)

        let ipRefresh = Task { await sessions.refreshAll() }
        try await waitUntil { sessions.sessionsByID[current.id] != nil }
        reply.continuation.finish()
        await dnsRefresh.value
        await ipRefresh.value
        XCTAssertNil(sessions.sessionsByID[stale.id])
        XCTAssertNotNil(sessions.sessionsByID[current.id])
        XCTAssertEqual(sessions.selectedProjectID, project.id)
    }

    private func makeDeviceStoreWithIPFallback(_ profile: ConnectionProfile) throws -> AppStore {
        try makeDeviceStore(profile: profile, routeProbe: { endpoint, _, _ in
            if endpoint == profile.preferredEndpoint { throw URLError(.cannotConnectToHost) }
        }, routeVersionProbe: { _, _, _ in
            VersionResponse(name: "agentd", version: "test", installationID: profile.installationID)
        })
    }

    func testDeviceRefreshRejectsWrongInstallationAndResolvesCredentialsAfterLastCandidate() async throws {
        let profile = savedDNSProfile
        for wrongInstallation in [true, false] {
            var gateways: [String] = []
            let app = try makeDeviceStore(profile: profile, routeProbe: { endpoint, _, _ in
                gateways.append(endpoint)
                if endpoint == profile.preferredEndpoint { throw AgentAPIError.credentialsInvalid(status: 401) }
                if !wrongInstallation { throw URLError(.timedOut) }
            }, routeVersionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "test", installationID: "another-mac")
            })
            let draft = ConnectionSettingsDraft()
            await draft.runRouteProbe(appStore: app) {
                .fallback(FallbackRouteProbe(checkedAt: Date(), pathKind: nil, relayRegion: nil, httpMillis: nil,
                                             failureMessage: URLError(.timedOut).localizedDescription))
            }
            XCTAssertEqual(gateways, profile.connectionCandidates)
            XCTAssertEqual(app.connectionEndpoint, profile.preferredEndpoint)
            if wrongInstallation {
                let mismatch = ConnectionProfileError.installationIdentityMismatch(profileName: profile.displayName)
                XCTAssertEqual(app.connectionStatus, .failed(mismatch.localizedDescription))
                XCTAssertNil(app.connectionTermination)
            } else {
                XCTAssertEqual(app.connectionTermination, .credentialsInvalid)
            }
        }
    }

    func testFailedHealthCheckKeepsConnectionWhenGatewayVerifies() async throws {
        var gatewayChecks = 0
        let app = try makeConnectedLANStore { _, _, _ in gatewayChecks += 1 }
        let sessions = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let draft = ConnectionSettingsDraft()
        await draft.runRouteProbe(appStore: app) {
            .fallback(FallbackRouteProbe(checkedAt: Date(), pathKind: .direct, relayRegion: nil,
                                         httpMillis: 12, failureMessage: nil))
        }
        XCTAssertEqual(draft.fallbackRouteProbe?.httpMillis, 12)
        await draft.runRouteProbe(appStore: app) {
            .fallback(FallbackRouteProbe(
                checkedAt: Date(), pathKind: nil, relayRegion: nil, httpMillis: nil,
                failureMessage: URLError(.timedOut).localizedDescription
            ))
        }
        XCTAssertEqual(gatewayChecks, 1)
        let card = DeviceConnectionPresentation(appStore: app, sessionStore: sessions, phase: .settled)
        XCTAssertEqual(card.title, L10n.text("ui.connected"))
        XCTAssertNil(app.lastError)
        XCTAssertNil(draft.fallbackRouteProbe)
        XCTAssertEqual(draft.measuredStatusRevision, app.connectionStatusRevision)
    }

    func testLateFallbackFailurePreservesNewerConnectionStatus() async {
        let store = makeIsolatedAppStore()
        let draft = ConnectionSettingsDraft()
        let gate = TailcatLocalProbeGate()
        store.markLiveConnectionEstablished()
        let refresh = Task {
            await draft.runRouteProbe(appStore: store, manual: true) {
                _ = await gate.probe()
                return .fallback(FallbackRouteProbe(
                    checkedAt: Date(), pathKind: nil, relayRegion: nil, httpMillis: nil,
                    failureMessage: URLError(.timedOut).localizedDescription
                ))
            }
        }
        await gate.waitForProbe()
        store.markLiveConnectionEstablished()
        await gate.finish(true)
        await refresh.value
        XCTAssertTrue(store.connectionStatus.isConnected)
        XCTAssertNil(store.lastError)
        XCTAssertNil(draft.fallbackRouteProbe)
    }

    func testCancelledPreflightKeepsPreviousStatusInsteadOfIdle() async throws {
        let suiteName = "ConnectionStatusReconciliationTests.CancelledPreflight.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            routeProbeTimeout: 5,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in
                // 探测挂住直到被取消，模拟「我」页的 task 被 Tab 切换打断。
                try await Task.sleep(for: .seconds(30))
            }
        )
        store.endpoint = "http://100.64.0.1:8787"
        store.token = "test-token"
        store.connectionStatus = .failed("冷启动首个探测失败")
        store.lastError = "冷启动首个探测失败"

        let preflight = Task { await store.preflightConnection() }
        try await waitUntil { store.connectionStatus == .testing }
        preflight.cancel()
        let connected = await preflight.value

        XCTAssertFalse(connected)
        XCTAssertEqual(store.connectionStatus, .failed("冷启动首个探测失败"), "取消不是「未连接」的结论，应放回探测前的状态")
        XCTAssertEqual(store.lastError, "冷启动首个探测失败")
    }

    func testCancelledPreflightKeepsNewerLiveConnection() async throws {
        let suiteName = "ConnectionStatusReconciliationTests.CancelledAfterLive.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            routeProbeTimeout: 5,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in
                try await Task.sleep(for: .seconds(30))
            }
        )
        store.endpoint = "http://100.64.0.1:8787"
        store.token = "test-token"
        store.connectionStatus = .failed("冷启动首个探测失败")
        store.lastError = "冷启动首个探测失败"

        let preflight = Task { await store.preflightConnection() }
        try await waitUntil { store.connectionStatus == .testing }
        // 探测还挂着时会话通道先连上：这是更新的结论，取消探测不能把它改回旧的失败值。
        store.markLiveConnectionEstablished()
        preflight.cancel()
        _ = await preflight.value

        XCTAssertEqual(store.connectionStatus, .connected(ActiveConnectionRoute.configured.statusTitle))
        XCTAssertNil(store.lastError)
    }

    func testCancelledAutomaticConnectionTestKeepsConnectedStatus() async throws {
        let store = makeIsolatedAppStore()
        store.endpoint = "http://100.64.0.1:8787"
        store.token = "test-token"
        store.connectionStatus = .connected("Tailscale")

        // 任务先取消再执行：URLSession 会以 cancelled 结束，不能被当成连接失败发布。
        let connectionTest = Task { await store.testConnection(endpoint: store.endpoint, token: store.token) }
        connectionTest.cancel()
        await connectionTest.value

        XCTAssertEqual(store.connectionStatus, .connected("Tailscale"))
        XCTAssertNil(store.lastError)
    }

    func testLiveWebSocketConnectionPromotesStaleFailedStatus() async throws {
        let project = makeProject(id: "proj_status_reconciliation")
        let running = makeSession(
            id: "sess_status_reconciliation",
            projectID: project.id,
            title: "会话",
            status: "running",
            source: "codex"
        )
        let appStore = makeIsolatedAppStore()
        appStore.token = "test-token"
        appStore.connectionStatus = .failed("冷启动首个探测失败")
        appStore.lastError = "冷启动首个探测失败"
        let client = MockSessionStoreClient(projects: [project], sessions: [running], messagesResult: [])
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            },
            webSocketReconnectDelayNanoseconds: { _ in 0 }
        )

        store.selectedProjectID = project.id
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        let socket = try XCTUnwrap(sockets.first)
        socket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)

        XCTAssertEqual(
            appStore.connectionStatus,
            .connected(ActiveConnectionRoute.configured.statusTitle),
            "真实会话通道连上后，探测遗留的失败值必须被覆盖"
        )
        XCTAssertNil(appStore.lastError)
    }

    func testLiveConnectionDoesNotOverrideCredentialTermination() {
        let store = makeIsolatedAppStore()
        store.markCredentialsInvalid()

        store.markLiveConnectionEstablished()

        XCTAssertEqual(store.connectionTermination, .credentialsInvalid)
        guard case .failed = store.connectionStatus else {
            return XCTFail("凭据失效是终态，不能被迟到的连接改写为已连接")
        }
    }

    // MARK: - 配对成功后不再沿用上一轮配对失败（#730）

    private static let expiredTicketLink = URL(
        string: "mimiremote://pair?endpoint=http%3A%2F%2F100.64.0.1%3A8787"
            + "&issued_at=2020-01-01T00%3A00%3A00Z&expires_at=2020-01-01T00%3A10%3A00Z&pair_sig=test-signature"
    )!
    private static let tokenLink = URL(
        string: "mimiremote://pair?endpoint=http%3A%2F%2F100.64.0.1%3A8787&token=test-token"
    )!
    private static let secondComputerLink = URL(
        string: "mimiremote://pair?endpoint=http%3A%2F%2F100.64.0.2%3A8787&token=second-token"
    )!

    func testSuccessfulPreparedChangeReplacesStaleFailedStatus() async throws {
        let (store, appStore) = makePairingStores()
        appStore.connectionStatus = .failed("旧错误")
        appStore.lastError = "旧错误"

        do {
            try await store.performPreparedConnectionChange { throw URLError(.cannotConnectToHost) }
            XCTFail("准备失败必须抛出")
        } catch {}
        XCTAssertEqual(appStore.connectionStatus, .failed("旧错误"), "准备失败照旧回滚到准备前的展示状态")

        try await store.performPreparedConnectionChange {
            try await appStore.prepareConnectionSettings(endpoint: "http://100.64.0.1:8787", token: "new-token")
        }

        XCTAssertEqual(appStore.connectionStatus, .connected(ActiveConnectionRoute.configured.statusTitle))
        XCTAssertNil(appStore.lastError)
        XCTAssertEqual(sessionListPresentation(store, appStore), .needsWorkspace, "不能再整页显示上一轮的「会话服务不可用」")
    }

    func testExternalPairingLinkSucceedingAfterFailureShowsConnectedSessionList() async throws {
        let (store, appStore) = makePairingStores()

        await openPairingLinkLikeApp(Self.expiredTicketLink, store: store, appStore: appStore)
        XCTAssertEqual(
            sessionListPresentation(store, appStore),
            .runtimeUnavailable(PairingLinkError.expired.localizedDescription),
            "前置条件：失败的外部链接留下全局 .failed"
        )

        await openPairingLinkLikeApp(Self.tokenLink, store: store, appStore: appStore)

        XCTAssertEqual(appStore.connectionProfiles.count, 1)
        XCTAssertEqual(appStore.connectionStatus, .connected(ActiveConnectionRoute.configured.statusTitle))
        XCTAssertNil(appStore.lastError)
        XCTAssertEqual(sessionListPresentation(store, appStore), .needsWorkspace)
    }

    func testAddComputerScanSucceedingAfterFailureShowsConnectedSessionList() async throws {
        let (store, appStore) = makePairingStores()
        try await store.applyPairingURL(Self.tokenLink)
        let firstProfileID = try XCTUnwrap(appStore.activeConnectionProfileID)

        await scanAddComputerLinkLikeSettings(Self.expiredTicketLink, store: store, appStore: appStore)
        XCTAssertEqual(appStore.activeConnectionProfileID, firstProfileID)
        guard case .failed = appStore.connectionStatus else {
            return XCTFail("前置条件：扫码失败留下全局 .failed：\(appStore.connectionStatus)")
        }

        await scanAddComputerLinkLikeSettings(Self.secondComputerLink, store: store, appStore: appStore)

        XCTAssertEqual(appStore.connectionProfiles.count, 2)
        XCTAssertNotEqual(appStore.activeConnectionProfileID, firstProfileID)
        XCTAssertEqual(appStore.connectionStatus, .connected(ActiveConnectionRoute.configured.statusTitle))
        XCTAssertNil(appStore.lastError)
        XCTAssertEqual(sessionListPresentation(store, appStore), .needsWorkspace)
    }

    /// 按 `MimiRemoteApp.onOpenURL` 的流程：成功后等首屏，失败时写入全局 .failed。
    private func openPairingLinkLikeApp(_ url: URL, store: SessionStore, appStore: AppStore) async {
        do {
            let wasConfigured = appStore.isConfigured
            _ = try await store.applyPairingURL(url)
            _ = await store.refreshAfterConnectionCommit(maxWait: wasConfigured ? 10 : 45)
        } catch {
            appStore.connectionStatus = .failed(error.localizedDescription)
            appStore.lastError = error.localizedDescription
        }
    }

    /// 按设置页「添加电脑」扫码（`applyScannedConnection`）的流程：成功后等首屏，失败时写入全局 .failed。
    private func scanAddComputerLinkLikeSettings(_ url: URL, store: SessionStore, appStore: AppStore) async {
        do {
            _ = try await store.addConnectionProfile(pairingURL: url, displayName: "")
            _ = await store.refreshAfterConnectionCommit(maxWait: 10)
        } catch {
            appStore.connectionStatus = .failed(error.localizedDescription)
            appStore.lastError = error.localizedDescription
        }
    }

    private func sessionListPresentation(_ store: SessionStore, _ appStore: AppStore) -> SessionListPresentationState {
        SessionListPresentationState.resolve(
            hasVisibleSessions: !store.sessions.isEmpty,
            hasOpenedWorkspace: !store.sidebarProjects.isEmpty,
            isLoading: store.isLoading,
            isSearching: false,
            isFiltering: false,
            isNetworkUnavailable: store.isNetworkUnavailable,
            errorMessage: store.errorMessage,
            connectionStatus: appStore.connectionStatus,
            hasLoadedWorkspaceCatalog: store.loadedWorkspaceCatalogScope == appStore.activeHostScope,
            isEstablishingConnection: store.isEstablishingConnection
        )
    }

    private func makePairingStores() -> (SessionStore, AppStore) {
        let suiteName = "ConnectionStatusReconciliationTests.Pairing.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("无法创建隔离测试 UserDefaults suite: \(suiteName)")
        }
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )
        let client = MockSessionStoreClient(projects: [makeProject(id: "proj_new_pairing")], sessions: [])
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() },
            webSocketReconnectDelayNanoseconds: { _ in 0 }
        )
        return (store, appStore)
    }

    func testBriefRouteSummaryOnlyNamesDirectOrRelayWithLatency() {
        let relay = makeDiagnostic(path: "derp", latencyMillis: 42, derpRegionCode: "sha", requestLatencyMillis: 180)
        XCTAssertEqual(
            ConnectionRouteFormatting.briefSummary(relay),
            "\(L10n.text("ui.route_path_relay")) · 42 ms"
        )

        let peerRelay = makeDiagnostic(path: "peer-relay", latencyMillis: 30, requestLatencyMillis: 90)
        XCTAssertEqual(
            ConnectionRouteFormatting.briefSummary(peerRelay),
            "\(L10n.text("ui.route_path_relay")) · 30 ms"
        )

        let direct = makeDiagnostic(path: "direct", latencyMillis: 8, requestLatencyMillis: 40)
        XCTAssertEqual(
            ConnectionRouteFormatting.briefSummary(direct),
            "\(L10n.text("ui.route_path_direct")) · 8 ms"
        )

        let httpFailed = makeDiagnostic(path: "direct", latencyMillis: 8, requestSucceeded: false)
        XCTAssertEqual(
            ConnectionRouteFormatting.briefSummary(httpFailed),
            "\(L10n.text("ui.route_path_direct")) · \(L10n.text("ui.tailcat_request_failed"))"
        )

        let pathFailed = makeDiagnostic(path: "failed", succeeded: false, requestSucceeded: false)
        XCTAssertEqual(
            ConnectionRouteFormatting.briefSummary(pathFailed),
            L10n.text("ui.route_probe_failed")
        )
    }

    func testBriefFallbackRouteSummaryUsesHTTPLatency() {
        let relay = FallbackRouteProbe(
            checkedAt: Date(),
            pathKind: .peerRelay,
            relayRegion: nil,
            httpMillis: 65,
            failureMessage: nil
        )
        XCTAssertEqual(
            ConnectionRouteFormatting.briefSummary(relay),
            "\(L10n.text("ui.route_path_relay")) · 65 ms"
        )

        let unknownPath = FallbackRouteProbe(
            checkedAt: Date(),
            pathKind: .unknown,
            relayRegion: nil,
            httpMillis: 21,
            failureMessage: nil
        )
        XCTAssertEqual(ConnectionRouteFormatting.briefSummary(unknownPath), "21 ms")

        let failed = FallbackRouteProbe(
            checkedAt: Date(),
            pathKind: nil,
            relayRegion: nil,
            httpMillis: nil,
            failureMessage: L10n.text("ui.route_probe_failed")
        )
        XCTAssertEqual(
            ConnectionRouteFormatting.briefSummary(failed),
            L10n.text("ui.route_probe_failed")
        )
    }

    func testConnectionFailureDiagnosisDistinguishesDeviceVPNRelayAndComputer() {
        let savedNotice = L10n.text("ui.the_connection_credentials_have_been_saved_safely_but")

        let relayWithVPN = TailcatConnectionFailure(
            id: UUID(),
            occurredAt: Date(),
            stage: .tunnelStart,
            reason: .timeout,
            network: .wifi,
            cause: .relayUnreachable,
            vpnOrProxyActive: true
        )
        let vpnDiagnosis = ConnectionFailureGuidance.diagnosis(
            from: savedNotice,
            route: .customTailcat,
            tailcatExperimentEnabled: true,
            latestTailcatFailure: relayWithVPN,
            networkEnvironment: TailcatNetworkEnvironment(kind: .wifi, vpnOrProxyActive: true)
        )
        XCTAssertEqual(
            vpnDiagnosis.summary,
            L10n.text("ui.connection_diagnosis_relay_unreachable_vpn_proxy")
        )
        XCTAssertEqual(vpnDiagnosis.steps.map(\.status), [.warning, .failed, .unknown])
        XCTAssertTrue(relayWithVPN.redactedLine.contains("cause=relay_unreachable"))
        XCTAssertTrue(relayWithVPN.redactedLine.contains("vpn_proxy=true"))

        let relayWithoutVPN = TailcatConnectionFailure(
            id: UUID(),
            occurredAt: Date(),
            stage: .tunnelStart,
            reason: .timeout,
            network: .wifi,
            cause: .relayUnreachable,
            vpnOrProxyActive: false
        )
        let noVPNDiagnosis = ConnectionFailureGuidance.diagnosis(
            from: savedNotice,
            route: .customTailcat,
            tailcatExperimentEnabled: true,
            latestTailcatFailure: relayWithoutVPN,
            networkEnvironment: TailcatNetworkEnvironment(kind: .wifi, vpnOrProxyActive: false)
        )
        XCTAssertEqual(
            noVPNDiagnosis.summary,
            L10n.text("ui.connection_diagnosis_relay_unreachable")
        )
        XCTAssertEqual(noVPNDiagnosis.steps.map(\.status), [.ok, .failed, .unknown])

        let peerFailure = TailcatConnectionFailure(
            id: UUID(),
            occurredAt: Date(),
            stage: .tunnelStart,
            reason: .timeout,
            network: .wifi,
            cause: .peerUnreachable,
            vpnOrProxyActive: false
        )
        let peerDiagnosis = ConnectionFailureGuidance.diagnosis(
            from: savedNotice,
            route: .customTailcat,
            tailcatExperimentEnabled: true,
            latestTailcatFailure: peerFailure
        )
        XCTAssertEqual(
            peerDiagnosis.summary,
            L10n.text("ui.connection_diagnosis_peer_unreachable")
        )
        XCTAssertEqual(peerDiagnosis.steps.map(\.status), [.ok, .ok, .failed])

        let serviceFailure = TailcatConnectionFailure(
            id: UUID(),
            occurredAt: Date(),
            stage: .preflight,
            reason: .network,
            network: .wifi,
            cause: .hostServiceUnavailable,
            vpnOrProxyActive: false
        )
        let serviceDiagnosis = ConnectionFailureGuidance.diagnosis(
            from: savedNotice,
            route: .customTailcat,
            tailcatExperimentEnabled: true,
            latestTailcatFailure: serviceFailure
        )
        XCTAssertEqual(
            serviceDiagnosis.summary,
            L10n.text("ui.connection_diagnosis_host_service_unavailable")
        )
        XCTAssertEqual(serviceDiagnosis.steps.map(\.status), [.ok, .ok, .failed])

        let offlineDiagnosis = ConnectionFailureGuidance.diagnosis(
            from: savedNotice,
            route: .customTailcat,
            tailcatExperimentEnabled: true,
            networkEnvironment: TailcatNetworkEnvironment(kind: .none, vpnOrProxyActive: false)
        )
        XCTAssertEqual(
            offlineDiagnosis.summary,
            L10n.text("ui.connection_diagnosis_no_network")
        )
        XCTAssertEqual(offlineDiagnosis.steps.map(\.status), [.failed, .unknown, .unknown])

        let terminalDiagnosis = ConnectionFailureGuidance.diagnosis(
            from: savedNotice,
            route: .customTailcat,
            activeTermination: .credentialsInvalid,
            tailcatExperimentEnabled: true,
            latestTailcatFailure: relayWithVPN
        )
        XCTAssertEqual(terminalDiagnosis.summary, ConnectionTerminationStatus.credentialsInvalid.message)
        XCTAssertTrue(terminalDiagnosis.steps.isEmpty)
    }

    func testSystemProxyAndTunnelDetectionHelper() {
        XCTAssertFalse(TailcatNetworkKindReader.hasActiveSystemProxyOrTunnel(settings: nil))
        XCTAssertFalse(TailcatNetworkKindReader.hasActiveSystemProxyOrTunnel(settings: [
            "HTTPEnable": NSNumber(value: 0),
            "__SCOPED__": ["en0": [:]],
        ]))
        XCTAssertTrue(TailcatNetworkKindReader.hasActiveSystemProxyOrTunnel(settings: [
            "HTTPSEnable": NSNumber(value: 1),
        ]))
        XCTAssertTrue(TailcatNetworkKindReader.hasActiveSystemProxyOrTunnel(settings: [
            "__SCOPED__": ["en0": [:], "utun9": [:]],
        ]))
    }

    func testTransportTimeoutRequiresPeerEvidenceToBlameHostService() {
        let timeout = URLError(.timedOut)
        for stage in [TailcatConnectionFailure.Stage.preflight, .requestProbe] {
            XCTAssertEqual(
                TailcatConnectionFailure.Cause(stage: stage, reason: .timeout, network: .wifi, error: timeout),
                .unknown
            )
        }
        XCTAssertEqual(
            TailcatConnectionFailure.Cause(
                stage: .requestProbe, reason: .timeout, network: .wifi, error: timeout, peerReached: true
            ),
            .hostServiceUnavailable
        )
        XCTAssertEqual(
            TailcatConnectionFailure.Cause(
                stage: .requestProbe, reason: .unknown, network: .wifi,
                error: AgentAPIError.server(status: 503, message: "unavailable")
            ),
            .hostServiceUnavailable
        )
    }

    func testRouteRefreshWithReconnectRebuildsFailedTunnelAndUpdatesCause() async throws {
        URLProtocol.registerClass(StubHealthURLProtocol.self)
        defer { URLProtocol.unregisterClass(StubHealthURLProtocol.self) }

        let suiteName = "ConnectionStatusReconciliationTests.Reconnect.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profile = ConnectionProfile(
            id: "profile-reconnect",
            displayName: "测试 Mac",
            endpoint: "http://127.0.0.1:8787",
            lastSuccessfulAt: nil,
            installationID: "install-reconnect",
            connectionRoute: .customTailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token-reconnect", profileID: profile.id)
        try tokenStore.saveTailcatAddress("tailcat:free-addr", profileID: profile.id)
        let store = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in },
            routeVersionProbe: { _, _, _ in
                VersionResponse(
                    name: "agentd",
                    version: "0.1.0",
                    installationID: "install-reconnect",
                    deviceName: "测试 Mac"
                )
            }
        )

        let runtime = TailcatExperimentRuntimeStub(startResults: [
            .failure(.relayUnreachable),
            .failure(.peerUnreachable),
            .success("http://127.0.0.1:49152"),
        ])
        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            bridge: TailcatExperimentBridgeAdapter(
                isAvailable: true,
                generatePrivateKey: { "privkey:stub" },
                publicKey: { _ in "nodekey:stub" }
            ),
            networkEnvironment: {
                TailcatNetworkEnvironment(kind: .wifi, vpnOrProxyActive: true)
            }
        )

        let initialReady = await controller.prepareRoute(appStore: store)
        XCTAssertFalse(initialReady)
        XCTAssertEqual(
            controller.activeFailure(for: profile.id)?.resolvedCause,
            TailcatConnectionFailure.Cause.relayUnreachable
        )
        XCTAssertEqual(controller.activeFailure(for: profile.id)?.vpnOrProxyActive, true)

        // 第一次点刷新：重建仍失败，但归因更新为 peer_unreachable，不被 route_probe 覆盖。
        let draft = ConnectionSettingsDraft()
        func refresh() async {
            await draft.runRouteProbe(appStore: store, manual: true) {
                await controller.refreshPathDiagnostic(appStore: store, reconnectIfNeeded: true)
                    .map(DeviceRouteMeasurement.tailcat)
            }
        }
        await refresh()
        XCTAssertEqual(draft.tailcatRouteProbe?.succeeded, false)
        XCTAssertEqual(
            controller.activeFailure(for: profile.id)?.resolvedCause,
            TailcatConnectionFailure.Cause.peerUnreachable
        )

        // 第二次点刷新：重建成功，discoPing 与 health 通过并清除活跃失败记录、恢复连接状态。
        // 即使会话先发布「已连接」，新端点仍需验证当前安装身份。
        store.markLiveConnectionEstablished()
        await refresh()
        XCTAssertEqual(draft.tailcatRouteProbe?.succeeded, true)
        XCTAssertEqual(draft.tailcatRouteProbe?.requestSucceeded, true)
        XCTAssertEqual(draft.routeProbeProfileID, profile.id)
        XCTAssertEqual(draft.measuredRouteGeneration, store.connectionGeneration)
        XCTAssertEqual(store.tailcatExperimentEndpoint, "http://127.0.0.1:49152")
        XCTAssertTrue(store.connectionStatus.isConnected)
        XCTAssertTrue(store.hasVerifiedActiveTailcatRoute)
        XCTAssertNil(controller.activeFailure(for: profile.id))

        // 已有隧道时也要恢复设备状态，避免线路已经探通但卡片还停在失败。
        store.connectionStatus = .failed("previous health check failed")
        store.lastError = "previous health check failed"
        await refresh()
        XCTAssertTrue(store.connectionStatus.isConnected)
        XCTAssertNil(store.lastError)
        let starts = await runtime.startCallCount()
        XCTAssertEqual(starts, 3)
    }

    func testAutomaticRouteProbeDoesNotReplaceManualRefreshAfterEndpointChange() async {
        let draft = ConnectionSettingsDraft()
        let store = makeIsolatedAppStore()
        let gate = TailcatLocalProbeGate()
        let result = makeDiagnostic(path: "direct")
        let manual = Task {
            await draft.runRouteProbe(appStore: store, manual: true) {
                store.setTailcatExperimentEndpoint("http://127.0.0.1:49152")
                _ = await gate.probe()
                return .tailcat(TailcatPathMeasurement(
                    diagnostic: result,
                    scope: ConnectionProbeScope(store),
                    statusRevision: store.connectionStatusRevision
                ))
            }
        }
        await gate.waitForProbe()
        let automaticFinished = expectation(description: "自动探测立即让位给手动探测")
        let automatic = Task {
            await draft.runRouteProbe(appStore: store) {
                XCTFail("自动探测不得取消同一主机正在重建线路的手动探测")
                return nil
            }
            automaticFinished.fulfill()
        }
        await fulfillment(of: [automaticFinished], timeout: 2)
        await gate.finish(true)
        await manual.value
        await automatic.value
        XCTAssertEqual(draft.tailcatRouteProbe, result)
        XCTAssertEqual(draft.measuredRouteGeneration, store.connectionGeneration)
    }

    func testLoopbackOnlyTailcatProfileDoesNotDegradeToLANOnToggle() async throws {
        let suiteName = "ConnectionStatusReconciliationTests.LoopbackRoute.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profile = ConnectionProfile(
            id: "profile-loopback",
            displayName: "测试 Mac",
            endpoint: "http://127.0.0.1:8787",
            hostDeviceName: "测试 Mac",
            lastSuccessfulAt: nil,
            installationID: "install-loopback",
            connectionRoute: .customTailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token-loopback", profileID: profile.id)
        try tokenStore.saveTailcatAddress("tailcat:loopback-addr", profileID: profile.id)
        let store = AppStore(defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false)

        let runtime = TailcatExperimentRuntimeStub(startResults: [.failure(.relayUnreachable)])
        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            bridge: TailcatExperimentBridgeAdapter(
                isAvailable: true,
                generatePrivateKey: { "privkey:stub" },
                publicKey: { _ in "nodekey:stub" }
            )
        )

        _ = await controller.setEnabled(false, appStore: store)
        XCTAssertEqual(store.activeConnectionProfile?.connectionRoute, .customTailcat)
        XCTAssertEqual(store.activeConnectionProfile?.displayName, "测试 Mac")

        // 模拟历史版本已误落盘为 lan 的回环档案：重新开启即使建连失败也应立即修复为 customTailcat。
        try store.setActiveConnectionProfileRoute(.lan)
        XCTAssertEqual(store.activeConnectionProfile?.connectionRoute, .lan)
        let enabled = await controller.setEnabled(true, appStore: store)
        XCTAssertFalse(enabled)
        XCTAssertEqual(store.activeConnectionProfile?.connectionRoute, .customTailcat)
    }

    func testConnectionDiagnosisLocalizationKeysExistInBothLanguages() {
        let keys = [
            "ui.tailcat_failure_cause_no_network",
            "ui.tailcat_failure_cause_relay_unreachable",
            "ui.tailcat_failure_cause_peer_unreachable",
            "ui.tailcat_failure_cause_host_service_unavailable",
            "ui.tailcat_failure_vpn_proxy_badge",
            "ui.connection_diagnosis_no_network",
            "ui.connection_diagnosis_relay_unreachable_vpn_proxy",
            "ui.connection_diagnosis_relay_unreachable",
            "ui.connection_diagnosis_peer_unreachable",
            "ui.connection_diagnosis_host_service_unavailable",
            "ui.connection_check_step_device_network",
            "ui.connection_check_step_relay_service",
            "ui.connection_check_step_computer",
            "ui.connection_check_detail_online",
            "ui.connection_check_detail_offline",
            "ui.connection_check_detail_vpn_proxy",
            "ui.connection_check_detail_connected",
            "ui.connection_check_detail_unreachable",
            "ui.connection_check_detail_unresponsive",
            "ui.connection_check_detail_service_error",
            "ui.connection_check_detail_not_reached",
        ]
        for key in keys {
            XCTAssertNotEqual(L10n.text(key, language: .english), key)
            XCTAssertNotEqual(L10n.text(key, language: .simplifiedChinese), key)
        }
    }

    func testStaleSocketStatusAfterFlushSuspensionCannotInvalidateReplacementHostOrClearSocket() async throws {
        let project = makeProject(id: "proj_stale_ws_status")
        let running = makeSession(
            id: "shared-session-id",
            projectID: project.id,
            title: "Shared",
            status: "running",
            source: "codex"
        )
        let suiteName = "ConnectionStatusReconciliationTests.StaleWS.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )
        let client = MockSessionStoreClient(projects: [project], sessions: [running], messagesResult: [])
        var sockets: [MockWebSocketClient] = []
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            webSocketFactory: {
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            },
            webSocketReconnectDelayNanoseconds: { _ in 1_000_000_000 }
        )

        _ = try await store.applyPairingURL(Self.tokenLink)
        store.selectedProjectID = project.id
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        let firstSocket = try XCTUnwrap(sockets.first)
        firstSocket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)

        // 先往旧连接投递多条事件，让 onStatus 在 await flushRuntimeEvents(lease:) 处发生 actor 挂起。
        for index in 0..<24 {
            firstSocket.emitEvent(.sessionStatus(
                "running",
                AgentEventMetadata(
                    seq: Int64(index + 1),
                    sessionID: running.id,
                    turnID: nil,
                    itemID: nil,
                    messageID: nil,
                    clientMessageID: nil,
                    revision: nil,
                    createdAt: nil
                )
            ))
        }
        firstSocket.emitStatus(.terminated(.credentialsInvalid))
        // 让旧连接的 onStatus Task 进入 flushRuntimeEvents 并挂起到 eventReducer。
        await Task.yield()

        // 挂起期间切换到新主机 B 并建立替代连接。
        _ = try await store.addConnectionProfile(pairingURL: Self.secondComputerLink, displayName: "Host B")
        store.selectedProjectID = project.id
        await store.refreshAll(autoAttach: false)
        store.takeOverSession(running)
        await store.selectSession(running)
        let replacementSocket = try XCTUnwrap(sockets.last)
        XCTAssertFalse(replacementSocket === firstSocket)
        replacementSocket.emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: store)

        // 给旧连接挂起恢复后的收尾留出调度时间。
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertNil(appStore.connectionTermination, "旧主机 A 的迟到 credentialsInvalid 不得终止主机 B 的凭据")
        XCTAssertNil(store.connectionTermination)
        XCTAssertEqual(store.webSocketStatus, .connected, "旧连接排空后的终态不得清掉替代连接")

        // 同主机同会话的直接指纹核对：显式传入旧凭据指纹的终态拒绝也不得终止当前凭据。
        store.applyWebSocketStatus(
            .terminated(.credentialsInvalid),
            sessionID: running.id,
            credentialFingerprint: "stale-host-a-fingerprint"
        )
        XCTAssertNil(appStore.connectionTermination, "凭据指纹不匹配时不得把当前主机标为凭据失效")
    }

    private func makeConnectedLANStore(routeProbe: @escaping ConnectionRouteProbe = { _, _, _ in }) throws -> AppStore {
        let profile = ConnectionProfile(
            id: "test-lan", displayName: "Mac", endpoint: "http://192.168.1.10:8787",
            lastSuccessfulAt: nil, connectionRoute: .lan
        )
        let store = try makeDeviceStore(profile: profile, routeProbe: routeProbe)
        store.markLiveConnectionEstablished()
        return store
    }

    private var savedDNSProfile: ConnectionProfile {
        ConnectionProfile(
            id: "paired-mac", displayName: "Mac", endpoint: "http://100.64.0.10:8787",
            tailscaleDNSName: "studio.tailnet.ts.net", lastSuccessfulAt: nil, installationID: "paired-installation"
        )
    }

    private func makeDeviceStore(
        profile: ConnectionProfile, routeProbe: @escaping ConnectionRouteProbe,
        routeVersionProbe: ConnectionRouteVersionProbe? = nil
    ) throws -> AppStore {
        let suite = "ConnectionStatusReconciliationTests.Device.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let vault = TokenStore(keychain: TestKeychainOperations())
        try vault.save("token", profileID: profile.id)
        return AppStore(defaults: defaults, tokenStore: vault, prefersLocalConnection: false,
                        routeProbe: routeProbe, routeVersionProbe: routeVersionProbe)
    }

    private func makeDiagnostic(
        path: String,
        latencyMillis: Int? = nil,
        derpRegionCode: String? = nil,
        succeeded: Bool = true,
        requestLatencyMillis: Int? = nil,
        requestSucceeded: Bool? = true
    ) -> TailcatPathDiagnostic {
        TailcatPathDiagnostic(
            id: UUID(),
            checkedAt: Date(),
            path: path,
            latencyMillis: latencyMillis,
            derpRegionCode: derpRegionCode,
            succeeded: succeeded,
            requestLatencyMillis: requestLatencyMillis,
            requestSucceeded: requestSucceeded
        )
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while !condition() {
            guard DispatchTime.now().uptimeNanoseconds < deadline else {
                return XCTFail("等待条件超时")
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}

private final class TimedOutHealthURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.timedOut)) }
    override func stopLoading() {}
}

private final class StubHealthURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.path == "/healthz"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"ok":true,"version":"0.1.0"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
