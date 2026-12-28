import Foundation
import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class SessionConnectionRecoveryUXTests: XCTestCase {
    // MARK: - 1. 宽屏目录保留翻页和重试入口，避免重复错误提示

    func testWideWorkspacePageFooterPreservesActionsWithoutDuplicatingFailures() {
        XCTAssertTrue(SessionListPresentationState.content.showsWideWorkspacePageFooter(hasMore: false, hasFailure: false))
        for state in [SessionListPresentationState.noSessions, .noMatches] {
            XCTAssertFalse(state.showsWideWorkspacePageFooter(hasMore: false, hasFailure: false))
            XCTAssertTrue(state.showsWideWorkspacePageFooter(hasMore: true, hasFailure: false))
            XCTAssertTrue(state.showsWideWorkspacePageFooter(hasMore: false, hasFailure: true))
        }

        let suppressedStates: [SessionListPresentationState] = [
            .noHostConfigured,
            .loading,
            .connecting,
            .searching,
            .needsWorkspace,
            .networkUnavailable,
            .runtimeUnavailable("请求超时。"),
            .loadFailed("加载失败"),
        ]
        for state in suppressedStates {
            XCTAssertFalse(
                state.showsWideWorkspacePageFooter(hasMore: true, hasFailure: true),
                "\(state) 下不应再叠加 WideWorkspacePageFooter"
            )
        }
    }

    // MARK: - 2. 统一手动重试：Tailcat 恢复 + 预热态 + 强制预检 + 列表与宽屏目录刷新 + 终态保护

    func testUnifiedManualRetryRecoversDisconnectedTailcatPreflightsAndRefreshesWideWorkspace() async throws {
        let suiteName = "SessionRecoveryManualTailcat.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let project = AgentProject(id: "proj-recovery", name: "mimi-remote", path: "/Users/demo/mimi-remote")
        let session = makeSession(id: "sess-recovered", project: project)
        let profile = ConnectionProfile(
            id: "mac-tailcat",
            displayName: "Work Mac",
            endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: nil,
            connectionRoute: .managedTailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")

        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("valid-token", profileID: profile.id)
        try tokenStore.saveTailcatAddress("tailcat://relay.example/work-mac", profileID: profile.id)

        let preflightGate = AsyncStepGate()
        var probedEndpoints: [String] = []
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { endpoint, _, _ in
                probedEndpoints.append(endpoint)
                await preflightGate.wait()
            }
        )

        let runtime = TailcatExperimentRuntimeStub(startResults: [
            // prepareRoute(forStartup: true) 内置一次短重试，因此前两次均失败后才会稳定落入 .failed。
            .failure(.relayUnreachable),
            .failure(.relayUnreachable),
            .success("http://127.0.0.1:41990"),
        ])
        let controller = TailcatExperimentController(
            appStore: appStore,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            localEndpointProbe: { _ in true },
            bridge: TailcatExperimentBridgeAdapter(
                isAvailable: true,
                generatePrivateKey: { "test-private-key" },
                publicKey: { _ in "test-public-key" }
            )
        )

        // 先让首次启动失败：进入 .failed 且 tailcatExperimentEndpoint == nil。
        let firstReady = await controller.prepareRoute(appStore: appStore, forStartup: true)
        XCTAssertFalse(firstReady)
        XCTAssertNil(appStore.tailcatExperimentEndpoint)
        if case .failed = appStore.connectionStatus {
        } else {
            XCTFail("期望首次失败进入 .failed，实际为 \(appStore.connectionStatus)")
        }

        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [session],
            workspacePages: [project.id: SessionsPage(sessions: [session])]
        )
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: makeRecentWorkspaceStore(workspaces: [AgentWorkspace(project: project)], endpoint: appStore.endpoint),
            tailcatExperimentController: controller,
            clientFactory: { client }
        )
        sessionStore.projects = [project]
        sessionStore.recentWorkspaces = [AgentWorkspace(project: project)]
        sessionStore.sidebarProjects = [project]

        let coordinator = SessionConnectionAutoRecovery()
        var wideReloadCount = 0
        var sawWarmUpDuringRetry = false

        let retryTask = Task { @MainActor in
            await coordinator.performManualRetry(
                appStore: appStore,
                sessionStore: sessionStore,
                tailcatController: controller,
                refreshActiveWorkspace: {
                    wideReloadCount += 1
                }
            )
        }

        await preflightGate.waitUntilEntered()
        // 重试执行中必须持有预热窗口，给用户明确的重连过渡并合并重复点击。
        sawWarmUpDuringRetry = sessionStore.isEstablishingConnection
        XCTAssertTrue(sawWarmUpDuringRetry)
        XCTAssertTrue(coordinator.isManualRetryInFlight)

        // 并发第二次点击应当直接合并到同一轮恢复任务，不触发第二次 Tailcat 启动或二次 preflight。
        let duplicateRetryTask = Task { @MainActor in
            await coordinator.performManualRetry(
                appStore: appStore,
                sessionStore: sessionStore,
                tailcatController: controller,
                refreshActiveWorkspace: {
                    wideReloadCount += 1
                }
            )
        }
        await Task.yield()
        await preflightGate.release()

        let firstResult = await retryTask.value
        let secondResult = await duplicateRetryTask.value
        let startCalls = await runtime.startCallCount()

        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult)
        XCTAssertEqual(startCalls, 3, "首次启动 2 次失败 + 合并后的手动重试仅重建 1 次")
        XCTAssertEqual(probedEndpoints, ["http://127.0.0.1:41990"])
        XCTAssertTrue(appStore.connectionStatus.isConnected)
        XCTAssertEqual(appStore.tailcatExperimentEndpoint, "http://127.0.0.1:41990")
        XCTAssertEqual(wideReloadCount, 1)
        XCTAssertFalse(sessionStore.isEstablishingConnection, "重试结束后必须释放预热窗口")
        XCTAssertFalse(coordinator.isManualRetryInFlight)
        XCTAssertTrue(sessionStore.sessions.contains { $0.id == session.id })
    }

    func testUnifiedManualRetryRecoversStaleConnectedTailcatTunnelWhenDiscoPingFails() async throws {
        let suiteName = "SessionRecoveryStaleTailcat.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profile = ConnectionProfile(
            id: "mac-stale",
            displayName: "Stale Mac",
            endpoint: "http://100.64.0.11:8787",
            lastSuccessfulAt: nil,
            connectionRoute: .customTailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")

        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("token-stale", profileID: profile.id)
        try tokenStore.saveTailcatAddress("tailcat://relay.example/stale-mac", profileID: profile.id)

        var probedEndpoints: [String] = []
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { endpoint, _, _ in probedEndpoints.append(endpoint) }
        )

        let runtime = TailcatExperimentRuntimeStub(startResults: [
            .success("http://127.0.0.1:41001"),
            .success("http://127.0.0.1:41002"),
        ])
        let controller = TailcatExperimentController(
            appStore: appStore,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: runtime,
            localEndpointProbe: { _ in true },
            bridge: TailcatExperimentBridgeAdapter(
                isAvailable: true,
                generatePrivateKey: { "test-private-key" },
                publicKey: { _ in "test-public-key" }
            )
        )
        let prepared = await controller.prepareRoute(appStore: appStore)
        XCTAssertTrue(prepared)
        XCTAssertEqual(appStore.tailcatExperimentEndpoint, "http://127.0.0.1:41001")

        // 模拟隧道在后台/网络抖动后假死：控制器仍是 .connected，但 discoPing 失败。
        await runtime.setHealthy(false)
        appStore.connectionStatus = .failed("request timed out")

        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
            tailcatExperimentController: controller,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )

        let coordinator = SessionConnectionAutoRecovery()
        let recovered = await coordinator.performManualRetry(
            appStore: appStore,
            sessionStore: sessionStore,
            tailcatController: controller
        )
        let startCalls = await runtime.startCallCount()

        XCTAssertTrue(recovered)
        XCTAssertEqual(startCalls, 2)
        XCTAssertEqual(appStore.tailcatExperimentEndpoint, "http://127.0.0.1:41002")
        XCTAssertEqual(probedEndpoints, ["http://127.0.0.1:41002"])
        XCTAssertTrue(appStore.connectionStatus.isConnected)
    }

    func testUnifiedManualRetryRespectsTerminalRePairingStateWithoutMaskingErrors() async throws {
        let suiteName = "SessionRecoveryTerminalAuth.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var probeCount = 0
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in probeCount += 1 }
        )
        appStore.endpoint = "http://100.64.0.10:8787"
        appStore.token = "expired-token"
        appStore.markCredentialsInvalid()

        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )

        let coordinator = SessionConnectionAutoRecovery()
        let recovered = await coordinator.performManualRetry(
            appStore: appStore,
            sessionStore: sessionStore,
            tailcatController: nil
        )

        XCTAssertFalse(recovered)
        XCTAssertEqual(probeCount, 0)
        XCTAssertTrue(appStore.requiresRePairing)
        XCTAssertEqual(appStore.connectionTermination, .credentialsInvalid)
        XCTAssertFalse(sessionStore.isEstablishingConnection)
    }

    // MARK: - 3. 主界面三段连接诊断解析

    func testMainScreenDiagnosisResolvesRelayVPNPeerAndHostServiceCauses() {
        let relayWithVPN = SessionListFailureDiagnosisResolver.resolve(
            rawMessage: "context deadline exceeded",
            route: .managedTailcat,
            activeTermination: nil,
            requiresRePairing: false,
            tailcatExperimentEnabled: true,
            hasActiveMimiEntitlement: true,
            latestTailcatFailure: TailcatConnectionFailure(
                id: UUID(),
                occurredAt: Date(),
                stage: .tunnelStart,
                reason: .timeout,
                network: .wifi,
                cause: .relayUnreachable,
                vpnOrProxyActive: true
            ),
            networkEnvironment: TailcatNetworkEnvironment(kind: .wifi, vpnOrProxyActive: true)
        )
        XCTAssertEqual(relayWithVPN?.summary, L10n.text("ui.connection_diagnosis_relay_unreachable_vpn_proxy"))
        XCTAssertEqual(relayWithVPN?.steps.map(\.id), ["device", "relay", "computer"])
        XCTAssertEqual(relayWithVPN?.steps.map(\.status), [.warning, .failed, .unknown])

        let relayNoVPN = SessionListFailureDiagnosisResolver.resolve(
            rawMessage: "relay_unreachable: timeout",
            route: .customTailcat,
            activeTermination: nil,
            requiresRePairing: false,
            tailcatExperimentEnabled: true,
            hasActiveMimiEntitlement: false,
            latestTailcatFailure: nil,
            networkEnvironment: TailcatNetworkEnvironment(kind: .wifi, vpnOrProxyActive: false)
        )
        XCTAssertEqual(relayNoVPN?.summary, L10n.text("ui.connection_diagnosis_relay_unreachable"))
        XCTAssertEqual(relayNoVPN?.steps.map(\.status), [.ok, .failed, .unknown])

        let peerUnreachable = SessionListFailureDiagnosisResolver.resolve(
            rawMessage: "peer_unreachable",
            route: .managedTailcat,
            activeTermination: nil,
            requiresRePairing: false,
            tailcatExperimentEnabled: true,
            hasActiveMimiEntitlement: true,
            latestTailcatFailure: TailcatConnectionFailure(
                id: UUID(),
                occurredAt: Date(),
                stage: .routeProbe,
                reason: .timeout,
                network: .cellular,
                cause: .peerUnreachable,
                vpnOrProxyActive: false
            ),
            networkEnvironment: TailcatNetworkEnvironment(kind: .cellular, vpnOrProxyActive: false)
        )
        XCTAssertEqual(peerUnreachable?.summary, L10n.text("ui.connection_diagnosis_peer_unreachable"))
        XCTAssertEqual(peerUnreachable?.steps.map(\.status), [.ok, .ok, .failed])

        let hostServiceUnavailable = SessionListFailureDiagnosisResolver.resolve(
            rawMessage: "HTTP 503",
            route: .managedTailcat,
            activeTermination: nil,
            requiresRePairing: false,
            tailcatExperimentEnabled: true,
            hasActiveMimiEntitlement: true,
            latestTailcatFailure: TailcatConnectionFailure(
                id: UUID(),
                occurredAt: Date(),
                stage: .preflight,
                reason: .unknown,
                network: .wifi,
                cause: .hostServiceUnavailable,
                vpnOrProxyActive: false
            ),
            networkEnvironment: TailcatNetworkEnvironment(kind: .wifi, vpnOrProxyActive: false)
        )
        XCTAssertEqual(hostServiceUnavailable?.summary, L10n.text("ui.connection_diagnosis_host_service_unavailable"))
        XCTAssertEqual(hostServiceUnavailable?.steps.map(\.status), [.ok, .ok, .failed])

        // 非 Tailcat 局域网超时也应返回对应线路排查建议，而不是裸「请求超时。」
        let lanTimeout = SessionListFailureDiagnosisResolver.resolve(
            rawMessage: "The request timed out.",
            route: .lan,
            activeTermination: nil,
            requiresRePairing: false,
            tailcatExperimentEnabled: false,
            hasActiveMimiEntitlement: false,
            latestTailcatFailure: nil,
            networkEnvironment: nil
        )
        XCTAssertEqual(lanTimeout?.summary, L10n.text("ui.connection_failure_guidance_lan"))
        XCTAssertEqual(lanTimeout?.steps, [])
    }

    func testMainScreenDiagnosisSkipsTerminalAuthAndPolicyRejections() {
        XCTAssertNil(
            SessionListFailureDiagnosisResolver.resolve(
                rawMessage: "HTTP 401 unauthorized",
                route: .managedTailcat,
                activeTermination: .credentialsInvalid,
                requiresRePairing: true,
                tailcatExperimentEnabled: true,
                hasActiveMimiEntitlement: true,
                latestTailcatFailure: nil,
                networkEnvironment: nil
            )
        )

        XCTAssertNil(
            SessionListFailureDiagnosisResolver.resolve(
                rawMessage: "JSON-RPC -32080 policy blocked",
                route: .managedTailcat,
                activeTermination: nil,
                requiresRePairing: false,
                tailcatExperimentEnabled: true,
                hasActiveMimiEntitlement: true,
                latestTailcatFailure: nil,
                networkEnvironment: nil
            )
        )
    }

    // MARK: - 4. 有可见会话时的轻量顶部重连条幅规则

    func testReconnectBannerRulesAcrossVisibleContentErrorsAndExclusions() {
        func resolveBanner(
            state: SessionListPresentationState = .content,
            hasNoHost: Bool = false,
            establishing: Bool = false,
            connection: ConnectionStatus = .failed("request timed out"),
            missingTailcatEndpoint: Bool = false,
            offline: Bool = false,
            appTermination: ConnectionTerminationStatus? = nil,
            sessionTermination: ConnectionTerminationStatus? = nil,
            requiresRePairing: Bool = false,
            errorCategory: UserFacingErrorCategory? = nil,
            tailcatFailure: TailcatConnectionFailure? = nil,
            networkEnvironment: TailcatNetworkEnvironment? = nil
        ) -> SessionListReconnectBannerState? {
            SessionListReconnectBannerState.resolve(
                presentationState: state,
                hasNoConfiguredHost: hasNoHost,
                isEstablishingConnection: establishing,
                connectionStatus: connection,
                isMissingTailcatEndpoint: missingTailcatEndpoint,
                isNetworkUnavailable: offline,
                appTermination: appTermination,
                sessionTermination: sessionTermination,
                requiresRePairing: requiresRePairing,
                sessionErrorCategory: errorCategory,
                latestTailcatFailure: tailcatFailure,
                networkEnvironment: networkEnvironment
            )
        }

        // 有可见会话 + .failed：展示带一键重试与诊断入口的轻量条幅
        let relayVPNFailure = TailcatConnectionFailure(
            id: UUID(),
            occurredAt: Date(),
            stage: .tunnelStart,
            reason: .timeout,
            network: .wifi,
            cause: .relayUnreachable,
            vpnOrProxyActive: true
        )
        let vpnBanner = resolveBanner(tailcatFailure: relayVPNFailure)
        XCTAssertEqual(vpnBanner?.kind, .connectionFailed)
        XCTAssertEqual(vpnBanner?.message, L10n.text("ui.session_reconnect_banner_relay_unreachable_vpn_proxy"))
        XCTAssertEqual(vpnBanner?.allowsRetry, true)
        XCTAssertEqual(vpnBanner?.showsDiagnosticsAction, true)

        let peerFailure = TailcatConnectionFailure(
            id: UUID(),
            occurredAt: Date(),
            stage: .routeProbe,
            reason: .timeout,
            network: .wifi,
            cause: .peerUnreachable,
            vpnOrProxyActive: false
        )
        XCTAssertEqual(
            resolveBanner(tailcatFailure: peerFailure)?.message,
            L10n.text("ui.session_reconnect_banner_peer_unreachable")
        )

        let hostFailure = TailcatConnectionFailure(
            id: UUID(),
            occurredAt: Date(),
            stage: .preflight,
            reason: .unknown,
            network: .wifi,
            cause: .hostServiceUnavailable,
            vpnOrProxyActive: false
        )
        XCTAssertEqual(
            resolveBanner(tailcatFailure: hostFailure)?.message,
            L10n.text("ui.session_reconnect_banner_host_service_unavailable")
        )

        // 离线时也展示轻量条幅
        let offlineBanner = resolveBanner(connection: .connected("Mimi"), offline: true)
        XCTAssertEqual(offlineBanner?.kind, .offline)
        XCTAssertEqual(offlineBanner?.message, L10n.text("ui.session_reconnect_banner_offline"))
        XCTAssertEqual(offlineBanner?.allowsRetry, true)

        // Tailcat 本地端口丢失即使旧 connectionStatus 仍停在 .connected 也要提示中断
        let missingEndpointBanner = resolveBanner(connection: .connected("Mimi"), missingTailcatEndpoint: true)
        XCTAssertEqual(missingEndpointBanner?.kind, .connectionFailed)
        XCTAssertEqual(missingEndpointBanner?.allowsRetry, true)

        // 非 .content 状态绝不与整页空态/错误态叠加
        for nonContent in [
            SessionListPresentationState.runtimeUnavailable("timeout"),
            .loadFailed("error"),
            .networkUnavailable,
            .loading,
            .connecting,
            .noSessions,
            .noHostConfigured,
        ] {
            XCTAssertNil(resolveBanner(state: nonContent), "\(nonContent) 不应显示顶部条幅")
        }

        // 正常连接、探测中、预热中、未配对均不显示
        XCTAssertNil(resolveBanner(connection: .connected("Mimi")))
        XCTAssertNil(resolveBanner(connection: .idle))
        XCTAssertNil(resolveBanner(connection: .testing))
        XCTAssertNil(resolveBanner(establishing: true))
        XCTAssertNil(resolveBanner(hasNoHost: true))

        // 鉴权终态由顶部重新配对横幅独占承接，绝不重复显示
        XCTAssertNil(resolveBanner(requiresRePairing: true))
        XCTAssertNil(resolveBanner(appTermination: .credentialsInvalid))
        XCTAssertNil(resolveBanner(sessionTermination: .credentialsInvalid))
        XCTAssertNil(resolveBanner(connection: .failed("HTTP 401 unauthorized")))
        XCTAssertNil(resolveBanner(errorCategory: .authenticationExpired))

        // 策略拒绝不给无效重试按钮，仅保留查看诊断入口
        let policyBanner = resolveBanner(
            connection: .failed("JSON-RPC -32080 policy blocked"),
            errorCategory: .policyRejected
        )
        XCTAssertEqual(policyBanner?.kind, .policyRejected)
        XCTAssertEqual(policyBanner?.allowsRetry, false)
        XCTAssertEqual(policyBanner?.showsDiagnosticsAction, true)
    }

    // MARK: - 5. 前台有界自动恢复：退避、上限、取消、重置与终态豁免

    func testForegroundAutoRecoveryFollowsBoundedBackoffScheduleAndStopsAtMaxAttempts() async {
        XCTAssertEqual(
            SessionConnectionAutoRecovery.defaultBackoffDelays,
            [.seconds(5), .seconds(15), .seconds(30), .seconds(60)]
        )

        var recordedDelays: [Duration] = []
        let coordinator = SessionConnectionAutoRecovery(
            backoffDelays: SessionConnectionAutoRecovery.defaultBackoffDelays,
            sleep: { delay in
                recordedDelays.append(delay)
                await Task.yield()
            }
        )

        let host = HostScope(profileID: "mac-a", installationID: "inst-a", generation: 1)
        let input = makeAutoRecoveryInput(hostScope: host, connectionStatus: .failed("timeout"))
        var attempts = 0

        coordinator.reconcile(
            input: input,
            currentInput: { input },
            attemptRecovery: {
                attempts += 1
                return false
            }
        )

        await waitUntilCondition {
            coordinator.hasExhaustedEpisode && !coordinator.isScheduled
        }

        XCTAssertEqual(attempts, 4)
        XCTAssertEqual(recordedDelays, [.seconds(5), .seconds(15), .seconds(30), .seconds(60)])
        XCTAssertEqual(coordinator.completedAttemptsInEpisode, 4)
        XCTAssertTrue(coordinator.hasExhaustedEpisode)

        // 同一失败周期内再次 reconcile 不得突破 4 次上限。
        coordinator.reconcile(
            input: input,
            currentInput: { input },
            attemptRecovery: {
                attempts += 1
                return false
            }
        )
        await Task.yield()
        XCTAssertEqual(attempts, 4)
        XCTAssertFalse(coordinator.isScheduled)

        // 手动重试或回到前台/恢复网络触发 resetEpisode 后，开启新一轮有界周期。
        coordinator.resetEpisode()
        XCTAssertEqual(coordinator.completedAttemptsInEpisode, 0)
        XCTAssertFalse(coordinator.hasExhaustedEpisode)

        var secondEpisodeAttempts = 0
        coordinator.reconcile(
            input: input,
            currentInput: { input },
            attemptRecovery: {
                secondEpisodeAttempts += 1
                return secondEpisodeAttempts == 2
            }
        )

        await waitUntilCondition {
            coordinator.lastAutoRecoverySuccessRevision == 1 && !coordinator.isScheduled
        }
        XCTAssertEqual(secondEpisodeAttempts, 2)
        XCTAssertEqual(coordinator.completedAttemptsInEpisode, 0)
        XCTAssertFalse(coordinator.hasExhaustedEpisode)
    }

    func testForegroundAutoRecoveryDoesNotSelfCancelWhenOwnPreflightTransitionsToTesting() async {
        let attemptStarted = AsyncStepGate()
        let coordinator = SessionConnectionAutoRecovery(
            backoffDelays: [.seconds(5)],
            sleep: { _ in }
        )

        let host = HostScope(profileID: "mac-testing", installationID: "inst-testing", generation: 1)
        var currentInput = makeAutoRecoveryInput(hostScope: host, connectionStatus: .failed("timeout"))
        var completed = false

        coordinator.reconcile(
            input: currentInput,
            currentInput: { currentInput },
            attemptRecovery: {
                // 模拟 AppStore.preflightConnection(force: true) 将状态改为 .testing。
                currentInput = self.makeAutoRecoveryInput(hostScope: host, connectionStatus: .testing)
                coordinator.reconcile(
                    input: currentInput,
                    currentInput: { currentInput },
                    attemptRecovery: { false }
                )
                await attemptStarted.wait()
                guard !Task.isCancelled else { return false }
                currentInput = self.makeAutoRecoveryInput(hostScope: host, connectionStatus: .connected("Mimi"))
                completed = true
                return true
            }
        )

        await attemptStarted.waitUntilEntered()
        XCTAssertTrue(coordinator.isAttemptInFlight, "自身探测切到 .testing 时绝不能自杀取消")
        await attemptStarted.release()

        await waitUntilCondition {
            completed && coordinator.lastAutoRecoverySuccessRevision == 1
        }
        XCTAssertTrue(completed)
    }

    func testCancelledAttemptCannotClearNewHostsInFlightPreflight() async {
        let coordinator = SessionConnectionAutoRecovery(backoffDelays: [.seconds(1)], sleep: { _ in })
        let first = makeAutoRecoveryInput(
            hostScope: HostScope(profileID: "one", installationID: "one", generation: 1)
        )
        let second = makeAutoRecoveryInput(
            hostScope: HostScope(profileID: "two", installationID: "two", generation: 2)
        )
        let old = AsyncStepGate()
        let new = AsyncStepGate()
        var oldStarted = false
        var oldReturned = false
        var newStarted = false
        coordinator.reconcile(input: first, currentInput: { first }) {
            oldStarted = true
            await old.wait()
            oldReturned = true
            return true
        }
        await waitUntilCondition { oldStarted }
        XCTAssertTrue(oldStarted)
        coordinator.reconcile(input: second, currentInput: { second }) {
            newStarted = true
            await new.wait()
            return !Task.isCancelled
        }
        await waitUntilCondition { newStarted }
        XCTAssertTrue(newStarted)
        await old.release()
        await waitUntilCondition { oldReturned }
        XCTAssertTrue(oldReturned)
        XCTAssertTrue(coordinator.isAttemptInFlight)
        XCTAssertEqual(coordinator.lastAutoRecoverySuccessRevision, 0)
        let testing = makeAutoRecoveryInput(hostScope: second.hostScope, connectionStatus: .testing)
        coordinator.reconcile(input: testing, currentInput: { testing }, attemptRecovery: { false })
        XCTAssertTrue(coordinator.isScheduled)
        await new.release()
        await waitUntilCondition { !coordinator.isScheduled }
        XCTAssertEqual(coordinator.lastAutoRecoverySuccessRevision, 1)
    }

    func testFailedAddDoesNotStealStatusFromCancellingAutoPreflight() async throws {
        let suite = "SessionRecovery.AddWhileTesting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let probe = AsyncStepGate()
        let candidate = AsyncStepGate()
        let target = "https://candidate.example.invalid"
        let app = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false, routeProbe: { endpoint, _, _ in
                if endpoint == target {
                    await candidate.wait()
                    throw URLError(.cannotConnectToHost)
                }
                await probe.wait()
                try Task.checkCancellation()
            }
        )
        _ = try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://current.example.invalid", token: UUID().uuidString,
            profileTarget: .newProfile(id: "current", displayName: "Current")
        ))
        app.connectionStatus = .failed("timeout")
        app.lastError = "timeout"
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let coordinator = SessionConnectionAutoRecovery(backoffDelays: [.seconds(1)], sleep: { _ in })
        func input() -> SessionConnectionAutoRecoveryInput {
            .make(isSceneActive: true, appStore: app, sessionStore: store, tailcatController: nil)
        }
        var finished = false
        coordinator.reconcile(input: input(), currentInput: { input() }) {
            defer { finished = true }
            return await SessionConnectionAutoRecovery.performUnifiedRecovery(
                mode: .automatic, automaticCoordinator: coordinator,
                appStore: app, sessionStore: store, tailcatController: nil
            )
        }
        await probe.waitUntilEntered()
        let revision = app.connectionStatusRevision
        XCTAssertEqual(app.connectionStatus, .testing)
        let adding = Task {
            try await store.addConnectionProfile(endpoint: target, token: UUID().uuidString, displayName: "Candidate")
        }
        await candidate.waitUntilEntered()
        XCTAssertTrue(input().isConnectionChangeInProgress)
        coordinator.reconcile(input: input(), currentInput: { input() }, attemptRecovery: { false })
        await candidate.release()
        do {
            _ = try await adding.value
            XCTFail("不可达的候选不应提交")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotConnectToHost)
        }
        XCTAssertEqual(app.connectionStatusRevision, revision, "失败的新增候选不能重写原机的检测中状态")
        await probe.release()
        await waitUntilCondition { finished }
        XCTAssertTrue(finished)
        XCTAssertEqual(app.connectionStatus, .failed("timeout"))
        XCTAssertTrue(input().canScheduleAutoRecovery)
    }

    func testManualTakeoverClearsOnlyTheOriginalLocalizedTimeout() async throws {
        for newCallback in [false, true] {
            let suite = "SessionRecovery.Handoff.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let gate = AsyncStepGate()
            var probes = 0
            let app = AppStore(
                defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
                prefersLocalConnection: false, routeProbe: { _, _, _ in
                    probes += 1
                    if probes == 1 {
                        await gate.wait()
                        try Task.checkCancellation()
                    }
                }
            )
            app.endpoint = "https://recovery.example.invalid"
            app.token = UUID().uuidString
            app.connectionStatus = .failed("request timed out")
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
                clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            store.loadedWorkspaceCatalogScope = app.activeHostScope
            store.setErrorMessage("请求超时。")
            let coordinator = SessionConnectionAutoRecovery(backoffDelays: [.seconds(1)], sleep: { _ in })
            let input = makeAutoRecoveryInput(hostScope: app.activeHostScope)
            coordinator.reconcile(input: input, currentInput: { input }) {
                await SessionConnectionAutoRecovery.performUnifiedRecovery(
                    mode: .automatic, automaticCoordinator: coordinator,
                    appStore: app, sessionStore: store, tailcatController: nil
                )
            }
            await waitUntilCondition { probes == 1 }
            XCTAssertEqual(app.connectionStatus, .testing)
            let retry = Task { @MainActor in
                await coordinator.performManualRetry(appStore: app, sessionStore: store, tailcatController: nil)
            }
            await waitUntilCondition { coordinator.isManualRetryInFlight }
            XCTAssertTrue(coordinator.isManualRetryInFlight)
            if newCallback { store.setErrorMessage("请求超时。") }
            await gate.release()
            let recovered = await retry.value
            XCTAssertTrue(recovered)
            XCTAssertEqual(probes, 2)
            XCTAssertEqual(store.errorMessage, newCallback ? "请求超时。" : nil)
        }
    }

    func testManualRetryWaitsForAutomaticPreflightAndRejectsReplacedCredentials() async throws {
        enum Handoff { case unchanged, replacedCredentials, background }
        for handoff in [Handoff.unchanged, .replacedCredentials, .background] {
            let name = "RecoveryTakeover.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let gate = AsyncStepGate()
            var probes = 0
            let appStore = AppStore(
                defaults: defaults,
                tokenStore: TokenStore(keychain: TestKeychainOperations()),
                prefersLocalConnection: false,
                routeProbe: { _, _, _ in
                    probes += 1
                    if probes == 1 {
                        await gate.wait()
                        try Task.checkCancellation()
                    }
                }
            )
            appStore.endpoint = "https://recovery.invalid"
            appStore.token = UUID().uuidString
            appStore.connectionStatus = .failed("timeout")
            let store = SessionStore(
                appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
                clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
            )
            store.loadedWorkspaceCatalogScope = appStore.activeHostScope
            let coordinator = SessionConnectionAutoRecovery(backoffDelays: [.seconds(1)], sleep: { _ in })
            let input = makeAutoRecoveryInput(hostScope: appStore.activeHostScope)
            coordinator.reconcile(input: input, currentInput: { input }) {
                await SessionConnectionAutoRecovery.performUnifiedRecovery(
                    mode: .automatic, automaticCoordinator: coordinator,
                    appStore: appStore, sessionStore: store, tailcatController: nil
                )
            }
            await waitUntilCondition { probes == 1 }
            XCTAssertEqual(probes, 1)
            let manual = Task { @MainActor in
                await coordinator.performManualRetry(
                    appStore: appStore, sessionStore: store, tailcatController: nil
                )
            }
            await waitUntilCondition { coordinator.isManualRetryInFlight }
            XCTAssertTrue(coordinator.isManualRetryInFlight)
            switch handoff {
            case .unchanged: break
            case .replacedCredentials: appStore.token = UUID().uuidString
            case .background: store.isAppInBackground = true
            }
            await gate.release()
            let succeeded = await manual.value
            XCTAssertEqual(succeeded, handoff == .unchanged)
            XCTAssertEqual(probes, handoff == .unchanged ? 2 : 1)
            XCTAssertFalse(coordinator.isManualRetryInFlight)
            XCTAssertFalse(store.isEstablishingConnection)
        }
    }

    func testBackgroundedManualPreflightDoesNotBlockRecoveryAfterReturning() async throws {
        let suite = "SessionRecovery.Background.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = AsyncStepGate()
        defer { Task { await gate.release() } }
        var probes = 0
        let app = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false, routeProbe: { _, _, _ in
                probes += 1
                if probes == 1 { await gate.wait() }
                else if probes == 2 { throw URLError(.timedOut) }
            }
        )
        _ = try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://recovery.invalid", token: UUID().uuidString, installationID: "recovery"
        ))
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        store.loadedWorkspaceCatalogScope = app.activeHostScope
        let coordinator = SessionConnectionAutoRecovery(backoffDelays: [.seconds(5)], sleep: { _ in })
        func reconcile(active: Bool) {
            let input = SessionConnectionAutoRecoveryInput.make(
                isSceneActive: active, appStore: app, sessionStore: store, tailcatController: nil
            )
            coordinator.reconcile(input: input, currentInput: { input }) {
                await SessionConnectionAutoRecovery.performUnifiedRecovery(
                    mode: .automatic, automaticCoordinator: coordinator,
                    appStore: app, sessionStore: store, tailcatController: nil
                )
            }
        }
        app.connectionStatus = .failed("timeout")
        let old = Task { await coordinator.performManualRetry(appStore: app, sessionStore: store, tailcatController: nil) }
        await waitUntilCondition { probes == 1 }
        XCTAssertEqual(probes, 1)
        reconcile(active: false)
        XCTAssertTrue(coordinator.isManualRetryInFlight, "短暂失焦不应中止手动恢复")
        let other = store.beginConnectionWarmUp()
        store.suspendForBackground()
        app.suspendCredentialsForBackground()
        reconcile(active: false)
        XCTAssertTrue(store.isEstablishingConnection, "不能释放其他调用持有的预热")
        store.endConnectionWarmUp(other)
        try await app.restoreCredentialsForForeground()
        await store.resumeFromForeground(resumesRemoteWork: false)
        _ = await app.preflightConnection(force: true)
        XCTAssertEqual(probes, 2)
        coordinator.resetEpisode()
        reconcile(active: true)
        await waitUntilCondition { coordinator.lastAutoRecoverySuccessRevision == 1 }
        XCTAssertEqual(probes, 3, "旧请求未返回时，新一轮超时后必须能独立恢复")
        await gate.release()
        let stale = await old.value
        XCTAssertFalse(stale)
        XCTAssertTrue(app.connectionStatus.isConnected)
    }

    func testForegroundAutoRecoveryCancelsOnBackgroundHostSwitchOfflineConnectedAndManualRetry() async throws {
        let sleepGate = CancellableSleepGate()
        let coordinator = SessionConnectionAutoRecovery(
            backoffDelays: [.seconds(5), .seconds(15)],
            sleep: { _ in try await sleepGate.sleep() }
        )

        let hostA = HostScope(profileID: "mac-a", installationID: "inst-a", generation: 1)
        let hostB = HostScope(profileID: "mac-b", installationID: "inst-b", generation: 2)
        let failedA = makeAutoRecoveryInput(hostScope: hostA, connectionStatus: .failed("timeout"))
        var attempts = 0

        func startScheduled() async {
            await sleepGate.reset()
            coordinator.reconcile(
                input: failedA,
                currentInput: { failedA },
                attemptRecovery: {
                    attempts += 1
                    return false
                }
            )
            await sleepGate.waitUntilSleeping()
            XCTAssertTrue(coordinator.isScheduled)
        }

        // 1) 退后台立即取消
        await startScheduled()
        coordinator.reconcile(
            input: makeAutoRecoveryInput(hostScope: hostA, isSceneActive: false, connectionStatus: .failed("timeout")),
            currentInput: { failedA },
            attemptRecovery: { false }
        )
        XCTAssertFalse(coordinator.isScheduled)
        let bgCancelled = await sleepGate.waitUntilCancelled()
        XCTAssertTrue(bgCancelled)

        // 2) 离线立即取消
        await startScheduled()
        coordinator.reconcile(
            input: makeAutoRecoveryInput(hostScope: hostA, isNetworkUnavailable: true, connectionStatus: .failed("timeout")),
            currentInput: { failedA },
            attemptRecovery: { false }
        )
        XCTAssertFalse(coordinator.isScheduled)
        let offlineCancelled = await sleepGate.waitUntilCancelled()
        XCTAssertTrue(offlineCancelled)

        // 3) 切换主机立即取消并重置
        await startScheduled()
        let idleB = makeAutoRecoveryInput(hostScope: hostB, connectionStatus: .idle)
        coordinator.reconcile(
            input: idleB,
            currentInput: { idleB },
            attemptRecovery: { false }
        )
        XCTAssertFalse(coordinator.isScheduled)
        let switchCancelled = await sleepGate.waitUntilCancelled()
        XCTAssertTrue(switchCancelled)

        // 4) 进入 .connected 立即取消并重置
        await startScheduled()
        let connectedA = makeAutoRecoveryInput(hostScope: hostA, connectionStatus: .connected("LAN"))
        coordinator.reconcile(
            input: connectedA,
            currentInput: { connectedA },
            attemptRecovery: { false }
        )
        XCTAssertFalse(coordinator.isScheduled)
        let connectedCancelled = await sleepGate.waitUntilCancelled()
        XCTAssertTrue(connectedCancelled)

        // 5) 手动重试立即取消正在排队的自动恢复并重置周期
        await startScheduled()
        let suiteName = "AutoRecoveryManualCancel.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )
        appStore.endpoint = "http://100.64.0.10:8787"
        appStore.token = "valid-token"
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        let manualResult = await coordinator.performManualRetry(
            appStore: appStore,
            sessionStore: sessionStore,
            tailcatController: nil
        )
        XCTAssertTrue(manualResult)
        let manualCancelled = await sleepGate.waitUntilCancelled()
        XCTAssertTrue(manualCancelled)
        XCTAssertEqual(attempts, 0)
    }

    func testForegroundAutoRecoverySkipsTerminalAuthPolicyAndNonEligibleStates() async {
        let coordinator = SessionConnectionAutoRecovery(
            backoffDelays: [.seconds(5)],
            sleep: { _ in }
        )
        let host = HostScope(profileID: "mac-skip", installationID: "inst-skip", generation: 1)
        var attempts = 0

        let blockedInputs: [SessionConnectionAutoRecoveryInput] = [
            makeAutoRecoveryInput(hostScope: host, requiresRePairing: true),
            makeAutoRecoveryInput(hostScope: host, hasConnectionTermination: true),
            makeAutoRecoveryInput(hostScope: host, isAuthenticationRejected: true),
            makeAutoRecoveryInput(hostScope: host, isPolicyRejected: true),
            makeAutoRecoveryInput(hostScope: host, isSceneActive: false),
            makeAutoRecoveryInput(hostScope: host, isNetworkUnavailable: true),
            makeAutoRecoveryInput(hostScope: host, isEstablishingConnection: true),
            makeAutoRecoveryInput(hostScope: host, isConnectionChangeInProgress: true),
            makeAutoRecoveryInput(hostScope: host, isConfigured: false),
            makeAutoRecoveryInput(hostScope: host, hasNoConfiguredHost: true),
            makeAutoRecoveryInput(hostScope: host, connectionStatus: .connected("LAN")),
            makeAutoRecoveryInput(hostScope: host, connectionStatus: .idle),
        ]

        for input in blockedInputs {
            XCTAssertFalse(input.canScheduleAutoRecovery)
            coordinator.reconcile(
                input: input,
                currentInput: { input },
                attemptRecovery: {
                    attempts += 1
                    return false
                }
            )
            XCTAssertFalse(coordinator.isScheduled)
        }
        await Task.yield()
        XCTAssertEqual(attempts, 0)

        // 验证 401/403/策略拒绝/安装身份不匹配分类均阻断自动重试
        let auth401 = SessionConnectionAutoRecoveryInput.classifyNonRecoverableFailure(
            connectionStatus: .failed("HTTP 401 unauthorized"),
            lastError: nil,
            appTermination: nil,
            sessionTermination: nil,
            requiresRePairing: false,
            sessionErrorCategory: nil,
            latestTailcatFailure: nil
        )
        XCTAssertTrue(auth401.isAuthentication)

        for language in [AppLanguage.english, .simplifiedChinese] {
            let expired = L10n.text("ui.the_access_code_has_expired_and_automatic_retries", language: language)
            let localized = SessionConnectionAutoRecoveryInput.classifyNonRecoverableFailure(
                connectionStatus: .failed("Transport: " + expired), lastError: nil, appTermination: nil,
                sessionTermination: nil, requiresRePairing: false, sessionErrorCategory: nil, latestTailcatFailure: nil
            )
            XCTAssertTrue(localized.isAuthentication)
        }

        let auth403 = SessionConnectionAutoRecoveryInput.classifyNonRecoverableFailure(
            connectionStatus: .failed("HTTP 403 forbidden"),
            lastError: nil,
            appTermination: nil,
            sessionTermination: nil,
            requiresRePairing: false,
            sessionErrorCategory: nil,
            latestTailcatFailure: nil
        )
        XCTAssertTrue(auth403.isAuthentication)

        let policy32080 = SessionConnectionAutoRecoveryInput.classifyNonRecoverableFailure(
            connectionStatus: .failed("JSON-RPC -32080 connection rejected"),
            lastError: nil,
            appTermination: nil,
            sessionTermination: nil,
            requiresRePairing: false,
            sessionErrorCategory: nil,
            latestTailcatFailure: nil
        )
        XCTAssertTrue(policy32080.isPolicy)

        let identityMismatch = SessionConnectionAutoRecoveryInput.classifyNonRecoverableFailure(
            connectionStatus: .failed(ConnectionProfileError.installationIdentityMismatch(profileName: "Mac").localizedDescription),
            lastError: nil,
            appTermination: nil,
            sessionTermination: nil,
            requiresRePairing: false,
            sessionErrorCategory: nil,
            latestTailcatFailure: nil
        )
        XCTAssertTrue(identityMismatch.isPolicy)

        // 协议不兼容（ProtocolCompatibilityError 与 HTTP 426）是确定性版本不匹配，绝不自动重试。
        let incompatibleMessages: [String] = [
            ProtocolCompatibilityError.serverTooOld(serverRevision: 1, minimumServerRevision: 2).localizedDescription,
            ProtocolCompatibilityError.clientTooOld(clientRevision: 2, minimumClientRevision: 3, serverRevision: 3).localizedDescription,
            ProtocolCompatibilityError.invalidServerMetadata(protocolRevision: 0, minimumClientRevision: 2).localizedDescription,
            AgentAPIError.server(
                status: 426,
                message: L10n.format("ui.agentd_websocket_protocol_incompatible_values", "3", "3", 2)
            ).localizedDescription,
            "HTTP 426 Upgrade Required",
        ]
        for message in incompatibleMessages {
            let classified = SessionConnectionAutoRecoveryInput.classifyNonRecoverableFailure(
                connectionStatus: .failed(message),
                lastError: nil,
                appTermination: nil,
                sessionTermination: nil,
                requiresRePairing: false,
                sessionErrorCategory: nil,
                latestTailcatFailure: nil
            )
            XCTAssertTrue(classified.isPolicy, "协议不兼容必须阻断自动恢复：\(message)")
            XCTAssertNil(
                SessionListFailureDiagnosisResolver.resolve(
                    rawMessage: message,
                    route: .managedTailcat,
                    activeTermination: nil,
                    requiresRePairing: false,
                    tailcatExperimentEnabled: true,
                    hasActiveMimiEntitlement: true,
                    latestTailcatFailure: nil,
                    networkEnvironment: nil
                ),
                "协议不兼容不应套用三段网络诊断：\(message)"
            )
            let banner = SessionListReconnectBannerState.resolve(
                presentationState: .content,
                hasNoConfiguredHost: false,
                isEstablishingConnection: false,
                connectionStatus: .failed(message),
                isMissingTailcatEndpoint: false,
                isNetworkUnavailable: false,
                appTermination: nil,
                sessionTermination: nil,
                requiresRePairing: false,
                sessionErrorCategory: nil,
                latestTailcatFailure: nil,
                networkEnvironment: nil
            )
            XCTAssertEqual(banner?.kind, .policyRejected)
            XCTAssertEqual(banner?.allowsRetry, false)
        }
    }

    func testLifecycleModifierSchedulesAutoRecoveryOnceForegroundCredentialsAndBackgroundStateSettle() async throws {
        let suiteName = "AutoRecoveryLifecycleUnlock.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profile = ConnectionProfile(
            id: "mac-unlock",
            displayName: "Unlock Mac",
            endpoint: "http://100.64.0.12:8787",
            lastSuccessfulAt: nil,
            connectionRoute: .lan
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        try tokenStore.save("unlock-token", profileID: profile.id)

        let appStore = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in }
        )
        appStore.connectionStatus = .failed("request timed out")
        appStore.suspendCredentialsForBackground()
        XCTAssertTrue(appStore.isCredentialMemorySuspended)
        XCTAssertFalse(appStore.isConfigured)

        let controller = TailcatExperimentController(
            appStore: appStore,
            defaults: defaults,
            tokenStore: tokenStore,
            runtime: TailcatExperimentRuntimeStub(startResults: []),
            bridge: TailcatExperimentBridgeAdapter(
                isAvailable: true,
                generatePrivateKey: { "k" },
                publicKey: { _ in "p" }
            )
        )
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
            tailcatExperimentController: controller,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        sessionStore.isAppInBackground = true

        let sleepGate = CancellableSleepGate()
        let coordinator = SessionConnectionAutoRecovery(
            backoffDelays: [.seconds(5)],
            sleep: { _ in try await sleepGate.sleep() }
        )

        let host = UIHostingController(
            rootView: Color.clear
                .modifier(SessionConnectionAutoRecoveryLifecycle(coordinator: coordinator))
                .environmentObject(appStore)
                .environmentObject(sessionStore)
                .environmentObject(controller)
                .environment(\.scenePhase, .active)
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 320))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            coordinator.cancelScheduledTask()
            window.isHidden = true
            window.rootViewController = nil
        }

        // 刚回到 .active 时凭据仍挂起且 sessionStore 仍在后台态，此时不能调度。
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(coordinator.isScheduled)

        // 模拟 RootView 完成凭据恢复并解除后台态，但连接仍处于 .failed；
        // Lifecycle 的 input 观察必须立即捕获这批状态切换并调度自动恢复。
        try await appStore.restoreCredentialsForForeground(
            expectedLifecycleGeneration: appStore.credentialLifecycleGeneration
        )
        sessionStore.isAppInBackground = false

        await waitUntilCondition {
            coordinator.isScheduled
        }
        XCTAssertTrue(coordinator.isScheduled, "凭据解锁并退出后台态后必须自动开始调度恢复")
    }

    func testSuccessfulHostRetryKeepsNewSessionRejectionReceivedDuringPreflight() async throws {
        let suite = "SessionRecovery.NewRejection.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = AsyncStepGate()
        let app = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false, routeProbe: { _, _, _ in await gate.wait() }
        )
        app.endpoint = "https://recovery.example.invalid"
        app.token = UUID().uuidString
        app.connectionStatus = .failed("timeout")
        let project = AgentProject(id: "project", name: "Fixture", path: "/fixture")
        let session = makeSession(id: "selected", project: project)
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
            clientFactory: { MockSessionStoreClient(projects: [project], sessions: [session]) },
            webSocketFactory: { socket }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        defer { store.disconnectWebSocket() }
        store.loadedWorkspaceCatalogScope = app.activeHostScope
        store.sessions = [session]
        store.selectedSessionID = session.id
        store.connectWebSocket(session, allowNonRunning: true)
        store.setErrorMessage("timeout", origin: .connectionProbe)
        let retry = Task { @MainActor in
            await SessionConnectionAutoRecovery().performManualRetry(
                appStore: app, sessionStore: store, tailcatController: nil
            )
        }
        await gate.waitUntilEntered()
        let policy = "-32080: gateway policy rejected thread/resume"
        socket.emitStatus(.failed(policy))
        await waitUntilCondition { store.errorPresentation?.category == .policyRejected }
        let rejection = store.errorPresentation
        XCTAssertEqual(rejection?.category, .policyRejected)
        await gate.release()
        _ = await retry.value
        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertEqual(store.webSocketStatus, .failed(policy))
        XCTAssertEqual(store.errorPresentation, rejection, "主机预检成功不能抹掉在途会话明确拒绝")
    }

    func testManualRetryStopsIfTheVerifiedTailcatPortIsReusedDuringWorkspaceReload() async throws {
        let suite = "SessionRecovery.RouteReused.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false, routeProbe: { _, _, _ in }
        )
        app.endpoint = "https://recovery.invalid"
        app.token = UUID().uuidString
        let endpoint = "http://localhost:49281"
        app.setTailcatExperimentModeEnabled(true)
        defer { app.setTailcatExperimentModeEnabled(false) }
        app.setTailcatExperimentEndpoint(endpoint)
        app.connectionStatus = .failed("timeout")
        let project = AgentProject(id: "project", name: "Fixture", path: "/fixture")
        let client = MockSessionStoreClient(projects: [project], sessions: [])
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
            clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.loadedWorkspaceCatalogScope = app.activeHostScope
        store.projects = [project]
        store.selectedProjectID = project.id
        let coordinator = SessionConnectionAutoRecovery()
        var reloaded = false
        let recovered = await coordinator.performManualRetry(
            appStore: app, sessionStore: store, tailcatController: nil,
            refreshActiveWorkspace: {
                XCTAssertTrue(app.hasVerifiedActiveTailcatRoute)
                reloaded = true
                // 模拟等待宽屏目录期间切网重建代理，恰好分配到相同端口。
                app.setTailcatExperimentEndpoint(nil)
                app.setTailcatExperimentEndpoint(endpoint)
            }
        )
        XCTAssertTrue(reloaded)
        XCTAssertFalse(app.hasVerifiedActiveTailcatRoute)
        XCTAssertFalse(recovered, "旧线路预检成功不能冒充新线路已恢复")
        XCTAssertTrue(client.requestedWorkspaceIDs.isEmpty, "重建后须等待新握手才能继续补刷")
        let retried = await coordinator.performManualRetry(
            appStore: app, sessionStore: store, tailcatController: nil
        )
        XCTAssertTrue(retried)
        XCTAssertTrue(app.hasVerifiedActiveTailcatRoute)
        XCTAssertTrue(client.requestedWorkspaceIDs.contains(project.id))
    }

    func testHostRetryKeepsIdenticalCallbackThroughSelectedProjectRefresh() async throws {
        let suite = "SessionRecovery.IdenticalCallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = AsyncStepGate()
        let app = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false, routeProbe: { _, _, _ in await gate.wait() }
        )
        app.endpoint = "https://recovery.example.invalid"
        app.token = UUID().uuidString
        app.connectionStatus = .failed("timeout")
        let project = AgentProject(id: "project", name: "Fixture", path: "/fixture")
        let client = MockSessionStoreClient(projects: [project], sessions: [])
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
            clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.loadedWorkspaceCatalogScope = app.activeHostScope
        store.projects = [project]
        store.selectedProjectID = project.id
        store.setErrorMessage("timeout")
        let retry = Task { @MainActor in
            await SessionConnectionAutoRecovery().performManualRetry(
                appStore: app, sessionStore: store, tailcatController: nil
            )
        }
        await gate.waitUntilEntered()
        store.setErrorMessage("timeout")
        await gate.release()
        let recovered = await retry.value
        XCTAssertTrue(recovered)
        XCTAssertTrue(client.requestedWorkspaceIDs.contains(project.id))
        XCTAssertEqual(store.errorMessage, "timeout", "相同来源和相同文案的第二次写入仍属于新操作")
    }

    func testARejectionDuringWorkspaceAvailabilityCheckSurvivesRecovery() async throws {
        enum Refresh { case initial, network, manual }
        for entry in [Refresh.initial, .network, .manual] {
            let suite = "SessionRecovery.Recheck.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let app = AppStore(
                defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
                prefersLocalConnection: false, routeProbe: { _, _, _ in }
            )
            app.endpoint = "https://recovery.invalid"
            app.token = UUID().uuidString
            let project = AgentProject(id: "project", name: "Fixture", path: "/fixture")
            let session = makeSession(id: "selected", project: project)
            let workspace = AgentWorkspace(project: project)
            let checking = expectation(description: "列表失败后复核工作区")
            let availability = AsyncStepGate()
            let client = MockSessionStoreClient(
                projects: [project], sessions: [session],
                workspaceSessionsError: [project.id: URLError(.timedOut)],
                resolveWorkspaceHandler: { _ in
                    checking.fulfill()
                    await availability.wait()
                    return workspace
                }
            )
            let socket = MockWebSocketClient()
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
                clientFactory: { client }, webSocketFactory: { socket },
                networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            defer { store.disconnectWebSocket() }
            store.projects = [project]
            store.rememberWorkspace(workspace)
            store.loadedWorkspaceCatalogScope = app.activeHostScope
            store.lastSessionLibraryIndexRefreshAt = store.sessionListNow()
            store.sessions = [session]
            store.selectedProjectID = project.id
            store.selectedSessionID = session.id
            store.connectWebSocket(session, allowNonRunning: true)
            let selection = store.currentSelectionLease()
            let refresh = Task { @MainActor in
                switch entry {
                case .initial:
                    _ = await store.refreshAll(autoAttach: true)
                case .network:
                    await store.refreshSelectedProjectSessions(showLoading: false)
                case .manual:
                    _ = await SessionConnectionAutoRecovery().performManualRetry(
                        appStore: app, sessionStore: store, tailcatController: nil
                    )
                }
            }
            await fulfillment(of: [checking], timeout: 3)
            let policy = "-32080: gateway policy rejected thread/resume"
            socket.emitStatus(.failed(policy))
            await waitUntilCondition { store.errorPresentation?.category == .policyRejected }
            let rejection = store.errorPresentation
            await availability.release()
            await refresh.value
            XCTAssertEqual(rejection?.category, .policyRejected)
            XCTAssertEqual(store.errorPresentation, rejection, "复核结束时须重新判断拒绝状态 \(entry)")
            XCTAssertTrue(store.isSelectionLeaseCurrent(selection))
            XCTAssertEqual(store.webSocketStatus, .failed(policy))
            XCTAssertEqual(socket.connectedSessionIDs, [session.id])
        }
    }

    func testAutomaticRecoveryStopsWhenSelectedSessionRejectsDuringCatalogLoad() async throws {
        let suite = "SessionRecovery.AutoPolicy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = AsyncStepGate()
        let app = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false, routeProbe: { _, _, _ in }
        )
        app.endpoint = "https://recovery.example.invalid"
        app.token = UUID().uuidString
        app.connectionStatus = .failed("timeout")
        let project = AgentProject(id: "project", name: "Fixture", path: "/fixture")
        let session = makeSession(id: "selected", project: project)
        let client = MockSessionStoreClient(projects: [project], sessions: [session], projectsHandler: {
            await gate.wait()
            return [project]
        })
        let socket = MockWebSocketClient()
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults), clientFactory: { client },
            webSocketFactory: { socket }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        defer { store.disconnectWebSocket() }
        store.projects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id
        store.connectWebSocket(session, allowNonRunning: true)
        let coordinator = SessionConnectionAutoRecovery(backoffDelays: [.seconds(1)], sleep: { _ in })
        func input() -> SessionConnectionAutoRecoveryInput {
            .make(isSceneActive: true, appStore: app, sessionStore: store, tailcatController: nil)
        }
        coordinator.reconcile(input: input(), currentInput: { input() }) {
            await SessionConnectionAutoRecovery.performUnifiedRecovery(
                mode: .automatic, automaticCoordinator: coordinator,
                appStore: app, sessionStore: store, tailcatController: nil
            )
        }
        await gate.waitUntilEntered()
        XCTAssertTrue(app.connectionStatus.isConnected)
        socket.emitStatus(.failed("-32080: gateway policy rejected thread/resume"))
        await waitUntilCondition { input().isPolicyRejected }
        XCTAssertTrue(input().isPolicyRejected)
        // 目录先于下一次 SwiftUI onChange 返回，自动恢复仍需自行识别新终态。
        await gate.release()
        await waitUntilCondition { !coordinator.isScheduled }
        XCTAssertFalse(coordinator.isScheduled)
        XCTAssertTrue(client.requestedWorkspaceIDs.isEmpty)
        XCTAssertEqual(coordinator.lastAutoRecoverySuccessRevision, 0)
        XCTAssertEqual(store.errorPresentation?.category, .policyRejected)
    }

    func testHostRetryKeepsWriterConflictArrivingWhileCatalogLoads() async throws {
        let suite = "SessionRecovery.WriterDuringCatalog.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = AsyncStepGate()
        let app = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false, routeProbe: { _, _, _ in }
        )
        app.endpoint = "https://recovery.example.invalid"
        app.token = UUID().uuidString
        app.connectionStatus = .failed("timeout")
        let client = MockSessionStoreClient(projects: [], sessions: [], projectsHandler: {
            await gate.wait()
            return []
        })
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
            clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        store.setErrorMessage("timeout", origin: .connectionProbe)
        let retry = Task { @MainActor in
            await SessionConnectionAutoRecovery().performManualRetry(
                appStore: app, sessionStore: store, tailcatController: nil
            )
        }
        await gate.waitUntilEntered()
        XCTAssertNil(store.errorMessage, "已恢复的主机错误应在补目录前清掉")
        store.setErrorMessage(L10n.text("ui.codex_active_writer_conflict"), origin: .writerConflict)
        await gate.release()
        let recovered = await retry.value
        XCTAssertTrue(recovered)
        XCTAssertEqual(store.loadedWorkspaceCatalogScope, app.activeHostScope)
        XCTAssertEqual(store.errorMessageOrigin, .writerConflict)
    }

    func testOlderVisiblePollCannotEraseAnIdenticalErrorReceivedDuringManualRetry() async throws {
        for recheck in [false, true] {
            let suite = "SessionRecovery.Poll.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let probing = expectation(description: "手动预检正在等待")
            let handshake = AsyncStepGate()
            let app = AppStore(
                defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
                prefersLocalConnection: false, routeProbe: { _, _, _ in
                    probing.fulfill()
                    await handshake.wait()
                }
            )
            app.endpoint = "https://recovery.invalid"
            app.token = UUID().uuidString
            app.connectionStatus = .failed("timeout")
            let project = AgentProject(id: "project", name: "Fixture", path: "/fixture")
            let waiting = expectation(description: "旧轮询或其目录复核正在等待")
            let page = AsyncStepGate()
            let client = MockSessionStoreClient(
                projects: [project], sessions: [],
                resolveWorkspaceHandler: { _ in
                    waiting.fulfill()
                    await page.wait()
                    return AgentWorkspace(project: project)
                }
            )
            client.workspacePageHandler = { _, _ in
                if recheck { throw URLError(.timedOut) }
                waiting.fulfill()
                await page.wait()
                return SessionsPage(sessions: [])
            }
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
                clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
            )
            store.loadedWorkspaceCatalogScope = app.activeHostScope
            store.projects = [project]
            store.selectedProjectID = project.id
            store.setErrorMessage("timeout")
            let poll = Task { @MainActor in
                await store.refreshSessions(forProjectID: project.id, showLoading: false, isBackgroundPoll: true)
            }
            await fulfillment(of: [waiting], timeout: 3)
            let retry = Task { @MainActor in
                await SessionConnectionAutoRecovery().performManualRetry(
                    appStore: app, sessionStore: store, tailcatController: nil
                )
            }
            await fulfillment(of: [probing], timeout: 3)
            store.setErrorMessage("timeout")
            let revision = store.errorMessageRevision
            await page.release()
            await poll.value
            XCTAssertEqual(store.errorMessage, "timeout", "旧轮询成功不能清除新错误")
            XCTAssertEqual(store.errorMessageRevision, revision, "目录复核返回后不能覆盖新错误")
            client.workspacePageHandler = nil
            await handshake.release()
            let recovered = await retry.value
            XCTAssertTrue(recovered)
            XCTAssertEqual(store.errorMessage, "timeout")
            XCTAssertEqual(store.errorMessageRevision, revision)
        }
    }

    func testSuccessfulManualAndSilentRecoveryClearsStaleSessionStoreErrorMessage() async throws {
        // 1) 手动重试：selectedProjectID == nil 且 loadedWorkspaceCatalogScope 已匹配（全部会话 / 宽屏空选择路径）
        do {
            let suiteName = "StaleErrorManual.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let appStore = AppStore(
                defaults: defaults,
                tokenStore: TokenStore(keychain: TestKeychainOperations()),
                prefersLocalConnection: false,
                routeProbe: { _, _, _ in }
            )
            appStore.endpoint = "http://100.64.0.10:8787"
            appStore.token = "valid-token"
            appStore.connectionStatus = .failed("request timed out")

            let sessionStore = SessionStore(
                appStore: appStore,
                conversationStore: ConversationStore(),
                logStore: LogStore(),
                recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
                clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
            )
            sessionStore.loadedWorkspaceCatalogScope = appStore.activeHostScope
            sessionStore.selectedProjectID = nil
            sessionStore.setErrorMessage("请求超时。")
            XCTAssertNotNil(sessionStore.errorMessage)

            let coordinator = SessionConnectionAutoRecovery()
            let recovered = await coordinator.performManualRetry(
                appStore: appStore,
                sessionStore: sessionStore,
                tailcatController: nil
            )

            XCTAssertTrue(recovered)
            XCTAssertTrue(appStore.connectionStatus.isConnected)
            XCTAssertNil(sessionStore.errorMessage, "手动恢复成功后不得残留恢复前的陈旧 errorMessage")
        }

        // 2) 静默自动恢复：有可见会话 + needsWorkspaceCatalog == true（走 refreshWorkspaceCatalog 分支）
        do {
            let suiteName = "StaleErrorSilent.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let project = AgentProject(id: "proj-stale", name: "demo", path: "/Users/demo/demo")
            let cached = makeSession(id: "sess-stale", project: project)
            let appStore = AppStore(
                defaults: defaults,
                tokenStore: TokenStore(keychain: TestKeychainOperations()),
                prefersLocalConnection: false,
                routeProbe: { _, _, _ in }
            )
            appStore.endpoint = "http://100.64.0.10:8787"
            appStore.token = "valid-token"
            appStore.connectionStatus = .failed("request timed out")

            let sessionStore = SessionStore(
                appStore: appStore,
                conversationStore: ConversationStore(),
                logStore: LogStore(),
                recentWorkspaceStore: makeRecentWorkspaceStore(workspaces: [AgentWorkspace(project: project)], endpoint: appStore.endpoint),
                clientFactory: { MockSessionStoreClient(projects: [project], sessions: [cached]) }
            )
            sessionStore.sessions = [cached]
            sessionStore.selectedProjectID = nil
            sessionStore.loadedWorkspaceCatalogScope = nil
            sessionStore.setErrorMessage("请求超时。")
            XCTAssertNotNil(sessionStore.errorMessage)

            let coordinator = SessionConnectionAutoRecovery(backoffDelays: [.seconds(1)], sleep: { _ in })
            let scope = appStore.activeHostScope
            let failed = makeAutoRecoveryInput(hostScope: scope, connectionStatus: appStore.connectionStatus)
            var refreshed = false
            coordinator.reconcile(input: failed, currentInput: { failed }) {
                await SessionConnectionAutoRecovery.performUnifiedRecovery(
                    mode: .automatic,
                    automaticCoordinator: coordinator,
                    appStore: appStore,
                    sessionStore: sessionStore,
                    tailcatController: nil,
                    refreshActiveWorkspace: {
                        // 生命周期在列表刷新期间收到预检发布的 .connected 事件。
                        let connected = self.makeAutoRecoveryInput(
                            hostScope: scope, connectionStatus: appStore.connectionStatus
                        )
                        XCTAssertTrue(connected.isEffectivelyConnected)
                        coordinator.reconcile(input: connected, currentInput: { connected }, attemptRecovery: { false })
                        refreshed = !Task.isCancelled
                    }
                )
            }
            await waitUntilCondition { !coordinator.isScheduled }
            XCTAssertTrue(refreshed)
            XCTAssertEqual(coordinator.lastAutoRecoverySuccessRevision, 1)
            XCTAssertTrue(appStore.connectionStatus.isConnected)
            XCTAssertNil(sessionStore.errorMessage, "静默自动恢复成功后不得残留恢复前的陈旧 errorMessage")
        }
    }

    func testSilentAutomaticRecoveryDoesNotTriggerFullPageWarmUpOrLoadingWhenSessionsVisible() async throws {
        let suiteName = "SilentAutoRecoveryVisibleSessions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let project = AgentProject(id: "proj-visible", name: "demo", path: "/Users/demo/demo")
        let existing = makeSession(id: "sess-cached", project: project)
        let probeGate = AsyncStepGate()
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false,
            routeProbe: { _, _, _ in
                await probeGate.wait()
            }
        )
        appStore.endpoint = "http://100.64.0.10:8787"
        appStore.token = "valid-token"
        appStore.connectionStatus = .failed("request timed out")

        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [existing],
            workspacePages: [project.id: SessionsPage(sessions: [existing])]
        )
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: makeRecentWorkspaceStore(workspaces: [AgentWorkspace(project: project)], endpoint: appStore.endpoint),
            clientFactory: { client }
        )
        sessionStore.projects = [project]
        sessionStore.recentWorkspaces = [AgentWorkspace(project: project)]
        sessionStore.sidebarProjects = [project]
        sessionStore.sessions = [existing]

        let recoveryTask = Task { @MainActor in
            await SessionConnectionAutoRecovery.performUnifiedRecovery(
                mode: .automatic,
                appStore: appStore,
                sessionStore: sessionStore,
                tailcatController: nil
            )
        }

        await probeGate.waitUntilEntered()
        XCTAssertFalse(sessionStore.isEstablishingConnection, "静默自动恢复不应开启全屏预热过渡")
        XCTAssertFalse(sessionStore.isLoading, "有可见会话时静默自动恢复不应触发整页 loading")
        let presentationDuringProbe = SessionListPresentationState.resolve(
            hasVisibleSessions: !sessionStore.sessions.isEmpty,
            hasOpenedWorkspace: true,
            isLoading: sessionStore.isLoading,
            isSearching: false,
            isFiltering: false,
            isNetworkUnavailable: false,
            errorMessage: nil,
            connectionStatus: appStore.connectionStatus,
            hasLoadedWorkspaceCatalog: false,
            isEstablishingConnection: sessionStore.isEstablishingConnection
        )
        XCTAssertEqual(presentationDuringProbe, .content)
        await probeGate.release()

        let succeeded = await recoveryTask.value
        XCTAssertTrue(succeeded)
        XCTAssertTrue(appStore.connectionStatus.isConnected)
        XCTAssertFalse(sessionStore.isEstablishingConnection)
        XCTAssertFalse(sessionStore.isLoading)
    }

    func testDiagnosisAndReconnectBannerViewsRenderCleanlyAndKeepSettingsIdentifiers() throws {
        let suiteName = "RecoveryViewRender.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let themeStore = ThemeStore(defaults: defaults)
        let tokens = themeStore.tokens(for: .light)

        let diagnosis = try XCTUnwrap(
            SessionListFailureDiagnosisResolver.resolve(
                rawMessage: "relay_unreachable: timeout",
                route: .managedTailcat,
                activeTermination: nil,
                requiresRePairing: false,
                tailcatExperimentEnabled: true,
                hasActiveMimiEntitlement: true,
                latestTailcatFailure: TailcatConnectionFailure(
                    id: UUID(),
                    occurredAt: Date(),
                    stage: .tunnelStart,
                    reason: .timeout,
                    network: .wifi,
                    cause: .relayUnreachable,
                    vpnOrProxyActive: true
                ),
                networkEnvironment: TailcatNetworkEnvironment(kind: .wifi, vpnOrProxyActive: true)
            )
        )

        // 设置页默认调用口径与无障碍标识必须保持不变。
        let settingsView = ConnectionFailureDiagnosisView(diagnosis: diagnosis, tokens: tokens)
        XCTAssertEqual(settingsView.summaryAccessibilityIdentifier, "settings.connection.error")
        XCTAssertEqual(settingsView.stepsAccessibilityIdentifier, "settings.connection.diagnosisSteps")

        let compactDiagnosisView = ConnectionFailureDiagnosisView(
            diagnosis: diagnosis,
            tokens: tokens,
            style: .centeredCompact,
            summaryAccessibilityIdentifier: "sessions.empty.diagnosisSummary",
            stepsAccessibilityIdentifier: "sessions.empty.diagnosisSteps"
        )
        let banner = try XCTUnwrap(
            SessionListReconnectBannerState.resolve(
                presentationState: .content,
                hasNoConfiguredHost: false,
                isEstablishingConnection: false,
                connectionStatus: .failed("relay_unreachable"),
                isMissingTailcatEndpoint: false,
                isNetworkUnavailable: false,
                appTermination: nil,
                sessionTermination: nil,
                requiresRePairing: false,
                sessionErrorCategory: nil,
                latestTailcatFailure: nil,
                networkEnvironment: TailcatNetworkEnvironment(kind: .wifi, vpnOrProxyActive: true)
            )
        )
        let bannerView = SessionListReconnectBannerView(
            banner: banner,
            tokens: tokens,
            onRetry: {},
            onOpenConnection: {}
        )

        for width in [CGFloat(375), CGFloat(1024)] {
            let diagImage = ImageRenderer(
                content: compactDiagnosisView
                    .environmentObject(themeStore)
                    .frame(width: width)
            ).uiImage
            let diagnosis = XCTAttachment(image: try XCTUnwrap(diagImage))
            diagnosis.name = "recovery-diagnosis-\(Int(width))"
            diagnosis.lifetime = .keepAlways
            add(diagnosis)

            let bannerImage = ImageRenderer(
                content: bannerView
                    .environmentObject(themeStore)
                    .frame(width: width)
            ).uiImage
            let reconnect = XCTAttachment(image: try XCTUnwrap(bannerImage))
            reconnect.name = "recovery-banner-\(Int(width))"
            reconnect.lifetime = .keepAlways
            add(reconnect)
        }
    }

    // MARK: - Helpers

    private func makeAutoRecoveryInput(
        hostScope: HostScope,
        isSceneActive: Bool = true,
        isConfigured: Bool = true,
        hasNoConfiguredHost: Bool = false,
        isCredentialMemorySuspended: Bool = false,
        isAppInBackground: Bool = false,
        isNetworkUnavailable: Bool = false,
        connectionStatus: ConnectionStatus = .failed("request timed out"),
        isMissingTailcatEndpoint: Bool = false,
        isEstablishingConnection: Bool = false,
        isConnectionChangeInProgress: Bool = false,
        hasConnectionTermination: Bool = false,
        requiresRePairing: Bool = false,
        isPolicyRejected: Bool = false,
        isAuthenticationRejected: Bool = false
    ) -> SessionConnectionAutoRecoveryInput {
        SessionConnectionAutoRecoveryInput(
            isSceneActive: isSceneActive,
            isConfigured: isConfigured,
            hasNoConfiguredHost: hasNoConfiguredHost,
            isCredentialMemorySuspended: isCredentialMemorySuspended,
            isAppInBackground: isAppInBackground,
            isNetworkUnavailable: isNetworkUnavailable,
            connectionStatus: connectionStatus,
            isMissingTailcatEndpoint: isMissingTailcatEndpoint,
            isEstablishingConnection: isEstablishingConnection,
            isConnectionChangeInProgress: isConnectionChangeInProgress,
            hasConnectionTermination: hasConnectionTermination,
            requiresRePairing: requiresRePairing,
            isPolicyRejected: isPolicyRejected,
            isAuthenticationRejected: isAuthenticationRejected,
            hostScope: hostScope
        )
    }

    private func makeSession(id: String, project: AgentProject) -> AgentSession {
        AgentSession(
            id: id,
            projectID: project.id,
            project: project.name,
            dir: project.path,
            title: "Session \(id)",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            resumeID: id,
            createdAt: Date(),
            updatedAt: Date()
        )
    }

    private func waitUntilCondition(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = ContinuousClock.now + .nanoseconds(Int64(timeoutNanoseconds))
        while !condition() && ContinuousClock.now < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

@MainActor
extension TailcatExperimentRoutingTests {
    func testSessionRecoveryResumesSuspendedSocketWithoutNetworkPathChange() async throws {
        URLProtocol.registerClass(SessionRecoveryHealthProtocol.self)
        defer { URLProtocol.unregisterClass(SessionRecoveryHealthProtocol.self) }
        for mode in [SessionConnectionRecoveryMode.automatic, .manual] {
            let previousEndpoint = "https://session-recovery.invalid:9443"
            let endpoint = "https://session-recovery.invalid"
            let fixture = try makeControllerFixture(
                startResults: [.success(previousEndpoint), .failure(.relayUnreachable), .success(endpoint)],
                localEndpointProbe: { $0 == endpoint }, managedProfile: true
            )
            defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
            let app = fixture.store
            let controller = fixture.controller
            defer { app.setTailcatExperimentModeEnabled(false) }
            let ready = await controller.recoverRouteFromForeground(
                appStore: app, refreshPathDiagnosticAfterPreparation: false
            )
            XCTAssertTrue(ready)
            let project = makeProject(id: "recovery")
            let running = makeSession(
                id: "running", projectID: project.id, title: "Running", status: "running", source: "codex"
            )
            let client = MockSessionStoreClient(projects: [project], sessions: [running], messagesResult: [])
            let socket = MockWebSocketClient()
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                tailcatExperimentController: controller, clientFactory: { client }, webSocketFactory: { socket },
                networkPathStatusSource: TestNetworkPathStatusSource(initialStatus: .satisfied)
            )
            defer { store.disconnectWebSocket() }
            store.selectedProjectID = project.id
            await store.refreshAll()
            store.takeOverSession(running)
            await store.selectSession(running)
            socket.emitStatus(.connected)
            try await waitForWebSocketStatus(.connected, store: store)
            XCTAssertEqual(socket.connectedSessionIDs, [running.id])
            XCTAssertEqual(store.loadedWorkspaceCatalogScope, app.activeHostScope)

            store.suspendForBackground()
            app.suspendCredentialsForBackground()
            try await app.restoreCredentialsForForeground()
            let path = store.networkPathGeneration
            let restored = await controller.recoverRouteFromForeground(appStore: app)
            XCTAssertFalse(restored)
            XCTAssertNil(app.tailcatExperimentEndpoint)
            app.connectionStatus = .failed("relay_unreachable")
            await store.resumeFromForeground(failedTailcatPathGeneration: path)
            XCTAssertNil(store.networkRecoveryTask)
            XCTAssertEqual(store.networkSuspendedSessionID, running.id)
            let historyReads = client.requestedMessageSessionIDs.count

            let recovered = await SessionConnectionAutoRecovery.performUnifiedRecovery(
                mode: mode, appStore: app, sessionStore: store, tailcatController: controller
            )
            XCTAssertTrue(recovered, "\(mode)")
            XCTAssertEqual(store.networkPathGeneration, path)
            XCTAssertEqual(app.tailcatExperimentEndpoint, endpoint)
            XCTAssertGreaterThan(client.requestedMessageSessionIDs.count, historyReads, "\(mode)")
            XCTAssertNil(store.networkSuspendedSessionID, "\(mode)")
            XCTAssertEqual(socket.connectedSessionIDs, [running.id, running.id], "\(mode)")
            XCTAssertEqual(store.connectedSessionID, running.id, "\(mode)")

            // 重试按钮的迟到点击只能刷新列表，不能再次消费同一条挂起订阅。
            let resumedReads = client.requestedMessageSessionIDs.count
            let repeated = await SessionConnectionAutoRecovery().performManualRetry(
                appStore: app, sessionStore: store, tailcatController: controller
            )
            XCTAssertTrue(repeated)
            XCTAssertEqual(client.requestedMessageSessionIDs.count, resumedReads)
            XCTAssertEqual(socket.connectedSessionIDs, [running.id, running.id])
        }
    }

    func testSessionRecoveryWaitsForAddComputerPairingToFinish() async throws {
        // 所有启动都停在模拟隧道层，确保配对不会进入领票请求。
        let fixture = try makeControllerFixture(
            startResults: [.failure(.startFailed), .failure(.startFailed), .failure(.startFailed)],
            blockedStartCall: 1, managedProfile: true
        )
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suiteName) }
        let app = fixture.store
        app.connectionStatus = .failed("timeout")
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: fixture.controller,
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) },
            networkPathStatusSource: TestNetworkPathStatusSource(initialStatus: .satisfied)
        )
        let coordinator = SessionConnectionAutoRecovery()
        func input() -> SessionConnectionAutoRecoveryInput {
            .make(isSceneActive: true, appStore: app, sessionStore: store, tailcatController: fixture.controller)
        }
        XCTAssertTrue(input().canScheduleAutoRecovery)
        let url = try XCTUnwrap(URL(string: Self.freeTailcatPairingURL))
        let pairing = Task { try await store.addConnectionProfile(pairingURL: url, displayName: "New Mac") }
        await fixture.runtime.waitForBlockedStart()
        XCTAssertNotNil(store.inFlightConnectionChangeGeneration)
        XCTAssertFalse(input().canScheduleAutoRecovery, "添加电脑占用隧道时必须暂停自动恢复")
        _ = await coordinator.performManualRetry(appStore: app, sessionStore: store, tailcatController: fixture.controller)
        let startsDuringPairing = await fixture.runtime.startCallCount()
        XCTAssertEqual(startsDuringPairing, 1, "手动重试不得并发重建原电脑隧道")

        await fixture.runtime.releaseBlockedStart()
        await XCTAssertThrowsErrorAsync(try await pairing.value) { error in
            XCTAssertEqual(error as? TailcatPairingError, .pairNodeUnreachable(managed: false))
        }
        XCTAssertNil(store.inFlightConnectionChangeGeneration)
        XCTAssertTrue(input().canScheduleAutoRecovery)
        _ = await coordinator.performManualRetry(appStore: app, sessionStore: store, tailcatController: fixture.controller)
        let startsAfterPairing = await fixture.runtime.startCallCount()
        XCTAssertEqual(startsAfterPairing, startsDuringPairing + 1, "配对结束后原电脑可以再次重试")
    }
}

/// 控制器会在建好隧道后从共享会话探测健康状态，只接管本测试的模拟地址。
private final class SessionRecoveryHealthProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "session-recovery.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.path == "/healthz",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"ok":true,"version":"test"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private actor AsyncStepGate {
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        entered = true
        enteredWaiters.forEach { $0.resume() }
        enteredWaiters = []
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters = []
    }
}

private actor CancellableSleepGate {
    private var sleeping = false
    private var cancelled = false
    private var sleepContinuation: CheckedContinuation<Void, Error>?
    private var sleepingWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancelledWaiters: [CheckedContinuation<Bool, Never>] = []

    func reset() {
        sleeping = false
        cancelled = false
        sleepContinuation = nil
        sleepingWaiters = []
        cancelledWaiters = []
    }

    func sleep() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.sleepContinuation = continuation
                self.sleeping = true
                self.sleepingWaiters.forEach { $0.resume() }
                self.sleepingWaiters = []
            }
        } onCancel: {
            Task { await self.markCancelled() }
        }
    }

    private func markCancelled() {
        cancelled = true
        sleepContinuation?.resume(throwing: CancellationError())
        sleepContinuation = nil
        cancelledWaiters.forEach { $0.resume(returning: true) }
        cancelledWaiters = []
    }

    func waitUntilSleeping() async {
        if sleeping { return }
        await withCheckedContinuation { continuation in
            sleepingWaiters.append(continuation)
        }
    }

    func waitUntilCancelled() async -> Bool {
        if cancelled { return true }
        return await withCheckedContinuation { continuation in
            cancelledWaiters.append(continuation)
        }
    }
}
