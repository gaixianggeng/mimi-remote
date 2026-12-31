import XCTest
import SwiftUI
@testable import MimiRemote

@MainActor
final class SessionLibraryScopeTests: XCTestCase, HostedAccessibilityQuerying {
    func testOpenedLibraryProjectionAcrossManyDirectories() {
        let projects = (0..<12).map { makeProject(id: "scope-\($0)") }
        let workspaces = projects.map { AgentWorkspace(project: $0) }
        let store = makeStore(workspace: workspaces[0], sessions: [])
        store.recentWorkspaces = workspaces
        var rows = [AgentSession]()
        for workspace in workspaces {
            for runtime in ["codex", "claude"] {
                let page = (0..<30).map { index in
                    let id = "\(workspace.id)-\(runtime)-\(index)"
                    return disambiguationSession(
                        id: id, project: projects[0], dir: "/alias/\(id)", title: id, runtime: runtime
                    )
                }
                rows.append(contentsOf: page)
                store.recordWorkspaceDirectorySessionPage(page, in: workspace, runtimeProvider: runtime, replacing: true)
            }
        }
        // 两个目录都报告同一会话时，最近的工作区优先。
        store.recordWorkspaceDirectorySessionPage([rows[0]], in: workspaces[1], runtimeProvider: "codex", replacing: false)
        let missing = session("unconfirmed", project: projects[0], dir: projects[0].path)
        let local = session("local", project: projects[1], dir: projects[1].path)
        store.controlledGlobalSessionIDs = Set(rows.map(\.id) + [missing.id])
        store.sessions = rows + [missing, local]

        var samples = [TimeInterval]()
        for _ in 0..<7 {
            store.recentWorkspaces.reverse()
            let library = store.sessionLibrarySessions
            let start = ProcessInfo.processInfo.systemUptime
            let actual = store.openedWorkspaceSessionLibrarySessions
            samples.append(ProcessInfo.processInfo.systemUptime - start)
            XCTAssertEqual(actual.count, rows.count + 1)
            XCTAssertEqual(actual, library.compactMap(store.sessionAlignedToOpenedWorkspace))
            XCTAssertFalse(actual.contains { $0.id == missing.id })
            XCTAssertEqual(actual.first { $0.id == local.id }?.projectID, local.projectID)
            XCTAssertEqual(actual.first { $0.id == rows[0].id }?.dir, rows[0].dir)
        }
        print("opened-library 12x2x30 median_ms=\(samples.sorted()[3] * 1000)")
    }

    func testSmallOpenedLibraryChecksRuntimeAndCurrentDirectory() {
        let project = makeProject(id: "scope")
        let workspace = AgentWorkspace(project: project)
        let first = session("first", project: project, dir: project.path)
        let second = session("second", project: project, dir: project.path)
        let store = makeStore(workspace: workspace, sessions: [first, second])
        let other = disambiguationSession(id: first.id, project: project, title: "other", runtime: "claude")
        store.recordWorkspaceDirectorySessionPage([other], in: workspace, runtimeProvider: "claude", replacing: true)
        store.recordWorkspaceDirectorySessionPage([second], in: workspace, runtimeProvider: "codex", replacing: true)
        XCTAssertEqual(store.openedWorkspaceSessionLibrarySessions.map(\.id), [second.id])

        let moved = AgentProject(id: project.id, name: project.name, path: "/changed")
        store.recentWorkspaces = [AgentWorkspace(project: moved)]
        XCTAssertTrue(store.openedWorkspaceSessionLibrarySessions.isEmpty)
    }

    func testAllScopeIncludesGlobalWorktreesWithoutDirectoryConfirmation() {
        let project = makeProject(id: "cli-scope")
        let workspace = AgentWorkspace(project: project)
        let root = session("root", project: project, dir: project.path)
        let worktree = session("worktree", project: project, dir: "/test/worktrees/feature")
        let store = makeStore(workspace: workspace, sessions: [root, worktree])
        store.recordWorkspaceDirectorySessionPage([root], in: workspace, runtimeProvider: "codex", replacing: true)

        XCTAssertEqual(Set(store.sessionLibrarySessions(workspaceID: "all").map(\.id)), [root.id, worktree.id])
        XCTAssertEqual(store.sessionLibrarySessions(workspaceID: workspace.id).map(\.id), [root.id])
        XCTAssertEqual(store.directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: "codex").map(\.id), [root.id])
        let visibleWorktree = store.sessionLibrarySessions(workspaceID: "all").first { $0.id == worktree.id }
        XCTAssertEqual(visibleWorktree?.projectID, project.id)
        XCTAssertEqual(visibleWorktree?.dir, worktree.dir, "全部会话只能改变显示范围，不能把执行目录改成主目录")
    }

    func testGlobalSessionRemainsInAllScopeWithoutOpenedWorkspace() {
        let project = makeProject(id: "cli-unopened")
        let worktree = session("unopened-worktree", project: project, dir: "/test/worktrees/unopened")
        let store = makeStore(workspace: AgentWorkspace(project: project), sessions: [worktree])
        store.recentWorkspaces = []

        XCTAssertEqual(store.sessionLibrarySessions(workspaceID: "all").map(\.id), [worktree.id])
        XCTAssertTrue(store.sessionLibrarySessions(workspaceID: project.id).isEmpty)
        XCTAssertEqual(store.sessionsByID[worktree.id]?.dir, worktree.dir)
    }

    func testWorkspaceProjectionChecksDirectoryEvidenceBeforeDiscardingOtherProjects() {
        let project = makeProject(id: "target")
        let other = makeProject(id: "other")
        let workspace = AgentWorkspace(project: project)
        let confirmed = session("confirmed", project: other, dir: project.path)
        let unconfirmed = session("unconfirmed", project: project, dir: project.path)
        let unrelated = session("unrelated", project: other, dir: other.path)
        let local = session("local", project: project, dir: project.path)
        let store = makeStore(workspace: workspace, sessions: [confirmed, unconfirmed, unrelated, local])
        store.controlledGlobalSessionIDs = [confirmed.id, unconfirmed.id]
        store.recordWorkspaceDirectorySessionPage([confirmed], in: workspace, runtimeProvider: "codex", replacing: true)

        func assertVisible(_ expected: Set<SessionID>) {
            let single = store.cachedSingleRuntimeProjection(
                workspaceID: project.id, runtimeProvider: "codex", pageState: nil, visibleLimit: 20
            )
            let merged = store.directoryScopedSessionsUnsorted(
                workspaceID: project.id, runtimeProviders: ["codex", "claude"]
            )
            XCTAssertEqual(Set(single.visibleSessions.map(\.id)), expected)
            XCTAssertEqual(Set(merged.map(\.id)), expected)
        }
        assertVisible([confirmed.id, local.id])
        store.recordWorkspaceDirectorySessionPage([], in: workspace, runtimeProvider: "codex", replacing: true)
        assertVisible([local.id])
    }

    func testAllScopeKeepsSearchAndHiddenSessionRules() {
        let project = makeProject(id: "cli-search")
        let worktree = session("searchable-worktree", project: project, dir: "/test/worktrees/searchable")
        let hidden = session("hidden-worktree", project: project, dir: "/test/worktrees/hidden")
        let store = makeStore(workspace: AgentWorkspace(project: project), sessions: [worktree, hidden])
        store.archivedSessionIDs.insert(hidden.id)
        store.sessionSearchQuery = "searchable"

        XCTAssertEqual(store.sessionLibrarySessions(workspaceID: "all").map(\.id), [worktree.id])
        XCTAssertTrue(store.sessionLibrarySessions(workspaceID: project.id).isEmpty)
        store.sessionSearchQuery = ""
        XCTAssertEqual(store.sessionLibrarySessions(workspaceID: "all").map(\.id), [worktree.id])
    }

    func testViewAllRequestIsConsumedBeforeListIsRecreated() async throws {
        let project = makeProject(id: "cli-request")
        let appStore = makeIsolatedAppStore()
        let store = makeStore(workspace: AgentWorkspace(project: project), sessions: [], appStore: appStore)
        let suite = "SessionLibraryScopeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let themeStore = ThemeStore(defaults: defaults)
        let appearanceStore = WorkspaceAppearanceStore(defaults: defaults)
        var requestID: UUID? = UUID()
        var consumptionCount = 0
        let request = Binding<UUID?>(get: { requestID }, set: {
            consumptionCount += 1
            requestID = $0
        })
        func list() -> some View {
            NavigationStack {
                SessionListView(allSessionsRequestID: request)
            }
            .environmentObject(appStore)
            .environmentObject(store)
            .environmentObject(themeStore)
            .environmentObject(appearanceStore)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 1024, height: 1366)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        store.sessionSearchQuery = "old filter"
        window.rootViewController = UIHostingController(rootView: list())
        window.makeKeyAndVisible()
        for _ in 0..<100 where requestID != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(requestID, "查看全部的导航请求必须一次性消费")
        XCTAssertEqual(store.sessionSearchQuery, "")

        // 模拟宽屏从详情返回：先卸载旧页面，再重新挂载，避免窗口转场重叠。
        window.rootViewController = nil
        try await Task.sleep(for: .milliseconds(100))
        store.sessionSearchQuery = "keep this search"
        window.rootViewController = UIHostingController(rootView: list())
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(consumptionCount, 1, "重建不能重复消费已完成的请求")
        XCTAssertEqual(store.sessionSearchQuery, "keep this search")
    }

    func testDisambiguationSubtitlesRemainEmptyWhenTitlesAreUniqueOrWideIPadRow() {
        let projectA = AgentProject(id: "proj-a", name: "app", path: "/work/app")
        let projectB = AgentProject(id: "proj-b", name: "web", path: "/work/web")
        let distinct = [
            disambiguationSession(id: "a", project: projectA, title: "修复导航", runtime: "codex"),
            disambiguationSession(id: "b", project: projectB, title: "补充单测", runtime: "claude")
        ]
        XCTAssertTrue(
            SessionListPresentation.sessionLibraryDisambiguationSubtitles(
                visibleSessions: distinct,
                selectedWorkspaceID: "all",
                usesWideIPadRow: false
            ).isEmpty
        )

        let duplicate = [
            disambiguationSession(id: "a", project: projectA, title: "修复导航", runtime: "codex"),
            disambiguationSession(id: "b", project: projectB, title: "修复导航", runtime: "claude")
        ]
        XCTAssertTrue(
            SessionListPresentation.sessionLibraryDisambiguationSubtitles(
                visibleSessions: duplicate,
                selectedWorkspaceID: "all",
                usesWideIPadRow: true
            ).isEmpty,
            "iPad 宽列已有普通摘要与项目右轨，不应生成紧凑消歧副标题"
        )
    }

    func testDisambiguationSubtitlesCrossWorkspaceShowsProjectAndAssistantWithEmptyProjectFallback() {
        let projectA = AgentProject(id: "proj-a", name: " mimi-remote ", path: "/work/mimi-remote")
        let projectB = AgentProject(id: "proj-b", name: "poster-studio", path: "/work/poster-studio")
        let unnamedProject = AgentProject(id: "proj-empty", name: "   ", path: "")

        let codex = L10n.text("ui.runtime_default")
        let claude = L10n.text("ui.runtime_optional")

        let a = disambiguationSession(id: "a", project: projectA, title: "发布检查", runtime: "codex")
        let b = disambiguationSession(id: "b", project: projectB, title: "发布检查", runtime: "claude")
        let c = disambiguationSession(id: "c", project: unnamedProject, title: "发布检查", runtime: "agy")
        let unique = disambiguationSession(id: "unique", project: projectA, title: "独立标题", runtime: "codex")

        let subtitles = SessionListPresentation.sessionLibraryDisambiguationSubtitles(
            visibleSessions: [a, b, c, unique],
            selectedWorkspaceID: "all",
            usesWideIPadRow: false
        )
        XCTAssertEqual(subtitles[a.id], "mimi-remote · \(codex)")
        XCTAssertEqual(subtitles[b.id], "poster-studio · \(claude)")
        XCTAssertEqual(subtitles[c.id], "Antigravity")
        XCTAssertNil(subtitles[unique.id], "非同名会话必须保持干净单行")
    }

    func testDisambiguationSubtitlesUsesPathSuffixWhenCrossProjectNamesCollide() {
        let workProject = AgentProject(id: "work-app", name: "app", path: "/tmp/work/app")
        let personalProject = AgentProject(id: "personal-app", name: "app", path: "/tmp/personal/app")
        let workspaces = [
            AgentWorkspace(project: workProject),
            AgentWorkspace(project: personalProject)
        ]
        let codex = L10n.text("ui.runtime_default")

        let a = disambiguationSession(id: "a", project: workProject, title: "重构构建", runtime: "codex")
        let b = disambiguationSession(id: "b", project: personalProject, title: "重构构建", runtime: "codex")

        let subtitles = SessionListPresentation.sessionLibraryDisambiguationSubtitles(
            visibleSessions: [a, b],
            workspaces: workspaces,
            selectedWorkspaceID: "all",
            usesWideIPadRow: false
        )
        XCTAssertEqual(subtitles[a.id], "work/app · \(codex)")
        XCTAssertEqual(subtitles[b.id], "personal/app · \(codex)")
    }

    func testDisambiguationSubtitlesSameProjectOrFilteredWorkspaceShowsAssistantOnly() {
        let project = AgentProject(id: "proj-a", name: "mimi-remote", path: "/work/mimi-remote")
        let codex = L10n.text("ui.runtime_default")
        let claude = L10n.text("ui.runtime_optional")

        let a = disambiguationSession(id: "a", project: project, title: "排查崩溃", runtime: "codex")
        let b = disambiguationSession(id: "b", project: project, title: "排查崩溃", runtime: "claude")

        for workspaceFilter in ["all", project.id] {
            let subtitles = SessionListPresentation.sessionLibraryDisambiguationSubtitles(
                visibleSessions: [a, b],
                selectedWorkspaceID: workspaceFilter,
                usesWideIPadRow: false
            )
            XCTAssertEqual(subtitles[a.id], codex, "filter=\(workspaceFilter)")
            XCTAssertEqual(subtitles[b.id], claude, "filter=\(workspaceFilter)")
        }
    }

    func testDisambiguationSubtitlesSameProjectAndAssistantUsesBranchDirectoryOrStaysSilent() {
        let project = AgentProject(id: "proj-a", name: "mimi-remote", path: "/work/mimi-remote")

        // 1. 分支不同 -> 显示分支名
        let onMain = disambiguationSession(
            id: "branch-main", project: project, title: "修复布局", runtime: "codex", branch: "main"
        )
        let onFeature = disambiguationSession(
            id: "branch-feat", project: project, title: "修复布局", runtime: "codex", branch: "fix/session-list"
        )
        XCTAssertEqual(
            SessionListPresentation.sessionLibraryDisambiguationSubtitles(
                visibleSessions: [onMain, onFeature],
                selectedWorkspaceID: "all",
                usesWideIPadRow: false
            ),
            [onMain.id: "main", onFeature.id: "fix/session-list"]
        )

        // 2. 无分支但 worktree 目录末段不同 -> 显示目录末段
        let mainWT = disambiguationSession(
            id: "dir-main", project: project, dir: "/work/mimi-remote", title: "修复布局", runtime: "codex"
        )
        let fixWT = disambiguationSession(
            id: "dir-fix", project: project, dir: "/work/mimi-remote-wt2", title: "修复布局", runtime: "codex"
        )
        XCTAssertEqual(
            SessionListPresentation.sessionLibraryDisambiguationSubtitles(
                visibleSessions: [mainWT, fixWT],
                selectedWorkspaceID: "all",
                usesWideIPadRow: false
            ),
            [mainWT.id: "mimi-remote", fixWT.id: "mimi-remote-wt2"]
        )

        // 3. 项目、助手、分支与目录完全相同 -> 不产生无信息重复
        let identicalA = disambiguationSession(
            id: "same-a", project: project, dir: "/work/mimi-remote", title: "修复布局", runtime: "codex", branch: "main"
        )
        let identicalB = disambiguationSession(
            id: "same-b", project: project, dir: "/work/mimi-remote", title: "修复布局", runtime: "codex", branch: "main"
        )
        XCTAssertTrue(
            SessionListPresentation.sessionLibraryDisambiguationSubtitles(
                visibleSessions: [identicalA, identicalB],
                selectedWorkspaceID: "all",
                usesWideIPadRow: false
            ).isEmpty
        )
    }

    func testDisambiguationSubtitlesNormalizesTitleDisplayTextAndDeduplicatesSameSession() {
        let projectA = AgentProject(id: "proj-a", name: "app", path: "/work/app")
        let projectB = AgentProject(id: "proj-b", name: "web", path: "/work/web")
        let codex = L10n.text("ui.runtime_default")
        let claude = L10n.text("ui.runtime_optional")

        let markdownTitle = disambiguationSession(
            id: "md", project: projectA, title: "## **Fix**\nbuild", runtime: "codex"
        )
        let plainTitle = disambiguationSession(
            id: "plain", project: projectB, title: "Fix build", runtime: "claude"
        )
        // 同一条会话在输入里重复出现不能自冲突。
        XCTAssertTrue(
            SessionListPresentation.sessionLibraryDisambiguationSubtitles(
                visibleSessions: [markdownTitle, markdownTitle],
                selectedWorkspaceID: "all",
                usesWideIPadRow: false
            ).isEmpty
        )
        let subtitles = SessionListPresentation.sessionLibraryDisambiguationSubtitles(
            visibleSessions: [markdownTitle, plainTitle],
            selectedWorkspaceID: "all",
            usesWideIPadRow: false
        )
        XCTAssertEqual(subtitles[markdownTitle.id], "app · \(codex)")
        XCTAssertEqual(subtitles[plainTitle.id], "web · \(claude)")
    }

    func testCompactRowDisambiguationSubtitleRespectsSearchSnippetAndWideProjectRail() throws {
        let suite = "SessionLibraryScopeTests.DisambiguationRow.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let themeStore = ThemeStore(defaults: defaults)
        let project = AgentProject(id: "proj-a", name: "mimi-remote", path: "/work/mimi-remote")
        let session = disambiguationSession(id: "row-1", project: project, title: "修复构建", runtime: "codex")
        let fixedNow = Date(timeIntervalSince1970: 1_785_110_400)

        func render(
            density: SessionIndexRowDensity,
            width: CGFloat,
            searchSnippet: String? = nil,
            projectIdentity: String? = nil,
            disambiguationSubtitle: String? = nil,
            showsSessionPreview: Bool = false
        ) throws -> Data {
            let row = SessionIndexRow(
                session: session,
                foregroundActivity: nil,
                isSelected: false,
                isPinned: false,
                isArchived: false,
                reminder: nil,
                isObserving: true,
                isUnread: true,
                density: density,
                searchSnippet: searchSnippet,
                projectIdentity: projectIdentity,
                disambiguationSubtitle: disambiguationSubtitle,
                leadingSlot: .runtimeIcon,
                showsSessionPreview: showsSessionPreview,
                currentDate: { fixedNow }
            )
            .environmentObject(themeStore)
            .environment(\.colorScheme, .light)
            .environment(\.timeZone, TimeZone(secondsFromGMT: 0)!)
            .frame(width: width)
            let image = try XCTUnwrap(ImageRenderer(content: row).uiImage)
            return try XCTUnwrap(image.pngData())
        }

        // 1. 紧凑行传入消歧副标题时确实渲染差异内容；空白副标题与 nil 一致。
        let cleanCompact = try render(density: .compact, width: 375)
        let blankSubtitle = try render(density: .compact, width: 375, disambiguationSubtitle: "   ")
        let disambiguated = try render(density: .compact, width: 375, disambiguationSubtitle: "mimi-remote · Codex")
        XCTAssertEqual(blankSubtitle, cleanCompact)
        XCTAssertNotEqual(disambiguated, cleanCompact)

        // 2. 搜索命中片段存在时优先展示 searchSnippet，不与消歧副标题互相打架。
        let snippetOnly = try render(density: .compact, width: 375, searchSnippet: "命中片段内容")
        let snippetAndSubtitle = try render(
            density: .compact, width: 375, searchSnippet: "命中片段内容", disambiguationSubtitle: "mimi-remote · Codex"
        )
        XCTAssertEqual(snippetAndSubtitle, snippetOnly)

        // 3. iPad 宽列右轨存在时保持原有右轨布局，不受消歧副标题干扰。
        let wideRailOnly = try render(
            density: .table, width: 744, projectIdentity: "mimi-remote", showsSessionPreview: true
        )
        let wideRailWithSubtitle = try render(
            density: .table, width: 744, projectIdentity: "mimi-remote",
            disambiguationSubtitle: "mimi-remote · Codex", showsSessionPreview: true
        )
        XCTAssertEqual(wideRailWithSubtitle, wideRailOnly)
    }

    func testWideMenuRoutesWorkspaceChangesToShellAndRestoresAll() {
        let first = makeProject(id: "wide-first")
        let second = makeProject(id: "wide-second")
        var selections = [String]()
        let all = makeWideContext(project: nil) { selections.append($0) }
        SessionListView(wideContext: all).selectWorkspaceFilter(first.id)
        let selected = makeWideContext(project: first) { selections.append($0) }
        let list = SessionListView(wideContext: selected)
        list.selectWorkspaceFilter(second.id)
        list.selectWorkspaceFilter("all")
        XCTAssertEqual(selections, [first.id, second.id, "all"])
    }

    func testWideWorkspaceFiltersEnabledRuntimesAndInvalidatesProjectionWithoutChangingGlobalScope() {
        let first = makeProject(id: "wide-a")
        let second = makeProject(id: "wide-b")
        let codex = session("a-codex", project: first, dir: first.path)
        let claude = disambiguationSession(id: "a-claude", project: first, title: "Claude", runtime: "claude")
        let agy = disambiguationSession(id: "a-agy", project: first, title: "Agy", runtime: "agy")
        let other = session("b-codex", project: second, dir: second.path)
        let store = makeStore(workspace: AgentWorkspace(project: first), sessions: [codex, claude, agy, other])
        store.recentWorkspaces.append(AgentWorkspace(project: second))
        store.controlledGlobalSessionIDs = []
        let cache = SessionListProjectionCache()
        func snapshot(_ context: WideSessionListContext) -> SessionListProjectionSnapshot {
            cache.snapshot(
                sessionStore: store,
                selectedWorkspaceID: context.selectedWorkspaceID,
                selectedStatus: .all,
                runtimeFilter: context.browseScope.wrappedValue,
                directoryRuntimes: context.directoryRuntimes,
                usesWideIPadRow: true,
                visibleSessionID: nil,
                coordinatorMembership: nil,
                now: Date(timeIntervalSince1970: 100),
                calendar: .current
            )
        }
        let all = makeWideContext(project: nil, enabled: [.codex])
        XCTAssertNil(all.directoryKey(hostScope: store.appStore.activeHostScope))
        XCTAssertEqual(Set(snapshot(all).visibleSessions.map(\.id)), [codex.id, claude.id, agy.id, other.id])
        let merged = snapshot(makeWideContext(project: first))
        XCTAssertEqual(Set(merged.visibleSessions.map(\.id)), [codex.id, claude.id])
        let restricted = snapshot(makeWideContext(project: first, enabled: [.codex]))
        XCTAssertEqual(restricted.visibleSessions.map(\.id), [codex.id])
        XCTAssertNotEqual(merged.lifecycleInput.context, restricted.lifecycleInput.context)
        let scope = WorkspaceRuntimeSelectionState().resolvedBrowseScope(
            preferredRuntime: .claude,
            defaultShowAllRuntimes: false,
            availableRuntimeProviders: ["codex", "claude"],
            enabledRuntimes: [.codex, .claude]
        )
        let preferred = makeWideContext(project: first, scope: scope)
        XCTAssertEqual(preferred.directoryKey(hostScope: store.appStore.activeHostScope)?.enabledRuntimes, [.claude])
        XCTAssertEqual(snapshot(preferred).visibleSessions.map(\.id), [claude.id])
        XCTAssertEqual(snapshot(makeWideContext(project: second)).visibleSessions.map(\.id), [other.id])
    }

    private func wideDirectoryFixture(olderStatus: SessionStatus = .history) throws -> (
        project: AgentProject, first: [AgentSession], older: AgentSession, client: MockSessionStoreClient,
        store: SessionStore, key: WorkspaceMergedPresentationKey, pages: WideWorkspaceSessionPages
    ) {
        let project = makeProject(id: "wide-directory")
        let first = (0..<SessionStore.initialSessionPageLimit).map {
            session("first-\($0)", project: project, dir: project.path)
        }
        var older = session("older", project: project, dir: project.path)
        older.status = olderStatus.rawValue
        let client = MockSessionStoreClient(
            projects: [project],
            sessions: [],
            workspacePages: [project.id: SessionsPage(sessions: first, nextCursor: "older", hasMore: true)],
            cursorPages: ["older": SessionsPage(sessions: [older])],
            controlledGlobalSessionsHandler: { _, _ in SessionsPage(sessions: first + [older]) }
        )
        let store = SessionStore(
            appStore: makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { client }
        )
        store.projects = [project]
        store.recentWorkspaces = [AgentWorkspace(project: project)]
        store.sidebarProjects = [project]
        store.availableRuntimeProviders = ["codex", "claude"]
        let context = makeWideContext(project: project, scope: .single(.codex))
        let key = try XCTUnwrap(context.directoryKey(hostScope: store.appStore.activeHostScope))
        let pages = WideWorkspaceSessionPages()
        return (project, first, older, client, store, key, pages)
    }

    func testWideWorkspaceHostRetryReplacesDirectoryFailureWithoutHidingLoadMore() async throws {
        let app = makeIsolatedAppStore()
        let profileID = UUID().uuidString
        _ = try await app.commitConnectionSettings(PreparedConnectionSettings(
            endpoint: "https://wide-retry.invalid", token: UUID().uuidString,
            profileTarget: .newProfile(id: profileID, displayName: "Wide"),
            installationID: "wide-retry"
        ))
        let project = makeProject(id: "wide-retry")
        let row = session("wide-row", project: project, dir: project.path)
        // 首屏会重新探测通道。两路均已启用，目录请求超时不能变成主机未启用 Claude。
        let client = MockSessionStoreClient(
            projects: [project], sessions: [], runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        // 一路首屏成功，自动补页中断后仍有游标。另一路目录超时，保留独立重载入口。
        client.workspacePageHandler = { [weak client] _, runtime in
            guard runtime == "codex" else { throw URLError(.timedOut) }
            if client?.requestedWorkspaceCursors.contains("older") == true { throw CancellationError() }
            return SessionsPage(sessions: [row], nextCursor: "older", hasMore: true)
        }
        let suite = "WideListRecovery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults), clientFactory: { client }
        )
        store.projects = [project]
        store.recentWorkspaces = [AgentWorkspace(project: project)]
        store.sidebarProjects = [project]
        store.availableRuntimeProviders = ["codex", "claude"]
        store.lastSessionLibraryIndexRefreshAt = store.sessionListNow()
        let context = makeWideContext(project: project)
        let root = NavigationStack {
            SessionListView(prefersTableDensity: true, wideContext: context)
        }
        .defaultAppStorage(defaults)
        .environmentObject(app)
        .environmentObject(store)
        .environmentObject(ThemeStore(defaults: defaults))
        .environmentObject(store.workspaceAppearanceStore)
        .environment(\.accessibilityEnabled, true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: root)
        window.frame = CGRect(x: 0, y: 0, width: 1024, height: 900)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }

        func visibleCells(in view: UIView) -> [UICollectionViewCell] {
            guard !view.isHidden, view.alpha > 0.01 else { return [] }
            if let collection = view as? UICollectionView {
                return collection.visibleCells.filter { !$0.isHidden && $0.alpha > 0.01 }
            }
            return view.subviews.flatMap { visibleCells(in: $0) }
        }
        func check(hostRetry: Bool, line: UInt = #line) async {
            var observed = ""
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            repeat {
                window.layoutIfNeeded()
                let cells = visibleCells(in: host.view)
                func shows(_ id: String) -> Bool {
                    cells.contains { self.findAccessibilityElement(identifier: id, in: $0) != nil }
                }
                let reload = cells.contains { cell in
                    self.findAccessibilityElement(in: cell) {
                        $0.accessibilityLabel == L10n.text("ui.reload") && $0.accessibilityTraits.contains(.button)
                    } != nil
                }
                let retry = shows("sessions.banner.retry")
                let more = shows("workspace.sessions.loadMore")
                let visible = shows("sessions.row.\(row.id)")
                observed = "row=\(visible) retry=\(retry) reload=\(reload) more=\(more)"
                if visible && more && retry == hostRetry && reload != hostRetry { return }
                try? await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            XCTFail(observed, line: line)
        }

        await check(hostRetry: false)
        XCTAssertTrue(client.requestedWorkspaceRuntimes.contains("claude"))
        XCTAssertTrue(client.requestedWorkspaceCursors.contains("older"))
        app.connectionStatus = .failed(URLError(.timedOut).localizedDescription)
        await check(hostRetry: true)
        app.connectionStatus = .connected("LAN")
        await check(hostRetry: false)
        store.applyNetworkReachabilityStatus(.init(sequence: 1, status: .unsatisfied))
        await check(hostRetry: true)
    }

    func testPiTerminalActivityCanOutrankEarlierPhoneMessagesOnLiveAndReload() throws {
        let (project, _, _, _, store, _, _) = try wideDirectoryFixture()
        let second = Date(timeIntervalSince1970: 1_790_000_000)
        var first = disambiguationSession(id: "pi-a", project: project, title: "First", runtime: "pi")
        first.updatedAt = second
        first.recencyAt = second
        var other = disambiguationSession(id: "pi-z", project: project, title: "Other", runtime: "pi")
        other.updatedAt = second.addingTimeInterval(0.54)
        other.recencyAt = other.updatedAt
        store.upsert(first)
        store.upsert(other)
        XCTAssertEqual(SessionIndexStore.sortedSessions([first, other]).first?.id, other.id)

        var terminal = first
        terminal.recencyAt = nil
        terminal.updatedAt = second.addingTimeInterval(0.78)
        let reloaded = store.sessionPreparedForStorage(terminal)
        XCTAssertEqual(SessionIndexStore.sortedSessions([reloaded, other]).first?.id, first.id)
        store.applyLiveSessionIndexUpdate(terminal)
        let live = try XCTUnwrap(store.sessionsByID[first.id])
        XCTAssertEqual(SessionIndexStore.sortedSessions([live, other]).first?.id, first.id)
        XCTAssertEqual(SessionIndexStore.orderingDate(for: live), terminal.updatedAt)
        XCTAssertEqual(SessionIndexStore.orderingDate(for: store.sessionPreparedForStorage(first)), terminal.updatedAt)
    }

    func testPiDiscoveryAddsTerminalRowsToBothScopesWithoutReplacingLoadedPages() async throws {
        let (project, _, older, client, store, key, pages) = try wideDirectoryFixture()
        await pages.select(key, in: store)
        await pages.loadMore(key, in: store)
        store.selectedSessionID = older.id
        let host = store.appStore.activeHostScope
        for scope in [project.id, "all"] {
            let row = disambiguationSession(id: "pi-\(scope)", project: project, title: "Pi", runtime: "pi")
            client.workspacePageHandler = { _, _ in SessionsPage(sessions: [row]) }
            await store.refreshDiscoveredPiSessions(cwd: project.path, workspaceID: "other", host: host)
            XCTAssertNil(store.sessionsByID[row.id])
            await store.refreshDiscoveredPiSessions(cwd: project.path, workspaceID: scope, host: host)
            XCTAssertTrue(store.sessionLibrarySessions(workspaceID: scope).contains { $0.id == row.id })
        }
        let visible = Set(store.sessionLibrarySessions(workspaceID: project.id).map(\.id))
        XCTAssertTrue(visible.isSuperset(of: [older.id, "pi-\(project.id)", "pi-all"]))
        XCTAssertEqual(store.selectedSessionID, older.id)
    }

    func testWideWorkspaceLoadsDirectoryPageResumesCursorAndKeepsEarlierRows() async throws {
        let (project, first, older, client, store, key, pages) = try wideDirectoryFixture()
        await pages.select(key, in: store)
        XCTAssertTrue(pages.status(for: key).hasMore)
        XCTAssertEqual(Set(store.sessionLibrarySessions(workspaceID: project.id).map(\.id)), Set(first.map(\.id)))

        await pages.select(nil, in: store)
        await pages.loadMore(key, in: store)
        await pages.select(key, in: store)
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil])
        await pages.loadMore(key, in: store)
        XCTAssertFalse(pages.status(for: key).hasMore)
        await pages.loadMore(key, in: store)
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "older"])
        XCTAssertEqual(client.requestedWorkspaceRuntimes, ["codex", "codex"])
        let visible = store.sessionLibrarySessions(workspaceID: project.id)
        XCTAssertEqual(Set(visible.map(\.id)), Set((first + [older]).map(\.id)))
    }

    func testWideWorkspaceKeepsLoadMoreWhenOnlyNextPageMatchesStatusFilter() async throws {
        let (project, _, older, client, store, key, pages) = try wideDirectoryFixture(olderStatus: .running)
        let cache = SessionListProjectionCache()
        func matchingSessions() -> [AgentSession] {
            cache.snapshot(
                sessionStore: store, selectedWorkspaceID: project.id, selectedStatus: .active,
                runtimeFilter: .single(.codex), directoryRuntimes: [.codex], usesWideIPadRow: true,
                visibleSessionID: nil, coordinatorMembership: nil, now: Date(), calendar: .current
            ).visibleSessions
        }

        await pages.select(key, in: store)
        let status = pages.status(for: key)
        XCTAssertTrue(status.hasMore)
        XCTAssertFalse(status.isBusy)
        let state = SessionListPresentationState.resolve(
            hasVisibleSessions: !matchingSessions().isEmpty, hasOpenedWorkspace: true,
            isLoading: status.isBusy, isSearching: false, isFiltering: true, isNetworkUnavailable: false,
            errorMessage: store.userFacingErrorMessage, connectionStatus: .connected("LAN")
        )
        XCTAssertEqual(state, .noMatches)
        XCTAssertTrue(
            state.showsWideWorkspacePageFooter(hasMore: status.hasMore, hasFailure: pages.failure(for: key, in: store) != nil),
            "首屏无匹配项时仍要允许用户继续翻页"
        )

        await pages.loadMore(key, in: store)
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "older"])
        XCTAssertEqual(matchingSessions().map(\.id), [older.id])
        XCTAssertFalse(pages.status(for: key).hasMore)
    }

    func testWideWorkspaceRestoresPaginationAfterAuthoritativeRefreshDuringSearch() async throws {
        let (project, first, older, _, store, key, pages) = try wideDirectoryFixture()
        await pages.select(key, in: store)
        await pages.loadMore(key, in: store)
        XCTAssertFalse(pages.status(for: key).hasMore)

        store.sessionSearchQuery = "older"
        await pages.select(nil, in: store)
        await store.refreshSelectedProjectSessions(showLoading: false)
        await store.refreshSessionLibraryIndex(authoritative: true)
        store.sessionSearchQuery = ""
        XCTAssertTrue(store.sessionLibrarySessions(workspaceID: "all").contains { $0.id == older.id })
        XCTAssertFalse(store.sessionLibrarySessions(workspaceID: project.id).contains { $0.id == older.id },
                       "全库发现不能替代被权威首屏覆盖的目录归属")

        await pages.select(key, in: store)
        XCTAssertTrue(pages.status(for: key).hasMore)
        await pages.loadMore(key, in: store)
        XCTAssertEqual(Set(store.sessionLibrarySessions(workspaceID: project.id).map(\.id)), Set((first + [older]).map(\.id)))
        XCTAssertFalse(pages.status(for: key).hasMore)
    }

    func testWideWorkspaceResumesPaginationAfterForegroundFirstPageReplacesMembership() async throws {
        let (project, first, older, _, store, key, pages) = try wideDirectoryFixture()
        let original = pages.selectionID(for: key, in: store)
        await pages.select(key, in: store)
        await pages.loadMore(key, in: store)
        XCTAssertFalse(pages.status(for: key).hasMore)
        XCTAssertEqual(pages.selectionID(for: key, in: store), original)
        store.controlledGlobalSessionIDs = [older.id]
        XCTAssertTrue(store.applyWorkspaceSessionFirstPage(
            workspace: AgentWorkspace(project: project),
            page: SessionsPage(sessions: first, nextCursor: "older", hasMore: true),
            consistency: .authoritative
        ))
        let updated = pages.selectionID(for: key, in: store)
        XCTAssertNotEqual(updated, original)
        await pages.select(key, in: store)
        XCTAssertTrue(pages.status(for: key).hasMore)
        await pages.loadMore(key, in: store)
        XCTAssertEqual(pages.selectionID(for: key, in: store), updated)
        XCTAssertTrue(store.sessionLibrarySessions(workspaceID: project.id).contains { $0.id == older.id })
    }

    func testWideWorkspaceSkipsIdenticalFirstPagesButDetectsChangedCursor() throws {
        let (project, first, _, _, store, key, pages) = try wideDirectoryFixture()
        func refresh(_ cursor: String?) {
            XCTAssertTrue(store.applyWorkspaceSessionFirstPage(
                workspace: AgentWorkspace(project: project),
                page: SessionsPage(sessions: first, nextCursor: cursor, hasMore: cursor != nil),
                consistency: .authoritative, restartsFromFirst: true
            ))
        }
        refresh("first")
        let original = pages.selectionID(for: key, in: store)
        refresh("first")
        XCTAssertEqual(pages.selectionID(for: key, in: store), original)
        refresh("updated")
        let updated = pages.selectionID(for: key, in: store)
        XCTAssertNotEqual(updated, original)
        refresh(nil)
        XCTAssertNotEqual(pages.selectionID(for: key, in: store), updated)
    }

    func testWideWorkspaceComparesExternalRefreshWithMostRecentManualPage() async throws {
        let (project, first, _, client, store, key, pages) = try wideDirectoryFixture()
        func refresh() {
            XCTAssertTrue(store.applyWorkspaceSessionFirstPage(
                workspace: AgentWorkspace(project: project),
                page: SessionsPage(sessions: first, nextCursor: "older", hasMore: true),
                consistency: .authoritative, restartsFromFirst: true
            ))
        }
        refresh()
        await pages.select(key, in: store)
        XCTAssertTrue(pages.status(for: key).hasMore)
        let original = pages.selectionID(for: key, in: store)
        client.workspacePageHandler = { _, _ in SessionsPage(sessions: first) }
        await pages.reload(key, in: store)
        XCTAssertFalse(pages.status(for: key).hasMore)
        XCTAssertEqual(pages.selectionID(for: key, in: store), original)
        client.workspacePageHandler = nil
        refresh()
        XCTAssertNotEqual(pages.selectionID(for: key, in: store), original)
        await pages.select(key, in: store)
        XCTAssertTrue(pages.status(for: key).hasMore)
    }

    func testWideWorkspaceRestartsOnlyAfterDeferredDirectoryResetCommits() async throws {
        let (project, first, older, client, store, key, pages) = try wideDirectoryFixture()
        await pages.select(key, in: store)
        await pages.loadMore(key, in: store)
        let selection = pages.selectionID(for: key, in: store)
        store.controlledGlobalSessionIDs = [older.id]

        let page = SessionLibraryDirectoryBatchEntry(
            workspace: AgentWorkspace(project: project), runtimeProvider: "codex",
            page: SessionsPage(sessions: first, nextCursor: "older", hasMore: true),
            requestedCursor: nil, requestLineage: nil
        )
        func commit(_ consistency: SessionListConsistency) {
            store.commitOrDeferSessionLibraryDirectoryBatch(
                [page], hostScope: key.hostScope, generation: store.appStore.connectionGeneration,
                consistency: consistency, restartsFromFirst: consistency == .authoritative, settlement: nil
            )
        }
        commit(.fastIndexed)
        XCTAssertEqual(pages.selectionID(for: key, in: store), selection)
        store.setWorkspaceHorizontalScrollActive(true)
        commit(.authoritative)
        XCTAssertEqual(pages.selectionID(for: key, in: store), selection)
        XCTAssertEqual(client.requestedWorkspaceCursors, [nil, "older"])

        store.setWorkspaceHorizontalScrollActive(false)
        XCTAssertNotEqual(pages.selectionID(for: key, in: store), selection)
        await pages.select(key, in: store)
        XCTAssertTrue(pages.status(for: key).hasMore)
        await pages.loadMore(key, in: store)
        XCTAssertTrue(store.sessionLibrarySessions(workspaceID: project.id).contains { $0.id == older.id })
    }

    private func makeWideContext(
        project: AgentProject?,
        scope: WorkspaceSessionBrowseScope = .all,
        enabled: [WorkspaceSessionRuntimeChoice] = [.codex, .claude],
        onSelect: @escaping (String) -> Void = { _ in }
    ) -> WideSessionListContext {
        WideSessionListContext(
            selectedWorkspaceID: project?.id ?? "all", selectedProject: project, projectIcon: nil,
            browseScope: .constant(scope), enabledRuntimes: enabled, onOpenGitChanges: nil,
            onCustomizeWorkspaceIcon: nil, onRemoveWorkspace: nil, onSelectWorkspace: onSelect
        )
    }

    private func disambiguationSession(
        id: SessionID,
        project: AgentProject,
        dir: String? = nil,
        title: String,
        runtime: String,
        branch: String? = nil
    ) -> AgentSession {
        let context = branch.map { SessionContextSnapshot(git: SessionContextGitInfo(branch: $0)) }
        return AgentSession(
            id: id,
            projectID: project.id,
            project: project.name,
            dir: dir ?? project.path,
            title: title,
            status: SessionStatus.history.rawValue,
            source: runtime,
            runtimeProvider: runtime,
            resumeID: id,
            createdAt: Date(timeIntervalSince1970: 1),
            updatedAt: Date(timeIntervalSince1970: 2),
            recencyAt: Date(timeIntervalSince1970: 2),
            context: context
        )
    }

    private func makeStore(workspace: AgentWorkspace, sessions: [AgentSession], appStore: AppStore? = nil) -> SessionStore {
        let store = SessionStore(
            appStore: appStore ?? makeIsolatedAppStore(), conversationStore: ConversationStore(), logStore: LogStore(),
            clientFactory: { MockSessionStoreClient(projects: [], sessions: []) }
        )
        store.recentWorkspaces = [workspace]
        store.sessions = sessions
        store.controlledGlobalSessionIDs = Set(sessions.map(\.id))
        return store
    }

    private func session(_ id: String, project: AgentProject, dir: String) -> AgentSession {
        AgentSession(
            id: id, projectID: project.id, project: project.name, dir: dir, title: id,
            status: "history", source: "codex", resumeID: id,
            createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 2)
        )
    }
}

extension SessionLibraryScopeTests {
    func testDeferredPiPageKeepsLiveActivityAndAcceptsFreshRows() async throws {
        let app = makeIsolatedAppStore()
        let workspace = AgentWorkspace(id: "work", name: "Example", path: "/work/example")
        let runtime = CodexAppServerSessionRuntime(endpoint: "", token: "", runtimeProvider: "pi")
        let time: Double = 1_790_000_000
        let id = "pi-" + String(repeating: "a", count: 32)
        let other = "pi-" + String(repeating: "b", count: 32)
        func thread(_ id: String, _ updated: Double) -> CodexAppServerJSONValue {
            .object([
                "id": .string(id), "cwd": .string(workspace.path), "preview": .string("From Pi"),
                "createdAt": .double(time - 30), "updatedAt": .double(updated), "recencyAt": .null,
                "canAcceptDirectInput": .bool(true), "status": .object(["type": .string("idle")]),
                "piModel": .object(["id": .string("example-model"), "source": .string("live")])
            ])
        }
        let page = await runtime.threadListPage(
            from: .object(["data": .array([thread(other, time + 0.5), thread(id, time)])]),
            projects: [workspace.project], fallbackProject: workspace.project
        )
        let row = try XCTUnwrap(page.sessions.first { $0.id == id })
        let store = makeStore(workspace: workspace, sessions: page.sessions, appStore: app)
        store.recordWorkspaceDirectorySessionPage(page.sessions, in: workspace, runtimeProvider: "pi", replacing: true)
        let markerID = "pi-" + String(repeating: "c", count: 32)
        let markerPage = await runtime.threadListPage(
            from: .object(["data": .array([thread(markerID, time - 10)])]),
            projects: [workspace.project], fallbackProject: workspace.project
        )
        let marker = try XCTUnwrap(markerPage.sessions.first)
        func scoped() -> [AgentSession] {
            store.directoryScopedSessions(workspaceID: workspace.id, runtimeProvider: "pi")
        }
        XCTAssertEqual(scoped().first?.id, other)
        XCTAssertNil(store.recentActivityProjectionBySessionID[id])
        await runtime.rememberForkedSession(row)
        let before = store.sessionListNow().addingTimeInterval(-1)
        let lineage = store.currentSessionListRequestLineage(
            workspace: workspace, hostScope: app.activeHostScope, runtimeProvider: "pi"
        )
        let entry = SessionLibraryDirectoryBatchEntry(
            workspace: workspace, runtimeProvider: "pi", page: SessionsPage(sessions: page.sessions + [marker], requestedAt: before),
            requestedCursor: nil, requestLineage: lineage
        )
        store.setWorkspaceHorizontalScrollActive(true)
        store.commitOrDeferSessionLibraryDirectoryBatch(
            [entry], hostScope: app.activeHostScope, generation: app.connectionGeneration,
            consistency: .fastIndexed, restartsFromFirst: false, settlement: .firstUsablePage
        )
        XCTAssertNil(store.sessionsByID[markerID])
        let (events, sink) = AsyncStream<AgentSession>.makeStream()
        await runtime.setSessionIndexObserver { sink.yield($0) }
        await runtime.handle(CodexAppServerNotification(method: "thread/status/changed", params: .object([
            "threadId": .string(id), "status": .object(["type": .string("active"), "activeFlags": .array([])]),
            "updatedAt": .double(time + 0.75)
        ])))
        sink.finish()
        for await session in events { store.applyLiveSessionIndexUpdate(session) }
        func checkLiveRow() throws {
            let live = try XCTUnwrap(scoped().first { $0.id == id })
            XCTAssertEqual(live.title, "From Pi")
            XCTAssertEqual(live.preview, "From Pi")
            XCTAssertEqual(live.piModel?.id, "example-model")
            XCTAssertTrue(live.isRunning)
            XCTAssertEqual(scoped().first?.id, id)
            XCTAssertEqual(SessionIndexStore.orderingDate(for: live), Date(timeIntervalSince1970: time + 0.75))
        }
        try checkLiveRow()
        store.setWorkspaceHorizontalScrollActive(false)
        XCTAssertNotNil(store.sessionsByID[markerID])
        try checkLiveRow()

        // 同一毫秒的旧快照也不能回滚。时间确实更新的行和后发的整页则能校准状态。
        var sameTick = row
        sameTick.updatedAt = Date(timeIntervalSince1970: time + 0.75)
        var newer = row
        newer.updatedAt = Date(timeIntervalSince1970: time + 1)
        func projected(_ item: AgentSession, at started: Date) throws -> AgentSession {
            let single = SessionsPage(sessions: [item], requestedAt: started)
            return try XCTUnwrap(store.sessions(single, in: workspace).first)
        }
        XCTAssertTrue(try projected(sameTick, at: before).isRunning)
        XCTAssertFalse(try projected(newer, at: before).isRunning)
        let after = store.sessionListNow().addingTimeInterval(1)
        XCTAssertFalse(try projected(row, at: after).isRunning)

        let running = try XCTUnwrap(store.sessionsByID[id])
        var stopped = row
        stopped.updatedAt = newer.updatedAt
        store.applyLiveSessionIndexUpdate(stopped)
        XCTAssertFalse(try projected(running, at: before).isRunning)
        XCTAssertTrue(try projected(running, at: after).isRunning)

        // 另一台主机可出现相同 ID。清空连接后旧主机的观察时间不能参与判断。
        store.clearConnectionData()
        store.sessions = [running]
        XCTAssertFalse(try projected(row, at: before).isRunning)
        await runtime.shutdownForHostSwitch()
    }
}

extension SessionLibraryScopeTests {
    func testPiSubscribedStatusSurvivesDeferredPageAfterSelectionChanges() async throws {
        let workspace = AgentWorkspace(id: "work", name: "Example", path: "/work/example")
        let app = makeIsolatedAppStore()
        var old = disambiguationSession(id: "pi-first", project: workspace.project, title: "First", runtime: "pi")
        old.recencyAt = nil
        let other = disambiguationSession(id: "pi-second", project: workspace.project, title: "Second", runtime: "pi")
        let marker = disambiguationSession(id: "pi-third", project: workspace.project, title: "Third", runtime: "pi")
        let store = makeStore(workspace: workspace, sessions: [old, other], appStore: app)
        store.recordWorkspaceDirectorySessionPage([old, other], in: workspace, runtimeProvider: "pi", replacing: true)
        let host = app.activeHostScope
        store.setSelectedSessionID(old.id)
        store.webSocket = MockWebSocketClient()
        store.connectedSessionID = old.id
        store.connectedHostScope = host
        store.setWebSocketStatus(.connected)
        let entry = SessionLibraryDirectoryBatchEntry(
            workspace: workspace, runtimeProvider: "pi",
            page: SessionsPage(sessions: [old, other, marker], requestedAt: store.sessionListNow().addingTimeInterval(-1)),
            requestedCursor: nil, requestLineage: store.currentSessionListRequestLineage(
                workspace: workspace, hostScope: host, runtimeProvider: "pi"
            )
        )
        store.setWorkspaceHorizontalScrollActive(true)
        store.commitOrDeferSessionLibraryDirectoryBatch(
            [entry], hostScope: host, generation: app.connectionGeneration,
            consistency: .fastIndexed, restartsFromFirst: false, settlement: .firstUsablePage
        )
        XCTAssertNil(store.sessionsByID[marker.id])
        var live = old
        live.status = SessionStatus.running.rawValue
        live.updatedAt = Date(timeIntervalSince1970: 5)
        await store.applyRuntimeEvent(.session(live), lease: HostSessionLease(hostScope: host, sessionID: old.id))
        XCTAssertEqual(store.sessionsByID[old.id]?.isRunning, true)
        store.disconnectWebSocket()
        store.setSelectedSessionID(other.id)
        XCTAssertEqual(store.sessionsByID[old.id]?.isRunning, true)
        store.setWorkspaceHorizontalScrollActive(false)
        XCTAssertNotNil(store.sessionsByID[marker.id])
        XCTAssertEqual(store.sessionsByID[old.id]?.isRunning, true, "切走后延迟的目录页不能撤销终端运行态")
        XCTAssertEqual(store.sessionsByID[old.id]?.updatedAt, live.updatedAt)
    }
}
