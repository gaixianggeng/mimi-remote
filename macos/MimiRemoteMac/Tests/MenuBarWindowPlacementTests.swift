import XCTest
@testable import MimiRemoteMac

final class MenuBarWindowPlacementTests: XCTestCase {
    func testMovesOverlappingWindowBelowMenuBar() {
        let screen = CGRect(x: 0, y: 0, width: 2_560, height: 1_440)
        let window = CGRect(x: 1_000, y: 827, width: 356, height: 610)

        let correctedY = MenuBarWindowPlacement.correctedOriginY(
            windowFrame: window,
            screenFrame: screen,
            menuBarHeight: 30
        )

        XCTAssertEqual(correctedY, 800)
    }

    func testKeepsAlreadyValidSystemPosition() {
        let screen = CGRect(x: 2_560, y: 0, width: 2_560, height: 1_440)
        let window = CGRect(x: 3_600, y: 780, width: 356, height: 600)

        let correctedY = MenuBarWindowPlacement.correctedOriginY(
            windowFrame: window,
            screenFrame: screen,
            menuBarHeight: 30
        )

        XCTAssertEqual(correctedY, window.minY)
    }
}

@MainActor
final class MenuBarContentTests: XCTestCase {
    func testDeviceSummaryDistinguishesNoClientsUnknownAndUnidentified() {
        let empty = ClientSnapshot(clients: [], unidentifiedConnections: 0)
        let other = ClientSnapshot(clients: [], unidentifiedConnections: 2)
        XCTAssertEqual(MenuBarPresentation.connectionTitle(.online(empty)), "暂无设备连接")
        XCTAssertEqual(MenuBarPresentation.connectionTitle(.online(other)), "2 条未识别连接")
        XCTAssertEqual(MenuBarPresentation.connectionTitle(.unavailable), "连接状态未知")
        XCTAssertEqual(MenuBarPresentation.connectionTitle(.loading), "正在检查连接…")
        let host = HostStore.preview(.ready)
        XCTAssertEqual(MenuBarPresentation.statusDetail(host), "已连接 2 台设备")
        host.lifecycle = .stopped
        XCTAssertEqual(MenuBarPresentation.statusDetail(host), "可在概览启动服务")
    }

    func testMenuOnlyShowsCurrentScopeAndOpensTheChosenConversation() throws {
        let host = HostStore.preview(.ready)
        let sessions = host.workspace.sessions
        let rows = sessions.menuRecents(for: host)
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(rows, sessions.recent(for: host.sessionScope, limit: 5))
        sessions.choose(.claude)
        sessions.query = "unrelated query"
        let filtered = sessions.menuRecents(for: host)
        XCTAssertTrue(filtered.allSatisfy { $0.runtime == .claude })
        let chosen = try XCTUnwrap(filtered.last)
        XCTAssertTrue(sessions.openFromMenu(chosen, on: host))
        XCTAssertEqual(host.workspace.page, .sessions)
        XCTAssertTrue(sessions.isShowingDetail)
        XCTAssertEqual(sessions.selectedSession, chosen)
        XCTAssertEqual(sessions.query, "")
        host.workspace.presence.invalidate()
        XCTAssertTrue(sessions.menuRecents(for: host).isEmpty)
        XCTAssertFalse(sessions.openFromMenu(chosen, on: host))
    }

    func testMenuRespectsSheetsAndKeepsFollowingChangedClientSelection() throws {
        let host = HostStore.preview(.ready)
        let sessions = host.workspace.sessions
        let previous = ClientSessionScope(enabled: ["codex", "claude", "agy", "deepseek"], selection: "codex")
        sessions.follow(SessionScope(host: host.sessionScope.hostEnabled, clients: [previous]))
        XCTAssertEqual(sessions.filter, .codex)
        let chosen = try XCTUnwrap(sessions.menuRecents(for: host).first { $0.runtime == .claude })
        host.workspace.sheet = .pairing
        XCTAssertFalse(sessions.openFromMenu(chosen, on: host))
        XCTAssertNil(sessions.selectedSession)
        host.workspace.sheet = nil
        XCTAssertTrue(sessions.openFromMenu(chosen, on: host))
        XCTAssertEqual(sessions.filter, SessionsStore.RuntimeFilter(host.sessionScope.preferred))
        XCTAssertTrue(sessions.followsApp)
        XCTAssertEqual(sessions.selectedSession, chosen)
    }

    func testMenuHidesCachedTitlesDuringSetupOrWhenServiceStops() {
        let host = HostStore.preview(.ready)
        let sessions = host.workspace.sessions
        XCTAssertFalse(sessions.menuRecents(for: host).isEmpty)
        for state in [HostLifecycleState.stopped, .notConfigured, .migrationRequired, .starting, .failed("error")] {
            host.lifecycle = state
            XCTAssertTrue(sessions.menuRecents(for: host).isEmpty)
        }
        host.lifecycle = .ready
        host.status = nil
        XCTAssertTrue(sessions.menuRecents(for: host).isEmpty)
    }
}
