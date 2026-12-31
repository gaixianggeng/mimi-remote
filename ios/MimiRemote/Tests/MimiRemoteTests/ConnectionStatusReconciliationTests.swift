import SwiftUI
import XCTest
@testable import MimiRemote

/// 设备页显示的连接状态必须收敛到事实：探测被取消不算「未连接」，
/// 会话通道连上就是「已连接」，首页线路行只写直连/中转和延迟。
@MainActor
final class ConnectionStatusReconciliationTests: XCTestCase {
    func testComputerVersionOnlyDisplaysMatchingHostAndNonemptyVersion() async throws {
        let store = makeIsolatedAppStore()
        let draft = ConnectionSettingsDraft()
        try await connectComputer("host-a", port: 8787, in: store)
        func displayed(_ version: String, host: String?) async -> String? {
            await draft.refreshComputerVersion(in: store) {
                VersionResponse(name: "agentd", version: version, installationID: host)
            }
            return draft.displayedComputerVersion(in: store)
        }

        let reported = await displayed(" 1.1.20+mac.53 ", host: "HOST-A")
        XCTAssertEqual(reported, "1.1.20+mac.53")
        for (version, host) in [("1.1.19", "host-b"), ("1.1.19", nil), ("  ", "host-a")] {
            let ignored = await displayed(version, host: host)
            XCTAssertNil(ignored)
        }
        await draft.refreshComputerVersion(in: store) {
            try JSONDecoder().decode(VersionResponse.self, from: Data(#"{"name":"agentd","installation_id":"host-a"}"#.utf8))
        }
        XCTAssertNil(draft.displayedComputerVersion(in: store))
        XCTAssertTrue(store.connectionStatus.isConnected)
        XCTAssertNil(store.lastError)
    }

    func testComputerVersionDropsPreviousHostAndItsLateResponse() async throws {
        let store = makeIsolatedAppStore()
        let draft = ConnectionSettingsDraft()
        try await connectComputer("host-a", port: 8787, in: store)
        let first = VersionResponse(name: "agentd", version: "1.0", installationID: "host-a")
        await draft.refreshComputerVersion(in: store) { first }
        XCTAssertEqual(draft.displayedComputerVersion(in: store), "1.0")

        // 在 A 的版本请求返回前切到 B，并先收到 B 的响应。
        await draft.refreshComputerVersion(in: store) {
            try await self.connectComputer("host-b", port: 8788, in: store)
            XCTAssertNil(draft.displayedComputerVersion(in: store))
            await draft.refreshComputerVersion(in: store) {
                VersionResponse(name: "agentd", version: "2.0", installationID: "host-b")
            }
            return first
        }
        XCTAssertEqual(draft.displayedComputerVersion(in: store), "2.0")
        try await connectComputer("host-c", port: 8789, in: store)
        XCTAssertNil(draft.displayedComputerVersion(in: store))
        await draft.refreshComputerVersion(in: store) {
            VersionResponse(name: "agentd", version: "3.0", installationID: "host-c")
        }
        XCTAssertEqual(draft.displayedComputerVersion(in: store), "3.0")
        store.markCredentialsInvalid()
        XCTAssertNil(draft.displayedComputerVersion(in: store))
    }

    private func connectComputer(_ id: String, port: Int, in store: AppStore) async throws {
        _ = try await store.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://localhost:\(port)", token: UUID().uuidString,
            profileTarget: .newProfile(id: id, displayName: id), installationID: id
        ))
    }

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
        let tokens = ThemeStore(defaults: defaults).tokens(for: .light)
        for phase in [DeviceConnectionPhase.startup, .settled, .restoringRoute] {
            let presentation = card(phase)
            let summary = CompactMeHeroStatusSummary.resolve(
                sessionStore: store, presentation: presentation, probeDetail: "51 ms"
            )
            XCTAssertEqual(summary.isConnecting, phase == .restoringRoute)
            XCTAssertEqual(presentation.dotColor(tokens: tokens), phase == .restoringRoute ? tokens.warning : tokens.success)
            if phase != .restoringRoute {
                XCTAssertEqual(summary.text, "\(L10n.text("ui.connected")) · 51 ms")
            }
        }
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

    func testFailedSwitchCannotRestoreTestingOverCurrentComputer() async throws {
        let (app, store) = try makeLANDeviceStores()
        let original = app.activeHostScope
        for finishesDuringSwitch in [true, false] {
            app.connectionStatus = .testing
            let revision = app.connectionStatusRevision
            do {
                _ = try await store.performPreparedConnectionChange(switchTargetProfileID: "other") {
                    if finishesDuringSwitch { app.markLiveConnectionEstablished() }
                    throw URLError(.cannotConnectToHost)
                }
                XCTFail("意外切换到不可达的电脑")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .cannotConnectToHost)
            }
            XCTAssertNil(store.connectionSwitchTargetProfileID)
            XCTAssertEqual(app.activeHostScope, original)
            XCTAssertEqual(app.connectionStatus.isConnected, finishesDuringSwitch)
            XCTAssertEqual(app.connectionStatusRevision, revision + (finishesDuringSwitch ? 1 : 0))
        }
    }

    func testFailedSwitchKeepsNewFailureFromCurrentComputer() async throws {
        let (app, store) = try makeLANDeviceStores()
        app.markLiveConnectionEstablished()
        let rejection = AgentAPIError.credentialsInvalid(status: 401).localizedDescription
        do {
            _ = try await store.performPreparedConnectionChange(switchTargetProfileID: "other") {
                app.connectionStatus = .failed(rejection)
                app.lastError = rejection
                throw URLError(.timedOut)
            }
            XCTFail("意外切换到不可达的电脑")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertEqual(app.connectionStatus, .failed(rejection))
        XCTAssertEqual(app.lastError, rejection)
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
                checkedAt: Date(), pathKind: nil, relayRegion: nil, httpMillis: latency, succeeded: true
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
        XCTAssertFalse(draft.isProbingRoute)
        XCTAssertEqual(draft.fallbackRouteProbe?.httpMillis, 20)
        XCTAssertEqual(draft.measuredRouteGeneration, store.connectionGeneration)
    }

    func testMissingTailcatEndpointOverridesStaleConnectedStatusAfterWarmUp() throws {
        let (app, store) = try makeLANDeviceStores()
        let suite = "TailcatStatusTheme.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let colors = ThemeStore(defaults: defaults).tokens(for: .light)
        let connected = app.connectionStatus
        let warmUp = store.beginConnectionWarmUp()
        app.setTailcatExperimentModeEnabled(true)
        func presentation() -> DeviceConnectionPresentation {
            DeviceConnectionPresentation(appStore: app, sessionStore: store, phase: .settled)
        }
        func summary() -> CompactMeHeroStatusSummary {
            .resolve(sessionStore: store, presentation: presentation(), probeDetail: "14 ms")
        }
        func showsWarningDot() -> Bool {
            CompactDockMeAttentionPolicy.showsWarningDot(
                hasNoConfiguredHost: app.hasNoConfiguredHost,
                connectionStatus: app.connectionStatus,
                isEstablishingConnection: store.isEstablishingConnection,
                isNetworkUnavailable: store.isNetworkUnavailable,
                hasConnectionTermination: app.connectionTermination != nil || store.connectionTermination != nil,
                requiresRePairing: app.requiresRePairing,
                isMissingTailcatEndpoint: store.isMissingTailcatEndpoint
            )
        }

        XCTAssertTrue(store.isMissingTailcatEndpoint)
        XCTAssertTrue(summary().isConnecting)
        XCTAssertFalse(showsWarningDot())
        XCTAssertFalse(store.isHostDisconnectedForSending)

        store.endConnectionWarmUp(warmUp)
        XCTAssertTrue(connected.isConnected)
        XCTAssertEqual(app.connectionStatus, connected)
        XCTAssertTrue(showsWarningDot())
        XCTAssertTrue(store.isHostDisconnectedForSending)
        XCTAssertEqual(summary().text, L10n.text("ui.connection_interrupted"))
        XCTAssertTrue(summary().isWarning)
        XCTAssertEqual(presentation().dotColor(tokens: colors), colors.warning)
        XCTAssertFalse(DeviceConnectionPresentation(appStore: app, sessionStore: store, phase: .settled).status.isConnected)

        app.connectionStatus = .testing
        XCTAssertTrue(summary().isConnecting)
        XCTAssertFalse(showsWarningDot())

        app.setTailcatExperimentEndpoint("http://localhost:8787")
        app.connectionStatus = connected
        XCTAssertFalse(showsWarningDot())
        XCTAssertFalse(store.isHostDisconnectedForSending)
        XCTAssertFalse(summary().isWarning)
        XCTAssertEqual(summary().text, "\(L10n.text("ui.connected")) · 14 ms")
        XCTAssertEqual(presentation().dotColor(tokens: colors), colors.success)
    }

    func testVisibleLANProbeClearsStaleLatencyAndRecoversDeviceHeadline() async throws {
        let (appStore, sessionStore) = try makeLANDeviceStores()
        let draft = ConnectionSettingsDraft()
        let originalStatus = appStore.connectionStatus
        let originalEndpoint = appStore.connectionEndpoint
        var displayed: [ConnectionStatus] = []
        var latencies: [Int?] = []
        var intervals: [Duration] = []
        var requestCount = 0

        await DeviceLANRouteProbeTarget.pollWhileVisible(sleep: { duration in
            intervals.append(duration)
            if intervals.count == 3 { throw CancellationError() }
        }) {
            requestCount += 1
            await draft.runRouteProbe(appStore: appStore, sessionStore: sessionStore) {
                await FallbackRouteProbe.measureLAN {
                    if requestCount == 2 { throw URLError(.cannotConnectToHost) }
                }.map(DeviceRouteMeasurement.fallback)
            }
            let sample = draft.currentLANRouteProbe(appStore: appStore, sessionStore: sessionStore)
            displayed.append(DeviceConnectionPresentation(
                appStore: appStore, sessionStore: sessionStore, phase: .settled, lanRouteProbe: sample
            ).status)
            latencies.append(sample?.httpMillis)
        }

        XCTAssertEqual(intervals, [.seconds(30), .seconds(30), .seconds(30)])
        XCTAssertEqual(displayed, [originalStatus, .failed(L10n.text("ui.route_probe_failed")), originalStatus])
        XCTAssertEqual(latencies.map { $0 != nil }, [true, false, true])
        XCTAssertEqual(appStore.connectionStatus, originalStatus)
        XCTAssertEqual(appStore.connectionEndpoint, originalEndpoint)
        XCTAssertFalse(appStore.requiresRePairing)
    }

    func testLANHealthDoesNotTreatCredentialsOrConfigurationAsReachabilityFailure() async throws {
        let (appStore, sessionStore) = try makeLANDeviceStores()
        let draft = ConnectionSettingsDraft()
        let originalStatus = appStore.connectionStatus
        let errors: [Error] = [
            AgentAPIError.server(status: 401, message: ""),
            AgentAPIError.server(status: 403, message: ""),
            AgentAPIError.invalidEndpoint
        ]
        for error in errors {
            await draft.runRouteProbe(appStore: appStore, sessionStore: sessionStore, manual: true) {
                await FallbackRouteProbe.measureLAN { throw error }.map(DeviceRouteMeasurement.fallback)
            }
            let sample = try XCTUnwrap(draft.currentLANRouteProbe(appStore: appStore, sessionStore: sessionStore))
            XCTAssertFalse(sample.succeeded)
            XCTAssertFalse(sample.isReachabilityFailure)
            XCTAssertNil(sample.httpMillis)
            XCTAssertEqual(DeviceConnectionPresentation(
                appStore: appStore, sessionStore: sessionStore, phase: .settled, lanRouteProbe: sample
            ).status, originalStatus)
        }
        let cancelled = await FallbackRouteProbe.measureLAN { throw URLError(.cancelled) }
        XCTAssertNil(cancelled)
        XCTAssertFalse(appStore.requiresRePairing)

        // 公共健康请求通过也不能覆盖已经确定的网关验证失败。
        appStore.connectionStatus = .failed("gateway unavailable")
        await draft.runRouteProbe(appStore: appStore, sessionStore: sessionStore) {
            await FallbackRouteProbe.measureLAN {}.map(DeviceRouteMeasurement.fallback)
        }
        XCTAssertNil(draft.currentLANRouteProbe(appStore: appStore, sessionStore: sessionStore))
        XCTAssertEqual(appStore.connectionStatus, .failed("gateway unavailable"))
    }

    func testLateLANProbeCannotOverwriteAnEndpointChangeOrNewLiveSocket() async throws {
        let (appStore, sessionStore) = try makeLANDeviceStores()
        let draft = ConnectionSettingsDraft()
        let originalStatus = appStore.connectionStatus
        func startFailedProbe(_ gate: TailcatLocalProbeGate) -> Task<Void, Never> {
            Task {
                await draft.runRouteProbe(appStore: appStore, sessionStore: sessionStore) {
                    _ = await gate.probe()
                    return await FallbackRouteProbe.measureLAN {
                        throw URLError(.cannotConnectToHost)
                    }.map(DeviceRouteMeasurement.fallback)
                }
            }
        }

        let scope = ConnectionProbeScope(appStore)
        let revision = appStore.connectionStatusRevision
        let endpointGate = TailcatLocalProbeGate()
        let oldEndpoint = startFailedProbe(endpointGate)
        await endpointGate.waitForProbe()
        appStore.activeRouteEndpoint = "http://192.168.0.11:8787"
        XCTAssertEqual(ConnectionProbeScope(appStore), scope)
        XCTAssertEqual(appStore.connectionStatusRevision, revision)
        await endpointGate.finish(false)
        await oldEndpoint.value
        XCTAssertNil(draft.fallbackRouteProbe, "同一档案切换端点也要丢弃旧端点的结果")

        let socketGate = TailcatLocalProbeGate()
        let oldSocket = startFailedProbe(socketGate)
        await socketGate.waitForProbe()
        sessionStore.webSocket = MockWebSocketClient()
        sessionStore.connectedHostScope = appStore.activeHostScope
        sessionStore.connectedCredentialFingerprint = appStore.authenticatedCredentialFingerprint
        sessionStore.webSocketConnectionGeneration += 1
        sessionStore.webSocketStatus = .connected
        await socketGate.finish(false)
        await oldSocket.value
        XCTAssertNil(draft.currentLANRouteProbe(appStore: appStore, sessionStore: sessionStore))
        XCTAssertEqual(appStore.connectionStatus, originalStatus)

        // 同一个旧 socket 一直标为 connected，并不是本轮探测期间获得的新证据。
        await draft.runRouteProbe(appStore: appStore, sessionStore: sessionStore) {
            await FallbackRouteProbe.measureLAN {
                throw URLError(.cannotConnectToHost)
            }.map(DeviceRouteMeasurement.fallback)
        }
        XCTAssertEqual(draft.currentLANRouteProbe(
            appStore: appStore, sessionStore: sessionStore
        )?.isReachabilityFailure, true)
    }

    func testManualLANProbeSupersedesCancelledAutomaticProbe() async throws {
        let (appStore, sessionStore) = try makeLANDeviceStores()
        let draft = ConnectionSettingsDraft()
        let automaticGate = TailcatLocalProbeGate()
        let manualGate = TailcatLocalProbeGate()
        let automatic = Task {
            await draft.runRouteProbe(appStore: appStore, sessionStore: sessionStore) {
                _ = await automaticGate.probe()
                return .fallback(FallbackRouteProbe(
                    checkedAt: Date(), pathKind: nil, relayRegion: nil, httpMillis: nil, succeeded: false,
                    isReachabilityFailure: true
                ))
            }
        }
        await automaticGate.waitForProbe()
        XCTAssertFalse(draft.isManuallyProbingRoute)

        let manual = Task {
            await draft.runRouteProbe(appStore: appStore, sessionStore: sessionStore, manual: true) {
                _ = await manualGate.probe()
                return .fallback(FallbackRouteProbe(
                    checkedAt: Date(), pathKind: nil, relayRegion: nil, httpMillis: 21, succeeded: true
                ))
            }
        }
        try await waitUntil { draft.isManuallyProbingRoute }
        await automaticGate.finish(false)
        await manualGate.waitForProbe()
        XCTAssertNil(draft.fallbackRouteProbe, "取消的自动结果不能覆盖开始等待的手动请求")
        await draft.runRouteProbe(appStore: appStore, sessionStore: sessionStore) {
            XCTFail("周期探测不能取代手动请求")
            return nil
        }
        await manualGate.finish(true)
        await automatic.value
        await manual.value
        XCTAssertFalse(draft.isManuallyProbingRoute)
        XCTAssertEqual(draft.currentLANRouteProbe(appStore: appStore, sessionStore: sessionStore)?.httpMillis, 21)
    }

    private func makeLANDeviceStores() throws -> (AppStore, SessionStore) {
        let suiteName = "LANDeviceConnection.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let profile = ConnectionProfile(
            id: "test-lan", displayName: "Mac", endpoint: "http://192.168.0.10:8787",
            lastSuccessfulAt: nil, connectionRoute: .lan
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token", profileID: profile.id)
        let appStore = AppStore(defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false)
        appStore.connectionStatus = .connected("already verified")
        let sessionStore = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        return (appStore, sessionStore)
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

    func testCancelledIPFallbackPreservesConfiguredDNSCredentialRejection() async throws {
        let fixture = try makeConfiguredDNSPreflight { endpoint, token, _ in
            if endpoint == Self.savedDirectEndpoint {
                throw URLError(.cancelled)
            }
            throw AgentAPIError.credentialsInvalid(
                status: 401, credentialFingerprint: connectionCredentialFingerprint(token)
            )
        }

        let connected = await fixture.store.preflightConnection(force: true)

        XCTAssertFalse(connected)
        XCTAssertTrue(fixture.store.requiresRePairing)
        XCTAssertEqual(fixture.store.lastError, ConnectionTerminationStatus.credentialsInvalid.message)
        let endpoints = await fixture.recorder.endpoints()
        XCTAssertEqual(endpoints, Self.savedPreflightEndpoints)
    }

    func testCancelledIPFallbackPreservesConfiguredDNSInstallationMismatch() async throws {
        let fixture = try makeConfiguredDNSPreflight(
            versionProbe: { endpoint, _, _ in
                VersionResponse(
                    name: "agentd", version: "test",
                    installationID: endpoint == Self.savedDirectEndpoint ? "test-installation" : "other-installation"
                )
            },
            probe: { endpoint, _, _ in
                if endpoint == Self.savedDirectEndpoint {
                    throw CodexAppServerConnectionError.transport(URLError(.cancelled))
                }
            }
        )

        let connected = await fixture.store.preflightConnection(force: true)

        let mismatch = ConnectionProfileError.installationIdentityMismatch(profileName: "Saved phone host")
        XCTAssertFalse(connected)
        XCTAssertFalse(fixture.store.requiresRePairing)
        XCTAssertEqual(fixture.store.connectionStatus, .failed(mismatch.localizedDescription))
        XCTAssertEqual(fixture.store.lastError, mismatch.localizedDescription)
        let endpoints = await fixture.recorder.endpoints()
        XCTAssertEqual(endpoints, Self.savedPreflightEndpoints)
    }

    func testFirstConfiguredProbeCancellationKeepsPreviousStateWithoutIPFallback() async throws {
        let fixture = try makeConfiguredDNSPreflight { _, _, _ in
            throw CodexAppServerConnectionError.transport(URLError(.cancelled))
        }
        fixture.store.connectionStatus = .failed("previous error")
        fixture.store.lastError = "previous error"

        let connected = await fixture.store.preflightConnection(force: true)

        XCTAssertFalse(connected)
        XCTAssertEqual(fixture.store.connectionStatus, .failed("previous error"))
        XCTAssertEqual(fixture.store.lastError, "previous error")
        let endpoints = await fixture.recorder.endpoints()
        XCTAssertEqual(endpoints, Array(Self.savedPreflightEndpoints.prefix(1)))
    }

    func testCancelledIPFallbackDiscardsEarlierRejectionAfterNewLiveConnection() async throws {
        let fallback = TailcatLocalProbeGate()
        let fixture = try makeConfiguredDNSPreflight { endpoint, token, _ in
            if endpoint == Self.savedDirectEndpoint {
                _ = await fallback.probe()
                throw URLError(.cancelled)
            }
            throw AgentAPIError.credentialsInvalid(
                status: 401, credentialFingerprint: connectionCredentialFingerprint(token)
            )
        }
        let preflight = Task { await fixture.store.preflightConnection(force: true) }
        await fallback.waitForProbe()
        fixture.store.markLiveConnectionEstablished()
        await fallback.finish(true)

        _ = await preflight.value
        XCTAssertTrue(fixture.store.connectionStatus.isConnected)
        XCTAssertFalse(fixture.store.requiresRePairing)
        XCTAssertNil(fixture.store.lastError)
    }

    func testCancelledIPFallbackDiscardsEarlierRejectionAfterHostReplacement() async throws {
        let fallback = TailcatLocalProbeGate()
        let fixture = try makeConfiguredDNSPreflight { endpoint, token, _ in
            if endpoint == Self.savedDirectEndpoint {
                _ = await fallback.probe()
                throw URLError(.cancelled)
            }
            throw AgentAPIError.credentialsInvalid(
                status: 401, credentialFingerprint: connectionCredentialFingerprint(token)
            )
        }
        let preflight = Task { await fixture.store.preflightConnection(force: true) }
        await fallback.waitForProbe()
        let replacementEndpoint = "http://100.64.0.2:8787"
        _ = try await fixture.store.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: replacementEndpoint, token: "replacement-token",
            profileTarget: .newProfile(id: "replacement", displayName: "Replacement")
        ))
        await fallback.finish(true)

        _ = await preflight.value
        XCTAssertEqual(fixture.store.activeConnectionProfileID, "replacement")
        XCTAssertEqual(fixture.store.connectionEndpoint, replacementEndpoint)
        XCTAssertTrue(fixture.store.connectionStatus.isConnected)
        XCTAssertFalse(fixture.store.requiresRePairing)
        XCTAssertNil(fixture.store.lastError)
    }

    func testSuccessfulIPFallbackCanRecoverFromConfiguredDNSCredentialRejection() async throws {
        let fixture = try makeConfiguredDNSPreflight { endpoint, token, _ in
            if endpoint != Self.savedDirectEndpoint {
                throw AgentAPIError.credentialsInvalid(
                    status: 401, credentialFingerprint: connectionCredentialFingerprint(token)
                )
            }
        }

        let connected = await fixture.store.preflightConnection(force: true)

        XCTAssertTrue(connected)
        XCTAssertFalse(fixture.store.requiresRePairing)
        XCTAssertEqual(fixture.store.connectionEndpoint, Self.savedDirectEndpoint)
        let endpoints = await fixture.recorder.endpoints()
        XCTAssertEqual(endpoints, Self.savedPreflightEndpoints)
    }

    func testPreflightTaskCancellationPreservesCurrentDNSCredentialRejection() async throws {
        let dns = TailcatLocalProbeGate()
        let fixture = try makeConfiguredDNSPreflight { _, token, _ in
            _ = await dns.probe()
            throw AgentAPIError.credentialsInvalid(
                status: 401, credentialFingerprint: connectionCredentialFingerprint(token)
            )
        }
        let preflight = Task { await fixture.store.preflightConnection(force: true) }
        await dns.waitForProbe()
        preflight.cancel()
        await dns.finish(true)

        _ = await preflight.value
        XCTAssertTrue(fixture.store.requiresRePairing)
        XCTAssertEqual(fixture.store.lastError, ConnectionTerminationStatus.credentialsInvalid.message)
        let endpoints = await fixture.recorder.endpoints()
        XCTAssertEqual(endpoints, Array(Self.savedPreflightEndpoints.prefix(1)))
    }

    func testPreflightTaskCancellationKeepsDNSRejectionWhenIPFailsTransiently() async throws {
        let fallback = TailcatLocalProbeGate()
        let fixture = try makeConfiguredDNSPreflight { endpoint, token, _ in
            if endpoint == Self.savedDirectEndpoint {
                _ = await fallback.probe()
                throw URLError(.timedOut)
            }
            throw AgentAPIError.credentialsInvalid(
                status: 401, credentialFingerprint: connectionCredentialFingerprint(token)
            )
        }
        let preflight = Task { await fixture.store.preflightConnection(force: true) }
        await fallback.waitForProbe()
        preflight.cancel()
        await fallback.finish(true)

        _ = await preflight.value
        XCTAssertTrue(fixture.store.requiresRePairing)
        XCTAssertEqual(fixture.store.lastError, ConnectionTerminationStatus.credentialsInvalid.message)
        let endpoints = await fixture.recorder.endpoints()
        XCTAssertEqual(endpoints, Self.savedPreflightEndpoints)
    }

    func testPreflightTaskCancellationIgnoresUnrelatedLoopbackCredentialRejection() async throws {
        let loopback = TailcatLocalProbeGate()
        let fixture = try makeConfiguredDNSPreflight(prefersLocalConnection: true) { _, token, _ in
            _ = await loopback.probe()
            throw AgentAPIError.credentialsInvalid(
                status: 401, credentialFingerprint: connectionCredentialFingerprint(token)
            )
        }
        fixture.store.connectionStatus = .connected("previous route")
        let preflight = Task { await fixture.store.preflightConnection(force: true) }
        await loopback.waitForProbe()
        preflight.cancel()
        await loopback.finish(true)

        _ = await preflight.value
        XCTAssertEqual(fixture.store.connectionStatus, .connected("previous route"))
        XCTAssertFalse(fixture.store.requiresRePairing)
        XCTAssertNil(fixture.store.lastError)
        let endpoints = await fixture.recorder.endpoints()
        XCTAssertEqual(endpoints, [Self.optionalLoopbackEndpoint])
    }

    func testWrappedCancellationFromOptionalLoopbackDoesNotBlockSavedDNS() async throws {
        let fixture = try makeConfiguredDNSPreflight(prefersLocalConnection: true) { endpoint, _, _ in
            if endpoint == Self.optionalLoopbackEndpoint {
                throw CodexAppServerConnectionError.transport(URLError(.cancelled))
            }
        }

        let connected = await fixture.store.preflightConnection(force: true)

        XCTAssertTrue(connected)
        XCTAssertFalse(fixture.store.requiresRePairing)
        XCTAssertEqual(fixture.store.connectionEndpoint, Self.savedPreflightEndpoints[0])
        let endpoints = await fixture.recorder.endpoints()
        XCTAssertEqual(endpoints, [Self.optionalLoopbackEndpoint, Self.savedPreflightEndpoints[0]])
    }

    private static let optionalLoopbackEndpoint = "http://127.0.0.1:8787"
    private static let savedDirectEndpoint = "http://100.64.0.1:8787"
    private static let savedPreflightEndpoints = ["http://saved-host.fixture.ts.net:8787", savedDirectEndpoint]

    private func makeConfiguredDNSPreflight(
        prefersLocalConnection: Bool = false,
        versionProbe: ConnectionRouteVersionProbe? = nil,
        probe: @escaping ConnectionRouteProbe
    ) throws -> (store: AppStore, recorder: ConnectionRouteProbeRecorder) {
        let suite = "DNSPreflight.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let profile = ConnectionProfile(
            id: "saved-host", displayName: "Saved phone host", endpoint: Self.savedDirectEndpoint,
            tailscaleDNSName: "saved-host.fixture.ts.net", lastSuccessfulAt: nil, installationID: "test-installation"
        )
        XCTAssertEqual(profile.connectionCandidates, Self.savedPreflightEndpoints)
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("fixture-token", profileID: profile.id)
        let recorder = ConnectionRouteProbeRecorder()
        let store = AppStore(
            defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: prefersLocalConnection,
            localAgentProbe: { _, _ in },
            routeProbe: { endpoint, token, timeout in
                await recorder.record(endpoint)
                try await probe(endpoint, token, timeout)
            },
            routeVersionProbe: versionProbe
        )
        XCTAssertEqual(store.authenticatedCredentialFingerprint, connectionCredentialFingerprint("fixture-token"))
        return (store, recorder)
    }

    func testCancelledAutomaticConnectionTestKeepsConnectedStatus() async throws {
        let store = makeIsolatedAppStore()
        store.endpoint = "http://100.64.0.1:8787"
        store.token = "test-token"
        store.connectionStatus = .connected("Tailscale")
        let previousReport = ConnectionTestReport(
            startedAt: .distantPast,
            totalMillis: 45,
            stages: [.init(kind: .health, durationMillis: 45, status: .succeeded)]
        )
        store.lastConnectionTestReport = previousReport
        store.lastConnectionTestDurationMillis = previousReport.totalMillis
        store.recentConnectionTestReports = [previousReport]

        let connectionTest = Task { await store.testConnection(endpoint: store.endpoint, token: store.token) }
        connectionTest.cancel()
        guard case .cancelled = await connectionTest.value else {
            return XCTFail("未开始的测速应返回取消")
        }

        XCTAssertEqual(store.connectionStatus, .connected("Tailscale"))
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.lastConnectionTestReport, previousReport)
        XCTAssertEqual(store.lastConnectionTestDurationMillis, previousReport.totalMillis)
        XCTAssertEqual(store.recentConnectionTestReports, [previousReport])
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

    func testForegroundSameCredentialKeepsRejectedGatewayUntilNewHandshake() async throws {
        let fixture = try makeConfiguredDNSPreflight(
            versionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "test", installationID: "test-installation")
            },
            probe: { _, _, _ in }
        )
        let app = fixture.store
        app.setTailcatExperimentModeEnabled(true)
        app.setTailcatExperimentEndpoint(Self.optionalLoopbackEndpoint)
        let initial = await app.preflightConnection(force: true)
        XCTAssertTrue(initial)
        let oldScope = ConnectionProbeScope(app)
        let rejection = CodexAppServerConnectionError.transport(
            AgentAPIError.server(status: 426, message: "upgrade")
        )
        XCTAssertFalse(app.finishConnectionPreflight(with: rejection, usesTailcatExperiment: true))
        let failed = app.connectionStatus

        app.suspendCredentialsForBackground()
        try await app.restoreCredentialsForForeground()
        XCTAssertFalse(oldScope.canVerify(app), "旧任务必须退役")
        XCTAssertEqual(oldScope.host, app.activeHostScope)
        XCTAssertEqual(oldScope.routeGeneration, app.connectionGeneration)
        app.reconcileStaleFailedConnectionStatusIfLive(expectedHostScope: app.activeHostScope)
        app.markLiveConnectionEstablished()
        XCTAssertEqual(app.connectionStatus, failed, "同一凭据恢复后，业务回包不能替代握手")
        XCTAssertFalse(app.hasVerifiedActiveTailcatRoute)

        let rechecked = await app.preflightConnection()
        let attempts = await fixture.recorder.endpoints()
        XCTAssertTrue(rechecked)
        XCTAssertEqual(attempts.count, 2)
        XCTAssertTrue(app.hasVerifiedActiveTailcatRoute)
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
            succeeded: true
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
            succeeded: true
        )
        XCTAssertEqual(ConnectionRouteFormatting.briefSummary(unknownPath), "21 ms")

        let failed = FallbackRouteProbe(
            checkedAt: Date(),
            pathKind: nil,
            relayRegion: nil,
            httpMillis: nil,
            succeeded: false
        )
        XCTAssertEqual(
            ConnectionRouteFormatting.briefSummary(failed),
            L10n.text("ui.route_probe_failed")
        )
    }

    func testConnectionRouteSummaryMergesMethodAndCompactProbeDetail() {
        let lanTitle = L10n.text("ui.local_network")
        let builtInTitle = L10n.text("ui.relay_builtin")
        let mimiTitle = L10n.text("ui.managed_subscription_title")

        // 未探测时仅展示连接方式本身。
        XCTAssertEqual(
            ConnectionRouteFormatting.connectionRouteSummary(methodTitle: "Tailscale"),
            "Tailscale"
        )
        // 连接中拼接等待文案，不展示过期的探测明细。
        XCTAssertEqual(
            ConnectionRouteFormatting.connectionRouteSummary(
                methodTitle: "Tailscale",
                pendingTitle: L10n.text("ui.waiting"),
                probeDetail: "\(L10n.text("ui.route_path_direct")) 14 ms"
            ),
            "Tailscale · \(L10n.text("ui.waiting"))"
        )

        let directTailscale = FallbackRouteProbe(
            checkedAt: Date(),
            pathKind: .direct,
            relayRegion: nil,
            httpMillis: 14,
            succeeded: true
        )
        XCTAssertEqual(
            ConnectionRouteFormatting.connectionRouteSummary(
                methodTitle: "Tailscale",
                probeDetail: ConnectionRouteFormatting.inlineProbeDetail(directTailscale)
            ),
            "Tailscale · \(L10n.text("ui.route_path_direct")) 14 ms"
        )

        let relayTailscale = FallbackRouteProbe(
            checkedAt: Date(),
            pathKind: .derp,
            relayRegion: "sha",
            httpMillis: 61,
            succeeded: true
        )
        XCTAssertEqual(
            ConnectionRouteFormatting.connectionRouteSummary(
                methodTitle: "Tailscale",
                probeDetail: ConnectionRouteFormatting.inlineProbeDetail(relayTailscale)
            ),
            "Tailscale · \(L10n.text("ui.route_path_relay")) 61 ms"
        )

        let lanProbe = FallbackRouteProbe(
            checkedAt: Date(),
            pathKind: nil,
            relayRegion: nil,
            httpMillis: 12,
            succeeded: true
        )
        XCTAssertEqual(
            ConnectionRouteFormatting.connectionRouteSummary(
                methodTitle: lanTitle,
                probeDetail: ConnectionRouteFormatting.inlineProbeDetail(lanProbe)
            ),
            "\(lanTitle) · 12 ms"
        )

        let emptySuccessLAN = FallbackRouteProbe(
            checkedAt: Date(),
            pathKind: nil,
            relayRegion: nil,
            httpMillis: nil,
            succeeded: true
        )
        XCTAssertNil(ConnectionRouteFormatting.inlineProbeDetail(emptySuccessLAN))
        XCTAssertEqual(
            ConnectionRouteFormatting.connectionRouteSummary(
                methodTitle: lanTitle,
                probeDetail: ConnectionRouteFormatting.inlineProbeDetail(emptySuccessLAN)
            ),
            lanTitle
        )

        let failedLAN = FallbackRouteProbe(
            checkedAt: Date(),
            pathKind: nil,
            relayRegion: nil,
            httpMillis: nil,
            succeeded: false
        )
        XCTAssertEqual(
            ConnectionRouteFormatting.connectionRouteSummary(
                methodTitle: lanTitle,
                probeDetail: ConnectionRouteFormatting.inlineProbeDetail(failedLAN)
            ),
            "\(lanTitle) · \(L10n.text("ui.route_probe_failed"))"
        )

        let tailcatDirect = makeDiagnostic(path: "direct", latencyMillis: 8, requestLatencyMillis: 40)
        XCTAssertEqual(
            ConnectionRouteFormatting.connectionRouteSummary(
                methodTitle: builtInTitle,
                probeDetail: ConnectionRouteFormatting.inlineProbeDetail(tailcatDirect)
            ),
            "\(builtInTitle) · \(L10n.text("ui.route_path_direct")) 8 ms"
        )

        let mimiRelay = makeDiagnostic(path: "derp", latencyMillis: 42, derpRegionCode: "sha", requestLatencyMillis: 180)
        XCTAssertEqual(
            ConnectionRouteFormatting.connectionRouteSummary(
                methodTitle: mimiTitle,
                probeDetail: ConnectionRouteFormatting.inlineProbeDetail(mimiRelay)
            ),
            "\(mimiTitle) · \(L10n.text("ui.route_path_relay")) 42 ms"
        )

        let tailcatHTTPFailed = makeDiagnostic(path: "direct", latencyMillis: 8, requestSucceeded: false)
        XCTAssertEqual(
            ConnectionRouteFormatting.connectionRouteSummary(
                methodTitle: builtInTitle,
                probeDetail: ConnectionRouteFormatting.inlineProbeDetail(tailcatHTTPFailed)
            ),
            "\(builtInTitle) · \(L10n.text("ui.route_path_direct")) · \(L10n.text("ui.tailcat_request_failed"))"
        )

        let tailcatFailed = makeDiagnostic(path: "failed", succeeded: false, requestSucceeded: false)
        XCTAssertEqual(
            ConnectionRouteFormatting.connectionRouteSummary(
                methodTitle: builtInTitle,
                probeDetail: ConnectionRouteFormatting.inlineProbeDetail(tailcatFailed)
            ),
            "\(builtInTitle) · \(L10n.text("ui.route_probe_failed"))"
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
