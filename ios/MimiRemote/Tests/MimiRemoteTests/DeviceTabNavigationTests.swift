import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

final class DeviceTabNavigationTests: XCTestCase {
    func testDevicesTabPreservesSessionRouteAndItsCompactPath() {
        var state = WorkbenchNavigationState(
            route: .session(id: "workspace-session", source: .workspaces)
        )
        _ = state.reduce(
            .compactPathChanged(tab: .sessions, path: [.session("sessions-session")]),
            usesCompactNavigation: true,
            selectedSessionID: "workspace-session"
        )
        _ = state.reduce(
            .compactPathChanged(tab: .workspaces, path: [.session("workspace-session")]),
            usesCompactNavigation: true,
            selectedSessionID: "workspace-session"
        )

        let sessionsPath = state.compactSessionPath
        let workspacePath = state.compactWorkspacePath
        // 路由已回到工作区详情，会话 Tab 的旧栈不再保留（#787）。
        XCTAssertTrue(sessionsPath.isEmpty)
        XCTAssertEqual(workspacePath, [.session("workspace-session")])
        let route = state.route
        let effect = state.reduce(
            .compactTabChanged(.devices),
            usesCompactNavigation: true,
            selectedSessionID: "workspace-session"
        )

        XCTAssertNil(effect)
        XCTAssertEqual(state.compactSelectedTab, .devices)
        XCTAssertEqual(state.selection, .devices)
        XCTAssertEqual(state.route, route)
        XCTAssertEqual(state.compactSessionPath, sessionsPath)
        XCTAssertEqual(state.compactWorkspacePath, workspacePath)
    }

    func testBackgroundSelectionCommitsDoNotLeaveDevicesTab() {
        for usesCompactNavigation in [true, false] {
            assertDevicesSurvivesCommit(
                reason: .identityReplacement(previousID: "original-session"),
                sessionID: "replacement-session",
                expectedRoute: .session(id: "replacement-session", source: .workspaces),
                usesCompactNavigation: usesCompactNavigation
            )
            assertDevicesSurvivesCommit(
                reason: .restoration,
                sessionID: "original-session",
                expectedRoute: .session(id: "original-session", source: .workspaces),
                usesCompactNavigation: usesCompactNavigation
            )
            assertDevicesSurvivesCommit(
                reason: .invalidation,
                sessionID: nil,
                expectedRoute: .workspaces,
                usesCompactNavigation: usesCompactNavigation
            )
        }
    }

    func testNotificationExplicitlyLeavesDevicesAndOpensSession() {
        for usesCompactNavigation in [true, false] {
            var state = devicesState(usesCompactNavigation: usesCompactNavigation)

            _ = state.reduce(
                .selectionCommitted(commit(
                    sessionID: "notification-session",
                    reason: .notification
                )),
                usesCompactNavigation: usesCompactNavigation,
                selectedSessionID: "notification-session"
            )

            XCTAssertEqual(
                state.route,
                .session(id: "notification-session", source: .sessions)
            )
            XCTAssertEqual(state.selection, .session("notification-session"))
            if usesCompactNavigation {
                XCTAssertEqual(state.compactSelectedTab, .sessions)
                XCTAssertEqual(state.compactSessionPath, [.session("notification-session")])
            }
        }
    }

    func testVisibleSessionExcludesDevicesTab() {
        var state = WorkbenchNavigationState(
            route: .session(id: "preserved-session", source: .sessions)
        )
        _ = state.reduce(
            .compactTabChanged(.devices),
            usesCompactNavigation: true,
            selectedSessionID: "preserved-session"
        )

        XCTAssertNil(state.visibleSessionID(usesCompactNavigation: true))
        XCTAssertEqual(state.route.detailSessionID, "preserved-session")
    }

    func testDevicesSelectionSurvivesWideAndCompactSynchronization() {
        var state = devicesState(usesCompactNavigation: false)

        _ = state.reduce(
            .synchronize(.session(id: "restored-session", source: .sessions)),
            usesCompactNavigation: true,
            selectedSessionID: "restored-session"
        )
        XCTAssertEqual(state.selection, .devices)
        XCTAssertEqual(state.compactSelectedTab, .devices)

        _ = state.reduce(
            .synchronize(.session(id: "restored-session", source: .sessions)),
            usesCompactNavigation: false,
            selectedSessionID: "restored-session"
        )
        XCTAssertEqual(state.selection, .devices)
        XCTAssertEqual(state.route.detailSessionID, "restored-session")
    }

    func testWorkbenchLayoutUsesRequestedDeviceBoundaries() {
        let cases: [(width: CGFloat, height: CGFloat, isPad: Bool, isPhone: Bool, compact: Bool)] = [
            (390, 844, false, true, true),
            (1_024, 600, false, true, true),
            (1_032, 1_376, true, false, false),
            (1_024, 1_366, true, false, false),
            (834, 1_194, true, false, true),
            (744, 1_133, true, false, true),
            (1_133, 744, true, false, false),
            (1_366, 1_024, true, false, false),
            (859, 600, true, false, true),
            (860, 600, true, false, false),
            (860, 860, true, false, false),
        ]

        for item in cases {
            let layout = WorkbenchLayout(
                containerWidth: item.width,
                horizontalSizeClass: .regular,
                isPad: item.isPad,
                isPhone: item.isPhone
            )
            XCTAssertEqual(
                layout.usesCompactNavigation,
                item.compact,
                "\(item.width)x\(item.height), isPad=\(item.isPad), isPhone=\(item.isPhone)"
            )
        }
    }

    func testDeviceShortcutOnlyAppearsInTheLandscapePadSidebar() {
        let phone = WorkbenchLayout(containerWidth: 932, horizontalSizeClass: .regular, isPad: false, isPhone: true)
        let compactPad = WorkbenchLayout(containerWidth: 744, horizontalSizeClass: .regular, isPad: true)
        let widePad = WorkbenchLayout(containerWidth: 1_032, horizontalSizeClass: .regular, isPad: true)
        let desktop = WorkbenchLayout(containerWidth: 1_032, horizontalSizeClass: .regular, isPad: false)

        for landscape in [true, false] {
            XCTAssertFalse(phone.showsSidebarHostSwitcher(isLandscapeWindow: landscape))
            XCTAssertFalse(compactPad.showsSidebarHostSwitcher(isLandscapeWindow: landscape))
            XCTAssertTrue(desktop.showsSidebarHostSwitcher(isLandscapeWindow: landscape))
        }
        XCTAssertTrue(widePad.showsSidebarHostSwitcher(isLandscapeWindow: true))
#if targetEnvironment(macCatalyst)
        XCTAssertTrue(widePad.showsSidebarHostSwitcher(isLandscapeWindow: false))
#else
        XCTAssertFalse(widePad.showsSidebarHostSwitcher(isLandscapeWindow: false))
#endif
    }

    func testCompactCanvasModeMapsBidirectionallyWithTabsAndRootPages() {
        XCTAssertEqual(CompactCanvasMode.all.compactTab, .sessions)
        XCTAssertEqual(CompactCanvasMode.workspace.compactTab, .workspaces)
        XCTAssertEqual(CompactCanvasMode.all.rootPage, .sessions)
        XCTAssertEqual(CompactCanvasMode.workspace.rootPage, .workspaces)
        XCTAssertEqual(CompactCanvasMode.all.rootDestination, .sessions)
        XCTAssertEqual(CompactCanvasMode.workspace.rootDestination, .workspaces)

        XCTAssertEqual(CompactWorkbenchTab.sessions.compactCanvasMode, .all)
        XCTAssertEqual(CompactWorkbenchTab.workspaces.compactCanvasMode, .workspace)
        XCTAssertNil(CompactWorkbenchTab.devices.compactCanvasMode)
        XCTAssertNil(CompactWorkbenchTab.me.compactCanvasMode)

        XCTAssertEqual(CompactCanvasMode(compactTab: .devices, fallbackRootPage: .workspaces), .workspace)
        XCTAssertEqual(CompactCanvasMode(compactTab: .me, fallbackRootPage: .sessions), .all)
    }

    func testSynchronizeClearingGlobalSettingsRestoresUnderlyingCanvasRouteForCompactSheetMigration() {
        var state = devicesState(usesCompactNavigation: false)
        XCTAssertEqual(state.selection, .devices)
        XCTAssertEqual(state.route, .session(id: "original-session", source: .workspaces))

        _ = state.reduce(
            .synchronize(state.route, clearsGlobalSettings: true),
            usesCompactNavigation: true,
            selectedSessionID: "original-session"
        )

        XCTAssertEqual(state.compactSelectedTab, .workspaces)
        XCTAssertEqual(state.compactCanvasMode, .workspace)
        XCTAssertEqual(state.selection, .session("original-session"))
        XCTAssertEqual(state.compactSingleCanvasPath, [.session("original-session")])
        XCTAssertEqual(state.visibleSessionID(usesCompactNavigation: true), "original-session")
    }

    func testMeAndSettingsSheetDestinationsNeverInheritNewSessionZoomSource() {
        for destination in [WorkbenchSheetDestination.me, .settings] {
            var sheetState = WorkbenchSheetPresentationState()
            sheetState.present(destination, source: .sidebarNewSession)
            XCTAssertTrue(destination.isSettingsFamily)
            XCTAssertEqual(sheetState.presentation?.destination, destination)
            XCTAssertNil(sheetState.presentation?.source)
            XCTAssertEqual(sheetState.presentation?.transition, .systemSheet)
        }
        XCTAssertFalse(WorkbenchSheetDestination.newSession.isSettingsFamily)
    }

    @MainActor
    func testSettingsNavigationPushRoutesByTargetPathAndDeduplicates() {
        let navigation = SettingsNavigationState()

        navigation.push(.tailcat, usesDevicePath: false)
        XCTAssertEqual(navigation.mePath, [.tailcat])
        XCTAssertTrue(navigation.devicePath.isEmpty)

        navigation.push(.tailcat, usesDevicePath: true)
        XCTAssertEqual(navigation.devicePath, [.tailcat])
        navigation.push(.tailcat, usesDevicePath: true)
        XCTAssertEqual(navigation.devicePath, [.tailcat], "重复点击不得重复压栈")
    }

    @MainActor
    func testCompactSingleCanvasBridgeFiltersAndHostSwitchReset() {
        let bridge = CompactSingleCanvasBridge()
        XCTAssertEqual(bridge.statusFilterRawValue, "all")
        XCTAssertEqual(bridge.workspaceFilterID, "all")
        XCTAssertFalse(bridge.isSearchFocused)
        XCTAssertNil(bridge.activeWorkspaceID)
        XCTAssertFalse(bridge.hasActiveAllSessionsFilters)

        bridge.statusFilterRawValue = SessionLibraryStatusFilter.active.rawValue
        XCTAssertTrue(bridge.hasActiveAllSessionsFilters)
        bridge.statusFilterRawValue = "all"
        bridge.workspaceFilterID = "proj-1"
        XCTAssertTrue(bridge.hasActiveAllSessionsFilters)

        bridge.resetAllSessionsFilters()
        XCTAssertEqual(bridge.statusFilterRawValue, "all")
        XCTAssertEqual(bridge.workspaceFilterID, "all")
        XCTAssertFalse(bridge.hasActiveAllSessionsFilters)

        bridge.statusFilterRawValue = SessionLibraryStatusFilter.needsAttention.rawValue
        bridge.workspaceFilterID = "proj-2"
        bridge.isSearchFocused = true
        bridge.activeWorkspaceID = "proj-2"

        bridge.resetForHostSwitch()
        XCTAssertEqual(bridge.statusFilterRawValue, "all")
        XCTAssertEqual(bridge.workspaceFilterID, "all")
        XCTAssertFalse(bridge.isSearchFocused)
        XCTAssertNil(bridge.activeWorkspaceID)
    }

    func testCompactMeSheetMetricsUsesHalfHeightDefaultDetentFraction() {
        XCTAssertGreaterThanOrEqual(CompactMeSheetMetrics.defaultDetentFraction, 0.64)
        XCTAssertLessThanOrEqual(CompactMeSheetMetrics.defaultDetentFraction, 0.72)
        XCTAssertEqual(
            CompactMeSheetMetrics.defaultDetent,
            .fraction(CompactMeSheetMetrics.defaultDetentFraction)
        )
    }

    @MainActor
    func testCompactHostSwitchUsesOnlyTheSpaceItsActionNeeds() throws {
        let suite = "HostSwitchLayout.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        // 固定菜单替身的大小，同时验证选中了菜单且没有为它预留整块直切宽度。
        let menu = CGSize(width: 64, height: 60)
        func measure(
            _ names: [String], width: CGFloat = 300, type: DynamicTypeSize = .large, switching: String? = nil
        ) -> CGSize {
            let profiles = names.enumerated().map { index, name in
                ConnectionProfile(
                    id: String(index), displayName: name, endpoint: "https://host\(index).example.invalid",
                    lastSuccessfulAt: nil
                )
            }
            let control = CompactHostSwitchControl(
                model: ConnectionProfileSettingsModel(profiles: profiles, activeProfileID: "0"),
                switchingID: switching, switchToProfile: { _ in }, cancel: {}
            ) {
                Color.clear.frame(width: menu.width, height: menu.height)
            }
            .environment(\.dynamicTypeSize, type)
            .environmentObject(theme)
            return UIHostingController(rootView: control).sizeThatFits(in: CGSize(width: width, height: 200))
        }

        XCTAssertEqual(measure(["A"]), .zero)
        let direct = measure(["A", "B"])
        XCTAssertEqual(direct.height, 44)
        XCTAssertLessThan(direct.width, 152)
        XCTAssertEqual(measure(["A", "B"], width: 68), menu)
        XCTAssertEqual(measure(["A", String(repeating: "电脑", count: 30)]), menu)
        XCTAssertEqual(measure(["A", "a"]), menu)
        XCTAssertEqual(measure(["A", "B"], type: .accessibility2), menu)
        XCTAssertEqual(measure(["A", "B", "C"]), menu)
        XCTAssertEqual(measure(["A", "B", "C"], switching: "1"), menu)
        XCTAssertEqual(measure(["A", "B"], switching: "1").height, 44)
    }

    func testCompactMeHeroStatusSummaryEliminatesDuplicateConnectingTextAndFormatsOnlineLatency() {
        let onlineWithProbe = CompactMeHeroStatusSummary.resolve(
            connectionStatus: .connected("ok"),
            isNetworkUnavailable: false,
            terminationTitle: nil,
            requiresRePairing: false,
            probeDetail: "中转 101 ms",
            routeTitle: "Mimi 中转"
        )
        XCTAssertEqual(onlineWithProbe.text, "\(L10n.text("ui.connected")) · 中转 101 ms")
        XCTAssertFalse(onlineWithProbe.isWarning)
        XCTAssertFalse(onlineWithProbe.isConnecting)

        let onlineWithRouteOnly = CompactMeHeroStatusSummary.resolve(
            connectionStatus: .connected("ok"),
            isNetworkUnavailable: false,
            terminationTitle: nil,
            requiresRePairing: false,
            probeDetail: nil,
            routeTitle: "Tailscale"
        )
        XCTAssertEqual(onlineWithRouteOnly.text, "\(L10n.text("ui.connected")) · Tailscale")
        XCTAssertFalse(onlineWithRouteOnly.isWarning)

        let onlineBare = CompactMeHeroStatusSummary.resolve(
            connectionStatus: .connected("ok"),
            isNetworkUnavailable: false,
            terminationTitle: nil,
            requiresRePairing: false,
            probeDetail: nil,
            routeTitle: nil
        )
        XCTAssertEqual(onlineBare.text, L10n.text("ui.connected"))

        let connecting = CompactMeHeroStatusSummary.resolve(
            connectionStatus: .testing,
            isNetworkUnavailable: false,
            terminationTitle: nil,
            requiresRePairing: false,
            probeDetail: "中转 101 ms",
            routeTitle: "Tailscale"
        )
        XCTAssertEqual(connecting.text, L10n.text("ui.connecting"))
        XCTAssertTrue(connecting.isConnecting)
        XCTAssertFalse(connecting.isWarning)

        let networkDown = CompactMeHeroStatusSummary.resolve(
            connectionStatus: .connected("ok"),
            isNetworkUnavailable: true,
            terminationTitle: nil,
            requiresRePairing: false,
            probeDetail: nil,
            routeTitle: "Tailscale"
        )
        XCTAssertEqual(networkDown.text, L10n.text("ui.network_is_unavailable"))
        XCTAssertTrue(networkDown.isWarning)

        let terminated = CompactMeHeroStatusSummary.resolve(
            connectionStatus: .connected("ok"),
            isNetworkUnavailable: false,
            terminationTitle: "Token expired",
            requiresRePairing: false,
            probeDetail: nil,
            routeTitle: "Tailscale"
        )
        XCTAssertEqual(terminated.text, "Token expired")
        XCTAssertTrue(terminated.isWarning)

        let failed = CompactMeHeroStatusSummary.resolve(
            connectionStatus: .failed("timeout"),
            isNetworkUnavailable: false,
            terminationTitle: nil,
            requiresRePairing: false,
            probeDetail: nil,
            routeTitle: "Tailscale"
        )
        XCTAssertEqual(failed.text, L10n.text("ui.connection_interrupted"))
        XCTAssertTrue(failed.isWarning)
    }

    @MainActor
    func testDeviceStatusAndSwitchGrowAtAccessibilitySizes() throws {
        let suite = "ConnectionHeroDynamicType.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let hero = ConnectionHeroStatusCard(
            profileID: "current",
            deviceName: "Mac",
            hostPlatform: .apple,
            statusTitle: L10n.text("ui.connected"),
            statusTone: .connected("ok"),
            isConnecting: false,
            latencyDisplay: .init(text: "14 ms", tone: .good),
            isProbingLatency: false,
            isRefreshLatencyEnabled: true,
            versionDisplay: .resolve(isConnected: true, version: "1.2.3"),
            isMoreMenuDisabled: false,
            onRefreshLatency: {}
        ) { EmptyView() }
        let profile = ConnectionProfile(
            id: "other", displayName: "Mac", endpoint: "https://other.example.invalid", lastSuccessfulAt: nil
        )
        let current = ConnectionProfile(
            id: "current", displayName: "Mac", endpoint: "https://current.example.invalid", lastSuccessfulAt: nil
        )
        let model = ConnectionProfileSettingsModel(profiles: [current, profile], activeProfileID: current.id)
        let item = try XCTUnwrap(model.others.first)
        XCTAssertEqual(item.displayName, "Mac (2)")
        let other = ConnectionOtherComputerRow(
            item: item,
            isVerifying: false,
            isSwitchDisabled: false,
            onSwitch: {},
            onCopyConnectionInfo: {},
            onRename: {},
            onDelete: {}
        ) { EmptyView() }

        func height<V: View>(_ view: V, at size: DynamicTypeSize) -> CGFloat {
            let content = view.environmentObject(theme).environment(\.dynamicTypeSize, size)
            let fitted = UIHostingController(rootView: content)
                .sizeThatFits(in: CGSize(width: 321, height: 2_000))
            XCTAssertLessThanOrEqual(fitted.width, 322)
            return fitted.height
        }

        // 两档都使用纵向排列，排除横排改竖排造成的高度差。
        XCTAssertGreaterThan(height(hero, at: .accessibility5), height(hero, at: .accessibility1))
        // 去掉电脑名称本身的字号变化，只比较操作区域的增长。
        let name = Text(profile.displayName).settingsTitleFont()
        XCTAssertGreaterThan(
            height(other, at: .accessibility5) - height(name, at: .accessibility5),
            height(other, at: .accessibility1) - height(name, at: .accessibility1)
        )
    }

    @MainActor
    func testCompactMeHeroCardAndTranslucentMeSheetFitThreeBlocksInHalfHeightViewport() async throws {
        let suite = "CompactMeHeroCardTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let now = Date(timeIntervalSince1970: 1_782_900_000)
        let themeStore = ThemeStore(defaults: defaults)
        let tokens = themeStore.tokens(for: .light)
        let codexDisplay = CodexUsageWindowsDisplay.make(
            rateLimit: RateLimitSummary(
                limitID: "codex",
                limitName: "Codex",
                primaryUsedPercent: 30,
                secondaryUsedPercent: 64,
                primaryWindowDurationMins: 300,
                secondaryWindowDurationMins: 10_080
            ),
            now: now
        )
        let emptyClaudeDisplay = CodexUsageWindowsDisplay.make(
            rateLimit: nil,
            now: now,
            fallbackDisplayName: "Claude"
        )
        let agyDisplay = CodexUsageWindowsDisplay.make(
            rateLimit: RateLimitSummary(
                limitID: "agy",
                limitName: "Gemini",
                primaryUsedPercent: 22,
                secondaryUsedPercent: 43,
                primaryWindowDurationMins: 300,
                secondaryWindowDurationMins: 10_080
            ),
            now: now,
            fallbackDisplayName: "Gemini"
        )

        // 1. 已配对合体英雄卡（左侧 42x42 彩色图标格 + 样式 A 三列进度条）高度应紧凑。
        let pairedHero = CompactMeHeroCard(
            isUnpaired: false,
            deviceName: "Mac Studio",
            statusSummary: CompactMeHeroStatusSummary(
                text: "\(L10n.text("ui.connected")) · Tailscale 14 ms",
                isWarning: false,
                isConnecting: false
            ),
            statusTint: tokens.success,
            hostPlatform: .apple,
            codexDisplay: codexDisplay,
            claudeDisplay: emptyClaudeDisplay,
            includesCodex: true,
            includesClaude: false,
            agyDisplay: agyDisplay,
            includesAgy: true,
            isRefreshingQuota: false,
            onOpenDevices: {},
            onRefreshQuota: {}
        )
        .environmentObject(themeStore)
        .environment(\.colorScheme, .light)

        let heroSize = UIHostingController(rootView: pairedHero)
            .sizeThatFits(in: CGSize(width: 361, height: 320))
        XCTAssertGreaterThan(heroSize.height, 120)
        XCTAssertLessThanOrEqual(heroSize.height, 215, "样式 A 合体英雄卡应保持紧凑高度以便半高视口完整展示会话偏好")

        let standardHalfHeight = floor(852 * CompactMeSheetMetrics.defaultDetentFraction)
        let nativeSheetInlineNavBarHeight: CGFloat = 54
        let threeBlockEstimatedBottom = nativeSheetInlineNavBarHeight
            + 6
            + heroSize.height
            + 38 // 「会话偏好」分组标题（16 top + 16 text + 6 bottom）
            + (SettingsLayoutMetrics.standardRowHeight * 3)
        XCTAssertLessThanOrEqual(
            threeBlockEstimatedBottom,
            standardHalfHeight - 34,
            "带原生导航栏 + 3 列额度条英雄卡 + 完整「会话偏好」三行必须稳稳落在默认半高视口与安全区内：total=\(threeBlockEstimatedBottom), usable=\(standardHalfHeight - 34)"
        )

        // 2. 未配对英雄卡不显示额度区，高度更紧凑。
        let unpairedHero = CompactMeHeroCard(
            isUnpaired: true,
            deviceName: "",
            statusSummary: CompactMeHeroStatusSummary(
                text: L10n.text("ui.not_connected"),
                isWarning: true,
                isConnecting: false
            ),
            statusTint: tokens.warning,
            hostPlatform: .genericComputer,
            codexDisplay: CodexUsageWindowsDisplay.make(rateLimit: nil, now: now),
            claudeDisplay: emptyClaudeDisplay,
            includesCodex: false,
            includesClaude: false,
            agyDisplay: CodexUsageWindowsDisplay.make(rateLimit: nil, now: now, fallbackDisplayName: "Gemini"),
            includesAgy: false,
            isRefreshingQuota: false,
            onOpenDevices: {},
            onRefreshQuota: {}
        )
        .environmentObject(themeStore)
        .environment(\.colorScheme, .light)

        let unpairedSize = UIHostingController(rootView: unpairedHero)
            .sizeThatFits(in: CGSize(width: 361, height: 220))
        XCTAssertGreaterThan(unpairedSize.height, 48)
        XCTAssertLessThan(unpairedSize.height, heroSize.height)

        // 3. 验证原生导航栏 + 原生 Form 半透明「我的」弹窗在标准 iPhone 默认半高（68% of 852pt）内同时完整露出
        //    ① 主机卡 ② 剩余额度 ③ 完整「会话偏好」三行（末行 settings.defaultSendMethod）。
        let keychain = TestKeychainOperations()
        let appStore = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: keychain))
        appStore.replaceConnectionProfiles([
            ConnectionProfile(id: "me-sheet-test", displayName: "Mac Studio", endpoint: "https://example.invalid", lastSuccessfulAt: nil)
        ])
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore()
        )
        let settingsView = SettingsView(
            isInitialSetup: false,
            showsDoneButton: true,
            showsDeviceEntry: true,
            usesTranslucentSheetPresentation: true
        )
        .environmentObject(appStore)
        .environmentObject(sessionStore)
        .environmentObject(themeStore)
        .environmentObject(ManagedConnectionEntitlementStore(
            storeKit: LiveManagedConnectionStoreKitClient(),
            entitlementAPI: LiveManagedConnectionEntitlementAPIClient()
        ))
        .defaultAppStorage(defaults)
        .environment(\.colorScheme, .light)
        .environment(\.accessibilityEnabled, true)

        let halfHeight = floor(852 * CompactMeSheetMetrics.defaultDetentFraction)
        let bounds = CGRect(x: 0, y: 0, width: 393, height: halfHeight)
        let host = UIHostingController(rootView: settingsView)
        host.traitOverrides.userInterfaceIdiom = .phone
        host.traitOverrides.horizontalSizeClass = .compact
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        // 这里按 393 pt 宽度测量表单。系统工具栏由真实 sheet 宿主提供，
        // 关闭按钮的标识和操作由 DeviceSettingsNavigationUITests.testCompactMeSheetClosesFromToolbar 验证。
        let expectedIDs = [
            "settings.deviceCard",
            "settings.tokenUsage",
            "settings.tokenUsage.refresh",
            "settings.defaultModels",
            "settings.defaultPermissions",
            "settings.defaultSendMethod",
        ]
        let deadline = ContinuousClock.now + .seconds(5)
        var frames: [String: CGRect] = [:]
        repeat {
            window.frame = bounds
            host.view.frame = window.bounds
            window.layoutIfNeeded()
            frames = Dictionary(uniqueKeysWithValues: expectedIDs.compactMap { id in
                accessibilityFrame(forIdentifier: id, in: window).map { (id, $0) }
            })
            if frames.count == expectedIDs.count,
               let frame = frames["settings.defaultSendMethod"], frame.height > 0 { break }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        for id in expectedIDs {
            XCTAssertNotNil(frames[id], "半高「我的」弹窗应暴露 \(id)")
        }
        let thirdRowFrame = try XCTUnwrap(frames["settings.defaultSendMethod"])
        XCTAssertGreaterThan(thirdRowFrame.height, 0)
        XCTAssertLessThanOrEqual(
            thirdRowFrame.maxY,
            halfHeight - 24,
            "默认半高弹窗必须完整露出「会话偏好」末行（运行中发送），不能截断在视口外：frame=\(thirdRowFrame), halfHeight=\(halfHeight)"
        )
    }

    private func accessibilityFrame(forIdentifier id: String, in root: UIView) -> CGRect? {
        var visited = Set<ObjectIdentifier>()

        func extractIdentifier(of object: NSObject) -> String? {
            if let identifiable = object as? UIAccessibilityIdentification,
               let identifier = identifiable.accessibilityIdentifier,
               !identifier.isEmpty {
                return identifier
            }
            let selector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
            guard object.responds(to: selector),
                  let rawValue = object.perform(selector)?.takeUnretainedValue() as? String,
                  !rawValue.isEmpty else {
                return nil
            }
            return rawValue
        }

        func search(_ object: NSObject) -> CGRect? {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
            if extractIdentifier(of: object) == id {
                if let view = object as? UIView {
                    return view.convert(view.bounds, to: root)
                }
                return root.convert(object.accessibilityFrame, from: nil)
            }
            if let elements = object.accessibilityElements {
                for element in elements {
                    if let child = element as? NSObject, let found = search(child) {
                        return found
                    }
                }
            }
            let count = object.accessibilityElementCount()
            if count != NSNotFound && count > 0 {
                for index in 0..<count {
                    if let child = object.accessibilityElement(at: index) as? NSObject,
                       let found = search(child) {
                        return found
                    }
                }
            }
            if let view = object as? UIView {
                for subview in view.subviews {
                    if let found = search(subview) {
                        return found
                    }
                }
            }
            return nil
        }

        return search(root)
    }

    @MainActor
    func testSettingsConnectionCardRendersWithExplicitAndDefaultHostPlatform() throws {
        let suite = "SettingsConnectionCardPlatformTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let themeStore = ThemeStore(defaults: defaults)
        let tokens = themeStore.tokens(for: .light)

        let defaultCard = SettingsConnectionCard(
            deviceName: "Mac Studio",
            status: L10n.text("ui.connected"),
            savedDeviceCount: 2,
            statusTint: tokens.success,
            warningText: nil
        )
        .environmentObject(themeStore)
        .environment(\.colorScheme, .light)

        let platformCard = SettingsConnectionCard(
            deviceName: "Mac Studio",
            status: L10n.text("ui.connection_interrupted"),
            savedDeviceCount: 2,
            statusTint: tokens.warning,
            warningText: L10n.text("ui.connection_interrupted"),
            hostPlatform: .apple
        )
        .environmentObject(themeStore)
        .environment(\.colorScheme, .light)

        let defaultSize = UIHostingController(rootView: defaultCard)
            .sizeThatFits(in: CGSize(width: 361, height: 200))
        let platformSize = UIHostingController(rootView: platformCard)
            .sizeThatFits(in: CGSize(width: 361, height: 240))
        XCTAssertGreaterThan(defaultSize.height, 44)
        XCTAssertGreaterThan(platformSize.height, defaultSize.height)
    }

    private func assertDevicesSurvivesCommit(
        reason: SessionSelectionCommit.Reason,
        sessionID: SessionID?,
        expectedRoute: WorkbenchRestorationRoute,
        usesCompactNavigation: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var state = devicesState(usesCompactNavigation: usesCompactNavigation)

        _ = state.reduce(
            .selectionCommitted(commit(sessionID: sessionID, reason: reason)),
            usesCompactNavigation: usesCompactNavigation,
            selectedSessionID: sessionID
        )

        XCTAssertEqual(state.selection, .devices, file: file, line: line)
        XCTAssertEqual(state.route, expectedRoute, file: file, line: line)
        if usesCompactNavigation {
            XCTAssertEqual(state.compactSelectedTab, .devices, file: file, line: line)
        }
    }

    private func devicesState(usesCompactNavigation: Bool) -> WorkbenchNavigationState {
        var state = WorkbenchNavigationState(
            route: .session(id: "original-session", source: .workspaces)
        )
        _ = state.reduce(
            .open(.devices, source: nil),
            usesCompactNavigation: usesCompactNavigation,
            selectedSessionID: "original-session"
        )
        return state
    }

    private func commit(
        sessionID: SessionID?,
        reason: SessionSelectionCommit.Reason
    ) -> SessionSelectionCommit {
        SessionSelectionCommit(
            sequence: 1,
            projectID: "project",
            sessionID: sessionID,
            reason: reason
        )
    }
}
