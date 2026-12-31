import SnapshotTesting
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

extension SimplifiedChineseSnapshotTestCase {
    func makeWorkbenchStores(
        projects: [AgentProject], sessions: [AgentSession], now: Date
    ) async throws -> (SessionStore, UserDefaults) {
        let suite = "WorkbenchSnapshot.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let app = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()))
        app.endpoint = "http://demo-mac.local:8787"
        app.token = "snapshot-token"
        app.connectionStatus = .connected("fixture")
        let recent = RecentWorkspaceStore(defaults: defaults)
        let workspaces = projects.enumerated().map { index, project in
            AgentWorkspace(project: project, lastOpenedAt: now.addingTimeInterval(-Double(index)))
        }
        recent.save(workspaces, endpoint: app.endpoint)
        let client = MockSessionStoreClient(
            projects: projects, sessions: sessions,
            runtimeChannelAvailability: ["codex": true, "claude": true],
            threadSearchHandler: { _, _, _ in ThreadSearchPage(results: []) }
        )
        // 每个目录、每个运行时有独立的首页，空目录不能回落到全部会话。
        client.workspacePageHandler = { workspace, runtime in
            SessionsPage(sessions: sessions.filter {
                $0.projectID == workspace.id && ($0.runtimeProvider ?? $0.source) == (runtime ?? "codex")
            })
        }
        let store = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            recentWorkspaceStore: recent, clientFactory: { client }, sessionListNow: { now }
        )
        store.reloadRecentWorkspaces()
        try await store.refreshWorkspaceCatalog()
        await store.refreshAppServerModelOptions()
        await store.refreshSessionLibraryIndex()
        XCTAssertEqual(store.sidebarProjects.map(\.id), projects.map(\.id))
        for project in projects {
            let rows = store.directoryScopedSessions(workspaceID: project.id, runtimeProviders: ["codex", "claude"])
            XCTAssertEqual(rows.map(\.id).sorted(), sessions.filter { $0.projectID == project.id }.map(\.id).sorted())
        }
        let appearance = WorkspaceAppearanceStore(defaults: defaults)
        let profile = app.activeHostScope.profileID
        appearance.setStyle(.emoji, profileID: profile)
        for (project, emoji) in zip(projects, ["🐱", "🎨", "🔬"]) {
            appearance.setCustomEmoji(emoji, profileID: profile, projectID: project.id)
        }
        return (store, defaults)
    }

    /// 用真实 Shell 决定紧凑画布或宽侧栏。等待目标页面出现，而不是在首帧或固定延时后截图。
    func assertWorkbenchSnapshot(
        sessionStore: SessionStore, defaults: UserDefaults,
        route: WorkbenchRestorationRoute, workspaceID: String? = nil,
        width: CGFloat, height: CGFloat, idiom: UIUserInterfaceIdiom,
        sizeClass: UserInterfaceSizeClass, scheme: ColorScheme = .light,
        dynamicTypeSize: DynamicTypeSize = .large, increasedContrast: Bool = false,
        visible: [String], precision: Float = 0.98, named: String? = nil,
        file: StaticString = #filePath, testName: String = #function, line: UInt = #line
    ) async throws {
        let size = CGSize(width: width, height: height)
        let view = makeWorkbenchShell(
            appStore: sessionStore.appStore, sessionStore: sessionStore, defaults: defaults,
            route: .constant(route), interfaceIdiom: idiom, sizeClass: sizeClass, workspaceID: workspaceID
        )
        .environment(\.colorScheme, scheme)
        .environment(\.locale, AppLanguage.simplifiedChinese.locale)
        .environment(\.dynamicTypeSize, dynamicTypeSize)
        .environment(\._accessibilityReduceMotion, true)
        .transaction { $0.disablesAnimations = true }
        .frame(width: width, height: height)

        let snapshot = try await renderVisibleSnapshot(
            of: view, size: size, scheme: scheme, sizeClass: sizeClass,
            increasedContrast: increasedContrast, visible: visible,
            ready: { root, _ in
                // SwiftUI 的 List 可能保留已移除的加载节点，直接检查画面中的活动指示器。
                @MainActor
                func isLoading(_ view: UIView) -> Bool {
                    if let indicator = view as? UIActivityIndicatorView {
                        let frame = indicator.convert(indicator.bounds, to: root)
                        return indicator.isAnimating && frame.intersects(root.bounds)
                            && isViewEffectivelyVisible(indicator, within: root)
                    }
                    return view.subviews.contains { isLoading($0) }
                }
                return !isLoading(root)
            },
            file: file, line: line
        )
        var regions: [CGRect] = []
        for (id, frame) in zip(visible, snapshot.frames) {
            if id.hasPrefix("sessions.row.") || id.hasPrefix("workspace.session.") {
                // 宽列表的可点击区域铺满列，文字和图形按阅读宽度居中。未读点和图形分别比对。
                let readingWidth = WorkspaceStripLayout.maxContentWidth - 40
                let left = frame.minX + max(0, (frame.width - readingWidth) / 2)
                regions.append(CGRect(x: left, y: frame.midY - 20, width: 12, height: 36))
                regions.append(CGRect(x: left + 12, y: frame.midY - 24, width: 28, height: 40))
            } else if id.hasPrefix("sidebar.session.") {
                regions.append(CGRect(x: frame.minX, y: frame.midY - 16, width: 32, height: 32))
            } else if id.hasPrefix("compact.dock.") {
                regions.append(frame.insetBy(dx: 6, dy: 8))
            }
        }
        #if targetEnvironment(simulator)
        let directory: String? = nil
        #else
        let directory = Bundle(for: type(of: self)).bundlePath
        #endif
        if let failure = verifySnapshot(
            of: snapshot.image, as: .image(precision: precision).checkingRegions(regions), named: named,
            snapshotDirectory: directory, file: file, testName: testName, line: line
        ) {
            XCTFail(failure, file: file, line: line)
        }
    }
}

@MainActor
final class WorkspaceVisualSnapshotTests: SimplifiedChineseSnapshotTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        pinSnapshotTimeZoneToShanghai()
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad,
            "工作区视觉基线在固定 M5 iPad 上使用 iPad 画布录制。"
        )
    }

    func testNotionStyleWorkspaceOnIPadMiniPortrait() async throws {
        try await renderWorkspaceSnapshot(width: 744, height: 1_133)
    }

    func testWideWorkspaceShowsSidebarAndSessionPreviews() async throws {
        try await renderWorkspaceSnapshot(width: 1_366, height: 1_024)
    }

    func testCompactWorkspaceRuntimeMenuOnPhoneWidth() async throws {
        try await renderWorkspaceSnapshot(width: 393, height: 852, idiom: .phone)
    }

    func testWorkspacePinAndUnreadAtSplitWidth() async throws {
        try await renderWorkspaceSnapshot(width: 375, height: 812, showsPin: true)
    }

    func testAccessibilityWorkspaceRowsWrapTitleWithoutOrdinaryPreview() async throws {
        try await renderWorkspaceSnapshot(
            width: 744, height: 1_133, dynamicTypeSize: .accessibility5, precision: 0.999
        )
    }

    private func renderWorkspaceSnapshot(
        width: CGFloat,
        height: CGFloat,
        idiom: UIUserInterfaceIdiom = .pad,
        dynamicTypeSize: DynamicTypeSize = .large,
        precision: Float = 0.98,
        showsPin: Bool = false,
        testName: String = #function
    ) async throws {
        let projects = [
            AgentProject(
                id: "codex-ipad-agent",
                name: "codex-ipad-agent",
                path: "/Users/gaixiaotongxue/code/codex-ipad-agent"
            ),
            AgentProject(
                id: "design-system",
                name: "design-system",
                path: "/Users/gaixiaotongxue/code/design-system"
            ),
            AgentProject(
                id: "app-server-lab",
                name: "app-server-lab",
                path: "/Users/gaixiaotongxue/code/app-server-lab"
            )
        ]
        let referenceDate = Date(timeIntervalSince1970: 1_785_105_600)
        let allSessions = [
            AgentSession(
                id: "workspace-running",
                projectID: projects[0].id,
                project: projects[0].name,
                dir: projects[0].path,
                title: dynamicTypeSize.isAccessibilitySize
                    ? "这是一个用于验证辅助功能字号下标题可以自然换行并完整展示的超长工作区会话标题，其中包含不能被截断的第二行内容"
                    : "优化 iPad mini 工作区布局",
                status: SessionStatus.running.rawValue,
                source: "codex",
                runtimeProvider: "codex",
                resumeID: "workspace-running",
                createdAt: referenceDate.addingTimeInterval(-3_600),
                updatedAt: referenceDate.addingTimeInterval(-90),
                preview: dynamicTypeSize.isAccessibilitySize
                    ? "辅助字号下不应出现这段普通摘要。"
                    : "调整项目卡片、Emoji 和 Git 摘要层级。",
                activeTurnID: "turn-workspace-running",
                context: SessionContextSnapshot(
                    git: SessionContextGitInfo(
                        branch: dynamicTypeSize.isAccessibilitySize
                            ? "feature/workspace/accessibility-long-branch-identity"
                            : "feature/workspace-recent-session-layout"
                    )
                )
            ),
            AgentSession(
                id: "workspace-history",
                projectID: projects[0].id,
                project: projects[0].name,
                dir: projects[0].path,
                title: "确认 Claude Code 运行时状态",
                status: SessionStatus.completed.rawValue,
                source: "codex",
                runtimeProvider: "codex",
                resumeID: "workspace-history",
                createdAt: referenceDate.addingTimeInterval(-7_200),
                updatedAt: referenceDate.addingTimeInterval(-3_000),
                preview: "运行时与会话列表继续保持独立。",
                context: SessionContextSnapshot(
                    git: SessionContextGitInfo(branch: "main")
                )
            ),
            AgentSession(
                id: "workspace-review",
                projectID: projects[0].id,
                project: projects[0].name,
                dir: projects[0].path,
                title: "检查轻量 Git 摘要协议",
                status: SessionStatus.completed.rawValue,
                source: "codex",
                runtimeProvider: "codex",
                resumeID: "workspace-review",
                createdAt: referenceDate.addingTimeInterval(-10_800),
                updatedAt: referenceDate.addingTimeInterval(-6_000),
                preview: "卡片请求不再下载完整 diff。",
                context: SessionContextSnapshot(
                    git: SessionContextGitInfo(branch: "codex/git-summary-protocol")
                )
            ),
            AgentSession(
                id: "workspace-stale-history",
                projectID: projects[0].id,
                project: projects[0].name,
                dir: projects[0].path,
                title: "整理工作区历史会话",
                status: SessionStatus.completed.rawValue,
                source: "codex",
                runtimeProvider: "codex",
                resumeID: "workspace-stale-history",
                createdAt: referenceDate.addingTimeInterval(-50_400),
                updatedAt: referenceDate.addingTimeInterval(-46_800),
                preview: "十二小时前的会话进入下一张整体卡片。",
                context: SessionContextSnapshot(
                    git: SessionContextGitInfo(branch: "codex/workspace-history-grouping")
                )
            )
        ]
        // iPhone 宽度快照保持单一“最近会话”分组，覆盖窄屏不显示分组标题的形态。
        // iPad 继续保留运行中与最近会话两个分组，锁住宽屏层级。
        let sessions = idiom == .phone
            ? allSessions.filter { $0.id != "workspace-running" }
            : allSessions
        let (sessionStore, appDefaults) = try await makeWorkbenchStores(
            projects: projects, sessions: sessions, now: referenceDate
        )
        if showsPin { sessionStore.pinnedSessionIDs = ["workspace-history"] }
        sessionStore.workspaceGitSummaryByPath = [
            projects[0].path: gitSummary(
                project: projects[0],
                branch: "main",
                upstream: "origin/main",
                changedFiles: 3
            ),
            projects[1].path: gitSummary(
                project: projects[1],
                branch: "release/1.0",
                upstream: "origin/release/1.0"
            ),
            projects[2].path: gitSummary(
                project: projects[2],
                branch: "feature/gateway",
                upstream: "origin/feature/gateway",
                behind: 2
            )
        ]

        // 让已读和未读行同时出现，锁住图标左侧的未读点和标题字重。
        sessionStore.markHistorySessionUnread("workspace-review")
        XCTAssertTrue(sessionStore.unreadHistorySessionIDs.contains("workspace-review"))

        let appearanceStore = WorkspaceAppearanceStore(defaults: appDefaults)
        // 默认角色会混入安装身份；快照显式固定，避免隔离 AppStore 后生成的新身份让视觉基线抖动。
        let appearanceProfileID = sessionStore.appStore.activeHostScope.profileID
        // 默认图标风格会随产品设置变化；固定旧基线的西游角色，隔离本次列表布局差异。
        appearanceStore.setStyle(.journey, profileID: appearanceProfileID)
        appearanceStore.setCustomCharacterID("sun-wukong", profileID: appearanceProfileID, projectID: projects[0].id)
        appearanceStore.setCustomCharacterID("zhu-bajie", profileID: appearanceProfileID, projectID: projects[1].id)
        appearanceStore.setCustomCharacterID("white-bone-demon", profileID: appearanceProfileID, projectID: projects[2].id)

        appDefaults.set(
            ThemeStore.defaultFontScale(isPad: idiom == .pad, screenSize: CGSize(width: width, height: height)),
            forKey: ThemeStore.fontScaleStorageKey
        )
        // iOS 27 的玻璃边框、投影和字形度量变化会影响工作区各宽度的渲染。
        let baseline: String?
        if #available(iOS 27.0, *) {
            baseline = "ios27"
        } else {
            baseline = nil
        }
        let wide = width >= WorkbenchSidebarSurfaceMetrics.minimumContainerWidth
        let visible = wide
            ? ["sidebar.workspace.\(projects[0].id)", "sessions.row.workspace-review"]
            : ["compact.dock.me", "workspace.session.workspace-review"]
        try await assertWorkbenchSnapshot(
            sessionStore: sessionStore, defaults: appDefaults, route: .workspaces, workspaceID: projects[0].id,
            width: width, height: height, idiom: idiom, sizeClass: width >= 700 ? .regular : .compact,
            dynamicTypeSize: dynamicTypeSize, visible: visible, precision: precision, named: baseline, testName: testName
        )
    }

    private func gitSummary(
        project: AgentProject,
        branch: String,
        upstream: String,
        changedFiles: Int = 0,
        behind: Int = 0
    ) -> GitStatusResponse {
        GitStatusResponse(
            path: project.path,
            isRepository: true,
            branch: branch,
            head: "abc123",
            ahead: 0,
            behind: behind,
            upstream: upstream,
            statusText: nil,
            diffStat: nil,
            unstagedDiff: nil,
            stagedDiff: nil,
            files: (0..<changedFiles).map { index in
                GitFileStatus(
                    path: "Sources/File\(index + 1).swift",
                    code: " M",
                    staged: false,
                    unstaged: true,
                    untracked: false
                )
            },
            truncated: false,
            truncatedNote: nil
        )
    }
}
