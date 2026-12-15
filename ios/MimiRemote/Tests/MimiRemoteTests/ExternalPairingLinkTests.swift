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

    private func makeStores(
        routeProbe: @escaping ConnectionRouteProbe,
        agentAPISession: URLSession = .shared
    ) -> (SessionStore, AppStore) {
        let suiteName = "ExternalPairingLinkTests.\(UUID().uuidString)"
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
            routeProbe: routeProbe,
            agentAPISession: agentAPISession
        )
        let client = MockSessionStoreClient(projects: [], sessions: [], messagesResult: [])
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
