import SwiftUI
import XCTest
import Combine
@testable import MimiRemote

/// gh-410：底部 Tab 切换卡顿的一部分来自对 SessionStore 的多余发布。每次发布都会让
/// 所有观察它的界面（包括没显示的 Tab）整体重算，所以这里约束发布次数，而不只是最终数据。
@MainActor
final class SessionStorePublishBudgetTests: XCTestCase {
    func testCoveredWorkspaceReusesRowsOnlyUntilReturnOrStoreChange() {
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
        let scope = store.appStore.activeHostScope
        func rows(_ covered: Bool, _ text: String) -> SessionListRenderBoundary<Text> {
            SessionListRenderBoundary(store: store, scope: scope, covered: covered) { Text(text) }
        }
        XCTAssertFalse(EnvironmentValues().workspaceSessionRowsCovered)
        XCTAssertEqual(rows(true, "old"), rows(true, "new"))
        XCTAssertNotEqual(rows(true, "old"), rows(false, "new"))
        XCTAssertNotEqual(rows(false, "old"), rows(false, "new"))
        let switched = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
        XCTAssertNotEqual(rows(true, "old"), SessionListRenderBoundary(store: switched, scope: scope, covered: true) {
            Text("new")
        })
    }

    func testConversationScrollingDefersDiscoveryUntilLastOwnerAndNeverDelaysRevocation() {
        let app = makeIsolatedAppStore()
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore())
        let first = UUID()
        let second = UUID()
        let row = makeBudgetSession("found", projectID: "project", source: "codex")
        func deliver(_ rows: [AgentSession], revoked: Set<SessionID> = []) {
            let ids = Set(rows.map(\.id))
            store.commitOrDeferControlledGlobalSessions(
                [SessionsPage(sessions: rows)], ids: ids, revokedSessionIDs: revoked, settledControlledGlobalIDs: ids,
                hostScope: app.activeHostScope, generation: app.connectionGeneration
            )
        }
        store.setConversationScrollActive(true, owner: first)
        store.setConversationScrollActive(true, owner: second)
        deliver([row])
        store.setConversationScrollActive(false, owner: first)
        store.setConversationScrollActive(false, owner: first)
        XCTAssertTrue(store.sessions.isEmpty, "另一个可见页面仍在惯性滚动")
        store.setConversationScrollActive(false, owner: second)
        XCTAssertEqual(store.sessions.map(\.id), [row.id])
        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty)

        store.setConversationScrollActive(true, owner: first)
        deliver([row])
        deliver([], revoked: [row.id])
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty)
        store.setConversationScrollActive(false, owner: first)
        XCTAssertFalse(store.controlledGlobalSessionIDs.contains(row.id))
        XCTAssertTrue(store.sessions.isEmpty)

        store.setConversationScrollActive(true, owner: first)
        deliver([row])
        store.settlePreviousDiscoveryBeforeRefresh()
        XCTAssertTrue(store.controlledGlobalSessionIDs.contains(row.id))
        deliver([])
        XCTAssertFalse(store.controlledGlobalSessionIDs.contains(row.id), "保留目录行时也应同步撤销全局资格")
        XCTAssertNotNil(store.sessionsByID[row.id])
        store.setConversationScrollActive(false, owner: first)
    }

    func testVerticalSessionListsHoldBackgroundBatchesUntilLastScrollEnds() {
        let app = makeIsolatedAppStore()
        let store = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore())
        let workspace = AgentWorkspace(project: makeProject(id: "list"))
        store.recentWorkspaces = [workspace]
        let first = UUID()
        let second = UUID()
        func directory(_ id: String, _ settlement: SessionLibraryDirectorySettlement, manual: Bool = false) {
            let row = makeBudgetSession(id, projectID: workspace.id, source: "codex")
            let entry = SessionLibraryDirectoryBatchEntry(
                workspace: workspace, runtimeProvider: "codex",
                page: SessionsPage(sessions: [row]), requestedCursor: nil, requestLineage: nil
            )
            store.commitOrDeferSessionLibraryDirectoryBatch(
                [entry], hostScope: app.activeHostScope, generation: app.connectionGeneration,
                consistency: manual ? .authoritative : .fastIndexed,
                restartsFromFirst: manual, settlement: settlement
            )
        }
        store.setSessionListScrollActive(true, owner: first)
        directory("visible", .firstUsablePage)
        XCTAssertNotNil(store.sessionsByID["visible"])
        store.setSessionListScrollActive(true, owner: second)
        directory("background", .completedDirectoryPhase)
        let found = makeBudgetSession("found", projectID: workspace.id, source: "codex")
        store.commitOrDeferControlledGlobalSessions(
            [SessionsPage(sessions: [found])], ids: [found.id], revokedSessionIDs: [],
            settledControlledGlobalIDs: [found.id], hostScope: app.activeHostScope, generation: app.connectionGeneration
        )
        store.setSessionListScrollActive(false, owner: first)
        store.setSessionListScrollActive(false, owner: first)
        XCTAssertEqual(store.sessions.map(\.id), ["visible"])
        XCTAssertEqual(store.deferredSessionLibraryCommits.count, 2)
        store.setSessionListScrollActive(false, owner: second)
        XCTAssertEqual(Set(store.sessions.map(\.id)), ["visible", "background", "found"])
        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty)

        store.setSessionListScrollActive(true, owner: first)
        directory("manual", .completedDirectoryPhase, manual: true)
        XCTAssertNotNil(store.sessionsByID["manual"])
        directory("pending", .completedDirectoryPhase)
        store.commitOrDeferControlledGlobalSessions(
            [], ids: [], revokedSessionIDs: [found.id], settledControlledGlobalIDs: [],
            hostScope: app.activeHostScope, generation: app.connectionGeneration
        )
        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty)
        XCTAssertNil(store.sessionsByID[found.id])
        store.setSessionListScrollActive(false, owner: first)
        XCTAssertNil(store.sessionsByID[found.id])
    }

    func testVerticalScrollDefersOnlyPollAndRejectsItsResultAfterNewPageRequest() async {
        let workspace = AgentWorkspace(project: makeProject(id: "poll"))
        let existing = makeBudgetSession("existing", projectID: workspace.id, source: "codex")
        let newRow = makeBudgetSession("new", projectID: workspace.id, source: "codex")
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            workspacePages: [workspace.id: SessionsPage(sessions: [newRow])]
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
            logStore: LogStore(), clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        store.setSelectedProjectID(workspace.id)
        store.sessions = [existing]
        let owner = UUID()
        store.setSessionListScrollActive(true, owner: owner)
        await store.refreshSessions(forProjectID: workspace.id, showLoading: false, isBackgroundPoll: true)
        XCTAssertEqual(store.deferredSessionLibraryCommits.count, 1)
        XCTAssertNil(store.sessionPageLoadingTokenByProjectID[workspace.id])
        XCTAssertNil(store.sessionsByID[newRow.id])
        let next = store.beginSessionPageRequest(projectID: workspace.id)
        store.finishSessionPageRequest(projectID: workspace.id, token: next)
        store.setSessionListScrollActive(false, owner: owner)
        XCTAssertNil(store.sessionsByID[newRow.id], "停稳不能让旧轮询覆盖新请求")

        store.setSessionListScrollActive(true, owner: owner)
        await store.refreshSessions(forProjectID: workspace.id, showLoading: false, isBackgroundPoll: true)
        XCTAssertNil(store.sessionsByID[newRow.id])
        store.setSessionListScrollActive(false, owner: owner)
        XCTAssertNotNil(store.sessionsByID[newRow.id])
        store.sessions = [existing]
        store.setSessionListScrollActive(true, owner: owner)
        await store.refreshSelectedProjectSessions(showLoading: false)
        XCTAssertNotNil(store.sessionsByID[newRow.id], "下拉刷新的项目阶段不受后台轮询策略影响")

        store.setErrorMessage("暂时离线", origin: .connectionProbe)
        await store.refreshSessions(forProjectID: workspace.id, showLoading: false, isBackgroundPoll: true)
        XCTAssertNil(store.errorMessage, "连接恢复的成功结果需要立即清除旧错误")
        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty)
        store.setSessionListScrollActive(false, owner: owner)
    }

    func testRepeatedSingleSessionMutationsOnlyCommitRealChanges() {
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
        let rows = (0..<100).map {
            makeSession(id: "row-\($0)", projectID: "test", title: "old", status: "history", source: "codex")
        }
        store.sessions = rows
        var publications = 0
        let token = store.$sessions.dropFirst().sink { _ in publications += 1 }
        defer { token.cancel() }
        let id = rows[50].id
        for _ in 0..<20 {
            store.updateSession(id) { $0.title = "old" }
        }
        XCTAssertEqual(publications, 0)
        store.updateSession(id) { $0.title = "new" }
        store.updateSession(id) { $0.title = "new" }
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(store.sessionsByID[id]?.title, "new")
        var expected = rows
        expected[50].title = "new"
        XCTAssertEqual(store.sessions, expected)
    }

    func testReindexOnlyPublishesHistoryStateWhenSessionDisappears() {
        let store = SessionStore(appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore())
        let session = makeSession(id: "kept", projectID: "test", title: "test", status: "history", source: "codex")
        store.sessions = [session]
        store.visibleHistoryLoadingSessionIDs = [session.id]
        store.historySavingsNoticesBySessionID = [
            session.id: HistorySavingsNotice(sessionID: session.id, kind: .loadingFull, message: "loading")
        ]
        var loading = 0
        var notices = 0
        let first = store.$visibleHistoryLoadingSessionIDs.dropFirst().sink { _ in loading += 1 }
        let second = store.$historySavingsNoticesBySessionID.dropFirst().sink { _ in notices += 1 }
        defer {
            first.cancel()
            second.cancel()
        }
        store.rebuildSessionIndexes()
        XCTAssertEqual(loading, 0)
        XCTAssertEqual(notices, 0)
        store.sessions = []
        XCTAssertEqual(loading, 1)
        XCTAssertEqual(notices, 1)
        XCTAssertTrue(store.visibleHistoryLoadingSessionIDs.isEmpty)
        XCTAssertTrue(store.historySavingsNoticesBySessionID.isEmpty)
    }

    func testControlledGlobalDiscoveryPublishesFirstPagesAndBackfillInTwoBatches() async {
        let project = makeProject(id: "proj_publish_budget")
        let codexPages: [String: SessionsPage] = [
            "": SessionsPage(
                sessions: [makeBudgetSession("codex-a", projectID: project.id, source: "codex")],
                nextCursor: "codex-page-2",
                hasMore: true
            ),
            "codex-page-2": SessionsPage(
                sessions: [makeBudgetSession("codex-b", projectID: project.id, source: "codex")],
                nextCursor: "codex-page-3",
                hasMore: true
            ),
            "codex-page-3": SessionsPage(
                sessions: [makeBudgetSession("codex-c", projectID: project.id, source: "codex")]
            ),
        ]
        let claudePage = SessionsPage(
            sessions: [makeBudgetSession("claude-a", projectID: project.id, source: "claude")]
        )
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true],
            controlledGlobalSessionsByRuntimeHandler: { runtimeProvider, cursor, _ in
                if runtimeProvider == "claude" {
                    return claudePage
                }
                if runtimeProvider == "deepseek" {
                    return SessionsPage(sessions: [
                        self.makeBudgetSession("deepseek-a", projectID: project.id, source: "deepseek"),
                    ])
                }
                return codexPages[cursor ?? ""] ?? SessionsPage(sessions: [])
            }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        var sessionsPublishCount = 0
        var cancellables: Set<AnyCancellable> = []
        store.$sessions
            .dropFirst()
            .sink { _ in sessionsPublishCount += 1 }
            .store(in: &cancellables)

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(client.requestedControlledGlobalCursors, [nil, "codex-page-2", "codex-page-3"])
        XCTAssertEqual(
            Set(store.sessions.map(\.id)),
            ["codex-a", "codex-b", "codex-c", "claude-a", "deepseek-a"],
            "三条 runtime 的所有分页都要并入 canonical sessions"
        )
        XCTAssertEqual(
            sessionsPublishCount,
            2,
            "跨渠道首屏与补全各发布一次，不能让每个分页都触发整个工作台重算"
        )
    }

    /// PR-6b：多工作区 × 多运行时目录轮询必须批量收集后一次落库，仅触发单次索引重建；
    /// 数据未变化时后续轮询零发布、零重建。
    func testDirectoryLibraryRefreshBatchesMultipleWorkspacesAndRuntimesIntoSingleIndexRebuild() async {
        let previousCounters = WorkspaceSwipeSignpost.isCountersEnabled
        WorkspaceSwipeSignpost.setCountersEnabled(true)
        WorkspaceSwipeSignpost.resetCounters()
        defer {
            WorkspaceSwipeSignpost.setCountersEnabled(previousCounters)
            WorkspaceSwipeSignpost.resetCounters()
        }

        let workspaces = ["batch-ws-1", "batch-ws-2", "batch-ws-3", "batch-ws-4"].map {
            AgentWorkspace(project: makeProject(id: $0))
        }
        var pagesByWorkspaceID: [String: SessionsPage] = [:]
        let existing = makeBudgetSession("existing", projectID: workspaces[0].id, source: "codex")
        var expectedIDs: Set<SessionID> = [existing.id]
        for workspace in workspaces {
            let codex = makeBudgetSession("codex-\(workspace.id)", projectID: workspace.id, source: "codex")
            let claude = makeBudgetSession("claude-\(workspace.id)", projectID: workspace.id, source: "claude")
            pagesByWorkspaceID[workspace.id] = SessionsPage(sessions: [codex, claude])
            expectedIDs.insert(codex.id)
            expectedIDs.insert(claude.id)
        }
        let client = MockSessionStoreClient(
            projects: workspaces.map(\.project),
            sessions: [],
            workspacePages: pagesByWorkspaceID,
            runtimeChannelAvailability: ["codex": true, "claude": true],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = workspaces
        store.sessions = [existing]
        WorkspaceSwipeSignpost.resetCounters()

        var sessionsPublishCount = 0
        var cancellables: Set<AnyCancellable> = []
        store.$sessions
            .dropFirst()
            .sink { _ in sessionsPublishCount += 1 }
            .store(in: &cancellables)

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(Set(store.sessions.map(\.id)), expectedIDs)
        XCTAssertEqual(
            sessionsPublishCount,
            1,
            "4 个工作区 × 2 个运行时共 8 张目录页应合并为单次 sessions 发布"
        )
        XCTAssertEqual(
            WorkspaceSwipeSignpost.snapshot().indexRebuildCount,
            1,
            "整批目录落库应仅触发 1 次 session_store_index_rebuild"
        )

        // 数据未变化时再次刷新：应零新增发布、零新增索引重建。
        await store.refreshSessionLibraryIndex()
        XCTAssertEqual(sessionsPublishCount, 1, "无变化轮询不应重复发布 sessions")
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().indexRebuildCount, 1, "无变化轮询不应重复重建索引")
    }

    /// PR-6b：工作区横向拖动期必须延后 30s 目录与全局发现/撤权落库，停稳后一次性提交。
    func testDirectoryLibraryRefreshDefersCommitWhileWorkspaceDraggingAndCommitsOnIdle() async {
        let previousCounters = WorkspaceSwipeSignpost.isCountersEnabled
        WorkspaceSwipeSignpost.setCountersEnabled(true)
        WorkspaceSwipeSignpost.resetCounters()
        defer {
            WorkspaceSwipeSignpost.setCountersEnabled(previousCounters)
            WorkspaceSwipeSignpost.resetCounters()
        }

        let workspace = AgentWorkspace(project: makeProject(id: "drag-defer-ws"))
        let keptDir = makeBudgetSession("drag-dir-kept", projectID: workspace.id, source: "codex")
        let revokedGlobal = makeBudgetSession("drag-global-revoked", projectID: workspace.id, source: "codex")
        let discoveredGlobal = makeBudgetSession("drag-global-new", projectID: workspace.id, source: "codex")
        let client = MockSessionStoreClient(
            projects: [workspace.project],
            sessions: [],
            workspacePages: [workspace.id: SessionsPage(sessions: [keptDir])],
            controlledGlobalSessionsByRuntimeHandler: { runtime, _, _ in
                runtime == "codex"
                    ? SessionsPage(sessions: [discoveredGlobal])
                    : SessionsPage(sessions: [])
            }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]
        store.sessions = [revokedGlobal]
        store.controlledGlobalSessionIDs = [revokedGlobal.id]

        var sessionsPublishCount = 0
        var cancellables: Set<AnyCancellable> = []
        store.$sessions
            .dropFirst()
            .sink { _ in sessionsPublishCount += 1 }
            .store(in: &cancellables)
        WorkspaceSwipeSignpost.resetCounters()

        let owner = UUID()
        store.setConversationScrollActive(true, owner: owner)
        store.setWorkspaceHorizontalScrollActive(true)
        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(sessionsPublishCount, 0, "活跃横向拖动期间不得写 sessions 触发主线程抖动")
        XCTAssertEqual(WorkspaceSwipeSignpost.snapshot().indexRebuildCount, 0, "拖动期间不得触发索引重建")
        XCTAssertFalse(store.deferredSessionLibraryCommits.isEmpty, "待落库批次应暂存于延迟队列")
        XCTAssertEqual(store.sessions.map(\.id), [revokedGlobal.id], "拖动期间不改写现有列表")

        store.setWorkspaceHorizontalScrollActive(false)
        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty, "工作区停稳后不能因会话仍在滚动而延后撤权")
        XCTAssertFalse(store.controlledGlobalSessionIDs.contains(revokedGlobal.id))
        store.setConversationScrollActive(false, owner: owner)
        XCTAssertEqual(
            Set(store.sessions.map(\.id)),
            [keptDir.id, discoveredGlobal.id],
            "停稳后必须完整落库目录会话、新全局会话并同步清理已撤权会话"
        )
        XCTAssertFalse(store.controlledGlobalSessionIDs.contains(revokedGlobal.id))
        XCTAssertEqual(
            store.directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: "codex").map(\.id),
            [keptDir.id]
        )
    }

    /// PR-6b：拖动期暂缓的旧 Host 批次在切换 Host 后必须彻底丢弃，绝不污染新 Host。
    func testDeferredLibraryCommitIsDiscardedAcrossHostSwitch() async throws {
        let workspace = AgentWorkspace(project: makeProject(id: "cross-host-ws"))
        let hostASession = makeBudgetSession("host-a-only", projectID: workspace.id, source: "codex")
        let client = MockSessionStoreClient(
            projects: [workspace.project],
            sessions: [],
            workspacePages: [workspace.id: SessionsPage(sessions: [hostASession])],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [workspace]

        store.setConversationScrollActive(true, owner: UUID())
        store.setSessionListScrollActive(true, owner: UUID())
        store.setWorkspaceHorizontalScrollActive(true)
        await store.refreshSessionLibraryIndex()
        XCTAssertFalse(store.deferredSessionLibraryCommits.isEmpty)

        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://other-host.local:8787",
            token: "other-host-token"
        ))
        store.clearConnectionData()
        store.setWorkspaceHorizontalScrollActive(false)

        XCTAssertTrue(store.deferredSessionLibraryCommits.isEmpty)
        XCTAssertTrue(store.scrollingConversationOwners.isEmpty)
        XCTAssertTrue(store.scrollingSessionListOwners.isEmpty)
        XCTAssertTrue(store.sessions.isEmpty, "切 Host 后旧延迟批次不得落地污染新 Host")
    }

    /// PR-6b：批量收集期间单个工作区失败不得阻塞其余健康工作区的一次性落库。
    func testDirectoryLibraryBatchHandlesPartialWorkspaceFailureWithoutBlockingHealthyWorkspaces() async {
        let ws1 = AgentWorkspace(project: makeProject(id: "partial-ok-1"))
        let wsFailed = AgentWorkspace(project: makeProject(id: "partial-fail"))
        let ws3 = AgentWorkspace(project: makeProject(id: "partial-ok-3"))
        let s1 = makeBudgetSession("s1", projectID: ws1.id, source: "codex")
        let s3 = makeBudgetSession("s3", projectID: ws3.id, source: "codex")
        let client = MockSessionStoreClient(
            projects: [ws1.project, wsFailed.project, ws3.project],
            sessions: [],
            workspacePages: [
                ws1.id: SessionsPage(sessions: [s1]),
                ws3.id: SessionsPage(sessions: [s3]),
            ],
            workspaceSessionsError: [wsFailed.id: MockError.unimplemented],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.recentWorkspaces = [ws1, wsFailed, ws3]
        store.sessions = [makeBudgetSession("existing", projectID: ws1.id, source: "codex")]

        var sessionsPublishCount = 0
        var cancellables: Set<AnyCancellable> = []
        store.$sessions
            .dropFirst()
            .sink { _ in sessionsPublishCount += 1 }
            .store(in: &cancellables)

        await store.refreshSessionLibraryIndex()

        XCTAssertEqual(Set(store.sessions.map(\.id)), ["existing", s1.id, s3.id])
        XCTAssertEqual(sessionsPublishCount, 1, "部分失败后健康工作区仍应合并为单次发布")
    }

    func testColdLibraryPublishesFirstNonemptyDirectoryBeforeSlowDirectoryReturns() async {
        await verifyEarlyDirectoryPublication(hasExistingHistory: false, pausesPublication: false)
    }

    func testNewPriorityDirectoryPublishesOnIdleBeforeSlowDirectoryReturns() async {
        await verifyEarlyDirectoryPublication(hasExistingHistory: true, pausesPublication: true)
    }

    func testColdLibrarySettlesWhenCurrentDeferredDirectoryPublishes() async {
        await verifyDeferredDirectoryPublication(sequence: .idleAfterNextArrives, invalidate: nil)
    }

    func testColdLibraryWaitsForCurrentDirectoryAfterDeferredWorkspaceRemap() async {
        await verifyDeferredDirectoryPublication(invalidate: remapDeferredWorkspace)
    }

    func testColdLibraryQueuesReplacementWhenDeferredWorkspaceRemapsDuringDrag() async {
        await verifyDeferredDirectoryPublication(sequence: .idleAfterNextArrives, invalidate: remapDeferredWorkspace)
    }

    func testColdLibraryWaitsForCurrentDirectoryAfterDeferredLineageChanges() async {
        await verifyDeferredDirectoryPublication(invalidate: replaceDeferredLineage)
    }

    func testColdLibraryPublishesAlreadyReturnedNextPageWhenFirstLineageExpiresAtIdle() async {
        await verifyDeferredDirectoryPublication(
            sequence: .invalidateAfterNextArrives,
            invalidate: replaceDeferredLineage
        )
    }

    func testColdLibraryPublishesAlreadyReturnedNextPageWhenFirstBecomesSubagent() async {
        await verifyDeferredDirectoryPublication(sequence: .invalidateAfterNextArrives) { store, workspace in
            var child = self.makeBudgetSession(workspace.id, projectID: workspace.id, source: "codex")
            child.parentThreadID = "parent-session"
            store.upsert(child)
            XCTAssertEqual(store.sessionsByID[child.id]?.parentThreadID, "parent-session")
            XCTAssertTrue(store.sessionLibrarySessions.isEmpty)
        }
    }

    private func replaceDeferredLineage(_ store: SessionStore, _ workspace: AgentWorkspace) {
        let key = store.workspaceSessionFirstPageKey(for: workspace)
        let previousLineage = store.sessionListRequestLineageByWorkspaceKey[key]
        XCTAssertNotNil(previousLineage)
        store.sessionListRequestLineageByWorkspaceKey[key] = UUID()
        XCTAssertNotEqual(store.sessionListRequestLineageByWorkspaceKey[key], previousLineage)
        XCTAssertTrue(store.isCurrentWorkspaceIdentity(workspace))
    }

    private func remapDeferredWorkspace(_ store: SessionStore, _ workspace: AgentWorkspace) {
        guard let index = store.recentWorkspaces.firstIndex(where: { $0.id == workspace.id }) else {
            return XCTFail("Expected the workspace to exist before remapping it")
        }
        store.recentWorkspaces[index] = AgentWorkspace(project: AgentProject(
            id: workspace.id, name: workspace.project.name, path: "/tmp/remapped-directory"
        ))
        XCTAssertFalse(store.isCurrentWorkspaceIdentity(workspace))
    }

    private enum DeferredDirectorySequence {
        case idleBeforeNextArrives
        case idleAfterNextArrives
        case invalidateAfterNextArrives
    }

    private func verifyDeferredDirectoryPublication(
        sequence: DeferredDirectorySequence = .idleBeforeNextArrives,
        invalidate: ((SessionStore, AgentWorkspace) -> Void)?
    ) async {
        let empty = AgentWorkspace(project: makeProject(id: "empty-before-deferred-directory"))
        let first = AgentWorkspace(project: makeProject(id: "first-deferred-directory"))
        let next = AgentWorkspace(project: makeProject(id: "next-current-directory"))
        let slow = AgentWorkspace(project: makeProject(id: "still-pending-directory"))
        let workspaces = [empty, first, next, slow]
        let nextRequest = InitialLibrarySleepGate()
        let slowRequest = InitialLibrarySleepGate()
        let emptyStateTimeout = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(
            projects: workspaces.map(\.project), sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        client.workspacePageHandler = { workspace, _ in
            if workspace.id == empty.id { return SessionsPage(sessions: []) }
            if workspace.id == next.id { await nextRequest.wait(0) }
            if workspace.id == slow.id { await slowRequest.wait(0) }
            return SessionsPage(sessions: [self.makeBudgetSession(workspace.id, projectID: workspace.id, source: "codex")])
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, sessionListSleep: { await emptyStateTimeout.wait($0) }
        )
        let profileID = appStore.activeHostScope.profileID
        store.recentWorkspaces = workspaces
        store.setWorkspaceHorizontalScrollActive(true)
        var sessionsPublishCount = 0
        let observation = store.$sessions.dropFirst().sink { _ in sessionsPublishCount += 1 }
        defer { observation.cancel() }

        let refresh = Task { await store.refreshSessionLibraryIndex() }
        await nextRequest.waitUntilStarted()
        XCTAssertEqual(store.deferredSessionLibraryCommits.count, 1)
        XCTAssertTrue(store.sessionLibrarySessions.isEmpty)
        XCTAssertFalse(store.settledInitialSessionLibraryProfileIDs.contains(profileID))

        let firstIsListable = invalidate == nil
        if sequence != .invalidateAfterNextArrives {
            invalidate?(store, first)
        }
        if sequence != .idleBeforeNextArrives {
            await nextRequest.release()
            await slowRequest.waitUntilStarted()
            XCTAssertTrue(store.sessionLibrarySessions.isEmpty)
            XCTAssertEqual(sessionsPublishCount, 0)
            XCTAssertEqual(store.deferredSessionLibraryCommits.count, 1)
        }
        if sequence == .invalidateAfterNextArrives {
            invalidate?(store, first)
        }
        XCTAssertFalse(store.settledInitialSessionLibraryProfileIDs.contains(profileID))

        let publishesBeforeIdle = sessionsPublishCount
        store.setWorkspaceHorizontalScrollActive(false)
        var expectedAtIdle: Set<SessionID> = firstIsListable ? [first.id] : []
        if sequence != .idleBeforeNextArrives {
            expectedAtIdle.insert(next.id)
        }
        XCTAssertEqual(Set(store.sessionLibrarySessions.map(\.id)), expectedAtIdle)
        XCTAssertEqual(sessionsPublishCount - publishesBeforeIdle, expectedAtIdle.isEmpty ? 0 : 1)
        XCTAssertEqual(
            store.settledInitialSessionLibraryProfileIDs.contains(profileID), !expectedAtIdle.isEmpty,
            "Dropping an obsolete deferred page must not settle the initial library"
        )

        if sequence == .idleBeforeNextArrives {
            await nextRequest.release()
            await slowRequest.waitUntilStarted()
        }
        let expectedBeforeSlow: Set<SessionID> = firstIsListable ? [first.id, next.id] : [next.id]
        XCTAssertEqual(
            Set(store.sessionLibrarySessions.map(\.id)), expectedBeforeSlow,
            "The next usable directory must publish while another is pending"
        )
        XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.contains(profileID))
        XCTAssertTrue(client.requestedControlledGlobalRuntimes.isEmpty)

        await slowRequest.release()
        await refresh.value
        await emptyStateTimeout.release()
        XCTAssertEqual(Set(store.sessionLibrarySessions.map(\.id)), expectedBeforeSlow.union([slow.id]))
    }

    func testColdLibraryPublishesBeforeSlowRuntimeInSameDirectoryReturns() async {
        let workspace = AgentWorkspace(project: makeProject(id: "directory-with-two-runtimes"))
        let ready = makeBudgetSession("ready-codex", projectID: workspace.id, source: "codex")
        let slow = makeBudgetSession("slow-claude", projectID: workspace.id, source: "claude")
        let delay = InitialLibrarySleepGate()
        let timeout = InitialLibrarySleepGate()
        let client = MockSessionStoreClient(
            projects: [workspace.project], sessions: [],
            runtimeChannelAvailability: ["codex": true, "claude": true],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        client.workspacePageHandler = { _, runtime in
            if runtime == "claude" {
                await delay.wait(0)
                return SessionsPage(sessions: [slow])
            }
            return SessionsPage(sessions: [ready])
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, sessionListSleep: { await timeout.wait($0) }
        )
        store.recentWorkspaces = [workspace]
        let refresh = Task { await store.refreshSessionLibraryIndex() }
        await delay.waitUntilStarted()
        XCTAssertEqual(store.sessionLibrarySessions.map(\.id), [ready.id])
        XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.contains(appStore.activeHostScope.profileID))
        XCTAssertTrue(client.requestedControlledGlobalRuntimes.isEmpty)

        await delay.release()
        await refresh.value
        await timeout.release()
        XCTAssertEqual(Set(store.sessionLibrarySessions.map(\.id)), [ready.id, slow.id])
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["codex", "claude"])
    }

    private func verifyEarlyDirectoryPublication(hasExistingHistory: Bool, pausesPublication: Bool) async {
        let empty = AgentWorkspace(project: makeProject(id: "empty"))
        let ready = AgentWorkspace(project: makeProject(id: "ready"))
        let slow = AgentWorkspace(project: makeProject(id: "slow"))
        let readySession = makeSession(
            id: "ready-result", projectID: ready.id, title: "Ready", status: "history", source: "codex"
        )
        let slowSession = makeSession(
            id: "slow-result", projectID: slow.id, title: "Slow", status: "history", source: "codex"
        )
        let delay = InitialLibrarySleepGate()
        let timeout = InitialLibrarySleepGate()
        let workspaces = hasExistingHistory ? [slow, ready, empty] : [empty, ready, slow]
        let client = MockSessionStoreClient(
            projects: workspaces.map(\.project), sessions: [],
            controlledGlobalSessionsByRuntimeHandler: { _, _, _ in SessionsPage(sessions: []) }
        )
        client.workspacePageHandler = { workspace, _ in
            switch workspace.id {
            case ready.id:
                return SessionsPage(sessions: [readySession])
            case slow.id:
                await delay.wait(0)
                return SessionsPage(sessions: [slowSession])
            default:
                return SessionsPage(sessions: [])
            }
        }
        let appStore = makeIsolatedAppStore()
        let store = SessionStore(
            appStore: appStore, conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }, sessionListSleep: { await timeout.wait($0) }
        )
        store.recentWorkspaces = workspaces
        if hasExistingHistory {
            store.sessions = [makeSession(
                id: "existing", projectID: slow.id, title: "History", status: "history", source: "codex"
            )]
            store.sessionLibraryPriorityScope = store.workspaceDirectoryScopeKey(for: ready, runtimeProvider: "codex")
        }
        store.setWorkspaceHorizontalScrollActive(pausesPublication)

        let refresh = Task { await store.refreshSessionLibraryIndex() }
        await delay.waitUntilStarted()
        if pausesPublication {
            XCTAssertFalse(store.sessionLibrarySessions.contains { $0.id == readySession.id })
            store.setWorkspaceHorizontalScrollActive(false)
        }
        XCTAssertTrue(store.sessionLibrarySessions.contains { $0.id == readySession.id })
        XCTAssertFalse(store.sessionLibrarySessions.contains { $0.id == slowSession.id })
        XCTAssertTrue(store.settledInitialSessionLibraryProfileIDs.contains(appStore.activeHostScope.profileID))
        XCTAssertTrue(client.requestedControlledGlobalRuntimes.isEmpty)

        await delay.release()
        await refresh.value
        await timeout.release()
        XCTAssertTrue(Set([readySession.id, slowSession.id]).isSubset(of: Set(store.sessionLibrarySessions.map(\.id))))
        XCTAssertEqual(client.requestedWorkspaceIDs, hasExistingHistory ? [ready.id, slow.id, empty.id] : [empty.id, ready.id, slow.id])
    }

    private func makeBudgetSession(_ id: String, projectID: String, source: String) -> AgentSession {
        makeSession(
            id: id,
            projectID: projectID,
            title: id,
            status: "history",
            source: source,
            resumeID: id
        )
    }
}
