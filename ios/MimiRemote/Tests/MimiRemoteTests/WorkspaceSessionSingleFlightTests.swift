import XCTest
@testable import MimiRemote

@MainActor
extension ConversationDataFlowTests {
    func testWorkspaceRuntimeCodexFirstPageWaitsForHostBootstrapFastRequest() async throws {
        let project = makeProject(id: "workspace_runtime_fast_then_foreground")
        let workspace = AgentWorkspace(
            project: project,
            lastOpenedAt: Date(timeIntervalSince1970: 100)
        )
        let sparseSession = makeSession(
            id: "thread_runtime_fast",
            projectID: project.id,
            title: "快速索引结果",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let authoritativeSession = makeSession(
            id: "thread_runtime_authoritative",
            projectID: project.id,
            title: "切换设备后首次可见",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let client = WorkspaceRuntimeFastThenAuthoritativeClient(
            projects: [project],
            fastPage: SessionsPage(sessions: [sparseSession]),
            authoritativePage: SessionsPage(sessions: [authoritativeSession])
        )
        let appStore = makeIsolatedAppStore()
        let suiteName = "WorkspaceRuntimeSingleFlight.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let recentWorkspaceStore = RecentWorkspaceStore(defaults: defaults)
        recentWorkspaceStore.save(
            [workspace],
            profileID: appStore.notificationRoutingProfileID
        )
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentWorkspaceStore,
            clientFactory: { client }
        )

        let connectionRefresh = Task { @MainActor in
            await store.refreshAll(autoAttach: true)
        }
        await client.waitForBlockedFastRequest()
        var workspaceForegroundStarted = false
        let workspaceForeground = Task { @MainActor in
            workspaceForegroundStarted = true
            return try await store.workspaceRuntimeSessionsPage(
                projectID: project.id,
                runtimeProvider: "codex",
                cursor: nil,
                limit: SessionStore.initialSessionPageLimit
            )
        }
        while !workspaceForegroundStarted {
            await Task.yield()
        }

        var snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.callCount, 1, "fastIndexed 未结束前不能并发启动前台 thread/list")
        XCTAssertEqual(snapshot.maximumConcurrentRequestCount, 1)

        await client.releaseFastRequest()
        let page = try await workspaceForeground.value
        await connectionRefresh.value

        snapshot = await client.snapshot()
        XCTAssertEqual(snapshot.callCount, 2)
        XCTAssertEqual(snapshot.consistencies, [.fastIndexed, .authoritative])
        XCTAssertEqual(snapshot.maximumConcurrentRequestCount, 1)
        XCTAssertEqual(page.sessions.map(\.id), [authoritativeSession.id])
        XCTAssertEqual(store.workspaceSessionFirstPageConsistency(projectID: project.id), .authoritative)
        XCTAssertTrue(store.sessionListFirstPageInFlightByKey.isEmpty)
    }

    func testWorkspaceRuntimeCodexFirstPageCommitsAuthoritativeContinuation() async throws {
        let project = makeProject(id: "workspace_runtime_continuation")
        let seed = makeSession(
            id: "thread_runtime_seed",
            projectID: project.id,
            title: "已扫描会话",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let continued = makeSession(
            id: "thread_runtime_continued",
            projectID: project.id,
            title: "续页会话",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let retainedClaude = makeSession(
            id: "thread_runtime_retained_claude",
            projectID: project.id,
            title: "已缓存 Claude 会话",
            status: "history",
            source: "claude",
            runtimeProvider: "claude"
        )
        let retainedOlderCodex = makeSession(
            id: "thread_runtime_retained_older_codex",
            projectID: project.id,
            title: "已加载旧分页",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let client = WorkspaceRuntimeContinuationClient(
            projects: [project],
            page: SessionsPage(sessions: [continued])
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.recentWorkspaces = [AgentWorkspace(project: project)]
        store.sessions = [seed, retainedClaude, retainedOlderCodex]
        let workspace = try XCTUnwrap(store.workspacesByID[project.id])
        let completionKey = store.workspaceSessionFirstPageKey(for: workspace)
        store.workspaceSessionFirstPageCompletionByKey[completionKey] = WorkspaceSessionFirstPageCompletion(
            consistency: .authoritative,
            isPresentationWindowComplete: false,
            continuationCursor: "runtime-continuation",
            scannedSessionIDs: [seed.id],
            completedAt: Date(timeIntervalSince1970: 10)
        )

        let page = try await store.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit
        )

        let requestedCursors = await client.requestedCursors()
        XCTAssertEqual(requestedCursors, ["runtime-continuation"])
        XCTAssertEqual(Set(page.sessions.map(\.id)), Set([seed.id, continued.id]))
        XCTAssertEqual(
            Set(store.sessions.map(\.id)),
            Set([seed.id, continued.id, retainedClaude.id, retainedOlderCodex.id]),
            "Runtime 首屏提交 cursor 时不能删除其他 Runtime 或旧分页的 canonical sessions"
        )
        let completion = try XCTUnwrap(store.workspaceSessionFirstPageCompletionByKey[completionKey])
        XCTAssertEqual(completion.consistency, .authoritative)
        XCTAssertTrue(completion.isPresentationWindowComplete)
        XCTAssertNil(completion.continuationCursor)
        XCTAssertEqual(Set(completion.scannedSessionIDs), Set([seed.id, continued.id]))
    }

    /// PR-6b：非手动下拉的 Codex 首屏在 2s TTL 内复用权威短缓存；手动下拉（restartFromFirst）始终绕过缓存；超 TTL 后重新请求。
    func testWorkspaceRuntimeCodexFirstPageReusesAuthoritativeCacheWithinTTLAndBypassesOnManualRefresh() async throws {
        let previousCounters = WorkspaceSwipeSignpost.isCountersEnabled
        WorkspaceSwipeSignpost.setCountersEnabled(true)
        WorkspaceSwipeSignpost.resetCounters()
        defer {
            WorkspaceSwipeSignpost.setCountersEnabled(previousCounters)
            WorkspaceSwipeSignpost.resetCounters()
        }

        let project = makeProject(id: "workspace_runtime_ttl_cache")
        let workspace = AgentWorkspace(project: project)
        let initialSession = makeSession(
            id: "codex-ttl-initial",
            projectID: project.id,
            title: "首次结果",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let manualRefreshedSession = makeSession(
            id: "codex-ttl-manual",
            projectID: project.id,
            title: "手动下拉新结果",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let expiredRefreshedSession = makeSession(
            id: "codex-ttl-expired",
            projectID: project.id,
            title: "TTL 过期后新结果",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let client = WorkspaceRuntimeSequencedClient(
            projects: [project],
            pages: [
                SessionsPage(sessions: [initialSession]),
                SessionsPage(sessions: [manualRefreshedSession]),
                SessionsPage(sessions: [expiredRefreshedSession]),
            ]
        )
        var now = Date(timeIntervalSince1970: 1_000)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            sessionListNow: { now }
        )
        store.projects = [project]
        store.recentWorkspaces = [workspace]

        // 1. 首次自动加载：发网络 RPC 并缓存 authoritative 首屏。
        let first = try await store.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit,
            restartFromFirst: false
        )
        XCTAssertEqual(first.sessions.map(\.id), [initialSession.id])
        let callsAfterFirst = await client.callCount()
        XCTAssertEqual(callsAfterFirst, 1)

        // 2. 1s 内再次非手动请求：直接命中 2s 短缓存，不重发 RPC。
        now = now.addingTimeInterval(1.0)
        let cached = try await store.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit,
            restartFromFirst: false
        )
        XCTAssertEqual(cached.sessions.map(\.id), [initialSession.id])
        let callsAfterCached = await client.callCount()
        XCTAssertEqual(callsAfterCached, 1, "2s TTL 内非手动 Codex 首屏必须复用权威缓存")
        XCTAssertGreaterThanOrEqual(WorkspaceSwipeSignpost.snapshot().reuseCacheCount, 1)

        // 3. 仍在 2s 内但手动下拉（restartFromFirst == true）：必须绕过短缓存发新请求。
        let manual = try await store.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit,
            restartFromFirst: true
        )
        XCTAssertEqual(manual.sessions.map(\.id), [manualRefreshedSession.id])
        let callsAfterManual = await client.callCount()
        XCTAssertEqual(callsAfterManual, 2, "手动下拉刷新必须绕过 2s 短缓存")

        // 4. 超过 2s TTL：重新走网络获取最新结果。
        now = now.addingTimeInterval(store.sessionListFirstPageCacheTTL + 0.1)
        let expired = try await store.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit,
            restartFromFirst: false
        )
        XCTAssertEqual(expired.sessions.map(\.id), [expiredRefreshedSession.id])
        let callsAfterExpired = await client.callCount()
        XCTAssertEqual(callsAfterExpired, 3, "TTL 过期后必须重新请求网络")
    }

    /// PR-6b：authoritative 首屏复用不得降级命中后台 fastIndexed 稀疏缓存。
    func testWorkspaceRuntimeCodexAuthoritativeDoesNotReuseFastIndexedCache() async throws {
        let project = makeProject(id: "workspace_runtime_no_fast_downgrade")
        let workspace = AgentWorkspace(project: project)
        let fastSession = makeSession(
            id: "codex-fast-only",
            projectID: project.id,
            title: "稀疏缓存",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let authoritativeSession = makeSession(
            id: "codex-authoritative-fresh",
            projectID: project.id,
            title: "权威首屏",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let client = WorkspaceRuntimeSequencedClient(
            projects: [project],
            pages: [
                SessionsPage(sessions: [fastSession]),
                SessionsPage(sessions: [authoritativeSession]),
            ]
        )
        var now = Date(timeIntervalSince1970: 2_000)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            sessionListNow: { now }
        )
        store.projects = [project]
        store.recentWorkspaces = [workspace]

        _ = await store.sessionLibraryPage(
            workspace: workspace,
            runtimeProvider: "codex",
            consistency: .fastIndexed,
            client: client,
            hostScope: store.appStore.activeHostScope
        )
        let callsAfterFast = await client.callCount()
        XCTAssertEqual(callsAfterFast, 1)

        now = now.addingTimeInterval(0.5)
        let page = try await store.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit,
            restartFromFirst: false
        )
        let callsAfterAuth = await client.callCount()
        XCTAssertEqual(callsAfterAuth, 2, "authoritative 首屏不得降级复用 fastIndexed 缓存")
        XCTAssertEqual(page.sessions.map(\.id), [authoritativeSession.id])
    }

    /// PR-6b：切换 Host 后不得复用旧 Host 的 Codex 首屏 2s 短缓存。
    func testWorkspaceRuntimeCodexCacheDoesNotLeakAcrossHostSwitch() async throws {
        let project = makeProject(id: "workspace_runtime_cross_host_cache")
        let workspace = AgentWorkspace(project: project)
        let hostASession = makeSession(
            id: "codex-host-a",
            projectID: project.id,
            title: "Host A",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let hostBSession = makeSession(
            id: "codex-host-b",
            projectID: project.id,
            title: "Host B",
            status: "history",
            source: "codex",
            runtimeProvider: "codex"
        )
        let client = WorkspaceRuntimeSequencedClient(
            projects: [project],
            pages: [
                SessionsPage(sessions: [hostASession]),
                SessionsPage(sessions: [hostBSession]),
            ]
        )
        var now = Date(timeIntervalSince1970: 3_000)
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client },
            sessionListNow: { now }
        )
        store.projects = [project]
        store.recentWorkspaces = [workspace]

        let pageA = try await store.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit,
            restartFromFirst: false
        )
        XCTAssertEqual(pageA.sessions.map(\.id), [hostASession.id])

        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://host-b.local:8787",
            token: "host-b-token"
        ))
        store.clearConnectionData()
        store.projects = [project]
        store.recentWorkspaces = [workspace]
        now = now.addingTimeInterval(0.5)

        let pageB = try await store.workspaceRuntimeSessionsPage(
            projectID: project.id,
            runtimeProvider: "codex",
            cursor: nil,
            limit: SessionStore.initialSessionPageLimit,
            restartFromFirst: false
        )
        let totalCalls = await client.callCount()
        XCTAssertEqual(totalCalls, 2, "切 Host 后 2s 短缓存不得跨 Host 命中")
        XCTAssertEqual(pageB.sessions.map(\.id), [hostBSession.id])
    }
}

@MainActor
extension ConversationDataFlowTests {
    func testCancelledSharedListWaitersCannotCommitOrClearFeedback() async throws {
        let wasEnabled = WorkspaceSwipeSignpost.isCountersEnabled
        WorkspaceSwipeSignpost.setCountersEnabled(true)
        defer { WorkspaceSwipeSignpost.setCountersEnabled(wasEnabled) }

        let limit = SessionStore.initialSessionPageLimit
        for ownerLimit in [limit, limit + 10] {
            let (_, store, workspace, client) = try await makeSharedListFixture()
            let release = SharedListTestGate()
            client.workspacePageHandler = { _, _ in
                await release.wait()
                return SessionsPage(sessions: [
                    makeSession(id: "shared", projectID: workspace.id, title: "共享", status: "completed", source: "codex")
                ])
            }
            // 首个调用只取结果，不执行页面提交。等待者仍有权共享它，但不能在取消后代它落库。
            let owner = Task {
                try await store.sessionListFirstPage(
                    workspace: workspace, limit: ownerLimit, reuseRecent: false,
                    consistency: .authoritative, source: .workspaceForeground, runtimeProvider: "codex"
                )
            }
            try await waitForListConsumer { client.requestedWorkspaceIDs.count == 1 }
            let before = WorkspaceSwipeSignpost.snapshot()
            let selected = Task {
                await store.refreshSessions(
                    forProjectID: workspace.id, showLoading: false, consistency: .authoritative
                )
            }
            let manual = Task {
                try await store.refreshWorkspaceSessions(projectID: workspace.id, runtimeProvider: "codex")
            }
            let runtime = Task {
                try await store.workspaceRuntimeSessionsPage(
                    projectID: workspace.id, runtimeProvider: "codex", cursor: nil, limit: limit
                )
            }
            try await waitForListConsumer {
                let after = WorkspaceSwipeSignpost.snapshot()
                return ownerLimit == limit
                    ? after.reuseSharedInFlightCount >= before.reuseSharedInFlightCount + 3
                    : after.reuseLargerInFlightCount >= before.reuseLargerInFlightCount + 3
            }
            selected.cancel()
            manual.cancel()
            runtime.cancel()
            store.setStatusMessage("new-status", presentation: .silent)
            store.setErrorMessage("new-error")
            await release.releaseAll()
            await selected.value
            do {
                try await manual.value
                XCTFail("取消的手动刷新不能提交结果")
            } catch is CancellationError {}
            do {
                _ = try await runtime.value
                XCTFail("取消的运行时页面不能提交结果")
            } catch is CancellationError {}
            let result = try await owner.value
            XCTAssertEqual(result.page.sessions.map(\.id), ["shared"])
            XCTAssertEqual(client.requestedWorkspaceIDs.count, 1)
            XCTAssertTrue(store.sessions.isEmpty)
            XCTAssertNil(store.workspaceSessionFirstPageConsistency(projectID: workspace.id))
            XCTAssertNil(store.carStatusLastSuccessfulHostObservationAt)
            XCTAssertNil(store.sessionPageLoadingTokenByProjectID[workspace.id])
            XCTAssertEqual(store.statusMessage, "new-status")
            XCTAssertEqual(store.errorMessage, "new-error")
        }
    }

    func testSharedListRejectionOnlyReachesCurrentConsumers() async throws {
        let wasEnabled = WorkspaceSwipeSignpost.isCountersEnabled
        WorkspaceSwipeSignpost.setCountersEnabled(true)
        defer { WorkspaceSwipeSignpost.setCountersEnabled(wasEnabled) }

        for keepSelected in [false, true] {
            let (app, store, workspace, client) = try await makeSharedListFixture()
            let fingerprint = try XCTUnwrap(app.authenticatedCredentialFingerprint)
            let release = SharedListTestGate()
            client.workspacePageHandler = { _, _ in
                await release.wait()
                throw AgentAPIError.credentialsInvalid(status: 401, credentialFingerprint: fingerprint)
            }
            let manual = Task {
                try await store.refreshWorkspaceSessions(projectID: workspace.id, runtimeProvider: "codex")
            }
            try await waitForListConsumer { client.requestedWorkspaceIDs.count == 1 }
            let before = WorkspaceSwipeSignpost.snapshot()
            let selected = Task {
                await store.refreshSessions(forProjectID: workspace.id, showLoading: false)
            }
            let runtime = Task {
                try await store.workspaceRuntimeSessionsPage(
                    projectID: workspace.id, runtimeProvider: "codex", cursor: nil,
                    limit: SessionStore.initialSessionPageLimit
                )
            }
            try await waitForListConsumer {
                let after = WorkspaceSwipeSignpost.snapshot()
                return after.reuseSharedInFlightCount > before.reuseSharedInFlightCount
                    && after.reuseLargerInFlightCount > before.reuseLargerInFlightCount
            }
            manual.cancel()
            runtime.cancel()
            if !keepSelected { selected.cancel() }
            await release.releaseAll()
            await selected.value
            do {
                try await manual.value
                XCTFail("已取消的发起者应退出")
            } catch is CancellationError {}
            do {
                _ = try await runtime.value
                XCTFail("已取消的运行时等待者应退出")
            } catch is CancellationError {}
            XCTAssertEqual(client.requestedWorkspaceIDs.count, 1)
            XCTAssertEqual(app.requiresRePairing, keepSelected)
            XCTAssertEqual(store.connectionTermination, keepSelected ? .credentialsInvalid : nil)
            if !keepSelected {
                XCTAssertNil(store.errorMessage)
                XCTAssertNil(store.carStatusLastSuccessfulHostObservationAt)
            }
        }
    }

    func testForegroundListDoesNotJoinOldRequestOrAcceptItsRejection() async throws {
        for rejectOld in [false, true] {
            let (app, store, workspace, client) = try await makeSharedListFixture()
            let fingerprint = try XCTUnwrap(app.authenticatedCredentialFingerprint)
            let generation = app.connectionGeneration
            let release = SharedListTestGate()
            client.workspacePageHandler = { _, _ in
                let first = await release.holdFirstCall()
                if first, rejectOld {
                    throw AgentAPIError.credentialsInvalid(status: 401, credentialFingerprint: fingerprint)
                }
                let id = first ? "old" : "fresh"
                return SessionsPage(sessions: [
                    makeSession(id: id, projectID: workspace.id, title: id, status: "completed", source: "codex")
                ])
            }
            let old = Task {
                try await store.refreshWorkspaceSessions(projectID: workspace.id, runtimeProvider: "codex")
            }
            try await waitForListConsumer { await release.hasStarted }
            store.suspendForBackground()
            app.suspendCredentialsForBackground()
            try await app.restoreCredentialsForForeground()
            await store.resumeFromForeground(resumesRemoteWork: false)
            XCTAssertEqual(app.connectionGeneration, generation)
            XCTAssertTrue(app.authenticatedCredentialFingerprint == fingerprint)
            let current = Task {
                try await store.refreshWorkspaceSessions(projectID: workspace.id, runtimeProvider: "codex")
            }
            try await waitForListConsumer { store.sessionsByID["fresh"] != nil }
            XCTAssertNil(store.sessionPageLoadingTokenByProjectID[workspace.id])
            await release.releaseAll()
            try await current.value
            do {
                try await old.value
                XCTFail("退后台前的结果不能再交付")
            } catch is CancellationError {}
            XCTAssertEqual(client.requestedWorkspaceIDs.count, 2)
            XCTAssertEqual(store.sessions(forProjectID: workspace.id).map(\.id), ["fresh"])
            XCTAssertFalse(app.requiresRePairing)
            XCTAssertNil(store.connectionTermination)
        }
    }

    private func makeSharedListFixture() async throws -> (AppStore, SessionStore, AgentWorkspace, MockSessionStoreClient) {
        let app = makeIsolatedAppStore()
        _ = try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://localhost:8787", token: UUID().uuidString
        ))
        let project = makeProject(id: "shared-list")
        let client = MockSessionStoreClient(projects: [project], sessions: [])
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, webSocketFactory: { MockWebSocketClient() },
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
            sessionListNow: { Date(timeIntervalSince1970: 100) }
        )
        return (app, store, store.ensureWorkspace(for: project), client)
    }

    private func waitForListConsumer(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("等待列表请求进入预期阶段超时", file: file, line: line)
    }
}

private actor SharedListTestGate {
    private(set) var hasStarted = false
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func holdFirstCall() async -> Bool {
        guard !hasStarted else { return false }
        hasStarted = true
        await wait()
        return true
    }

    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func releaseAll() {
        released = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor WorkspaceRuntimeSequencedState {
    let projects: [AgentProject]
    let pages: [SessionsPage]
    private(set) var index = 0

    init(projects: [AgentProject], pages: [SessionsPage]) {
        self.projects = projects
        self.pages = pages
    }

    func availableProjects() -> [AgentProject] { projects }

    func nextPage() -> SessionsPage {
        let page = pages[min(index, max(0, pages.count - 1))]
        index += 1
        return page
    }

    func callCount() -> Int { index }
}

private final class WorkspaceRuntimeSequencedClient: SessionStoreAPIClient {
    private let state: WorkspaceRuntimeSequencedState

    init(projects: [AgentProject], pages: [SessionsPage]) {
        state = WorkspaceRuntimeSequencedState(projects: projects, pages: pages)
    }

    func callCount() async -> Int { await state.callCount() }
    func projects() async throws -> [AgentProject] { await state.availableProjects() }
    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] { [] }

    func sessionsPage(
        workspace: AgentWorkspace,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        await state.nextPage()
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw MockError.unimplemented
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        throw MockError.unimplemented
    }

    func stopSession(id: String) async throws {
        throw MockError.unimplemented
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        []
    }
}

private struct WorkspaceRuntimeClientSnapshot: Sendable {
    let callCount: Int
    let consistencies: [SessionListConsistency]
    let maximumConcurrentRequestCount: Int
}

private actor WorkspaceRuntimeFastThenAuthoritativeState {
    let projects: [AgentProject]
    let fastPage: SessionsPage
    let authoritativePage: SessionsPage
    var callCount = 0
    var consistencies: [SessionListConsistency] = []
    var concurrentRequestCount = 0
    var maximumConcurrentRequestCount = 0
    var fastContinuation: CheckedContinuation<SessionsPage, Never>?
    var fastWaiters: [CheckedContinuation<Void, Never>] = []

    init(projects: [AgentProject], fastPage: SessionsPage, authoritativePage: SessionsPage) {
        self.projects = projects
        self.fastPage = fastPage
        self.authoritativePage = authoritativePage
    }

    func availableProjects() -> [AgentProject] { projects }
    func authoritativeSessions() -> [AgentSession] { authoritativePage.sessions }

    func sessionsPage(consistency: SessionListConsistency) async -> SessionsPage {
        callCount += 1
        consistencies.append(consistency)
        concurrentRequestCount += 1
        maximumConcurrentRequestCount = max(maximumConcurrentRequestCount, concurrentRequestCount)
        defer { concurrentRequestCount -= 1 }
        guard consistency == .fastIndexed else {
            return authoritativePage
        }
        return await withCheckedContinuation { continuation in
            fastContinuation = continuation
            let waiters = fastWaiters
            fastWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    func waitForBlockedFastRequest() async {
        guard fastContinuation == nil else { return }
        await withCheckedContinuation { continuation in
            guard fastContinuation == nil else {
                continuation.resume()
                return
            }
            fastWaiters.append(continuation)
        }
    }

    func releaseFastRequest() {
        fastContinuation?.resume(returning: fastPage)
        fastContinuation = nil
    }

    func snapshot() -> WorkspaceRuntimeClientSnapshot {
        WorkspaceRuntimeClientSnapshot(
            callCount: callCount,
            consistencies: consistencies,
            maximumConcurrentRequestCount: maximumConcurrentRequestCount
        )
    }
}

private final class WorkspaceRuntimeFastThenAuthoritativeClient: SessionStoreAPIClient {
    private let state: WorkspaceRuntimeFastThenAuthoritativeState

    init(projects: [AgentProject], fastPage: SessionsPage, authoritativePage: SessionsPage) {
        state = WorkspaceRuntimeFastThenAuthoritativeState(
            projects: projects,
            fastPage: fastPage,
            authoritativePage: authoritativePage
        )
    }

    func projects() async throws -> [AgentProject] { await state.availableProjects() }

    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        await state.authoritativeSessions()
    }

    func sessionsPage(
        workspace: AgentWorkspace,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        await state.sessionsPage(consistency: consistency)
    }

    func waitForBlockedFastRequest() async { await state.waitForBlockedFastRequest() }
    func releaseFastRequest() async { await state.releaseFastRequest() }
    func snapshot() async -> WorkspaceRuntimeClientSnapshot { await state.snapshot() }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw MockError.unimplemented
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        throw MockError.unimplemented
    }

    func stopSession(id: String) async throws {
        throw MockError.unimplemented
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        []
    }
}

private actor WorkspaceRuntimeContinuationState {
    let projects: [AgentProject]
    let page: SessionsPage
    var cursors: [String?] = []

    init(projects: [AgentProject], page: SessionsPage) {
        self.projects = projects
        self.page = page
    }

    func availableProjects() -> [AgentProject] { projects }
    func availableSessions() -> [AgentSession] { page.sessions }

    func sessionsPage(cursor: String?) -> SessionsPage {
        cursors.append(cursor)
        return page
    }
}

private final class WorkspaceRuntimeContinuationClient: SessionStoreAPIClient {
    private let state: WorkspaceRuntimeContinuationState

    init(projects: [AgentProject], page: SessionsPage) {
        state = WorkspaceRuntimeContinuationState(projects: projects, page: page)
    }

    func projects() async throws -> [AgentProject] { await state.availableProjects() }

    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        await state.availableSessions()
    }

    func sessionsPage(
        workspace: AgentWorkspace,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        await state.sessionsPage(cursor: cursor)
    }

    func requestedCursors() async -> [String?] { await state.cursors }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        throw MockError.unimplemented
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        throw MockError.unimplemented
    }

    func stopSession(id: String) async throws {
        throw MockError.unimplemented
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        []
    }
}
