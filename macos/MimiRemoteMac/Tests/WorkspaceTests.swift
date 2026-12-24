import AppKit
import SwiftUI
import XCTest
@testable import MimiRemoteMac

@MainActor
final class WorkspaceTests: XCTestCase {
    func testOverviewWaitsForEnabledAssistantsWithoutBlockingAnAvailableOne() throws {
        let host = HostStore.preview(.ready)
        let status = try XCTUnwrap(host.status)
        func update(codexEnabled: Bool, agyReady: Bool) {
            let codex = AgentRuntimeStatus(
                id: "codex", title: "Codex", enabled: codexEnabled, state: .unavailable,
                authMode: nil, planType: nil, reason: "refresh_in_progress", rateLimits: nil
            )
            let agy = AgentRuntimeStatus(
                id: "agy", title: "Antigravity", enabled: agyReady, state: agyReady ? .available : .disabled,
                authMode: nil, planType: nil, reason: nil, rateLimits: nil
            )
            host.status = AgentStatus(
                processOK: true, serviceOK: true, processError: nil, serviceError: nil, version: status.version,
                endpoint: status.endpoint, configPath: "", projects: 0, doctorOK: true, doctor: status.doctor,
                pairExpires: nil, runtimeStatus: AgentRuntimeStatusSnapshot(
                    checkedAt: nil, runtimes: [codex, agy], refreshing: true
                ),
                moduleStatus: AgentModuleStatus(
                    codexEnabled: codexEnabled, claudeEnabled: false, agyEnabled: agyReady,
                    tailscaleEnabled: false, lanEnabled: true, tailscaleAvailable: false, lanAvailable: true
                )
            )
        }
        let header = OverviewHeader(store: host)
        update(codexEnabled: true, agyReady: false)
        XCTAssertEqual(header.step, .checkingAssistants)
        update(codexEnabled: true, agyReady: true)
        XCTAssertEqual(header.step, .pairing)
        update(codexEnabled: false, agyReady: false)
        XCTAssertEqual(header.step, .assistants)
    }

    func testSymbolsAreAvailableAndDistinct() {
        let names = WorkspacePage.allCases.map(\.symbol)
        XCTAssertEqual(Set(names).count, 5)
        for name in names + ["ipad.and.iphone"] {
            XCTAssertNotNil(NSImage(systemSymbolName: name, accessibilityDescription: nil), name)
        }
    }

    func testLoginAndServiceLaunchStayQuiet() {
        XCTAssertFalse(WorkspaceDelegate.backgroundLaunch(event: nil))
        for reason in [keyAELaunchedAsLogInItem, keyAELaunchedAsServiceItem] {
            let event = NSAppleEventDescriptor(
                eventClass: kCoreEventClass, eventID: kAEOpenApplication, targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
            )
            XCTAssertFalse(WorkspaceDelegate.backgroundLaunch(event: event))
            event.setParam(NSAppleEventDescriptor(enumCode: reason), forKeyword: keyAEPropData)
            XCTAssertTrue(WorkspaceDelegate.backgroundLaunch(event: event))
        }
    }

    func testSectionsRememberIndependentSelectionsAndSheetOwnsNavigation() {
        let workspace = WorkspaceState()
        workspace.reveal(.claude)
        workspace.agents.isPresented = false
        workspace.reveal(.lan)
        workspace.navigate(.assistants)
        XCTAssertEqual(workspace.agents.selected, .claude)
        XCTAssertFalse(workspace.agents.isPresented)
        XCTAssertEqual(workspace.networks.selected, .lan)
        XCTAssertTrue(workspace.networks.isPresented)
        workspace.sheet = .pairing
        workspace.reveal(.codex)
        workspace.navigate(.sessions)
        XCTAssertEqual(workspace.agents.selected, .claude)
        XCTAssertEqual(workspace.page, .assistants)
        workspace.leavePairing(for: .diagnostics, transport: .lan)
        XCTAssertNil(workspace.sheet)
        XCTAssertEqual(workspace.page, .diagnostics)
        XCTAssertEqual(workspace.returnTransport, .lan)
    }

    func testClientsDecodeWhitelistAndUnknownConnections() throws {
        let raw = """
        {"clients":[{"id":1,"platform":"ipad","runtimes":["codex","claude","untrusted","lan"],
          "connected_at":"2026-01-05T11:12:13Z"}],"unidentified_connections":2}
        """
        let snapshot = try JSONDecoder().decode(ClientSnapshot.self, from: Data(raw.utf8))
        let client = try XCTUnwrap(snapshot.clients.first)
        XCTAssertEqual(client.title, "Mimi Remote · iPad")
        XCTAssertEqual(client.runtimeTitles, "Codex、Claude Code")
        XCTAssertNotNil(client.start)
        XCTAssertEqual(snapshot.summary, "1 个客户端 · 2 条未识别连接")
        XCTAssertEqual(ClientPresence.State.online(snapshot).overviewTitle, "1 个客户端已连接（iPad） · 2 条未识别连接")
        XCTAssertEqual(ClientSnapshot(clients: [], unidentifiedConnections: 1).summary, "1 条未识别连接")
        XCTAssertThrowsError(try JSONDecoder().decode(ClientSnapshot.self, from: Data("{}".utf8)))
        XCTAssertEqual(AgentCommandClient.diagnosticsArguments(action: .clients), ["diagnostics", "clients", "--json"])
    }

    func testOverviewConnectionSummarySeparatesEmptyUnknownAndUnavailable() {
        typealias State = ClientPresence.State
        let empty = ClientSnapshot(clients: [], unidentifiedConnections: 0)
        let unknown = ClientSnapshot(clients: [], unidentifiedConnections: 2)
        XCTAssertEqual(State.online(empty).overviewTitle, "暂无客户端连接")
        XCTAssertEqual(State.online(unknown).overviewTitle, "2 条未识别连接")
        XCTAssertEqual(State.unavailable.overviewTitle, "暂时无法获取在线状态")
        XCTAssertEqual(State.offline.overviewTitle, "服务未就绪")
        XCTAssertEqual(State.loading.overviewTitle, "正在检查连接…")
    }

    func testOverviewConnectionSummaryPreservesTotalAndLimitsPlatformNames() {
        let clients = ["ipad", "iphone", "legacy", "mac"].enumerated().map { index, platform in
            ClientSnapshot.Client(id: index, platform: platform, runtimes: [], connectedAt: "")
        }
        let snapshot = ClientSnapshot(clients: clients, unidentifiedConnections: 0)
        XCTAssertEqual(ClientPresence.State.online(snapshot).overviewTitle, "4 个客户端已连接（iPad、iPhone、Mimi Remote…）")
    }

    func testClientRefreshAddsPlatformAndAgentSelectionAfterUpgrade() async {
        let presence = ClientPresence()
        let original = ClientSnapshot.Client(
            id: 1, platform: "legacy", runtimes: ["codex", "agy"], connectedAt: ""
        )
        await presence.refresh(ready: true) {
            ClientSnapshot(clients: [original], unidentifiedConnections: 0)
        }
        XCTAssertEqual(original.title, "Mimi Remote")
        XCTAssertEqual(original.compactTitle, "Mimi Remote")
        XCTAssertEqual(original.runtimeTitles, "Codex、Antigravity")
        XCTAssertTrue(presence.sessionScopes.isEmpty)

        let scope = ClientSessionScope(enabled: ["codex", "agy"], selection: "agy")
        for (platform, name) in [("iphone", "iPhone"), ("ipad", "iPad"), ("mac", "Mac")] {
            let updated = ClientSnapshot.Client(
                id: 2, platform: platform, runtimes: original.runtimes, connectedAt: "", sessionScope: scope
            )
            await presence.refresh(ready: true) {
                ClientSnapshot(clients: [updated], unidentifiedConnections: 0)
            }
            guard case .online(let snapshot) = presence.state else { return XCTFail("预期客户端在线") }
            XCTAssertEqual(snapshot.clients.map(\.title), ["Mimi Remote · \(name)"])
            XCTAssertEqual(snapshot.clients.map(\.compactTitle), [name])
            XCTAssertEqual(presence.sessionScopes, [scope])
        }
    }

    func testMissingServiceAndReadFailureNeverBecomeEmptyOnlineLists() async {
        let presence = ClientPresence()
        let empty = ClientSnapshot(clients: [], unidentifiedConnections: 0)
        await presence.refresh(ready: false) {
            XCTFail("不应查询已停止的服务")
            return empty
        }
        XCTAssertEqual(presence.state, .offline)
        await presence.refresh(ready: true) { empty }
        XCTAssertEqual(presence.state, .online(empty))
        await presence.refresh(ready: true) { throw URLError(.timedOut) }
        XCTAssertEqual(presence.state, .unavailable)
    }

    func testLateSnapshotCannotReplaceNewerState() async {
        let presence = ClientPresence()
        let stream = AsyncStream.makeStream(of: ClientSnapshot.self)
        let opened = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            await presence.refresh(ready: true) {
                opened.continuation.yield()
                var iterator = stream.stream.makeAsyncIterator()
                let result = await iterator.next()
                return try XCTUnwrap(result)
            }
        }
        var iterator = opened.stream.makeAsyncIterator()
        _ = await iterator.next()
        let originalRevision = presence.snapshotRevision
        await presence.refresh(ready: false) { throw URLError(.notConnectedToInternet) }
        let acceptedRevision = presence.snapshotRevision
        XCTAssertNotEqual(originalRevision, acceptedRevision)
        stream.continuation.yield(ClientSnapshot(clients: [], unidentifiedConnections: 0))
        await task.value
        XCTAssertEqual(presence.state, .offline)
        XCTAssertEqual(presence.snapshotRevision, acceptedRevision)
    }

    func testSessionScopeCombinesSelectionsWithinHostAvailability() {
        let host = SessionRuntime.allCases
        let phone = ClientSessionScope(enabled: ["agy", "claude"], selection: "agy")
        let tablet = ClientSessionScope(enabled: ["codex", "agy", "deepseek"], selection: "codex")
        XCTAssertEqual(SessionScope(host: host, clients: []).available, host)
        let single = SessionScope(host: host, clients: [phone])
        XCTAssertEqual(single.available, [.claude, .agy])
        XCTAssertEqual(single.preferred, .agy)
        let combined = SessionScope(host: [.codex, .claude, .agy], clients: [phone, tablet])
        XCTAssertEqual(combined.available, [.codex, .claude, .agy])
        XCTAssertEqual(combined.sourceCount, 2)
        XCTAssertNil(combined.preferred)
        let agree = ClientSessionScope(enabled: ["deepseek", "agy"], selection: "agy")
        XCTAssertEqual(SessionScope(host: host, clients: [agree, phone]).preferred, .agy)
        let disjoint = SessionScope(host: [.deepseek], clients: [phone])
        XCTAssertTrue(disjoint.available.isEmpty)
        XCTAssertNil(disjoint.preferred)
        XCTAssertNotEqual(disjoint.emptyMessage, SessionScope(host: [], clients: [phone]).emptyMessage)
    }

    func testSnapshotScopeSurvivesReadErrorAndEndsOnDisconnect() async throws {
        let raw = """
        {"clients":[{"id":1,"platform":"ipad","runtimes":["codex"],
          "session_scope":{"enabled":["codex","deepseek"],"selection":"deepseek","revision":3},
          "connected_at":"2026-01-05T11:12:13Z"}],"unidentified_connections":0}
        """
        let snapshot = try JSONDecoder().decode(ClientSnapshot.self, from: Data(raw.utf8))
        let presence = ClientPresence()
        await presence.refresh(ready: true) { snapshot }
        XCTAssertEqual(snapshot.clients.first?.selectedTitle, "DeepSeek")
        XCTAssertEqual(snapshot.clients.first?.enabledTitles, "Codex、DeepSeek")
        XCTAssertEqual(presence.sessionScopes.first?.enabled, ["codex", "deepseek"])
        await presence.refresh(ready: true) { throw URLError(.timedOut) }
        XCTAssertEqual(presence.sessionScopes.first?.selection, "deepseek")
        await presence.refresh(ready: true) { ClientSnapshot(clients: [], unidentifiedConnections: 0) }
        XCTAssertTrue(presence.sessionScopes.isEmpty)
        await presence.refresh(ready: true) { snapshot }
        await presence.refresh(ready: false) { snapshot }
        XCTAssertTrue(presence.sessionScopes.isEmpty)
    }

    private struct GatedSource: DesktopSessionSource {
        let gate: AsyncStream<Void>

        func prepareList(port: Int) async throws -> DesktopSessionReader {
            { runtime, _ in
                if runtime == .claude {
                    var iterator = self.gate.makeAsyncIterator()
                    _ = await iterator.next()
                }
                let row = DesktopSession(
                    threadID: runtime.rawValue, runtime: runtime, title: runtime.title, projectName: "Project", cwd: "",
                    updatedAt: nil, activity: .idle, holder: nil
                )
                return DesktopSessionListing(sessions: [row], hasMore: false)
            }
        }
    }

    func testFirstResultAppearsBeforeSlowSourceAndNarrowingRejectsLateRows() async {
        let gate = AsyncStream.makeStream(of: Void.self)
        let store = SessionsStore(source: GatedSource(gate: gate.stream))
        let loading = Task {
            await store.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.codex, .claude])
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while store.phase != .loaded && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(store.sessions.map(\.runtime), [.codex])
        XCTAssertTrue(store.isRefreshing)
        store.choose(.claude)
        XCTAssertTrue(store.waitingForFilteredSource)
        XCTAssertNil(store.emptyState)
        store.reconcileScope(SessionScope(host: [.codex], clients: []))
        gate.continuation.finish()
        await loading.value
        XCTAssertEqual(store.sessions.map(\.runtime), [.codex])
        XCTAssertFalse(store.isRefreshing)
        XCTAssertTrue(store.pendingRuntimes.isEmpty)
    }

#if DEBUG
    func testLocalSelectionSurvivesRemoteChangesUntilAssistantIsRemoved() throws {
        let store = SessionsStore.demo
        func scope(_ enabled: [String], _ selection: String) -> SessionScope {
            SessionScope(host: SessionRuntime.allCases, clients: [.init(enabled: enabled, selection: selection)])
        }
        let first = scope(["agy", "deepseek", "codex"], "agy")
        store.reconcileScope(first)
        store.browseCurrentFilter()
        XCTAssertEqual(store.filter, .agy)
        XCTAssertTrue(store.followsApp)
        XCTAssertEqual(store.recent(for: first).map(\.runtime), [.agy])
        store.choose(.deepseek)
        store.query = "Notes"
        store.select(try XCTUnwrap(store.sessions.first { $0.runtime == .deepseek }).id)
        let changed = scope(["agy", "deepseek", "codex"], "codex")
        store.reconcileScope(changed)
        XCTAssertEqual(store.filter, .deepseek)
        XCTAssertEqual(store.recent(for: changed).map(\.runtime), [.deepseek])
        XCTAssertTrue(store.isShowingDetail)
        let narrowed = scope(["agy", "codex"], "codex")
        store.reconcileScope(narrowed)
        XCTAssertEqual(store.filter, .codex)
        XCTAssertTrue(store.followsApp)
        XCTAssertEqual(store.query, "Notes")
        XCTAssertFalse(store.isShowingDetail)
        XCTAssertNil(store.selectedID)
        XCTAssertTrue(store.sessions.allSatisfy { narrowed.available.contains($0.runtime) })
        XCTAssertEqual(store.recent(for: narrowed).map(\.runtime), [.codex, .codex, .codex])
    }

    func testPairingReentryKeepsOnlyRequestedTransport() {
        let store = HostStore.preview(.ready)
        store.presentPairing(.lan)
        store.presentPairing(.tailcat)
        XCTAssertEqual(store.preferredPairingTransport, .lan)
        store.workspace.leavePairing(for: .diagnostics, transport: .tailscale)
        store.presentPairing(store.workspace.returnTransport)
        XCTAssertEqual(store.preferredPairingTransport, .tailscale)
        XCTAssertNil(store.workspace.returnTransport)
        XCTAssertNil(store.pairing)
    }

    func testWorkspaceDefaultsToMoonlightAndKeepsPreviousSelections() {
        XCTAssertEqual(WorkspaceCover.defaultCover, .moonlit)
        XCTAssertEqual(WorkspaceCover.allCases.count, 8)
        XCTAssertEqual(WorkspaceCover(rawValue: "OrbitAtlantis"), .atlantis)
        XCTAssertEqual(WorkspaceCover(rawValue: "OrbitBahamas"), .bahamas)
        XCTAssertEqual(WorkspaceCover(rawValue: "OrbitRollout"), .rollout)
        XCTAssertEqual(WorkspaceCover(rawValue: "OrbitHorizon"), .horizon)
    }

    func testSpaceCoversResolveInApplicationBundle() throws {
        for cover in WorkspaceCover.allCases {
            let image = try XCTUnwrap(NSImage(named: cover.rawValue), cover.title)
            XCTAssertGreaterThan(image.size.width, 1000, cover.title)
            XCTAssertTrue(cover.credit.contains("NASA"))
        }
    }

    func testCoverImportNeverOverridesANewerSelection() {
        let workspace = WorkspaceState()
        let photo = NSImage(size: NSSize(width: 8, height: 8))
        let first = workspace.beginCoverImport()
        workspace.useBuiltInCover()
        XCTAssertFalse(workspace.finishCoverImport(first, image: photo))
        XCTAssertNil(workspace.localCover)

        let slow = workspace.beginCoverImport()
        let latest = workspace.beginCoverImport()
        XCTAssertTrue(workspace.finishCoverImport(latest, image: photo))
        XCTAssertFalse(workspace.finishCoverImport(slow, image: nil))
        XCTAssertTrue(workspace.localCover === photo)
        workspace.useBuiltInCover()
        XCTAssertNil(workspace.localCover)
    }

    func testLocalCoverDownsamplesAndRejectsInvalidData() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4000, pixelsHigh: 500, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
        let image = try XCTUnwrap(WorkspaceCover.readLocalImage(url))
        XCTAssertEqual(image.width, 3200)
        XCTAssertEqual(image.height, 400)
        try Data("invalid".utf8).write(to: url)
        XCTAssertNil(WorkspaceCover.readLocalImage(url))
    }

    func testOverviewFollowsScopeAndOpensFeaturedSession() throws {
        let host = HostStore.preview(.ready)
        let workspace = host.workspace
        workspace.prepareDemo()
        let scope = SessionScope(host: SessionRuntime.allCases, clients: [])
        let sessions = workspace.sessions
        let rows = sessions.recent(for: scope, limit: 5)
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(rows.first?.id, sessions.sessions.max { ($0.updatedAt ?? .distantPast) < ($1.updatedAt ?? .distantPast) }?.id)
        sessions.choose(.claude)
        XCTAssertTrue(sessions.hasRecent(for: scope))
        XCTAssertFalse(sessions.hasRecent(for: SessionScope(host: [.codex], clients: [])))
        sessions.query = "unrelated query"
        let latest = try XCTUnwrap(sessions.recent(for: scope, limit: 5).first)
        XCTAssertEqual(latest.runtime, .claude)
        let header = OverviewHeader(store: host, latest: latest)
        XCTAssertEqual(header.featured?.id, latest.id)
        workspace.showSession(latest)
        XCTAssertEqual(workspace.page, .sessions)
        XCTAssertTrue(sessions.isShowingDetail)
        XCTAssertEqual(sessions.selectedSession?.id, latest.id)
        XCTAssertEqual(sessions.scrollAnchor, latest.id)
        XCTAssertTrue(sessions.query.isEmpty)
        host.lifecycle = .stopped
        XCTAssertNil(header.featured)
    }

    func testDeviceLinkShowsClientListWithoutDismissingAnActiveSheet() {
        let workspace = WorkspaceState()
        workspace.reveal(.lan)
        workspace.navigate(.overview)
        workspace.sheet = .pairing
        workspace.showClients()
        XCTAssertEqual(workspace.page, .overview)
        XCTAssertTrue(workspace.networks.isPresented)
        workspace.sheet = nil
        workspace.showClients()
        XCTAssertEqual(workspace.page, .connections)
        XCTAssertFalse(workspace.networks.isPresented)
        XCTAssertEqual(workspace.networks.selected, .lan)
    }

    func testNativeLayoutsFitInNormalAndCompactWindows() async {
        for (width, height, dark, page) in [
            (1060, 680, true, WorkspacePage.overview),
            (1060, 680, false, .overview),
            (1060, 680, false, .connections),
            (600, 480, true, .overview),
            (600, 480, false, .connections),
            (600, 480, true, .diagnostics),
            (600, 480, false, .sessions),
            (1060, 680, true, .sessions),
            (600, 480, true, .assistants),
            (1060, 680, true, .assistants)
        ] {
            let host = HostStore.preview(.ready)
            host.workspace.prepareDemo()
            await host.refreshTailcatStatus()
            if page == .assistants { host.workspace.reveal(.codex) }
            else { host.workspace.navigate(page) }
            let size = NSSize(width: width, height: height)
            let view = NSHostingView(rootView: WorkspaceView(store: host).environment(\.colorScheme, dark ? .dark : .light))
            view.frame = NSRect(origin: .zero, size: size)
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = view
            window.setContentSize(size)
            view.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(view.fittingSize.width, size.width + 1)
            window.contentView = nil
        }
    }
#endif
}

extension HostStoreTests {
    func testQuitFailureReportsBackWithoutAWindow() async {
        let reported = expectation(description: "停止失败时重新展示主窗口")
        let store = makeStore(
            configExists: true,
            unregisterAgent: { throw URLError(.cannotConnectToHost) },
            terminateApplication: { XCTFail("退出失败时应保留 App") }
        )
        await store.bootstrap()
        store.requestStopServiceAndQuit { reported.fulfill() }
        await fulfillment(of: [reported], timeout: 2)
        XCTAssertFalse(store.isBusy)
        XCTAssertFalse(store.isStoppingForQuit)
        XCTAssertNotNil(store.lastError)
    }
}
