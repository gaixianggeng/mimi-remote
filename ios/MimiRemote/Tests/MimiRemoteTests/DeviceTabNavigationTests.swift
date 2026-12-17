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

    func testMeAndDevicesSheetDestinationsNeverInheritNewSessionZoomSource() {
        for destination in [WorkbenchSheetDestination.me, .devices, .settings] {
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
    func testDevicesSheetRoutesRouteLinkPushToDevicePath() {
        let navigation = SettingsNavigationState()

        navigation.push(.tailcat, usesDevicePath: false)
        XCTAssertEqual(navigation.mePath, [.tailcat])
        XCTAssertTrue(navigation.devicePath.isEmpty)

        navigation.isPresentingDevicesSheet = true
        navigation.push(.tailcat, usesDevicePath: false)
        XCTAssertEqual(navigation.devicePath, [.tailcat])
        navigation.push(.tailcat, usesDevicePath: false)
        XCTAssertEqual(navigation.devicePath, [.tailcat], "重复点击不得重复压栈")
    }

    @MainActor
    func testCompactSingleCanvasBridgeFiltersAndHostSwitchReset() {
        let bridge = CompactSingleCanvasBridge()
        XCTAssertEqual(bridge.statusFilterRawValue, "all")
        XCTAssertEqual(bridge.workspaceFilterID, "all")
        XCTAssertEqual(bridge.searchScope, .currentWorkspace)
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
        bridge.searchScope = .allWorkspaces
        bridge.isSearchFocused = true
        bridge.activeWorkspaceID = "proj-2"

        bridge.resetForHostSwitch()
        XCTAssertEqual(bridge.statusFilterRawValue, "all")
        XCTAssertEqual(bridge.workspaceFilterID, "all")
        XCTAssertEqual(bridge.searchScope, .currentWorkspace)
        XCTAssertFalse(bridge.isSearchFocused)
        XCTAssertNil(bridge.activeWorkspaceID)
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
