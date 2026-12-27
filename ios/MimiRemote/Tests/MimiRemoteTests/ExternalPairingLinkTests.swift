import Security
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

/// 系统相机扫码等外部配对链接由 App 层配对。还没有任何电脑时，首次配对页不读全局
/// `lastError`，只能靠 `pairingLinkAttempt` 看到进度和失败原因（#728）。
@MainActor
final class ExternalPairingLinkTests: XCTestCase {
    private static let expiredTicketLink = URL(
        string: "mimiremote://pair?endpoint=http%3A%2F%2F100.64.0.1%3A8787"
            + "&issued_at=2020-01-01T00%3A00%3A00Z&expires_at=2020-01-01T00%3A10%3A00Z&pair_sig=test-signature"
    )!
    private static let tokenLink = URL(
        string: "mimiremote://pair?endpoint=http%3A%2F%2F100.64.0.1%3A8787&token=test-token"
    )!

    func testFirstConnectionFailurePublishesReasonForFirstConnectionPage() async throws {
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in })

        await store.openPairingLink(Self.expiredTicketLink)

        let expected = PairingLinkError.expired.localizedDescription
        XCTAssertEqual(store.pairingLinkAttempt, .failed(expected), "首次配对页要拿到原始原因，再按本页规则友好化")
        XCTAssertEqual(appStore.lastError, expected, "全局错误照旧记录，已有电脑的页面还在读它")
    }

    func testFirstConnectionReportsConnectingUntilPreparationFails() async throws {
        let gate = RouteProbeGate()
        let (store, _) = makeStores(routeProbe: { _, _, _ in try await gate.wait() })

        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }
        XCTAssertEqual(store.pairingLinkAttempt, .connecting, "验证进行中，首次配对页要能禁用按钮并显示正在连接")

        gate.fail(URLError(.cannotConnectToHost))
        await opening.value

        guard case .failed = store.pairingLinkAttempt else {
            return XCTFail("验证失败后必须交出失败原因，而不是停在连接中：\(store.pairingLinkAttempt)")
        }
    }

    func testFirstConnectionSuccessReturnsToIdle() async throws {
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in })

        await store.openPairingLink(Self.tokenLink)

        XCTAssertEqual(store.pairingLinkAttempt, .idle)
        XCTAssertEqual(appStore.connectionProfiles.count, 1)
    }

    func testCancelledPairingLinkRestoresPriorStateWithoutReportingFailure() async throws {
        let gate = RouteProbeGate()
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in try await gate.wait() })

        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }
        XCTAssertEqual(store.pairingLinkAttempt, .connecting)

        opening.cancel()
        gate.fail(CancellationError())
        await opening.value

        XCTAssertEqual(appStore.connectionStatus, .idle)
        XCTAssertNil(appStore.lastError)
        XCTAssertEqual(store.pairingLinkAttempt, .idle)
        XCTAssertNil(store.lastPairingLinkRoute)
        XCTAssertTrue(appStore.connectionProfiles.isEmpty)
    }

    func testQRCodeScannerCancellationPausesCameraUntilUserContinues() {
        var phase = QRCodeScannerSubmissionPhase.ready

        XCTAssertTrue(phase.begin(from: .camera))
        XCTAssertEqual(phase, .verifying)
        phase.resumeScanning()
        XCTAssertEqual(phase, .verifying, "Retrying while a verification is pending must not retire it")
        XCTAssertFalse(phase.begin(from: .camera))
        XCTAssertFalse(phase.begin(from: .pastedLink))

        phase.finish(with: .cancelled)
        XCTAssertEqual(phase, .awaitingResumption)
        XCTAssertFalse(phase.begin(from: .camera), "A code still in the viewfinder cannot retry itself")
        XCTAssertEqual(phase, .awaitingResumption)

        phase.resumeScanning()
        XCTAssertTrue(phase.begin(from: .camera))
        phase.finish(with: .accepted("Connected"))
        XCTAssertEqual(phase, .ready)
    }

    func testQRCodeScannerCanExplicitlyPasteAgainAfterVerificationCancellation() {
        var phase = QRCodeScannerSubmissionPhase.ready

        XCTAssertTrue(phase.begin(from: .pastedLink))
        phase.finish(with: .cancelled)
        XCTAssertEqual(phase, .awaitingResumption)
        XCTAssertFalse(phase.begin(from: .camera))

        XCTAssertTrue(phase.begin(from: .pastedLink), "The user can choose to paste again without opening the camera")
        XCTAssertEqual(phase, .verifying)
        phase.finish(with: .rejected("Expired"))
        XCTAssertEqual(phase, .ready)
    }

    func testManualConnectionSubmissionKeepsDraftOnCancellationAndShowsRealFailure() async throws {
        var probeGate = RouteProbeGate()
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in try await probeGate.wait() })
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://saved.example", token: "saved-fixture-code"
        ))
        appStore.markLiveConnectionEstablished()
        let savedProfile = try XCTUnwrap(appStore.activeConnectionProfile)
        let savedStatus = appStore.connectionStatus
        let draft = ConnectionSettingsDraft()
        draft.reloadIfConnectionChanged(profileID: savedProfile.id, endpoint: appStore.endpoint, token: appStore.token)
        draft.isAddingConnectionProfile = true
        draft.isShowingAdvancedManualConnection = true
        draft.endpoint = "https://candidate.example"
        draft.token = "candidate-fixture-code"

        let suiteName = "ManualConnectionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tailcat = TailcatExperimentController(
            appStore: appStore, defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations())
        )
        let entitlements = ManagedConnectionEntitlementStore(
            storeKit: StoreKitFake(), entitlementAPI: EntitlementAPIFake(result: .failure(CancellationError()))
        )
        let page = NavigationStack {
            VStack {
                InitialConnectionSettingsSections(
                    qrScannerPresentation: ConnectionQRCodeScannerPresentation(), draft: draft,
                    transientPreferences: SettingsTransientPreferences(), mode: .addComputer,
                    onRequestProfileRename: { _ in }, probesRouteAutomatically: false
                )
            }
        }
        .environmentObject(appStore)
        .environmentObject(store)
        .environmentObject(ThemeStore(defaults: defaults))
        .environmentObject(tailcat)
        .environmentObject(entitlements)
        .environment(\.accessibilityEnabled, true)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 960, height: 1100)
        window.rootViewController = UIHostingController(rootView: page)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        let outcomes: [(error: Error, showsFailure: Bool)] = [
            (CodexAppServerConnectionError.transport(URLError(.cancelled)), false),
            (AgentAPIError.server(status: 500, message: "Server failure fixture"), true)
        ]
        for outcome in outcomes {
            let gate = RouteProbeGate()
            probeGate = gate
            defer { gate.fail(CancellationError()) }
            let label = L10n.text("ui.add_and_connect")
            try await waitUntil {
                window.layoutIfNeeded()
                return self.accessibleButton(label, in: window) != nil
            }
            XCTAssertTrue(draft.isShowingAdvancedManualConnection)
            let button = try XCTUnwrap(accessibleButton(label, in: window))
            XCTAssertTrue(button.accessibilityActivate())
            try await waitUntil { gate.isWaiting }
            XCTAssertTrue(draft.isSavingConnection)

            gate.fail(outcome.error)
            try await waitUntil { !draft.isSavingConnection }

            XCTAssertEqual(draft.addComputerError != nil, outcome.showsFailure)
            XCTAssertEqual(appStore.activeConnectionProfile, savedProfile)
            XCTAssertEqual(appStore.connectionStatus, savedStatus)
            XCTAssertTrue(draft.isShowingAdvancedManualConnection)
            XCTAssertEqual(draft.endpoint, "https://candidate.example")
            XCTAssertEqual(draft.token, "candidate-fixture-code")
        }
    }

    func testSettingsScannerVerificationCancellationKeepsScannerAndSavedProfile() async throws {
        let gate = RouteProbeGate()
        defer { gate.fail(CancellationError()) }
        var shouldHoldProbe = true
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in
            if shouldHoldProbe { try await gate.wait() }
        })
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.30:8787", token: "saved-fixture-token"
        ))
        appStore.markLiveConnectionEstablished()
        let savedProfile = try XCTUnwrap(appStore.activeConnectionProfile)
        let savedStatus = appStore.connectionStatus
        let priorError = "Existing computer feedback"
        appStore.lastError = priorError
        let draft = ConnectionSettingsDraft()
        let scanner = ConnectionQRCodeScannerPresentation(cameraAuthorizationStatus: { .authorized })
        let suiteName = "ExternalPairingLinkTests.Scanner.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tailcat = TailcatExperimentController(
            appStore: appStore, defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations())
        )
        let entitlements = ManagedConnectionEntitlementStore(
            storeKit: StoreKitFake(), entitlementAPI: EntitlementAPIFake(result: .failure(CancellationError()))
        )
        let page = NavigationStack {
            Form {
                InitialConnectionSettingsSections(
                    qrScannerPresentation: scanner, draft: draft,
                    transientPreferences: SettingsTransientPreferences(), mode: .deviceHome,
                    onRequestProfileRename: { _ in }, probesRouteAutomatically: false
                )
            }
        }
        .environmentObject(appStore)
        .environmentObject(store)
        .environmentObject(ThemeStore(defaults: defaults))
        .environmentObject(tailcat)
        .environmentObject(entitlements)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 744, height: 900)
        window.rootViewController = UIHostingController(rootView: page)
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        // The normal repair request installs the same Settings submission callback as the scan button.
        draft.pendingRepairRequest = true
        try await waitUntil { scanner.intent != nil }
        let intent = try XCTUnwrap(scanner.intent)
        XCTAssertEqual(intent, .repairCurrentProfile(expectedProfileID: savedProfile.id))
        XCTAssertTrue(scanner.isCoverPresented)

        // The two scanner inputs pass their string through this installed Settings callback.
        let verification = Task {
            let result = await scanner.submit(Self.tokenLink.absoluteString, intent: intent)
            return (result, Task.isCancelled)
        }
        try await waitUntil { gate.isWaiting }
        XCTAssertTrue(draft.isSavingConnection)
        gate.fail(CancellationError())
        let (cancelled, taskWasCancelled) = await verification.value
        XCTAssertFalse(taskWasCancelled)
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertFalse(draft.isSavingConnection)
        XCTAssertTrue(scanner.isCoverPresented)
        XCTAssertEqual(scanner.intent, intent)
        XCTAssertNil(draft.localError)
        XCTAssertEqual(appStore.connectionProfiles.map(\.id), [savedProfile.id])
        XCTAssertEqual(appStore.activeConnectionProfile?.id, savedProfile.id)
        XCTAssertEqual(appStore.connectionStatus, savedStatus)
        XCTAssertEqual(appStore.lastError, priorError)
        XCTAssertEqual(store.pairingLinkAttempt, .idle)

        let rejection = await scanner.submit(Self.expiredTicketLink.absoluteString, intent: intent)
        guard case .rejected(let rejectionMessage) = rejection else {
            return XCTFail("An expired link must still be rejected")
        }
        XCTAssertEqual(draft.localError, rejectionMessage)
        XCTAssertEqual(appStore.activeConnectionProfile?.id, savedProfile.id)

        shouldHoldProbe = false
        let success = await scanner.submit(Self.tokenLink.absoluteString, intent: intent)
        guard case .accepted = success else { return XCTFail("The explicitly submitted retry must be accepted") }
        try await waitUntil { !draft.isSavingConnection }
        XCTAssertEqual(appStore.connectionProfiles.map(\.id), [savedProfile.id])
        XCTAssertEqual(appStore.activeConnectionProfile?.id, savedProfile.id)
    }

    func testTransportCancellationDoesNotProducePairingFailure() async throws {
        let errors: [Error] = [
            URLError(.cancelled),
            CodexAppServerConnectionError.transport(URLError(.cancelled))
        ]
        for error in errors {
            let (store, appStore) = makeStores(routeProbe: { _, _, _ in throw error })
            await store.openPairingLink(Self.tokenLink)

            XCTAssertEqual(appStore.connectionStatus, .idle)
            XCTAssertNil(appStore.lastError)
            XCTAssertEqual(store.pairingLinkAttempt, .idle)
            XCTAssertNil(store.lastPairingLinkRoute)
            XCTAssertTrue(appStore.connectionProfiles.isEmpty)
        }
    }

    func testExternalPairingSkipsAutomaticProbeOfDisplacedInstallationAtSameAddress() async throws {
        let (store, app, _) = makeIdentityStores()
        var independent = try await saveProfile("c", in: app)
        independent.endpoint = "https://independent.example.invalid"
        app.replaceConnectionProfiles([independent])
        let original = try await saveProfile("a", in: app)
        await store.openPairingLink(try ticketLink(endpoint: original.endpoint))
        let paired = try XCTUnwrap(app.activeConnectionProfile)
        XCTAssertEqual(paired.installationID, "installation-b")
        XCTAssertEqual(paired.endpoint, original.endpoint)
        XCTAssertNotEqual(paired.id, original.id)
        // 当前 B 已知平台，菜单探活只会考虑 A 和 C。C 是正对照，防止整轮跳过导致误绿。
        app.rememberHostPlatform(.apple, profileID: paired.id, expectedRevision: paired.revision)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InactiveHostProbeURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let status = HostStatusStore(session: session)
        status.refreshIfNeeded(appStore: app, sessionStore: store)
        await status.waitForRefreshForTesting()

        XCTAssertEqual(status.status(for: independent).state, .available)
        XCTAssertEqual(status.status(for: original).state, .identityMismatch)
        await XCTAssertThrowsErrorAsync(
            try await LockScreenApprovalRouting.maintenanceClient(profileID: original.id, appStore: app)
        ) { error in
            guard case LockScreenApprovalRoutingError.sourceCredentialUnavailable = error else {
                return XCTFail("同址冲突时后台维护不能构造旧电脑的直连客户端")
            }
        }
        XCTAssertEqual(app.activeConnectionProfileID, paired.id)
        XCTAssertEqual(app.connectionProfiles.first { $0.id == original.id }, original)
        // 主动选择时即使地址一样，也不能把 B 的身份认成 A。
        await XCTAssertThrowsErrorAsync(try await store.switchConnectionProfile(id: original.id)) { _ in }
        XCTAssertEqual(app.activeConnectionProfileID, paired.id)
    }

    func testInactiveProbePreservesIndependentAddressWhenOnlyDNSIsShared() async throws {
        let (_, app, _) = makeIdentityStores()
        var original = try await saveProfile("a", in: app)
        var paired = try await saveProfile("b", in: app)
        original.endpoint = "https://independent.example.invalid"
        original.tailscaleDNSName = "shared.example.ts.net"
        paired.endpoint = "https://SHARED.example.ts.net:443/"
        app.replaceConnectionProfiles([original, paired])
        XCTAssertEqual(original.connectionCandidates.count, 2)
        let descriptor = try await app.hostProbeDescriptor(profileID: original.id)
        XCTAssertEqual(descriptor.endpoints, [original.endpoint])
        let client = try await LockScreenApprovalRouting.maintenanceClient(profileID: original.id, appStore: app)
        XCTAssertEqual(client.endpoint, original.endpoint)
        let active = try await app.hostProbeDescriptor(profileID: paired.id)
        XCTAssertFalse(active.endpoints.isEmpty)
    }

    func testManagedUpgradeDoesNotReleaseVerifiedDirectFallbackForOtherHostProbes() async throws {
        let (store, app, _) = makeIdentityStores()
        let original = try await saveProfile("a", in: app)
        await store.openPairingLink(try ticketLink(endpoint: original.endpoint))
        let paired = try XCTUnwrap(app.activeConnectionProfile)
        XCTAssertEqual(paired.installationID, "installation-b")
        try app.setActiveConnectionProfileRoute(.managedTailcat)
        XCTAssertNotNil(app.savedFallbackConnectionRoute)
        let probe = try await app.hostProbeDescriptor(profileID: original.id)
        XCTAssertTrue(probe.endpoints.isEmpty)
        await XCTAssertThrowsErrorAsync(
            try await LockScreenApprovalRouting.maintenanceClient(profileID: original.id, appStore: app)
        ) { error in
            guard case LockScreenApprovalRoutingError.sourceCredentialUnavailable = error else {
                return XCTFail("升级后仍需保留新电脑的直连地址归属")
            }
        }
    }

    // #1263：系统相机打开的配对链接没有指定要修复哪台电脑。名字和地址都不能替代安装身份。
    func testExternalTicketAddsDistinctInstallationAtSameNameAndAddress() async throws {
        let (store, app, keychain) = makeIdentityStores()
        let original = try await saveProfile("a", in: app)

        await store.openPairingLink(try ticketLink(endpoint: original.endpoint))

        XCTAssertNil(app.lastError)
        let paired = try XCTUnwrap(app.activeConnectionProfile)
        XCTAssertNotEqual(paired.id, original.id)
        XCTAssertEqual(paired.installationID, "installation-b")
        XCTAssertEqual(paired.displayName, original.displayName)
        XCTAssertEqual(paired.endpoint, original.endpoint)
        XCTAssertEqual(app.connectionProfiles.count, 2)
        XCTAssertEqual(app.connectionProfiles.first { $0.id == original.id }, original)
        XCTAssertEqual(keychain.data(account: "agentd-profile.\(original.id)"), Data("fixture-a".utf8))
        XCTAssertEqual(keychain.data(account: "agentd-profile.\(paired.id)"), Data("claimed-fixture".utf8))
    }

    func testExternalLinkReusesSavedInstallationWhenAnotherProfileIsActive() async throws {
        let defaults = isolatedDefaults()
        let (store, app, keychain) = makeIdentityStores(defaults: defaults)
        let saved = try await saveProfile("b", in: app, displayName: "Personal name")
        let original = try await saveProfile("a", in: app)

        await store.openPairingLink(Self.tokenLink)

        XCTAssertNil(app.lastError)
        XCTAssertEqual(app.activeConnectionProfileID, saved.id)
        XCTAssertEqual(app.activeConnectionProfile?.displayName, saved.displayName)
        XCTAssertEqual(app.connectionProfiles.count, 2)
        XCTAssertEqual(app.connectionProfiles.first { $0.id == original.id }, original)

        let restored = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: keychain),
            prefersLocalConnection: false, routeProbe: { _, _, _ in }
        )
        XCTAssertEqual(restored.activeConnectionProfileID, saved.id)
        XCTAssertEqual(restored.connectionProfiles.count, 2)
        XCTAssertEqual(restored.token, try AppStore.pairingCredentials(from: Self.tokenLink).token)
        XCTAssertEqual(keychain.data(account: "agentd-profile.\(original.id)"), Data("fixture-a".utf8))
    }

    func testExternalLinkDoesNotClaimLegacyProfileWithoutInstallation() async throws {
        let (store, app, keychain) = makeIdentityStores()
        let original = try await saveProfile("a", in: app, bound: false)

        await store.openPairingLink(Self.tokenLink)

        XCTAssertEqual(app.activeConnectionProfile?.installationID, "installation-b")
        XCTAssertNotEqual(app.activeConnectionProfileID, original.id)
        XCTAssertEqual(app.connectionProfiles.first { $0.id == original.id }, original)
        XCTAssertEqual(keychain.data(account: "agentd-profile.\(original.id)"), Data("fixture-a".utf8))
    }

    func testExternalLinkRejectsAmbiguousSavedInstallation() async throws {
        let (store, app, keychain) = makeIdentityStores()
        let saved = try await saveProfile("b", in: app)
        let original = try await saveProfile("a", in: app)
        let duplicate = ConnectionProfile(
            id: "duplicate", displayName: "Duplicate", endpoint: saved.endpoint,
            lastSuccessfulAt: nil, installationID: " INSTALLATION-B "
        )
        let profiles = app.connectionProfiles + [duplicate]
        app.replaceConnectionProfiles(profiles)
        let writes = keychain.updateCallCount

        await store.openPairingLink(Self.tokenLink)

        let error = ConnectionProfileError.duplicateInstallation(profileName: duplicate.displayName)
        XCTAssertEqual(app.lastError, error.localizedDescription)
        XCTAssertEqual(app.activeConnectionProfileID, original.id)
        XCTAssertEqual(app.connectionProfiles, profiles)
        XCTAssertEqual(keychain.updateCallCount, writes)
    }

    func testExternalTicketRejectsUnverifiedIdentityAndEmptyClaimBeforeWriting() async throws {
        for fault in PairingIdentityURLProtocol.Fault.allCases {
            let (store, app, keychain) = makeIdentityStores(fault: fault)
            let original = try await saveProfile("a", in: app)
            app.markLiveConnectionEstablished()
            let writes = keychain.updateCallCount

            await store.openPairingLink(try ticketLink(endpoint: original.endpoint))

            switch fault {
            case .emptyClaim:
                XCTAssertEqual(app.lastError, PairingLinkError.missingToken.localizedDescription)
            case .missingIdentity, .blankIdentity, .unboundPlaceholder:
                XCTAssertEqual(app.lastError, ConnectionProfileError.installationIdentityRequired.localizedDescription)
            case .unauthorized:
                XCTAssertNotNil(app.lastError)
            }
            XCTAssertTrue(app.connectionStatus.isConnected)
            XCTAssertFalse(app.requiresRePairing)
            XCTAssertEqual(app.activeConnectionProfileID, original.id)
            XCTAssertEqual(app.connectionProfiles, [original])
            XCTAssertEqual(keychain.updateCallCount, writes)
        }
    }

    func testExternalRoutedPairingRequiresAuthorizedInstallationToMatchVerifiedHost() async throws {
        let (_, app, keychain) = makeIdentityStores()
        let original = try await saveProfile("a", in: app)
        let writes = keychain.updateCallCount

        await XCTAssertThrowsErrorAsync(try await app.prepareRoutedConnectionSettings(
            endpoint: original.endpoint, activeEndpoint: original.endpoint,
            tailcatAddress: "tailcat:fixture", managed: true, token: "fixture-b",
            selection: .externalPairing(expectedInstallationID: original.installationID)
        )) { error in
            XCTAssertEqual(error as? PairingLinkError, .unsupportedURL)
        }
        XCTAssertEqual(app.connectionProfiles, [original])
        XCTAssertEqual(keychain.updateCallCount, writes)
    }

    func testRejectedTailcatRollbackNeverReplaysCandidateRoutesAfterRelaunch() async throws {
        let defaults = try XCTUnwrap(PairingMemoryDefaults(suiteName: UUID().uuidString))
        let backend = PairingWriteFaultKeychain()
        let storage = TokenStore(keychain: backend)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PairingIdentityURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        func launch() -> AppStore {
            AppStore(
                defaults: defaults, tokenStore: storage, prefersLocalConnection: false,
                agentAPISession: session, gatewayProbeTransportFactory: makeAutoInitializingGatewayTransport,
                gatewayTransportFactory: makeAutoInitializingGatewayTransport
            )
        }

        func controller(_ app: AppStore, runtime: TailcatExperimentRuntimeStub) -> TailcatExperimentController {
            TailcatExperimentController(
                appStore: app, defaults: defaults, tokenStore: storage, runtime: runtime,
                localEndpointProbe: { _ in true },
                bridge: .init(
                    isAvailable: true, generatePrivateKey: { UUID().uuidString }, publicKey: { _ in UUID().uuidString }
                ),
                networkKind: { .cellular }
            )
        }

        let app = launch()
        let target = try await saveProfile("b", in: app)
        try app.setActiveConnectionProfileRoute(.managedTailcat)
        let stable = UUID().uuidString
        let free = UUID().uuidString
        try storage.saveTailcatAddress(stable, profileID: target.id)
        try storage.saveFreeTailcatAddress(free, profileID: target.id)
        let original = try await saveProfile("a", in: app)
        let profiles = app.connectionProfiles
        let prior = try storage.load(profileID: target.id)
        let runtime = TailcatExperimentRuntimeStub(startResults: [.success(original.endpoint), .success(original.endpoint)])
        let store = makeSessionStore(app, controller: controller(app, runtime: runtime))
        let url = try XCTUnwrap(URL(string: TailcatExperimentRoutingTests.freeTailcatPairingURL))

        // 同一后端先接受候选线路，写主机凭据时开始持续拒写，直到配对和回滚全部结束。
        backend.rejectFromCredentialUpdate(profileID: target.id)
        await store.openPairingLink(url)
        let reachedCredentialUpdate = backend.resumeWrites()
        XCTAssertTrue(reachedCredentialUpdate)
        XCTAssertNotNil(app.lastError)
        XCTAssertEqual(app.activeConnectionProfileID, original.id)
        XCTAssertEqual(app.connectionProfiles, profiles)
        XCTAssertTrue(try storage.load(profileID: target.id) == prior)

        let reopened = launch()
        XCTAssertEqual(reopened.activeConnectionProfileID, original.id)
        XCTAssertEqual(reopened.connectionProfiles, profiles)
        let unaffected = try await reopened.hostProbeDescriptor(profileID: original.id)
        XCTAssertEqual(unaffected.profileID, original.id)
        let replay = TailcatExperimentRuntimeStub(startResults: [.success(original.endpoint), .success(original.endpoint)])
        let restoredStore = makeSessionStore(reopened, controller: controller(reopened, runtime: replay))

        do {
            _ = try await restoredStore.switchConnectionProfile(id: target.id)
            XCTFail("候选线路未能恢复，不能直接切回")
        } catch {
            XCTAssertEqual(error as? HostCredentialRecoveryRequired, .blockedRead)
            XCTAssertEqual(reopened.activeConnectionProfileID, original.id)
        }
        let attempted = await replay.preparedAddresses()
        XCTAssertTrue(attempted.isEmpty)
        let routes = TailcatProfileRoutes(profileID: target.id, defaults: defaults, tokenStore: storage)
        XCTAssertThrowsError(try routes.address(.primary))
        XCTAssertThrowsError(try routes.address(.free))

        // 用同一安装的新验证修复，两条地址都能正常加载，不能另建一份档案。
        await restoredStore.openPairingLink(url)
        XCTAssertEqual(reopened.activeConnectionProfileID, target.id)
        XCTAssertEqual(Set(reopened.connectionProfiles.map(\.id)), Set(profiles.map(\.id)))
        XCTAssertFalse(try routes.address(.primary).isEmpty)
        XCTAssertFalse(try routes.address(.free).isEmpty)
        XCTAssertEqual(launch().activeConnectionProfileID, target.id)
    }

    func testFailedExternalPairingKeepsQuarantinedManagedRouteClosedAfterRestart() async throws {
        let defaults = try XCTUnwrap(PairingMemoryDefaults(suiteName: UUID().uuidString))
        let (_, initial, keychain) = makeIdentityStores(defaults: defaults)
        let saved = try await saveProfile("a", in: initial)
        try initial.setActiveConnectionProfileRoute(.managedTailcat)
        let storage = TokenStore(keychain: keychain)
        let routes = TailcatProfileRoutes(profileID: saved.id, defaults: defaults, tokenStore: storage)
        // 在地址暂存后中断。原机的凭据和托管档案有效，但候选地址不能使用。
        _ = try routes.stage(primary: UUID().uuidString, free: nil)
        let app = AppStore(defaults: defaults, tokenStore: storage, prefersLocalConnection: false)
        let runtime = TailcatExperimentRuntimeStub(startResults: [.failure(.startFailed)])
        let controller = TailcatExperimentController(
            appStore: app, defaults: defaults, tokenStore: storage, runtime: runtime,
            bridge: .init(
                isAvailable: true, generatePrivateKey: { UUID().uuidString }, publicKey: { _ in UUID().uuidString }
            ),
            networkKind: { .cellular }
        )
        let store = makeSessionStore(app, controller: controller)
        XCTAssertTrue(controller.hasDeferredStartupRoute)
        XCTAssertTrue(app.isTailcatExperimentModeEnabled)
        let blocked = app.connectionEndpoint
        XCTAssertNotEqual(blocked, saved.endpoint)

        await store.openPairingLink(try XCTUnwrap(URL(string: TailcatExperimentRoutingTests.freeTailcatPairingURL)))

        let attempts = await runtime.startCallCount()
        XCTAssertEqual(attempts, 1)
        XCTAssertNotNil(app.lastError)
        XCTAssertThrowsError(try routes.address(.primary))
        XCTAssertEqual(app.activeConnectionProfileID, saved.id)
        XCTAssertEqual(app.activeConnectionProfile?.connectionRoute, .managedTailcat)
        XCTAssertTrue(app.isTailcatExperimentModeEnabled)
        XCTAssertEqual(app.connectionEndpoint, blocked)
        XCTAssertEqual(try app.client().endpoint, blocked)
    }

    func testInterruptedRouteRepairCannotExposeUnverifiedBackupOrUndoNewerPairing() throws {
        let defaults = try XCTUnwrap(PairingMemoryDefaults(suiteName: UUID().uuidString))
        let storage = TokenStore(keychain: TestKeychainOperations())
        let id = UUID().uuidString
        let first = TailcatProfileRoutes(profileID: id, defaults: defaults, tokenStore: storage)
        let old = try first.stage(primary: "pending", free: "pending-backup")
        let second = TailcatProfileRoutes(profileID: id, defaults: defaults, tokenStore: storage)
        XCTAssertThrowsError(try second.address(.primary))
        XCTAssertThrowsError(try second.address(.free))
        let cancelled = try second.stage(primary: "cancelled", free: "cancelled-backup")
        try second.rollback(cancelled)
        XCTAssertThrowsError(try second.address(.primary))
        XCTAssertThrowsError(try second.address(.free))

        // 只修复主线路不应意外开放中断的备用线路。旧操作迟到时不能动新一轮结果。
        let repaired = try second.stage(primary: "verified", free: nil)
        second.commit(repaired)
        XCTAssertTrue(try second.address(.primary) == "verified")
        XCTAssertThrowsError(try second.address(.free))
        let complete = try second.stage(primary: "latest", free: "latest-backup")
        second.commit(complete)
        try first.rollback(old)
        XCTAssertTrue(try second.address(.primary) == "latest")
        XCTAssertTrue(try second.address(.free) == "latest-backup")
    }

    func testChangingConnectionMethodCannotStrandSavedRoutesDuringExternalCredentialWrite() async throws {
        let defaults = try XCTUnwrap(PairingMemoryDefaults(suiteName: UUID().uuidString))
        let backend = GatedKeychainOperations(wrapping: TestKeychainOperations())
        let credentials = TokenStore(keychain: backend)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PairingIdentityURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let app = AppStore(
            defaults: defaults, tokenStore: credentials, prefersLocalConnection: false,
            agentAPISession: session, gatewayProbeTransportFactory: makeAutoInitializingGatewayTransport,
            gatewayTransportFactory: makeAutoInitializingGatewayTransport
        )
        let saved = try await saveProfile("b", in: app)
        try app.setActiveConnectionProfileRoute(.customTailcat)
        let original = try await saveProfile("a", in: app)
        let previous = try credentials.load(profileID: saved.id)
        let addresses = TokenStore(keychain: TestKeychainOperations())
        let routes = TailcatProfileRoutes(profileID: saved.id, defaults: defaults, tokenStore: addresses)
        let primary = UUID().uuidString
        let free = UUID().uuidString
        try addresses.saveTailcatAddress(primary, profileID: saved.id)
        try addresses.saveFreeTailcatAddress(free, profileID: saved.id)
        try addresses.saveTailcatAddress(UUID().uuidString, profileID: original.id)
        let runtime = TailcatExperimentRuntimeStub(startResults: (1...5).map { .success("http://127.0.0.1:980\($0)") })
        let controller = TailcatExperimentController(
            appStore: app, defaults: defaults, tokenStore: addresses, runtime: runtime, localEndpointProbe: { _ in true },
            bridge: .init(
                isAvailable: true, generatePrivateKey: { UUID().uuidString }, publicKey: { _ in UUID().uuidString }
            ),
            networkKind: { .cellular }
        )
        let enabled = await controller.setEnabled(true, appStore: app)
        XCTAssertTrue(enabled)
        XCTAssertNotNil(app.savedFallbackConnectionRoute)
        let store = makeSessionStore(app, controller: controller)
        let url = try XCTUnwrap(URL(string: TailcatExperimentRoutingTests.freeTailcatPairingURL))

        // 两条候选线路已暂存，钥匙串还没提交。此时从「连接方式」改直连，再取消外链。
        backend.blockMutation(.update, profileID: saved.id)
        defer { backend.release() }
        let opening = Task { await store.openPairingLink(url) }
        try await waitUntil { backend.isBlocking }
        XCTAssertThrowsError(try routes.address(.primary))
        XCTAssertThrowsError(try routes.address(.free))
        let disabled = await controller.setEnabled(false, appStore: app)
        XCTAssertFalse(disabled)
        XCTAssertTrue(controller.isEnabled)
        opening.cancel()
        backend.release()
        await opening.value

        XCTAssertEqual(app.activeConnectionProfileID, original.id)
        XCTAssertTrue(try credentials.load(profileID: saved.id) == previous)
        XCTAssertTrue(try routes.address(.primary) == primary)
        XCTAssertTrue(try routes.address(.free) == free)
        let switched = try await store.switchConnectionProfile(id: saved.id)
        XCTAssertTrue(switched)
        XCTAssertEqual(app.activeConnectionProfileID, saved.id)
        let attempted = await runtime.preparedAddresses()
        XCTAssertTrue(attempted.last == primary)
    }

    func testForegroundDuringOldTunnelShutdownCannotRouteNewDirectHostThroughOldHost() async throws {
        let defaults = isolatedDefaults()
        let (_, app, keychain) = makeIdentityStores(defaults: defaults)
        let original = try await saveProfile("a", in: app)
        try app.setActiveConnectionProfileRoute(.managedTailcat)
        let storage = TokenStore(keychain: keychain)
        try storage.saveTailcatAddress(UUID().uuidString, profileID: original.id)
        let runtime = TailcatExperimentRuntimeStub(startResults: [
            .success("http://127.0.0.1:9801"), .success("http://127.0.0.1:9802")
        ])
        let controller = TailcatExperimentController(
            appStore: app, defaults: defaults, tokenStore: storage, runtime: runtime,
            localEndpointProbe: { _ in true },
            bridge: .init(
                isAvailable: true, generatePrivateKey: { UUID().uuidString }, publicKey: { _ in UUID().uuidString }
            ),
            networkKind: { .cellular }
        )
        let store = makeSessionStore(app, controller: controller)
        let ready = await controller.recoverRouteFromForeground(
            appStore: app, refreshPathDiagnosticAfterPreparation: false
        )
        XCTAssertTrue(ready)
        await runtime.blockNextStop()
        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        defer {
            opening.cancel()
            Task { await runtime.releaseBlockedStop() }
        }
        await runtime.waitForBlockedStop()
        let direct = try XCTUnwrap(app.activeConnectionProfile)
        XCTAssertEqual(direct.installationID, "installation-b")
        XCTAssertFalse(direct.connectionRoute.usesTailcat)
        XCTAssertFalse(app.isTailcatExperimentModeEnabled)

        // 模拟前后台切换。此时 B 的凭据已提交，但 A 的代理仍在退出。
        store.suspendForBackground()
        app.suspendCredentialsForBackground()
        try await app.restoreCredentialsForForeground()
        _ = await controller.recoverRouteFromForeground(
            appStore: app, refreshPathDiagnosticAfterPreparation: false
        )
        await store.resumeFromForeground(resumesRemoteWork: false)
        await runtime.releaseBlockedStop()
        await opening.value

        let starts = await runtime.startCallCount()
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(app.activeConnectionProfileID, direct.id)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(app.isTailcatExperimentModeEnabled)
        XCTAssertNil(app.tailcatExperimentEndpoint)
        XCTAssertEqual(try app.client().endpoint, direct.endpoint)
    }

    func testForegroundDuringTunnelActivationCannotRouteNewHostThroughPreviousTunnel() async throws {
        try await checkExternalTunnelHandoff(losingPrepared: false)
    }

    func testLostPreparedTunnelNeverRestartsPreviousHostUnderNewCredentials() async throws {
        try await checkExternalTunnelHandoff(losingPrepared: true)
    }

    private func checkExternalTunnelHandoff(losingPrepared: Bool) async throws {
        let defaults = isolatedDefaults()
        let (_, app, keychain) = makeIdentityStores(defaults: defaults)
        let original = try await saveProfile("a", in: app)
        try app.setActiveConnectionProfileRoute(.managedTailcat)
        let storage = TokenStore(keychain: keychain)
        let oldAddress = UUID().uuidString
        try storage.saveTailcatAddress(oldAddress, profileID: original.id)
        let runtime = TailcatExperimentRuntimeStub(startResults: (1...6).map { .success("http://localhost:980\($0)") })
        let controller = TailcatExperimentController(
            appStore: app, defaults: defaults, tokenStore: storage, runtime: runtime,
            localEndpointProbe: { _ in true },
            bridge: .init(
                isAvailable: true, generatePrivateKey: { UUID().uuidString }, publicKey: { _ in UUID().uuidString }
            ),
            networkKind: { .cellular }
        )
        let store = makeSessionStore(app, controller: controller)
        let initial = await controller.recoverRouteFromForeground(
            appStore: app, refreshPathDiagnosticAfterPreparation: false
        )
        XCTAssertTrue(initial)
        let gate = PairingActivationGate()
        await runtime.interceptNextActivation(gate: losingPrepared ? nil : gate, losingPrepared: losingPrepared)
        let url = try XCTUnwrap(URL(string: TailcatExperimentRoutingTests.freeTailcatPairingURL))
        let opening = Task { await store.openPairingLink(url) }
        defer {
            gate.release()
            opening.cancel()
        }
        if losingPrepared {
            await opening.value
            // 模拟候选已在激活前丢失。即使档案已提交，也不能把失效端口交给下一次请求。
            let live = await runtime.currentEndpoint()
            XCTAssertTrue(app.tailcatExperimentEndpoint == live)
        } else {
            try await waitUntil { gate.isBlocking }
            XCTAssertEqual(app.activeConnectionProfile?.installationID, "installation-b")
            store.suspendForBackground()
            app.suspendCredentialsForBackground()
            try await app.restoreCredentialsForForeground()
            // 释放任务排在当前 MainActor 调用首次挂起之后。恢复必须认出 B，或等待交接结束。
            Task { @MainActor in gate.release() }
            _ = await controller.recoverRouteFromForeground(
                appStore: app, refreshPathDiagnosticAfterPreparation: false
            )
            await store.resumeFromForeground(resumesRemoteWork: false)
            await opening.value
        }

        let paired = try XCTUnwrap(app.activeConnectionProfile)
        XCTAssertEqual(paired.installationID, "installation-b")
        XCTAssertNotEqual(paired.id, original.id)
        XCTAssertTrue(paired.connectionRoute.usesTailcat)
        XCTAssertTrue(app.isTailcatExperimentModeEnabled)
        XCTAssertTrue(try app.token == storage.load(profileID: paired.id))
        let newAddress = try storage.loadTailcatAddress(profileID: paired.id)
        XCTAssertFalse(newAddress.isEmpty)
        XCTAssertTrue(newAddress != oldAddress)
        XCTAssertTrue(try storage.loadTailcatAddress(profileID: original.id) == oldAddress)

        let recovered = await controller.recoverRouteFromForeground(
            appStore: app, refreshPathDiagnosticAfterPreparation: false
        )
        XCTAssertTrue(recovered)
        let starts = await runtime.startedAddresses
        XCTAssertTrue(starts.first == oldAddress)
        XCTAssertTrue(starts.dropFirst().allSatisfy { $0 == newAddress })
        XCTAssertTrue(controller.address == newAddress)
        let live = await runtime.currentEndpoint()
        XCTAssertNotNil(live)
        XCTAssertTrue(app.tailcatExperimentEndpoint == live)
        XCTAssertTrue(try app.client().endpoint == live)
    }

    func testStagedPairingRejectsTemporaryRoutesAndLateForegroundRecoveryUntilCommit() async throws {
        let defaults = isolatedDefaults()
        let (_, app, _) = makeIdentityStores(defaults: defaults)
        let target = try await saveProfile("b", in: app)
        let original = try await saveProfile("a", in: app)
        try app.setActiveConnectionProfileRoute(.managedTailcat)
        let fallback = try XCTUnwrap(app.savedFallbackConnectionRoute)
        let addresses = TokenStore(keychain: TestKeychainOperations())
        try addresses.saveTailcatAddress(UUID().uuidString, profileID: original.id)
        try addresses.saveFreeTailcatAddress(UUID().uuidString, profileID: original.id)
        let probe = RouteProbeGate()
        defer { probe.fail(CancellationError()) }
        let runtime = TailcatExperimentRuntimeStub(startResults: (1...3).map { .success("http://127.0.0.1:980\($0)") })
        let controller = TailcatExperimentController(
            appStore: app, defaults: defaults, tokenStore: addresses, runtime: runtime,
            localEndpointProbe: { _ in
                try? await probe.wait()
                return false
            },
            bridge: .init(
                isAvailable: true, generatePrivateKey: { UUID().uuidString }, publicKey: { _ in UUID().uuidString }
            ),
            networkKind: { .cellular }
        )
        let ready = await controller.prepareRoute(appStore: app)
        XCTAssertTrue(ready)
        let previousRecovery = Task { await controller.recoverRouteFromForeground(appStore: app) }
        try await waitUntil { probe.isWaiting }

        let url = try XCTUnwrap(URL(string: TailcatExperimentRoutingTests.freeTailcatPairingURL))
        let prepared = try await controller.preparePairingURL(
            url, appStore: app, selection: .externalPairing(expectedInstallationID: nil)
        )
        try await controller.stagePreparedRouteIfNeeded(prepared, appStore: app)
        probe.pass()
        let lateRecovery = await previousRecovery.value
        let recovered = await controller.recoverRouteFromForeground(appStore: app)
        let saved = await controller.useSavedRouteOnce(fallback, appStore: app)
        let free = await controller.useFreeRouteOnce(appStore: app)
        let restarted = await controller.prepareRoute(appStore: app, forStartup: true)
        XCTAssertFalse(lateRecovery)
        XCTAssertFalse(recovered)
        XCTAssertFalse(saved)
        XCTAssertFalse(free)
        XCTAssertFalse(restarted)
        let stillPrepared = await runtime.hasPrepared(endpoint: prepared.activeEndpoint)
        XCTAssertTrue(stillPrepared)

        let switched = try await app.commitConnectionSettings(prepared)
        await controller.commitPreparedRouteIfNeeded(prepared, appStore: app)
        XCTAssertTrue(switched)
        XCTAssertEqual(app.activeConnectionProfileID, target.id)
        XCTAssertTrue(app.tailcatExperimentEndpoint == prepared.activeEndpoint)
        let routes = TailcatProfileRoutes(profileID: target.id, defaults: defaults, tokenStore: addresses)
        XCTAssertTrue(try routes.address(.primary) == prepared.route.tailcatAddress)
        XCTAssertTrue(try routes.address(.free) == prepared.route.tailcatAddress)
    }

    func testExternalTailcatPairingRollsBackBothRoutesWhenCredentialCommitFails() async throws {
        let defaults = isolatedDefaults()
        let (_, app, keychain) = makeIdentityStores(defaults: defaults)
        let saved = try await saveProfile("b", in: app)
        let original = try await saveProfile("a", in: app)
        // 隧道地址和主机凭据各有一份假 Keychain，仅让最后一步主机凭据更新失败。
        let routes = TokenStore(keychain: TestKeychainOperations())
        try routes.saveTailcatAddress("tailcat:old-a", profileID: original.id)
        try routes.saveTailcatAddress("tailcat:old-b", profileID: saved.id)
        try routes.saveFreeTailcatAddress("tailcat:backup-b", profileID: saved.id)
        let runtime = TailcatExperimentRuntimeStub(startResults: (1...4).map { .success("http://127.0.0.1:980\($0)") })
        let controller = TailcatExperimentController(
            appStore: app, defaults: defaults, tokenStore: routes, runtime: runtime, localEndpointProbe: { _ in true },
            bridge: .init(isAvailable: true, generatePrivateKey: { "fixture" }, publicKey: { _ in "nodekey:fixture" }),
            networkKind: { .cellular }
        )
        let enabled = await controller.setEnabled(true, appStore: app)
        XCTAssertTrue(enabled)
        let store = makeSessionStore(app, controller: controller)
        let profiles = app.connectionProfiles
        keychain.forcedUpdateStatus = errSecInteractionNotAllowed
        let url = try XCTUnwrap(URL(string: TailcatExperimentRoutingTests.freeTailcatPairingURL))

        await store.openPairingLink(url)

        XCTAssertEqual(app.lastError, TokenStoreError.saveFailed(errSecInteractionNotAllowed).localizedDescription)
        XCTAssertEqual(app.activeConnectionProfileID, original.id)
        XCTAssertEqual(app.connectionProfiles, profiles)
        XCTAssertEqual(controller.address, "tailcat:old-a")
        let restoredEndpoint = await runtime.currentEndpoint()
        XCTAssertEqual(restoredEndpoint, "http://127.0.0.1:9804")
        XCTAssertEqual(app.tailcatExperimentEndpoint, restoredEndpoint)
        XCTAssertEqual(try routes.loadTailcatAddress(profileID: original.id), "tailcat:old-a")
        XCTAssertEqual(try routes.loadTailcatAddress(profileID: saved.id), "tailcat:old-b")
        XCTAssertEqual(try routes.loadFreeTailcatAddress(profileID: saved.id), "tailcat:backup-b")
        XCTAssertEqual(keychain.data(account: "agentd-profile.\(saved.id)"), Data("fixture-b".utf8))
    }

    func testExternalPairingInvalidatesOnlyEarlierNotificationNavigation() async throws {
        let gate = RouteProbeGate()
        let (store, _) = makeStores(routeProbe: { _, _, _ in try await gate.wait() })
        let earlier = store.notificationNavigation.accept()
        await store.openPairingLink(Self.expiredTicketLink)
        XCTAssertTrue(store.notificationNavigation.isCurrent(earlier))

        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        defer { gate.fail(CancellationError()) }
        try await waitUntil { gate.isWaiting }
        XCTAssertFalse(store.notificationNavigation.isCurrent(earlier))
        let later = store.notificationNavigation.accept()
        gate.pass()
        await opening.value

        XCTAssertTrue(store.notificationNavigation.isCurrent(later))
    }

    func testExternalPairingCannotDisplaceLaterOpenedNotification() async throws {
        try await assertExternalPairingKeepsLaterSession(fromNotification: true)
    }

    func testExternalPairingCannotDisplaceLaterManualSessionSelection() async throws {
        try await assertExternalPairingKeepsLaterSession(fromNotification: false)
    }

    func testLayoutAndOlderNotificationCannotCancelExternalPairing() async throws {
        let gate = RouteProbeGate()
        defer { gate.fail(CancellationError()) }
        let (store, app, _) = makeIdentityStores(routeProbe: { _, _, _ in try await gate.wait() })
        let other = try await saveProfile("c", in: app)
        let original = try await saveProfile("a", in: app)
        let stale = store.notificationNavigation.accept()
        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }

        store.notificationNavigation.observe(.compactTabChanged(.devices), origin: .layoutSynchronization)
        store.notificationNavigation.observe(.open(.me, source: nil), origin: .layoutSynchronization)
        _ = store.commitSelection(projectID: nil, sessionID: nil, reason: .restoration)
        await XCTAssertThrowsErrorAsync(try await store.switchConnectionProfile(id: other.id, notificationIntent: stale)) {
            XCTAssertTrue($0 is CancellationError)
        }
        gate.pass()
        await opening.value

        XCTAssertEqual(app.activeConnectionProfile?.installationID, "fixture-installation")
        XCTAssertEqual(app.connectionProfiles.first { $0.id == other.id }, other)
        XCTAssertEqual(app.connectionProfiles.first { $0.id == original.id }, original)
        XCTAssertNil(app.lastError)
    }

    func testNewExternalLinkSupersedesNotificationAlreadySwitchingHosts() async throws {
        let gate = RouteProbeGate()
        defer { gate.fail(CancellationError()) }
        var blockNextProbe = false
        let (store, app, _) = makeIdentityStores(routeProbe: { _, _, _ in
            if blockNextProbe {
                blockNextProbe = false
                try await gate.wait()
            }
        })
        await store.openPairingLink(Self.tokenLink)
        let destination = try XCTUnwrap(app.activeConnectionProfile)
        let olderTarget = try await saveProfile(UUID().uuidString, in: app)
        _ = try await saveProfile(UUID().uuidString, in: app)

        let older = store.notificationNavigation.accept()
        blockNextProbe = true
        let switching = Task {
            try await store.switchConnectionProfile(id: olderTarget.id, notificationIntent: older)
        }
        defer { switching.cancel() }
        try await waitUntil { gate.isWaiting }
        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        defer { opening.cancel() }
        try await waitUntil { !store.notificationNavigation.isCurrent(older) }
        gate.pass()
        let outcome = await switching.result
        await opening.value

        XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertNil(app.lastError)
        XCTAssertEqual(app.activeConnectionProfileID, destination.id)
        XCTAssertEqual(app.connectionProfiles.count, 3)
        XCTAssertEqual(app.connectionProfiles.first { $0.id == olderTarget.id }, olderTarget)
        XCTAssertTrue(store.connectionSwitchSupersession.idleWaiters.isEmpty)
    }

    func testNotificationSwitchCannotSupersedeExplicitPairing() async throws {
        let gate = RouteProbeGate()
        defer { gate.fail(CancellationError()) }
        let (store, app, _) = makeIdentityStores(routeProbe: { _, _, _ in try await gate.wait() })
        let other = try await saveProfile("c", in: app)
        let original = try await saveProfile("a", in: app)
        let pairing = Task { try await store.addConnectionProfile(pairingURL: Self.tokenLink, displayName: "New") }
        try await waitUntil { gate.isWaiting }

        let intent = store.notificationNavigation.accept()
        await XCTAssertThrowsErrorAsync(try await store.switchConnectionProfile(id: other.id, notificationIntent: intent)) {
            XCTAssertEqual($0 as? ConnectionProfileError, .operationInProgress)
        }
        XCTAssertEqual(app.activeConnectionProfileID, original.id)
        gate.pass()
        let added = try await pairing.value
        XCTAssertTrue(added)
        XCTAssertEqual(app.activeConnectionProfile?.displayName, "New")
        XCTAssertEqual(app.connectionProfiles.count, 3)
    }

    private func assertExternalPairingKeepsLaterSession(fromNotification: Bool) async throws {
        let gate = RouteProbeGate()
        defer { gate.fail(CancellationError()) }
        let (_, app, _) = makeIdentityStores(routeProbe: { _, _, _ in try await gate.wait() })
        let saved = try await saveProfile("a", in: app)
        let project = makeProject(id: "notice-project")
        let target = makeSession(id: "notice", projectID: project.id, title: "通知目标", status: "history", source: "codex")
        let current = MockSessionStoreClient(projects: [project], sessions: [target])
        let candidate = MockSessionStoreClient(projects: [], sessions: [])
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { app.activeConnectionProfileID == saved.id ? current : candidate },
            webSocketFactory: { MockWebSocketClient() }
        )
        store.projects = [project]
        store.sessions = [target]

        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }
        if fromNotification {
            let route = SessionNotificationRoute.current(
                profileID: app.notificationRoutingProfileID, projectID: project.id, sessionID: target.id
            )
            let outcome = await store.openSessionFromNotification(route)
            XCTAssertEqual(outcome, .opened)
        } else {
            let opened = await store.selectSession(target, reason: .userOpen)
            XCTAssertTrue(opened)
        }
        XCTAssertEqual(store.selectedSessionID, target.id)
        XCTAssertEqual(store.conversationStore.messages(for: target.id).last?.content, "历史回答")
        XCTAssertEqual(store.connectedSessionID, target.id)

        gate.pass()
        await opening.value

        XCTAssertEqual(app.activeConnectionProfileID, saved.id)
        XCTAssertEqual(store.selectedSessionID, target.id)
        XCTAssertEqual(store.conversationStore.messages(for: target.id).last?.content, "历史回答")
        XCTAssertEqual(store.connectedSessionID, target.id)
    }

    func testExternalLinkGatewayRejectionDoesNotReplaceSavedConnection() async throws {
        let (store, app, keychain) = makeIdentityStores(
            gateway: { CredentialRejectingCodexAppServerTransport(status: 401) }
        )
        let original = try await saveProfile("a", in: app)
        app.markLiveConnectionEstablished()
        let writes = keychain.updateCallCount

        await store.openPairingLink(Self.tokenLink)

        XCTAssertNotNil(app.lastError)
        XCTAssertTrue(app.connectionStatus.isConnected)
        XCTAssertFalse(app.requiresRePairing)
        XCTAssertEqual(app.connectionProfiles, [original])
        XCTAssertEqual(keychain.updateCallCount, writes)
    }

    func testExternalLinkWriteFailureLeavesBothProfilesAndCredentialsUntouched() async throws {
        let (store, app, keychain) = makeIdentityStores()
        let saved = try await saveProfile("b", in: app)
        let original = try await saveProfile("a", in: app)
        let profiles = app.connectionProfiles
        keychain.forcedUpdateStatus = errSecInteractionNotAllowed

        await store.openPairingLink(Self.tokenLink)

        XCTAssertEqual(app.lastError, TokenStoreError.saveFailed(errSecInteractionNotAllowed).localizedDescription)
        XCTAssertEqual(app.activeConnectionProfileID, original.id)
        XCTAssertEqual(app.connectionProfiles, profiles)
        XCTAssertEqual(keychain.data(account: "agentd-profile.\(saved.id)"), Data("fixture-b".utf8))
        XCTAssertEqual(keychain.data(account: "agentd-profile.\(original.id)"), Data("fixture-a".utf8))
    }

    func testInvalidatedExternalCommitRollsBackInsertedAndReplacedCredentials() async throws {
        for reuse in [false, true] {
            let (_, app, keychain) = makeIdentityStores()
            if reuse { _ = try await saveProfile("b", in: app) }
            let original = try await saveProfile("a", in: app)
            let profiles = app.connectionProfiles
            let accounts = keychain.accounts
            let writes = keychain.updateCallCount
            let prepared = try await app.preparePairingURL(
                Self.tokenLink, selection: .externalPairing(expectedInstallationID: nil)
            )
            let targetID: String
            switch prepared.profileTarget {
            case .newProfile(let id, _), .existingProfile(let id): targetID = id
            case .currentOrNew: return XCTFail("系统外链必须在预热时绑定具体目标")
            }

            // isStillCurrent 在 Vault 写入后复核，固定模拟取消恰好发生在这个 await 中。
            await XCTAssertThrowsErrorAsync(try await app.commitConnectionSettings(prepared, isStillCurrent: { false })) {
                XCTAssertTrue($0 is CancellationError)
            }
            await prepared.hostContext?.discard()
            XCTAssertGreaterThan(keychain.updateCallCount, writes)
            XCTAssertEqual(app.activeConnectionProfileID, original.id)
            XCTAssertEqual(app.connectionProfiles, profiles)
            XCTAssertEqual(keychain.accounts, accounts)
            let restored = try await app.credentialVault.token(for: targetID)
            XCTAssertEqual(restored, reuse ? "fixture-b" : "")
            XCTAssertEqual(keychain.data(account: "agentd-profile.\(targetID)"), reuse ? Data("fixture-b".utf8) : nil)
        }
    }

    func testExternalPairingRejectedRollbackNeverExposesCandidateForSavedProfile() async throws {
        let keychain = TestKeychainOperations()
        let defaults = try XCTUnwrap(PairingMemoryDefaults(suiteName: UUID().uuidString))
        let app = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: keychain), prefersLocalConnection: false,
            routeProbe: { _, _, _ in },
            routeVersionProbe: { _, _, _ in
                VersionResponse(name: "agentd", version: "test", installationID: "installation-b")
            }
        )
        let target = try await saveProfile("b", in: app)
        let original = try await saveProfile("a", in: app)
        let previous = try await app.credentialVault.token(for: target.id)
        let prepared = try await app.prepareConnectionSettings(
            endpoint: "https://replacement.invalid", token: UUID().uuidString,
            selection: .externalPairing(expectedInstallationID: nil)
        )
        XCTAssertTrue(previous != prepared.token)
        let writes = keychain.updateCallCount
        do {
            _ = try await app.commitConnectionSettings(prepared) {
                // 候选已经写入，此后假后端持续拒绝一切写入。不能靠第二次写入一定成功来恢复。
                guard keychain.updateCallCount > writes else { return true }
                keychain.forcedUpdateStatus = errSecInteractionNotAllowed
                keychain.forcedAddStatus = errSecInteractionNotAllowed
                keychain.forcedDeleteStatus = errSecInteractionNotAllowed
                return false
            }
            XCTFail("被取消的配对不应提交")
        } catch {
            let message = error is CancellationError ? app.lastError : error.localizedDescription
            XCTAssertTrue(message?.isEmpty == false, "回滚失败必须能向用户报告，不能静默取消")
            XCTAssertTrue(message?.contains(prepared.token) != true && message?.contains(previous) != true)
        }
        XCTAssertGreaterThan(keychain.updateCallCount, writes + 1)
        XCTAssertEqual(app.activeConnectionProfile, original)
        XCTAssertEqual(app.connectionProfiles.first { $0.id == target.id }?.endpoint, target.endpoint)
        let cached = try? await app.credentialVault.token(for: target.id)
        XCTAssertTrue(cached == nil || cached?.isEmpty == true || cached == previous, "旧档案不能缓存候选凭据")
        await app.credentialVault.clearMemory()
        let descriptor = try? await app.hostProbeDescriptor(profileID: target.id)
        XCTAssertTrue(descriptor == nil || descriptor?.token == previous, "清掉缓存后也不能向旧地址发送候选凭据")
    }

    func testPendingCredentialWriteBlocksConcurrentReadsButLeavesOtherProfilesUsable() async throws {
        let keychain = TestKeychainOperations()
        let defaults = try XCTUnwrap(PairingMemoryDefaults(suiteName: UUID().uuidString))
        let app = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain), prefersLocalConnection: false)
        let other = try await saveProfile("a", in: app)
        let target = try await saveProfile("b", in: app)
        let prior = try await app.credentialVault.token(for: target.id)
        // 直接停在 Vault 已返回、主线程尚未发布新档案的窗口。
        let receipt = try await app.credentialVault.save(UUID().uuidString, for: target.id)
        let descriptor = try? await app.hostProbeDescriptor(profileID: target.id)
        XCTAssertTrue(descriptor == nil)
        let unaffected = try await app.hostProbeDescriptor(profileID: other.id)
        XCTAssertEqual(unaffected.profileID, other.id)
        try await app.credentialVault.rollback(receipt, profileID: target.id)
        let restored = try await app.hostProbeDescriptor(profileID: target.id)
        XCTAssertTrue(restored.token == prior)
        let reopened = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain), prefersLocalConnection: false)
        XCTAssertEqual(reopened.activeConnectionProfileID, target.id)
        XCTAssertTrue(reopened.token == prior)
    }

    func testInAppScanRepairsQuarantinedInstallationAfterRelaunch() async throws {
        let defaults = try XCTUnwrap(PairingMemoryDefaults(suiteName: UUID().uuidString))
        let (initial, original, keychain) = makeIdentityStores(defaults: defaults)
        _ = try await initial.applyPairingURL(Self.tokenLink)
        let saved = try XCTUnwrap(original.activeConnectionProfile)
        // 模拟写入后、档案提交前进程退出，保留隔离标记和未提交的候选凭据。
        _ = try await original.credentialVault.save(UUID().uuidString, for: saved.id)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PairingIdentityURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (scanner, reopened) = makeStores(
            routeProbe: nil, agentAPISession: session, keychain: keychain, defaults: defaults
        )
        XCTAssertNil(reopened.activeConnectionProfile)
        XCTAssertFalse(reopened.isConfigured)
        await XCTAssertThrowsErrorAsync(try await scanner.switchConnectionProfile(id: saved.id)) {
            XCTAssertEqual($0 as? HostCredentialRecoveryRequired, .blockedRead)
        }

        // 设置页未选中电脑时，扫描和粘贴都会走此入口。
        _ = try await scanner.applyPairingURL(Self.tokenLink)

        XCTAssertEqual(reopened.activeConnectionProfileID, saved.id)
        XCTAssertEqual(reopened.connectionProfiles.count, 1)
        let restored = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: keychain), prefersLocalConnection: false
        )
        XCTAssertEqual(restored.activeConnectionProfileID, saved.id)
        XCTAssertTrue(restored.isConfigured)
        XCTAssertTrue(restored.token == original.token)
    }

    func testInAppScanStillRejectsOrdinaryDuplicateWithoutCurrentHost() async throws {
        let (store, app, _) = makeIdentityStores()
        _ = try await store.applyPairingURL(Self.tokenLink)
        let saved = try XCTUnwrap(app.activeConnectionProfile)
        _ = try await saveProfile(UUID().uuidString, in: app)
        try await store.clearCurrentConnectionProfile()
        XCTAssertNil(app.activeConnectionProfile)

        await XCTAssertThrowsErrorAsync(try await store.applyPairingURL(Self.tokenLink)) {
            XCTAssertEqual($0 as? ConnectionProfileError, .duplicateInstallation(profileName: saved.displayName))
        }
        XCTAssertNil(app.activeConnectionProfile)
        XCTAssertEqual(app.connectionProfiles, [saved])
    }

    func testQuarantinedHostDoesNotAllowTakingOverAnotherSavedInstallation() async throws {
        let defaults = try XCTUnwrap(PairingMemoryDefaults(suiteName: UUID().uuidString))
        let (store, app, keychain) = makeIdentityStores(defaults: defaults)
        _ = try await store.applyPairingURL(Self.tokenLink)
        let healthy = try XCTUnwrap(app.activeConnectionProfile)
        let interrupted = try await saveProfile(UUID().uuidString, in: app)
        _ = try await app.credentialVault.save(UUID().uuidString, for: interrupted.id)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PairingIdentityURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (scanner, reopened) = makeStores(
            routeProbe: nil, agentAPISession: session, keychain: keychain, defaults: defaults
        )
        XCTAssertNil(reopened.activeConnectionProfile)
        let original = reopened.connectionProfiles
        await XCTAssertThrowsErrorAsync(try await scanner.applyPairingURL(Self.tokenLink)) {
            XCTAssertEqual($0 as? ConnectionProfileError, .duplicateInstallation(profileName: healthy.displayName))
        }
        XCTAssertEqual(reopened.connectionProfiles, original)
        XCTAssertNil(reopened.activeConnectionProfile)
        XCTAssertTrue(reopened.needsCredentialRepair(for: interrupted.id))
        XCTAssertFalse(reopened.needsCredentialRepair(for: healthy.id))
    }

    func testInvalidCredentialRollbackStaysBlockedOnRelaunchUntilVerifiedCommit() async throws {
        for hasPrevious in [true, false] {
            let keychain = TestKeychainOperations()
            let defaults = try XCTUnwrap(PairingMemoryDefaults(suiteName: UUID().uuidString))
            func launch() -> AppStore {
                AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain), prefersLocalConnection: false)
            }
            let original = launch()
            let saved = try await saveProfile("b", in: original)
            if !hasPrevious {
                try await original.credentialVault.delete(profileID: saved.id)
            }
            func verified() -> PreparedConnectionSettings {
                PreparedConnectionSettings(
                    endpoint: "https://updated.invalid", token: UUID().uuidString,
                    profileTarget: .existingProfile(id: saved.id), installationID: saved.installationID
                )
            }
            let rejected = verified()
            let writes = keychain.updateCallCount
            do {
                _ = try await original.commitConnectionSettings(rejected) {
                    guard keychain.updateCallCount > writes else { return true }
                    keychain.forcedUpdateStatus = errSecInteractionNotAllowed
                    keychain.forcedDeleteStatus = errSecInteractionNotAllowed
                    return false
                }
                XCTFail("取消外链后不能提交")
            } catch {
                XCTAssertFalse(error is CancellationError, "凭据未能恢复，需要报告")
            }
            XCTAssertEqual(original.activeConnectionProfile, saved)
            let reads = keychain.copyCallCount
            let reopened = launch()
            XCTAssertFalse(reopened.isConfigured)
            XCTAssertNil(reopened.activeConnectionProfile)
            XCTAssertEqual(reopened.connectionProfiles, [saved])
            let link = try? await reopened.connectionTransferLink(profileID: saved.id)
            XCTAssertTrue(link == nil, "隔离期间不允许生成转移链接")
            XCTAssertEqual(keychain.copyCallCount, reads, "冷启动及读取都应在访问钥匙串前停止")

            keychain.forcedUpdateStatus = nil
            keychain.forcedDeleteStatus = nil
            let retry = verified()
            await XCTAssertThrowsErrorAsync(try await reopened.commitConnectionSettings(retry, isStillCurrent: { false })) {
                XCTAssertTrue($0 is CancellationError)
            }
            XCTAssertFalse(launch().isConfigured, "重新验证又取消时，不能解除隔离")
            let repaired = verified()
            _ = try await reopened.commitConnectionSettings(repaired)
            let restored = launch()
            XCTAssertEqual(restored.activeConnectionProfileID, saved.id)
            XCTAssertEqual(restored.endpoint, repaired.endpoint)
            let descriptor = try await restored.hostProbeDescriptor(profileID: saved.id)
            XCTAssertTrue(descriptor.token == repaired.token)
        }
    }

    func testExternalLinkDiscardsCandidateWhenSavedProfilesChangeDuringPreparation() async throws {
        let gate = RouteProbeGate()
        let (store, app) = makeStores(routeProbe: { _, _, _ in try await gate.wait() })
        let saved = try await saveProfile("a", in: app)
        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        defer { gate.fail(CancellationError()) }
        try await waitUntil { gate.isWaiting }
        XCTAssertTrue(try app.renameConnectionProfile(id: saved.id, displayName: "Edited"))
        gate.pass()
        await opening.value

        XCTAssertEqual(app.activeConnectionProfileID, saved.id)
        XCTAssertEqual(app.connectionProfiles.map(\.displayName), ["Edited"])
        XCTAssertNil(app.lastError)
    }

    func testCurrentComputerNameProbeDoesNotCancelExternalLinkForAnotherInstallation() async throws {
        let gate = RouteProbeGate()
        defer { gate.fail(CancellationError()) }
        let (store, app, _) = makeIdentityStores(routeProbe: { _, _, _ in try await gate.wait() })
        let saved = try await saveProfile("a", in: app)
        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }
        app.refreshConnectionProfileHostMetadata(
            profileID: saved.id, expectedRevision: saved.revision,
            version: VersionResponse(
                name: "agentd", version: "test", installationID: saved.installationID, deviceName: "Second Studio"
            )
        )
        gate.pass()
        await opening.value

        XCTAssertNil(app.lastError)
        XCTAssertEqual(app.activeConnectionProfile?.installationID, "fixture-installation")
        XCTAssertEqual(app.connectionProfiles.count, 2)
        let prior = try XCTUnwrap(app.connectionProfiles.first { $0.id == saved.id })
        XCTAssertEqual(prior.installationID, saved.installationID)
        XCTAssertEqual(prior.hostDeviceName, "Second Studio")
    }

    func testFailedExternalPairingAppliesDeferredNameWithoutLosingPlatformOrFailure() async throws {
        let gate = RouteProbeGate()
        defer { gate.fail(CancellationError()) }
        let (store, app, _) = makeIdentityStores(routeProbe: { _, _, _ in try await gate.wait() })
        let saved = try await saveProfile("a", in: app, displayName: "")
        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }
        app.refreshConnectionProfileHostMetadata(
            profileID: saved.id, expectedRevision: saved.revision,
            version: VersionResponse(
                name: "agentd", version: "test", installationID: saved.installationID, deviceName: "Current Studio"
            )
        )
        app.rememberHostPlatform(.windows, profileID: saved.id, expectedRevision: saved.revision)
        let failure = URLError(.cannotConnectToHost)
        gate.fail(failure)
        await opening.value

        XCTAssertEqual(app.lastError, failure.localizedDescription)
        XCTAssertEqual(app.activeConnectionProfileID, saved.id)
        XCTAssertEqual(app.activeConnectionProfile?.hostPlatform, .windows)
        XCTAssertEqual(app.activeConnectionProfile?.hostDeviceName, "Current Studio")
        XCTAssertEqual(app.activeHostState.displayName, "Current Studio")
        XCTAssertEqual(app.activeConnectionProfile?.revision, saved.revision + 1)
    }

    func testDeferredNameCannotOverwriteManualEditDuringExternalPairing() async throws {
        let gate = RouteProbeGate()
        defer { gate.fail(CancellationError()) }
        let (store, app, _) = makeIdentityStores(routeProbe: { _, _, _ in try await gate.wait() })
        let saved = try await saveProfile("a", in: app)
        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }
        app.refreshConnectionProfileHostMetadata(
            profileID: saved.id, expectedRevision: saved.revision,
            version: VersionResponse(
                name: "agentd", version: "test", installationID: saved.installationID, deviceName: "Old Studio"
            )
        )
        try app.renameConnectionProfile(id: saved.id, displayName: "Edited Studio")
        gate.pass()
        await opening.value

        XCTAssertNil(app.lastError)
        XCTAssertEqual(app.activeConnectionProfileID, saved.id)
        XCTAssertEqual(app.activeConnectionProfile?.displayName, "Edited Studio")
        XCTAssertEqual(app.activeConnectionProfile?.hostDeviceName, saved.hostDeviceName)
        XCTAssertEqual(app.activeConnectionProfile?.revision, saved.revision + 1)
    }

    func testExternalPairingPreservesBackgroundPlatformUpdate() async throws {
        let gate = RouteProbeGate()
        defer { gate.fail(CancellationError()) }
        let (store, app, _) = makeIdentityStores(routeProbe: { _, _, _ in try await gate.wait() })
        var saved = try await saveProfile("a", in: app)
        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }

        // 主机探活补齐平台不改变档案 revision，也不代表用户改选或编辑了电脑。
        XCTAssertNotEqual(saved.hostPlatform, .windows)
        app.rememberHostPlatform(.windows, profileID: saved.id, expectedRevision: saved.revision)
        saved.hostPlatform = .windows
        XCTAssertEqual(app.activeConnectionProfile, saved)
        gate.pass()
        await opening.value

        XCTAssertNil(app.lastError)
        XCTAssertEqual(app.activeConnectionProfile?.installationID, "fixture-installation")
        XCTAssertNotEqual(app.activeConnectionProfileID, saved.id)
        XCTAssertEqual(app.connectionProfiles.count, 2)
        XCTAssertEqual(app.connectionProfiles.first { $0.id == saved.id }, saved)
    }

    func testUnsuccessfulExternalPairingKeepsNewLiveConnection() async throws {
        let failure = URLError(.cannotConnectToHost)
        let outcomes: [(error: Error, message: String?)] = [
            (failure, failure.localizedDescription), (CancellationError(), nil)
        ]
        for outcome in outcomes {
            let gate = RouteProbeGate()
            defer { gate.fail(CancellationError()) }
            let (store, app, _) = makeIdentityStores(routeProbe: { _, _, _ in try await gate.wait() })
            let saved = try await saveProfile("a", in: app)
            app.connectionStatus = .testing
            let opening = Task { await store.openPairingLink(Self.tokenLink) }
            try await waitUntil { gate.isWaiting }

            app.markLiveConnectionEstablished()
            let liveStatus = app.connectionStatus
            let revision = app.connectionStatusRevision
            XCTAssertTrue(liveStatus.isConnected)
            gate.fail(outcome.error)
            await opening.value

            XCTAssertEqual(app.activeConnectionProfile, saved)
            XCTAssertEqual(app.connectionProfiles, [saved])
            XCTAssertEqual(app.connectionStatus, liveStatus)
            XCTAssertEqual(app.connectionStatusRevision, revision)
            XCTAssertEqual(app.lastError, outcome.message)
            XCTAssertEqual(store.pairingLinkAttempt, .idle)
        }
    }

    func testFailedInAppAddCannotResurrectCancelledCurrentPreflight() async throws {
        try await checkFailedInAppAdd(preflightFinishesFirst: true)
    }

    func testFailedInAppAddDoesNotInvalidatePendingCurrentPreflight() async throws {
        try await checkFailedInAppAdd(preflightFinishesFirst: false)
    }

    private func checkFailedInAppAdd(preflightFinishesFirst: Bool) async throws {
        let current = RouteProbeGate()
        let candidate = RouteProbeGate()
        defer {
            current.fail(CancellationError())
            candidate.fail(CancellationError())
        }
        let target = "https://candidate.example.invalid"
        let (store, app, _) = makeIdentityStores(routeProbe: { endpoint, _, _ in
            if endpoint == target {
                try await candidate.wait()
            } else {
                try await current.wait()
            }
        })
        let original = try await saveProfile("a", in: app)
        app.connectionStatus = .failed("timeout")
        app.lastError = "timeout"
        let preflight = Task { await app.preflightConnection(force: true) }
        try await waitUntil { current.isWaiting }
        XCTAssertEqual(app.connectionStatus, .testing)
        let adding = Task {
            try await store.addConnectionProfile(endpoint: target, token: UUID().uuidString, displayName: "Candidate")
        }
        try await waitUntil { candidate.isWaiting }
        func finishPreflight() async {
            preflight.cancel()
            current.fail(CancellationError())
            _ = await preflight.value
            XCTAssertEqual(app.connectionStatus, .failed("timeout"))
        }
        if preflightFinishesFirst { await finishPreflight() }
        let revision = app.connectionStatusRevision
        candidate.fail(URLError(.cannotConnectToHost))
        do {
            _ = try await adding.value
            XCTFail("不可达的候选不应提交")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotConnectToHost)
        }
        XCTAssertNil(store.inFlightConnectionChangeGeneration)
        XCTAssertEqual(app.activeConnectionProfile, original)
        XCTAssertEqual(app.connectionStatusRevision, revision, "新增失败不能改写原机预检的版本")
        if !preflightFinishesFirst {
            XCTAssertEqual(app.connectionStatus, .testing)
            await finishPreflight()
        }
        XCTAssertEqual(app.connectionStatus, .failed("timeout"), "原机预检已退出，不能恢复到检测中")
        XCTAssertEqual(app.lastError, "timeout")
    }

    func testFailedExternalPairingKeepsCurrentProbeAndCredentialTermination() async throws {
        let failure = URLError(.cannotConnectToHost)
        for terminated in [false, true] {
            let gate = RouteProbeGate()
            defer { gate.fail(CancellationError()) }
            let (store, app, _) = makeIdentityStores(routeProbe: { _, _, _ in try await gate.wait() })
            _ = try await saveProfile("a", in: app)
            app.connectionStatus = .testing
            let opening = Task { await store.openPairingLink(Self.tokenLink) }
            try await waitUntil { gate.isWaiting }
            if terminated { app.markCredentialsInvalid() }
            let status = app.connectionStatus
            let revision = app.connectionStatusRevision
            let expectedMessage = terminated ? app.lastError : failure.localizedDescription
            gate.fail(failure)
            await opening.value

            XCTAssertEqual(app.connectionStatus, status)
            XCTAssertEqual(app.connectionStatusRevision, revision)
            XCTAssertEqual(app.requiresRePairing, terminated)
            XCTAssertEqual(app.lastError, expectedMessage)
        }
    }

    func testExternalPairingRetainsRefreshedTargetPlatformWhenVersionOmitsIt() async throws {
        let (_, app, _) = makeIdentityStores()
        let target = try await saveProfile("b", in: app)
        _ = try await saveProfile("a", in: app)
        let prepared = try await app.preparePairingURL(
            Self.tokenLink, selection: .externalPairing(expectedInstallationID: nil)
        )
        XCTAssertEqual(prepared.hostPlatform, .unknown)

        // 提交门在写入返回后执行，在这里确定性地插入探活结果。
        try await app.commitConnectionSettings(prepared) {
            app.rememberHostPlatform(.linux, profileID: target.id, expectedRevision: target.revision)
            return true
        }

        XCTAssertEqual(app.activeConnectionProfileID, target.id)
        XCTAssertEqual(app.activeConnectionProfile?.hostPlatform, .linux)
    }

    func testIdentityErrorsDistinguishEqualDisplayNamesAcrossMethods() async throws {
        let (store, app, _) = makeIdentityStores()
        let saved = try await saveProfile("b", in: app, endpoint: "https://studio.example")
        let current = try await saveProfile("a", in: app, endpoint: "http://localhost:8787")
        let original = app.connectionProfiles

        XCTAssertThrowsError(try app.validateInstallationIdentity(actual: "other", for: current)) { error in
            let title = "Studio · \(HostSwitchConnectionMethod.local.displayTitle)"
            XCTAssertEqual(error as? ConnectionProfileError, .installationIdentityMismatch(profileName: title))
        }
        await XCTAssertThrowsErrorAsync(
            try await store.addConnectionProfile(pairingURL: Self.tokenLink, displayName: "New")
        ) { error in
            XCTAssertEqual(error as? ConnectionProfileError, .duplicateInstallation(profileName: "Studio · HTTPS"))
        }
        XCTAssertEqual(saved.displayName, current.displayName)
        XCTAssertEqual(app.activeConnectionProfileID, current.id)
        XCTAssertEqual(app.connectionProfiles, original)
    }

    func testDuplicateAndWrongComputerErrorsUseTheSavedProfileOrdinal() async throws {
        let (store, app, _) = makeIdentityStores()
        _ = try await saveProfile("a", in: app)
        let saved = try await saveProfile("b", in: app)
        let active = try await saveProfile("c", in: app)
        let profiles = app.connectionProfiles

        await XCTAssertThrowsErrorAsync(try await store.applyPairingURL(Self.tokenLink)) { error in
            XCTAssertEqual(error as? ConnectionProfileError, .installationIdentityMismatch(profileName: "Studio (3)"))
        }
        await XCTAssertThrowsErrorAsync(
            try await store.addConnectionProfile(pairingURL: Self.tokenLink, displayName: "New")
        ) { error in
            XCTAssertEqual(error as? ConnectionProfileError, .duplicateInstallation(profileName: "Studio (2)"))
        }
        XCTAssertEqual(saved.displayName, "Studio")
        XCTAssertEqual(app.activeConnectionProfileID, active.id)
        XCTAssertEqual(app.connectionProfiles, profiles)
    }

    func testExplicitRepairAndAddStillRejectWrongOrDuplicateInstallation() async throws {
        let (store, app, _) = makeIdentityStores()
        let saved = try await saveProfile("b", in: app, displayName: "Personal name")
        let original = try await saveProfile("a", in: app)
        let profiles = app.connectionProfiles

        await XCTAssertThrowsErrorAsync(try await store.applyPairingURL(Self.tokenLink)) { error in
            XCTAssertEqual(error as? ConnectionProfileError, .installationIdentityMismatch(profileName: original.displayName))
        }
        await XCTAssertThrowsErrorAsync(
            try await store.addConnectionProfile(pairingURL: Self.tokenLink, displayName: "New")
        ) { error in
            XCTAssertEqual(error as? ConnectionProfileError, .duplicateInstallation(profileName: saved.displayName))
        }
        XCTAssertEqual(app.activeConnectionProfileID, original.id)
        XCTAssertEqual(app.connectionProfiles, profiles)
    }

    func testCancelledExternalPairingKeepsSavedConnectionAndPriorError() async throws {
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in throw URLError(.cancelled) })
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.30:8787",
            token: "existing-token"
        ))
        appStore.markLiveConnectionEstablished()
        let savedProfile = try XCTUnwrap(appStore.activeConnectionProfile)
        let previousStatus = appStore.connectionStatus
        appStore.lastError = "existing feedback"

        await store.openPairingLink(Self.tokenLink)

        XCTAssertEqual(appStore.activeConnectionProfile?.id, savedProfile.id)
        XCTAssertEqual(appStore.connectionProfiles, [savedProfile])
        XCTAssertEqual(appStore.connectionStatus, previousStatus)
        XCTAssertEqual(appStore.lastError, "existing feedback")
        XCTAssertEqual(store.pairingLinkAttempt, .idle)
        XCTAssertNil(store.lastPairingLinkRoute)
    }

    func testCancelledPairingRetryRestoresPreviouslyDisplayedFailure() async throws {
        let gate = RouteProbeGate()
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in try await gate.wait() })
        await store.openPairingLink(Self.expiredTicketLink)
        let priorMessage = try XCTUnwrap(appStore.lastError)
        XCTAssertEqual(store.pairingLinkAttempt, .failed(priorMessage))
        store.pairingLinkAttempt = .idle  // 首次配对页消费错误后会重置该状态。
        let lanLink = try XCTUnwrap(URL(
            string: "mimiremote://pair?endpoint=http%3A%2F%2F192.168.1.20%3A8787&token=test-token"
        ))

        let opening = Task { await store.openPairingLink(lanLink) }
        try await waitUntil { gate.isWaiting }
        XCTAssertEqual(store.lastPairingLinkRoute, .lan)
        gate.fail(URLError(.cancelled))
        await opening.value

        XCTAssertEqual(store.pairingLinkAttempt, .failed(priorMessage))
        XCTAssertEqual(store.lastPairingLinkRoute, .tailscale)
        XCTAssertEqual(appStore.connectionStatus, .failed(priorMessage))
        XCTAssertEqual(appStore.lastError, priorMessage)
    }

    func testCancelledPairingDoesNotPublishHiddenPreflightFailure() async throws {
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in throw URLError(.cancelled) })
        let message = "local preflight feedback"
        appStore.connectionStatus = .failed(message)
        appStore.lastError = message

        await store.openPairingLink(Self.tokenLink)

        XCTAssertEqual(store.pairingLinkAttempt, .idle)
        XCTAssertNil(store.lastPairingLinkRoute)
        XCTAssertNil(store.lastPairingOnboardingError)
        XCTAssertEqual(appStore.connectionStatus, .failed(message))
        XCTAssertEqual(appStore.lastError, message)
    }

    func testOlderCancelledSameRoutePairingDoesNotReplaceNewerProgress() async throws {
        let gate = RouteProbeGate()
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in try await gate.wait() })
        store.suspendForBackground()

        let older = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { store.foregroundResumeWaiters.count == 1 }
        let newer = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { store.foregroundResumeWaiters.count == 2 }

        older.cancel()
        await older.value
        XCTAssertEqual(store.pairingLinkAttempt, .connecting)
        XCTAssertEqual(store.lastPairingLinkRoute, .tailscale)
        XCTAssertNil(appStore.lastError)

        await store.resumeFromForeground()
        try await waitUntil { gate.isWaiting }
        gate.fail(URLError(.cancelled))
        await newer.value
        XCTAssertEqual(store.pairingLinkAttempt, .idle)
        XCTAssertNil(store.lastPairingLinkRoute)
        XCTAssertNil(appStore.lastError)
    }

    func testAdmittedPairingKeepsFeedbackWhenAnotherLinkArrives() async throws {
        let gate = RouteProbeGate()
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in try await gate.wait() })
        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }

        await store.openPairingLink(Self.expiredTicketLink)
        XCTAssertEqual(store.pairingLinkAttempt, .connecting)
        XCTAssertEqual(store.lastPairingLinkRoute, .tailscale)
        XCTAssertNil(appStore.lastError)

        gate.fail(URLError(.cannotConnectToHost))
        await opening.value
        XCTAssertEqual(store.pairingLinkAttempt, .failed(URLError(.cannotConnectToHost).localizedDescription))
    }

    func testNewPairingWaitsForRetiredPreparationAndCommits() async throws {
        let gate = RouteProbeGate()
        let firstEndpoint = "http://100.64.0.1:8787"
        let secondEndpoint = "http://192.168.1.20:8787"
        var probedEndpoints: [String] = []
        let (store, appStore) = makeStores(routeProbe: { endpoint, _, _ in
            probedEndpoints.append(endpoint)
            if endpoint == firstEndpoint {
                try await gate.wait()
            }
        })
        let older = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }
        store.suspendForBackground()
        await store.resumeFromForeground()

        let lanLink = try XCTUnwrap(URL(
            string: "mimiremote://pair?endpoint=http%3A%2F%2F192.168.1.20%3A8787&token=test-token"
        ))
        let newer = Task { await store.openPairingLink(lanLink) }
        try await waitUntil { !store.connectionSwitchSupersession.idleWaiters.isEmpty }
        XCTAssertEqual(store.pairingLinkAttempt, .connecting)
        XCTAssertEqual(store.lastPairingLinkRoute, .lan)
        XCTAssertEqual(probedEndpoints, [firstEndpoint])

        gate.fail(AgentAPIError.credentialsInvalid(status: 401))
        await older.value
        await newer.value

        XCTAssertEqual(probedEndpoints, [firstEndpoint, secondEndpoint])
        XCTAssertEqual(appStore.connectionProfiles.map(\.endpoint), [secondEndpoint])
        XCTAssertEqual(store.pairingLinkAttempt, .idle)
        XCTAssertNil(store.lastPairingLinkRoute)
        XCTAssertNil(appStore.lastError)
    }

    func testCancellingLinkWaitingForRetiredPreparationReleasesWaiter() async throws {
        let gate = RouteProbeGate()
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in try await gate.wait() })
        let older = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }
        store.suspendForBackground()
        await store.resumeFromForeground()

        let waiting = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { !store.connectionSwitchSupersession.idleWaiters.isEmpty }
        waiting.cancel()
        await waiting.value
        XCTAssertTrue(store.connectionSwitchSupersession.idleWaiters.isEmpty)
        XCTAssertEqual(store.pairingLinkAttempt, .idle)
        XCTAssertNil(store.lastPairingLinkRoute)

        gate.fail(URLError(.cannotConnectToHost))
        await older.value
        XCTAssertNil(appStore.lastError)
        XCTAssertEqual(appStore.connectionStatus, .idle)
    }

    func testSuspendedPairingDiscardsLateCredentialFailure() async throws {
        let gate = RouteProbeGate()
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in try await gate.wait() })
        await store.openPairingLink(Self.expiredTicketLink)
        let oldMessage = try XCTUnwrap(appStore.lastError)
        XCTAssertEqual(store.pairingLinkAttempt, .failed(oldMessage))
        store.pairingLinkAttempt = .idle

        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }

        store.suspendForBackground()
        await store.resumeFromForeground()
        let currentMessage = "updated foreground feedback"
        appStore.connectionStatus = .failed(currentMessage)
        appStore.lastError = currentMessage
        gate.fail(AgentAPIError.credentialsInvalid(status: 401))
        await opening.value

        XCTAssertEqual(store.pairingLinkAttempt, .idle)
        XCTAssertNil(store.lastPairingLinkRoute)
        XCTAssertNil(store.lastPairingOnboardingError)
        XCTAssertEqual(appStore.connectionStatus, .failed(currentMessage))
        XCTAssertEqual(appStore.lastError, currentMessage)
        XCTAssertTrue(appStore.connectionProfiles.isEmpty)
    }

    func testCurrentPairingReportsCredentialFailureRacingTaskCancellation() async throws {
        let gate = RouteProbeGate()
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in try await gate.wait() })
        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }

        opening.cancel()
        let failure = AgentAPIError.credentialsInvalid(status: 401)
        gate.fail(failure)
        await opening.value

        XCTAssertEqual(store.pairingLinkAttempt, .failed(failure.localizedDescription))
        XCTAssertEqual(appStore.connectionStatus, .failed(failure.localizedDescription))
        XCTAssertEqual(appStore.lastError, failure.localizedDescription)
    }

    func testSettingsResetPreventsOldPairingFeedbackRestore() async throws {
        let gate = RouteProbeGate()
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in try await gate.wait() })
        await store.openPairingLink(Self.expiredTicketLink)
        let opening = Task { await store.openPairingLink(Self.tokenLink) }
        try await waitUntil { gate.isWaiting }

        store.resetConnectionForSettingsChange()
        appStore.connectionStatus = .failed("updated connection feedback")
        appStore.lastError = "updated connection feedback"
        gate.fail(URLError(.cancelled))
        await opening.value

        XCTAssertEqual(store.pairingLinkAttempt, .idle)
        XCTAssertNil(store.lastPairingLinkRoute)
        XCTAssertEqual(appStore.connectionStatus, .failed("updated connection feedback"))
        XCTAssertEqual(appStore.lastError, "updated connection feedback")
    }

    func testConfiguredAppLeavesFirstConnectionPageStateUntouched() async throws {
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in })
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.30:8787",
            token: "existing-token"
        ))

        await store.openPairingLink(Self.expiredTicketLink)

        XCTAssertEqual(store.pairingLinkAttempt, .idle, "已有电脑时由设备页显示全局错误，首次配对页的状态不能残留")
        XCTAssertEqual(appStore.lastError, PairingLinkError.expired.localizedDescription)
    }

    /// 忘记当前电脑后只剩其它电脑时，设备页没有当前电脑卡片显示全局错误，
    /// 外部链接配对失败只能经 `pairingLinkAttempt` 交给页面，否则用户看不到任何反馈（#959）。
    func testFailureWithoutCurrentComputerIsPublishedEvenWhenOtherComputersAreSaved() async throws {
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in })
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.30:8787",
            token: "other-token"
        ))
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.31:8787",
            token: "current-token",
            profileTarget: .newProfile(id: UUID().uuidString, displayName: "Current")
        ))
        try await store.clearCurrentConnectionProfile()
        XCTAssertNil(appStore.activeConnectionProfile)
        XCTAssertFalse(appStore.connectionProfiles.isEmpty)

        await store.openPairingLink(Self.expiredTicketLink)

        XCTAssertEqual(store.pairingLinkAttempt, .failed(PairingLinkError.expired.localizedDescription))
        XCTAssertEqual(store.lastPairingLinkRoute, .tailscale)
    }

    func testFailedLANPairingLinkRecordsLANRouteAndClearsAfterSuccess() async throws {
        let lanLink = URL(
            string: "mimiremote://pair?endpoint=http%3A%2F%2F192.168.1.20%3A8787&token=test-token"
        )!
        var shouldFail = true
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in
            if shouldFail {
                throw URLError(.cannotConnectToHost)
            }
        })

        await store.openPairingLink(lanLink)
        XCTAssertEqual(store.lastPairingLinkRoute, .lan)
        XCTAssertEqual(
            ConnectionFailureGuidance.friendlyMessage(
                from: try XCTUnwrap(appStore.lastError),
                route: store.lastPairingLinkRoute
            ),
            L10n.text("ui.connection_failure_guidance_lan")
        )

        shouldFail = false
        await store.openPairingLink(lanLink)
        XCTAssertNil(store.lastPairingLinkRoute)
    }

    func testBackgroundPairingLinkWaitsForForegroundResumeBeforeApplying() async throws {
        var probeCallCount = 0
        let (store, appStore) = makeStores(routeProbe: { _, _, _ in
            probeCallCount += 1
        })
        store.suspendForBackground()
        XCTAssertTrue(store.isAppInBackground)

        let opening = Task {
            await store.openPairingLink(Self.tokenLink, foregroundWaitTimeoutNanoseconds: 2_000_000_000)
        }
        try await waitUntil { store.pairingLinkAttempt == .connecting }
        XCTAssertEqual(probeCallCount, 0, "前台恢复落地前不应提前触发会被后台门禁取消的连接变更")

        await store.resumeFromForeground()
        await opening.value

        XCTAssertEqual(probeCallCount, 1)
        XCTAssertEqual(store.pairingLinkAttempt, .idle)
        XCTAssertTrue(appStore.isConfigured)
        XCTAssertEqual(appStore.connectionProfiles.count, 1)
    }

    func testLANPairingGuidanceMentionsMimiRelayWhenEntitlementIsActive() {
        let error = URLError(.cannotConnectToHost)
        let withMimi = ConnectionFailureGuidance.message(
            for: error,
            route: .lan,
            hasActiveMimiEntitlement: true
        )
        let withoutMimi = ConnectionFailureGuidance.message(
            for: error,
            route: .lan,
            hasActiveMimiEntitlement: false
        )

        XCTAssertEqual(withMimi, L10n.text("ui.connection_failure_guidance_lan_with_mimi"))
        XCTAssertEqual(withoutMimi, L10n.text("ui.connection_failure_guidance_lan"))
        XCTAssertNotEqual(withMimi, withoutMimi)
    }

    func testShortSchemeLANPairingURLResolvesToLANRoute() {
        let shortLAN = URL(string: "mimi://pair?endpoint=http%3A%2F%2F192.168.1.20%3A8787&token=t")!
        let standardLAN = URL(string: "mimiremote://pair?endpoint=http%3A%2F%2F192.168.1.20%3A8787&token=t")!

        XCTAssertEqual(ConnectionProfileRoute.fromPairingURL(shortLAN), .lan)
        XCTAssertEqual(ConnectionProfileRoute.fromPairingURL(standardLAN), .lan)
    }

    func testClaimPairingRetriesTransientTransportErrorAndStopsOnAuthError() async throws {
        var attempts = 0
        var sleepDelays: [UInt64] = []
        let expected = PairingClaimResponse(
            endpoint: "http://192.168.1.20:8787",
            token: "claimed-token",
            tailscaleDNSName: nil,
            tailscaleDeviceName: nil,
            tailcatAddress: nil
        )
        let claimed = try await AppStore.claimPairingWithRetry(
            maxAttempts: 3,
            retryDelaysNanoseconds: [10, 20],
            sleep: { sleepDelays.append($0) },
            operation: {
                attempts += 1
                if attempts == 1 {
                    throw URLError(.cannotConnectToHost)
                }
                return expected
            }
        )
        XCTAssertEqual(claimed, expected)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(sleepDelays, [10])

        var authAttempts = 0
        do {
            _ = try await AppStore.claimPairingWithRetry(
                maxAttempts: 3,
                retryDelaysNanoseconds: [10, 20],
                sleep: { _ in XCTFail("鉴权/过期等业务错误不应重试") },
                operation: { () async throws -> PairingClaimResponse in
                    authAttempts += 1
                    throw PairingLinkError.expired
                }
            )
            XCTFail("应立即抛出 PairingLinkError.expired")
        } catch let error as PairingLinkError {
            XCTAssertEqual(error, .expired)
            XCTAssertEqual(authAttempts, 1)
        }
    }

    func testClaimPairing401TicketErrorsPreserveSavedConnectedProfileAndSurfaceTypedGuidance() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ExternalPairingClaimStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let (store, appStore) = makeStores(routeProbe: { _, _, _ in }, agentAPISession: session)
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.30:8787",
            token: "existing-token"
        ))
        appStore.markLiveConnectionEstablished()
        let savedProfileID = try XCTUnwrap(appStore.activeConnectionProfileID)
        XCTAssertTrue(appStore.connectionStatus.isConnected)

        let liveTicketURL = try XCTUnwrap(URL(
            string: "mimiremote://pair?endpoint=http%3A%2F%2F100.64.0.99%3A8787"
                + "&issued_at=2026-07-23T10%3A00%3A00Z&expires_at=4102444800&pair_sig=test-sig"
        ))

        // v1 HTTP 401 pair_ticket_expired must NOT delete profile, invalidate credentials, or drop connected status.
        ExternalPairingClaimStubURLProtocol.configure(
            statusCode: 401,
            contentType: "application/vnd.mimi.onboarding.v1+json",
            vary: "Accept",
            body: #"{"ok":false,"error":{"code":"pair_ticket_expired","step":"network_any","message":"expired","fix":{"kind":"retry"}}}"#
        )
        await store.openPairingLink(liveTicketURL)

        XCTAssertEqual(appStore.connectionProfiles.map(\.id), [savedProfileID])
        XCTAssertEqual(appStore.activeConnectionProfileID, savedProfileID)
        XCTAssertEqual(appStore.token, "existing-token")
        XCTAssertTrue(appStore.isConfigured)
        XCTAssertTrue(appStore.connectionStatus.isConnected)
        XCTAssertNil(appStore.connectionTermination)
        XCTAssertFalse(appStore.requiresRePairing)
        XCTAssertEqual(store.lastPairingOnboardingError?.code, "pair_ticket_expired")
        let expiredError = try XCTUnwrap(appStore.lastError)
        XCTAssertEqual(expiredError, L10n.text("ui.pairing_onboarding_pair_ticket_expired"))
        XCTAssertEqual(
            ConnectionFailureGuidance.friendlyMessage(from: expiredError, route: store.lastPairingLinkRoute),
            expiredError
        )
        XCTAssertFalse(expiredError.contains("{"))
        XCTAssertFalse(expiredError.contains("10 分钟"))

        // v1 HTTP 401 pair_clock_skew preserves saved profile and gives text Date & Time guidance (no App-Prefs:).
        ExternalPairingClaimStubURLProtocol.configure(
            statusCode: 401,
            contentType: "application/vnd.mimi.onboarding.v1+json",
            vary: "Accept",
            body: #"{"ok":false,"error":{"code":"pair_clock_skew","step":"network_any","message":"skew","fix":{"kind":"open_settings","target":"date_time"}}}"#
        )
        await store.openPairingLink(liveTicketURL)

        XCTAssertEqual(appStore.connectionProfiles.map(\.id), [savedProfileID])
        XCTAssertTrue(appStore.connectionStatus.isConnected)
        XCTAssertNil(appStore.connectionTermination)
        XCTAssertEqual(store.lastPairingOnboardingError?.code, "pair_clock_skew")
        let clockError = try XCTUnwrap(appStore.lastError)
        XCTAssertEqual(clockError, PairingErrorMapper.dateTimeInstructions)
        XCTAssertFalse(clockError.contains("App-Prefs:"))
        XCTAssertEqual(
            ConnectionFailureGuidance.friendlyMessage(from: clockError, route: store.lastPairingLinkRoute),
            clockError
        )

        // Legacy host 401 on /api/pair/claim still preserves saved profile and avoids credentialsInvalid.
        ExternalPairingClaimStubURLProtocol.configure(
            statusCode: 401,
            contentType: "application/json",
            vary: nil,
            body: #"{"error":"配对二维码已过期"}"#
        )
        await store.openPairingLink(liveTicketURL)

        XCTAssertEqual(appStore.connectionProfiles.map(\.id), [savedProfileID])
        XCTAssertTrue(appStore.connectionStatus.isConnected)
        XCTAssertNil(appStore.connectionTermination)
        XCTAssertEqual(store.lastPairingOnboardingError?.isLegacyFallback, true)
        XCTAssertEqual(appStore.lastError, L10n.text("ui.pairing_onboarding_pair_ticket_expired"))
    }

    func testLocalAutoPairingSurfacesLegacyLoopbackDenial() async throws {
        let suite = "ExternalPairingLinkTests.LocalClaim." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ExternalPairingClaimStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        ExternalPairingClaimStubURLProtocol.configure(
            statusCode: 403, contentType: "application/json", vary: nil,
            body: #"{"error":"本机自动配对仅允许 Mimi Mac 客户端通过 loopback 发起"}"#
        )
        let store = AppStore(
            defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: true, localAgentProbe: { _, _ in },
            localAgentPairingClaim: { endpoint, timeout in
                try await AgentAPIClient(endpoint: endpoint, token: "", session: session)
                    .claimLocalPairing(timeout: timeout).token
            }
        )
        let connected = await store.preflightConnection()
        XCTAssertFalse(connected)
        XCTAssertEqual(store.connectionStatus, .failed(L10n.text("ui.pairing_onboarding_pair_local_forbidden")))
        XCTAssertTrue(store.connectionProfiles.isEmpty)
    }

    func testFirstConnectionDeepLinkPropagates409And503TypedOnboardingErrors() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ExternalPairingClaimStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let (store, _) = makeStores(routeProbe: { _, _, _ in }, agentAPISession: session)
        let liveTicketURL = try XCTUnwrap(URL(
            string: "mimiremote://pair?endpoint=http%3A%2F%2F100.64.0.99%3A8787"
                + "&issued_at=2026-07-23T10%3A00%3A00Z&expires_at=4102444800&pair_sig=test-sig"
        ))

        ExternalPairingClaimStubURLProtocol.configure(
            statusCode: 409,
            contentType: "application/vnd.mimi.onboarding.v1+json",
            vary: "Accept",
            body: #"{"ok":false,"error":{"code":"workspace_confirmation_required","step":"workspace_root","message":"confirm","fix":{"kind":"choose_path","target":"workspace_root"}}}"#
        )
        await store.openPairingLink(liveTicketURL)
        XCTAssertEqual(store.lastPairingOnboardingError?.code, "workspace_confirmation_required")
        XCTAssertEqual(store.pairingLinkAttempt, .failed(L10n.text("ui.pairing_onboarding_desktop_workspace_guidance")))

        ExternalPairingClaimStubURLProtocol.configure(
            statusCode: 503,
            contentType: "application/vnd.mimi.onboarding.v1+json",
            vary: "Accept",
            body: #"{"ok":false,"error":{"code":"no_enabled_assistant","step":"assistant_any","message":"none","fix":{"kind":"open_url","url":"https://github.com/gaixianggeng/mimi-remote/blob/main/docs/quickstart.md"}}}"#
        )
        await store.openPairingLink(liveTicketURL)
        XCTAssertEqual(store.lastPairingOnboardingError?.code, "no_enabled_assistant")
        XCTAssertEqual(store.lastPairingOnboardingError?.action, .openURL(.guide))
        XCTAssertEqual(store.pairingLinkAttempt, .failed(L10n.text("ui.pairing_onboarding_no_enabled_assistant")))
    }

    private func accessibleButton(_ label: String, in root: UIView) -> NSObject? {
        var visited = Set<ObjectIdentifier>()

        func find(_ object: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
            if object.accessibilityLabel == label, object.accessibilityTraits.contains(.button) {
                return object
            }
            for case let child as NSObject in object.accessibilityElements ?? [] {
                if let match = find(child) { return match }
            }
            let count = object.accessibilityElementCount()
            if count != NSNotFound && count > 0 {
                for index in 0..<count {
                    if let child = object.accessibilityElement(at: index) as? NSObject,
                       let match = find(child) { return match }
                }
            }
            for subview in (object as? UIView)?.subviews ?? [] {
                if let match = find(subview) { return match }
            }
            return nil
        }

        return find(root)
    }

    private func ticketLink(endpoint: String) throws -> URL {
        var ticket = try XCTUnwrap(URLComponents(string: "mimiremote://pair"))
        ticket.queryItems = [
            URLQueryItem(name: "endpoint", value: endpoint),
            URLQueryItem(name: "issued_at", value: "2026-01-01T00:00:00Z"),
            URLQueryItem(name: "expires_at", value: "4102444800"),
            URLQueryItem(name: "pair_sig", value: "test-signature")
        ]
        return try XCTUnwrap(ticket.url)
    }

    private func saveProfile(
        _ id: String, in app: AppStore, displayName: String = "Studio", bound: Bool = true,
        endpoint: String? = nil
    ) async throws -> ConnectionProfile {
        try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: try endpoint ?? AppStore.pairingCredentials(from: Self.tokenLink).endpoint,
            token: "fixture-\(id)",
            profileTarget: .newProfile(id: "profile-\(id)", displayName: displayName),
            installationID: bound ? "installation-\(id)" : nil
        ))
        return try XCTUnwrap(app.activeConnectionProfile)
    }

    private func makeIdentityStores(
        defaults: UserDefaults? = nil,
        fault: PairingIdentityURLProtocol.Fault? = nil,
        routeProbe: ConnectionRouteProbe? = nil,
        gateway: @escaping () -> CodexAppServerTransport = makeAutoInitializingGatewayTransport
    ) -> (SessionStore, AppStore, TestKeychainOperations) {
        // 默认走正式身份校验及预热路径。需要控制时序时注入探测，HTTP 和网关始终隔离。
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PairingIdentityURLProtocol.self]
        if let fault { config.httpAdditionalHeaders = ["X-Fixture-Fault": fault.rawValue] }
        let session = URLSession(configuration: config)
        addTeardownBlock { session.invalidateAndCancel() }
        let keychain = TestKeychainOperations()
        let (store, app) = makeStores(
            routeProbe: routeProbe, agentAPISession: session, keychain: keychain, gateway: gateway, defaults: defaults
        )
        return (store, app, keychain)
    }

    private func isolatedDefaults() -> UserDefaults {
        let suiteName = "ExternalPairingLinkTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            fatalError("无法创建隔离测试 UserDefaults suite: \(suiteName)")
        }
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    private func makeStores(
        routeProbe: ConnectionRouteProbe?,
        agentAPISession: URLSession = .shared,
        keychain: TestKeychainOperations = TestKeychainOperations(),
        gateway: @escaping () -> CodexAppServerTransport = makeAutoInitializingGatewayTransport,
        defaults: UserDefaults? = nil
    ) -> (SessionStore, AppStore) {
        let appStore = AppStore(
            defaults: defaults ?? isolatedDefaults(),
            tokenStore: TokenStore(keychain: keychain),
            prefersLocalConnection: false,
            routeProbe: routeProbe,
            routeVersionProbe: routeProbe == nil ? nil : { _, _, _ in
                VersionResponse(name: "agentd", version: "test", installationID: "fixture-installation")
            },
            agentAPISession: agentAPISession,
            gatewayProbeTransportFactory: gateway,
            gatewayTransportFactory: gateway
        )
        return (makeSessionStore(appStore), appStore)
    }

    private func makeSessionStore(
        _ appStore: AppStore, controller: TailcatExperimentController? = nil
    ) -> SessionStore {
        let client = MockSessionStoreClient(projects: [], sessions: [], messagesResult: [])
        return SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            tailcatExperimentController: controller,
            clientFactory: { client },
            webSocketFactory: { MockWebSocketClient() },
            webSocketReconnectDelayNanoseconds: { _ in 0 }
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

/// 回滚故障用例只在内存中保存档案元数据。凭据另由 TestKeychainOperations 保管。
private final class PairingMemoryDefaults: UserDefaults {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey defaultName: String) -> Any? { lock.withLock { values[defaultName] } }
    override func data(forKey defaultName: String) -> Data? { object(forKey: defaultName) as? Data }
    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock { values[defaultName] = value }
    }
    override func removeObject(forKey defaultName: String) {
        lock.withLock { values[defaultName] = nil }
    }
}

/// 在指定档案的凭据更新处模拟钥匙串转为只读，之后的地址恢复和删除也必须失败。
private final class PairingWriteFaultKeychain: KeychainOperating, @unchecked Sendable {
    private let lock = NSLock()
    private let memory = TestKeychainOperations()
    private var trigger: String?
    private var readOnly = false

    func rejectFromCredentialUpdate(profileID: String) {
        lock.withLock { trigger = "agentd-profile." + profileID }
    }

    func resumeWrites() -> Bool {
        lock.withLock {
            let triggered = readOnly
            trigger = nil
            readOnly = false
            return triggered
        }
    }

    func copyMatching(_ query: CFDictionary, result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        lock.withLock { memory.copyMatching(query, result: result) }
    }

    func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus {
        lock.withLock {
            let account = (query as NSDictionary)[kSecAttrAccount as String] as? String
            if let trigger, trigger == account { readOnly = true }
            guard !readOnly else { return errSecInteractionNotAllowed }
            return memory.update(query, attributesToUpdate: attributesToUpdate)
        }
    }

    func add(_ attributes: CFDictionary) -> OSStatus {
        lock.withLock { readOnly ? errSecInteractionNotAllowed : memory.add(attributes) }
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        lock.withLock { readOnly ? errSecInteractionNotAllowed : memory.delete(query) }
    }
}

/// 让路由探测停住直到测试放行；放行为失败后，后续候选地址的探测也立即失败，避免挂住。
@MainActor
private final class RouteProbeGate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?
    private(set) var isWaiting = false

    func wait() async throws {
        if let failure {
            throw failure
        }
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            isWaiting = true
        }
    }

    func pass() {
        continuation?.resume()
        continuation = nil
    }

    func fail(_ error: Error) {
        failure = error
        continuation?.resume(throwing: error)
        continuation = nil
    }
}

private final class ExternalPairingClaimStubURLProtocol: URLProtocol {
    private struct StubResponse {
        let statusCode: Int
        let contentType: String
        let vary: String?
        let body: String
    }

    private static let lock = NSLock()
    private static var response = StubResponse(statusCode: 500, contentType: "application/json", vary: nil, body: "{}")

    static func configure(statusCode: Int, contentType: String, vary: String?, body: String) {
        lock.withLock {
            response = StubResponse(statusCode: statusCode, contentType: contentType, vary: vary, body: body)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let stub = Self.lock.withLock { Self.response }
        var headers = ["Content-Type": stub.contentType]
        if let vary = stub.vary {
            headers["Vary"] = vary
        }
        guard let url = request.url,
              let httpResponse = HTTPURLResponse(
                url: url,
                statusCode: stub.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: httpResponse, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(stub.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// 只拦截菜单探活。请求内容不进日志，独立地址正常响应，其余地址禁止发送认证信息。
private final class InactiveHostProbeURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.host == "independent.example.invalid" else {
            if request.value(forHTTPHeaderField: "Authorization") != nil {
                XCTFail("自动探活把非当前电脑的凭据发到了刚验证为另一安装的地址")
            }
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let body = try JSONEncoder().encode(VersionResponse(
                name: "agentd", version: "test", installationID: "installation-c"
            ))
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// 每个请求均在本地终止，未知路径直接失败。夹具固定扮演 B，无跨用例共享状态。
private final class PairingIdentityURLProtocol: URLProtocol {
    enum Fault: String, CaseIterable {
        case emptyClaim, missingIdentity, blankIdentity, unboundPlaceholder, unauthorized
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let url = try XCTUnwrap(request.url)
            let fault = request.value(forHTTPHeaderField: "X-Fixture-Fault").flatMap(Fault.init(rawValue:))
            let body: Data
            var status = 200
            switch url.path {
            case "/api/pair/claim":
                body = try JSONSerialization.data(withJSONObject: [
                    "endpoint": "", "token": fault == .emptyClaim ? " " : "claimed-fixture",
                    "tailcat_address": "tailcat:stable-b"
                ])
            case "/api/version":
                let identity: String?
                switch fault {
                case .missingIdentity: identity = nil
                case .blankIdentity: identity = "  "
                case .unboundPlaceholder: identity = "unbound:profile-a"
                default: identity = " INSTALLATION-B "
                }
                if fault == .unauthorized { status = 401 }
                body = try JSONEncoder().encode(VersionResponse(
                    name: "agentd", version: "test", installationID: identity, deviceName: "Studio"
                ))
            case "/api/app-server/config":
                body = try JSONEncoder().encode(makeDirectAppServerConfig(project: makeProject(id: "fixture-b")))
            default:
                throw URLError(.fileDoesNotExist)
            }
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
