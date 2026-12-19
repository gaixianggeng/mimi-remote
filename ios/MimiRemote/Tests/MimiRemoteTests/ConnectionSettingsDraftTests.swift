import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

@MainActor
final class ConnectionSettingsDraftTests: XCTestCase {
    func testUnchangedConnectionPreservesUncommittedInput() {
        let draft = ConnectionSettingsDraft()
        draft.reloadIfConnectionChanged(profileID: "profile-a", endpoint: "https://old.example", token: "old-token")
        draft.endpoint = "https://typing.example"
        draft.token = "typing-token"
        draft.isAddingConnectionProfile = true
        draft.profileDisplayName = "New Mac"
        draft.isShowingAdvancedManualConnection = true

        let didReload = draft.reloadIfConnectionChanged(
            profileID: "profile-a",
            endpoint: "https://old.example",
            token: "old-token"
        )

        XCTAssertFalse(didReload)
        XCTAssertEqual(draft.endpoint, "https://typing.example")
        XCTAssertEqual(draft.token, "typing-token")
        XCTAssertTrue(draft.isAddingConnectionProfile)
        XCTAssertEqual(draft.profileDisplayName, "New Mac")
        XCTAssertTrue(draft.isShowingAdvancedManualConnection)
    }

    func testChangedCredentialsReplaceAndInvalidateOldDraft() {
        let draft = ConnectionSettingsDraft()
        draft.reloadIfConnectionChanged(profileID: "profile-a", endpoint: "https://old.example", token: "old-token")
        draft.endpoint = "https://typing.example"
        draft.token = "typing-token"
        draft.isAddingConnectionProfile = true
        draft.profileDisplayName = "New Mac"
        draft.isShowingAdvancedManualConnection = true
        draft.localError = "Old error"
        draft.addComputerError = "Old add error"

        let didReload = draft.reloadIfConnectionChanged(
            profileID: "profile-a",
            endpoint: "https://current.example",
            token: "current-token"
        )

        XCTAssertTrue(didReload)
        XCTAssertEqual(draft.endpoint, "https://current.example")
        XCTAssertEqual(draft.token, "current-token")
        XCTAssertFalse(draft.isAddingConnectionProfile)
        XCTAssertEqual(draft.profileDisplayName, "")
        XCTAssertFalse(draft.isShowingAdvancedManualConnection)
        XCTAssertNil(draft.localError)
        XCTAssertNil(draft.addComputerError)
    }

    func testChangedProfileInvalidatesDraftEvenWhenCredentialsMatch() {
        let draft = ConnectionSettingsDraft()
        draft.reloadIfConnectionChanged(profileID: "profile-a", endpoint: "https://same.example", token: "same-token")
        draft.endpoint = "https://typing.example"

        let didReload = draft.reloadIfConnectionChanged(
            profileID: "profile-b",
            endpoint: "https://same.example",
            token: "same-token"
        )

        XCTAssertTrue(didReload)
        XCTAssertEqual(draft.endpoint, "https://same.example")
    }

    func testAddComputerErrorSurvivesLayoutRebuildButNewFlowClearsIt() {
        let navigation = SettingsNavigationState()
        let draft = navigation.connectionDraft
        draft.localError = "Failed to switch saved Mac"
        draft.addComputerError = "Old add error"

        navigation.devicePath = [.addComputer]
        XCTAssertNil(draft.addComputerError)
        XCTAssertEqual(draft.localError, "Failed to switch saved Mac")

        draft.addComputerError = "Clipboard has no connection link"
        // 布局重建仍持有同一导航路径，设备页迟到的失败也不能改写添加页反馈。
        navigation.devicePath = [.addComputer]
        draft.localError = "Late switch failure"
        XCTAssertEqual(draft.addComputerError, "Clipboard has no connection link")

        navigation.devicePath = []
        navigation.devicePath = [.addComputer]
        XCTAssertNil(draft.addComputerError)
        XCTAssertEqual(draft.localError, "Late switch failure")
    }

    func testAddComputerFeedbackSurvivesDevicePathMigrationBothWays() {
        let navigation = SettingsNavigationState()
        let draft = navigation.connectionDraft
        navigation.push(.addComputer, usesDevicePath: true)
        let guidance = PairingErrorMapper.synthesizeLocal(code: "command_timeout")
        draft.setConnectionAttemptError(
            guidance.message, route: .lan, onboardingError: guidance, forAddComputer: true
        )
        draft.pendingPairingCompletion = .finish

        navigation.migrateDevicesToCompact()
        XCTAssertEqual(navigation.mePath, [.connection, .addComputer])
        XCTAssertTrue(navigation.devicePath.isEmpty)
        XCTAssertEqual(draft.addComputerError, guidance.message)
        XCTAssertEqual(draft.addComputerErrorRoute, .lan)
        XCTAssertEqual(draft.addComputerOnboardingError, guidance)
        XCTAssertEqual(draft.pendingPairingCompletion, .finish)

        navigation.migrateDevicesToWide()
        XCTAssertEqual(navigation.devicePath, [.addComputer])
        XCTAssertTrue(navigation.mePath.isEmpty)
        XCTAssertEqual(draft.addComputerError, guidance.message)
        XCTAssertEqual(draft.addComputerErrorRoute, .lan)
        XCTAssertEqual(draft.addComputerOnboardingError, guidance)
        XCTAssertEqual(draft.pendingPairingCompletion, .finish)

        navigation.devicePath = []
        navigation.push(.addComputer, usesDevicePath: true)
        XCTAssertNil(draft.addComputerError)
        XCTAssertNil(draft.addComputerErrorRoute)
        XCTAssertNil(draft.addComputerOnboardingError)
        XCTAssertNil(draft.pendingPairingCompletion)
    }

    func testRootWorkbenchPresentationKeepsTabBarAfterForgettingComputer() {
        var presentation = RootWorkbenchPresentation()

        // 首次启动且无已保存电脑时，保留首次连接引导页作为根页面。
        XCTAssertFalse(
            presentation.showsWorkbench(
                canEnterWorkbench: false,
                hasSavedProfiles: false,
                isInitialSetupScannerPresented: false
            )
        )

        // 首次扫码配对提交凭据后，等全屏扫码 Cover 关闭再切入工作台。
        XCTAssertFalse(
            presentation.showsWorkbench(
                canEnterWorkbench: true,
                hasSavedProfiles: true,
                isInitialSetupScannerPresented: true
            )
        )
        presentation.synchronize(
            canEnterWorkbench: true,
            hasSavedProfiles: true,
            isInitialSetupScannerPresented: true
        )
        XCTAssertFalse(presentation.hasEnteredWorkbench)

        // 扫码 Cover 关闭后立即进入工作台并显示底部 Tab 栏。
        XCTAssertTrue(
            presentation.showsWorkbench(
                canEnterWorkbench: true,
                hasSavedProfiles: true,
                isInitialSetupScannerPresented: false
            )
        )
        presentation.synchronize(
            canEnterWorkbench: true,
            hasSavedProfiles: true,
            isInitialSetupScannerPresented: false
        )
        XCTAssertTrue(presentation.hasEnteredWorkbench)

        // 忘记最后一台电脑后不再踢出工作台，底部 Tab 栏继续保留。
        XCTAssertTrue(
            presentation.showsWorkbench(
                canEnterWorkbench: false,
                hasSavedProfiles: false,
                isInitialSetupScannerPresented: false
            )
        )
    }

    func testRootWorkbenchPresentationEntersWorkbenchWhenSavedProfilesExist() {
        let presentation = RootWorkbenchPresentation()

        // 冷启动时当前档案凭据缺失但本地仍有已保存电脑，应进入工作台（含 Tab 栏）并落在设备页恢复。
        XCTAssertTrue(
            presentation.showsWorkbench(
                canEnterWorkbench: false,
                hasSavedProfiles: true,
                isInitialSetupScannerPresented: false
            )
        )
    }

    func testPairingCompletionResolutionCoversAllEntryModes() {
        // 首次连接扫码 Mimi 二维码：等 Cover 关闭后交给工作台接续中转配置。
        let firstMimiScan = PendingConnectionPairingCompletion.resolve(
            wasConfigured: false,
            isPresentedInScanner: true,
            wantsMimiRelaySetup: true,
            mode: .deviceHome,
            isPresentedInSettingsSheet: false,
            activeProfileID: "mac-1"
        )
        XCTAssertEqual(firstMimiScan, .managedInWorkbench("mac-1"))

        // 设备 Tab 添加电脑的路径直接替换为中转页。
        let addComputerMimiScan = PendingConnectionPairingCompletion.resolve(
            wasConfigured: true,
            isPresentedInScanner: true,
            wantsMimiRelaySetup: true,
            mode: .addComputer,
            isPresentedInSettingsSheet: false,
            activeProfileID: "mac-2",
            usesDevicePath: true
        )
        XCTAssertEqual(addComputerMimiScan, .managedInDevices("mac-2"))

        // 粘贴普通配对链接：直接完成返回，不触发中转配置。
        let addComputerPaste = PendingConnectionPairingCompletion.resolve(
            wasConfigured: true,
            isPresentedInScanner: false,
            wantsMimiRelaySetup: false,
            mode: .addComputer,
            isPresentedInSettingsSheet: false,
            activeProfileID: "mac-2"
        )
        XCTAssertEqual(addComputerPaste, .finish)

        // 设置 sheet 中重新配对扫码 Mimi 二维码：在当前栈推出中转页。
        let repairSheetMimiScan = PendingConnectionPairingCompletion.resolve(
            wasConfigured: true,
            isPresentedInScanner: true,
            wantsMimiRelaySetup: true,
            mode: .deviceHome,
            isPresentedInSettingsSheet: true,
            activeProfileID: "mac-1"
        )
        XCTAssertEqual(repairSheetMimiScan, .managedInScannerStack)
    }

    func testPendingPairingCompletionSurvivesConnectionReloadUntilClearedByNewFlow() {
        let draft = ConnectionSettingsDraft()
        let completion = PendingConnectionPairingCompletion.managedInDevices("mac-2")
        draft.pendingPairingCompletion = completion

        let didReload = draft.reloadIfConnectionChanged(
            profileID: "mac-2",
            endpoint: "https://new.example",
            token: "new-token"
        )

        XCTAssertTrue(didReload)
        XCTAssertEqual(
            draft.pendingPairingCompletion,
            completion,
            "扫码提交新凭据会触发草稿重载，但必须保留待收尾动作直到 Cover 关闭"
        )

        draft.beginAddingComputer()
        XCTAssertNil(draft.pendingPairingCompletion)
    }

    func testManagedSubscriptionSelectsMimiOnlyForTailcatRoutes() {
        XCTAssertTrue(ManagedConnectionSubscriptionView.shouldSelectMimiAfterPairing(route: .customTailcat))
        XCTAssertTrue(ManagedConnectionSubscriptionView.shouldSelectMimiAfterPairing(route: .managedTailcat))
        XCTAssertFalse(ManagedConnectionSubscriptionView.shouldSelectMimiAfterPairing(route: .lan))
        XCTAssertFalse(ManagedConnectionSubscriptionView.shouldSelectMimiAfterPairing(route: .tailscale))
        XCTAssertFalse(ManagedConnectionSubscriptionView.shouldSelectMimiAfterPairing(route: nil))
    }

    func testRootWorkbenchPresentationAllowsExplicitExitFromInitialSetup() {
        var presentation = RootWorkbenchPresentation()
        XCTAssertFalse(
            presentation.showsWorkbench(
                canEnterWorkbench: false,
                hasSavedProfiles: false,
                isInitialSetupScannerPresented: false
            )
        )

        presentation.enterWorkbench()

        XCTAssertTrue(presentation.hasEnteredWorkbench)
        XCTAssertTrue(
            presentation.showsWorkbench(
                canEnterWorkbench: false,
                hasSavedProfiles: false,
                isInitialSetupScannerPresented: false
            )
        )
    }

    func testInitialSetupWorkbenchExitVisibilityRules() {
        // UI-7 无主机空态已就绪，首次连接页工具栏无条件提供「稍后连接」。
        XCTAssertTrue(ConnectionSettingsView.allowsUnconditionalInitialSetupConnectLater)

        // 全新首次启动（无中转权益、未配对失败）即可通过导航栏「稍后连接」进入工作台空态。
        XCTAssertTrue(
            ConnectionSettingsView.showsInitialSetupWorkbenchExit(
                isDevicesTab: false,
                hasSheetDismiss: false,
                hasActiveMimiEntitlement: false,
                hasPairingError: false
            )
        )
        // 若显式关闭无条件门控，全新首次启动保持干净，仅在有中转权益或配对失败后显示。
        XCTAssertFalse(
            ConnectionSettingsView.showsInitialSetupWorkbenchExit(
                isDevicesTab: false,
                hasSheetDismiss: false,
                hasActiveMimiEntitlement: false,
                hasPairingError: false,
                allowsUnconditionalConnectLater: false
            )
        )
        // 已开通 Mimi 中转时，即使无电脑也提供回到工作台的出口。
        XCTAssertTrue(
            ConnectionSettingsView.showsInitialSetupWorkbenchExit(
                isDevicesTab: false,
                hasSheetDismiss: false,
                hasActiveMimiEntitlement: true,
                hasPairingError: false
            )
        )
        // 配对失败后，提供回到工作台的出口。
        XCTAssertTrue(
            ConnectionSettingsView.showsInitialSetupWorkbenchExit(
                isDevicesTab: false,
                hasSheetDismiss: false,
                hasActiveMimiEntitlement: false,
                hasPairingError: true
            )
        )
        // 没有进入工作台动作回调时，不显示退出按钮。
        XCTAssertFalse(
            ConnectionSettingsView.showsInitialSetupWorkbenchExit(
                isDevicesTab: false,
                hasSheetDismiss: false,
                hasActiveMimiEntitlement: true,
                hasPairingError: true,
                hasEnterWorkbenchAction: false
            )
        )
        // 开启 UI-7 门控后，全新首次启动即可显示「稍后连接」，但设备 Tab / 独立设置 Sheet 仍不重复显示。
        XCTAssertTrue(
            ConnectionSettingsView.showsInitialSetupWorkbenchExit(
                isDevicesTab: false,
                hasSheetDismiss: false,
                hasActiveMimiEntitlement: false,
                hasPairingError: false,
                allowsUnconditionalConnectLater: true
            )
        )
        XCTAssertFalse(
            ConnectionSettingsView.showsInitialSetupWorkbenchExit(
                isDevicesTab: true,
                hasSheetDismiss: false,
                hasActiveMimiEntitlement: false,
                hasPairingError: false,
                allowsUnconditionalConnectLater: true
            )
        )
        XCTAssertFalse(
            ConnectionSettingsView.showsInitialSetupWorkbenchExit(
                isDevicesTab: false,
                hasSheetDismiss: true,
                hasActiveMimiEntitlement: false,
                hasPairingError: false,
                allowsUnconditionalConnectLater: true
            )
        )
        // 设备 Tab 与独立设置 Sheet 已有 Tab 栏或「完成」按钮，不重复显示。
        XCTAssertFalse(
            ConnectionSettingsView.showsInitialSetupWorkbenchExit(
                isDevicesTab: true,
                hasSheetDismiss: false,
                hasActiveMimiEntitlement: true,
                hasPairingError: true
            )
        )
        XCTAssertFalse(
            ConnectionSettingsView.showsInitialSetupWorkbenchExit(
                isDevicesTab: false,
                hasSheetDismiss: true,
                hasActiveMimiEntitlement: true,
                hasPairingError: true
            )
        )
    }

    func testDraftClearsOnboardingErrorsWhenBeginningAddComputerOrReloadingConnection() {
        let draft = ConnectionSettingsDraft()
        let mapped = PairingErrorMapper.mapHTTPErrorEnvelope(
            data: Data(#"{"ok":false,"error":{"code":"pair_ticket_expired","step":"network_any","message":"expired","fix":{"kind":"retry"}}}"#.utf8)
        )
        draft.addComputerOnboardingError = mapped
        draft.localOnboardingError = mapped

        draft.beginAddingComputer()
        XCTAssertNil(draft.addComputerOnboardingError)
        XCTAssertEqual(draft.localOnboardingError, mapped)

        draft.addComputerOnboardingError = mapped
        _ = draft.reloadIfConnectionChanged(profileID: "p1", endpoint: "http://100.64.0.10:8787", token: "tok")
        XCTAssertNil(draft.addComputerOnboardingError)
        XCTAssertNil(draft.localOnboardingError)
    }

    func testScannerPresentationKeepsCoverPresentedUntilDidDismiss() {
        // 这里只验证 Cover 生命周期，相机权限由已授权状态固定，避免受系统弹窗干扰。
        let presentation = ConnectionQRCodeScannerPresentation(cameraAuthorizationStatus: { .authorized })
        var dismissCallbackCount = 0
        presentation.request(
            .initialConnection, from: .connectionSettings,
            onSubmit: { _, _ in .accepted("OK") },
            onChooseManualConnection: { _ in },
            onDismiss: { dismissCallbackCount += 1 }
        )

        XCTAssertEqual(presentation.intent, .initialConnection)
        XCTAssertTrue(presentation.isCoverPresented)

        // 发起收起动画后 intent 立即清空，但 Cover 仍在动画退场中，宿主不可提前替换。
        presentation.dismiss()
        XCTAssertNil(presentation.intent)
        XCTAssertTrue(presentation.isCoverPresented)
        XCTAssertEqual(dismissCallbackCount, 0)

        // 系统收起动画结束触发 didDismiss 后，Cover 生命周期才真正结束。
        presentation.didDismiss(from: .connectionSettings)
        XCTAssertFalse(presentation.isCoverPresented)
        XCTAssertEqual(dismissCallbackCount, 1)
    }

    func testScheduleManagedConnectionWaitsForScannerDismissWithoutPrematureClear() {
        let presentation = ConnectionQRCodeScannerPresentation(cameraAuthorizationStatus: { .authorized })
        presentation.request(.repairCurrentProfile(expectedProfileID: "mac-1"), from: .connectionSettings)
        XCTAssertEqual(presentation.intent, .repairCurrentProfile(expectedProfileID: "mac-1"))

        presentation.scheduleManagedConnectionOnDismiss()
        // 不提前清空 intent，保留扫码页成功态展示。
        XCTAssertEqual(presentation.intent, .repairCurrentProfile(expectedProfileID: "mac-1"))
        XCTAssertTrue(presentation.isCoverPresented)
        XCTAssertNil(presentation.managedConnectionHost)

        presentation.dismiss()
        XCTAssertNil(presentation.intent)
        XCTAssertTrue(presentation.isCoverPresented)
        XCTAssertNil(presentation.managedConnectionHost)

        presentation.didDismiss(from: .connectionSettings)
        XCTAssertFalse(presentation.isCoverPresented)
        XCTAssertEqual(presentation.managedConnectionHost, .connectionSettings)
    }

    func testDevicesAddOwnsOneNavigationAfterScannerDismissal() {
        for wantsMimi in [false, true] {
            let navigation = SettingsNavigationState()
            navigation.mePath = [.appearance]
            navigation.devicePath = [.addComputer]
            let scanner = ConnectionQRCodeScannerPresentation(cameraAuthorizationStatus: { .authorized })
            let completion = PendingConnectionPairingCompletion.resolve(
                wasConfigured: true, isPresentedInScanner: true, wantsMimiRelaySetup: wantsMimi,
                mode: .addComputer, isPresentedInSettingsSheet: false, activeProfileID: "mac-2",
                usesDevicePath: true
            )
            var completions = 0
            scanner.request(.addConnectionProfile, from: .addComputer, onDismiss: {
                completions += 1
                navigation.finishPairingInDevices(completion, activeProfileID: "mac-2")
            })
            scanner.dismiss()
            scanner.request(.initialConnection, from: .connectionSettings, onDismiss: { XCTFail("宿主重建不能抢走完成回调") })
            scanner.didDismiss(from: .connectionSettings)
            XCTAssertTrue(scanner.isCoverPresented)
            XCTAssertEqual(navigation.devicePath, [.addComputer])
            scanner.didDismiss(from: .addComputer)
            scanner.didDismiss(from: .addComputer)
            XCTAssertEqual(completions, 1)
            XCTAssertEqual(navigation.devicePath, wantsMimi ? [.managedConnection] : [])
            XCTAssertEqual(navigation.mePath, [.appearance])
        }

        // 退场期间如果当前档案已经切换或清空，不能滞留在添加电脑页。
        let staleNavigation = SettingsNavigationState()
        staleNavigation.devicePath = [.addComputer]
        staleNavigation.finishPairingInDevices(.managedInDevices("mac-2"), activeProfileID: "mac-1")
        XCTAssertEqual(staleNavigation.devicePath, [])
    }

    func testDevicesHomeMimiPairingAndFailureOpenManagedRouteThroughDevicePath() {
        for wasConfigured in [false, true] {
            let navigation = SettingsNavigationState()
            let scanner = ConnectionQRCodeScannerPresentation(cameraAuthorizationStatus: { .authorized })
            let completion = PendingConnectionPairingCompletion.resolve(
                wasConfigured: wasConfigured, isPresentedInScanner: true, wantsMimiRelaySetup: true,
                mode: .deviceHome, isPresentedInSettingsSheet: false, activeProfileID: "mac-1",
                usesDevicePath: true
            )
            XCTAssertEqual(completion, .managedInDevices("mac-1"))
            scanner.request(.repairCurrentProfile(expectedProfileID: "mac-1"), from: .connectionSettings, onDismiss: {
                navigation.finishPairingInDevices(completion, activeProfileID: "mac-1")
            })
            scanner.dismiss()
            scanner.didDismiss(from: .connectionSettings)
            XCTAssertEqual(navigation.devicePath, [.managedConnection])
            XCTAssertNil(scanner.managedConnectionHost)
        }

        // 设备首页与添加电脑页扫码失败点「开通托管连接」，均通过 devicePath 推出，不混用 isPresented。
        let homeNav = SettingsNavigationState()
        let homeScanner = ConnectionQRCodeScannerPresentation(cameraAuthorizationStatus: { .authorized })
        homeScanner.request(.repairCurrentProfile(expectedProfileID: "mac-1"), from: .connectionSettings)
        homeScanner.openManagedConnection { homeNav.openManagedConnectionInDevices(replacesAddComputer: false) }
        XCTAssertEqual(homeNav.devicePath, [])
        homeScanner.didDismiss(from: .connectionSettings)
        XCTAssertEqual(homeNav.devicePath, [.managedConnection])
        XCTAssertNil(homeScanner.managedConnectionHost)

        let addNav = SettingsNavigationState()
        addNav.devicePath = [.addComputer]
        let addScanner = ConnectionQRCodeScannerPresentation(cameraAuthorizationStatus: { .authorized })
        addScanner.request(.addConnectionProfile, from: .addComputer)
        addScanner.openManagedConnection { addNav.openManagedConnectionInDevices(replacesAddComputer: false) }
        addScanner.didDismiss(from: .addComputer)
        XCTAssertEqual(addNav.devicePath, [.addComputer, .managedConnection])
        XCTAssertNil(addScanner.managedConnectionHost)
    }

    func testDevicesTabNavigationStackLeavesNonEmptyTopViewAfterPairingTransitions() throws {
        let suite = "DevicesNavStack.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let themeSuite = suite + ".theme"
        let themeDefaults = try XCTUnwrap(UserDefaults(suiteName: themeSuite))
        defer { themeDefaults.removePersistentDomain(forName: themeSuite) }

        let keychain = TestKeychainOperations()
        let tokenStore = TokenStore(keychain: keychain)
        let profile = ConnectionProfile(
            id: "mac-1", displayName: "Studio", endpoint: "http://127.0.0.1:18787",
            lastSuccessfulAt: Date(), installationID: "inst-1", hostPlatform: .apple,
            connectionRoute: .customTailcat
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        try tokenStore.save("test-token", profileID: profile.id)

        let appStore = AppStore(defaults: defaults, tokenStore: tokenStore, prefersLocalConnection: false)
        appStore.connectionStatus = .connected("test")
        let tailcatController = TailcatExperimentController(appStore: appStore, defaults: defaults, tokenStore: tokenStore)
        let client = MockSessionStoreClient(projects: [], sessions: [])
        let sessionStore = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            tailcatExperimentController: tailcatController, clientFactory: { client }
        )
        let lockScreenApprovalStore = LockScreenApprovalStore(
            defaults: defaults,
            ticketStore: PushTicketStore(keychain: keychain),
            identityStore: PushInstallationIdentityStore(keychain: keychain)
        )
        let entitlementStore = ManagedConnectionEntitlementStore(
            storeKit: LiveManagedConnectionStoreKitClient(),
            entitlementAPI: LiveManagedConnectionEntitlementAPIClient()
        )
        let navigation = SettingsNavigationState()
        let scanner = ConnectionQRCodeScannerPresentation(cameraAuthorizationStatus: { .authorized })

        let page = WorkbenchSettingsPage(
            navigation: navigation,
            qrScannerPresentation: scanner,
            tab: .devices,
            usesCompactNavigation: true,
            onOpenDevices: {},
            onReturnToMe: {}
        )
        .defaultAppStorage(defaults)
        .environmentObject(appStore)
        .environmentObject(sessionStore)
        .environmentObject(ThemeStore(defaults: themeDefaults))
        .environmentObject(tailcatController)
        .environmentObject(lockScreenApprovalStore)
        .environmentObject(entitlementStore)

        let bounds = CGRect(x: 0, y: 0, width: 744, height: 1133)
        let host = UIHostingController(rootView: page)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = bounds
        } else {
            window = UIWindow(frame: bounds)
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }
        host.view.frame = bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        func findNavigationController(in vc: UIViewController) -> UINavigationController? {
            if let nav = vc as? UINavigationController { return nav }
            for child in vc.children {
                if let found = findNavigationController(in: child) { return found }
            }
            return nil
        }

        func waitUntil(timeout: TimeInterval = 3.0, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return true }
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            return condition()
        }

        func assertTopControllerRendered(
            in nav: UINavigationController,
            expectedCount: Int,
            expectedTitle: String? = nil,
            context: String
        ) throws {
            let settled = waitUntil {
                nav.viewControllers.count == expectedCount
                    && nav.transitionCoordinator == nil
                    && !(nav.topViewController?.view.subviews.isEmpty ?? true)
                    && !((nav.topViewController?.navigationItem.title ?? "").isEmpty)
                    && (expectedTitle == nil || nav.topViewController?.navigationItem.title == expectedTitle)
            }
            XCTAssertTrue(settled, "\(context): 顶层页面应完成转场并带标题和内容子视图")
            let top = try XCTUnwrap(nav.topViewController, context)
            XCTAssertEqual(nav.viewControllers.count, expectedCount, context)
            if let expectedTitle {
                XCTAssertEqual(top.navigationItem.title, expectedTitle, context)
            }
            XCTAssertFalse((top.navigationItem.title ?? "").isEmpty, "\(context): 顶层不应无导航标题")
            XCTAssertFalse(top.view.subviews.isEmpty, "\(context): 顶层不应为空内容视图")
        }

        XCTAssertTrue(waitUntil { findNavigationController(in: host) != nil }, "设备 Tab 应挂载 UINavigationController")
        let nav = try XCTUnwrap(findNavigationController(in: host))
        try assertTopControllerRendered(in: nav, expectedCount: 1, context: "初始设备首页")

        // 1. 添加电脑页 -> 普通扫码成功 -> 返回设备首页，顶层不得残留空白页。
        navigation.devicePath = [.addComputer]
        try assertTopControllerRendered(in: nav, expectedCount: 2, context: "进入添加电脑页")
        navigation.finishPairingInDevices(.finish, activeProfileID: profile.id)
        try assertTopControllerRendered(in: nav, expectedCount: 1, context: "普通扫码后回到设备首页")

        // 2. 添加电脑页 -> Mimi 中转扫码成功 -> 替换为中转配置页，检查顶层内容非空且返回回设备首页。
        navigation.devicePath = [.addComputer]
        try assertTopControllerRendered(in: nav, expectedCount: 2, context: "再次进入添加电脑页")
        navigation.finishPairingInDevices(.managedInDevices(profile.id), activeProfileID: profile.id)
        try assertTopControllerRendered(
            in: nav, expectedCount: 2,
            expectedTitle: L10n.text("ui.managed_subscription_title"),
            context: "添加电脑扫 Mimi 码替换为中转页"
        )
        navigation.devicePath = []
        try assertTopControllerRendered(in: nav, expectedCount: 1, context: "从中转页返回设备首页")

        // 3. 设备首页重新配对扫 Mimi 码 -> 通过 devicePath 推出中转配置页并可正常返回。
        navigation.finishPairingInDevices(.managedInDevices(profile.id), activeProfileID: profile.id)
        try assertTopControllerRendered(
            in: nav, expectedCount: 2,
            expectedTitle: L10n.text("ui.managed_subscription_title"),
            context: "设备首页重扫 Mimi 码推出中转页"
        )
        navigation.devicePath = []
        try assertTopControllerRendered(in: nav, expectedCount: 1, context: "首页重扫中转页返回设备首页")
    }

    func testRepairKeepsRequestingPageUntilItsCoverCloses() async {
        for isSettingsSheet in [false, true] {
            let scanner = ConnectionQRCodeScannerPresentation(cameraAuthorizationStatus: { .authorized })
            let repair = ConnectionQRCodeScanIntent.repairCurrentProfile(expectedProfileID: "mac-1")
            var submitted: ConnectionQRCodeScanIntent?
            var dismissCount = 0
            scanner.request(repair, from: .connectionSettings, onSubmit: { _, intent in
                submitted = intent
                return .accepted("OK")
            }, onDismiss: { dismissCount += 1 })
            scanner.request(.addConnectionProfile, from: .addComputer, onSubmit: { _, _ in
                XCTFail("另一页不能接管已经开始的重新配对")
                return .rejected("Unexpected request")
            })
            _ = await scanner.submit("test", intent: repair)
            XCTAssertEqual(submitted, repair)
            let completion = PendingConnectionPairingCompletion.resolve(
                wasConfigured: true, isPresentedInScanner: true, wantsMimiRelaySetup: true,
                mode: .deviceHome, isPresentedInSettingsSheet: isSettingsSheet, activeProfileID: "mac-1"
            )
            XCTAssertEqual(completion, .managedInScannerStack)
            scanner.scheduleManagedConnectionOnDismiss()
            scanner.dismiss()
            scanner.didDismiss(from: .addComputer)
            XCTAssertEqual(dismissCount, 0)
            XCTAssertNil(scanner.managedConnectionHost)
            scanner.didDismiss(from: .connectionSettings)
            XCTAssertEqual(dismissCount, 1)
            XCTAssertEqual(scanner.managedConnectionHost, .connectionSettings)
        }
    }

    func testCompactScannerManualConnectionAndManagedRecoverySurviveWidening() {
        let navigation = SettingsNavigationState(isWorkbench: true)
        navigation.mePath = [.connection]
        let scanner = ConnectionQRCodeScannerPresentation(cameraAuthorizationStatus: { .authorized })
        let repair = ConnectionQRCodeScanIntent.repairCurrentProfile(expectedProfileID: "current")
        var requestedManualConnection = false
        scanner.request(
            repair, from: .connectionSettings,
            onChooseManualConnection: { _ in requestedManualConnection = true },
            onDismiss: {
                if requestedManualConnection { navigation.openManualConnectionInDevices() }
            }
        )
        scanner.chooseManualConnection(for: repair)
        scanner.dismiss()
        XCTAssertEqual(navigation.mePath, [.connection])
        scanner.didDismiss(from: .connectionSettings)
        XCTAssertEqual(navigation.mePath, [.connection, .addComputer])
        navigation.migrateDevicesToWide()
        XCTAssertEqual(navigation.devicePath, [.addComputer])

        navigation.migrateDevicesToCompact()
        scanner.request(.addConnectionProfile, from: .addComputer)
        scanner.openManagedConnection {
            navigation.openManagedConnectionInDevices(replacesAddComputer: false)
        }
        XCTAssertEqual(navigation.mePath, [.connection, .addComputer])
        scanner.didDismiss(from: .addComputer)
        XCTAssertNil(scanner.managedConnectionHost)
        XCTAssertEqual(navigation.mePath, [.connection, .addComputer, .managedConnection])
        navigation.migrateDevicesToWide()
        XCTAssertEqual(navigation.devicePath, [.addComputer, .managedConnection])
    }

    func testCompactMimiScanReplacesAddComputerAndFollowsTheActiveHost() {
        for activeID in ["paired", "different"] {
            let navigation = SettingsNavigationState(isWorkbench: true)
            navigation.mePath = [.connection, .addComputer]
            let completion = PendingConnectionPairingCompletion.resolve(
                wasConfigured: true, isPresentedInScanner: true, wantsMimiRelaySetup: true,
                mode: .addComputer, isPresentedInSettingsSheet: true, activeProfileID: "paired",
                usesDevicePath: navigation.isWorkbench
            )
            XCTAssertEqual(completion, .managedInDevices("paired"))
            let scanner = ConnectionQRCodeScannerPresentation(cameraAuthorizationStatus: { .authorized })
            scanner.request(.addConnectionProfile, from: .addComputer, onDismiss: {
                navigation.finishPairingInDevices(completion, activeProfileID: activeID)
            })
            scanner.dismiss()
            scanner.didDismiss(from: .addComputer)
            let expected: [SettingsDestination] = activeID == "paired" ? [.managedConnection] : []
            XCTAssertEqual(navigation.mePath, [.connection] + expected)
            XCTAssertNil(scanner.managedConnectionHost)
            navigation.migrateDevicesToWide()
            XCTAssertEqual(navigation.devicePath, expected)
            navigation.migrateDevicesToCompact()
            XCTAssertEqual(navigation.mePath, [.connection] + expected)
        }
    }

    func testPendingRelaySetupTriggerTracksScannerCoverLifecycle() {
        typealias Host = UnifiedWorkbenchShell.PendingDeviceRouteHost
        let presenting = Host.resolve(
            usesCompactNavigation: true, sheet: .me, lastPresentedSheet: .me, settingsModalIsPresented: true
        )
        let dismissed = Host.resolve(
            usesCompactNavigation: true, sheet: .me, lastPresentedSheet: .me, settingsModalIsPresented: false
        )
        XCTAssertEqual(presenting, .blocked)
        XCTAssertEqual(dismissed, .compact)
        XCTAssertNotEqual(
            UnifiedWorkbenchShell.PendingRelaySetupTrigger(profileID: "mac-1", host: presenting),
            UnifiedWorkbenchShell.PendingRelaySetupTrigger(profileID: "mac-1", host: dismissed)
        )
        XCTAssertNotEqual(
            UnifiedWorkbenchShell.PendingManagedRouteTrigger(route: .redemption, host: presenting),
            UnifiedWorkbenchShell.PendingManagedRouteTrigger(route: .redemption, host: dismissed)
        )
    }

    func testManagedAndRelayRoutesWaitForSheetDismissalAndReplayOnce() async throws {
        typealias Host = UnifiedWorkbenchShell.PendingDeviceRouteHost
        let suite = "DeferredDeviceRoutes.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = ConnectionProfile(
            id: "paired", displayName: "Mac", endpoint: "https://paired.example.invalid", lastSuccessfulAt: nil
        )
        defaults.set(try JSONEncoder().encode([profile]), forKey: "agentd.connectionProfiles.v2")
        defaults.set(profile.id, forKey: "agentd.activeConnectionProfileID.v1")
        let vault = TokenStore(keychain: TestKeychainOperations())
        try vault.save(UUID().uuidString, profileID: profile.id)
        let app = AppStore(defaults: defaults, tokenStore: vault, prefersLocalConnection: false)
        XCTAssertEqual(app.activeConnectionProfileID, profile.id)
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        let entitlement = ManagedConnectionEntitlementStore(
            storeKit: StoreKitFake(), entitlementAPI: EntitlementAPIFake(result: .failure(CancellationError()))
        )
        // 缺少兑换码的本地链接直接生成兑换页路由，无需调用网络服务。
        let url = try XCTUnwrap(URL(string: "mimi://redeem"))
        let link = try XCTUnwrap(ManagedRedemptionLink(url: url))

        for destination in [WorkbenchSheetDestination.settings, .newSession] {
            var sheet = WorkbenchSheetPresentationState()
            sheet.present(destination)
            await entitlement.redeemFromLink(link)
            store.mimiRelaySetupProfileID = profile.id
            for isDismissing in [false, true] {
                if isDismissing { sheet.replace(with: nil) }
                let host = Host.resolve(
                    usesCompactNavigation: true, sheet: sheet.presentation?.destination,
                    lastPresentedSheet: destination, settingsModalIsPresented: false
                )
                XCTAssertEqual(host, .blocked)
                XCTAssertNil(host.consumeManagedRoute(from: entitlement))
                XCTAssertFalse(host.consumeRelaySetup(from: store))
                XCTAssertEqual(entitlement.pendingRoute, .redemption)
                XCTAssertEqual(store.mimiRelaySetupProfileID, profile.id)
            }

            let host = Host.resolve(
                usesCompactNavigation: destination == .settings, sheet: nil,
                lastPresentedSheet: nil, settingsModalIsPresented: false
            )
            XCTAssertEqual(host, destination == .settings ? .compact : .wide)
            XCTAssertEqual(host.consumeManagedRoute(from: entitlement), .redemption)
            XCTAssertTrue(host.consumeRelaySetup(from: store))
            XCTAssertNil(host.consumeManagedRoute(from: entitlement))
            XCTAssertFalse(host.consumeRelaySetup(from: store))
        }

        store.mimiRelaySetupProfileID = "previous"
        XCTAssertFalse(Host.wide.consumeRelaySetup(from: store))
        XCTAssertNil(store.mimiRelaySetupProfileID)
    }

    func testMeSettingsSectionsGroupSessionAppAndMoreEntries() {
        XCTAssertEqual(
            SettingsMeSection.orderedSections,
            [.remainingQuota, .sessionPreferences, .appPreferences, .more]
        )
        XCTAssertEqual(SettingsMeSection.remainingQuota.titleKey, "ui.remaining_quota")
        XCTAssertEqual(SettingsMeSection.sessionPreferences.titleKey, "ui.session_preferences")
        XCTAssertEqual(SettingsMeSection.appPreferences.titleKey, "ui.app_preferences")
        XCTAssertEqual(SettingsMeSection.more.titleKey, "ui.more")

        XCTAssertEqual(
            SettingsMeSection.items(in: .remainingQuota, hasCommunityContact: true),
            [.quota]
        )
        XCTAssertEqual(
            SettingsMeSection.items(in: .sessionPreferences, hasCommunityContact: true),
            [.defaultModels, .defaultPermissions, .defaultSendMethod]
        )
        XCTAssertEqual(
            SettingsMeSection.items(in: .appPreferences, hasCommunityContact: true),
            [.appearance, .language]
        )
        XCTAssertEqual(
            SettingsMeSection.items(in: .more, hasCommunityContact: false),
            [.diagnostics, .advanced, .about]
        )
        XCTAssertEqual(
            SettingsMeSection.items(in: .more, hasCommunityContact: true),
            [.diagnostics, .advanced, .about, .community]
        )
    }

    func testQuotaHeaderComputerNameOnlyDisplaysWhenConfiguredWithNonEmptyName() {
        XCTAssertNil(
            SettingsView.quotaHeaderComputerName(
                isConfigured: false,
                currentProfileDisplayName: "Studio Mac"
            )
        )
        XCTAssertNil(
            SettingsView.quotaHeaderComputerName(
                isConfigured: true,
                currentProfileDisplayName: nil
            )
        )
        XCTAssertNil(
            SettingsView.quotaHeaderComputerName(
                isConfigured: true,
                currentProfileDisplayName: "   \n  "
            )
        )
        XCTAssertEqual(
            SettingsView.quotaHeaderComputerName(
                isConfigured: true,
                currentProfileDisplayName: "  Studio Mac  "
            ),
            "Studio Mac"
        )
    }

    func testDeviceNotificationRowPresentationShowsSourceAndCrossHostFooter() {
        let studio = ConnectionProfile(
            id: "mac-studio",
            displayName: "工作室 Mac",
            endpoint: "http://100.64.0.10:8787",
            lastSuccessfulAt: Date(),
            installationID: "inst-studio",
            hostPlatform: .apple
        )
        let linux = ConnectionProfile(
            id: "linux-box",
            displayName: "Linux 工作站",
            endpoint: "http://100.64.0.20:8787",
            lastSuccessfulAt: Date(),
            installationID: "inst-linux",
            hostPlatform: .linux
        )

        // 未开启或关闭未完成时保持「消息通知」与状态文案，不显示跨机脚注。
        let disabled = DeviceNotificationRowPresentation.resolve(
            notificationsEnabled: false,
            registeredProfileID: studio.id,
            activeProfileID: linux.id,
            statusDescription: L10n.text("ui.push_disable_incomplete"),
            savedProfiles: [studio, linux]
        )
        XCTAssertEqual(disabled.title, L10n.text("ui.push_lock_screen_approval"))
        XCTAssertEqual(disabled.value, L10n.text("ui.push_disable_incomplete"))
        XCTAssertNil(disabled.footer)

        // 已开启但尚未绑定电脑时同样保持「消息通知」与状态文案。
        let unbound = DeviceNotificationRowPresentation.resolve(
            notificationsEnabled: true,
            registeredProfileID: nil,
            activeProfileID: studio.id,
            statusDescription: L10n.text("ui.push_status_waiting"),
            savedProfiles: [studio, linux]
        )
        XCTAssertEqual(unbound.title, L10n.text("ui.push_lock_screen_approval"))
        XCTAssertEqual(unbound.value, L10n.text("ui.push_status_waiting"))
        XCTAssertNil(unbound.footer)

        // 已开启且绑定当前电脑：外显「通知来源」与电脑名，无跨机提示。
        let boundCurrent = DeviceNotificationRowPresentation.resolve(
            notificationsEnabled: true,
            registeredProfileID: studio.id,
            activeProfileID: studio.id,
            statusDescription: L10n.text("ui.push_status_on"),
            savedProfiles: [studio, linux]
        )
        XCTAssertEqual(boundCurrent.title, L10n.text("ui.push_notification_computer"))
        XCTAssertEqual(boundCurrent.value, "工作室 Mac")
        XCTAssertNil(boundCurrent.footer)

        // 已开启但已切换到另一台电脑：外显「通知来源」并在分组脚注提醒跨机绑定。
        let boundOther = DeviceNotificationRowPresentation.resolve(
            notificationsEnabled: true,
            registeredProfileID: studio.id,
            activeProfileID: linux.id,
            statusDescription: L10n.text("ui.push_status_on"),
            savedProfiles: [studio, linux]
        )
        XCTAssertEqual(boundOther.title, L10n.text("ui.push_notification_computer"))
        XCTAssertEqual(boundOther.value, "工作室 Mac")
        XCTAssertEqual(
            boundOther.footer,
            L10n.format("ui.device_notifications_cross_host_footer", "工作室 Mac")
        )

        // 已绑定档案已从本地列表删除时回退「之前连接的电脑」，同时保留跨机脚注。
        let boundRemoved = DeviceNotificationRowPresentation.resolve(
            notificationsEnabled: true,
            registeredProfileID: "deleted-host",
            activeProfileID: linux.id,
            statusDescription: L10n.text("ui.push_status_on"),
            savedProfiles: [linux]
        )
        XCTAssertEqual(boundRemoved.title, L10n.text("ui.push_notification_computer"))
        XCTAssertEqual(boundRemoved.value, L10n.text("ui.push_previous_computer"))
        XCTAssertEqual(
            boundRemoved.footer,
            L10n.format("ui.device_notifications_cross_host_footer", L10n.text("ui.push_previous_computer"))
        )

        // 忘记当前电脑后 activeProfileID 为 nil，仍保留跨机提示。
        let boundNoActive = DeviceNotificationRowPresentation.resolve(
            notificationsEnabled: true,
            registeredProfileID: studio.id,
            activeProfileID: nil,
            statusDescription: L10n.text("ui.push_status_on"),
            savedProfiles: [studio]
        )
        XCTAssertEqual(
            boundNoActive.footer,
            L10n.format("ui.device_notifications_cross_host_footer", "工作室 Mac")
        )
    }

    func testSettingsNavigationPushTargetsDeviceOrMePathWithoutDuplicates() {
        let navigation = SettingsNavigationState()

        navigation.push(.tailcat, usesDevicePath: true)
        navigation.push(.tailcat, usesDevicePath: true)
        XCTAssertEqual(navigation.devicePath, [.tailcat])
        XCTAssertEqual(navigation.mePath, [])

        navigation.push(.tailcat, usesDevicePath: false)
        navigation.push(.tailcat, usesDevicePath: false)
        XCTAssertEqual(navigation.devicePath, [.tailcat])
        XCTAssertEqual(navigation.mePath, [.tailcat])
    }
}
