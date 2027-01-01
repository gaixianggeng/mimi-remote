import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
extension ConversationDataFlowTests {
    func testLibraryPullCommitsVisiblePageWhileOtherRuntimeIsBlocked() async throws {
        let first = AgentWorkspace(project: makeProject(id: "first"))
        let visible = AgentWorkspace(project: makeProject(id: "visible"))
        let row = makeSession(id: "new", projectID: visible.id, title: "New", status: "history", source: "claude")
        let client = MockSessionStoreClient(
            projects: [first.project, visible.project], sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let gate = InitialLibrarySleepGate()
        client.workspacePageHandler = { workspace, runtime in
            if runtime == "codex" { await gate.wait(0) }
            return SessionsPage(sessions: runtime == "claude" && workspace.id == visible.id ? [row] : [])
        }
        let store = makeLibraryStore(client, workspaces: [first, visible])
        store.selectedProjectID = first.id
        store.libraryPullBudget = .seconds(2)
        await store.refreshVisibleSessionLibrary(workspaceID: visible.id, runtime: nil)
        XCTAssertEqual(store.sessionsByID[row.id]?.title, "New")
        XCTAssertTrue(store.isRefreshingSessionLibraryIndex)
        XCTAssertTrue(store.sessionLibraryIndexRefreshJob?.firstPage.fired == true)
        XCTAssertEqual(Set(client.requestedWorkspaceIDs), [visible.id])
        let job = store.sessionLibraryIndexRefreshJob
        await gate.release()
        await job?.task.value
        XCTAssertFalse(store.isRefreshingSessionLibraryIndex)
        XCTAssertEqual(client.requestedWorkspaceIDs.filter { $0 == visible.id }.count, 2)
        XCTAssertEqual(client.requestedWorkspaceIDs.filter { $0 == first.id }.count, 2)
    }

    func testLibraryPullHasIndependentBudgetAndSharesTraversal() async {
        let gate = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            controlledGlobalSessionsHandler: { _, _ in
                await gate.wait(0)
                return SessionsPage(sessions: [])
            }
        )
        let store = makeLibraryStore(client, workspaces: [])
        store.libraryPullBudget = .milliseconds(80)
        store.libraryTraversalBudget = .seconds(1)
        let first = Task { await store.refreshVisibleSessionLibrary(workspaceID: nil, runtime: nil) }
        await gate.waitUntilStarted()
        let job = store.sessionLibraryIndexRefreshJob
        await store.refreshVisibleSessionLibrary(workspaceID: nil, runtime: nil)
        await first.value
        XCTAssertTrue(store.isRefreshingSessionLibraryIndex)
        XCTAssertFalse(job?.firstPage.fired ?? true)
        XCTAssertEqual(client.requestedControlledGlobalCursors.count, 1)
        await gate.release()
        await job?.task.value
        XCTAssertFalse(store.isRefreshingSessionLibraryIndex)
    }

    func testLibraryPullReplacesStuckPollAndRejectsLateResponse() async {
        let workspace = AgentWorkspace(project: makeProject(id: "old"))
        let stale = makeSession(id: "stale", projectID: workspace.id, title: "Old", status: "history", source: "codex")
        let gate = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            controlledGlobalSessionsHandler: { _, _ in
                if await gate.delays.isEmpty {
                    await gate.wait(0)
                    return SessionsPage(sessions: [stale])
                }
                return SessionsPage(sessions: [])
            }
        )
        let store = makeLibraryStore(client, workspaces: [])
        store.libraryUpgradeBudget = .milliseconds(30)
        let poll = Task { await store.refreshSessionLibraryIndex() }
        await gate.waitUntilStarted()
        let previous = store.sessionLibraryIndexRefreshJob
        await store.refreshVisibleSessionLibrary(workspaceID: nil, runtime: nil)
        await poll.value
        XCTAssertTrue(previous?.task.isCancelled == true)
        XCTAssertEqual(client.requestedControlledGlobalCursors.count, 2)
        await gate.release()
        await previous?.task.value
        XCTAssertNil(store.sessionsByID[stale.id])
        XCTAssertNil(store.sessionLibraryIndexRefreshJob)
    }

    func testLibraryDeadlineReleasesUncooperativeRequestAndDoesNotRecordSuccess() async {
        let gate = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            controlledGlobalSessionsHandler: { _, _ in
                await gate.wait(0)
                return SessionsPage(sessions: [])
            }
        )
        let store = makeLibraryStore(client, workspaces: [])
        store.libraryTraversalBudget = .milliseconds(120)
        let poll = Task { await store.refreshSessionLibraryIndex() }
        await gate.waitUntilStarted()
        let previous = store.sessionLibraryIndexRefreshJob
        await poll.value
        XCTAssertNil(store.sessionLibraryIndexRefreshJob)
        XCTAssertNil(store.lastSessionLibraryIndexRefreshAt)
        await gate.release()
        await previous?.task.value
        XCTAssertNil(store.lastSessionLibraryIndexRefreshAt)
    }

    func testLibraryOfflineReleasesUpgradeWaitersOnSameEndpoint() async {
        let gate = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            controlledGlobalSessionsHandler: { _, _ in
                await gate.wait(0)
                return SessionsPage(sessions: [])
            }
        )
        let store = makeLibraryStore(client, workspaces: [])
        let poll = Task { await store.refreshSessionLibraryIndex() }
        await gate.waitUntilStarted()
        let previous = store.sessionLibraryIndexRefreshJob
        let manual = Task { await store.refreshSessionLibraryIndex(authoritative: true) }
        await Task.yield()
        let generation = store.sessionListGeneration
        store.applyNetworkReachabilityStatus(.init(sequence: 1, status: .unsatisfied))
        await poll.value
        await manual.value
        XCTAssertNotEqual(generation, store.sessionListGeneration)
        XCTAssertFalse(store.isRefreshingSessionLibraryIndex)
        await gate.release()
        await previous?.task.value
        XCTAssertEqual(client.requestedControlledGlobalCursors.count, 1)
        XCTAssertNil(store.lastSessionLibraryIndexRefreshAt)
    }

    func testLibraryPausesOnlyConsecutiveTimeoutsThenRetriesFailedRuntime() async {
        let workspaces = (0..<5).map { AgentWorkspace(project: makeProject(id: "directory-\($0)")) }
        let client = MockSessionStoreClient(
            projects: workspaces.map(\.project), sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        client.workspacePageHandler = { workspace, runtime in
            if runtime == "claude", workspace.id != workspaces[1].id {
                throw CodexAppServerConnectionError.outcomeUnknown(
                    method: "thread/list", id: .int(1), cause: L10n.text("ui.request_timed_out_after_sending")
                )
            }
            return SessionsPage(sessions: [])
        }
        var now = Date(timeIntervalSince1970: 100)
        let store = makeLibraryStore(client, workspaces: workspaces, now: { now })
        await store.refreshSessionLibraryIndex()
        XCTAssertEqual(client.requestedWorkspaceRuntimes.filter { $0 == "claude" }.count, 4)
        XCTAssertEqual(client.requestedWorkspaceRuntimes.filter { $0 == "codex" }.count, 5)
        XCTAssertFalse(client.requestedControlledGlobalRuntimes.contains("claude"))
        XCTAssertEqual(store.sessionLibrarySuccessAt["codex"], now)
        XCTAssertNil(store.sessionLibrarySuccessAt["claude"])
        client.workspacePageHandler = nil
        now = now.addingTimeInterval(16)
        await store.refreshSessionLibraryIndexIfStale()
        XCTAssertEqual(client.requestedWorkspaceRuntimes.filter { $0 == "claude" }.count, 9)
        XCTAssertEqual(client.requestedWorkspaceRuntimes.filter { $0 == "codex" }.count, 5)
        XCTAssertEqual(store.sessionLibrarySuccessAt["claude"], now)
        XCTAssertTrue(store.sessionLibraryRetryAt.isEmpty)
    }

    private func makeLibraryStore(
        _ client: MockSessionStoreClient, workspaces: [AgentWorkspace], now: @escaping () -> Date = Date.init
    ) -> SessionStore {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, sessionListNow: now
        )
        store.recentWorkspaces = workspaces
        return store
    }
}

private final class StalledInitializedTransport: CodexAppServerTransport {
    let inner = FakeCodexAppServerTransport()
    let gate = InitialLibrarySleepGate()

    func connect(url: URL, token: String) async throws {}
    func receive() async throws -> String? { try await inner.receive() }
    func close() async { await inner.close() }

    func send(_ text: String) async throws {
        if let request = try? decodeAppServerRequest(text), request.method == "initialize" {
            transportResponse(inner, id: request.id, result: #"{"userAgent":"fake"}"#)
        } else {
            await gate.wait(0)
        }
    }
}

extension CodexAppServerConnectionReliabilityTests {
    func testInitializedWriteUsesRemainingHandshakeDeadline() async throws {
        let transport = StalledInitializedTransport()
        let connection = CodexAppServerConnection(transport: transport, requestTimeout: 0.3)
        let guardTask = Task {
            try await Task.sleep(for: .seconds(2))
            await transport.gate.release()
        }
        defer { guardTask.cancel() }
        do {
            try await connection.connect(url: try XCTUnwrap(URL(string: "ws://localhost/")), token: "fixture")
            XCTFail("initialized 写入挂起时不能标记连接就绪")
        } catch CodexAppServerConnectionError.timeout(let method, _) {
            XCTAssertEqual(method, "initialize")
        }
        await transport.gate.release()
        let writes = await transport.gate.delays
        let ready = await connection.isReadyForRequests()
        XCTAssertEqual(writes.count, 1)
        XCTAssertFalse(ready)
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testLibraryWatchdogEvictsStuckDirectoryRequestBeforeRetry() async {
        let workspace = AgentWorkspace(project: makeProject(id: "deadline"))
        let client = MockSessionStoreClient(projects: [workspace.project], sessions: [])
        let gate = InitialLibrarySleepGate()
        client.workspacePageHandler = { _, _ in
            await gate.wait(0)
            return SessionsPage(sessions: [])
        }
        let store = makeLibraryStore(client, workspaces: [workspace])
        store.libraryTraversalBudget = .milliseconds(150)
        let stalled = Task { await store.refreshSessionLibraryIndex() }
        await gate.waitUntilStarted()
        let old = store.sessionLibraryIndexRefreshJob
        await stalled.value
        XCTAssertTrue(store.sessionListFirstPageInFlightByKey.isEmpty)
        client.workspacePageHandler = nil
        store.libraryTraversalBudget = .seconds(3)
        await store.refreshSessionLibraryIndex(authoritative: true)
        XCTAssertEqual(client.requestedWorkspaceIDs.count, 2)
        XCTAssertNotNil(store.sessionLibrarySuccessAt["codex"])
        await gate.release()
        await old?.task.value
    }

    func testLibraryDegradedGlobalFirstPageCannotRevokeOnHealthyLastPage() async {
        let previous = makeSession(
            id: "saved", projectID: "project", title: "Old", status: "history", source: "agy", runtimeProvider: "agy"
        )
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { runtime, cursor, _ in
                if runtime == "agy", cursor == nil {
                    return SessionsPage(
                        sessions: [], nextCursor: "next", hasMore: true,
                        listMeta: SessionListMeta(complete: false, degradedReason: "other_timeout")
                    )
                }
                return SessionsPage(sessions: [], listMeta: SessionListMeta(complete: true))
            }
        )
        let store = makeLibraryStore(client, workspaces: [])
        store.sessions = [previous]
        store.controlledGlobalSessionIDs = [previous.id]
        await store.refreshSessionLibraryIndex(authoritative: true)
        XCTAssertTrue(store.controlledGlobalSessionIDs.contains(previous.id))
        XCTAssertNotNil(store.sessionsByID[previous.id])
        XCTAssertNil(store.sessionLibrarySuccessAt["agy"])
        XCTAssertNotNil(store.sessionLibraryRetryAt["agy"])
    }

    func testLibraryBannerUsesVisibleCachedRuntimeAndConfirmationTime() async throws {
        let gate = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(
            projects: [], sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { runtime, _, _ in
                if runtime == "claude" { await gate.wait(0) }
                return SessionsPage(sessions: [])
            }
        )
        let store = makeLibraryStore(client, workspaces: [])
        let codex = makeSession(id: "a", projectID: "project", title: "A", status: "history", source: "codex")
        let claude = makeSession(id: "b", projectID: "project", title: "B", status: "history", source: "claude")
        store.sessions = [codex, claude]
        store.cachedSessionIndexProfileID = store.appStore.activeHostScope.profileID
        store.setCachedPreviewSessionIDs([codex.id, claude.id])
        let now = Date()
        store.sessionIndexConfirmedAtByID[codex.id] = now
        store.setCachedSessionIndexCapturedAt(now.addingTimeInterval(-86400))
        let task = Task { await store.refreshSessionLibraryIndex(onlyRuntime: "claude") }
        await gate.waitUntilStarted()
        let codexBanner = SessionIndexCacheBannerModel.resolve(
            appStore: store.appStore, sessionStore: store, visiblePreviews: [codex], now: now
        )
        XCTAssertEqual(codexBanner, SessionIndexCacheBannerModel.resolve(
            isShowingCachedSessionIndex: true, capturedAt: now, isSyncing: false, isNetworkUnavailable: false, now: now
        ))
        let claudeBanner = SessionIndexCacheBannerModel.resolve(
            appStore: store.appStore, sessionStore: store, visiblePreviews: [claude]
        )
        XCTAssertTrue(claudeBanner?.isSyncing == true)
        await gate.release()
        await task.value
    }

}

extension SessionIndexDiskCacheTests {
    func testPhoneLibraryRefreshControlFinishesWithAnotherRuntimeStillWaiting() async throws {
        let workspace = AgentWorkspace(project: makeProject(id: "sample"))
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [], runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let gate = InitialLibrarySleepGate()
        let row = makeSession(
            id: "live", projectID: workspace.id, title: "核对发布清单", status: "history", source: "codex",
            updatedAt: Date()
        )
        client.workspacePageHandler = { _, runtime in
            if runtime == "claude" { await gate.wait(0) }
            return SessionsPage(sessions: runtime == "codex" ? [row] : [])
        }
        let (app, _) = try await makeConfiguredAppStore(profileID: "pull")
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
            sessionIndexDiskCache: SessionIndexDiskCache(directoryURL: makeTempDirectory())
        )
        store.recentWorkspaces = [workspace]
        store.lastSessionLibraryIndexRefreshAt = Date()
        store.settleInitialSessionLibrary(profileID: store.appStore.activeHostScope.profileID)
        let theme = ThemeStore(defaults: makeIsolatedDefaults())
        XCTAssertFalse(app.hasNoConfiguredHost)
        let root = NavigationStack {
            SessionListView(isPhone: true, prefersTableDensity: false, usesCompactNavigation: true)
        }
        .environmentObject(store.appStore)
        .environmentObject(store)
        .environmentObject(theme)
        .environmentObject(store.workspaceAppearanceStore)
        .environment(\.compactSingleCanvasEmbedded, true)
        .environment(\.workbenchHasBottomTabBar, true)
        .environment(\.colorScheme, .light)
        let host = UIHostingController(rootView: root)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 780)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            Task { await gate.release() }
        }
        func findControl(_ view: UIView) -> UIRefreshControl? {
            if let control = (view as? UIScrollView)?.refreshControl { return control }
            for child in view.subviews {
                if let control = findControl(child) { return control }
            }
            return nil
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while findControl(host.view) == nil, ContinuousClock.now < deadline {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        let control = try XCTUnwrap(findControl(host.view))
        control.beginRefreshing()
        control.sendActions(for: .valueChanged)
        let end = ContinuousClock.now.advanced(by: .seconds(4))
        while control.isRefreshing || store.sessionsByID[row.id] == nil {
            if ContinuousClock.now >= end { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(control.isRefreshing)
        XCTAssertEqual(store.sessionsByID[row.id]?.title, row.title)
        XCTAssertTrue(store.isRefreshingSessionLibraryIndex)
        try await Task.sleep(for: .milliseconds(500))
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "library-pull-fast-page"
        attachment.lifetime = .keepAlways
        add(attachment)
        let job = store.sessionLibraryIndexRefreshJob
        await gate.release()
        await job?.task.value
        XCTAssertFalse(store.isRefreshingSessionLibraryIndex)
    }
}
