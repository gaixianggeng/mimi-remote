import SwiftUI
import XCTest
@testable import MimiRemote

private extension InitialLibrarySleepGate {
    func requireLibraryRequest() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while delays.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try XCTUnwrap(delays.first, "未收到预期的会话库请求")
    }
}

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

    func testLibraryPullUsesOneSpinnerThenOffersRetryUntilMatchingPageArrives() async throws {
        let first = AgentWorkspace(project: makeProject(id: "visible"))
        let other = AgentWorkspace(project: makeProject(id: "other"))
        let gate = InitialLibrarySleepGate()
        let later = InitialLibrarySleepGate()
        let row = makeSession(id: "cached", projectID: first.id, title: "Cached", status: "history", source: "codex")
        let client = MockSessionStoreClient(projects: [first.project, other.project], sessions: [])
        client.workspacePageHandler = { workspace, _ in
            if workspace.id == first.id {
                await gate.wait(0)
                return SessionsPage(sessions: [row])
            }
            await later.wait(0)
            return SessionsPage(sessions: [])
        }
        defer {
            Task {
                await gate.release()
                await later.release()
            }
        }
        let store = makeLibraryStore(client, workspaces: [first, other])
        // 联机页只有命中当前已配对主机的档案，才能解除该主机的缓存预览标记。
        _ = try await store.appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://localhost:8787", token: UUID().uuidString,
            profileTarget: .newProfile(id: "pull", displayName: "Pull"), installationID: "install-pull"
        ))
        let now = Date()
        let captured = now.addingTimeInterval(-60)
        store.sessions = [row]
        store.cachedSessionIndexProfileID = store.appStore.activeHostScope.profileID
        store.setCachedPreviewSessionIDs([row.id])
        store.setCachedSessionIndexCapturedAt(captured)
        store.libraryPullBudget = .milliseconds(300)
        func banner() throws -> SessionIndexCacheBannerModel {
            try XCTUnwrap(SessionIndexCacheBannerModel.resolve(
                appStore: store.appStore, sessionStore: store, visiblePreviews: [row], now: now
            ))
        }
        let manual = Task { await store.refreshVisibleSessionLibrary(workspaceID: first.id, runtime: "codex") }
        try await gate.requireLibraryRequest()
        let job = try XCTUnwrap(store.sessionLibraryIndexRefreshJob)
        XCTAssertTrue(store.isWaitingForLibraryPull)
        XCTAssertTrue(try banner().isSyncing)
        XCTAssertFalse(try banner().showsProgress)
        XCTAssertFalse(try banner().showsRetry)
        await manual.value
        XCTAssertFalse(store.isWaitingForLibraryPull)
        XCTAssertFalse(job.firstPage.fired)
        let timeout = try banner()
        XCTAssertFalse(timeout.showsProgress)
        XCTAssertFalse(timeout.isSyncing)
        XCTAssertTrue(timeout.showsRetry)
        let timestamp = SessionListPresentation.timestampText(
            for: captured, now: now, calendar: .autoupdatingCurrent, locale: .autoupdatingCurrent
        )
        XCTAssertEqual(timeout.text, L10n.format("ui.session_cache_last_synced_at", timestamp))
        XCTAssertNil(SessionIndexCacheBannerModel.resolve(
            appStore: store.appStore, sessionStore: store, visiblePreviews: []
        ))
        store.appStore.connectionStatus = .failed("offline")
        XCTAssertFalse(try banner().showsRetry)
        store.appStore.connectionStatus = .connected("test")
        await gate.release()
        try await later.requireLibraryRequest()
        XCTAssertTrue(job.firstPage.fired)
        XCTAssertTrue(store.isRefreshingSessionLibraryIndex)
        XCTAssertNil(store.currentLibraryPullTimeout)
        XCTAssertFalse(store.isCachedPreviewSession(row.id))
        await later.release()
        await job.task.value
    }

    func testLibraryPullTimeoutDoesNotSurviveRouteChangeOrOfflineRecovery() async {
        for offline in [false, true] {
            let gate = InitialLibrarySleepGate()
            let client = MockSessionStoreClient(projects: [], sessions: [], controlledGlobalSessionsHandler: { _, _ in
                await gate.wait(0)
                return SessionsPage(sessions: [])
            })
            let store = makeLibraryStore(client, workspaces: [])
            store.libraryPullBudget = .milliseconds(80)
            await store.refreshVisibleSessionLibrary(workspaceID: nil, runtime: nil)
            let job = store.sessionLibraryIndexRefreshJob
            XCTAssertNotNil(store.currentLibraryPullTimeout)
            if offline {
                store.applyNetworkReachabilityStatus(.init(sequence: 1, status: .unsatisfied))
                XCTAssertNil(store.currentLibraryPullTimeout)
                store.applyNetworkReachabilityStatus(.init(sequence: 2, status: .satisfied))
            } else {
                store.appStore.setTailcatExperimentEndpoint("http://localhost:8787")
            }
            XCTAssertNil(store.currentLibraryPullTimeout)
            await gate.release()
            await job?.task.value
            XCTAssertNil(store.currentLibraryPullTimeout)
        }
    }

    func testLibraryPullClearsTimeoutAtDirectoryCompletionBeforeGlobalDiscoveryFinishes() async throws {
        let workspace = AgentWorkspace(project: makeProject(id: "empty"))
        let directory = InitialLibrarySleepGate()
        let global = InitialLibrarySleepGate()
        defer { Task { await global.release() } }
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            controlledGlobalSessionsHandler: { _, _ in
                await global.wait(0)
                return SessionsPage(sessions: [])
            }
        )
        client.workspacePageHandler = { _, _ in
            await directory.wait(0)
            return SessionsPage(sessions: [])
        }
        let store = makeLibraryStore(client, workspaces: [workspace])
        store.libraryPullBudget = .milliseconds(80)
        await store.refreshVisibleSessionLibrary(workspaceID: workspace.id, runtime: "codex")
        let job = store.sessionLibraryIndexRefreshJob
        XCTAssertNotNil(store.currentLibraryPullTimeout)
        await directory.release()
        try await global.requireLibraryRequest()
        XCTAssertTrue(store.isRefreshingSessionLibraryIndex)
        XCTAssertNil(store.currentLibraryPullTimeout)
        await global.release()
        await job?.task.value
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

    func testLibraryPullRetryReplacesStalledDirectoryPollAndPreservesForegroundPage() async throws {
        let target = AgentWorkspace(project: makeProject(id: "target"))
        let other = AgentWorkspace(project: makeProject(id: "foreground"))
        let live = makeSession(id: "live", projectID: target.id, title: "Live", status: "history", source: "codex")
        let client = MockSessionStoreClient(projects: [target.project, other.project], sessions: [])
        let stalled = InitialLibrarySleepGate()
        let foreground = InitialLibrarySleepGate()
        defer {
            Task {
                await stalled.release()
                await foreground.release()
            }
        }
        client.workspacePageHandler = { workspace, _ in
            if workspace.id == other.id {
                await foreground.wait(0)
                return SessionsPage(sessions: [])
            }
            // 轮询和升级后的首次下拉均不响应取消，只有重试能拿到新页。
            if await stalled.delays.count < 2 {
                await stalled.wait(0)
                return SessionsPage(sessions: [])
            }
            return SessionsPage(sessions: [live])
        }
        let store = makeLibraryStore(client, workspaces: [target, other])
        store.libraryUpgradeBudget = .milliseconds(30)
        store.libraryPullBudget = .milliseconds(300)
        let user = Task {
            try await store.sessionListFirstPage(
                workspace: other, limit: SessionStore.initialSessionPageLimit, reuseRecent: false,
                consistency: .authoritative, source: .workspaceForeground, runtimeProvider: "codex"
            )
        }
        try await foreground.requireLibraryRequest()
        let (key, page) = try XCTUnwrap(store.sessionListFirstPageInFlightByKey.first)
        XCTAssertNil(page.libraryOwner)

        let poll = Task { await store.refreshSessionLibraryIndex() }
        try await stalled.requireLibraryRequest()
        let old = try XCTUnwrap(store.sessionLibraryIndexRefreshJob)
        await store.refreshVisibleSessionLibrary(workspaceID: target.id, runtime: "codex")
        let pull = try XCTUnwrap(store.sessionLibraryIndexRefreshJob)
        XCTAssertTrue(old.task.isCancelled)
        XCTAssertTrue(pull.authoritative)
        XCTAssertNotNil(store.currentLibraryPullTimeout)
        XCTAssertEqual(client.requestedWorkspaceIDs.filter { $0 == target.id }.count, 2)
        XCTAssertEqual(store.sessionListFirstPageInFlightByKey[key]?.id, page.id)

        store.libraryPullBudget = .seconds(2)
        await store.refreshVisibleSessionLibrary(workspaceID: target.id, runtime: "codex")
        XCTAssertTrue(pull.task.isCancelled)
        XCTAssertEqual(client.requestedWorkspaceIDs.filter { $0 == target.id }.count, 3)
        XCTAssertEqual(store.sessionsByID[live.id]?.title, live.title)
        XCTAssertNil(store.currentLibraryPullTimeout)
        XCTAssertEqual(store.sessionListFirstPageInFlightByKey[key]?.id, page.id)
        XCTAssertFalse(page.task.isCancelled)

        await stalled.release()
        await foreground.release()
        _ = try await user.value
        await poll.value
        await old.task.value
        await pull.task.value
        await store.sessionLibraryIndexRefreshJob?.task.value
        XCTAssertNotNil(store.sessionsByID[live.id])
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

    func testLibraryRetirementKeepsOnlyCurrentDirectoryPagesBeforeBlockedRequestReturns() async throws {
        enum Stop: CaseIterable { case watchdog, background, dragging, poll, newRoute, newHost, revoked }
        let workspaces = (1...3).map { AgentWorkspace(project: makeProject(id: "ws-\($0)")) }
        let rows = workspaces.map {
            makeSession(id: "row-\($0.id)", projectID: $0.id, title: $0.id, status: "history", source: "codex")
        }
        for stop in Stop.allCases {
            let gate = InitialLibrarySleepGate()
            defer { Task { await gate.release() } }
            let client = MockSessionStoreClient(projects: workspaces.map(\.project), sessions: [])
            client.workspacePageHandler = { workspace, _ in
                if workspace.id == workspaces[2].id { await gate.wait(0) }
                return SessionsPage(sessions: rows.filter { $0.projectID == workspace.id })
            }
            let store = makeLibraryStore(client, workspaces: workspaces)
            let app = store.appStore
            if stop == .watchdog { store.libraryTraversalBudget = .milliseconds(600) }
            let refresh = Task {
                if stop == .poll {
                    await store.refreshSessionLibraryIndex()
                } else {
                    await store.refreshVisibleSessionLibrary(workspaceID: nil, runtime: nil)
                }
            }
            try await gate.requireLibraryRequest()
            let job = try XCTUnwrap(store.sessionLibraryIndexRefreshJob)
            XCTAssertNotNil(store.sessionsByID[rows[0].id])
            if stop != .poll { XCTAssertTrue(job.firstPage.fired) }
            switch stop {
            case .watchdog:
                await job.finished.wait(until: .now.advanced(by: .seconds(3)))
            case .background:
                store.suspendForBackground()
            case .poll:
                store.cancelSessionLibraryRefresh()
            case .dragging:
                store.setWorkspaceHorizontalScrollActive(true)
                store.cancelSessionLibraryRefresh()
                XCTAssertNil(store.sessionsByID[rows[1].id])
                XCTAssertEqual(store.deferredSessionLibraryCommits.count, 1)
                store.setWorkspaceHorizontalScrollActive(false)
            case .newRoute:
                app.setTailcatExperimentEndpoint("http://localhost:8787")
                XCTAssertNotEqual(app.connectionGeneration, job.generation.route)
                store.cancelSessionLibraryRefresh()
            case .newHost:
                _ = try await app.commitConnectionSettings(PreparedConnectionSettings(
                    endpoint: "http://localhost:8787", token: UUID().uuidString,
                    profileTarget: .newProfile(id: "new-host", displayName: "New Host")
                ))
                XCTAssertNotEqual(app.activeHostScope, job.hostScope)
                store.cancelSessionLibraryRefresh()
            case .revoked:
                app.markCredentialsInvalid()
                store.cancelSessionLibraryRefresh()
            }
            let keepPages = stop == .watchdog || stop == .background || stop == .dragging || stop == .poll
            XCTAssertNil(store.sessionLibraryIndexRefreshJob, "\(stop)")
            XCTAssertNil(store.lastSessionLibraryIndexRefreshAt, "\(stop)")
            if keepPages { XCTAssertNotNil(store.sessionsByID[rows[0].id], "\(stop)") }
            XCTAssertEqual(store.sessionsByID[rows[1].id] != nil, keepPages, "\(stop)")
            await gate.release()
            await job.task.value
            await refresh.value
            XCTAssertEqual(store.sessionsByID[rows[1].id] != nil, keepPages, "\(stop)")
            XCTAssertNil(store.sessionsByID[rows[2].id], "\(stop)")
        }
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
        XCTAssertTrue(claudeBanner?.showsProgress == true)
        XCTAssertFalse(claudeBanner?.showsRetry == true)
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
        try await withPhoneLibraryPull(workspace: workspace, client: client, gate: gate) { store, view, control in
            let end = ContinuousClock.now.advanced(by: .seconds(4))
            while control.isRefreshing || store.sessionsByID[row.id] == nil {
                if ContinuousClock.now >= end { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertFalse(control.isRefreshing)
            XCTAssertEqual(store.sessionsByID[row.id]?.title, row.title)
            XCTAssertTrue(store.isRefreshingSessionLibraryIndex)
            try await Task.sleep(for: .milliseconds(500))
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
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

    func testPhoneLibraryRetryButtonRestartsStalledPullAndKeepsCachedRow() async throws {
        let workspace = AgentWorkspace(project: makeProject(id: "retry"))
        let preview = makeSession(
            id: "retry-row", projectID: workspace.id, title: "Cached", status: "history", source: "codex",
            updatedAt: Date().addingTimeInterval(-60)
        )
        let live = makeSession(
            id: preview.id, projectID: workspace.id, title: "Live", status: "history", source: "codex",
            updatedAt: Date()
        )
        let gate = InitialLibrarySleepGate()
        let retryGate = InitialLibrarySleepGate()
        defer { Task { await retryGate.release() } }
        let client = MockSessionStoreClient(projects: [workspace.project], sessions: [])
        client.workspacePageHandler = { _, _ in
            if await gate.delays.isEmpty {
                await gate.wait(0)
                return SessionsPage(sessions: [preview])
            }
            await retryGate.wait(0)
            return SessionsPage(sessions: [live])
        }
        try await withPhoneLibraryPull(
            workspace: workspace, client: client, gate: gate, preview: preview
        ) { store, view, control in
            @MainActor func retryButton() -> NSObject? {
                view.layoutIfNeeded()
                return self.findAccessibilityElement(identifier: "sessions.cacheStatusBanner.retry", in: view)
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while control.isRefreshing || retryButton() == nil {
                if ContinuousClock.now >= deadline { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertFalse(control.isRefreshing)
            let previous = try XCTUnwrap(store.sessionLibraryIndexRefreshJob)
            XCTAssertFalse(previous.firstPage.fired)
            XCTAssertFalse(store.isWaitingForLibraryPull)
            XCTAssertNotNil(store.currentLibraryPullTimeout, "首屏仍在等待时，SwiftUI 取消刷新回调不能漏记超时")
            XCTAssertTrue(store.isShowingCachedSessionIndex)
            XCTAssertNotNil(self.findAccessibilityElement(identifier: "sessions.row.\(preview.id)", in: view))
            XCTAssertNil(self.findAccessibilityElement(identifier: "sessions.banner.reconnect", in: view))
            let banner = try XCTUnwrap(SessionIndexCacheBannerModel.resolve(
                appStore: store.appStore, sessionStore: store, visiblePreviews: [preview]
            ))
            XCTAssertTrue(banner.showsRetry)
            let button = try XCTUnwrap(retryButton(), "超时后重试按钮应为可独立操作的无障碍元素")
            XCTAssertEqual(button.accessibilityLabel, L10n.text("ui.retry"))
            XCTAssertTrue(button.accessibilityTraits.contains(.button))
            store.libraryPullBudget = .seconds(5)
            XCTAssertTrue(button.accessibilityActivate())
            try await retryGate.requireLibraryRequest()
            let retry = try XCTUnwrap(store.sessionLibraryIndexRefreshJob)
            XCTAssertNotEqual(previous.id, retry.id)
            XCTAssertTrue(store.isWaitingForLibraryPull)
            XCTAssertNil(store.currentLibraryPullTimeout)
            XCTAssertEqual(store.sessionsByID[preview.id]?.title, preview.title)
            await retryGate.release()
            await retry.task.value
            await gate.release()
            await previous.task.value
            XCTAssertEqual(store.sessionsByID[preview.id]?.title, live.title)
            XCTAssertFalse(store.isCachedPreviewSession(preview.id))
            XCTAssertNil(store.currentLibraryPullTimeout)
            let hideDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while retryButton() != nil, ContinuousClock.now < hideDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertNil(retryButton())
        }
    }

    private func withPhoneLibraryPull(
        workspace: AgentWorkspace, client: MockSessionStoreClient, gate: InitialLibrarySleepGate,
        preview: AgentSession? = nil, check: @MainActor (SessionStore, UIView, UIRefreshControl) async throws -> Void
    ) async throws {
        let (app, _) = try await makeConfiguredAppStore(profileID: "pull")
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
            sessionIndexDiskCache: SessionIndexDiskCache(directoryURL: makeTempDirectory())
        )
        store.recentWorkspaces = [workspace]
        if let preview {
            store.sessions = [preview]
            store.cachedSessionIndexProfileID = app.activeHostScope.profileID
            store.setCachedPreviewSessionIDs([preview.id])
            store.setCachedSessionIndexCapturedAt(Date().addingTimeInterval(-60))
            store.libraryPullBudget = .milliseconds(200)
        }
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
        .environment(\.accessibilityEnabled, true)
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
        try await check(store, host.view, control)
    }
}
