import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
extension ConversationDataFlowTests {
    #if DEBUG
    func testLateRunningSessionWaitsForExplicitStartAcrossRefreshes() async throws {
        var config = DebugWorkspacePerfClientConfig(workspaceCount: 2, sessionsPerWorkspace: 11)
        config.pageDelayMilliseconds = 0
        config.lateRunningSession = true
        let client = DebugWorkspacePerfAPIClient(config: config)
        let first = client.seededWorkspaces[0]
        func read() async throws -> [AgentSession] {
            let page = try await client.sessionsPage(
                workspace: first, runtimeProvider: "codex", cursor: nil, limit: 20, consistency: .authoritative
            )
            XCTAssertFalse(page.hasMore)
            return page.sessions
        }
        for _ in 0..<3 {
            let rows = try await read()
            XCTAssertEqual(rows.count, 10)
        }
        client.startLateSession()
        let started = try await read()
        XCTAssertEqual(started.count, 11)
        XCTAssertTrue(try XCTUnwrap(started.last).activityState.isRunning)
        let other = client.syntheticSessions(for: client.seededWorkspaces[1], runtimeProvider: "codex")
        XCTAssertFalse(try XCTUnwrap(other.last).activityState.isRunning)
        client.resetState()
        let reset = try await read()
        XCTAssertEqual(reset.count, 10)
    }
    #endif

    func testSingleRuntimeFirstPageReplacesOnlyOlderMergedMembership() async throws {
        let project = makeProject(id: "workspace_late_codex")
        let previous = makeSession(
            id: "previous", projectID: project.id, title: "已结束", status: "history", source: "codex"
        )
        let running = makeSession(
            id: "running", projectID: project.id, title: "进行中", status: "running", source: "codex",
            runtimeProvider: "codex", activeTurnID: "turn", updatedAt: Date(timeIntervalSince1970: 100)
        )
        let client = MutableSessionPageClient(projects: [project], page: SessionsPage(sessions: [previous]))
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(),
            logStore: LogStore(), clientFactory: { client }
        )
        store.projects = [project]
        store.availableRuntimeProviders = ["codex"]
        let coordinator = WorkspaceMergedSessionCoordinator()
        let mixed = WorkspaceMergedPresentationKey(
            hostScope: store.appStore.activeHostScope, workspaceID: project.id,
            workspacePath: project.path, enabledRuntimes: [.codex]
        )
        let single = WorkspaceSessionPresentationKey(
            hostScope: mixed.hostScope, workspaceID: project.id, workspacePath: project.path, runtimeProvider: "codex"
        )
        func visibleIDs() -> [SessionID] {
            coordinator.projection(for: mixed, sessionStore: store).visibleSessions.map(\.id)
        }
        func readSingle() async throws -> SessionsPage {
            try await store.workspaceRuntimeSessionsPage(
                projectID: project.id, runtimeProvider: "codex", cursor: nil,
                limit: 20, restartFromFirst: true, preservesWireOrder: true
            )
        }

        await coordinator.refresh(project: project, key: mixed, sessionStore: store)
        XCTAssertFalse(coordinator.needsInitialPages(for: mixed))
        XCTAssertEqual(visibleIDs(), [previous.id])
        client.page = SessionsPage(sessions: [running, previous])
        let live = try await readSingle()
        XCTAssertEqual(live.sessions.map(\.id), [running.id, previous.id])
        XCTAssertEqual(visibleIDs(), [previous.id], "末页不能凭缓存时间或运行标记复活会话")
        let wrongScope = WorkspaceSessionPresentationKey(
            hostScope: single.hostScope, workspaceID: project.id, workspacePath: "/other", runtimeProvider: "codex"
        )
        coordinator.applySingleRuntimeFirstPage(live, for: wrongScope, to: mixed, sessionStore: store)
        XCTAssertEqual(visibleIDs(), [previous.id])
        coordinator.applySingleRuntimeFirstPage(live, for: single, to: mixed, sessionStore: store)
        coordinator.applySingleRuntimeFirstPage(live, for: single, to: mixed, sessionStore: store)
        coordinator.cancelActiveRefresh(forWorkspaceID: project.id)
        XCTAssertEqual(visibleIDs(), [running.id, previous.id])
        XCTAssertFalse(coordinator.needsInitialPages(for: mixed))
        XCTAssertEqual(client.requestedSessionCursors.count, 2, "切回已有列表不追加请求")

        client.page = SessionsPage(sessions: [previous])
        let deleted = try await readSingle()
        coordinator.applySingleRuntimeFirstPage(deleted, for: single, to: mixed, sessionStore: store)
        XCTAssertEqual(visibleIDs(), [previous.id])
        coordinator.applySingleRuntimeFirstPage(live, for: single, to: mixed, sessionStore: store)
        XCTAssertEqual(visibleIDs(), [previous.id], "迟到首屏不能覆盖已确认的删除")
    }

    func testMergedWindowKeepsRunningSessionBeyondTwentyWithoutLosingPagination() {
        let host = makeIsolatedAppStore().activeHostScope
        var engine = WorkspaceMergedSessionEngine(hostScope: host, enabledRuntimes: [.codex, .agy])
        let recent = (0..<20).map { index in
            let runtime = index.isMultiple(of: 2) ? "codex" : "agy"
            return makeSession(
                id: "recent-\(index)", projectID: "workspace", title: "近期 \(index)", status: "history",
                source: runtime, runtimeProvider: runtime, updatedAt: Date(timeIntervalSince1970: Double(100 - index))
            )
        }
        var running = makeSession(
            id: "running", projectID: "workspace", title: "较早开始", status: "running", source: "codex",
            runtimeProvider: "codex", activeTurnID: "turn", updatedAt: Date(timeIntervalSince1970: 5)
        )
        let all = recent + [running]
        let preview = engine.projection(targetVisibleCount: 20, cachedFallbackSessions: all)
        let expected = Set(recent.prefix(19).map(\.id) + [running.id])
        XCTAssertEqual(Set(preview.visibleSessions.map(\.id)), expected)
        for runtime in [WorkspaceSessionRuntimeChoice.codex, .agy] {
            let rows = all.filter { $0.runtimeProvider == runtime.runtimeProvider }
            engine.ingestPage(
                runtime: runtime,
                page: SessionsPage(sessions: rows, listMeta: SessionListMeta(complete: true)), isRefresh: true
            )
        }
        let key = CanonicalSessionKey(session: running, hostScope: host)
        let first = engine.projection(targetVisibleCount: 20, cachedFallbackSessions: all)
        XCTAssertEqual(first.visibleSessions.count, 20)
        XCTAssertEqual(Set(first.visibleSessions.map(\.id)), expected)
        XCTAssertEqual(first.visibleSessions.filter { $0.activityState.isRunning }.map(\.id), [running.id])
        XCTAssertEqual(first.strictCommittedCount, 21)
        XCTAssertTrue(first.canLoadMore)
        let expanded = engine.projection(targetVisibleCount: 40, cachedFallbackSessions: all)
        XCTAssertEqual(expanded.visibleSessions.map(\.id), all.map(\.id))
        XCTAssertFalse(expanded.canLoadMore)

        running.activeTurnID = nil
        running.status = SessionStatus.completed.rawValue
        let finished = engine.projection(targetVisibleCount: 20, canonicalByKey: [key: running])
        XCTAssertEqual(finished.visibleSessions.map(\.id), recent.map(\.id))
        let archived = engine.projection(targetVisibleCount: 20, archivedKeys: [key])
        XCTAssertEqual(archived.visibleSessions.map(\.id), recent.map(\.id))
        XCTAssertFalse(archived.canLoadMore)

        running.status = SessionStatus.waitingForApproval.rawValue
        let waiting = engine.projection(targetVisibleCount: 20, canonicalByKey: [key: running])
        XCTAssertEqual(Set(waiting.visibleSessions.map(\.id)), expected)
        XCTAssertEqual(waiting.visibleSessions.filter { $0.activityState.needsYou }.map(\.id), [running.id])
    }

    func testWorkspaceNeighborPrefetchWaitsForEachRuntimeSpecificFirstPage() {
        XCTAssertTrue(
            WorkspaceSessionPresentation.needsFirstPagePrefetch(cachedPageState: nil),
            "当前 Runtime 没有页状态时必须预取，不能被工作区全局加载状态跳过"
        )

        var loadedPage = WorkspaceRuntimeSessionPageState()
        loadedPage.replace(
            with: SessionsPage(sessions: [], nextCursor: nil, hasMore: false),
            canonicalSessionIDsBeforeLoad: []
        )
        XCTAssertFalse(
            WorkspaceSessionPresentation.needsFirstPagePrefetch(cachedPageState: loadedPage),
            "同一个 Runtime 已完成首屏后不应重复预取"
        )
    }

    func testClaudeFastPagePreservesClaudeAuthoritativeFieldsWithoutCodexCompletion() throws {
        let project = makeProject(id: "workspace_claude_authoritative_guard")
        let workspace = AgentWorkspace(project: project)
        let shared = makeSession(
            id: "claude_shared",
            projectID: project.id,
            title: "Claude 权威标题",
            status: "running",
            source: "claude",
            runtimeProvider: "claude",
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        var child = makeSession(
            id: "claude_child",
            projectID: project.id,
            title: "Claude 子会话",
            status: "history",
            source: "claude",
            runtimeProvider: "claude"
        )
        child.isSubagent = true
        let roots = [shared] + (1..<SessionStore.initialSessionPageLimit).map { index in
            makeSession(
                id: "claude_root_\(index)",
                projectID: project.id,
                title: "Claude 根会话 \(index)",
                status: "history",
                source: "claude",
                runtimeProvider: "claude"
            )
        }
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        store.recentWorkspaces = [workspace]
        XCTAssertTrue(store.applyWorkspaceSessionFirstPage(
            workspace: workspace,
            page: SessionsPage(
                sessions: roots + [child],
                nextCursor: "claude-authoritative-cursor",
                hasMore: true
            ),
            runtimeProvider: "claude",
            consistency: .authoritative
        ))
        XCTAssertNil(store.workspaceSessionFirstPageConsistency(projectID: project.id, runtimeProvider: "codex"))

        let staleShared = makeSession(
            id: shared.id,
            projectID: project.id,
            title: "过期标题",
            status: "history",
            source: "claude",
            runtimeProvider: "claude",
            updatedAt: Date(timeIntervalSince1970: 1)
        )
        var enrichedChild = child
        enrichedChild.parentThreadID = shared.id
        let supplemental = makeSession(
            id: "claude_supplemental",
            projectID: project.id,
            title: "Claude 补充会话",
            status: "history",
            source: "claude",
            runtimeProvider: "claude"
        )
        XCTAssertTrue(store.applyWorkspaceSessionFirstPage(
            workspace: workspace,
            page: SessionsPage(
                sessions: [staleShared, enrichedChild, supplemental],
                nextCursor: "stale-fast-cursor",
                hasMore: true
            ),
            runtimeProvider: "claude",
            consistency: .fastIndexed
        ))

        XCTAssertEqual(store.sessionsByID[shared.id]?.title, shared.title)
        XCTAssertEqual(store.sessionsByID[shared.id]?.status, shared.status)
        XCTAssertEqual(store.sessionsByID[child.id]?.parentThreadID, shared.id)
        XCTAssertNotNil(store.sessionsByID[supplemental.id])
        XCTAssertEqual(store.sessionPageCursorByProjectID[project.id], "claude-authoritative-cursor")
        XCTAssertEqual(
            store.workspaceSessionFirstPageConsistency(projectID: project.id, runtimeProvider: "claude"),
            .authoritative
        )
        XCTAssertNil(store.workspaceSessionFirstPageConsistency(projectID: project.id, runtimeProvider: "codex"))
    }

    func testAuthoritativeFirstPageStartsSmallThenAdaptiveFillShrinksToFloor() async throws {
        // 首包保持小窗口；确认欠填后再按已观察密度估算，并在接近凑满时收敛到最小批量。
        let project = makeProject(id: "workspace_oversample_shrink")
        let firstPageRoots = (0..<18).map { index in
            makeSession(
                id: "root_\(index)",
                projectID: project.id,
                title: "根会话 \(index)",
                status: "history",
                source: "codex",
                updatedAt: Date(timeIntervalSince1970: TimeInterval(100 - index))
            )
        }
        let client = MutableSessionPageClient(
            projects: [project],
            page: SessionsPage(sessions: firstPageRoots, nextCursor: "p2", hasMore: true),
            cursorPages: [
                "p2": SessionsPage(
                    sessions: [makeSession(
                        id: "root_18",
                        projectID: project.id,
                        title: "根会话 18",
                        status: "history",
                        source: "codex",
                        updatedAt: Date(timeIntervalSince1970: 82)
                    )],
                    nextCursor: "p3",
                    hasMore: true
                ),
                "p3": SessionsPage(sessions: [makeSession(
                    id: "root_19",
                    projectID: project.id,
                    title: "根会话 19",
                    status: "history",
                    source: "codex",
                    updatedAt: Date(timeIntervalSince1970: 81)
                )])
            ]
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]

        try await store.ensureAuthoritativeWorkspaceSessionFirstPage(projectID: project.id)

        XCTAssertEqual(store.sessions(forProjectID: project.id).count, SessionStore.initialSessionPageLimit)
        XCTAssertEqual(client.requestedSessionCursors, [nil, "p2", "p3"])
        // 首包 20；第一页 18/18 都是 root，后续估算 2、1，均提到最小批量 5。
        XCTAssertEqual(client.requestedSessionLimits, [20, 5, 5])
        XCTAssertEqual(store.workspaceSessionFirstPageConsistency(projectID: project.id), .authoritative)
    }

    func testAdaptiveFillBuffersOversampledRootsBehindTwentyRowPresentationWindow() async throws {
        let project = makeProject(id: "workspace_adaptive_root_buffer")
        let firstRoot = makeSession(
            id: "root_0",
            projectID: project.id,
            title: "根会话 0",
            status: "history",
            source: "codex",
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let children = (0..<19).map { index in
            makeSubagentSession(
                id: "buffer_child_\(index)",
                projectID: project.id,
                parentThreadID: firstRoot.id,
                updatedAt: Date(timeIntervalSince1970: TimeInterval(99 - index))
            )
        }
        let prefetchedRoots = (1...50).map { index in
            makeSession(
                id: "root_\(index)",
                projectID: project.id,
                title: "根会话 \(index)",
                status: "history",
                source: "codex",
                updatedAt: Date(timeIntervalSince1970: TimeInterval(80 - index))
            )
        }
        let client = MutableSessionPageClient(
            projects: [project],
            page: SessionsPage(
                sessions: [firstRoot] + children,
                nextCursor: "prefetched-roots",
                hasMore: true
            ),
            cursorPages: [
                "prefetched-roots": SessionsPage(sessions: prefetchedRoots)
            ]
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]

        try await store.ensureAuthoritativeWorkspaceSessionFirstPage(projectID: project.id)

        let loadedRoots = store.sessions(forProjectID: project.id)
        let visibleRoots = WorkspaceSessionPresentation.visibleSessions(
            loadedRoots,
            limit: SessionStore.initialSessionPageLimit
        )
        XCTAssertEqual(client.requestedSessionLimits, [20, 50])
        XCTAssertEqual(SessionStore.maximumSessionPresentationFillRawPageLimit, 50)
        XCTAssertEqual(loadedRoots.count, 51, "超采样得到的额外 root 应保留为本地预取缓冲")
        XCTAssertEqual(visibleRoots.map(\.id), (0..<20).map { "root_\($0)" })
        XCTAssertTrue(WorkspaceSessionPresentation.canLoadMore(
            loadedCount: loadedRoots.count,
            visibleLimit: SessionStore.initialSessionPageLimit,
            remoteHasMore: false
        ))

        let nextVisibleLimit = WorkspaceSessionPresentation.nextVisibleLimit(
            current: SessionStore.initialSessionPageLimit,
            pageSize: SessionStore.expandedSessionPageLimit
        )
        XCTAssertFalse(WorkspaceSessionPresentation.shouldRequestRemotePage(
            loadedCount: loadedRoots.count,
            targetVisibleLimit: nextVisibleLimit,
            remoteHasMore: true
        ), "本地缓冲足够展示下一页时不能再次请求网络")
        XCTAssertEqual(WorkspaceSessionPresentation.committedVisibleLimit(
            current: SessionStore.initialSessionPageLimit,
            target: nextVisibleLimit,
            loadedCount: loadedRoots.count
        ), nextVisibleLimit)
        XCTAssertEqual(WorkspaceSessionPresentation.committedVisibleLimit(
            current: SessionStore.initialSessionPageLimit,
            target: nextVisibleLimit,
            loadedCount: SessionStore.initialSessionPageLimit
        ), SessionStore.initialSessionPageLimit, "请求失败时不能提交空的展示额度")
    }

    func testFastIndexedFirstPageKeepsRequestedPageSizeWithoutAdaptiveOversampling() async throws {
        let project = makeProject(id: "workspace_fast_indexed_small_page")
        let root = makeSession(
            id: "fast_root",
            projectID: project.id,
            title: "快速索引根会话",
            status: "history",
            source: "codex"
        )
        let client = MutableSessionPageClient(
            projects: [project],
            page: SessionsPage(
                sessions: [root] + (0..<19).map { index in
                    makeSubagentSession(
                        id: "fast_child_\(index)",
                        projectID: project.id,
                        parentThreadID: root.id
                    )
                },
                nextCursor: "fast-older",
                hasMore: true
            )
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))

        _ = try await store.sessionListFirstPage(
            workspace: workspace,
            limit: SessionStore.initialSessionPageLimit,
            reuseRecent: false,
            consistency: .fastIndexed,
            source: .selectedProject
        )

        XCTAssertEqual(client.requestedSessionLimits, [20])
        XCTAssertEqual(client.requestedSessionCursors, [nil])
    }

    func testManualWorkspaceRefreshRestartsFromFirstCursor() async throws {
        let project = makeProject(id: "workspace_manual_restart")
        let staleChild = makeSubagentSession(
            id: "stale_child",
            projectID: project.id,
            parentThreadID: "stale_parent"
        )
        let refreshed = makeSession(
            id: "refreshed_root",
            projectID: project.id,
            title: "刷新后的首屏",
            status: "history",
            source: "codex"
        )
        let client = MutableSessionPageClient(
            projects: [project],
            page: SessionsPage(sessions: [refreshed])
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))
        store.recordWorkspaceSessionFirstPageCompletion(
            workspace: workspace,
            page: SessionsPage(
                sessions: [staleChild],
                nextCursor: "stale-continuation",
                hasMore: true
            ),
            consistency: .authoritative
        )

        try await store.refreshWorkspaceSessions(projectID: project.id)

        XCTAssertEqual(client.requestedSessionCursors, [nil])
        XCTAssertEqual(store.sessions(forProjectID: project.id).map(\.id), [refreshed.id])
    }

    func testManualSessionLibraryRefreshRestartsDirectoryPageFromFirstCursor() async throws {
        let project = makeProject(id: "library_manual_restart")
        let workspace = AgentWorkspace(project: project)
        let refreshed = makeSession(
            id: "library_refreshed_root",
            projectID: project.id,
            title: "会话库刷新后的首屏",
            status: "history",
            source: "codex"
        )
        let client = MutableSessionPageClient(
            projects: [project],
            page: SessionsPage(sessions: [refreshed])
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.recentWorkspaces = [workspace]
        store.recordWorkspaceSessionFirstPageCompletion(
            workspace: workspace,
            page: SessionsPage(
                sessions: [makeSubagentSession(
                    id: "library_stale_child",
                    projectID: project.id,
                    parentThreadID: "library_stale_parent"
                )],
                nextCursor: "library-stale-continuation",
                hasMore: true
            ),
            consistency: .authoritative
        )

        await store.refreshSessionLibraryIndex(authoritative: true)

        XCTAssertEqual(client.requestedSessionCursors, [nil])
        XCTAssertTrue(store.sessionLibrarySessions.contains { $0.id == refreshed.id })
    }

    func testWorkspacePageDropsLocallyArchivedCacheWhileKeepingProtectedRows() {
        let project = makeProject(id: "workspace_archive_cache")
        let archived = makeSession(
            id: "archived_cached",
            projectID: project.id,
            title: "普通归档会话",
            status: "history",
            source: "codex"
        )
        let selected = makeSession(
            id: "selected_archived_cached",
            projectID: project.id,
            title: "当前选中会话",
            status: "history",
            source: "codex"
        )
        let running = makeSession(
            id: "running_archived_cached",
            projectID: project.id,
            title: "仍在运行的会话",
            status: "running",
            source: "codex"
        )
        let allSessions = [archived, selected, running]
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [project], sessions: allSessions) }
        )
        store.projects = [project]
        store.recentWorkspaces = [AgentWorkspace(project: project)]
        store.sessions = allSessions
        store.selectedSessionID = selected.id
        allSessions.forEach(store.toggleSessionArchived)
        var pageState = WorkspaceRuntimeSessionPageState()
        pageState.replace(
            with: SessionsPage(sessions: allSessions),
            canonicalSessionIDsBeforeLoad: Set(allSessions.map(\.id))
        )

        let canonical = store.directoryScopedSessions(
            workspaceID: project.id,
            runtimeProvider: "codex"
        )
        let visible = pageState.reconciledSessions(with: canonical)

        XCTAssertEqual(Set(visible.map(\.id)), Set([selected.id, running.id]))

        // 回滚或取消归档恢复 canonical 可见性后，原页应立即恢复该行，无需再请求列表。
        store.toggleSessionArchived(archived)
        let restored = pageState.reconciledSessions(with: store.directoryScopedSessions(
            workspaceID: project.id,
            runtimeProvider: "codex"
        ))
        XCTAssertEqual(Set(restored.map(\.id)), Set(allSessions.map(\.id)))
    }

    func testManualRestartStopsContinuationAfterCurrentNetworkPage() async throws {
        let project = makeProject(id: "workspace_stop_old_continuation")
        let roots = (0..<SessionStore.initialSessionPageLimit).map { index in
            makeSession(
                id: "fresh_root_\(index)",
                projectID: project.id,
                title: "新首屏 \(index)",
                status: "history",
                source: "codex"
            )
        }
        let gate = WorkspaceSessionPageGate()
        let client = MutableSessionPageClient(
            projects: [project],
            page: SessionsPage(sessions: roots)
        )
        client.sessionPageHandler = { cursor in
            if cursor == "old-continuation" {
                return try await gate.response()
            }
            return SessionsPage(sessions: roots)
        }
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))
        store.recordWorkspaceSessionFirstPageCompletion(
            workspace: workspace,
            page: SessionsPage(
                sessions: [makeSubagentSession(
                    id: "old_child",
                    projectID: project.id,
                    parentThreadID: "old_parent"
                )],
                nextCursor: "old-continuation",
                hasMore: true
            ),
            consistency: .authoritative
        )

        let continuation = Task { @MainActor in
            try await store.refreshWorkspaceSessions(
                projectID: project.id,
                restartFromFirst: false
            )
        }
        await gate.waitUntilRequested()
        let traversal = try XCTUnwrap(store.sessionListFirstPageInFlightByKey.values.first?.traversalControl)
        let manual = Task { @MainActor in
            try await store.refreshWorkspaceSessions(projectID: project.id)
        }
        // 等手动刷新接管旧链后再放回当前页，避免测试结果依赖两个 actor 的调度先后。
        for _ in 0..<200 where traversal.shouldContinue {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(traversal.shouldContinue)
        await gate.resolve(SessionsPage(
            sessions: [makeSubagentSession(
                id: "old_child_returned",
                projectID: project.id,
                parentThreadID: "old_parent"
            )],
            nextCursor: "must-not-be-requested",
            hasMore: true
        ))

        _ = try? await continuation.value
        try await manual.value

        XCTAssertEqual(client.requestedSessionCursors, ["old-continuation", nil])
        XCTAssertEqual(Set(store.sessions(forProjectID: project.id).map(\.id)), Set(roots.map(\.id)))
    }

    func testConcurrentManualRestartsShareFirstPageAndLineage() async throws {
        let project = makeProject(id: "workspace_concurrent_manual_restart")
        let refreshed = makeSession(
            id: "shared_manual_result",
            projectID: project.id,
            title: "共享刷新结果",
            status: "history",
            source: "codex"
        )
        let gate = WorkspaceSessionPageGate()
        let client = MutableSessionPageClient(
            projects: [project],
            page: SessionsPage(sessions: [refreshed])
        )
        client.sessionPageHandler = { _ in try await gate.response() }
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]

        let first = Task { @MainActor in
            try await store.refreshWorkspaceSessions(projectID: project.id)
        }
        await gate.waitUntilRequested()
        let second = Task { @MainActor in
            try await store.refreshWorkspaceSessions(projectID: project.id)
        }
        for _ in 0..<200 where (store.sessionFirstPageWaiterCountByProjectID[project.id] ?? 0) < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.sessionFirstPageWaiterCountByProjectID[project.id], 2)
        XCTAssertEqual(client.requestedSessionCursors, [nil])
        await gate.resolve(SessionsPage(sessions: [refreshed]))
        try await first.value
        try await second.value

        XCTAssertEqual(client.requestedSessionCursors, [nil])
        XCTAssertEqual(store.sessions(forProjectID: project.id).map(\.id), [refreshed.id])
    }

    func testRestartedFirstPageRejectsOldLineageEvenWhenCursorMatches() async throws {
        let project = makeProject(id: "workspace_restart_lineage")
        let fresh = makeSession(
            id: "lineage_root",
            projectID: project.id,
            title: "新结果",
            status: "history",
            source: "codex"
        )
        let stale = makeSession(
            id: fresh.id,
            projectID: project.id,
            title: "旧结果",
            status: "history",
            source: "codex"
        )
        let client = MutableSessionPageClient(
            projects: [project],
            page: SessionsPage(sessions: [fresh])
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(),
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        let workspace = try XCTUnwrap(store.ensureWorkspaceForKnownProjectID(project.id))
        let oldLineage = store.currentSessionListRequestLineage(
            workspace: workspace,
            hostScope: store.appStore.activeHostScope
        )
        let freshResult = try await store.sessionListFirstPage(
            workspace: workspace,
            limit: SessionStore.initialSessionPageLimit,
            reuseRecent: false,
            consistency: .authoritative,
            source: .workspaceForeground,
            restartFromFirst: true
        )
        XCTAssertTrue(store.applyWorkspaceSessionFirstPage(
            workspace: workspace,
            page: freshResult.page,
            consistency: .authoritative,
            requestedCursor: freshResult.requestedCursor,
            restartsFromFirst: true,
            requestLineage: freshResult.requestLineage
        ))

        for consistency in [SessionListConsistency.authoritative, .fastIndexed] {
            XCTAssertFalse(store.applyWorkspaceSessionFirstPage(
                workspace: workspace,
                page: SessionsPage(sessions: [stale]),
                consistency: consistency,
                requestedCursor: nil,
                requestLineage: oldLineage
            ))
            store.mergeSessionLibraryPages(
                [(workspace, SessionsPage(sessions: [stale]), nil, oldLineage)],
                generation: store.appStore.connectionGeneration,
                consistency: consistency
            )
            XCTAssertEqual(store.sessionsByID[fresh.id]?.title, fresh.title)
        }
    }
}

private actor WorkspaceSessionPageGate {
    private var resolvedPage: SessionsPage?
    private var continuation: CheckedContinuation<SessionsPage, Error>?
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []
    private var didRequest = false

    func response() async throws -> SessionsPage {
        // 多发请求时让测试通过请求计数失败，不能因为没有第二次 resolve 而挂住整个测试包。
        if let resolvedPage { return resolvedPage }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            didRequest = true
            let waiters = requestWaiters
            requestWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }

    func waitUntilRequested() async {
        if didRequest { return }
        await withCheckedContinuation { requestWaiters.append($0) }
    }

    func resolve(_ page: SessionsPage) {
        resolvedPage = page
        continuation?.resume(returning: page)
        continuation = nil
    }
}

@MainActor
extension ConversationDataFlowTests {
    /// 工作区投影是逐字段重建 AgentSession；别处持有的 claudeOwner 必须跟着 canAcceptDirectInput
    /// 一起保留，否则会话页只有灰掉的输入框、没有"正在 Mac 上运行"的提示。
    func testWorkspaceProjectionKeepsClaudeOwnerAlongsideReadOnlyFlag() {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { DelayedCreateSessionClient(projects: [], sessions: []) }
        )
        let project = makeProject(id: "held-workspace")
        let workspace = AgentWorkspace(
            id: project.id, name: project.name, path: project.path,
            rootProjectID: project.id, rootProjectName: project.name,
            rootProjectPath: project.path, lastOpenedAt: Date()
        )
        var held = makeSession(
            id: "held-session", projectID: project.id, title: "终端里开着的会话", status: "history",
            source: "claude", runtimeProvider: "claude"
        )
        held.canAcceptDirectInput = false
        held.claudeOwner = ClaudeSessionOwner(entrypoint: "cli", kind: "interactive", status: "busy", pid: 4242)

        let projected = store.session(held, in: workspace)
        XCTAssertEqual(projected.projectID, project.id)
        XCTAssertEqual(projected.canAcceptDirectInput, false)
        XCTAssertEqual(projected.claudeOwner, held.claudeOwner, "工作区投影不得丢掉持有方摘要")
        XCTAssertFalse(projected.allowsDirectInput)
    }

    func testCompactWorkspaceStripReservesWholeNeighborsBeforeAndAfterMeasurement() {
        // 手机首帧仅知道扣除页面边距的宽度，后续滚动区测量只扣除目录按钮和间距。
        let contentWidth: CGFloat = 375 - 32 - 20
        let viewport = contentWidth - WorkbenchChromeIconMetrics.minimumHitTarget - WorkspaceStripLayout.compactControlSpacing
        func limit(_ measured: CGFloat) -> CGFloat? {
            WorkspaceStripLayout.compactNameWidthLimit(
                projectCount: 3,
                viewportWidth: measured,
                contentWidth: contentWidth
            )
        }

        let neighbor = WorkspaceStripLayout.chipHeight + WorkspaceStripLayout.chipSpacing
        let expanded = WorkspaceStripLayout.chipHeight + 8
        XCTAssertEqual(limit(0), limit(viewport))
        XCTAssertEqual(limit(viewport), viewport - expanded - 2 * neighbor)
        XCTAssertEqual(limit(180), 180 - expanded - neighbor)
    }

    func testPhoneWorkspaceSectionHeadersAlignWithFirstVisibleRowContent() {
        let density = SessionIndexRowDensity.compact
        let all = WorkspaceSessionRowMetrics.sectionHeaderInsets(
            rowDensity: density, showsRuntime: true, isPhone: true, isFirst: false
        )
        let iconLeading = density.horizontalPadding + (density.stateGutterWidth - SessionIndexRowDensity.runtimeIconSize) / 2
        XCTAssertEqual(all.leading, iconLeading)
        XCTAssertLessThan(all.top, WorkspaceSessionRowMetrics.sectionBoundarySpacing)
        XCTAssertLessThan(all.bottom, WorkspaceSessionRowMetrics.sectionHeaderBottomSpacing)
        XCTAssertGreaterThan(all.top, all.bottom)

        let filtered = WorkspaceSessionRowMetrics.sectionHeaderInsets(
            rowDensity: density, showsRuntime: false, isPhone: true, isFirst: true
        )
        XCTAssertEqual(filtered.leading, density.horizontalPadding)
        XCTAssertEqual(filtered.top, 0)
        XCTAssertEqual(filtered.bottom, all.bottom)
    }

    func testTabletWorkspaceSectionHeadersKeepTitleAlignmentEvenInSplitView() {
        for density in [SessionIndexRowDensity.compact, .table] {
            let insets = WorkspaceSessionRowMetrics.sectionHeaderInsets(
                rowDensity: density, showsRuntime: true, isPhone: false, isFirst: false
            )
            XCTAssertEqual(insets.leading, density.titleInset(showsRuntime: true))
            XCTAssertEqual(insets.top, WorkspaceSessionRowMetrics.sectionBoundarySpacing)
            XCTAssertEqual(insets.bottom, WorkspaceSessionRowMetrics.sectionHeaderBottomSpacing)
        }
    }

    func testWorkspaceDetailUsesCompactContainerWidthUntilPageReportsItsOwnWidth() {
        func density(_ width: CGFloat, measured: Bool? = nil, type: DynamicTypeSize = .large) -> SessionIndexRowDensity {
            WorkspaceDetailRowDensityPolicy.resolved(
                measuredPrefersTable: measured,
                initialWidth: width,
                hasCompactTabBar: true,
                dynamicTypeSize: type
            )
        }

        XCTAssertEqual(density(744), .table, "iPad mini 竖屏首帧即显示摘要")
        XCTAssertEqual(density(744), density(744, measured: true))
        XCTAssertEqual(density(375), .compact, "分屏仍应使用窄行")
        XCTAssertEqual(density(744, measured: false), .compact, "页面实测优先于工作台宽度")
        XCTAssertEqual(density(375, measured: true), .table)
        XCTAssertEqual(density(744, type: .accessibility3), .compact)
    }

    func testWorkspaceDetailRowDensityPolicyMatchesGeometryThresholdAndAccessibilityFallback() {
        XCTAssertNil(WorkspaceDetailRowDensityPolicy.measuredPrefersTable(forContainerWidth: 0))
        XCTAssertNil(WorkspaceDetailRowDensityPolicy.measuredPrefersTable(forContainerWidth: -10))
        XCTAssertEqual(
            WorkspaceDetailRowDensityPolicy.measuredPrefersTable(
                forContainerWidth: SessionIndexRowDensity.tableWidthThreshold - 0.5
            ),
            false
        )
        XCTAssertEqual(
            WorkspaceDetailRowDensityPolicy.measuredPrefersTable(
                forContainerWidth: SessionIndexRowDensity.tableWidthThreshold
            ),
            true
        )

        // 未完成首次几何测量前，沿用 compact/regular 标签栏形态作为种子
        XCTAssertEqual(
            WorkspaceDetailRowDensityPolicy.resolved(
                measuredPrefersTable: nil,
                hasCompactTabBar: true,
                dynamicTypeSize: .large
            ),
            .compact
        )
        XCTAssertEqual(
            WorkspaceDetailRowDensityPolicy.resolved(
                measuredPrefersTable: nil,
                hasCompactTabBar: false,
                dynamicTypeSize: .large
            ),
            .table
        )

        // 测量值优先生效（例如 iPad 分屏窄窗 < 600pt 应切回 compact）
        XCTAssertEqual(
            WorkspaceDetailRowDensityPolicy.resolved(
                measuredPrefersTable: false,
                hasCompactTabBar: false,
                dynamicTypeSize: .large
            ),
            .compact
        )
        XCTAssertEqual(
            WorkspaceDetailRowDensityPolicy.resolved(
                measuredPrefersTable: true,
                hasCompactTabBar: true,
                dynamicTypeSize: .large
            ),
            .table
        )

        // 辅助功能超大字号强制回退 compact，与原 GeometryReader 路径一致
        XCTAssertEqual(
            WorkspaceDetailRowDensityPolicy.resolved(
                measuredPrefersTable: true,
                hasCompactTabBar: false,
                dynamicTypeSize: .accessibility3
            ),
            .compact
        )
    }

    func testSingleRuntimeProjectionCacheHitsAndInvalidatesAcrossAllInputs() async throws {
        let appStore = makeIsolatedAppStore()
        let suiteName = "SingleRuntimeProjectionCache.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let store = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            sessionHistoryReadStateStore: SessionHistoryReadStateStore(defaults: defaults),
            clientFactory: { DelayedCreateSessionClient(projects: [], sessions: []) }
        )
        let project = makeProject(id: "cache-proj")
        let workspace = AgentWorkspace(project: project)
        store.projects = [project]
        store.recentWorkspaces = [workspace]

        let s1 = makeSession(
            id: "s-1",
            projectID: project.id,
            title: "第一条",
            status: "history",
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: Date(timeIntervalSince1970: 2_000)
        )
        let s2 = makeSession(
            id: "s-2",
            projectID: project.id,
            title: "第二条",
            status: "history",
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        store.sessions = [s1, s2]

        // 1. directoryScopedSessions 相同输入连续命中缓存
        let firstDir = store.directoryScopedSessions(workspaceID: project.id, runtimeProvider: "codex")
        let secondDir = store.directoryScopedSessions(workspaceID: project.id, runtimeProvider: "codex")
        XCTAssertEqual(firstDir.map(\.id), ["s-1", "s-2"])
        XCTAssertEqual(secondDir, firstDir)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.singleRuntimeDirectoryMissCount, 1)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.singleRuntimeDirectoryHitCount, 1)

        // 2. 原地修改 sessions（触发 Swift CoW）必须失效 sessionsRevision 并返回新标题
        store.sessions[0].title = "第一条-已更新"
        let updatedDir = store.directoryScopedSessions(workspaceID: project.id, runtimeProvider: "codex")
        XCTAssertEqual(updatedDir.first?.title, "第一条-已更新")
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.singleRuntimeDirectoryMissCount, 2)

        // 3. cachedSingleRuntimeProjection 缓存 reconciledSessions 与 visibleLimit 切片
        var pageState = WorkspaceRuntimeSessionPageState()
        pageState.replace(
            with: SessionsPage(sessions: [store.sessions[0]], nextCursor: "cursor-1", hasMore: true),
            canonicalSessionIDsBeforeLoad: [s1.id, s2.id]
        )
        let proj1 = store.cachedSingleRuntimeProjection(
            workspaceID: project.id,
            runtimeProvider: "codex",
            pageState: pageState,
            visibleLimit: 1
        )
        let proj2 = store.cachedSingleRuntimeProjection(
            workspaceID: project.id,
            runtimeProvider: "codex",
            pageState: pageState,
            visibleLimit: 1
        )
        XCTAssertEqual(proj1, proj2)
        XCTAssertEqual(proj1.visibleSessions.map(\.id), ["s-1"])
        XCTAssertTrue(proj1.canLoadMore)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.singleRuntimeReconciledMissCount, 1)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.singleRuntimeReconciledHitCount, 1)

        // 4. 分页游标 / append 变化必须失效缓存
        pageState.append(SessionsPage(sessions: [store.sessions[1]], nextCursor: nil, hasMore: false))
        let afterAppend = store.cachedSingleRuntimeProjection(
            workspaceID: project.id,
            runtimeProvider: "codex",
            pageState: pageState,
            visibleLimit: 1
        )
        XCTAssertEqual(afterAppend.reconciledSessions.map(\.id), ["s-1", "s-2"])
        XCTAssertEqual(afterAppend.visibleSessions.map(\.id), ["s-1"])
        XCTAssertTrue(afterAppend.canLoadMore)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.singleRuntimeReconciledMissCount, 2)

        // 5. visibleLimit 变化必须失效缓存
        let expanded = store.cachedSingleRuntimeProjection(
            workspaceID: project.id,
            runtimeProvider: "codex",
            pageState: pageState,
            visibleLimit: 2
        )
        XCTAssertEqual(expanded.visibleSessions.map(\.id), ["s-1", "s-2"])
        XCTAssertFalse(expanded.canLoadMore)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.singleRuntimeReconciledMissCount, 3)

        // 6. unreadHistorySessionIDs 变化必须失效缓存
        store.markHistorySessionUnread(s1.id)
        XCTAssertTrue(store.unreadHistorySessionIDs.contains(s1.id))
        _ = store.cachedSingleRuntimeProjection(
            workspaceID: project.id,
            runtimeProvider: "codex",
            pageState: pageState,
            visibleLimit: 2
        )
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.singleRuntimeReconciledMissCount, 4)

        // 7. hostScope 变化必须失效缓存
        let previousHostScope = appStore.activeHostScope
        _ = try await appStore.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "http://100.64.0.20:8787",
            token: "token-b",
            profileTarget: .newProfile(id: "host-b", displayName: "Host B"),
            installationID: "installation-b"
        ))
        XCTAssertNotEqual(appStore.activeHostScope, previousHostScope)
        _ = store.cachedSingleRuntimeProjection(
            workspaceID: project.id,
            runtimeProvider: "codex",
            pageState: pageState,
            visibleLimit: 2
        )
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.singleRuntimeReconciledMissCount, 5)

        // 8. knownSubagentOwnershipByCanonicalKey 命中缓存并在子会话归属更新后失效
        let hostScope = appStore.activeHostScope
        let ownership1 = store.knownSubagentOwnershipByCanonicalKey(hostScope: hostScope)
        let ownership2 = store.knownSubagentOwnershipByCanonicalKey(hostScope: hostScope)
        XCTAssertTrue(ownership1.isEmpty)
        XCTAssertEqual(ownership1, ownership2)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.subagentOwnershipMissCount, 1)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.subagentOwnershipHitCount, 1)

        store.sessions[1].parentThreadID = s1.id
        store.sessions[1].isSubagent = true
        let ownership3 = store.knownSubagentOwnershipByCanonicalKey(hostScope: hostScope)
        XCTAssertEqual(ownership3.count, 1)
        XCTAssertEqual(store.workspaceProjectionCacheMetrics.subagentOwnershipMissCount, 2)
        let dirAfterSubagent = store.directoryScopedSessions(workspaceID: project.id, runtimeProvider: "codex")
        XCTAssertEqual(dirAfterSubagent.map(\.id), ["s-1"], "子会话归属生效后必须从顶层列表过滤")
    }

    func testWorkspaceDetailGroupingCacheCovers12hBoundaryCalendarBucketPinnedAndUnread() {
        let cache = WorkspaceDetailGroupingCache()
        let baseDate = Date(timeIntervalSince1970: 1_785_105_600)
        var utcCalendar = Calendar(identifier: .gregorian)
        let utc = TimeZone(secondsFromGMT: 0)!
        utcCalendar.timeZone = utc

        let failedSession = makeSession(
            id: "failed-1",
            projectID: "proj-1",
            title: "失败会话",
            status: SessionStatus.failed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: baseDate
        )
        let freshRecent = makeSession(
            id: "recent-fresh",
            projectID: "proj-1",
            title: "较新会话",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: baseDate.addingTimeInterval(6 * 3_600)
        )
        let olderRecent = makeSession(
            id: "recent-older",
            projectID: "proj-1",
            title: "临界旧会话",
            status: SessionStatus.completed.rawValue,
            source: "codex",
            runtimeProvider: "codex",
            updatedAt: baseDate
        )
        let sessions = [failedSession, freshRecent, olderRecent]
        let beforeExpiry = baseDate.addingTimeInterval(11 * 3_600)

        let snap1 = cache.snapshot(
            recentSessions: sessions,
            pinnedSessionIDs: [],
            unreadHistorySessionIDs: [],
            attentionNow: beforeExpiry,
            boundaryNow: beforeExpiry,
            calendar: utcCalendar,
            timeZone: utc
        )
        XCTAssertEqual(snap1.sections.map(\.key), [.needsAttention, .recent])
        XCTAssertEqual(snap1.sectionCountsByGroup[.needsAttention], 1)
        XCTAssertEqual(snap1.sectionCountsByGroup[.recent], 2)
        XCTAssertNil(snap1.recentFirstStaleIndex)
        XCTAssertEqual(snap1.nextAttentionExpiry, baseDate.addingTimeInterval(12 * 3_600))
        XCTAssertEqual(cache.missCount, 1)
        XCTAssertEqual(cache.hitCount, 0)

        // 传入等价的新数组切片（模拟单运行时 Array(prefix)），同一时间窗内应直接命中缓存
        let slicedCopy = Array(sessions.prefix(3))
        let snap2 = cache.snapshot(
            recentSessions: slicedCopy,
            pinnedSessionIDs: [],
            unreadHistorySessionIDs: [],
            attentionNow: beforeExpiry.addingTimeInterval(60),
            boundaryNow: beforeExpiry.addingTimeInterval(60),
            calendar: utcCalendar,
            timeZone: utc
        )
        XCTAssertEqual(snap1.revision, snap2.revision)
        XCTAssertEqual(snap2.sections.map(\.key), [.needsAttention, .recent])
        XCTAssertEqual(cache.hitCount, 1)
        XCTAssertEqual(cache.missCount, 1)

        // 跨过 12h 失败到期与 12h 最近会话分界：缓存必须精准失效并重新分组
        let afterExpiry = baseDate.addingTimeInterval(12 * 3_600 + 1)
        let snap3 = cache.snapshot(
            recentSessions: sessions,
            pinnedSessionIDs: [],
            unreadHistorySessionIDs: [],
            attentionNow: afterExpiry,
            boundaryNow: afterExpiry,
            calendar: utcCalendar,
            timeZone: utc
        )
        XCTAssertNotEqual(snap2.revision, snap3.revision)
        XCTAssertEqual(snap3.sections.map(\.key), [.recent])
        XCTAssertEqual(snap3.sectionCountsByGroup[.recent], 3)
        XCTAssertNil(snap3.nextAttentionExpiry)
        XCTAssertNotNil(snap3.recentFirstStaleIndex, "跨过 12h 后旧会话应落到分界线下方")
        XCTAssertEqual(cache.missCount, 2)

        // 置顶全部旧会话后，12h 分界线应消失且缓存失效
        let snap4 = cache.snapshot(
            recentSessions: sessions,
            pinnedSessionIDs: [failedSession.id, olderRecent.id],
            unreadHistorySessionIDs: [],
            attentionNow: afterExpiry,
            boundaryNow: afterExpiry,
            calendar: utcCalendar,
            timeZone: utc
        )
        XCTAssertNotEqual(snap3.revision, snap4.revision)
        XCTAssertNil(snap4.recentFirstStaleIndex)
        XCTAssertEqual(cache.missCount, 3)

        // 未读集合变化必须失效缓存
        _ = cache.snapshot(
            recentSessions: sessions,
            pinnedSessionIDs: [failedSession.id, olderRecent.id],
            unreadHistorySessionIDs: [freshRecent.id],
            attentionNow: afterExpiry,
            boundaryNow: afterExpiry,
            calendar: utcCalendar,
            timeZone: utc
        )
        XCTAssertEqual(cache.missCount, 4)

        // 时区 / 日历桶变化必须失效缓存
        let shanghai = TimeZone(identifier: "Asia/Shanghai")!
        var shanghaiCalendar = Calendar(identifier: .gregorian)
        shanghaiCalendar.timeZone = shanghai
        _ = cache.snapshot(
            recentSessions: sessions,
            pinnedSessionIDs: [failedSession.id, olderRecent.id],
            unreadHistorySessionIDs: [freshRecent.id],
            attentionNow: afterExpiry,
            boundaryNow: afterExpiry,
            calendar: shanghaiCalendar,
            timeZone: shanghai
        )
        XCTAssertEqual(cache.missCount, 5)
    }
}

@MainActor
extension WorkspaceStripPresentationTests {
    func testAgyWorkspaceFailureWithAndWithoutSavedRows() async throws {
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore()
        )
        let suite = "WorkspaceAgyRecovery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        let now = Date()
        let saved = makeSession(
            id: "agy-example", projectID: "demo", title: "Review workspace changes",
            status: SessionStatus.completed.rawValue, source: "agy", runtimeProvider: "agy", updatedAt: now
        )
        let error = CodexAppServerConnectionError.outcomeUnknown(method: "initialize", id: .int(1), cause: "timeout")
        guard case .failed(let message) = workspaceSessionLoadFailureDisposition(error, runtimeProvider: "agy") else {
            return XCTFail("Antigravity handshake failures must be retryable")
        }
        for hasRows in [false, true] {
            var retries = 0
            let width: CGFloat = hasRows ? 744 : 390
            let height: CGFloat = 540
            let view = WorkspaceDetailView(
                statusLine: EmptyView(), showsStatusLine: false, showsInlineRuntimePicker: false,
                recentSessions: hasRows ? [saved] : [], unreadHistorySessionIDs: [], sessionLoadState: .failed(message),
                hasInitialSessionContent: hasRows, canLoadMoreSessions: false, browseScope: .constant(.single(.agy)),
                confirmedRuntimeProviders: ["agy", "claude"], onRetryUnavailable: { _ in false },
                currentDate: { now }, onRefreshSessions: { retries += 1 }, onLoadMoreSessions: {},
                onStartSession: { _ in }, onOpenSession: { _ in }
            )
            .environmentObject(store)
            .environmentObject(theme)
            .environment(\.accessibilityEnabled, true)
            .environment(\.compactWorkspaceWidth, width)
            .environment(\.workbenchHasCompactTabBar, width < 600)
            .environment(\.colorScheme, hasRows ? .dark : .light)
            .frame(width: width, height: height)
            let host = UIHostingController(rootView: view)
            host.safeAreaRegions = []
            window.frame = CGRect(x: 0, y: 0, width: width, height: height)
            window.rootViewController = host
            window.makeKeyAndVisible()
            func element(_ name: String) -> NSObject? {
                findAccessibilityElement(identifier: "workspace.\(name)", in: host.view)
            }
            let ready = await waitUntil(timeout: .seconds(4)) {
                window.layoutIfNeeded()
                host.view.layoutIfNeeded()
                return element("runtimeRetry")?.accessibilityFrame.isEmpty == false
                    && (!hasRows || element("session.agy-example")?.accessibilityFrame.isEmpty == false)
            }
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = hasRows ? "workspace-agy-saved" : "workspace-agy-empty"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertTrue(ready)
            let retry = try XCTUnwrap(element("runtimeRetry"))
            XCTAssertEqual(retry.accessibilityLabel, L10n.text("ui.reload"))
            if hasRows {
                let firstRow = try XCTUnwrap(element("session.agy-example"))
                XCTAssertLessThanOrEqual(retry.accessibilityFrame.maxY, firstRow.accessibilityFrame.minY)
            }
            XCTAssertTrue(retry.accessibilityActivate())
            let invoked = await waitUntil(timeout: .seconds(1)) { retries == 1 }
            XCTAssertTrue(invoked)
        }
    }

    func testTabletDirectoryScopeAndContinuousRecentSessions() async throws {
        let now = Date(timeIntervalSince1970: 1_785_105_600)
        let sessions = [("整理项目笔记", 2), ("检查界面布局", 14), ("更新工作区设置", 16)].map { title, hours in
            makeSession(
                id: "recent-\(hours)", projectID: "demo", title: title,
                status: SessionStatus.completed.rawValue, source: "codex", runtimeProvider: "codex",
                updatedAt: now.addingTimeInterval(-Double(hours) * 3600)
            )
        }
        XCTAssertEqual(WorkspaceSessionAgeBoundary.firstStaleIndex(in: sessions, now: now), 1)
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore()
        )
        let suite = "WorkspaceScopeLayout.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        for (width, type) in [(CGFloat(850), DynamicTypeSize.large), (320, .accessibility3)] {
            let height: CGFloat = type.isAccessibilitySize ? 640 : 360
            let inlinePicker = WorkspaceStripLayout.usesInlineRuntimePicker(
                viewportWidth: width,
                hasBottomTabBar: false, dynamicTypeSize: type
            )
            let view = WorkspaceDetailView(
                statusLine: EmptyView(), showsStatusLine: false, showsInlineRuntimePicker: inlinePicker,
                recentSessions: sessions, unreadHistorySessionIDs: [], sessionLoadState: .loaded,
                hasInitialSessionContent: true, canLoadMoreSessions: false, browseScope: .constant(.single(.codex)),
                confirmedRuntimeProviders: ["codex"], onRetryUnavailable: { _ in false },
                currentDate: { now }, onRefreshSessions: {}, onLoadMoreSessions: {},
                onStartSession: { _ in }, onOpenSession: { _ in }
            )
            .environmentObject(store)
            .environmentObject(theme)
            .environment(\.workbenchHasCompactTabBar, width < 600)
            .environment(\.compactWorkspaceWidth, width)
            .environment(\.workspaceOpenAllSessions, {})
            .environment(\.accessibilityEnabled, true)
            .environment(\.dynamicTypeSize, type)
            .environment(\.colorScheme, .dark)
            .frame(width: width, height: height)
            let host = UIHostingController(rootView: view)
            host.safeAreaRegions = []
            window.frame = CGRect(x: 0, y: 0, width: width, height: height)
            window.rootViewController = host
            window.makeKeyAndVisible()

            func frame(_ id: String) -> CGRect? {
                findAccessibilityElement(identifier: "workspace.\(id)", in: host.view)?.accessibilityFrame
            }
            let ready = await waitUntil(timeout: .seconds(4)) {
                window.layoutIfNeeded()
                host.view.layoutIfNeeded()
                return frame("session.recent-16")?.isEmpty == false
            }
            XCTAssertTrue(ready)
            let scope = try XCTUnwrap(frame("currentDirectorySessions"))
            let link = try XCTUnwrap(frame("viewAllSessions"))
            let first = try XCTUnwrap(frame("session.recent-2"))
            XCTAssertGreaterThanOrEqual(link.height, 44)
            XCTAssertLessThanOrEqual(link.maxY, first.minY)
            if type.isAccessibilitySize {
                XCTAssertGreaterThanOrEqual(link.minY, scope.maxY)
                XCTAssertEqual(link.minX, scope.minX, accuracy: 1)
            } else {
                XCTAssertEqual(scope.midY, link.midY, accuracy: 1)
                XCTAssertLessThan(scope.maxX, link.minX)
                XCTAssertEqual(scope.minX, first.minX + SessionIndexRowDensity.table.horizontalPadding, accuracy: 1)
                let second = try XCTUnwrap(frame("session.recent-14"))
                let third = try XCTUnwrap(frame("session.recent-16"))
                XCTAssertEqual(second.minY - first.maxY, third.minY - second.maxY, accuracy: 1)
            }
            let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = "workspace-scope-\(Int(width))"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}

// 工作区顶部筛选器与新建按钮的可用宽度。
extension WorkspaceStripPresentationTests {
    func testBottomTabBarAlwaysKeepsRuntimeMenuAndInlineNewSessionEntry() {
        XCTAssertFalse(
            WorkspaceStripLayout.usesInlineRuntimePicker(
                viewportWidth: 1_200,
                hasBottomTabBar: true
            )
        )
    }

    func testInlineRuntimeThresholdUsesContentWidthAfterHorizontalPadding() {
        let thresholdViewportWidth = WorkspaceStripLayout.inlineRuntimePickerMinimumWidth
            + WorkspaceStripLayout.horizontalPadding * 2

        XCTAssertFalse(
            WorkspaceStripLayout.usesInlineRuntimePicker(
                viewportWidth: thresholdViewportWidth - 1,
                hasBottomTabBar: false
            )
        )
        XCTAssertTrue(
            WorkspaceStripLayout.usesInlineRuntimePicker(
                viewportWidth: thresholdViewportWidth,
                hasBottomTabBar: false
            )
        )
    }

    func testInlineRuntimeThresholdFollowsSharedContentPadding() {
        let contentPadding: CGFloat = 40
        let threshold = WorkspaceStripLayout.inlineRuntimePickerMinimumWidth + contentPadding * 2

        XCTAssertEqual(
            WorkspaceStripLayout.minimumContentWidth(viewportWidth: threshold, contentPadding: contentPadding),
            WorkspaceStripLayout.inlineRuntimePickerMinimumWidth
        )
        XCTAssertFalse(WorkspaceStripLayout.usesInlineRuntimePicker(
            viewportWidth: threshold - 1,
            hasBottomTabBar: false,
            contentPadding: contentPadding
        ))
        XCTAssertTrue(WorkspaceStripLayout.usesInlineRuntimePicker(
            viewportWidth: threshold,
            hasBottomTabBar: false,
            contentPadding: contentPadding
        ))
    }

    func testInlineRuntimePickerUsesFullWidthWithoutReservingADeviceButton() {
        // 额外启用一个 Runtime 后，刚好够用的宽度也能容纳筛选器。
        let threshold = WorkspaceStripLayout.inlineRuntimePickerMinimumWidth(enabledRuntimeCount: 3)
            + WorkspaceStripLayout.horizontalPadding * 2
        XCTAssertTrue(WorkspaceStripLayout.usesInlineRuntimePicker(
            viewportWidth: threshold,
            hasBottomTabBar: false,
            enabledRuntimeCount: 3
        ))
        XCTAssertFalse(WorkspaceStripLayout.usesInlineRuntimePicker(
            viewportWidth: threshold - 1,
            hasBottomTabBar: false,
            enabledRuntimeCount: 3
        ))
    }
}
