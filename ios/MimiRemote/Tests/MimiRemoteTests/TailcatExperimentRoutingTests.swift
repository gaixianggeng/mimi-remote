import Combine
import XCTest
@testable import MimiRemote

@MainActor
final class TailcatExperimentRoutingTests: XCTestCase {
    func testRuntimeFailedCloseInvalidatesRouteBeforeReplacement() async throws {
        let recorder = TailcatProxyFactoryRecorder(results: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153"),
        ], closeFailures: [1])
        let runtime = TailcatExperimentRuntime(proxyFactory: recorder.make)
        _ = try await runtime.start(address: "tailcat:mac-a", privateKey: "private-key")

        await XCTAssertThrowsErrorAsync(
            try await runtime.prepare(address: "tailcat:mac-b", privateKey: "private-key")
        ) { error in
            XCTAssertEqual(error as? TailcatRuntimeStubError, .closeFailed)
        }
        let endpointAfterFailure = await runtime.currentEndpoint()
        XCTAssertNil(endpointAfterFailure)
        XCTAssertEqual(recorder.snapshot().addresses, ["tailcat:mac-a"])

        let endpoint = try await runtime.start(address: "tailcat:mac-b", privateKey: "private-key")
        XCTAssertEqual(endpoint, "http://127.0.0.1:49153")
        XCTAssertEqual(recorder.snapshot().maximumActiveCount, 1)
    }

    func testRuntimeFailedCandidateCloseClearsPendingRollback() async throws {
        for stopsInsteadOfDiscard in [false, true] {
            let recorder = TailcatProxyFactoryRecorder(results: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153"),
                .success("http://127.0.0.1:49154"),
            ], closeFailures: [2])
            let runtime = TailcatExperimentRuntime(proxyFactory: recorder.make)
            _ = try await runtime.start(address: "tailcat:mac-a", privateKey: "private-key")
            let candidate = try await runtime.prepare(address: "tailcat:mac-b", privateKey: "private-key")

            do {
                if stopsInsteadOfDiscard {
                    try await runtime.stop()
                } else {
                    _ = try await runtime.discardPrepared(endpoint: candidate)
                }
                XCTFail("关闭错误必须继续传给调用方")
            } catch {
                XCTAssertEqual(error as? TailcatRuntimeStubError, .closeFailed)
            }
            let endpointAfterFailure = await runtime.currentEndpoint()
            let hasPrepared = await runtime.hasPrepared(endpoint: candidate)
            XCTAssertNil(endpointAfterFailure)
            XCTAssertFalse(hasPrepared)

            // 迟到的清理不能根据已经失效的候选记录重新启动旧线路。
            let lateDiscard = try await runtime.discardPrepared(endpoint: candidate)
            XCTAssertNil(lateDiscard)
            XCTAssertEqual(recorder.snapshot().addresses, ["tailcat:mac-a", "tailcat:mac-b"])
        }
    }

    func testProfileSwitchCloseFailureDoesNotPublishConnectedRoute() async throws {
        let suiteName = "TailcatExperimentRoutingTests.CloseFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = [
            ConnectionProfile(
                id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
            ConnectionProfile(
                id: "mac-b", displayName: "Mac B", endpoint: "http://100.64.0.20:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
        defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        for profile in profiles {
            try tokenStore.save("test-token", profileID: profile.id)
            try tokenStore.saveTailcatAddress("tailcat:\(profile.id)", profileID: profile.id)
        }
        let store = AppStore(
            defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )
        let recorder = TailcatProxyFactoryRecorder(results: [
            .success("http://127.0.0.1:49152"),
        ], closeFailures: [1])
        let runtime = TailcatExperimentRuntime(proxyFactory: recorder.make)
        let controller = TailcatExperimentController(
            appStore: store, defaults: defaults, tokenStore: tokenStore, runtime: runtime,
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "private-key" },
                publicKey: { _ in "nodekey:public-key" }
            )
        )
        let initialReady = await controller.prepareRoute(appStore: store)
        XCTAssertTrue(initialReady)

        await XCTAssertThrowsErrorAsync(
            try await controller.prepareConnectionProfileSwitch(id: "mac-b", appStore: store)
        ) { error in
            XCTAssertEqual(error as? TailcatRuntimeStubError, .closeFailed)
        }

        XCTAssertEqual(store.activeConnectionProfileID, "mac-a")
        XCTAssertEqual(store.connectionEndpoint, "http://127.0.0.1:1")
        XCTAssertTrue(store.isTailcatExperimentModeEnabled)
        XCTAssertEqual(controller.state, .starting)
        XCTAssertEqual(recorder.snapshot().addresses, ["tailcat:mac-a"])
    }

    func testRuntimeProfileReplacementNeverOverlapsNativeEngines() async throws {
        let recorder = TailcatProxyFactoryRecorder(results: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153"),
            .success("http://127.0.0.1:49154"),
        ])
        let runtime = TailcatExperimentRuntime(proxyFactory: recorder.make)

        _ = try await runtime.start(address: "tailcat:mac-a", privateKey: "private-key")
        let candidate = try await runtime.prepare(address: "tailcat:mac-b", privateKey: "private-key")
        let restored = try await runtime.discardPrepared(endpoint: candidate)
        let snapshot = recorder.snapshot()

        XCTAssertEqual(restored, "http://127.0.0.1:49154")
        XCTAssertEqual(snapshot.maximumActiveCount, 1)
        XCTAssertEqual(snapshot.addresses, ["tailcat:mac-a", "tailcat:mac-b", "tailcat:mac-a"])
    }

    func testRuntimeFailedCandidateStartRestoresPreviousRouteWithoutOverlap() async throws {
        let recorder = TailcatProxyFactoryRecorder(results: [
            .success("http://127.0.0.1:49152"),
            .failure(.startFailed),
            .success("http://127.0.0.1:49154"),
        ])
        let runtime = TailcatExperimentRuntime(proxyFactory: recorder.make)
        _ = try await runtime.start(address: "tailcat:mac-a", privateKey: "private-key")

        do {
            _ = try await runtime.prepare(address: "tailcat:mac-b", privateKey: "private-key")
            XCTFail("候选启动失败必须向调用方返回错误")
        } catch {
            XCTAssertTrue(error is TailcatRuntimeStubError)
        }
        let restored = await runtime.currentEndpoint()
        let snapshot = recorder.snapshot()

        XCTAssertEqual(restored, "http://127.0.0.1:49154")
        XCTAssertEqual(snapshot.maximumActiveCount, 1)
        XCTAssertEqual(snapshot.addresses, ["tailcat:mac-a", "tailcat:mac-b", "tailcat:mac-a"])
    }

    func testConnectionMethodSummaryReflectsRouteStateInsteadOfEnabledFlag() {
        XCTAssertEqual(TailcatExperimentState.unavailable.connectionMethodSummary,
                       L10n.text("ui.tailcat_framework_unavailable"))
        XCTAssertEqual(TailcatExperimentState.needsAddress.connectionMethodSummary,
                       L10n.text("ui.tailcat_needs_address"))
        XCTAssertEqual(TailcatExperimentState.starting.connectionMethodSummary,
                       L10n.text("ui.connecting"))
        XCTAssertEqual(TailcatExperimentState.failed(message: "offline").connectionMethodSummary,
                       L10n.text("ui.connection_failed"))
        XCTAssertEqual(TailcatExperimentState.usingTemporaryRoute(.lan).connectionMethodSummary,
                       L10n.format("ui.managed_connection_using_temporary_route", ConnectionProfileRoute.lan.title))
        XCTAssertEqual(TailcatExperimentState.connected(endpoint: "http://127.0.0.1:8787").connectionMethodSummary,
                       L10n.text("ui.connected"))
        XCTAssertEqual(TailcatExperimentState.disabled.connectionMethodSummary,
                       L10n.text("ui.deactivated"))
    }

    func testUnavailableManagedRouteStaysFailClosedUntilManualFallback() async throws {
        let fixture = try makeControllerFixture(
            startResults: [],
            managedProfile: true,
            bridgeAvailable: false
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let prepared = await fixture.controller.prepareRoute(appStore: fixture.store)
        let startCallCount = await fixture.runtime.startCallCount()

        XCTAssertFalse(prepared)
        XCTAssertTrue(fixture.controller.isEnabled)
        XCTAssertEqual(fixture.controller.state, .unavailable)
        XCTAssertTrue(fixture.store.isTailcatExperimentModeEnabled)
        XCTAssertEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:1")
        XCTAssertEqual(startCallCount, 0)
        XCTAssertTrue(ManagedConnectionDevicesView.showsManagedRecoveryActions(
            tailcatState: fixture.controller.state,
            connectionFailed: false
        ))

        let usedFallback = await fixture.controller.useSavedRouteOnce(.tailscale, appStore: fixture.store)

        XCTAssertTrue(usedFallback)
        XCTAssertEqual(fixture.controller.state, .usingTemporaryRoute(.tailscale))
        XCTAssertFalse(fixture.store.isTailcatExperimentModeEnabled)
        XCTAssertEqual(fixture.store.connectionEndpoint, "http://100.64.0.10:8787")
    }

    func testManagedConnectionLANHintOnlyForFailedUnsubscribedLANProfiles() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func shows(
            route: ConnectionProfileRoute? = .lan,
            failed: Bool = true,
            confirmedNotSubscribed: Bool = true,
            dismissedAgo: TimeInterval? = nil
        ) -> Bool {
            InitialConnectionSettingsSections.showsManagedConnectionLANHint(
                route: route,
                connectionFailed: failed,
                confirmedNotSubscribed: confirmedNotSubscribed,
                dismissedAt: dismissedAgo.map { now.addingTimeInterval(-$0) },
                now: now
            )
        }

        XCTAssertTrue(shows())
        // 只针对局域网档案：Tailscale、托管线路或尚无档案时不提示。
        XCTAssertFalse(shows(route: .tailscale))
        XCTAssertFalse(shows(route: .managedTailcat))
        XCTAssertFalse(shows(route: nil))
        XCTAssertFalse(shows(failed: false))
        // 已订阅或订阅状态还没核验完（检查中、失败、待批准）都不提示。
        XCTAssertFalse(shows(confirmedNotSubscribed: false))
        // 关闭后 7 天内不再出现，满 7 天再出现。
        let snooze = InitialConnectionSettingsSections.managedConnectionLANHintSnooze
        XCTAssertFalse(shows(dismissedAgo: snooze - 60))
        XCTAssertTrue(shows(dismissedAgo: snooze))
    }

    func testOneTapManagedUpgradeOffersAllConnectedFreeRoutes() {
        for route in [ConnectionProfileRoute.lan, .tailscale, .https] {
            XCTAssertTrue(ManagedConnectionDevicesView.canUpgradeCurrentComputer(route: route, connected: true))
            XCTAssertFalse(ManagedConnectionDevicesView.canUpgradeCurrentComputer(route: route, connected: false))
        }
        // 异步操作可以经免费 Tailcat 发起；已启用中转的电脑无需重复接入。
        XCTAssertTrue(ManagedConnectionDevicesView.canUpgradeCurrentComputer(route: .customTailcat, connected: true))
        XCTAssertFalse(ManagedConnectionDevicesView.canUpgradeCurrentComputer(route: .managedTailcat, connected: true))
        XCTAssertFalse(ManagedConnectionDevicesView.canUpgradeCurrentComputer(route: nil, connected: true))
    }

    func testConnectStepOnlyOffersThePathThatCanWork() {
        typealias Step = ManagedConnectionDevicesView.ConnectStep
        for route in [ConnectionProfileRoute.lan, .tailscale, .https] {
            XCTAssertEqual(ManagedConnectionDevicesView.connectStep(route: route, connected: true), Step.oneTap)
            XCTAssertEqual(ManagedConnectionDevicesView.connectStep(route: route, connected: false), Step.backToSameNetwork)
        }
        XCTAssertEqual(ManagedConnectionDevicesView.connectStep(route: .customTailcat, connected: true), Step.oneTap)
        XCTAssertEqual(ManagedConnectionDevicesView.connectStep(route: nil, connected: false), Step.fromComputer)
        XCTAssertEqual(ManagedConnectionDevicesView.connectStep(route: .managedTailcat, connected: true), Step.connected)
        XCTAssertEqual(ManagedConnectionDevicesView.connectStep(route: .managedTailcat, connected: false), Step.reconnecting)
    }

    func testOneTapUpgradeKeepsValidGrantDuringEntitlementRefresh() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func grant(expiresIn interval: TimeInterval) -> ManagedConnectionEntitlementGrant {
            ManagedConnectionEntitlementGrant(
                entitlement: ManagedConnectionEntitlement(
                    id: "entitlement-id",
                    productID: ManagedConnectionProductID.annual,
                    status: .active,
                    expiresAt: now.addingTimeInterval(interval)
                ),
                token: "in-memory-token",
                tokenExpiresAt: now.addingTimeInterval(60)
            )
        }

        XCTAssertTrue(ManagedConnectionDevicesView.hasEntitlementForUpgrade(
            status: .entitled(grant(expiresIn: 3_600).entitlement), grant: nil, now: now
        ))
        // 凭证按计划刷新时状态短暂变成检查中，手里的权益仍有效就不能挡住。
        XCTAssertTrue(ManagedConnectionDevicesView.hasEntitlementForUpgrade(
            status: .resolving, grant: grant(expiresIn: 3_600), now: now
        ))
        XCTAssertFalse(ManagedConnectionDevicesView.hasEntitlementForUpgrade(
            status: .resolving, grant: grant(expiresIn: -1), now: now
        ))
        XCTAssertFalse(ManagedConnectionDevicesView.hasEntitlementForUpgrade(
            status: .available, grant: nil, now: now
        ))
    }

    func testManagedPairingLinkErrorsDecodeStableCodes() {
        func decode(_ status: Int, _ json: String) -> ManagedPairingLinkAPIError? {
            ManagedPairingLinkAPIError.decode(status: status, data: Data(json.utf8))
        }

        XCTAssertEqual(
            decode(409, #"{"code":"tailcat_self_hosted_clients_present","error":"x","paired_device_count":2}"#),
            .selfHostedClientsPresent(count: 2)
        )
        XCTAssertEqual(decode(409, #"{"code":"tailcat_operation_in_progress","error":"x"}"#), .busy)
        XCTAssertEqual(
            decode(503, #"{"code":"tailcat_pair_failed","error":"生成失败"}"#),
            .failed(code: "tailcat_pair_failed", message: "生成失败")
        )
        // v1.1.8 及更早没有这个接口，返回普通 404。
        XCTAssertEqual(decode(404, #"{"error":"not found"}"#), .hostTooOld)
        XCTAssertEqual(decode(404, "not found"), .hostTooOld)
        XCTAssertEqual(
            ManagedPairingLinkAPIError.hostTooOld.errorDescription,
            L10n.text("ui.managed_devices_host_too_old")
        )
        // 内部原因不把 Tailcat 等术语露给用户，只留错误代码。
        let failure = ManagedPairingLinkAPIError.failed(code: "tailcat_pair_failed", message: "Tailcat 节点未就绪")
        XCTAssertFalse(failure.errorDescription?.contains("节点未就绪") ?? true)
        XCTAssertTrue(failure.errorDescription?.contains("tailcat_pair_failed") ?? false)
        XCTAssertEqual(
            ManagedPairingLinkAPIError.failed(code: "tailcat_agents_disabled", message: "private detail").errorDescription,
            PairingErrorMapper.localizedMessage(code: "no_enabled_assistant")
        )
        XCTAssertEqual(
            ManagedPairingLinkAPIError.failed(code: "private value", message: "private detail").errorDescription,
            PairingErrorMapper.safeFallbackCopy
        )
        // 鉴权失败与没有 code 的旧响应交回通用处理，凭据失效逻辑不变。
        XCTAssertNil(decode(401, #"{"code":"unauthorized","error":"x"}"#))
        XCTAssertNil(decode(400, #"{"error":"invalid json"}"#))
        XCTAssertNil(decode(500, "not json"))
    }

    func testOneTapManagedUpgradePreservesSavedRoutesAndDNS() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        let routes: [(String, String?, ConnectionProfileRoute)] = [
            ("http://192.168.1.20:8787", nil, .lan),
            ("https://mac.example.com", nil, .https),
            ("http://100.64.0.10:8787", nil, .tailscale),
            ("http://100.64.0.10:8787", "studio.tailnet.ts.net", .tailscale),
        ]
        for (endpoint, dnsName, route) in routes {
            ManagedUpgradeURLProtocol.configure { request in
                request.respond(body: #"{"endpoint":"http://127.0.0.1:8787","token":"managed-token","tailcat_address":"tailcat:stable"}"#)
            }
            let authorizer = ManagedPairingAuthorizerStub()
            let fixture = try makeControllerFixture(
                startResults: [.success("http://127.0.0.1:49152"), .success("http://127.0.0.1:49153")],
                managedPairingAuthorizer: authorizer
            )
            defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
            try await seedUpgradeProfile(fixture.store, endpoint: endpoint, dnsName: dnsName)
            let original = try XCTUnwrap(fixture.store.activeConnectionProfile)
            let context = try ManagedConnectionUpgradeContext(appStore: fixture.store, client: fixture.store.client())
            let sessions = SessionStore(
                appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
                tailcatExperimentController: fixture.controller
            )
            let url = try XCTUnwrap(URL(string: Self.managedTailcatPairingURL))

            _ = try await sessions.applyManagedPairingURL(url, upgrading: context)

            XCTAssertEqual(fixture.store.activeConnectionProfileID, original.id)
            XCTAssertEqual(fixture.store.connectionProfiles.count, 1)
            XCTAssertEqual(fixture.store.activeConnectionProfile?.endpoint, endpoint)
            XCTAssertEqual(fixture.store.activeConnectionProfile?.tailscaleDNSName, dnsName)
            XCTAssertEqual(fixture.store.activeConnectionProfile?.connectionRoute, .managedTailcat)
            XCTAssertEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:49153")
            XCTAssertEqual(fixture.store.savedFallbackConnectionRoute, route)
            XCTAssertEqual(authorizer.completions.count, 1)
            let claim = try XCTUnwrap(ManagedUpgradeURLProtocol.requests.first?.httpBody)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: claim) as? [String: Any])
            XCTAssertEqual(payload["endpoint"] as? String, "http://127.0.0.1:8787", "签名票据必须原样发送")

            let recovered = await fixture.controller.useSavedRouteOnce(route, appStore: fixture.store)
            XCTAssertTrue(recovered)
            XCTAssertEqual(fixture.store.connectionEndpoint, original.connectionCandidates.first)
            XCTAssertEqual(fixture.store.activeConnectionProfile?.connectionRoute, .managedTailcat)
        }
    }

    /// 免费节点不通时不能挡住开通 Mimi：用户正是因为连不上才需要它。
    func testActivationContinuesWhenFreeBackupNodeIsUnreachable() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        ManagedUpgradeURLProtocol.configure { request in
            request.respond(body: #"{"endpoint":"http://127.0.0.1:8787","token":"managed-token","tailcat_address":"tailcat:managed"}"#)
        }
        let authorizer = ManagedPairingAuthorizerStub()
        let fixture = try makeControllerFixture(
            startResults: [
                .failure(.startFailed),
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153")
            ],
            managedPairingAuthorizer: authorizer
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store, endpoint: "http://100.64.0.10:8787", dnsName: nil)
        let profileID = try XCTUnwrap(fixture.store.activeConnectionProfileID)
        let context = try ManagedConnectionUpgradeContext(appStore: fixture.store, client: fixture.store.client())
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )
        let url = try XCTUnwrap(URL(string: Self.managedTailcatPairingURL + "&tailcat_free_pair_address=tailcat%3Afree-pair"))

        _ = try await sessions.applyManagedPairingURL(url, upgrading: context)

        XCTAssertEqual(fixture.store.activeConnectionProfile?.connectionRoute, .managedTailcat)
        XCTAssertEqual(authorizer.completions.count, 1)
        let starts = await fixture.runtime.startCallCount()
        XCTAssertEqual(starts, 3, "必须先试过免费节点")
        XCTAssertEqual(try fixture.tokenStore.loadFreeTailcatAddress(profileID: profileID), "", "备份之后再补，不能猜")
    }

    func testManagedScanWithoutUpgradeStillUsesTicketEndpoint() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        ManagedUpgradeURLProtocol.configure { request in
            request.respond(body: #"{"endpoint":"http://127.0.0.1:8787","token":"managed-token","tailcat_address":"tailcat:stable"}"#)
        }
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152"), .success("http://127.0.0.1:49153")],
            managedPairingAuthorizer: ManagedPairingAuthorizerStub()
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )

        _ = try await sessions.applyManagedPairingURL(try XCTUnwrap(URL(string: Self.managedTailcatPairingURL)))

        XCTAssertEqual(fixture.store.activeConnectionProfile?.endpoint, "http://127.0.0.1:8787")
        XCTAssertEqual(fixture.store.activeConnectionProfile?.connectionRoute, .managedTailcat)
    }

    func testRollbackAfterHostSwitchUsesOriginalComputerAndCredential() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        let fixture = try makeControllerFixture(startResults: [])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store)
        let context = try ManagedConnectionUpgradeContext(appStore: fixture.store,
            client: AgentAPIClient(endpoint: fixture.store.connectionEndpoint, token: "token-a"))
        try await seedUpgradeProfile(fixture.store, id: "mac-b", endpoint: "http://192.168.1.21:8787")
        ManagedUpgradeURLProtocol.configure { $0.respond(body: #"{"state":"rolled_back"}"#) }

        let task = Task { await context.rollbackRelayActivation(requestID: UUID(), appStore: fixture.store) }
        task.cancel()
        await task.value

        XCTAssertEqual(ManagedUpgradeURLProtocol.requests.count, 1, "取消启用后仍需发出清理请求")
        XCTAssertEqual(ManagedUpgradeURLProtocol.requests.first?.url?.host, "192.168.1.20")
        XCTAssertEqual(ManagedUpgradeURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer token-a")
    }

    func testUpgradeConfirmationUsesOriginalClientAndStopsAfterSwitchingAwayAndBack() async throws {
        let fixture = try makeControllerFixture(startResults: [])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store)
        let session = makeUpgradeHTTPSession()
        defer { session.invalidateAndCancel() }
        let client = AgentAPIClient(endpoint: fixture.store.connectionEndpoint, token: "token-a", session: session)
        let context = try ManagedConnectionUpgradeContext(appStore: fixture.store, client: client)
        ManagedUpgradeURLProtocol.configure { request in
            request.respond(status: 409, body: #"{"code":"tailcat_self_hosted_clients_present","paired_device_count":2}"#)
        }
        await XCTAssertThrowsErrorAsync(try await context.requestPairingLink(confirmResetSelfHosted: false, appStore: fixture.store)) {
            XCTAssertEqual($0 as? ManagedPairingLinkAPIError, .selfHostedClientsPresent(count: 2))
        }
        ManagedUpgradeURLProtocol.configure { request in
            request.respond(body: Self.upgradeLinkResponse)
        }
        _ = try await context.requestPairingLink(confirmResetSelfHosted: true, appStore: fixture.store)
        XCTAssertEqual(ManagedUpgradeURLProtocol.requests.count, 1)
        XCTAssertEqual(ManagedUpgradeURLProtocol.requests.first?.url?.host, "192.168.1.20")
        XCTAssertEqual(ManagedUpgradeURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer token-a")
        let body = try XCTUnwrap(ManagedUpgradeURLProtocol.requests.first?.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Bool])
        XCTAssertEqual(payload["confirm_reset_self_hosted"], true)

        try await seedUpgradeProfile(fixture.store, id: "mac-b", endpoint: "http://192.168.1.21:8787")
        await XCTAssertThrowsErrorAsync(try await context.requestPairingLink(confirmResetSelfHosted: true, appStore: fixture.store)) {
            XCTAssertTrue($0 is CancellationError)
        }
        try await seedUpgradeProfile(fixture.store)
        await XCTAssertThrowsErrorAsync(try await context.requestPairingLink(confirmResetSelfHosted: true, appStore: fixture.store)) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertEqual(ManagedUpgradeURLProtocol.requests.count, 1, "过期确认不能发出第二次请求")
    }

    func testUpgradeIgnoresLateSuccessAndResetConfirmationAfterHostSwitch() async throws {
        for status in [200, 409] {
            let fixture = try makeControllerFixture(startResults: [])
            defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
            try await seedUpgradeProfile(fixture.store)
            let session = makeUpgradeHTTPSession()
            defer { session.invalidateAndCancel() }
            let context = try ManagedConnectionUpgradeContext(
                appStore: fixture.store,
                client: AgentAPIClient(endpoint: fixture.store.connectionEndpoint, token: "token-a", session: session)
            )
            let requestStarted = expectation(description: "upgrade request started")
            var pending: ManagedUpgradeURLProtocol?
            ManagedUpgradeURLProtocol.configure { request in
                pending = request
                requestStarted.fulfill()
            }
            let task = Task { try await context.requestPairingLink(confirmResetSelfHosted: false, appStore: fixture.store) }
            await fulfillment(of: [requestStarted], timeout: 2)
            try await seedUpgradeProfile(fixture.store, id: "mac-b", endpoint: "http://192.168.1.21:8787")
            pending?.respond(status: status, body: status == 200 ? Self.upgradeLinkResponse : #"{"code":"tailcat_self_hosted_clients_present","paired_device_count":2}"#)

            await XCTAssertThrowsErrorAsync(try await task.value) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertEqual(fixture.store.activeConnectionProfileID, "mac-b")
            XCTAssertEqual(fixture.store.activeConnectionProfile?.endpoint, "http://192.168.1.21:8787")
        }
    }

    func testCancelledUpgradeCannotRequestOrPublishConfirmation() async throws {
        let fixture = try makeControllerFixture(startResults: [])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store)
        let context = try ManagedConnectionUpgradeContext(appStore: fixture.store, client: fixture.store.client())
        ManagedUpgradeURLProtocol.configure { _ in XCTFail("取消后不应发送请求") }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await context.requestPairingLink(confirmResetSelfHosted: true, appStore: fixture.store)
        }
        await XCTAssertThrowsErrorAsync(try await task.value) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(ManagedUpgradeURLProtocol.requests.isEmpty)
    }

    func testUpgradeCancellationWhileWaitingDoesNotPublishNetworkErrorOrConfirmation() async throws {
        let fixture = try makeControllerFixture(startResults: [])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store)
        let session = makeUpgradeHTTPSession()
        defer { session.invalidateAndCancel() }
        let context = try ManagedConnectionUpgradeContext(
            appStore: fixture.store,
            client: AgentAPIClient(endpoint: fixture.store.connectionEndpoint, token: "token-a", session: session)
        )
        // 当前测试让出主执行器后任务才开始。由协议在收到请求、还未回包时取消，避免和调度耗时竞速。
        let task = Task { @MainActor in
            try await context.requestPairingLink(confirmResetSelfHosted: false, appStore: fixture.store)
        }
        ManagedUpgradeURLProtocol.configure { _ in task.cancel() }

        await XCTAssertThrowsErrorAsync(try await task.value) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(ManagedUpgradeURLProtocol.requests.map { $0.url?.path }, ["/api/tailcat/managed-pairing-link"])
        XCTAssertEqual(fixture.store.activeConnectionProfileID, "mac-a")
        XCTAssertEqual(fixture.store.activeConnectionProfile?.connectionRoute, .lan)
    }

    func testStaleUpgradeCannotStartManagedAuthorizationOrClaim() async throws {
        let authorizer = ManagedPairingAuthorizerStub()
        let fixture = try makeControllerFixture(startResults: [], managedPairingAuthorizer: authorizer)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        try await seedUpgradeProfile(fixture.store)
        let context = try ManagedConnectionUpgradeContext(appStore: fixture.store, client: fixture.store.client())
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller
        )
        try await seedUpgradeProfile(fixture.store, id: "mac-b", endpoint: "http://192.168.1.21:8787")

        await XCTAssertThrowsErrorAsync(try await sessions.applyManagedPairingURL(
            try XCTUnwrap(URL(string: Self.managedTailcatPairingURL)), upgrading: context
        )) { XCTAssertTrue($0 is CancellationError) }

        XCTAssertTrue(authorizer.requests.isEmpty)
        let starts = await fixture.runtime.startCallCount()
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(fixture.store.activeConnectionProfileID, "mac-b")
    }

    func seedUpgradeProfile(
        _ store: AppStore,
        id: String = "mac-a",
        endpoint: String = "http://192.168.1.20:8787",
        dnsName: String? = nil
    ) async throws {
        _ = try await store.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: endpoint, token: "token-a",
            profileTarget: store.connectionProfiles.contains(where: { $0.id == id })
                ? .existingProfile(id: id) : .newProfile(id: id, displayName: id),
            tailscaleDNSName: dnsName
        ))
    }

    private func makeUpgradeHTTPSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ManagedUpgradeURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private static let upgradeLinkResponse =
        #"{"pair_url":"mimiremote://pair","pair_expires_at":"2100-01-01T00:00:00Z","mode":"managed"}"#

    func testManagedRouteWithoutAddressStaysFailClosedAndOffersManualFallback() async throws {
        let fixture = try makeControllerFixture(
            startResults: [],
            managedProfile: true,
            managedAddress: nil
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let prepared = await fixture.controller.prepareRoute(appStore: fixture.store)

        XCTAssertFalse(prepared)
        XCTAssertTrue(fixture.controller.isEnabled)
        XCTAssertEqual(fixture.controller.state, .needsAddress)
        XCTAssertTrue(fixture.store.isTailcatExperimentModeEnabled)
        XCTAssertEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:1")
        XCTAssertTrue(ManagedConnectionDevicesView.showsManagedRecoveryActions(
            tailcatState: fixture.controller.state,
            connectionFailed: false
        ))

        let usedFallback = await fixture.controller.useSavedRouteOnce(.tailscale, appStore: fixture.store)

        XCTAssertTrue(usedFallback)
        XCTAssertEqual(fixture.controller.state, .usingTemporaryRoute(.tailscale))
        XCTAssertFalse(fixture.store.isTailcatExperimentModeEnabled)
    }

    func testFailedExternalPairingPreservesTemporaryDirectRoute() async throws {
        let fixture = try makeControllerFixture(startResults: [.failure(.startFailed)], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let app = fixture.store
        let controller = fixture.controller
        let usedFallback = await controller.useSavedRouteOnce(.tailscale, appStore: app)
        XCTAssertTrue(usedFallback)
        let previous = app.connectionEndpoint
        let saved = app.activeConnectionProfile
        let client = MockSessionStoreClient(projects: [], sessions: [], messagesResult: [])
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: controller, clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() }
        )

        await store.openPairingLink(try XCTUnwrap(URL(string: Self.freeTailcatPairingURL)))

        XCTAssertNotNil(app.lastError)
        XCTAssertEqual(app.activeConnectionProfile, saved)
        XCTAssertEqual(controller.state, .usingTemporaryRoute(.tailscale))
        XCTAssertFalse(app.isTailcatExperimentModeEnabled)
        XCTAssertTrue(app.connectionEndpoint == previous)
    }

    func testForegroundRecoveryPreservesTemporaryManagedFallback() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")],
            managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let prepared = await fixture.controller.prepareRoute(appStore: fixture.store)
        let usedFallback = await fixture.controller.useSavedRouteOnce(.tailscale, appStore: fixture.store)
        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)
        let refresh = await fixture.controller.refreshPathDiagnostic(appStore: fixture.store, reconnectIfNeeded: true)
        let startCallCount = await fixture.runtime.startCallCount()

        XCTAssertTrue(prepared)
        XCTAssertTrue(usedFallback)
        XCTAssertTrue(recovered)
        XCTAssertNil(refresh)
        XCTAssertEqual(startCallCount, 1)
        XCTAssertEqual(fixture.controller.state, .usingTemporaryRoute(.tailscale))
        XCTAssertFalse(fixture.store.isTailcatExperimentModeEnabled)
        XCTAssertEqual(fixture.store.activeConnectionProfile?.connectionRoute, .managedTailcat)
    }

    func testManagedRetryRebuildsClosedLocalPortOnFirstAttempt() async throws {
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153")
            ],
            localEndpointProbe: { _ in false },
            managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let prepared = await fixture.controller.prepareRoute(appStore: fixture.store)
        XCTAssertTrue(prepared)

        let recovered = await fixture.controller.retryManagedConnection(appStore: fixture.store)
        let starts = await fixture.runtime.startCallCount()

        XCTAssertTrue(recovered)
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:49153")
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49153"))
    }

    func testManagedRetryLeavesTemporaryRouteAndStartsTailcat() async throws {
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153")
            ],
            managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let prepared = await fixture.controller.prepareRoute(appStore: fixture.store)
        let usedFallback = await fixture.controller.useSavedRouteOnce(.tailscale, appStore: fixture.store)
        XCTAssertTrue(prepared)
        XCTAssertTrue(usedFallback)

        let recovered = await fixture.controller.retryManagedConnection(appStore: fixture.store)
        let starts = await fixture.runtime.startCallCount()

        XCTAssertTrue(recovered)
        XCTAssertEqual(starts, 2)
        XCTAssertTrue(fixture.store.isTailcatExperimentModeEnabled)
        XCTAssertEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:49153")
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49153"))
    }

    func testManagedFailureTelemetryDoesNotDelayFailureResult() async throws {
        let reporter = ManagedConnectionEventReporterStub()
        reporter.blocksReports = true
        let reportStarted = expectation(description: "telemetry started")
        reporter.onReport = { reportStarted.fulfill() }
        let routeFinished = expectation(description: "route failure returned")
        let fixture = try makeControllerFixture(
            startResults: [.failure(.startFailed)],
            managedProfile: true,
            managedConnectionEventReporter: reporter
        )
        defer {
            reporter.releaseBlockedReport()
            fixture.defaults.removePersistentDomain(forName: fixture.suiteName)
        }

        Task { @MainActor in
            let ready = await fixture.controller.prepareRoute(appStore: fixture.store)
            XCTAssertFalse(ready)
            routeFinished.fulfill()
        }

        await fulfillment(of: [routeFinished, reportStarted], timeout: 1)
        guard case .failed = fixture.controller.state else {
            return XCTFail("线路失败必须先于旁路遥测返回")
        }
    }

    func testConcurrentManagedPreparationEmitsOneConnectionEvent() async throws {
        // 本例只验证并发上报次数；诊断不能访问可能被 CI 占用的真实回环端口。
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TailcatUnavailableHealthURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let reporter = ManagedConnectionEventReporterStub()
        let reported = expectation(description: "one managed event")
        reporter.onReport = { reported.fulfill() }
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")],
            blockedStartCall: 1,
            managedProfile: true,
            managedConnectionEventReporter: reporter,
            agentAPISession: session
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let first = Task { await fixture.controller.prepareRoute(appStore: fixture.store, forStartup: true) }
        await fixture.runtime.waitForBlockedStart()
        let second = Task { await fixture.controller.prepareRoute(appStore: fixture.store, forStartup: true) }
        await waitForTwoRoutePreparationWaiters(fixture.controller)
        await fixture.runtime.releaseBlockedStart()

        let firstResult = await first.value
        let secondResult = await second.value
        await fulfillment(of: [reported], timeout: 1)
        for _ in 0..<5 { await Task.yield() }
        let startCallCount = await fixture.runtime.startCallCount()
        let activeEndpoint = await fixture.runtime.currentEndpoint()
        XCTAssertEqual(activeEndpoint, "http://127.0.0.1:49152")
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, activeEndpoint)
        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult)
        XCTAssertEqual(reporter.events.count, 1)
        XCTAssertEqual(startCallCount, 1)
    }

    func testCancellingOneStartupWaiterKeepsTheSharedTunnel() async throws {
        let endpoint = "http://127.0.0.1:49152"
        let fixture = try makeControllerFixture(
            startResults: [.success(endpoint)], blockedStartCall: 1, managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let first = Task { await fixture.controller.prepareRoute(appStore: fixture.store, forStartup: true) }
        await fixture.runtime.waitForBlockedStart()
        let second = Task { await fixture.controller.prepareRoute(appStore: fixture.store, forStartup: true) }
        await waitForTwoRoutePreparationWaiters(fixture.controller)
        first.cancel()
        await fixture.runtime.releaseBlockedStart()
        let cancelled = await first.value
        let connected = await second.value
        XCTAssertFalse(cancelled)
        XCTAssertTrue(connected)
        let activeEndpoint = await fixture.runtime.currentEndpoint()
        let starts = await fixture.runtime.startCallCount()
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(activeEndpoint, endpoint)
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, activeEndpoint)
    }

    private func waitForTwoRoutePreparationWaiters(_ controller: TailcatExperimentController) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while controller.routePreparationWaiterCountForTesting != 2 {
            guard ContinuousClock.now < deadline else { return XCTFail("第二个窗口应已加入同一次线路准备") }
            await Task.yield()
        }
    }

    func testManagedPairingRequiresCurrentManagedQRCodeBeforeStartingRuntime() async throws {
        let authorizer = ManagedPairingAuthorizerStub()
        let fixture = try makeControllerFixture(
            startResults: [.failure(.startFailed)],
            managedPairingAuthorizer: authorizer
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let url = try XCTUnwrap(URL(string: Self.legacyManagedTailcatPairingURL))

        do {
            try await fixture.controller.preparePairingURL(
                url,
                appStore: fixture.store,
                selection: .specified(.currentOrNew(displayName: nil)),
                requiresManagedAuthorization: true
            )
            XCTFail("旧版托管二维码缺少临时配对公钥时必须停止")
        } catch {
            XCTAssertEqual(error as? ManagedConnectionDeviceStoreError, .managedQRCodeRequired)
        }

        let startCallCount = await fixture.runtime.startCallCount()
        XCTAssertTrue(authorizer.requests.isEmpty)
        XCTAssertEqual(startCallCount, 0)
    }

    func testManagedPairingAuthorizesBeforePreparingTailcatRoute() async throws {
        let authorizer = ManagedPairingAuthorizerStub()
        let fixture = try makeControllerFixture(
            startResults: [.failure(.startFailed)],
            managedPairingAuthorizer: authorizer
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let url = try XCTUnwrap(URL(string: Self.managedTailcatPairingURL))

        await XCTAssertThrowsErrorAsync(
            try await fixture.controller.preparePairingURL(
                url,
                appStore: fixture.store,
                selection: .specified(.currentOrNew(displayName: nil)),
                requiresManagedAuthorization: true
            )
        )

        XCTAssertEqual(authorizer.requests.count, 1)
        XCTAssertEqual(authorizer.requests.first?.macInstallationID, "20000000-0000-4000-8000-000000000001")
        XCTAssertEqual(authorizer.requests.first?.macKey, "nodekey:mac-public")
        XCTAssertEqual(authorizer.requests.first?.pairingMacKey, "nodekey:pair-public")
        XCTAssertEqual(authorizer.requests.first?.mobileKey, "nodekey:public-key")
        let startCallCount = await fixture.runtime.startCallCount()
        XCTAssertEqual(startCallCount, 1)
        XCTAssertTrue(authorizer.completions.isEmpty)
    }

    func testFreeTailcatPairingDoesNotRequestManagedAuthorization() async throws {
        let authorizer = ManagedPairingAuthorizerStub()
        let fixture = try makeControllerFixture(
            startResults: [.failure(.startFailed)],
            managedPairingAuthorizer: authorizer
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let url = try XCTUnwrap(URL(string: Self.freeTailcatPairingURL))

        await XCTAssertThrowsErrorAsync(
            try await fixture.controller.preparePairingURL(
                url,
                appStore: fixture.store,
                selection: .specified(.currentOrNew(displayName: nil))
            )
        )

        let startCallCount = await fixture.runtime.startCallCount()
        XCTAssertTrue(authorizer.requests.isEmpty)
        XCTAssertEqual(startCallCount, 1)
    }

    /// 「添加电脑」等通用入口扫到托管二维码，也要走托管授权（#959）。按自建流程去连，
    /// 中继准入会拒绝未登记的身份，用户只能等到超时。
    func testManagedQRCodeFromGenericEntryRequestsManagedAuthorization() async throws {
        let authorizer = ManagedPairingAuthorizerStub()
        let fixture = try makeControllerFixture(
            startResults: [.failure(.startFailed)],
            managedPairingAuthorizer: authorizer
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let url = try XCTUnwrap(URL(string: Self.managedTailcatPairingURL))

        await XCTAssertThrowsErrorAsync(
            try await fixture.controller.preparePairingURL(
                url,
                appStore: fixture.store,
                selection: .specified(.currentOrNew(displayName: nil))
            )
        )

        XCTAssertEqual(authorizer.requests.count, 1)
        XCTAssertEqual(authorizer.requests.first?.pairingMacKey, "nodekey:pair-public")
    }

    /// 产品规则：托管是升级，不是门槛。没开通、名额已满或授权冲突时，通用入口扫码走免费节点（#966）。
    func testDualQRCodeConnectsFreeBeforeCheckingRelayEntitlement() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        for failure: Error in [
            ManagedConnectionDeviceStoreError.subscriptionRequired,
            ManagedConnectionDeviceAPIError.rejected(code: "device_limit_reached", deviceType: .mac, limit: 3),
            ManagedConnectionDeviceAPIError.rejected(code: "node_public_key_conflict", deviceType: nil, limit: nil),
            URLError(.notConnectedToInternet)
        ] {
            ManagedUpgradeURLProtocol.configure { request in
                request.respond(body: #"{"endpoint":"http://127.0.0.1:8787","token":"free-token","tailcat_address":"tailcat:free-stable"}"#)
            }
            let authorizer = ManagedPairingAuthorizerStub()
            authorizer.error = failure
            let fixture = try makeControllerFixture(
                startResults: [.success("http://127.0.0.1:49152"), .success("http://127.0.0.1:49153")],
                managedPairingAuthorizer: authorizer
            )
            defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
            let url = try XCTUnwrap(URL(string: Self.managedTailcatPairingURL + "&tailcat_free_pair_address=tailcat%3Afree-pair"))

            let prepared = try await fixture.controller.preparePairingURL(
                url,
                appStore: fixture.store,
                selection: .specified(.currentOrNew(displayName: nil))
            )

            XCTAssertEqual(authorizer.requests.count, 0)
            XCTAssertTrue(authorizer.completions.isEmpty)
            XCTAssertFalse(prepared.route.profileRoute.isManaged, "走免费节点的设备不能记成托管线路")
            let claim = try XCTUnwrap(ManagedUpgradeURLProtocol.requests.last?.httpBody)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: claim) as? [String: Any])
            XCTAssertNil(payload["managed_pairing_grant"], "免费节点的 claim 不能带托管授权")
            let addresses = await fixture.runtime.preparedAddresses()
            XCTAssertEqual(addresses, ["tailcat:free-pair", "tailcat:free-stable"], "没开通时不能去连托管配对节点")
        }
    }

    func testEntitledDeviceFirstConnectsFreeBeforeAutomaticActivation() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        ManagedUpgradeURLProtocol.configure { request in
            request.respond(body: #"{"endpoint":"http://127.0.0.1:8787","token":"managed-token","tailcat_address":"tailcat:managed-stable"}"#)
        }
        let authorizer = ManagedPairingAuthorizerStub()
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152"), .success("http://127.0.0.1:49153")],
            managedPairingAuthorizer: authorizer
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let url = try XCTUnwrap(URL(string: Self.managedTailcatPairingURL + "&tailcat_free_pair_address=tailcat%3Afree-pair"))

        let prepared = try await fixture.controller.preparePairingURL(
            url,
            appStore: fixture.store,
            selection: .specified(.currentOrNew(displayName: nil))
        )

        XCTAssertFalse(prepared.route.profileRoute.isManaged)
        XCTAssertEqual(authorizer.completions.count, 0)
        let addresses = await fixture.runtime.preparedAddresses()
        XCTAssertTrue(addresses.contains("tailcat:free-pair"), "扫码先连免费线路，开通状态不阻塞首次连接")
    }

    func testExplicitActivationFailureKeepsFreeAuthorizationForRecovery() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        ManagedUpgradeURLProtocol.configure { request in
            request.respond(body: #"{"endpoint":"http://127.0.0.1:8787","token":"free-token","tailcat_address":"tailcat:free-stable"}"#)
        }
        let authorizer = ManagedPairingAuthorizerStub()
        authorizer.error = ManagedConnectionDeviceAPIError.rejected(code: "device_limit_reached", deviceType: .mac, limit: 3)
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")], managedPairingAuthorizer: authorizer
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let url = try XCTUnwrap(URL(string: Self.managedTailcatPairingURL + "&tailcat_free_pair_address=tailcat%3Afree-pair"))
        await XCTAssertThrowsErrorAsync(try await fixture.controller.preparePairingURL(
            url, appStore: fixture.store, selection: .specified(.currentOrNew(displayName: nil)), requiresManagedAuthorization: true
        )) { error in
            XCTAssertEqual(error.localizedDescription, authorizer.error?.localizedDescription)
        }
        XCTAssertEqual(authorizer.requests.count, 1)
        let addresses = await fixture.runtime.preparedAddresses()
        XCTAssertEqual(addresses, ["tailcat:free-pair"])
    }

    func testManagedQRCodeWithoutSubscriptionExplainsWhatToDo() async throws {
        let authorizer = ManagedPairingAuthorizerStub()
        authorizer.error = ManagedConnectionDeviceStoreError.subscriptionRequired
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")],
            managedPairingAuthorizer: authorizer
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let url = try XCTUnwrap(URL(string: Self.managedTailcatPairingURL))

        await XCTAssertThrowsErrorAsync(
            try await fixture.controller.preparePairingURL(
                url,
                appStore: fixture.store,
                selection: .specified(.currentOrNew(displayName: nil))
            )
        ) { error in
            XCTAssertEqual(error as? TailcatPairingError, .managedConnectionRequired)
        }

        let startCallCount = await fixture.runtime.startCallCount()
        XCTAssertEqual(startCallCount, 0, "没有开通时不应去连配对节点")
    }

    func testManagedConnectionRequiredOffersSubscriptionBeforeRetry() {
        let failure = QRCodeScannerFailure.managedConnectionRequired("需要开通")

        XCTAssertEqual(failure.message, "需要开通")
        XCTAssertEqual(failure.recoveryActions, [.openManagedConnection, .retryScanning])
    }

    func testPairingErrorMessagesAreRecognizedAsUserFacing() {
        XCTAssertTrue(TailcatPairingError.isUserFacingMessage(
            TailcatPairingError.managedConnectionRequired.localizedDescription
        ))
        XCTAssertTrue(TailcatPairingError.isUserFacingMessage(
            TailcatPairingError.pairNodeUnreachable(managed: false).localizedDescription
        ))
        let conflict = ManagedConnectionDeviceAPIError.rejected(
            code: "node_public_key_conflict", deviceType: nil, limit: nil
        )
        XCTAssertEqual(conflict.localizedDescription, L10n.text("ui.managed_devices_node_owned_by_other_subscription"))
        XCTAssertTrue(TailcatPairingError.isUserFacingMessage(conflict.localizedDescription))
        XCTAssertFalse(TailcatPairingError.isUserFacingMessage("context deadline exceeded"))
    }

    func testUnreachablePairNodeShowsReadableErrorAndRecordsFailure() async throws {
        let fixture = try makeControllerFixture(startResults: [.failure(.startFailed)])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let url = try XCTUnwrap(URL(string: Self.freeTailcatPairingURL))

        await XCTAssertThrowsErrorAsync(
            try await fixture.controller.preparePairingURL(
                url,
                appStore: fixture.store,
                selection: .specified(.currentOrNew(displayName: nil))
            )
        ) { error in
            XCTAssertEqual(error as? TailcatPairingError, .pairNodeUnreachable(managed: false))
            XCTAssertEqual(
                error.localizedDescription,
                L10n.text("ui.tailcat_pairing_node_unreachable"),
                "不能把 Tailcat 的底层错误原文给用户看"
            )
        }

        XCTAssertEqual(fixture.controller.connectionFailures.first?.stage, .tunnelStart)
    }

    func testCancelledPairingPreparationDiscardsPairEndpointAndRestoresRoute() async throws {
        let loggingKey = AppDiagnosticsPolicy.detailedLoggingExpirationKey
        let previousExpiration = UserDefaults.standard.object(forKey: loggingKey)
        AppDiagnosticsPolicy.setDetailedLoggingEnabled(true)
        defer { UserDefaults.standard.set(previousExpiration, forKey: loggingKey) }

        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153"),
                .success("http://127.0.0.1:49154"),
            ],
            blockedStartCall: 2
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        fixture.controller.setAddress("tailcat:current")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(enabled)
        let url = try XCTUnwrap(URL(string: Self.freeTailcatPairingURL))
        let pairingTask = Task {
            try await fixture.controller.preparePairingURL(
                url,
                appStore: fixture.store,
                selection: .specified(.currentOrNew(displayName: nil))
            )
        }
        await fixture.runtime.waitForBlockedStart()

        pairingTask.cancel()
        await fixture.runtime.releaseBlockedStart()
        await XCTAssertThrowsErrorAsync(try await pairingTask.value) { error in
            XCTAssertTrue(error is CancellationError)
        }

        let activeEndpoint = await fixture.runtime.currentEndpoint()
        let pairEndpointRemains = await fixture.runtime.hasPreparedEndpoint("http://127.0.0.1:49153")
        XCTAssertEqual(activeEndpoint, "http://127.0.0.1:49154")
        XCTAssertFalse(pairEndpointRemains)
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49154")
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49154"))

        let exported = try await AppDiagnostics.exportData()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try exported.split(separator: 0x0A).map {
            try decoder.decode(AppDiagnosticEvent.self, from: Data($0))
        }
        let tunnel = try XCTUnwrap(events.last { $0.stage == .pairingTemporaryTunnel })
        XCTAssertEqual(tunnel.result, .cancelled)
        XCTAssertNotNil(tunnel.durationMilliseconds)
    }

    func testConnectedPrepareRouteDoesNotRestartProxy() async throws {
        let fixture = try makeControllerFixture(startResults: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153")
        ])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        fixture.controller.setAddress("tailcat:test-address")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        let preparedAgain = await fixture.controller.prepareRoute(appStore: fixture.store)
        let startCallCount = await fixture.runtime.startCallCount()

        XCTAssertTrue(enabled)
        XCTAssertTrue(preparedAgain)
        XCTAssertEqual(startCallCount, 1)
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49152")
    }

    func testForegroundRecoveryKeepsHealthyProxyAndEndpoint() async throws {
        let recorder = TailcatRouteRecorder()
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153")
            ],
            localEndpointProbe: { endpoint in
                await recorder.record(endpoint)
                return true
            }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        fixture.controller.setAddress("tailcat:test-address")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)
        let startCallCount = await fixture.runtime.startCallCount()

        XCTAssertTrue(enabled)
        XCTAssertTrue(recovered)
        XCTAssertEqual(startCallCount, 1)
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49152")
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49152"))
        let probedEndpoints = await recorder.endpoints
        XCTAssertEqual(probedEndpoints, ["http://127.0.0.1:49152"])
    }

    func testForegroundRecoveryRebuildsClosedLocalPortDespiteHealthyDiscoPing() async throws {
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153")
            ],
            localEndpointProbe: { _ in false }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        fixture.controller.setAddress("tailcat:test-address")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(enabled)
        // 现场故障的关键条件：引擎仍可探活，但 App 使用的本地端口已经失效。
        _ = try await fixture.runtime.discoPing()

        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)
        let starts = await fixture.runtime.startCallCount()

        XCTAssertTrue(recovered)
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:49153")
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49153"))
    }

    func testClosedLocalPortRecoveryFailureKeepsTailcatFailClosed() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152"), .failure(.startFailed)],
            localEndpointProbe: { _ in false }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        fixture.store.endpoint = "http://100.64.0.10:8787"
        fixture.controller.setAddress("tailcat:test-address")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(enabled)

        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)

        XCTAssertFalse(recovered)
        XCTAssertNil(fixture.store.tailcatExperimentEndpoint)
        XCTAssertEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:1")
        XCTAssertEqual(fixture.store.endpoint, "http://100.64.0.10:8787")
    }

    func testCancelledLocalProbeDoesNotRestartOrClearCurrentProxy() async throws {
        let gate = TailcatLocalProbeGate()
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")],
            localEndpointProbe: { _ in await gate.probe() }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        fixture.controller.setAddress("tailcat:test-address")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(enabled)
        let recovery = Task {
            await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)
        }
        await gate.waitForProbe()
        recovery.cancel()
        await gate.finish(false)

        let recovered = await recovery.value
        let starts = await fixture.runtime.startCallCount()
        XCTAssertFalse(recovered)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49152")
    }

    func testLocalProbeResultCannotOverwriteChangedAddressGeneration() async throws {
        let gate = TailcatLocalProbeGate()
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153")
            ],
            localEndpointProbe: { _ in await gate.probe() }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        fixture.controller.setAddress("tailcat:old-address")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(enabled)
        let staleRecovery = Task {
            await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)
        }
        await gate.waitForProbe()
        fixture.controller.setAddress("tailcat:new-address")
        let prepared = await fixture.controller.prepareRoute(appStore: fixture.store)
        XCTAssertTrue(prepared)
        await gate.finish(false)

        let recovered = await staleRecovery.value
        let starts = await fixture.runtime.startCallCount()
        XCTAssertFalse(recovered)
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49153")
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49153"))
    }

    func testForegroundRecoveryRestartsUnhealthyProxyOnce() async throws {
        let fixture = try makeControllerFixture(startResults: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153")
        ])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        fixture.controller.setAddress("tailcat:test-address")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(enabled)
        await fixture.runtime.setHealthy(false)

        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)
        let startCallCount = await fixture.runtime.startCallCount()

        XCTAssertTrue(recovered)
        XCTAssertEqual(startCallCount, 2)
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49153")
    }

    func testCancelledForegroundRecoveryCanRetryAfterInactivePhase() async throws {
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153"),
                .success("http://127.0.0.1:49154")
            ],
            blockedStartCall: 2
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        fixture.controller.setAddress("tailcat:test-address")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(enabled)
        await fixture.runtime.setHealthy(false)

        let interruptedRecovery = Task {
            await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)
        }
        await fixture.runtime.waitForBlockedStart()
        interruptedRecovery.cancel()
        await fixture.runtime.releaseBlockedStart()

        let interruptedResult = await interruptedRecovery.value
        XCTAssertFalse(interruptedResult)
        XCTAssertNil(fixture.store.tailcatExperimentEndpoint)

        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)
        let startCallCount = await fixture.runtime.startCallCount()

        XCTAssertTrue(recovered)
        XCTAssertEqual(startCallCount, 3)
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49154")
    }

    func testStaleForegroundRecoveryCannotPublishAfterAddressGenerationChanges() async throws {
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153"),
                .success("http://127.0.0.1:49154"),
            ],
            blockedStartCall: 2
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        fixture.controller.setAddress("tailcat:old-address")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(enabled)
        await fixture.runtime.setHealthy(false)
        let staleRecovery = Task {
            await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)
        }
        await fixture.runtime.waitForBlockedStart()

        fixture.controller.setAddress("tailcat:new-address")
        await fixture.runtime.releaseBlockedStart()
        let staleResult = await staleRecovery.value
        XCTAssertFalse(staleResult)
        XCTAssertEqual(fixture.controller.state, .starting)
        XCTAssertNil(fixture.store.tailcatExperimentEndpoint)

        let currentReady = await fixture.controller.prepareRoute(appStore: fixture.store)
        XCTAssertTrue(currentReady)
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49154")
    }

    func testForegroundRecoveryFailureKeepsTailcatFailClosed() async throws {
        let fixture = try makeControllerFixture(startResults: [
            .success("http://127.0.0.1:49152"),
            .failure(.startFailed)
        ])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        fixture.store.endpoint = "http://100.64.0.10:8787"
        fixture.store.token = "existing-agentd-token"

        fixture.controller.setAddress("tailcat:test-address")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        await fixture.runtime.setHealthy(false)
        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)

        XCTAssertTrue(enabled)
        XCTAssertFalse(recovered)
        XCTAssertNil(fixture.store.tailcatExperimentEndpoint)
        XCTAssertEqual(fixture.store.connectionEndpoint, "http://127.0.0.1:1")
        XCTAssertEqual(fixture.store.endpoint, "http://100.64.0.10:8787")
        XCTAssertEqual(fixture.store.activeConnectionRoute, .tailcat)
        guard case .failed = fixture.controller.state else {
            return XCTFail("恢复失败后应显示 Tailcat 错误状态")
        }
    }

    func testForegroundRecoveryDoesNothingWhenExperimentIsDisabled() async throws {
        let fixture = try makeControllerFixture(startResults: [
            .success("http://127.0.0.1:49152")
        ])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)
        let startCallCount = await fixture.runtime.startCallCount()

        XCTAssertTrue(recovered)
        XCTAssertEqual(startCallCount, 0)
        XCTAssertEqual(fixture.controller.state, .disabled)
        XCTAssertEqual(fixture.store.activeConnectionRoute, .configured)
    }

    func testExperimentFailureUsesOnlyTailcatAndPreservesConfiguredConnection() async throws {
        let suiteName = "TailcatExperimentRoutingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let configuredEndpoint = "http://100.64.0.10:8787"
        let tailcatEndpoint = "http://127.0.0.1:49152"
        let token = "existing-agentd-token"
        let recorder = TailcatRouteRecorder()
        let store = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: { endpoint, _, _ in
                await recorder.record(endpoint)
                throw URLError(.cannotConnectToHost)
            }
        )
        store.endpoint = configuredEndpoint
        store.token = token

        store.setTailcatExperimentModeEnabled(true)
        store.setTailcatExperimentEndpoint(tailcatEndpoint)
        let connected = await store.preflightConnection(force: true)
        let probedEndpoints = await recorder.endpoints

        XCTAssertFalse(connected)
        XCTAssertEqual(probedEndpoints, [tailcatEndpoint])
        XCTAssertEqual(store.endpoint, configuredEndpoint)
        XCTAssertEqual(store.token, token)
        XCTAssertEqual(store.connectionEndpoint, tailcatEndpoint)
        XCTAssertEqual(store.activeConnectionRoute, .tailcat)

        store.setTailcatExperimentModeEnabled(false)
        XCTAssertEqual(store.connectionEndpoint, configuredEndpoint)
        XCTAssertEqual(store.activeConnectionRoute, .configured)
    }

    func testEnabledExperimentWithoutProxyDoesNotProbeConfiguredEndpoint() async throws {
        let suiteName = "TailcatExperimentRoutingTests.FailClosed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let recorder = TailcatRouteRecorder()
        let store = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: { endpoint, _, _ in
                await recorder.record(endpoint)
            }
        )
        store.endpoint = "http://100.64.0.10:8787"
        store.token = "existing-agentd-token"

        store.setTailcatExperimentModeEnabled(true)
        let connected = await store.preflightConnection(force: true)
        let probedEndpoints = await recorder.endpoints

        XCTAssertFalse(connected)
        XCTAssertEqual(probedEndpoints, [])
        XCTAssertEqual(store.connectionEndpoint, "http://127.0.0.1:1")
        XCTAssertEqual(store.activeConnectionRoute, .tailcat)
        XCTAssertEqual(store.endpoint, "http://100.64.0.10:8787")
        XCTAssertEqual(store.token, "existing-agentd-token")
    }

    func testDirectConnectionCommitDoesNotReusePreviousTailcatRoute() async throws {
        let suiteName = "TailcatExperimentRoutingTests.DirectCommit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = TestKeychainOperations()
        let tokenStore = TokenStore(keychain: keychain)
        let profile = ConnectionProfile(
            id: "mac-a",
            displayName: "Mac A",
            endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: nil,
            connectionRoute: .tailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        try tokenStore.save("token-a", profileID: profile.id)
        try tokenStore.saveTailcatAddress("tailcat:mac-a", profileID: profile.id)
        let store = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )
        let runtime = TailcatExperimentRuntimeStub(startResults: [.success("http://127.0.0.1:49152")])
        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "private-key" },
                publicKey: { _ in "nodekey:public-key" }
            )
        )
        let initialRouteReady = await controller.prepareRoute(appStore: store)
        XCTAssertTrue(initialRouteReady)

        let prepared = try await store.prepareConnectionSettings(
            endpoint: "http://100.64.0.20:8787",
            token: "token-b"
        )
        _ = try await store.commitConnectionSettings(prepared)
        await controller.commitPreparedRouteIfNeeded(prepared, appStore: store)

        XCTAssertEqual(store.connectionEndpoint, "http://100.64.0.20:8787")
        XCTAssertEqual(store.activeConnectionRoute, .configured)
        XCTAssertEqual(store.activeConnectionProfile?.connectionRoute, .configured)
        XCTAssertFalse(controller.isEnabled)
    }

    func testSwitchingTailcatProfilesLoadsEachProfilesOwnAddress() async throws {
        let suiteName = "TailcatExperimentRoutingTests.ProfileSwitch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = [
            ConnectionProfile(
                id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
            ConnectionProfile(
                id: "mac-b", displayName: "Mac B", endpoint: "http://100.64.0.20:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
        defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token-a", profileID: "mac-a")
        try tokenStore.save("token-b", profileID: "mac-b")
        try tokenStore.saveTailcatAddress("tailcat:mac-a", profileID: "mac-a")
        try tokenStore.saveTailcatAddress("tailcat:mac-b", profileID: "mac-b")
        try tokenStore.saveTailcatExperimentAddress("tailcat:ambiguous-legacy")
        let store = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )
        let runtime = TailcatExperimentRuntimeStub(startResults: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153"),
            .success("http://127.0.0.1:49154"),
        ])
        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "private-key" },
                publicKey: { _ in "nodekey:public-key" }
            )
        )
        let initialRouteReady = await controller.prepareRoute(appStore: store)
        XCTAssertTrue(initialRouteReady)

        let preparedB = try await controller.prepareConnectionProfileSwitch(id: "mac-b", appStore: store)
        try await controller.stagePreparedRouteIfNeeded(preparedB, appStore: store)
        _ = try await store.commitConnectionSettings(preparedB)
        await controller.commitPreparedRouteIfNeeded(preparedB, appStore: store)
        XCTAssertEqual(controller.address, "tailcat:mac-b")
        XCTAssertEqual(store.connectionEndpoint, "http://127.0.0.1:49153")
        XCTAssertEqual(
            try tokenStore.loadTailcatExperimentAddress(),
            "tailcat:ambiguous-legacy"
        )

        let preparedA = try await controller.prepareConnectionProfileSwitch(id: "mac-a", appStore: store)
        try await controller.stagePreparedRouteIfNeeded(preparedA, appStore: store)
        _ = try await store.commitConnectionSettings(preparedA)
        await controller.commitPreparedRouteIfNeeded(preparedA, appStore: store)
        XCTAssertEqual(controller.address, "tailcat:mac-a")
        XCTAssertEqual(store.connectionEndpoint, "http://127.0.0.1:49154")
        XCTAssertEqual(try tokenStore.loadTailcatAddress(profileID: "mac-b"), "tailcat:mac-b")
    }

    func testFailedTailcatProfileValidationKeepsCurrentProxyActive() async throws {
        let suiteName = "TailcatExperimentRoutingTests.ProfileSwitchFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = [
            ConnectionProfile(
                id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
            ConnectionProfile(
                id: "mac-b", displayName: "Mac B", endpoint: "http://100.64.0.20:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
        defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token-a", profileID: "mac-a")
        try tokenStore.save("token-b", profileID: "mac-b")
        try tokenStore.saveTailcatAddress("tailcat:mac-a", profileID: "mac-a")
        try tokenStore.saveTailcatAddress("tailcat:mac-b", profileID: "mac-b")
        let store = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { endpoint, _, _ in
                if endpoint == "http://127.0.0.1:49153" {
                    throw URLError(.cannotConnectToHost)
                }
            }
        )
        let runtime = TailcatExperimentRuntimeStub(startResults: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153"),
            .success("http://127.0.0.1:49154"),
        ])
        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "private-key" },
                publicKey: { _ in "nodekey:public-key" }
            )
        )
        let initialRouteReady = await controller.prepareRoute(appStore: store)
        XCTAssertTrue(initialRouteReady)

        await XCTAssertThrowsErrorAsync(
            try await controller.prepareConnectionProfileSwitch(id: "mac-b", appStore: store)
        )

        let activeEndpoint = await runtime.currentEndpoint()
        let candidateRemains = await runtime.hasPreparedEndpoint("http://127.0.0.1:49153")
        let maximumEngineCount = await runtime.maximumConcurrentEngineCount()
        XCTAssertEqual(activeEndpoint, "http://127.0.0.1:49154")
        XCTAssertFalse(candidateRemains)
        XCTAssertEqual(maximumEngineCount, 1)
        XCTAssertEqual(store.activeConnectionProfileID, "mac-a")
        XCTAssertEqual(store.connectionEndpoint, "http://127.0.0.1:49154")
    }

    func testProfileRollbackDoesNotPublishEndpointAfterGenerationChangesDuringRestore() async throws {
        let suiteName = "TailcatExperimentRoutingTests.StaleProfileRollback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = [
            ConnectionProfile(
                id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
            ConnectionProfile(
                id: "mac-b", displayName: "Mac B", endpoint: "http://100.64.0.20:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
        defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token-a", profileID: "mac-a")
        try tokenStore.save("token-b", profileID: "mac-b")
        try tokenStore.saveTailcatAddress("tailcat:mac-a", profileID: "mac-a")
        try tokenStore.saveTailcatAddress("tailcat:mac-b", profileID: "mac-b")
        let store = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { endpoint, _, _ in
                if endpoint == "http://127.0.0.1:49153" {
                    throw URLError(.cannotConnectToHost)
                }
            }
        )
        let runtime = TailcatExperimentRuntimeStub(startResults: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153"),
            .success("http://127.0.0.1:49154"),
        ])
        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "private-key" },
                publicKey: { _ in "nodekey:public-key" }
            )
        )
        let initialReady = await controller.prepareRoute(appStore: store)
        XCTAssertTrue(initialReady)
        await runtime.blockNextCurrentEndpoint()
        let staleSwitch = Task {
            try await controller.prepareConnectionProfileSwitch(id: "mac-b", appStore: store)
        }
        await runtime.waitForBlockedCurrentEndpoint()

        controller.setAddress("tailcat:newer-operation")
        await runtime.releaseBlockedCurrentEndpoint()
        await XCTAssertThrowsErrorAsync(try await staleSwitch.value)

        XCTAssertEqual(controller.address, "tailcat:newer-operation")
        XCTAssertEqual(controller.state, .starting)
        XCTAssertNil(store.tailcatExperimentEndpoint)
        XCTAssertEqual(store.connectionEndpoint, "http://127.0.0.1:1")
        let runtimeEndpoint = await runtime.currentEndpoint()
        XCTAssertEqual(runtimeEndpoint, "http://127.0.0.1:49154")
    }

    func testStaleStageCannotWriteAddressAfterNewPendingRouteTakesOver() async throws {
        let suiteName = "TailcatExperimentRoutingTests.StaleStage.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = [
            ConnectionProfile(
                id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
            ConnectionProfile(
                id: "mac-b", displayName: "Mac B", endpoint: "http://100.64.0.20:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
        defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token-a", profileID: "mac-a")
        try tokenStore.save("token-b", profileID: "mac-b")
        try tokenStore.saveTailcatAddress("tailcat:mac-a", profileID: "mac-a")
        try tokenStore.saveTailcatAddress("tailcat:mac-b", profileID: "mac-b")
        let store = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )
        let runtime = TailcatExperimentRuntimeStub(startResults: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153"),
            .success("http://127.0.0.1:49154"),
            .success("http://127.0.0.1:49155"),
        ])
        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "private-key" },
                publicKey: { _ in "nodekey:public-key" }
            )
        )
        let initialReady = await controller.prepareRoute(appStore: store)
        XCTAssertTrue(initialReady)
        let stalePrepared = try await controller.prepareConnectionProfileSwitch(id: "mac-b", appStore: store)
        await runtime.blockNextHasPrepared()
        let staleStage = Task {
            try await controller.stagePreparedRouteIfNeeded(stalePrepared, appStore: store)
        }
        await runtime.waitForBlockedHasPrepared()

        let currentPrepared = try await controller.prepareConnectionProfileSwitch(id: "mac-a", appStore: store)
        try tokenStore.saveTailcatAddress("tailcat:newer-mac-b", profileID: "mac-b")
        await runtime.releaseBlockedHasPrepared()
        await XCTAssertThrowsErrorAsync(try await staleStage.value) { error in
            XCTAssertTrue(error is CancellationError)
        }

        XCTAssertEqual(try tokenStore.loadTailcatAddress(profileID: "mac-b"), "tailcat:newer-mac-b")
        let currentCandidateRemains = await runtime.hasPrepared(endpoint: currentPrepared.activeEndpoint)
        XCTAssertTrue(currentCandidateRemains)
    }

    func testTailcatAddressWriteFailurePreventsProfileCommit() async throws {
        let suiteName = "TailcatExperimentRoutingTests.AddressWriteFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = [
            ConnectionProfile(
                id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
            ConnectionProfile(
                id: "mac-b", displayName: "Mac B", endpoint: "http://100.64.0.20:8787",
                lastSuccessfulAt: nil, connectionRoute: .tailcat
            ),
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
        defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
        let keychain = TestKeychainOperations()
        let tokenStore = TokenStore(keychain: keychain)
        try tokenStore.save("token-a", profileID: "mac-a")
        try tokenStore.save("token-b", profileID: "mac-b")
        try tokenStore.saveTailcatAddress("tailcat:mac-a", profileID: "mac-a")
        try tokenStore.saveTailcatAddress("tailcat:mac-b", profileID: "mac-b")
        let store = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )
        let runtime = TailcatExperimentRuntimeStub(startResults: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153"),
            .success("http://127.0.0.1:49154"),
        ])
        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "private-key" },
                publicKey: { _ in "nodekey:public-key" }
            )
        )
        let initialRouteReady = await controller.prepareRoute(appStore: store)
        XCTAssertTrue(initialRouteReady)
        let prepared = try await controller.prepareConnectionProfileSwitch(id: "mac-b", appStore: store)
        keychain.forcedUpdateStatus = errSecInteractionNotAllowed

        await XCTAssertThrowsErrorAsync(
            try await controller.stagePreparedRouteIfNeeded(prepared, appStore: store)
        )

        XCTAssertEqual(store.activeConnectionProfileID, "mac-a")
        let activeEndpoint = await runtime.currentEndpoint()
        XCTAssertEqual(activeEndpoint, "http://127.0.0.1:49154")
        XCTAssertEqual(store.connectionEndpoint, "http://127.0.0.1:49154")
    }

    func testLegacyGlobalAddressMigratesToActiveProfile() throws {
        let suiteName = "TailcatExperimentRoutingTests.LegacyMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profile = ConnectionProfile(
            id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: nil
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        defaults.set(true, forKey: TailcatExperimentController.enabledKey)
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token-a", profileID: profile.id)
        try tokenStore.saveTailcatExperimentAddress("tailcat:legacy")
        let store = AppStore(defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false)

        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: TailcatExperimentRuntimeStub(startResults: []),
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "private-key" },
                publicKey: { _ in "nodekey:public-key" }
            )
        )

        XCTAssertTrue(controller.isEnabled)
        XCTAssertEqual(controller.address, "tailcat:legacy")
        XCTAssertEqual(store.activeConnectionProfile?.connectionRoute, .tailcat)
        XCTAssertEqual(try tokenStore.loadTailcatAddress(profileID: profile.id), "tailcat:legacy")
        XCTAssertEqual(try tokenStore.loadTailcatExperimentAddress(), "")
    }

    func testLegacyEnabledFlagPreservesManagedRouteWithMultipleProfiles() throws {
        for available in [true, false] {
            let suiteName = "TailcatExperimentRoutingTests.ManagedLegacyFlag.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let profiles = [
                ConnectionProfile(
                    id: "managed-mac", displayName: "Managed Mac", endpoint: "http://100.64.0.10:8787",
                    lastSuccessfulAt: nil, connectionRoute: .managedTailcat
                ),
                ConnectionProfile(
                    id: "other-mac", displayName: "Other Mac", endpoint: "http://100.64.0.20:8787",
                    lastSuccessfulAt: nil
                ),
            ]
            defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
            defaults.set("managed-mac", forKey: "agentd.activeConnectionProfileID.v1")
            defaults.set(true, forKey: TailcatExperimentController.enabledKey)
            let tokenStore = TokenStore(keychain: TestKeychainOperations())
            try tokenStore.save("managed-token", profileID: "managed-mac")
            try tokenStore.save("other-token", profileID: "other-mac")
            try tokenStore.saveTailcatAddress("tailcat:managed-mac", profileID: "managed-mac")
            let store = AppStore(defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false)

            let controller = TailcatExperimentController(
                appStore: store,
                defaults: defaults,
                tokenStore: tokenStore,
                runtime: TailcatExperimentRuntimeStub(startResults: []),
                bridge: .init(
                    isAvailable: available,
                    generatePrivateKey: { "private-key" },
                    publicKey: { _ in "nodekey:public-key" }
                )
            )

            XCTAssertTrue(controller.isEnabled, "托管线路在桥接不可用时也不能退回普通 HTTP")
            XCTAssertEqual(controller.address, "tailcat:managed-mac")
            XCTAssertEqual(store.activeConnectionProfile?.connectionRoute, .managedTailcat)
            let restoredStore = AppStore(defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false)
            XCTAssertEqual(restoredStore.activeConnectionProfile?.connectionRoute, .managedTailcat)
        }
    }

    func testLegacyGlobalAddressRemainsWhenMultipleProfilesAreAmbiguous() throws {
        let suiteName = "TailcatExperimentRoutingTests.AmbiguousLegacyMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = [
            ConnectionProfile(
                id: "mac-a", displayName: "Mac A", endpoint: "http://100.64.0.10:8787",
                lastSuccessfulAt: nil
            ),
            ConnectionProfile(
                id: "mac-b", displayName: "Mac B", endpoint: "http://100.64.0.20:8787",
                lastSuccessfulAt: nil
            ),
        ]
        defaults.set(try JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
        defaults.set("mac-a", forKey: "agentd.activeConnectionProfileID.v1")
        defaults.set(true, forKey: TailcatExperimentController.enabledKey)
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token-a", profileID: "mac-a")
        try tokenStore.save("token-b", profileID: "mac-b")
        try tokenStore.saveTailcatExperimentAddress("tailcat:legacy")
        let store = AppStore(defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false)

        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: TailcatExperimentRuntimeStub(startResults: []),
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "private-key" },
                publicKey: { _ in "nodekey:public-key" }
            )
        )

        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(try tokenStore.loadTailcatAddress(profileID: "mac-a"), "")
        XCTAssertEqual(try tokenStore.loadTailcatAddress(profileID: "mac-b"), "")
        XCTAssertEqual(try tokenStore.loadTailcatExperimentAddress(), "tailcat:legacy")
    }

    func testDeleteProfileRouteOnlyDeletesTargetProfilesAddress() throws {
        let suiteName = "TailcatExperimentRoutingTests.DeleteProfileRoute.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.saveTailcatAddress("tailcat:mac-a", profileID: "mac-a")
        try tokenStore.saveTailcatAddress("tailcat:mac-b", profileID: "mac-b")
        let store = AppStore(defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false)
        let controller = TailcatExperimentController(
            appStore: store,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: TailcatExperimentRuntimeStub(startResults: []),
            bridge: .init(
                isAvailable: true,
                generatePrivateKey: { "private-key" },
                publicKey: { _ in "nodekey:public-key" }
            )
        )

        try controller.deleteProfileRoute(profileID: "mac-a")

        XCTAssertEqual(try tokenStore.loadTailcatAddress(profileID: "mac-a"), "")
        XCTAssertEqual(try tokenStore.loadTailcatAddress(profileID: "mac-b"), "tailcat:mac-b")
    }

    func testTunnelStartFailureIsRecordedAndSurvivesRestart() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.failure(.startFailed)],
            managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let prepared = await fixture.controller.prepareRoute(appStore: fixture.store)

        XCTAssertFalse(prepared)
        XCTAssertEqual(fixture.controller.connectionFailures.map(\.stage), [.tunnelStart])
        XCTAssertEqual(fixture.controller.connectionFailures.first?.network, .cellular)
        XCTAssertEqual(
            TailcatConnectionFailureLog.load(defaults: fixture.defaults),
            fixture.controller.connectionFailures
        )
    }

    func testForegroundProbeFailureIsRecordedEvenWhenRebuildSucceeds() async throws {
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"),
                .success("http://127.0.0.1:49153")
            ],
            managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let prepared = await fixture.controller.prepareRoute(appStore: fixture.store)
        await fixture.runtime.setHealthy(false)
        let recovered = await fixture.controller.recoverRouteFromForeground(
            appStore: fixture.store,
            refreshPathDiagnosticAfterPreparation: false
        )

        XCTAssertTrue(prepared)
        XCTAssertTrue(recovered)
        // 建好线路后的异步路径探测可能赶上不健康状态，再多记一条 route_probe，这也是真实失败。
        XCTAssertTrue(fixture.controller.connectionFailures.map(\.stage).contains(.foregroundProbe))
    }

    func testBackgroundDuringStartupDiscardsLateTunnelWithoutReportingFailure() async throws {
        let endpoint = "http://127.0.0.1:49152"
        let fixture = try makeControllerFixture(
            startResults: [.success(endpoint)], blockedStartCall: 1, managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let prepare = Task { await fixture.controller.prepareRoute(appStore: fixture.store, forStartup: true) }
        await fixture.runtime.waitForBlockedStart()
        fixture.store.suspendCredentialsForBackground()
        await fixture.runtime.releaseBlockedStart()
        let ready = await prepare.value
        XCTAssertFalse(ready)
        XCTAssertNil(fixture.store.tailcatExperimentEndpoint)
        XCTAssertTrue(fixture.controller.connectionFailures.isEmpty)
        XCTAssertEqual(fixture.controller.state, .starting)
    }

    func testStartupRetriesTransientTunnelAndGatewayWithoutChangingRoute() async throws {
        var probes = 0
        let endpoint = "http://127.0.0.1:49152"
        let fixture = try makeControllerFixture(
            startResults: [.failure(.timedOut), .success(endpoint)], managedProfile: true,
            routeProbe: { candidate, _, _ in
                XCTAssertEqual(candidate, endpoint)
                probes += 1
                if probes == 1 { throw URLError(.timedOut) }
            }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let ready = await fixture.controller.prepareRoute(appStore: fixture.store, forStartup: true)
        let connected = await fixture.store.preflightConnection()

        XCTAssertTrue(ready)
        XCTAssertTrue(connected)
        XCTAssertEqual(probes, 2)
        XCTAssertEqual(fixture.store.connectionEndpoint, endpoint)
        XCTAssertTrue(fixture.store.connectionStatus.isConnected)
        XCTAssertNil(fixture.store.lastError)
    }

    func testAutomaticPreflightWaitsForSavedTailcatWithoutProbingAnotherEndpoint() async throws {
        var endpoints: [String] = []
        let fixture = try makeControllerFixture(
            startResults: [], managedProfile: true, routeProbe: { candidate, _, _ in endpoints.append(candidate) }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let initial = fixture.store.connectionStatus
        let connected = await fixture.store.preflightConnection()
        XCTAssertFalse(connected)
        XCTAssertTrue(endpoints.isEmpty)
        XCTAssertEqual(fixture.store.connectionStatus, initial)
        XCTAssertNil(fixture.store.lastError)
    }

    func testNetworkReturnStartsMissingTailcatRouteBeforeLoadingOfflineStartup() async throws {
        let endpoint = "http://127.0.0.1:49152"
        let fixture = try makeControllerFixture(startResults: [.success(endpoint)], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let project = makeProject(id: "tailcat-offline-startup")
        let path = TestNetworkPathStatusSource(initialStatus: .unsatisfied)
        let client = MockSessionStoreClient(
            projects: [project], sessions: [],
            projectsHandler: {
                XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, endpoint)
                return [project]
            },
            messagesResult: []
        )
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller, clientFactory: { client }, networkPathStatusSource: path
        )
        XCTAssertNil(fixture.store.tailcatExperimentEndpoint)
        XCTAssertNil(sessions.loadedWorkspaceCatalogScope)

        path.emit(.satisfied)
        path.emit(.satisfied)
        try await waitForNetworkReachability(.satisfied, store: sessions)
        let recovery = try XCTUnwrap(sessions.networkRecoveryTask)
        await recovery.value

        let starts = await fixture.runtime.startCallCount()
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, endpoint)
        XCTAssertTrue(fixture.store.connectionStatus.isConnected)
        XCTAssertEqual(sessions.loadedWorkspaceCatalogScope, fixture.store.activeHostScope)
        XCTAssertNotNil(sessions.projectsByID[project.id])
    }

    func testNetworkReturnDuringFailedForegroundProbeReopensTailcatSession() async throws {
        let firstEndpoint = "http://127.0.0.1:49152"
        let restoredEndpoint = "http://127.0.0.1:49153"
        let fixture = try makeControllerFixture(
            startResults: [.success(firstEndpoint), .failure(.startFailed), .success(restoredEndpoint)],
            localEndpointProbe: { _ in false }, managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let initialReady = await fixture.controller.prepareRoute(appStore: fixture.store)
        XCTAssertTrue(initialReady)
        let project = makeProject(id: "tailcat-foreground")
        let running = makeSession(id: "tailcat-running", projectID: project.id, title: "Running", status: "running", source: "codex")
        let client = MockSessionStoreClient(projects: [project], sessions: [running], messagesResult: [])
        let path = TestNetworkPathStatusSource(initialStatus: .satisfied)
        var sockets: [MockWebSocketClient] = []
        let sessions = SessionStore(
            appStore: fixture.store, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller, clientFactory: { client },
            webSocketFactory: {
                XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, sockets.isEmpty ? firstEndpoint : restoredEndpoint)
                let socket = MockWebSocketClient()
                sockets.append(socket)
                return socket
            },
            networkPathStatusSource: path
        )
        sessions.selectedProjectID = project.id
        await sessions.refreshAll()
        sessions.takeOverSession(running)
        await sessions.selectSession(running)
        try XCTUnwrap(sockets.first).emitStatus(.connected)
        try await waitForWebSocketStatus(.connected, store: sessions)

        sessions.suspendForBackground()
        path.emit(.unsatisfied)
        try await waitForNetworkReachability(.unsatisfied, store: sessions)
        let failedPathGeneration = sessions.networkPathGeneration
        let foregroundReady = await fixture.controller.recoverRouteFromForeground(appStore: fixture.store)
        XCTAssertFalse(foregroundReady)
        XCTAssertNil(fixture.store.tailcatExperimentEndpoint)

        // NWPath 已在线，但前台恢复尚未退出后台状态，这一帧不会直接启动重连。
        path.emit(.satisfied)
        try await waitForNetworkReachability(.satisfied, store: sessions)
        XCTAssertNil(sessions.networkRecoveryTask)
        await sessions.resumeFromForeground(failedTailcatPathGeneration: failedPathGeneration)
        let recovery = try XCTUnwrap(sessions.networkRecoveryTask)
        await recovery.value

        let starts = await fixture.runtime.startCallCount()
        XCTAssertEqual(starts, 3)
        XCTAssertEqual(sockets.count, 2)
        XCTAssertEqual(sockets.last?.connectedSessionIDs, [running.id])
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, restoredEndpoint)
    }

    func testRuntimeAvailabilityWaitsForTailcatRouteAfterFailedForegroundRecovery() async throws {
        let originalEndpoint = "http://127.0.0.1:49152"
        let restoredEndpoint = "http://127.0.0.1:49153"
        let fixture = try makeControllerFixture(
            startResults: [.success(originalEndpoint), .failure(.startFailed), .success(restoredEndpoint)],
            localEndpointProbe: { _ in false }, managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let appStore = fixture.store
        let ready = await fixture.controller.prepareRoute(appStore: appStore)
        XCTAssertTrue(ready)
        let project = makeProject(id: "runtime-foreground")
        let client = MockSessionStoreClient(projects: [project], sessions: [], runtimeChannelAvailability: ["deepseek": true])
        var configurationReads = 0
        client.runtimeConfigurationRefreshHandler = { configurationReads += 1 }
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller, clientFactory: { client },
            networkPathStatusSource: TestNetworkPathStatusSource(initialStatus: .satisfied)
        )
        store.sidebarProjects = [project]
        store.suspendForBackground()
        appStore.suspendCredentialsForBackground()
        try await appStore.restoreCredentialsForForeground()
        let failedPathGeneration = store.networkPathGeneration
        let recoveredDuringResume = await fixture.controller.recoverRouteFromForeground(appStore: appStore)
        XCTAssertFalse(recoveredDuringResume)
        await store.resumeFromForeground(failedTailcatPathGeneration: failedPathGeneration)
        XCTAssertFalse(store.isAppInBackground)
        XCTAssertFalse(appStore.isCredentialMemorySuspended)
        XCTAssertNil(appStore.tailcatExperimentEndpoint)

        let waiting = NewSessionSheet.RuntimeCheckRequest(sessionStore: store, retryCount: 0)
        XCTAssertFalse(waiting.canCheck)
        let blocked = await store.checkRuntimeAvailability(expectedHostScope: waiting.hostScope, now: Date())
        guard case .cancelledOrStale = blocked else { return XCTFail("Expected the check to wait for the route") }
        await store.refreshWorkspaceRuntimeAvailability(expectedHostScope: waiting.hostScope, now: Date())
        await store.refreshAppServerModelOptions(expectedHostScope: waiting.hostScope, refreshRuntimeCapabilities: false)
        let blockedRetry = await store.retryRuntimeAvailability("deepseek")
        XCTAssertFalse(blockedRetry)
        XCTAssertEqual(configurationReads, 0)
        XCTAssertEqual(client.modelOptionsCallCount, 0)

        var publishedGenerations: [Int] = []
        let publication = appStore.$connectionGeneration.sink { publishedGenerations.append($0) }
        defer { publication.cancel() }
        let recovered = await fixture.controller.recoverRouteFromForeground(appStore: appStore)
        XCTAssertTrue(recovered)
        XCTAssertEqual(appStore.tailcatExperimentEndpoint, restoredEndpoint)
        XCTAssertEqual(publishedGenerations.last, appStore.connectionGeneration)
        XCTAssertGreaterThan(publishedGenerations.count, 1)

        let eligible = NewSessionSheet.RuntimeCheckRequest(sessionStore: store, retryCount: 0)
        XCTAssertEqual(eligible.hostScope, waiting.hostScope)
        XCTAssertNotEqual(eligible, waiting, "Installing the route must restart the sheet task without manual retry")
        XCTAssertTrue(eligible.canCheck)
        let checked = await store.checkRuntimeAvailability(expectedHostScope: eligible.hostScope, now: Date())
        guard case .checked(let observation) = checked else { return XCTFail("Expected a check against the restored route") }
        XCTAssertEqual(configurationReads, 1)
        XCTAssertEqual(store.runtimeAvailability(since: observation)["deepseek"], true)
        await store.refreshAppServerModelOptions(expectedHostScope: eligible.hostScope, refreshRuntimeCapabilities: false)
        XCTAssertEqual(client.modelOptionsCallCount, 1)
    }

    func testCredentialTerminationWinsOverLateSuccessfulStartupProbe() async throws {
        let gate = TailcatLocalProbeGate()
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")], managedProfile: true,
            routeProbe: { _, _, _ in _ = await gate.probe() }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        _ = await fixture.controller.prepareRoute(appStore: fixture.store)
        let probe = Task { await fixture.store.preflightConnection() }
        await gate.waitForProbe()
        fixture.store.markCredentialsInvalid()
        await gate.finish(true)
        let connected = await probe.value
        XCTAssertFalse(connected)
        XCTAssertTrue(fixture.store.requiresRePairing)
        XCTAssertEqual(fixture.store.connectionStatus, .failed(ConnectionTerminationStatus.credentialsInvalid.message))
    }

    func testStartupKeepsTerminalTunnelFailureAndDoesNotRetry() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.failure(.startFailed), .success("http://127.0.0.1:49152")], managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let ready = await fixture.controller.prepareRoute(appStore: fixture.store, forStartup: true)
        let starts = await fixture.runtime.startCallCount()
        XCTAssertFalse(ready)
        XCTAssertEqual(starts, 1)
        guard case .failed = fixture.store.connectionStatus else { return XCTFail("启动错误须保留") }
    }

    func testLiveConnectionWinsOverLateTransientTailcatPreflightFailure() async throws {
        let gate = TailcatLocalProbeGate()
        var attempts = 0
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")], managedProfile: true,
            routeProbe: { _, _, _ in
                attempts += 1
                _ = await gate.probe()
                throw URLError(.timedOut)
            }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        _ = await fixture.controller.prepareRoute(appStore: fixture.store)
        let probe = Task { await fixture.store.preflightConnection() }
        await gate.waitForProbe()
        fixture.store.markLiveConnectionEstablished()
        await gate.finish(false)
        let connected = await probe.value
        XCTAssertTrue(connected)
        XCTAssertTrue(fixture.store.connectionStatus.isConnected)
        XCTAssertNil(fixture.store.lastError)
        XCTAssertEqual(attempts, 1)
    }

    func testPreflightFailureOnTailcatRouteIsRecorded() async throws {
        let fixture = try makeControllerFixture(
            startResults: [.success("http://127.0.0.1:49152")],
            managedProfile: true,
            routeProbe: { _, _, _ in throw URLError(.timedOut) }
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        let prepared = await fixture.controller.prepareRoute(appStore: fixture.store)
        let connected = await fixture.store.preflightConnection(force: true)

        XCTAssertTrue(prepared)
        XCTAssertFalse(connected)
        let failure = try XCTUnwrap(fixture.controller.connectionFailures.first { $0.stage == .preflight })
        XCTAssertEqual(failure.reason, .timeout)
    }

    func testConnectionFailureLogKeepsNewestAndSkipsCancellation() async throws {
        let fixture = try makeControllerFixture(startResults: [], managedProfile: true)
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }

        fixture.controller.recordConnectionFailure(stage: .routeProbe, error: CancellationError())
        fixture.controller.recordConnectionFailure(stage: .routeProbe, error: URLError(.cancelled))
        XCTAssertTrue(fixture.controller.connectionFailures.isEmpty)

        for _ in 0..<(TailcatConnectionFailureLog.capacity + 5) {
            fixture.controller.recordConnectionFailure(stage: .routeProbe, error: URLError(.timedOut))
        }
        fixture.controller.recordConnectionFailure(stage: .preflight, error: URLError(.notConnectedToInternet))

        XCTAssertEqual(fixture.controller.connectionFailures.count, TailcatConnectionFailureLog.capacity)
        XCTAssertEqual(fixture.controller.connectionFailures.first?.stage, .preflight)
        XCTAssertEqual(fixture.controller.connectionFailures.first?.reason, .network)
    }

    func testConnectionFailureTextNeverContainsErrorDetails() {
        struct BridgedError: LocalizedError {
            let errorDescription: String?
        }
        let error = BridgedError(errorDescription: "dial tcp 203.0.113.9:8443: i/o timeout nodekey:abc")
        let failure = TailcatConnectionFailure(
            id: UUID(),
            occurredAt: Date(timeIntervalSince1970: 1_793_000_000),
            stage: .tunnelStart,
            reason: TailcatConnectionFailure.Reason(error: error),
            network: .wifi
        )

        XCTAssertEqual(failure.reason, .timeout)
        XCTAssertTrue(failure.redactedLine.contains("stage=tunnel_start reason=timeout network=wifi"))
        XCTAssertFalse(failure.redactedLine.contains("203.0.113.9"))
        XCTAssertFalse(failure.redactedLine.contains("nodekey"))
        let noRoute = BridgedError(errorDescription: "connect: no route to host")
        XCTAssertEqual(TailcatConnectionFailure.Reason(error: noRoute), .network)
        XCTAssertEqual(TailcatConnectionFailure.Reason(error: BridgedError(errorDescription: "boom")), .unknown)
    }

    /// 连续 prepare（如从临时配对节点直接切到稳定节点）不得在中间白白重连旧稳定代理；
    /// 若后续丢弃仍须能回滚到最初的旧稳定代理（#1190）。
    func testRuntimeChainedPrepareTransitionsDirectlyWithoutRestoringOldRoute() async throws {
        let recorder = TailcatProxyFactoryRecorder(results: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153"),
            .success("http://127.0.0.1:49154"),
            .success("http://127.0.0.1:49155"),
        ])
        let runtime = TailcatExperimentRuntime(proxyFactory: recorder.make)

        _ = try await runtime.start(address: "tailcat:old-stable", privateKey: "private-key")
        _ = try await runtime.prepare(address: "tailcat:pair-node", privateKey: "private-key")
        let stableEndpoint = try await runtime.prepare(address: "tailcat:new-stable", privateKey: "private-key")

        let beforeDiscard = recorder.snapshot()
        XCTAssertEqual(beforeDiscard.maximumActiveCount, 1)
        XCTAssertEqual(
            beforeDiscard.addresses,
            ["tailcat:old-stable", "tailcat:pair-node", "tailcat:new-stable"],
            "从临时配对节点切到稳定节点时不得中途恢复旧稳定代理"
        )

        let restored = try await runtime.discardPrepared(endpoint: stableEndpoint)
        let afterDiscard = recorder.snapshot()
        XCTAssertEqual(restored, "http://127.0.0.1:49155")
        XCTAssertEqual(afterDiscard.maximumActiveCount, 1)
        XCTAssertEqual(
            afterDiscard.addresses,
            ["tailcat:old-stable", "tailcat:pair-node", "tailcat:new-stable", "tailcat:old-stable"],
            "整体配对失败丢弃新稳定节点时仍须恢复到最初的旧稳定代理"
        )
    }

    func testDiscardingFirstPairingStableRouteLeavesRuntimeDisconnected() async throws {
        let recorder = TailcatProxyFactoryRecorder(results: [
            .success("http://127.0.0.1:49152"),
            .success("http://127.0.0.1:49153"),
        ])
        let runtime = TailcatExperimentRuntime(proxyFactory: recorder.make)
        _ = try await runtime.prepare(address: "tailcat:pair", privateKey: "private-key")
        let stable = try await runtime.prepare(address: "tailcat:stable", privateKey: "private-key")

        let restored = try await runtime.discardPrepared(endpoint: stable)
        let current = await runtime.currentEndpoint()
        XCTAssertNil(restored)
        XCTAssertNil(current)
        XCTAssertEqual(recorder.snapshot().addresses, ["tailcat:pair", "tailcat:stable"])
    }

    func testFailedFirstPairingStableStartLeavesRuntimeDisconnected() async throws {
        let recorder = TailcatProxyFactoryRecorder(results: [
            .success("http://127.0.0.1:49152"),
            .failure(.startFailed),
        ])
        let runtime = TailcatExperimentRuntime(proxyFactory: recorder.make)
        _ = try await runtime.prepare(address: "tailcat:pair", privateKey: "private-key")

        await XCTAssertThrowsErrorAsync(
            try await runtime.prepare(address: "tailcat:stable", privateKey: "private-key")
        ) { error in
            XCTAssertEqual(error as? TailcatRuntimeStubError, .startFailed)
        }
        let current = await runtime.currentEndpoint()
        XCTAssertNil(current)
        XCTAssertEqual(recorder.snapshot().addresses, ["tailcat:pair", "tailcat:stable"])
    }

    /// 已有 Tailcat 连接时重新扫码配对：领票后直接切到稳定节点，不再多启动一次旧稳定代理（#1190）。
    func testRepairPairingSkipsRedundantOldRouteRestoreBetweenPairAndStable() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        ManagedUpgradeURLProtocol.configure { request in
            request.respond(body: #"{"endpoint":"http://127.0.0.1:8787","token":"repaired-token","tailcat_address":"tailcat:free-stable"}"#)
        }
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"), // 原先已连接的旧稳定线路
                .success("http://127.0.0.1:49153"), // 临时配对节点
                .success("http://127.0.0.1:49154"), // 领票后直接切入的新稳定线路（不再重连旧线路）
            ]
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        fixture.controller.setAddress("tailcat:old-stable")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(enabled)

        let url = try XCTUnwrap(URL(string: Self.managedTailcatPairingURL + "&tailcat_free_pair_address=tailcat%3Afree-pair"))
        let prepared = try await fixture.controller.preparePairingURL(
            url,
            appStore: fixture.store,
            selection: .specified(.currentOrNew(displayName: nil))
        )

        XCTAssertEqual(prepared.activeEndpoint, "http://127.0.0.1:49154")
        let startCount = await fixture.runtime.startCallCount()
        let addresses = await fixture.runtime.preparedAddresses()
        XCTAssertEqual(startCount, 3, "原连接 1 次 + 临时配对 1 次 + 新稳定 1 次，不得出现第 4 次多余旧代理重连")
        XCTAssertEqual(addresses, ["tailcat:free-pair", "tailcat:free-stable"])
    }

    /// 领票成功但返回缺失稳定地址时，必须关闭临时配对代理并恢复原稳定线路（#1190）。
    func testPairingFailureAfterClaimRestoresOriginalStableRouteOnce() async throws {
        URLProtocol.registerClass(ManagedUpgradeURLProtocol.self)
        defer { URLProtocol.unregisterClass(ManagedUpgradeURLProtocol.self) }
        ManagedUpgradeURLProtocol.configure { request in
            request.respond(body: #"{"endpoint":"http://127.0.0.1:8787","token":"repaired-token","tailcat_address":""}"#)
        }
        let fixture = try makeControllerFixture(
            startResults: [
                .success("http://127.0.0.1:49152"), // 原稳定线路
                .success("http://127.0.0.1:49153"), // 临时配对节点
                .success("http://127.0.0.1:49154"), // 失败后恢复原稳定线路
            ]
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        fixture.controller.setAddress("tailcat:old-stable")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(enabled)

        let url = try XCTUnwrap(URL(string: Self.freeTailcatPairingURL))
        await XCTAssertThrowsErrorAsync(
            try await fixture.controller.preparePairingURL(
                url,
                appStore: fixture.store,
                selection: .specified(.currentOrNew(displayName: nil))
            )
        ) { error in
            XCTAssertEqual(error as? PairingLinkError, .missingTailcatAddress)
        }

        let currentEndpoint = await fixture.runtime.currentEndpoint()
        XCTAssertEqual(currentEndpoint, "http://127.0.0.1:49154")
        XCTAssertEqual(fixture.store.tailcatExperimentEndpoint, "http://127.0.0.1:49154")
        XCTAssertEqual(fixture.controller.state, .connected(endpoint: "http://127.0.0.1:49154"))
    }

    /// 前台探活使用较短超时，避免久置后台后死等 10 秒才重建隧道（#1687）。
    func testForegroundRecoveryUsesShortDiscoPingTimeout() async throws {
        let fixture = try makeControllerFixture(startResults: [.success("http://127.0.0.1:49152")])
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        fixture.controller.setAddress("tailcat:stable-peer")
        let enabled = await fixture.controller.setEnabled(true, appStore: fixture.store)
        XCTAssertTrue(enabled)

        let recovered = await fixture.controller.recoverRouteFromForeground(
            appStore: fixture.store,
            refreshPathDiagnosticAfterPreparation: false
        )
        XCTAssertTrue(recovered)
        let timeouts = await fixture.runtime.recordedDiscoPingTimeouts()
        XCTAssertEqual(timeouts.last, TailcatExperimentController.foregroundDiscoPingTimeoutSeconds)
        XCTAssertLessThan(TailcatExperimentController.foregroundDiscoPingTimeoutSeconds, 10)
    }

}
