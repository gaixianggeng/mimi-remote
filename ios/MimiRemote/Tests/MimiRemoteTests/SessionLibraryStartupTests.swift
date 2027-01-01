import XCTest
import Combine
@testable import MimiRemote

@MainActor
extension ConversationDataFlowTests {
    func testFailedLibraryRefreshDoesNotStartThrottleWindow() async {
        let workspace = AgentWorkspace(project: makeProject(id: "failed-library"))
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            workspaceSessionsError: [workspace.id: MockError.unimplemented],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in throw MockError.unimplemented }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]

        await store.refreshSessionLibraryIndex()

        XCTAssertNil(store.lastSessionLibraryIndexRefreshAt)
        let initialRequests = client.requestedControlledGlobalRuntimes.count
        await store.refreshSessionLibraryIndexIfStale()
        XCTAssertEqual(client.requestedControlledGlobalRuntimes.count, initialRequests * 2)
    }

    func testSuccessfulLibraryRefreshStartsThrottleWindow() async {
        let workspace = AgentWorkspace(project: makeProject(id: "successful-library"))
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in throw MockError.unimplemented }
        )
        var now = Date(timeIntervalSince1970: 100)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, sessionListNow: { now }
        )
        store.recentWorkspaces = [workspace]

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(store.lastSessionLibraryIndexRefreshAt, now)
        let requests = client.requestedWorkspaceIDs
        let globalRequests = client.requestedControlledGlobalRuntimes
        now = now.addingTimeInterval(29)
        await store.refreshSessionLibraryIndexIfStale()
        XCTAssertEqual(client.requestedWorkspaceIDs, requests)
        XCTAssertEqual(client.requestedControlledGlobalRuntimes, globalRequests)
    }

    func testRefreshAllKicksSessionLibraryIndexAfterHostResponds() async {
        let workspace = AgentWorkspace(project: makeProject(id: "host-responded"))
        let client = MockSessionStoreClient(projects: [workspace.project], sessions: [])
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: makeRecentWorkspaceStore(workspaces: [workspace], endpoint: appStore.endpoint),
            clientFactory: { client }
        )

        // 没有选中工作区的提前返回也必须触发补查。
        await store.refreshAll()
        for _ in 0..<100 where client.requestedWorkspaceIDs.isEmpty { await Task.yield() }
        if let job = store.sessionLibraryIndexRefreshJob { await job.task.value }

        XCTAssertEqual(client.requestedWorkspaceIDs, [workspace.id])
    }

    func testEveryWorkspaceDirectoryLoadsBeforeGlobalDiscovery() async {
        let workspaces = ["one", "two", "three"].map { AgentWorkspace(project: makeProject(id: $0)) }
        let expectedIDs = [workspaces[1], workspaces[0], workspaces[2]].flatMap { [$0.id, $0.id] }
        var client: MockSessionStoreClient!
        client = MockSessionStoreClient(
            projects: workspaces.map(\.project), sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in
                XCTAssertEqual(client.requestedWorkspaceIDs, expectedIDs,
                               "全部目录首屏必须早于任一全局发现请求")
                XCTAssertEqual(client.requestedWorkspaceRuntimes, ["claude", "codex", "codex", "claude", "codex", "claude"])
                return SessionsPage(sessions: [])
            }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = workspaces
        store.sessionLibraryPriorityScope = store.workspaceDirectoryScopeKey(for: workspaces[1], runtimeProvider: "claude")

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(client.requestedWorkspaceIDs, expectedIDs, "顺序前移不能增加目录请求")
        XCTAssertEqual(client.requestedControlledGlobalRuntimes, RuntimeFeatureSupport.runtimeProviders)
    }

    func testDirectoryResultFromNonPriorityWorkspaceSurvivesGlobalPruning() async {
        let priority = AgentWorkspace(project: makeProject(id: "pruning-priority"))
        let other = AgentWorkspace(project: makeProject(id: "pruning-other"))
        let fresh = makeSession(id: "other-fresh", projectID: other.id, title: "仍存在", status: "history", source: "claude")
        let deleted = makeSession(id: "other-deleted", projectID: other.id, title: "已删除", status: "history", source: "claude")
        let client = MockSessionStoreClient(
            projects: [priority.project, other.project], sessions: [],
            workspacePages: [other.id: SessionsPage(sessions: [fresh])],
            runtimeChannelAvailability: ["codex": true, "claude": true],
            controlledGlobalSessionsHandler: { _, _ in SessionsPage(sessions: []) }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [priority, other]
        store.sessions = [fresh, deleted]
        store.controlledGlobalSessionIDs = [fresh.id, deleted.id]
        store.sessionLibraryPriorityScope = store.workspaceDirectoryScopeKey(for: priority, runtimeProvider: "codex")

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(store.openedWorkspaceSessionLibrarySessions.map(\.id), [fresh.id])
        XCTAssertFalse(store.sessions.contains { $0.id == deleted.id })
        XCTAssertTrue(store.controlledGlobalSessionIDs.isEmpty)
        XCTAssertEqual(client.requestedWorkspaceIDs, [priority.id, priority.id, other.id, other.id])
    }

    func testReusedSelectedDirectorySurvivesGlobalPruningWithoutExtraRequests() async {
        let priority = AgentWorkspace(project: makeProject(id: "cached-priority"))
        let selected = AgentWorkspace(project: makeProject(id: "cached-selected"))
        let cached = makeSession(id: "cached-valid", projectID: selected.id, title: "目录中仍存在", status: "history", source: "codex")
        let deleted = makeSession(id: "cached-deleted", projectID: selected.id, title: "目录中已删除", status: "history", source: "codex")
        let client = MockSessionStoreClient(
            projects: [priority.project, selected.project], sessions: [],
            controlledGlobalSessionsHandler: { _, _ in SessionsPage(sessions: []) }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [priority, selected]
        store.selectedProjectID = selected.id
        store.sessions = [cached, deleted]
        store.controlledGlobalSessionIDs = [cached.id, deleted.id]
        store.recordWorkspaceDirectorySessionPage([cached], in: selected, runtimeProvider: "codex", replacing: true)
        store.sessionLibraryPriorityScope = store.workspaceDirectoryScopeKey(for: priority, runtimeProvider: "codex")

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(store.openedWorkspaceSessionLibrarySessions.map(\.id), [cached.id])
        XCTAssertEqual(store.directoryScopedSessions(workspaceID: selected.id, runtimeProvider: "codex").map(\.id), [cached.id])
        XCTAssertFalse(store.sessions.contains { $0.id == deleted.id }, "未被目录确认的旧行仍须删除")
        XCTAssertTrue(store.controlledGlobalSessionIDs.isEmpty, "目录复用不能保留已撤销的全局资格")
        XCTAssertEqual(client.requestedWorkspaceIDs, [priority.id], "保护复用行不能补发目录请求")
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["codex"])
    }

    func testSelectedWorkspaceNonPrimaryRuntimeRefreshesEveryFastRound() async {
        let workspace = AgentWorkspace(project: makeProject(id: "selected-mixed"))
        let codex = makeSession(id: "selected-codex", projectID: workspace.id, title: "Codex", status: "history", source: "codex")
        let claude = makeSession(id: "selected-claude", projectID: workspace.id, title: "Claude", status: "history", source: "claude")
        let newClaude = makeSession(id: "new-claude", projectID: workspace.id, title: "新会话", status: "history", source: "claude")
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            workspacePages: [workspace.id: SessionsPage(sessions: [claude, newClaude])],
            runtimeChannelAvailability: ["codex": true, "claude": true],
            controlledGlobalSessionsHandler: { _, _ in SessionsPage(sessions: []) }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        store.selectedProjectID = workspace.id
        store.sessions = [codex, claude]
        store.recordWorkspaceDirectorySessionPage([codex], in: workspace, runtimeProvider: "codex", replacing: true)
        store.recordWorkspaceDirectorySessionPage([claude], in: workspace, runtimeProvider: "claude", replacing: true)

        await store.refreshSessionLibraryIndex()
        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(client.requestedWorkspaceIDs, [workspace.id, workspace.id])
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["claude", "claude"])
        XCTAssertTrue(store.openedWorkspaceSessionLibrarySessions.contains { $0.id == newClaude.id })
    }

    func testUnknownPrimaryRuntimeDoesNotSkipCachedSelectedDirectory() async {
        let workspace = AgentWorkspace(project: makeProject(id: "unknown-primary"))
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [], runtimeChannelAvailability: [:]
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        store.selectedProjectID = workspace.id
        store.sessions = [makeSession(id: "cached", projectID: workspace.id, title: "已有会话", status: "history", source: "codex")]

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(client.requestedWorkspaceIDs, [workspace.id])
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["codex"])
    }

    func testBootstrapShowsLiveSessionsWhileAnotherWorkspaceIsStillLoading() async {
        let first = AgentWorkspace(project: makeProject(id: "bootstrap-first"))
        let other = AgentWorkspace(project: makeProject(id: "bootstrap-other"))
        let live = makeSession(id: "fast", projectID: first.id, title: "首行", status: "history", source: "codex")
        let later = makeSession(id: "slow", projectID: other.id, title: "补齐", status: "history", source: "codex")
        let timer = InitialLibrarySleepGate()
        let delayed = InitialLibrarySleepGate()
        let requested = expectation(description: "继续补查其余工作区")
        let client = MockSessionStoreClient(projects: [first.project, other.project], sessions: [])
        client.workspacePageHandler = { workspace, _ in
            if workspace.id == other.id {
                requested.fulfill()
                await delayed.wait(0)
                return SessionsPage(sessions: [later])
            }
            return SessionsPage(sessions: [live])
        }
        let app = makeIsolatedAppStore()
        app.endpoint = "http://localhost:8000"
        app.token = UUID().uuidString
        app.markLiveConnectionEstablished()
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: makeRecentWorkspaceStore(workspaces: [first, other], endpoint: app.endpoint),
            clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
            sessionListSleep: { await timer.wait($0) }
        )
        store.selectedProjectID = first.id

        await store.refreshAll(autoAttach: true)
        await fulfillment(of: [requested], timeout: 5)
        XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.contains(app.activeHostScope.profileID))
        XCTAssertEqual(store.sessionLibrarySessions.map(\.id), [live.id])
        XCTAssertNil(store.lastSessionLibraryIndexRefreshAt)
        XCTAssertNil(store.selectedSessionID)
#if !targetEnvironment(macCatalyst)
        let start = ContinuousClock.now
        let launch = ColdLaunch(start: start)
        XCTAssertNil(launch.stage(
            app: app, sessions: store, route: .sessions, bootstrapped: false,
            hasExternalDestination: false, now: start
        ))
        XCTAssertEqual(launch.stage(
            app: app, sessions: store, route: .session(id: "target", source: .sessions),
            bootstrapped: false, hasExternalDestination: false, now: start
        ), .restoring)
#endif
        await delayed.release()
        if let job = store.sessionLibraryIndexRefreshJob { await job.task.value }
        XCTAssertEqual(client.requestedWorkspaceIDs, [first.id, other.id])
        XCTAssertEqual(Set(store.sessionLibrarySessions.map(\.id)), [live.id, later.id])
        await timer.release()
    }

    func testBootstrapRequiresCurrentVisiblePageBeforeReleasingInitialLibrary() async {
        enum Scenario: CaseIterable { case empty, child, search, superseded, staleRequest, revoked }
        for scenario in Scenario.allCases {
            let workspace = AgentWorkspace(project: makeProject(id: "bootstrap-gate"))
            var row = makeSession(id: "row", projectID: workspace.id, title: "首行", status: "history", source: "codex")
            if scenario == .child { row.parentThreadID = "parent" }
            let page = SessionsPage(sessions: scenario == .empty ? [] : [row])
            let timer = InitialLibrarySleepGate()
            let client = MockSessionStoreClient(projects: [workspace.project], sessions: [])
            let app = makeIsolatedAppStore()
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                recentWorkspaceStore: makeRecentWorkspaceStore(workspaces: [workspace], endpoint: app.endpoint),
                clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
                sessionListSleep: { await timer.wait($0) }
            )
            // 隔离目录阶段成功放行和超时放行，单独检查 bootstrap 的提交。
            store.lastSessionLibraryIndexRefreshAt = store.sessionListNow()
            if scenario == .empty {
                store.setCachedPreviewSessionIDs([row.id])
                store.sessions = [row]
            }
            client.workspacePageHandler = { _, _ in
                await MainActor.run {
                    switch scenario {
                    case .empty, .child: break
                    case .search: store.sessionSearchQuery = "unmatched"
                    case .superseded: _ = store.reserveSelectionIntent()
                    case .staleRequest: _ = store.beginSessionPageRequest(projectID: workspace.id)
                    case .revoked: app.markCredentialsInvalid()
                    }
                }
                return page
            }
            await store.refreshAll(autoAttach: true)
            client.workspacePageHandler = nil
            XCTAssertEqual(client.requestedWorkspaceIDs, [workspace.id], "\(scenario)")
            XCTAssertFalse(store.settledInitialSessionLibraryProfileIDs.contains(app.activeHostScope.profileID), "\(scenario)")
            store.sessionSearchQuery = ""
            await timer.release()
        }
    }

    func testInitialLibraryGateWaitsForAllDirectoryRuntimesBeforeGlobalDiscovery() async {
        let workspace = AgentWorkspace(project: makeProject(id: "gate-success"))
        let sleep = InitialLibrarySleepGate()
        var store: SessionStore!
        let appStore = makeIsolatedAppStore()
        let profileID = appStore.activeHostScope.profileID
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in
                XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.contains(profileID),
                              "目录阶段结束即放行，不等全局扫描")
                return SessionsPage(sessions: [])
            }
        )
        store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, sessionListSleep: { await sleep.wait($0) }
        )
        store.recentWorkspaces = [workspace]

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["codex", "claude"])
        XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.contains(profileID))
        store.clearConnectionData()
        XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.contains(profileID), "暖切回不能重新等待")
        await sleep.release()
    }

    func testFailedInitialDirectoriesWaitUntilThreeSecondTimeoutAndScheduleOnlyOnce() async {
        let workspace = AgentWorkspace(project: makeProject(id: "gate-failure"))
        let sleep = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            workspaceSessionsError: [workspace.id: MockError.unimplemented],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in throw MockError.unimplemented }
        )
        let appStore = makeIsolatedAppStore()
        let profileID = appStore.activeHostScope.profileID
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, sessionListSleep: { await sleep.wait($0) }
        )
        store.recentWorkspaces = [workspace]

        await store.refreshSessionLibraryIndex()
        await sleep.waitUntilStarted()
        store.scheduleInitialSessionLibraryGateTimeout(profileID: profileID)
        XCTAssertFalse(store.settledInitialSessionLibraryProfileIDs.contains(profileID))
        let delays = await sleep.delays
        XCTAssertEqual(delays, [3_000_000_000])
        await sleep.release()
        for _ in 0..<100 where !store.settledInitialSessionLibraryProfileIDs.contains(profileID) {
            await Task.yield()
        }
        XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.contains(profileID))
        XCTAssertNil(store.lastSessionLibraryIndexRefreshAt, "超时放行不是请求成功")
    }

    func testInitialLibraryPresentationGateDoesNotHideSearchErrorsOrOfflineState() {
        func resolve(
            awaits: Bool,
            visible: Bool = true,
            filtering: Bool = false,
            offline: Bool = false,
            error: String? = nil,
            status: ConnectionStatus = .connected("test")
        ) -> SessionListPresentationState {
            SessionListPresentationState.resolve(
                hasVisibleSessions: visible, hasOpenedWorkspace: true, isLoading: false,
                isSearching: false, isFiltering: filtering, isNetworkUnavailable: offline,
                errorMessage: error, connectionStatus: status, awaitsInitialSessionLibrary: awaits
            )
        }
        XCTAssertEqual(resolve(awaits: true), .loading)
        XCTAssertEqual(resolve(awaits: true, filtering: true), .content)
        XCTAssertEqual(resolve(awaits: true, error: "  \n"), .loading)
        for visible in [false, true] {
            XCTAssertEqual(resolve(awaits: true, visible: visible, status: .testing),
                           resolve(awaits: false, visible: visible, status: .testing))
            XCTAssertEqual(resolve(awaits: true, visible: visible, error: "出错"),
                           resolve(awaits: false, visible: visible, error: "出错"))
            XCTAssertEqual(resolve(awaits: true, visible: visible, offline: true),
                           resolve(awaits: false, visible: visible, offline: true))
        }
        // 一台电脑放行后永不再等待；正常首次连接保持单向呈现。
        XCTAssertEqual(resolve(awaits: true, visible: false), .loading)
        XCTAssertEqual(resolve(awaits: false), .content)
    }

    func testDeletingProfilesClearsInitialGateAndIgnoresLateTimeout() async throws {
        let appStore = makeIsolatedAppStore()
        for profileID in ["library-profile-a", "library-profile-b"] {
            _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
                endpoint: "http://127.0.0.1:8787", token: "test-token",
                profileTarget: .newProfile(id: profileID, displayName: profileID)
            ))
        }
        let sleep = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(projects: [], sessions: [])
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, sessionListSleep: { await sleep.wait($0) }
        )
        for profileID in ["library-profile-a", "library-profile-b"] {
            store.scheduleInitialSessionLibraryGateTimeout(profileID: profileID)
            store.settleInitialSessionLibrary(profileID: profileID)
        }
        await sleep.waitUntilStarted()

        try await store.deleteConnectionProfile(id: "library-profile-a")
        XCTAssertFalse(store.settledInitialSessionLibraryProfileIDs.contains("library-profile-a"))
        XCTAssertFalse(store.initialSessionLibraryGateTimeoutScheduledProfileIDs.contains("library-profile-a"))
        XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.contains("library-profile-b"))
        try await store.clearCurrentConnectionProfile()
        XCTAssertFalse(store.settledInitialSessionLibraryProfileIDs.contains("library-profile-b"))
        XCTAssertFalse(store.initialSessionLibraryGateTimeoutScheduledProfileIDs.contains("library-profile-b"))

        await sleep.release()
        for _ in 0..<100 { await Task.yield() }
        XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.isEmpty, "已删除电脑的迟到计时不能恢复状态")
    }

    func testBrowsedWorkspaceAndRuntimeLoadBeforeGlobalDiscoveryWithoutExtraRequests() async {
        let first = AgentWorkspace(project: makeProject(id: "priority-first"))
        let browsed = AgentWorkspace(project: makeProject(id: "priority-browsed"))
        var client: MockSessionStoreClient!
        client = MockSessionStoreClient(
            projects: [first.project, browsed.project], sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in
                XCTAssertEqual(client.requestedWorkspaceIDs, [browsed.id, browsed.id, first.id, first.id],
                               "先确认当前浏览工作区的归属，不能等全局扫描结束")
                XCTAssertEqual(client.requestedWorkspaceRuntimes.first, "claude",
                               "当前渠道不能排在其他渠道之后")
                return SessionsPage(sessions: [])
            }
        )
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: makeRecentWorkspaceStore(workspaces: [first, browsed], endpoint: appStore.endpoint),
            clientFactory: { client }
        )
        store.reloadRecentWorkspaces()
        store.recentWorkspaces = [first, browsed]
        store.selectedProjectID = first.id
        store.sessionLibraryPriorityScope = store.workspaceDirectoryScopeKey(for: browsed, runtimeProvider: "claude")

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(client.requestedWorkspaceIDs, [browsed.id, browsed.id, first.id, first.id])
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["claude", "codex", "codex", "claude"])
        XCTAssertEqual(client.requestedControlledGlobalRuntimes.count, RuntimeFeatureSupport.runtimeProviders.count)
    }

    func testPrioritizedDirectoryResultSurvivesGlobalPruningButDeletedRowsDoNot() async {
        let project = makeProject(id: "priority-retained")
        let workspace = AgentWorkspace(project: project)
        let fresh = makeSession(id: "priority-fresh", projectID: project.id, title: "仍在目录中的会话", status: "history", source: "codex")
        let deleted = makeSession(id: "priority-deleted", projectID: project.id, title: "已删除会话", status: "history", source: "codex")
        let client = MockSessionStoreClient(
            projects: [project], sessions: [], workspacePages: [workspace.id: SessionsPage(sessions: [fresh])],
            controlledGlobalSessionsHandler: { _, _ in SessionsPage(sessions: []) }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        store.sessions = [fresh, deleted]
        store.controlledGlobalSessionIDs = [fresh.id, deleted.id]
        store.sessionLibraryPriorityScope = store.workspaceDirectoryScopeKey(for: workspace, runtimeProvider: "codex")

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(store.directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: "codex").map(\.id), [fresh.id],
                       "提前查询的精确目录仍应可见；全局撤权仍应清理已删除行")
        XCTAssertTrue(store.controlledGlobalSessionIDs.isEmpty, "精确目录不能伪装成全局发现证据")
        XCTAssertEqual(client.requestedWorkspaceIDs, [workspace.id], "不能靠重复查询恢复刚拿到的目录内容")
    }

    func testSelectedWorkspaceCachedCodexDoesNotSuppressBrowsedClaude() async {
        let project = makeProject(id: "priority-missing-runtime")
        let workspace = AgentWorkspace(project: project)
        var client: MockSessionStoreClient!
        client = MockSessionStoreClient(
            projects: [project], sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in
                XCTAssertEqual(client.requestedWorkspaceRuntimes, ["claude"], "已有 Codex 不能挡住缺失的 Claude")
                return SessionsPage(sessions: [])
            }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        store.selectedProjectID = workspace.id
        store.sessions = [makeSession(id: "cached-codex", projectID: project.id, title: "已有会话", status: "history", source: "codex")]
        store.sessionLibraryPriorityScope = store.workspaceDirectoryScopeKey(for: workspace, runtimeProvider: "claude")

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["claude"], "只补缺失渠道，不重复请求已有 Codex")
    }

    func testGlobalLibraryPublishesAllRuntimeFirstPagesBeforeBackfill() async {
        let project = makeProject(id: "startup")
        let runtimes = RuntimeFeatureSupport.runtimeProviders
        let firstPageIDs = Set(runtimes.map { "\($0)-0" })
        var calls: [String] = []
        var store: SessionStore!
        let client = MockSessionStoreClient(
            projects: [project], sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { runtime, cursor, _ in
                let pageIndex = Int(cursor ?? "0")!
                calls.append("\(runtime)-\(pageIndex)")
                if pageIndex > 0 {
                    XCTAssertTrue(firstPageIDs.isSubset(of: Set(store.sessions.map(\.id))),
                                  "后续页开始前，所有渠道的首屏都必须已经可见")
                    XCTAssertTrue(firstPageIDs.isSubset(of: store.controlledGlobalSessionIDs))
                }
                // 固定每页延迟供本机重复度量；验收依赖请求/发布边界，不依赖机器快慢。
                try await Task.sleep(nanoseconds: 20_000_000)
                let session = makeSession(
                    id: "\(runtime)-\(pageIndex)", projectID: project.id,
                    title: runtime, status: "history", source: runtime
                )
                return SessionsPage(sessions: [session], nextCursor: "\(pageIndex + 1)", hasMore: true)
            }
        )
        store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
            logStore: LogStore(), clientFactory: { client }
        )
        var snapshots: [Set<SessionID>] = []
        var requestsAtFirstPublish: Int?
        let start = ProcessInfo.processInfo.systemUptime
        var firstVisibleAt: TimeInterval?
        let observation = store.$sessions.dropFirst().sink { sessions in
            guard !sessions.isEmpty else { return }
            snapshots.append(Set(sessions.map(\.id)))
            if firstVisibleAt == nil {
                firstVisibleAt = ProcessInfo.processInfo.systemUptime - start
                requestsAtFirstPublish = calls.count
            }
        }

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(Array(calls.prefix(runtimes.count)), runtimes.map { "\($0)-0" })
        XCTAssertEqual(requestsAtFirstPublish, runtimes.count)
        XCTAssertEqual(calls.count, runtimes.count * 4, "每个渠道仍最多四页")
        XCTAssertEqual(snapshots.first, firstPageIDs)
        XCTAssertEqual(snapshots.count, 2, "首屏与补全各发布一次，不能每页都重算列表")
        XCTAssertEqual(store.sessions.count, runtimes.count * 4)
        print("Session library fixture: first visible=\(firstVisibleAt ?? -1)s, total=\(ProcessInfo.processInfo.systemUptime - start)s, requests before first visible=\(requestsAtFirstPublish ?? -1)")
        withExtendedLifetime(observation) {}
    }

    func testGlobalLibraryFirstPageFailureDoesNotBlockOtherRuntimeFirstPages() async {
        let project = makeProject(id: "startup_partial")
        let expectedSources: Set<String> = ["claude", "agy", "pi", "deepseek"]
        var store: SessionStore!
        var requests: [String] = []
        let client = MockSessionStoreClient(
            projects: [project], sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { runtime, cursor, _ in
                requests.append(runtime)
                if runtime == "codex" { throw MockError.unimplemented }
                if cursor != nil {
                    XCTAssertEqual(Set(store.sessions.map(\.source)), expectedSources)
                    return SessionsPage(sessions: [])
                }
                return SessionsPage(sessions: [makeSession(
                    id: "\(runtime)-first", projectID: project.id,
                    title: runtime, status: "history", source: runtime
                )], nextCursor: "more", hasMore: true)
            }
        )
        store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
            logStore: LogStore(), clientFactory: { client }
        )

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(requests, ["codex", "claude", "agy", "pi", "deepseek", "claude", "agy", "pi", "deepseek"])
        XCTAssertEqual(Set(store.sessions.map(\.source)), expectedSources)
    }

    func testGlobalLibrarySkipKeepsNativeRowsAndHealthyHostObservation() async {
        let project = makeProject(id: "disabled-native-global")
        let native = makeSession(id: "cached-native", projectID: project.id, title: "Native", status: "history",
                                 source: "deepseek", runtimeProvider: "deepseek")
        let codex = makeSession(id: "removed-codex", projectID: project.id, title: "Codex", status: "history", source: "codex")
        let client = MockSessionStoreClient(
            projects: [project], sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { runtime, _, _ in
                if runtime == "deepseek" { throw HarnessNativeUnavailableError.directoryNotConfigured }
                return SessionsPage(sessions: [])
            }
        )
        let now = Date(timeIntervalSince1970: 100)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, sessionListNow: { now }
        )
        store.sessions = [native, codex]
        store.controlledGlobalSessionIDs = [native.id, codex.id]

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(store.controlledGlobalSessionIDs, [native.id])
        XCTAssertEqual(store.sessions.map(\.id), [native.id])
        XCTAssertEqual(store.carStatusLastSuccessfulHostObservationAt, now)
    }
}

actor InitialLibrarySleepGate {
    private(set) var delays: [UInt64] = []
    private var released = false
    private var sleepers: [CheckedContinuation<Void, Never>] = []
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func wait(_ delay: UInt64) async {
        delays.append(delay)
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        guard !released else { return }
        await withCheckedContinuation { sleepers.append($0) }
    }

    func waitUntilStarted() async {
        guard delays.isEmpty else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        sleepers.forEach { $0.resume() }
        sleepers.removeAll()
    }
}


@MainActor
extension ConversationDataFlowTests {
    private func makeAutomaticListApp() -> AppStore {
        let app = makeIsolatedAppStore()
        app.token = UUID().uuidString
        app.setTailcatExperimentModeEnabled(true)
        app.setTailcatExperimentEndpoint("http://127.0.0.1:49255")
        app.rememberVerifiedTailcatRoute()
        app.connectionStatus = .connected("test")
        return app
    }

    func testAutomaticPollingWaitsForTailcatIdentityAndStillCalibratesTimeout() async throws {
        enum Situation: CaseIterable { case rebuilt, rejected, rejectedDuringList, timeout, ready }
        for situation in Situation.allCases {
            let app = makeAutomaticListApp()
            let project = makeProject(id: "poll")
            let client = MockSessionStoreClient(projects: [project], sessions: [])
            let rejection = AgentAPIError.server(status: 426, message: "upgrade")
            switch situation {
            case .rebuilt:
                let endpoint = app.tailcatExperimentEndpoint
                app.setTailcatExperimentEndpoint(nil)
                app.setTailcatExperimentEndpoint(endpoint)
            case .rejected:
                _ = app.finishConnectionPreflight(with: rejection, usesTailcatExperiment: true)
            case .rejectedDuringList:
                client.workspacePageHandler = { _, _ in
                    await MainActor.run {
                        _ = app.finishConnectionPreflight(with: rejection, usesTailcatExperiment: true)
                    }
                    return SessionsPage(sessions: [])
                }
            case .timeout:
                app.connectionStatus = .failed("timeout")
                app.lastError = "timeout"
            case .ready:
                break
            }

            var ticks = 0
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
                sessionListSleep: { _ in
                    ticks += 1
                    if ticks > 1 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            )
            _ = store.ensureWorkspace(for: project)
            store.selectedProjectID = project.id
            let poll = Task { await store.pollSelectedProjectSessionsWhileVisible() }
            await poll.value
            let allowsGlobal = situation == .ready || situation == .timeout
            XCTAssertEqual(!client.requestedWorkspaceIDs.isEmpty, allowsGlobal || situation == .rejectedDuringList)
            XCTAssertEqual(!client.requestedControlledGlobalRuntimes.isEmpty, allowsGlobal)
            if allowsGlobal {
                XCTAssertTrue(app.connectionStatus.isConnected)
                XCTAssertNil(app.lastError)
            } else if situation == .rebuilt {
                // 自动轮询不能抢在验明之前读业务。显式下拉刷新仍使用自己的请求策略。
                try await store.refreshWorkspaceSessions(projectID: project.id, runtimeProvider: "codex")
                XCTAssertEqual(client.requestedWorkspaceIDs, [project.id])
            } else {
                guard case .failed = app.connectionStatus else { return XCTFail("拒绝不能被列表校正") }
            }
        }
    }

    func testListRetryCannotCrossTunnelOrRejectionAndDoesNotResetBudget() async throws {
        enum Situation: CaseIterable { case rebuilt, rejected, newRefresh }
        for situation in Situation.allCases {
            let app = makeAutomaticListApp()
            let project = makeProject(id: "retry")
            let client = MockSessionStoreClient(projects: [project], sessions: [])
            client.workspacePageHandler = { _, _ in
                if client.requestedWorkspaceIDs.count == 1 { throw sessionListPolicyError(retryAfterMs: 15_000) }
                return SessionsPage(sessions: [])
            }
            defer { client.workspacePageHandler = nil }
            let gate = PreparedConnectionGate()
            var sleeps: [UInt64] = []
            var now = Date(timeIntervalSince1970: 100)
            let store = SessionStore(
                appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }, networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied),
                sessionListNow: { now }, sessionListSleep: { delay in
                    sleeps.append(delay)
                    if sleeps.count == 1 { await gate.wait() }
                    else { now = now.addingTimeInterval(Double(delay) / 1_000_000_000) }
                }
            )
            let workspace = store.ensureWorkspace(for: project)
            store.selectedProjectID = workspace.id
            await store.refreshSelectedProjectSessions(showLoading: true)
            let old = try XCTUnwrap(store.sessionListRecovery)
            await gate.waitUntilStarted()
            if situation == .rejected {
                _ = app.finishConnectionPreflight(
                    with: ConnectionProfileError.installationIdentityMismatch(profileName: "test"),
                    usesTailcatExperiment: true
                )
            } else {
                let endpoint = app.tailcatExperimentEndpoint
                app.setTailcatExperimentEndpoint(nil)
                app.setTailcatExperimentEndpoint(endpoint)
                app.rememberVerifiedTailcatRoute()
            }
            now = now.addingTimeInterval(5)
            XCTAssertEqual(store.sessionListCooldownDelayNanoseconds(for: workspace), 10_000_000_000)
            if situation == .newRefresh {
                await store.refreshSelectedProjectSessions(showLoading: false)
                XCTAssertTrue(old.task.isCancelled)
                XCTAssertEqual(sleeps, [15_000_000_000, 10_000_000_000])
            } else {
                now = now.addingTimeInterval(10)
            }
            await gate.release()
            await old.task.value
            XCTAssertEqual(client.requestedWorkspaceIDs.count, situation == .newRefresh ? 2 : 1)
            XCTAssertNil(store.sessionListRecovery)
        }
    }

    func testFirstLoadRetriesTheDiscoveredRuntimeWithoutForegroundPreparation() async throws {
        let project = makeProject(id: "discovered-runtime")
        let client = MockSessionStoreClient(
            projects: [project], sessions: [],
            workspaceSessionsError: [project.id: sessionListPolicyError(retryAfterMs: 14_000)],
            runtimeChannelAvailability: ["claude": true]
        )
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: makeRecentWorkspaceStore(
                workspaces: [AgentWorkspace(project: project)], endpoint: appStore.endpoint
            ),
            clientFactory: { client }
        )
        store.selectedProjectID = project.id
        store.lastSessionLibraryIndexRefreshAt = Date()
        defer { store.sessionListRecovery?.task.cancel() }

        await store.refreshAll(autoAttach: true)

        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["claude"])
        let retry = try XCTUnwrap(store.sessionListRecovery)
        XCTAssertEqual(retry.projectID, project.id)
        XCTAssertEqual(retry.runtime, "claude")
    }

    func testSelectedListRecoversAfterFourteenSecondsWithoutManualRefresh() async throws {
        for startsEmpty in [true, false] {
            let project = makeProject(id: "cooldown")
            let existing = makeSession(id: "old", projectID: project.id, title: "old", status: "history", source: "codex")
            let fresh = makeSession(id: "new", projectID: project.id, title: "new", status: "history", source: "codex")
            let failure = sessionListPolicyError(retryAfterMs: 13_800)
            let client = SequencedSessionListClient(
                projects: [project],
                results: [.failure(failure), .success(SessionsPage(sessions: [fresh]))]
            )
            let gate = PreparedConnectionGate()
            var now = Date(timeIntervalSince1970: 1_780_000_000)
            let store = SessionStore(
                appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                clientFactory: { client }, sessionListNow: { now },
                sessionListSleep: { delay in
                    XCTAssertEqual(delay, 13_800_000_000)
                    await gate.wait()
                }
            )
            store.projects = [project]
            store.selectedProjectID = project.id
            if !startsEmpty { store.sessions = [existing] }
            XCTAssertFalse(store.isControlledGlobalDiscoveryUnavailable(failure))
            await store.refreshSelectedProjectSessions(showLoading: true)
            let recovery = try XCTUnwrap(store.sessionListRecovery)
            await gate.waitUntilStarted()
            store.finishSessionListRecovery(projectID: project.id, runtime: "claude")
            XCTAssertEqual(store.sessionListRecovery?.id, recovery.id)
            await store.refreshSelectedProjectSessions(showLoading: false)
            XCTAssertEqual(store.statusMessage, L10n.plural("ui.session_list_retry_seconds_count", count: 14))
            XCTAssertEqual(client.sessionsPageCallCount, 1)
            XCTAssertEqual(store.filteredSessions.map(\.id), startsEmpty ? [] : [existing.id])
            now = now.addingTimeInterval(14)
            await gate.release()
            await recovery.task.value
            XCTAssertEqual(client.sessionsPageCallCount, 2)
            XCTAssertEqual(store.filteredSessions.map(\.id), [fresh.id])
            XCTAssertNil(store.sessionListRecovery)
            XCTAssertNil(store.statusMessage)
            XCTAssertNil(store.errorMessage)
            XCTAssertNil(store.operationFeedback)
        }
    }

    func testSelectedListRecoveryWithRealFourteenSecondDelay() async throws {
        // 使用生产计时器，两个隔离存储同时等候。只替换传输，不快进时间或触碰共享网关。
        let runs = [true, false].map { startsEmpty in
            Task { @MainActor in
                let project = makeProject(id: startsEmpty ? "empty" : "cached")
                let old = makeSession(id: "old", projectID: project.id, title: "old", status: "history", source: "codex")
                let new = makeSession(id: "new", projectID: project.id, title: "new", status: "history", source: "codex")
                let client = SequencedSessionListClient(projects: [project], results: [
                    .failure(sessionListPolicyError(retryAfterMs: 14_000)),
                    .success(SessionsPage(sessions: [new]))
                ])
                let store = SessionStore(
                    appStore: self.makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
                    clientFactory: { client }, webSocketFactory: { MockWebSocketClient() }
                )
                store.projects = [project]
                store.selectedProjectID = project.id
                if !startsEmpty { store.sessions = [old] }
                await store.refreshSelectedProjectSessions(showLoading: startsEmpty)
                let recovery = try XCTUnwrap(store.sessionListRecovery)
                defer { recovery.task.cancel() }
                let message = L10n.plural("ui.session_list_retry_seconds_count", count: 14)
                XCTAssertEqual(store.statusMessage, message)
                XCTAssertEqual(store.errorMessage, startsEmpty ? message : nil)
                let start = try XCTUnwrap(client.pageCallTimes.first)
                try await Task.sleep(for: .seconds(7))
                await store.refreshSelectedProjectSessions(showLoading: false)
                XCTAssertEqual(client.sessionsPageCallCount, 1)
                XCTAssertEqual(store.filteredSessions.map(\.id), startsEmpty ? [] : [old.id])
                XCTAssertEqual(store.sessionListRecovery?.id, recovery.id)
                while store.sessionListRecovery != nil && ContinuousClock.now < start + .seconds(22) {
                    try await Task.sleep(for: .milliseconds(100))
                }
                XCTAssertNil(store.sessionListRecovery)
                let end = try XCTUnwrap(client.pageCallTimes.dropFirst().first)
                XCTAssertEqual(client.sessionsPageCallCount, 2)
                XCTAssertGreaterThanOrEqual(start.duration(to: end), .seconds(14))
                XCTAssertLessThan(start.duration(to: end), .seconds(22))
                XCTAssertTrue(store.filteredSessions.contains { $0.id == new.id })
                XCTAssertNil(store.errorMessage)
                XCTAssertNil(store.statusMessage)
                XCTAssertNil(store.operationFeedback)
            }
        }
        for run in runs { try await run.value }
    }

    func testCooldownWaiterRejoinsRequestStartedDuringSleep() async throws {
        let project = makeProject(id: "rejoin")
        let client = BlockingSessionListRefreshClient(projects: [project], page: SessionsPage(sessions: []), blockOnCall: 1)
        let gate = PreparedConnectionGate()
        var now = Date(timeIntervalSince1970: 1_780_000_000)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, sessionListNow: { now }, sessionListSleep: { _ in await gate.wait() }
        )
        store.projects = [project]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))
        store.sessionListCooldownUntilByBudgetKey[store.sessionListBudgetKey(for: workspace)] = now.addingTimeInterval(14)
        func page() async throws -> SessionsPage {
            try await store.sessionListFirstPage(
                workspace: workspace, limit: 20, reuseRecent: false,
                consistency: .authoritative, source: .workspaceForeground, runtimeProvider: "codex"
            ).page
        }
        let first = Task { try await page() }
        await gate.waitUntilStarted()
        now = now.addingTimeInterval(14)
        let second = Task { try await page() }
        await client.waitForBlockedSessionListRefresh()
        await gate.release()
        for _ in 0..<10 { await Task.yield() }
        client.releaseBlockedSessionListRefresh()
        _ = try await first.value
        _ = try await second.value
        XCTAssertEqual(client.sessionsPageCallCount, 1)
    }

    func testOnlyGlobalHistoryLimitBlocksOtherDirectoriesAndGatewayRuntimes() async throws {
        let project = makeProject(id: "budget")
        let workspace = AgentWorkspace(project: project)
        var now = Date(timeIntervalSince1970: 1_780_000_000)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
            logStore: LogStore(), sessionListNow: { now }
        )
        XCTAssertFalse(store.recordGlobalHistoryCooldown(sessionListPolicyError(retryAfterMs: 1_000), delay: 1_000_000_000))
        let error = CodexAppServerConnectionError.appServer(CodexAppServerError(
            code: -32080, message: "global", data: .object([
                "method": .string("thread/items/list"), "reason": .string("history_budget_limited"), "scope": .string("global")
            ])
        ))
        XCTAssertTrue(store.recordGlobalHistoryCooldown(error, delay: 14_000_000_000))
        XCTAssertEqual(store.sessionListCooldownDelayNanoseconds(for: nil), 14_000_000_000)
        XCTAssertEqual(store.sessionListCooldownDelayNanoseconds(for: workspace, runtime: "claude"), 14_000_000_000)
        XCTAssertEqual(store.sessionListCooldownDelayNanoseconds(for: workspace, runtime: "agy"), 14_000_000_000)
        XCTAssertNil(store.sessionListCooldownDelayNanoseconds(for: workspace, runtime: "deepseek"))
        now = now.addingTimeInterval(14)
        XCTAssertNil(store.sessionListCooldownDelayNanoseconds(for: workspace))
    }
}
