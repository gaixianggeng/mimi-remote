import Observation
import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

final class WorkspaceStripPresentationTests: XCTestCase {
    func testWorkspaceRuntimeSelectionResetsForHostChange() {
        var state = WorkspaceRuntimeSelectionState(manualRuntime: .codex)

        state.reset()

        XCTAssertEqual(
            state.resolvedRuntime(
                preferredRuntime: .claude,
                availableRuntimeProviders: ["codex", "claude"]
            ),
            .claude
        )
    }

    func testWorkspaceRuntimePreferenceDefaultsAndStoredChoices() {
        XCTAssertEqual(WorkspaceSessionRuntimeChoice.stored(nil), .codex)
        XCTAssertEqual(WorkspaceSessionRuntimeChoice.stored("unknown"), .codex)
        XCTAssertEqual(WorkspaceSessionRuntimeChoice.stored("codex"), .codex)
        XCTAssertEqual(WorkspaceSessionRuntimeChoice.stored("claude"), .claude)
        XCTAssertEqual(WorkspaceSessionRuntimeChoice.stored("deepseek"), .deepseek)
        XCTAssertEqual(WorkspaceSessionRuntimeChoice.deepseek.rawValue, "deepseek")

        let state = WorkspaceRuntimeSelectionState()
        for preferredRuntime in WorkspaceSessionRuntimeChoice.allCases {
            XCTAssertEqual(
                state.resolvedRuntime(
                    preferredRuntime: preferredRuntime,
                    availableRuntimeProviders: Set(WorkspaceSessionRuntimeChoice.allCases.map(\.runtimeProvider))
                ),
                preferredRuntime
            )
        }
    }

    func testWorkspaceRuntimeSettingsTitlesCoverAllChoices() {
        XCTAssertEqual(
            WorkspaceSessionRuntimeChoice.allCases.map(\.choiceTitle),
            [
                L10n.text("ui.runtime_default"),
                L10n.text("ui.runtime_optional"),
                "Antigravity",
                "DeepSeek"
            ]
        )
    }

    func testWorkspaceRuntimePreferenceRecoversAfterCapabilityArrives() {
        let state = WorkspaceRuntimeSelectionState()

        XCTAssertEqual(
            state.resolvedRuntime(
                preferredRuntime: .claude,
                availableRuntimeProviders: ["codex"]
            ),
            .codex
        )
        XCTAssertEqual(
            state.resolvedRuntime(
                preferredRuntime: .claude,
                availableRuntimeProviders: ["codex", "claude"]
            ),
            .claude,
            "启动或切换电脑时能力晚到，仍应恢复 Claude 偏好"
        )
    }

    /// 首选 Runtime 不可用时必须回落到**实际可用**的那个。
    ///
    /// main 上这条断言的是"codex 被关掉时退到 claude"。合并后 codex 同样参与探测
    /// （不再写死为恒可用），所以这条语义得以保留——只开了 claude 的主机上，
    /// 把用不了的 codex 顶上来是错的。
    func testWorkspaceRuntimePreferenceFallsBackToClaudeWhenCodexIsUnavailable() {
        let state = WorkspaceRuntimeSelectionState()

        XCTAssertEqual(
            state.resolvedRuntime(
                preferredRuntime: .codex,
                availableRuntimeProviders: ["claude"]
            ),
            .claude
        )
        XCTAssertEqual(
            WorkspaceSessionRuntimeChoice.available(runtimeProviders: ["claude"]),
            [.claude]
        )
    }

    /// 主机一个通道都没上报时，codex 作为兜底项仍然可选，选择器不会空。
    ///
    /// 这是"能力尚未到达"的正常态（首屏早于探测完成），不能让用户看到空列表
    /// 或未选中态。
    func testCodexRemainsFallbackWhenNoChannelIsReported() {
        let state = WorkspaceRuntimeSelectionState()

        XCTAssertEqual(
            state.resolvedRuntime(
                preferredRuntime: .claude,
                availableRuntimeProviders: []
            ),
            .codex
        )
        XCTAssertEqual(
            WorkspaceSessionRuntimeChoice.available(runtimeProviders: []),
            [.codex]
        )
    }

    func testWorkspaceManualChoiceSurvivesCapabilityRefreshUntilPreferenceChanges() {
        var state = WorkspaceRuntimeSelectionState(manualRuntime: .codex)

        for isAvailable in [false, true, false, true] {
            XCTAssertEqual(
                state.resolvedRuntime(
                    preferredRuntime: .claude,
                    availableRuntimeProviders: isAvailable ? ["codex", "claude"] : ["codex"]
                ),
                .codex,
                "能力刷新不能覆盖用户手动切换"
            )
        }

        state.reset()
        XCTAssertEqual(
            state.resolvedRuntime(
                preferredRuntime: .claude,
                availableRuntimeProviders: ["codex", "claude"]
            ),
            .claude
        )
    }

    func testWorkspaceManualClaudeChoiceFallsBackWithoutLosingSelection() {
        let state = WorkspaceRuntimeSelectionState(manualRuntime: .claude)

        XCTAssertEqual(
            state.resolvedRuntime(
                preferredRuntime: .codex,
                availableRuntimeProviders: ["codex"]
            ),
            .codex
        )
        XCTAssertEqual(
            state.resolvedRuntime(
                preferredRuntime: .codex,
                availableRuntimeProviders: ["codex", "claude"]
            ),
            .claude
        )
    }

    /// #501：宽屏会话详情返回时工作区根视图会重建，必须回到进入前浏览的工作区。
    func testRebuiltWorkspaceRootRestoresRememberedSourceInsteadOfFirstWorkspace() {
        var state = WorkspaceBrowseSelectionState()
        let projectIDs = ["workspace-first", "workspace-second", "workspace-third"]

        state.record("workspace-second")
        // 返回后的新根视图没有局部选择；活动会话所属工作区也不能抢走浏览来源。
        XCTAssertEqual(
            WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: nil,
                retainedCurrent: nil,
                remembered: state.workspaceID,
                activeProjectID: "workspace-third",
                projectIDs: projectIDs
            ),
            "workspace-second"
        )

        // 连续进入、返回不同工作区时，每次恢复最近一次的来源。
        state.record("workspace-third")
        XCTAssertEqual(
            WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: nil,
                retainedCurrent: nil,
                remembered: state.workspaceID,
                activeProjectID: nil,
                projectIDs: projectIDs
            ),
            "workspace-third"
        )
    }

    func testWorkspaceBrowseSelectionSurvivesTransientEmptyCatalogAndResetsForHostChange() {
        var state = WorkspaceBrowseSelectionState()
        state.record("workspace-second")

        // 重连或加载期间目录为空，根视图会把局部选择清成 nil；记住的来源不能被覆盖。
        state.record(nil)
        XCTAssertEqual(state.workspaceID, "workspace-second")
        XCTAssertNil(
            WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: nil,
                retainedCurrent: nil,
                remembered: state.workspaceID,
                activeProjectID: nil,
                projectIDs: []
            )
        )
        XCTAssertEqual(
            WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: nil,
                retainedCurrent: nil,
                remembered: state.workspaceID,
                activeProjectID: nil,
                projectIDs: ["workspace-first", "workspace-second"]
            ),
            "workspace-second"
        )

        state.reset()
        XCTAssertNil(state.workspaceID)
    }

    func testWorkspaceSelectionResolutionKeepsCurrentAndFallsBackInOrder() {
        let projectIDs = ["workspace-first", "workspace-second", "workspace-third"]
        func resolve(
            current: String? = nil,
            retainedCurrent: String? = nil,
            remembered: String? = nil,
            activeProjectID: String? = nil
        ) -> String? {
            WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: current,
                retainedCurrent: retainedCurrent,
                remembered: remembered,
                activeProjectID: activeProjectID,
                projectIDs: projectIDs
            )
        }

        // 目录刷新后当前选择仍在：保持不动。
        XCTAssertEqual(resolve(current: "workspace-third", remembered: "workspace-second"), "workspace-third")
        // 当前工作区身份被替换：跟随替换后的同一工作区。
        XCTAssertEqual(
            resolve(current: "workspace-old", retainedCurrent: "workspace-third", remembered: "workspace-second"),
            "workspace-third"
        )
        // 记住的来源已被移除：沿用原有的活动工作区与第一项回落。
        XCTAssertEqual(resolve(remembered: "workspace-removed", activeProjectID: "workspace-second"), "workspace-second")
        XCTAssertEqual(resolve(remembered: "workspace-removed"), "workspace-first")
    }

    func testBottomTabBarMappingUsesDeviceSizeClassAndSystemGeneration() {
        XCTAssertTrue(
            WorkbenchPageLayout.hasBottomTabBar(
                isPhone: true,
                isHorizontallyCompact: false,
                isIOS26OrLater: false
            )
        )
        XCTAssertFalse(
            WorkbenchPageLayout.hasBottomTabBar(
                isPhone: false,
                isHorizontallyCompact: false,
                isIOS26OrLater: false
            )
        )
        XCTAssertTrue(
            WorkbenchPageLayout.hasBottomTabBar(
                isPhone: false,
                isHorizontallyCompact: true,
                isIOS26OrLater: false
            )
        )
        XCTAssertFalse(
            WorkbenchPageLayout.hasBottomTabBar(
                isPhone: false,
                isHorizontallyCompact: false,
                isIOS26OrLater: true
            )
        )
        XCTAssertFalse(
            WorkbenchPageLayout.hasBottomTabBar(
                isPhone: false,
                isHorizontallyCompact: true,
                isIOS26OrLater: true
            )
        )
        XCTAssertTrue(
            WorkbenchPageLayout.hasBottomTabBar(
                isPhone: true,
                isHorizontallyCompact: true,
                isIOS26OrLater: true
            )
        )
    }

    func testCompactNavigationReturnCommitsRootRouteAndPathTogether() {
        var state = WorkbenchNavigationState(
            route: .session(id: "session-1", source: .workspaces)
        )

        _ = state.reduce(
            .compactPathChanged(tab: .workspaces, path: []),
            usesCompactNavigation: true,
            selectedSessionID: "session-1"
        )

        XCTAssertEqual(state.route, .workspaces)
        XCTAssertEqual(state.selection, .workspaces)
        XCTAssertEqual(state.compactWorkspacePath, [])
    }

    func testBottomTabBarKeepsIndependentNavigationStacksForRootToolbarOwnership() {
        XCTAssertTrue(
            WorkbenchPageLayout.usesIndependentCompactNavigationStacks(
                hasBottomTabBar: true
            )
        )
        XCTAssertFalse(
            WorkbenchPageLayout.usesIndependentCompactNavigationStacks(
                hasBottomTabBar: false
            )
        )
    }

    func testWorkspaceSelectionHapticOnlyFollowsUserSelectionChanges() {
        XCTAssertFalse(
            WorkspaceSelectionHapticPolicy.shouldFire(
                previousID: nil,
                selectedID: "project-a",
                isExplicitSelection: false,
                isUserPaging: false,
                isSuppressed: false
            )
        )
        XCTAssertTrue(
            WorkspaceSelectionHapticPolicy.shouldFire(
                previousID: "project-a",
                selectedID: "project-b",
                isExplicitSelection: true,
                isUserPaging: false,
                isSuppressed: false
            )
        )
        XCTAssertTrue(
            WorkspaceSelectionHapticPolicy.shouldFire(
                previousID: "project-a",
                selectedID: "project-b",
                isExplicitSelection: false,
                isUserPaging: true,
                isSuppressed: false
            )
        )
        XCTAssertFalse(
            WorkspaceSelectionHapticPolicy.shouldFire(
                previousID: "project-a",
                selectedID: "project-b",
                isExplicitSelection: false,
                isUserPaging: true,
                isSuppressed: true
            )
        )
        XCTAssertFalse(
            WorkspaceSelectionHapticPolicy.shouldFire(
                previousID: "project-a",
                selectedID: "project-a",
                isExplicitSelection: true,
                isUserPaging: true,
                isSuppressed: false
            )
        )
    }

    func testEnabledRuntimesParsingPreservesOrderAndGuardsLastEnabled() {
        XCTAssertEqual(
            WorkspaceSessionRuntimeChoice.enabledRuntimes(from: nil),
            [.codex, .claude, .agy, .deepseek]
        )
        XCTAssertEqual(
            WorkspaceSessionRuntimeChoice.enabledRuntimes(from: ""),
            [.codex, .claude, .agy, .deepseek]
        )
        XCTAssertEqual(
            WorkspaceSessionRuntimeChoice.enabledRuntimes(from: "deepseek,codex"),
            [.codex, .deepseek]
        )

        // 关闭 Codex 后，「优先使用」自动回落到首个已开启的 Claude。
        let disabledCodex = WorkspaceSessionRuntimeChoice.updatingEnabledState(
            for: .codex,
            isEnabled: false,
            enabledRawValue: "codex,claude",
            preferredRawValue: "codex"
        )
        XCTAssertEqual(disabledCodex.enabledRawValue, "claude")
        XCTAssertEqual(disabledCodex.preferredRawValue, "claude")

        // 只剩最后一个开启的模型时，禁止继续关闭。
        let guardLast = WorkspaceSessionRuntimeChoice.updatingEnabledState(
            for: .claude,
            isEnabled: false,
            enabledRawValue: disabledCodex.enabledRawValue,
            preferredRawValue: disabledCodex.preferredRawValue
        )
        XCTAssertEqual(guardLast.enabledRawValue, "claude")
        XCTAssertEqual(guardLast.preferredRawValue, "claude")
    }

    func testWorkspaceRuntimeCreationChoicesExcludeKnownUnavailableChannels() {
        let enabledOnlyClaude: Set<WorkspaceSessionRuntimeChoice> = [.claude]
        XCTAssertTrue(
            WorkspaceSessionRuntimeChoice.available(
                runtimeProviders: ["codex"],
                enabledRuntimes: enabledOnlyClaude
            ).isEmpty
        )

        // 创建入口没有可用项时，工作区仍能展示用户偏好的通道，并保持新建按钮不可用。
        let state = WorkspaceRuntimeSelectionState()
        let displayedRuntime = state.resolvedRuntime(
            preferredRuntime: .claude,
            availableRuntimeProviders: ["codex"],
            enabledRuntimes: enabledOnlyClaude
        )
        XCTAssertEqual(displayedRuntime, .claude)
        XCTAssertFalse(displayedRuntime.isAvailable(in: ["codex"], enabledRuntimes: enabledOnlyClaude))
    }

    func testWorkspaceRuntimeFilteringHonorsEnabledRuntimes() {
        let enabledOnlyCodexAndClaude: Set<WorkspaceSessionRuntimeChoice> = [.codex, .claude]

        XCTAssertEqual(
            WorkspaceSessionRuntimeChoice.available(
                runtimeProviders: ["codex", "claude", "deepseek"],
                enabledRuntimes: enabledOnlyCodexAndClaude
            ),
            [.codex, .claude]
        )

        // 当用户只开启了 Claude 且主机尚未上报通道时，兜底项应为首个已开启模型 Claude，且其可用性为 true。
        let enabledOnlyClaude: Set<WorkspaceSessionRuntimeChoice> = [.claude]
        XCTAssertEqual(
            WorkspaceSessionRuntimeChoice.available(
                runtimeProviders: [],
                enabledRuntimes: enabledOnlyClaude
            ),
            [.claude]
        )
        XCTAssertTrue(
            WorkspaceSessionRuntimeChoice.claude.isAvailable(
                in: [],
                enabledRuntimes: enabledOnlyClaude
            )
        )
        XCTAssertFalse(
            WorkspaceSessionRuntimeChoice.codex.isAvailable(
                in: [],
                enabledRuntimes: enabledOnlyClaude
            )
        )

        let state = WorkspaceRuntimeSelectionState(manualRuntime: .deepseek)
        XCTAssertEqual(
            state.resolvedRuntime(
                preferredRuntime: .deepseek,
                availableRuntimeProviders: ["codex", "claude", "deepseek"],
                enabledRuntimes: enabledOnlyCodexAndClaude
            ),
            .codex
        )
    }

    // MARK: - #1107 打开文件夹手动路径草稿保留回归测试

    @MainActor
    func testDismissingOpenWorkspaceSheetIgnoresLateResolution() async throws {
        await verifyDismissedWorkspaceResolution(lateError: nil)
        await verifyDismissedWorkspaceResolution(lateError: URLError(.timedOut))
    }

    @MainActor
    private func verifyDismissedWorkspaceResolution(lateError: Error?) async {
        let target = AgentWorkspace(project: makeProject(id: "dismissed-workspace-target"))
        let response = DirectoryListResponse(path: target.path, parentPath: nil, entries: [], truncated: false)
        let request = InitialLibrarySleepGate()
        defer { Task { await request.release() } }
        let (appStore, store, client) = makeOpenWorkspaceTestStores(
            directoryListResults: ["": .success(response)],
            resolveWorkspaceHandler: { _ in
                await request.wait(0)
                if let lateError { throw lateError }
                return target
            }
        )
        let presenter = OpenWorkspaceSheetPresenter()
        let model = OpenWorkspaceSheetModel()
        var opened: [String] = []
        let selection = store.selectedProjectID
        let originalWorkspaces = store.recentWorkspaces
        struct Host: View {
            @ObservedObject var presenter: OpenWorkspaceSheetPresenter
            let onOpened: (String) -> Void

            var body: some View {
                Color.clear.sheet(item: $presenter.presentation) {
                    OpenWorkspaceSheet(model: $0.model, onOpened: onOpened)
                }
            }
        }
        presenter.present(model: model)
        let view = Host(presenter: presenter, onOpened: { opened.append($0) })
            .environmentObject(appStore)
            .environmentObject(store)
            .environmentObject(ThemeStore())
        let testWindow = makePhoneTestWindow(rootView: view)
        defer { testWindow.tearDown() }
        let window = testWindow.window
        let openID = "workspace.open.current"
        let openButtonReady = await waitUntil(timeout: .seconds(4)) {
            guard let sheet = window.rootViewController?.presentedViewController?.view,
                  let open = self.findAccessibilityElement(identifier: openID, in: sheet) else { return false }
            return model.browsePath == target.path && !open.accessibilityTraits.contains(.notEnabled)
        }
        guard openButtonReady,
              activateAccessibilityElement(identifier: openID, in: window.rootViewController?.presentedViewController?.view) else {
            return XCTFail("Expected an enabled open button in the visible workspace sheet")
        }
        guard await waitUntil(timeout: .seconds(3), condition: { client.requestedResolvePaths == [target.path] }) else {
            return XCTFail("Expected the open action to start resolving the directory")
        }
        await request.waitUntilStarted()
        guard let sheet = window.rootViewController?.presentedViewController,
              let controller = sheet.presentationController else { return XCTFail("Expected the visible workspace sheet") }
        XCTAssertTrue(
            sheet.isModalInPresentation || controller.delegate?.presentationControllerShouldDismiss?(controller) == false,
            "The active resolver must be protected from a swipe that starts before selection commits"
        )
        let cancelID = "workspace.open.cancel"
        let cancel = findAccessibilityElement(identifier: cancelID, in: sheet.view)
        XCTAssertEqual(cancel?.accessibilityTraits.contains(.notEnabled), false, "Cancel must remain available before commit")
        guard activateAccessibilityElement(identifier: cancelID, in: sheet.view) else {
            return XCTFail("Expected the toolbar Cancel to dismiss the pending request")
        }
        await request.release()
        guard await waitUntil(timeout: .seconds(3), condition: { window.rootViewController?.presentedViewController == nil }) else {
            return XCTFail("Expected the system sheet to dismiss while resolution was pending")
        }
        let finished = await waitUntil(timeout: .seconds(3)) { !model.isOpening }
        XCTAssertTrue(finished)
        XCTAssertEqual(store.selectedProjectID, selection)
        XCTAssertEqual(store.recentWorkspaces, originalWorkspaces)
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(opened.isEmpty)
    }

    @MainActor
    func testOpenWorkspaceSheetModelPreservesTypedPathAcrossDirectoryBrowseAndSessionStoreRefreshes() async throws {
        let rootResponse = DirectoryListResponse(
            path: "/Users/me",
            parentPath: "/Users",
            entries: [
                DirectoryEntry(name: "projects", path: "/Users/me/projects", isDir: true, canOpen: true, canBrowse: true),
                DirectoryEntry(name: "finance", path: "/Users/me/finance", isDir: true, canOpen: true, canBrowse: true),
            ],
            truncated: false
        )
        let childResponse = DirectoryListResponse(
            path: "/Users/me/projects",
            parentPath: "/Users/me",
            entries: [
                DirectoryEntry(name: "alpha", path: "/Users/me/projects/alpha", isDir: true, canOpen: true, canBrowse: true),
            ],
            truncated: false
        )
        let (appStore, sessionStore, client) = makeOpenWorkspaceTestStores(
            directoryListResults: [
                "": .success(rootResponse),
                "/Users/me": .success(rootResponse),
                "/Users/me/projects": .success(childResponse),
            ]
        )
        _ = appStore

        let model = OpenWorkspaceSheetModel()
        model.attach(sessionStore: sessionStore)

        await model.startInitialBrowseIfNeeded()
        await model.startInitialBrowseIfNeeded()
        XCTAssertEqual(client.requestedDirectoryPaths, [""])
        XCTAssertEqual(model.browsePath, "/Users/me")
        XCTAssertEqual(model.browseRootPath, "/Users/me")

        model.isManualPathExpanded = true
        model.updateManualPath("/Users/me/finance")
        model.handleManualPathFocusChange(true)
        XCTAssertEqual(model.path, "/Users/me/finance")
        XCTAssertTrue(model.canOpenTypedPath)
        XCTAssertEqual(model.presentationDetent, .large)

        // 模拟后台轮询、目录同步、会话变更与子目录跳转，未提交的手填路径草稿必须全程保留。
        try await sessionStore.refreshWorkspaceCatalog()
        await sessionStore.refreshSelectedProjectSessions(showLoading: false)
        sessionStore.sessions.append(
            AgentSession(
                id: "polled-session",
                projectID: "proj-0",
                project: "project-0",
                dir: "/Users/me/code/project-0",
                title: "Polled Session",
                status: SessionStatus.completed.rawValue,
                source: "codex",
                runtimeProvider: "codex",
                resumeID: "polled-session",
                createdAt: Date(),
                updatedAt: Date()
            )
        )
        sessionStore.objectWillChange.send()
        await model.browse(to: "/Users/me/projects")
        await model.startInitialBrowseIfNeeded()

        XCTAssertEqual(model.path, "/Users/me/finance")
        XCTAssertTrue(model.isManualPathExpanded)
        XCTAssertTrue(model.canOpenTypedPath)
        XCTAssertEqual(model.browsePath, "/Users/me/projects")
        XCTAssertEqual(client.requestedDirectoryPaths, ["", "/Users/me/projects"])
    }

    @MainActor
    func testOpenWorkspaceSheetReleasesModelAfterDismissal() async throws {
        let rootResponse = DirectoryListResponse(
            path: "/Users/me",
            parentPath: "/Users",
            entries: [
                DirectoryEntry(name: "finance", path: "/Users/me/finance", isDir: true, canOpen: true, canBrowse: true),
            ],
            truncated: false
        )
        let openedWorkspace = AgentWorkspace(
            project: AgentProject(id: "proj-finance", name: "finance", path: "/Users/me/finance"),
            lastOpenedAt: Date()
        )
        let (appStore, sessionStore, _) = makeOpenWorkspaceTestStores(
            directoryListResults: [
                "": .success(rootResponse),
                "/Users/me": .success(rootResponse),
            ],
            resolveResults: [
                "/Users/me/finance": .success(openedWorkspace),
            ]
        )
        let themeStore = ThemeStore(defaults: UserDefaults(suiteName: "OpenWorkspaceSheetReleaseTest.\(UUID().uuidString)")!)

        final class ClosureCaptureProbe {}

        final class ReleaseRecorder {
            var createdModels: [WeakOpenWorkspaceSheetModel] = []
            var callbackProbes: [WeakClosureCaptureProbe] = []
            var openedWorkspaceIDs: [String] = []
        }

        struct WeakOpenWorkspaceSheetModel {
            weak var value: OpenWorkspaceSheetModel?
        }

        struct WeakClosureCaptureProbe {
            weak var value: ClosureCaptureProbe?
        }

        // 使用与 WorkspaceRootView 相同的 OpenWorkspaceSheetPresenter + 实例方法回调接线，
        // 同时用 ClosureCaptureProbe 显式验证 OpenWorkspaceSheetModel 不会保存逃逸的 onOpened 闭包。
        struct PresenterReleaseHost: View {
            @EnvironmentObject var sessionStore: SessionStore
            @StateObject private var openWorkspacePresenter = OpenWorkspaceSheetPresenter()
            @State private var selectedWorkspaceID: String?
            let recorder: ReleaseRecorder

            var body: some View {
                VStack {
                    Text("sessions:\(sessionStore.sessions.count)")
                    Text("selected:\(selectedWorkspaceID ?? "none")")
                    Button("Present Open Workspace") {
                        presentOpenWorkspaceSheet()
                    }
                    .accessibilityIdentifier("test.openWorkspace.present")
                }
                .sheet(item: $openWorkspacePresenter.presentation) { presentation in
                    let probe = ClosureCaptureProbe()
                    recorder.callbackProbes.append(WeakClosureCaptureProbe(value: probe))
                    return OpenWorkspaceSheet(model: presentation.model) { workspaceID in
                        _ = probe
                        selectWorkspace(id: workspaceID)
                    }
                }
            }

            private func presentOpenWorkspaceSheet() {
                let model = OpenWorkspaceSheetModel()
                recorder.createdModels.append(WeakOpenWorkspaceSheetModel(value: model))
                openWorkspacePresenter.present(model: model)
            }

            private func selectWorkspace(id: String) {
                selectedWorkspaceID = id
                recorder.openedWorkspaceIDs.append(id)
            }
        }

        _ = await waitUntil(timeout: .seconds(3)) {
            OpenWorkspaceSheetModel.liveInstanceCountForTesting == 0
        }
        let baselineLiveModelCount = OpenWorkspaceSheetModel.liveInstanceCountForTesting
        let recorder = ReleaseRecorder()
        let rootView = PresenterReleaseHost(recorder: recorder)
            .environmentObject(appStore)
            .environmentObject(sessionStore)
            .environmentObject(themeStore)
            .environment(\.horizontalSizeClass, .compact)

        let testWindow = makePhoneTestWindow(rootView: rootView)
        defer { testWindow.tearDown() }
        let window = testWindow.window

        let presentButtonReady = await waitUntil(timeout: .seconds(3)) {
            self.findAccessibilityElement(
                identifier: "test.openWorkspace.present",
                in: window
            ) != nil
        }
        XCTAssertTrue(presentButtonReady, "测试宿主呈现按钮应当可用")

        // 1. 打开 Sheet、触发 SessionStore 刷新并展开手动路径；在外部暂时强持有 model 的情况下点击取消，
        //    先证明关闭后 onOpened 闭包已释放（model 未持有 onOpened），再释放外部强引用验证 model 回收。
        XCTAssertTrue(
            activateAccessibilityElement(identifier: "test.openWorkspace.present", in: window),
            "首次应当能触发测试宿主弹出 Sheet"
        )

        let firstPresented = await waitUntil(timeout: .seconds(3)) {
            recorder.createdModels.count == 1
                && !recorder.callbackProbes.isEmpty
                && window.rootViewController?.presentedViewController?.view != nil
                && recorder.createdModels.first?.value?.browsePath == "/Users/me"
        }
        guard firstPresented else { return XCTFail("首次 OpenWorkspaceSheet 应当完成呈现并加载根目录") }

        let firstRecord = try XCTUnwrap(recorder.createdModels.first, "首次呈现后应当记录已创建的 model")
        var temporarilyRetainedFirstModel: OpenWorkspaceSheetModel? = firstRecord.value
        XCTAssertNotNil(temporarilyRetainedFirstModel)
        temporarilyRetainedFirstModel?.isManualPathExpanded = true
        temporarilyRetainedFirstModel?.updateManualPath("/Users/me/finance")
        sessionStore.objectWillChange.send()
        try? await Task.sleep(for: .milliseconds(200))

        XCTAssertTrue(
            activateAccessibilityElement(
                identifier: "workspace.open.cancel",
                in: window.rootViewController?.presentedViewController?.view
            ),
            "取消按钮应当可触发关闭"
        )

        let firstCallbackReleased = await waitUntil(timeout: .seconds(4)) {
            window.rootViewController?.presentedViewController == nil
                && recorder.callbackProbes.allSatisfy { $0.value == nil }
        }
        XCTAssertTrue(
            firstCallbackReleased,
            "关闭 Sheet 后即使模型本身仍存活，onOpened 闭包捕获对象也必须释放（证明模型未持有 onOpened）"
        )
        XCTAssertNotNil(temporarilyRetainedFirstModel)

        temporarilyRetainedFirstModel = nil
        let firstModelReleased = await waitUntil(timeout: .seconds(4)) {
            recorder.createdModels.first?.value == nil
                && OpenWorkspaceSheetModel.liveInstanceCountForTesting == baselineLiveModelCount
        }
        XCTAssertTrue(firstModelReleased, "点击取消关闭 Sheet 后，OpenWorkspaceSheetModel 必须被释放")
        XCTAssertNil(recorder.createdModels.first?.value)
        XCTAssertEqual(OpenWorkspaceSheetModel.liveInstanceCountForTesting, baselineLiveModelCount)

        // 2. 再次打开新 Sheet，通过界面提交成功打开路径：视图应回调 presenter、自动关闭并释放第二个 model。
        XCTAssertTrue(
            activateAccessibilityElement(identifier: "test.openWorkspace.present", in: window),
            "二次应当能触发测试宿主弹出 Sheet"
        )

        let secondPresented = await waitUntil(timeout: .seconds(3)) {
            recorder.createdModels.count == 2
                && window.rootViewController?.presentedViewController?.view != nil
                && recorder.createdModels.dropFirst().first?.value?.browsePath == "/Users/me"
        }
        guard secondPresented else { return XCTFail("再次打开的 OpenWorkspaceSheet 应当完成呈现") }
        do {
            let secondModel = try XCTUnwrap(
                recorder.createdModels.dropFirst().first?.value,
                "再次打开后应当记录第二个 model"
            )
            XCTAssertEqual(secondModel.path, "", "重新打开的 Sheet 应当拥有干净的空路径草稿")
            secondModel.isManualPathExpanded = true
            secondModel.updateManualPath("/Users/me/finance")
        }
        let submitReady = await waitUntil(timeout: .seconds(3)) {
            self.scrollPresentedSheetToBottom(in: window)
            guard let submit = self.findAccessibilityElement(
                identifier: "workspace.open.manualPath.submit",
                in: window.rootViewController?.presentedViewController?.view
            ) else {
                return false
            }
            return !submit.accessibilityTraits.contains(.notEnabled)
        }
        XCTAssertTrue(submitReady, "输入有效路径后提交按钮应当可用")

        XCTAssertTrue(
            activateAccessibilityElement(
                identifier: "workspace.open.manualPath.submit",
                in: window.rootViewController?.presentedViewController?.view
            ),
            "激活提交按钮应触发打开路径流程"
        )

        let secondReleased = await waitUntil(timeout: .seconds(4)) {
            recorder.openedWorkspaceIDs == ["proj-finance"]
                && window.rootViewController?.presentedViewController == nil
                && recorder.createdModels.dropFirst().first?.value == nil
                && recorder.callbackProbes.allSatisfy { $0.value == nil }
                && OpenWorkspaceSheetModel.liveInstanceCountForTesting == baselineLiveModelCount
        }
        XCTAssertEqual(recorder.openedWorkspaceIDs, ["proj-finance"])
        XCTAssertNil(window.rootViewController?.presentedViewController)
        XCTAssertTrue(secondReleased, "成功打开工作区后视图应自动关闭 Sheet 并释放 OpenWorkspaceSheetModel")
        XCTAssertNil(recorder.createdModels.dropFirst().first?.value)
        XCTAssertEqual(OpenWorkspaceSheetModel.liveInstanceCountForTesting, baselineLiveModelCount)
    }

    @MainActor
    func testWorkspaceRootViewReleasesOpenWorkspaceSheetModelsAcrossSubmitAndCancellations() async throws {
        let previousClipboardItems = UIPasteboard.general.items
        defer { UIPasteboard.general.items = previousClipboardItems }

        let rootResponse = DirectoryListResponse(
            path: "/Users/me",
            parentPath: "/Users",
            entries: [
                DirectoryEntry(name: "finance", path: "/Users/me/finance", isDir: true, canOpen: true, canBrowse: true),
            ],
            truncated: false
        )
        let openedWorkspace = AgentWorkspace(
            project: AgentProject(id: "proj-finance", name: "finance", path: "/Users/me/finance"),
            lastOpenedAt: Date()
        )
        let (appStore, sessionStore, client) = makeOpenWorkspaceTestStores(
            projectCount: 2,
            sessionCount: 2,
            openedWorkspaces: true,
            directoryListResults: [
                "": .success(rootResponse),
                "/Users/me": .success(rootResponse),
            ],
            resolveResults: [
                "/Users/me/finance": .success(openedWorkspace),
            ]
        )
        try await sessionStore.refreshWorkspaceCatalog()
        await sessionStore.refreshAppServerModelOptions()

        let suite = "WorkspaceRootOpenSheetReleaseTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let themeStore = ThemeStore(defaults: defaults)
        let appearanceStore = WorkspaceAppearanceStore(defaults: defaults)

        struct WeakOpenWorkspaceSheetModel {
            weak var value: OpenWorkspaceSheetModel?
        }

        var selectedWorkspaceChanges: [String?] = []
        var catalogRefreshFinished = false
        var observedModels: [WeakOpenWorkspaceSheetModel] = []
        var observedPresentationIDs = Set<UUID>()
        let openWorkspacePresenter = OpenWorkspaceSheetPresenter()
        _ = await waitUntil(timeout: .seconds(3)) {
            OpenWorkspaceSheetModel.liveInstanceCountForTesting == 0
        }
        let baselineLiveModelCount = OpenWorkspaceSheetModel.liveInstanceCountForTesting

        let workspaceRoot = WorkspaceRootView(
            selectedSessionRuntime: .constant(.codex),
            onStartSession: { _, _ in },
            onOpenSession: { _ in },
            embedsNavigationStack: true,
            appearanceStore: appearanceStore,
            openWorkspacePresenter: openWorkspacePresenter,
            initialWorkspaceID: "proj-0",
            bottomContentMargin: 118,
            onWorkspaceSelectionChange: { selectedWorkspaceID in
                selectedWorkspaceChanges.append(selectedWorkspaceID)
            },
            onCatalogRefreshEvent: { _, isFinished in
                if isFinished {
                    catalogRefreshFinished = true
                }
            }
        )
        let hostedRoot = workspaceRoot
            .environmentObject(appStore)
            .environmentObject(sessionStore)
            .environmentObject(themeStore)
            .environmentObject(appearanceStore)
            .environment(\.workbenchBottomChromeClearance, 118)
            .environment(\.workbenchHasCompactTabBar, true)
            .environment(\.workbenchHasBottomTabBar, true)
            .environment(\.horizontalSizeClass, .compact)

        let testWindow = makePhoneTestWindow(rootView: hostedRoot)
        defer { testWindow.tearDown() }
        let window = testWindow.window

        let workspaceStripReady = await waitUntil(timeout: .seconds(4)) {
            testWindow.enforcePhoneBoundsAndLayout()
            guard catalogRefreshFinished, sessionStore.sidebarProjects.count == 2 else {
                return false
            }
            let scrollViews = self.allDescendantViews(in: window).compactMap { $0 as? UIScrollView }
            let hasStripScroll = scrollViews.contains { !$0.isHidden && $0.bounds.height > 40 && $0.bounds.height <= 120 }
            let hasPagerOrDetailScroll = scrollViews.contains { !$0.isHidden && $0.bounds.height > 200 }
            guard hasStripScroll && hasPagerOrDetailScroll else {
                return false
            }
            guard let openDirectoryButton = self.findAccessibilityElement(
                identifier: "workspace.toolbar.openDirectory",
                in: window
            ) else {
                return false
            }
            return openDirectoryButton.accessibilityTraits.contains(.button)
                && !openDirectoryButton.accessibilityTraits.contains(.notEnabled)
        }
        XCTAssertTrue(workspaceStripReady, "生产 WorkspaceRootView 应当完成目录刷新并渲染可交互的打开目录胶囊按钮")
        let chip = try XCTUnwrap(
            findAccessibilityElement(identifier: "workspace.toolbar.openDirectory", in: window),
            "应当找到渲染出的打开目录胶囊按钮"
        )
        XCTAssertTrue(chip.isAccessibilityElement)
        XCTAssertEqual(chip.accessibilityLabel, L10n.text("ui.open_directory"))
        let windowFrame = UIAccessibility.convertToScreenCoordinates(window.bounds, in: window)
        XCTAssertTrue(windowFrame.contains(chip.accessibilityActivationPoint))
        XCTAssertGreaterThanOrEqual(chip.accessibilityFrame.width, WorkspaceStripLayout.chipHeight)
        XCTAssertGreaterThanOrEqual(chip.accessibilityFrame.height, WorkspaceStripLayout.chipHeight)
        XCTAssertNil(openWorkspacePresenter.presentation)
        XCTAssertEqual(OpenWorkspaceSheetModel.liveInstanceCountForTesting, baselineLiveModelCount)

        let activateOpenDirectoryChip: () -> Bool = {
            self.activateAccessibilityElement(
                identifier: "workspace.toolbar.openDirectory",
                in: window
            )
        }
        let recordPresentedModel: () -> Bool = {
            guard let presentation = openWorkspacePresenter.presentation else {
                return false
            }
            let inserted = observedPresentationIDs.insert(presentation.id).inserted
            observedModels.append(WeakOpenWorkspaceSheetModel(value: presentation.model))
            return inserted
        }

        // 1. 走生产 WorkspaceRootView 渲染出的打开目录胶囊按钮弹出 Sheet、提交有效路径并确认工作区切换与模型释放。
        XCTAssertTrue(
            activateOpenDirectoryChip(),
            "应能通过生产 WorkspaceRootView 渲染的打开目录按钮弹出 OpenWorkspaceSheet"
        )

        let firstSheetReady = await waitUntil(timeout: .seconds(4)) {
            guard let presentedView = window.rootViewController?.presentedViewController?.view else {
                return false
            }
            let toggle = self.findAccessibilityElement(
                identifier: "workspace.open.manualPath.toggle",
                in: presentedView
            )
            let currentOpen = self.findAccessibilityElement(
                identifier: "workspace.open.current",
                in: presentedView
            )
            let browseReady = currentOpen.map { !$0.accessibilityTraits.contains(.notEnabled) } ?? false
            return toggle != nil
                && browseReady
                && openWorkspacePresenter.presentation != nil
                && OpenWorkspaceSheetModel.liveInstanceCountForTesting > baselineLiveModelCount
        }
        guard firstSheetReady, recordPresentedModel() else {
            return XCTFail("首次 OpenWorkspaceSheet 应当完成加载并记录新模型")
        }
        XCTAssertNotNil(observedModels.last?.value, "Sheet 呈现期间当前模型弱引用应保持存活")

        // 模拟 Sheet 打开期间 SessionStore 轮询触发父层重绘。
        sessionStore.objectWillChange.send()
        try? await Task.sleep(for: .milliseconds(120))

        XCTAssertTrue(
            activateAccessibilityElement(
                identifier: "workspace.open.manualPath.toggle",
                in: window.rootViewController?.presentedViewController?.view
            ),
            "应能展开手动输入路径区"
        )

        let textFieldReady = await waitUntil(timeout: .seconds(3)) {
            self.scrollPresentedSheetToBottom(in: window)
            return self.findLiveManualPathTextField(in: window) != nil
        }
        XCTAssertTrue(textFieldReady, "展开后应当挂载手动路径输入框")

        let pasted = await pasteIntoLiveManualPathTextField("/Users/me/finance", in: window)
        XCTAssertTrue(pasted, "应当能向手动路径输入框粘贴路径")

        let submitReady = await waitUntil(timeout: .seconds(3)) {
            self.scrollPresentedSheetToBottom(in: window)
            guard let submit = self.findAccessibilityElement(
                identifier: "workspace.open.manualPath.submit",
                in: window.rootViewController?.presentedViewController?.view
            ) else {
                return false
            }
            return !submit.accessibilityTraits.contains(.notEnabled)
        }
        XCTAssertTrue(submitReady, "粘贴有效路径后提交按钮应当可用")

        let refresh = InitialLibrarySleepGate()
        defer { Task { await refresh.release() } }
        client.workspacePageHandler = { workspace, _ in
            if workspace.id == openedWorkspace.id { await refresh.wait(0) }
            return SessionsPage(sessions: [])
        }
        XCTAssertTrue(
            activateAccessibilityElement(
                identifier: "workspace.open.manualPath.submit",
                in: window.rootViewController?.presentedViewController?.view
            ),
            "激活提交按钮应触发打开目录"
        )

        let committedOpen = await waitUntil(timeout: .seconds(3)) {
            observedModels.last?.value?.isOpenCommitted == true && sessionStore.selectedProjectID == openedWorkspace.id
        }
        XCTAssertTrue(committedOpen, "An open committed before its page refresh must block interactive dismissal")
        XCTAssertEqual(observedModels.last?.value?.cancelOpenBeforeCommit(), false)
        XCTAssertFalse(selectedWorkspaceChanges.contains(openedWorkspace.id), "The presenter still awaits the open result")
        await refresh.release()

        let submittedAndReleased = await waitUntil(timeout: .seconds(4)) {
            selectedWorkspaceChanges.contains("proj-finance")
                && window.rootViewController?.presentedViewController == nil
                && openWorkspacePresenter.presentation == nil
                && observedModels.allSatisfy { $0.value == nil }
                && OpenWorkspaceSheetModel.liveInstanceCountForTesting == baselineLiveModelCount
        }
        XCTAssertTrue(selectedWorkspaceChanges.contains("proj-finance"), "提交成功后生产 WorkspaceRootView 应切换到新工作区")
        XCTAssertNil(window.rootViewController?.presentedViewController)
        XCTAssertNil(openWorkspacePresenter.presentation)
        XCTAssertEqual(observedModels.count, 1)
        XCTAssertNil(observedModels.first?.value, "提交关闭 Sheet 后，当前呈现的 OpenWorkspaceSheetModel 弱引用必须释放")
        XCTAssertTrue(
            submittedAndReleased,
            "成功提交关闭 Sheet 后，生产 WorkspaceRootView 不应滞留任何 OpenWorkspaceSheetModel（当前 \(OpenWorkspaceSheetModel.liveInstanceCountForTesting)，基线 \(baselineLiveModelCount)）"
        )
        XCTAssertEqual(OpenWorkspaceSheetModel.liveInstanceCountForTesting, baselineLiveModelCount)

        // 2. 连续三次通过真实按钮打开并取消 Sheet，确认每个模型的弱引用归零且活对象数回到基线。
        for attempt in 1...3 {
            XCTAssertTrue(
                activateOpenDirectoryChip(),
                "第 \(attempt) 次应能通过渲染的打开目录按钮打开 Sheet"
            )

            let presented = await waitUntil(timeout: .seconds(4)) {
                guard let presentedView = window.rootViewController?.presentedViewController?.view else {
                    return false
                }
                let cancel = self.findAccessibilityElement(
                    identifier: "workspace.open.cancel",
                    in: presentedView
                )
                let currentOpen = self.findAccessibilityElement(
                    identifier: "workspace.open.current",
                    in: presentedView
                )
                let browseReady = currentOpen.map { !$0.accessibilityTraits.contains(.notEnabled) } ?? false
                return cancel != nil
                    && browseReady
                    && openWorkspacePresenter.presentation != nil
                    && OpenWorkspaceSheetModel.liveInstanceCountForTesting > baselineLiveModelCount
            }
            guard presented, recordPresentedModel() else {
                return XCTFail("第 \(attempt) 次打开的 Sheet 应当完成呈现并记录新模型")
            }
            XCTAssertNotNil(observedModels.last?.value, "第 \(attempt) 次 Sheet 呈现期间当前模型弱引用应保持存活")

            // 在 Sheet 打开期间触发父层刷新，取消后不再触发任何额外刷新，验证不会滞留最后一次 model。
            sessionStore.objectWillChange.send()
            try? await Task.sleep(for: .milliseconds(100))

            XCTAssertTrue(
                activateAccessibilityElement(
                    identifier: "workspace.open.cancel",
                    in: window.rootViewController?.presentedViewController?.view
                ),
                "第 \(attempt) 次应能通过取消关闭 Sheet"
            )

            let cancelledAndReleased = await waitUntil(timeout: .seconds(4)) {
                window.rootViewController?.presentedViewController == nil
                    && openWorkspacePresenter.presentation == nil
                    && observedModels.allSatisfy { $0.value == nil }
                    && OpenWorkspaceSheetModel.liveInstanceCountForTesting == baselineLiveModelCount
            }
            XCTAssertNil(window.rootViewController?.presentedViewController, "第 \(attempt) 次取消后 Sheet 应当关闭")
            XCTAssertNil(openWorkspacePresenter.presentation, "第 \(attempt) 次取消后 presenter 不应滞留 presentation")
            XCTAssertNil(observedModels.last?.value, "第 \(attempt) 次取消关闭 Sheet 后，当前 OpenWorkspaceSheetModel 弱引用必须释放")
            XCTAssertTrue(
                cancelledAndReleased,
                "第 \(attempt) 次取消关闭 Sheet 后，OpenWorkspaceSheetModel 活对象数必须回到基线（当前 \(OpenWorkspaceSheetModel.liveInstanceCountForTesting)，基线 \(baselineLiveModelCount)）"
            )
            XCTAssertEqual(OpenWorkspaceSheetModel.liveInstanceCountForTesting, baselineLiveModelCount)
        }
        XCTAssertEqual(observedModels.count, 4)
        XCTAssertEqual(observedPresentationIDs.count, 4)
        XCTAssertTrue(observedModels.allSatisfy { $0.value == nil })
    }

    @MainActor
    func testOpenWorkspaceSheetRenderedManualPathSurvivesPasteAndSessionStorePolling() async throws {
        let previousClipboardItems = UIPasteboard.general.items
        defer { UIPasteboard.general.items = previousClipboardItems }

        let rootResponse = DirectoryListResponse(
            path: "/Users/me",
            parentPath: "/Users",
            entries: (0..<12).map { index in
                DirectoryEntry(
                    name: "folder-\(index)",
                    path: "/Users/me/folder-\(index)",
                    isDir: true,
                    canOpen: true,
                    canBrowse: true
                )
            },
            truncated: false
        )
        let childResponse = DirectoryListResponse(
            path: "/Users/me/folder-0",
            parentPath: "/Users/me",
            entries: [
                DirectoryEntry(name: "sub", path: "/Users/me/folder-0/sub", isDir: true, canOpen: true, canBrowse: true),
            ],
            truncated: false
        )
        let openedWorkspace = AgentWorkspace(
            project: AgentProject(id: "proj-finance", name: "finance", path: "/Users/me/finance"),
            lastOpenedAt: Date()
        )
        let (appStore, sessionStore, client) = makeOpenWorkspaceTestStores(
            directoryListResults: [
                "": .success(rootResponse),
                "/Users/me": .success(rootResponse),
                "/Users/me/folder-0": .success(childResponse),
            ],
            resolveResults: [
                "/Users/me/finance": .success(openedWorkspace),
            ]
        )
        let themeStore = ThemeStore(defaults: UserDefaults(suiteName: "OpenWorkspaceSheetTest.\(UUID().uuidString)")!)
        themeStore.codeFontPreset = .menlo

        final class SheetPresenterState: ObservableObject {
            @Published var presentation: OpenWorkspaceSheetPresentation?
            var openedWorkspaceIDs: [String] = []
        }

        struct ParentObservingHost: View {
            @EnvironmentObject var sessionStore: SessionStore
            @ObservedObject var presenter: SheetPresenterState

            var body: some View {
                VStack {
                    Text("sessions:\(sessionStore.sessions.count)")
                }
                .sheet(item: $presenter.presentation) { presentation in
                    OpenWorkspaceSheet(model: presentation.model) { workspaceID in
                        presenter.openedWorkspaceIDs.append(workspaceID)
                    }
                }
            }
        }

        let presenter = SheetPresenterState()
        let presentation = OpenWorkspaceSheetPresentation()
        presenter.presentation = presentation

        let rootView = ParentObservingHost(presenter: presenter)
            .environmentObject(appStore)
            .environmentObject(sessionStore)
            .environmentObject(themeStore)
            .environment(\.horizontalSizeClass, .compact)

        let testWindow = makePhoneTestWindow(rootView: rootView)
        defer { testWindow.tearDown() }
        let window = testWindow.window

        let sheetPresented = await waitUntil(timeout: .seconds(3)) {
            window.rootViewController?.presentedViewController?.view != nil
                && presentation.model.browsePath == "/Users/me"
        }
        XCTAssertTrue(sheetPresented, "OpenWorkspaceSheet 应当已呈现")

        presentation.model.isManualPathExpanded = true
        let initialFieldMounted = await waitUntil(timeout: .seconds(3)) {
            self.scrollPresentedSheetToBottom(in: window)
            return self.findLiveManualPathTextField(in: window) != nil
        }
        XCTAssertTrue(initialFieldMounted, "展开手动输入路径后应当挂载稳定输入框")

        let initialTextField = try XCTUnwrap(
            findLiveManualPathTextField(in: window),
            "展开手动输入路径后应当挂载稳定输入框"
        )
        XCTAssertEqual(initialTextField.font?.fontName, "Menlo-Regular")
        XCTAssertEqual(initialTextField.attributedPlaceholder?.attribute(.font, at: 0, effectiveRange: nil) as? UIFont, initialTextField.font)
        if let submitBeforePaste = findAccessibilityElement(
            identifier: "workspace.open.manualPath.submit",
            in: window.rootViewController?.presentedViewController?.view
        ) {
            XCTAssertTrue(
                submitBeforePaste.accessibilityTraits.contains(.notEnabled),
                "粘贴路径前手动提交按钮应当禁用"
            )
        }

        initialTextField.becomeFirstResponder()
        try? await Task.sleep(for: .milliseconds(150))
        UIPasteboard.general.string = "/Users/me/finance"
        initialTextField.paste(nil)
        let pasteSynced = await waitUntil(timeout: .seconds(2)) {
            presentation.model.path == "/Users/me/finance"
                && initialTextField.text == "/Users/me/finance"
        }
        XCTAssertTrue(pasteSynced, "粘贴后模型与输入框都应立即同步路径")
        XCTAssertEqual(presentation.model.path, "/Users/me/finance")
        XCTAssertEqual(initialTextField.text, "/Users/me/finance")
        XCTAssertTrue(presentation.model.canOpenTypedPath)

        themeStore.codeFontPreset = .systemMono
        // 连续触发父层观察到的 SessionStore 轮询更新与目录刷新，验证输入框内容不被清空。
        for tick in 0..<3 {
            sessionStore.sessions.append(
                AgentSession(
                    id: "tick-\(tick)",
                    projectID: "proj-0",
                    project: "project-0",
                    dir: "/Users/me/code/project-0",
                    title: "Tick \(tick)",
                    status: SessionStatus.completed.rawValue,
                    source: "codex",
                    runtimeProvider: "codex",
                    resumeID: "tick-\(tick)",
                    createdAt: Date(),
                    updatedAt: Date()
                )
            )
            sessionStore.objectWillChange.send()
            try await sessionStore.refreshWorkspaceCatalog()
            try? await Task.sleep(for: .milliseconds(120))
        }
        await presentation.model.browse(to: "/Users/me/folder-0")

        // 从当前呈现窗口重新定位正在显示的输入框，而不是读取可能已脱离窗口的旧实例。
        let fieldPresentAfterBrowse = await waitUntil(timeout: .seconds(3)) {
            self.scrollPresentedSheetToBottom(in: window)
            return self.findLiveManualPathTextField(in: window) != nil
        }
        XCTAssertTrue(fieldPresentAfterBrowse, "目录切换后当前窗口中仍应呈现手动路径输入框")
        let liveFieldAfterBrowse = try XCTUnwrap(findLiveManualPathTextField(in: window))
        XCTAssertTrue(liveFieldAfterBrowse.window === window)
        XCTAssertFalse(liveFieldAfterBrowse.isHidden)
        XCTAssertGreaterThan(liveFieldAfterBrowse.alpha, 0.01)
        XCTAssertGreaterThan(liveFieldAfterBrowse.bounds.height, 0)
        XCTAssertEqual(liveFieldAfterBrowse.text, "/Users/me/finance")
        XCTAssertEqual(liveFieldAfterBrowse.font, UIFont.monospacedSystemFont(ofSize: themeStore.scaledFontSize(13), weight: .regular))

        // 触发一次真实的折叠卸载再展开重建，确保替换后的新 UITextField 仍可见地显示已粘贴路径且提交按钮可点。
        presentation.model.isManualPathExpanded = false
        let fieldUnmounted = await waitUntil(timeout: .seconds(3)) {
            self.findLiveManualPathTextField(in: window) == nil && initialTextField.window == nil
        }
        XCTAssertTrue(fieldUnmounted, "折叠手动路径区后原 UITextField 应当从窗口卸载")

        presentation.model.isManualPathExpanded = true
        let remountedReady = await waitUntil(timeout: .seconds(3)) {
            self.scrollPresentedSheetToBottom(in: window)
            guard let field = self.findLiveManualPathTextField(in: window) else {
                return false
            }
            return field !== initialTextField && field.bounds.height > 0
        }
        XCTAssertTrue(remountedReady, "重新展开后应当挂载新的可见 UITextField 实例")

        let remountedTextField = try XCTUnwrap(
            findLiveManualPathTextField(in: window),
            "重新展开后应当能从当前窗口重新找到手动路径输入框"
        )
        XCTAssertTrue(remountedTextField !== initialTextField, "重建后的输入框必须是新的 UITextField 实例")
        XCTAssertTrue(remountedTextField.window === window)
        XCTAssertFalse(remountedTextField.isHidden)
        XCTAssertGreaterThan(remountedTextField.alpha, 0.01)
        XCTAssertGreaterThan(remountedTextField.bounds.height, 0)
        XCTAssertEqual(remountedTextField.text, "/Users/me/finance")

        let submitReady = await waitUntil(timeout: .seconds(3)) {
            self.scrollPresentedSheetToBottom(in: window)
            guard let submit = self.findAccessibilityElement(
                identifier: "workspace.open.manualPath.submit",
                in: window.rootViewController?.presentedViewController?.view
            ) else {
                return false
            }
            return !submit.accessibilityTraits.contains(.notEnabled)
                && !submit.accessibilityFrame.isEmpty
        }
        XCTAssertTrue(submitReady, "重新展开后应当能从当前窗口找到可用的手动路径提交按钮")
        let submitButton = try XCTUnwrap(
            findAccessibilityElement(
                identifier: "workspace.open.manualPath.submit",
                in: window.rootViewController?.presentedViewController?.view
            ),
            "重新展开后应当能从当前窗口找到手动路径提交按钮"
        )
        XCTAssertTrue(submitButton.accessibilityTraits.contains(.button))
        XCTAssertFalse(
            submitButton.accessibilityTraits.contains(.notEnabled),
            "替换后的输入框已有有效粘贴路径，提交按钮必须处于可点状态"
        )
        XCTAssertFalse(submitButton.accessibilityFrame.isEmpty)

        XCTAssertEqual(presentation.model.path, "/Users/me/finance")
        XCTAssertTrue(presentation.model.isManualPathExpanded)
        XCTAssertTrue(presentation.model.canOpenTypedPath)
        XCTAssertEqual(client.requestedDirectoryPaths, ["", "/Users/me/folder-0"])

        XCTAssertTrue(submitButton.accessibilityActivate(), "可点提交按钮应能直接提交已粘贴路径")
        let openedFromSubmit = await waitUntil(timeout: .seconds(3)) {
            presenter.openedWorkspaceIDs == ["proj-finance"]
        }
        XCTAssertTrue(openedFromSubmit, "激活提交按钮后应打开粘贴的工作区路径")
    }

    @MainActor
    func testOpenWorkspaceManualPathTextFieldUpdateGuardPreservesActiveText() async throws {
        let previousClipboardItems = UIPasteboard.general.items
        defer { UIPasteboard.general.items = previousClipboardItems }

        final class ManualPathFieldHostState: ObservableObject {
            @Published var text = ""
            @Published var placeholder = "/Users/me/finance"
            @Published var isMounted = true
            @Published var remountID = UUID()
        }

        struct ManualPathFieldHostView: View {
            @ObservedObject var state: ManualPathFieldHostState

            var body: some View {
                VStack {
                    if state.isMounted {
                        OpenWorkspaceManualPathTextField(
                            placeholder: state.placeholder,
                            text: $state.text,
                            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                            textColor: .label,
                            placeholderColor: .secondaryLabel,
                            onFocusChange: { _ in },
                            onSubmit: {}
                        )
                        .id(state.remountID)
                        .frame(height: 44)
                    }
                }
                .padding()
            }
        }

        let state = ManualPathFieldHostState()
        let testWindow = makePhoneTestWindow(rootView: ManualPathFieldHostView(state: state))
        defer { testWindow.tearDown() }
        let window = testWindow.window

        let mounted = await waitUntil(timeout: .seconds(2)) {
            self.findLiveManualPathTextField(in: window, searchRoot: window) != nil
        }
        XCTAssertTrue(mounted, "托管的 OpenWorkspaceManualPathTextField 应当完成挂载")

        let textField = try XCTUnwrap(findLiveManualPathTextField(in: window, searchRoot: window))
        textField.becomeFirstResponder()
        try? await Task.sleep(for: .milliseconds(100))

        // 1. 真实粘贴走生产 Coordinator，立即同步到 SwiftUI Binding。
        UIPasteboard.general.string = "/Users/me/finance"
        textField.paste(nil)
        let pasted = await waitUntil(timeout: .seconds(2)) {
            state.text == "/Users/me/finance" && textField.text == "/Users/me/finance"
        }
        XCTAssertTrue(pasted)
        XCTAssertEqual(state.text, "/Users/me/finance")
        XCTAssertEqual(textField.text, "/Users/me/finance")

        // 2. 模拟 UIKit 局部编辑尚未回传时外部触发无关重绘（binding 仍等于 lastSyncedText）：
        // 生产 updateUIView 必须实际执行（以 placeholder 更新为证），且不得把输入框回写成旧值。
        textField.text = "/Users/me/finance/in-progress"
        state.placeholder = "redraw-guard-check"
        let guardRedrawApplied = await waitUntil(timeout: .seconds(2)) {
            textField.attributedPlaceholder?.string == "redraw-guard-check"
        }
        XCTAssertTrue(guardRedrawApplied, "SwiftUI 应调用生产 updateUIView 刷新占位符")
        XCTAssertEqual(
            textField.text,
            "/Users/me/finance/in-progress",
            "binding 未偏离 lastSyncedText 时，生产 updateUIView 不应覆盖当前编辑中的文本"
        )

        // 3. IME 组合态（markedTextRange != nil）下，即使外部修改 binding，生产 updateUIView 也不得打断组合输入。
        textField.text = "/Users/me/"
        textField.sendActions(for: .editingChanged)
        _ = await waitUntil(timeout: .seconds(2)) { state.text == "/Users/me/" }
        textField.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0))
        XCTAssertNotNil(textField.markedTextRange, "输入框应处于 IME 组合态")

        state.text = "/Users/me/external-during-ime"
        state.placeholder = "redraw-ime-guard"
        let imeRedrawApplied = await waitUntil(timeout: .seconds(2)) {
            textField.attributedPlaceholder?.string == "redraw-ime-guard"
        }
        XCTAssertTrue(imeRedrawApplied, "IME 组合态期间生产 updateUIView 应当已执行")
        XCTAssertNotNil(textField.markedTextRange)
        XCTAssertNotEqual(
            textField.text,
            "/Users/me/external-during-ime",
            "存在 markedTextRange 时，生产 updateUIView 不得覆写输入框文本"
        )

        textField.unmarkText()
        let unmarked = await waitUntil(timeout: .seconds(2)) { textField.markedTextRange == nil }
        XCTAssertTrue(unmarked)

        // 4. 外部通过 binding 改写和清空文本时，生产 updateUIView 必须同步 UIKit 文本并更新 lastSyncedText。
        state.text = "/Users/me/finance"
        state.placeholder = "redraw-external-set"
        let externalSetApplied = await waitUntil(timeout: .seconds(2)) {
            textField.attributedPlaceholder?.string == "redraw-external-set"
                && textField.text == "/Users/me/finance"
        }
        XCTAssertTrue(externalSetApplied, "外部更新 binding 时生产 updateUIView 应写回 UITextField")

        state.text = ""
        state.placeholder = "redraw-external-clear"
        let externalClearApplied = await waitUntil(timeout: .seconds(2)) {
            textField.attributedPlaceholder?.string == "redraw-external-clear"
                && textField.text == ""
        }
        XCTAssertTrue(externalClearApplied, "外部清空 binding 时生产 updateUIView 应清空 UITextField")
        XCTAssertEqual(textField.text, "")

        // 清空后重新粘贴同一个路径：若生产 updateUIView 漏更新 lastSyncedText，此处会静默丢弃粘贴。
        UIPasteboard.general.string = "/Users/me/finance"
        textField.paste(nil)
        let repasted = await waitUntil(timeout: .seconds(2)) {
            state.text == "/Users/me/finance" && textField.text == "/Users/me/finance"
        }
        XCTAssertTrue(repasted, "外部清空后再次粘贴同一路径必须仍能写回 binding")

        // 5. 触发真实卸载并重建后，新建的 UITextField 必须从生产 makeUIView 恢复当前 binding 文本。
        //    先让旧输入框退出第一响应者并卸载，避免 iOS 27 在仅修改 .id 且输入框仍聚焦时延迟移除旧视图。
        textField.resignFirstResponder()
        state.isMounted = false
        let unmounted = await waitUntil(timeout: .seconds(2)) {
            self.findLiveManualPathTextField(in: window, searchRoot: window) == nil
                && textField.window == nil
        }
        XCTAssertTrue(unmounted, "卸载后原 UITextField 应当从窗口移除")

        state.remountID = UUID()
        state.isMounted = true
        let remounted = await waitUntil(timeout: .seconds(2)) {
            guard let live = self.findLiveManualPathTextField(in: window, searchRoot: window) else {
                return false
            }
            return live !== textField && live.bounds.height > 0
        }
        XCTAssertTrue(remounted, "修改视图 id 并重新挂载后应挂载新的 UITextField 实例")
        let replacementField = try XCTUnwrap(findLiveManualPathTextField(in: window, searchRoot: window))
        XCTAssertTrue(replacementField !== textField)
        XCTAssertEqual(replacementField.text, "/Users/me/finance")
    }

    // MARK: - #1108 iPhone 工作区 Tab 底部边距与安全区避让回归测试

    func testWorkspaceBottomContentMarginPolicyAcrossCompactAndWideLayouts() {
        // iPhone 13 底部 Tab 栏（34pt home indicator -> 118pt clearance），无浮起 FAB。
        XCTAssertEqual(
            WorkspaceBottomContentMarginPolicy.resolvedMargin(
                explicitMargin: 118,
                hasCompactTabBar: true,
                hasBottomTabBar: true,
                environmentClearance: 118,
                includesFloatingActionButtonAllowance: true
            ),
            118
        )
        XCTAssertEqual(
            WorkspaceBottomContentMarginPolicy.resolvedMargin(
                explicitMargin: 118,
                hasCompactTabBar: true,
                hasBottomTabBar: true,
                environmentClearance: 118,
                includesFloatingActionButtonAllowance: false
            ),
            118
        )

        // iPhone SE 底部 Tab 栏（0pt home indicator -> 104pt clearance）。
        XCTAssertEqual(
            WorkspaceBottomContentMarginPolicy.resolvedMargin(
                explicitMargin: 104,
                hasCompactTabBar: true,
                hasBottomTabBar: true,
                environmentClearance: 104,
                includesFloatingActionButtonAllowance: true
            ),
            104
        )
        XCTAssertEqual(
            WorkspaceBottomContentMarginPolicy.resolvedMargin(
                explicitMargin: 104,
                hasCompactTabBar: true,
                hasBottomTabBar: true,
                environmentClearance: 104,
                includesFloatingActionButtonAllowance: false
            ),
            104
        )

        // 未显式传入但处于底部 Tab 栏时回落到环境 clearance。
        XCTAssertEqual(
            WorkspaceBottomContentMarginPolicy.resolvedMargin(
                explicitMargin: nil,
                hasCompactTabBar: true,
                hasBottomTabBar: true,
                environmentClearance: 118,
                includesFloatingActionButtonAllowance: false
            ),
            118
        )

        // iPadOS 26 顶部 Tab 栏：不预留底部 Tab 高度，候选列表仅保留常规 24pt，详情页仅追加 FAB 让位高度。
        XCTAssertEqual(
            WorkspaceBottomContentMarginPolicy.resolvedMargin(
                explicitMargin: WorkbenchPageLayout.regularPadding,
                hasCompactTabBar: true,
                hasBottomTabBar: false,
                environmentClearance: WorkbenchPageLayout.regularPadding,
                includesFloatingActionButtonAllowance: false
            ),
            WorkbenchPageLayout.regularPadding
        )
        XCTAssertEqual(
            WorkspaceBottomContentMarginPolicy.resolvedMargin(
                explicitMargin: WorkbenchPageLayout.regularPadding,
                hasCompactTabBar: true,
                hasBottomTabBar: false,
                environmentClearance: WorkbenchPageLayout.regularPadding,
                includesFloatingActionButtonAllowance: true
            ),
            WorkbenchPageLayout.regularPadding + WorkspaceSessionFabMetrics.contentBottomAllowance
        )

        // 宽屏无 Tab 栏布局：不因默认环境 clearance 制造大块空白。
        XCTAssertEqual(
            WorkspaceBottomContentMarginPolicy.resolvedMargin(
                explicitMargin: nil,
                hasCompactTabBar: false,
                hasBottomTabBar: false,
                environmentClearance: 118,
                includesFloatingActionButtonAllowance: false
            ),
            WorkbenchPageLayout.regularPadding
        )
        XCTAssertEqual(
            WorkspaceBottomContentMarginPolicy.resolvedMargin(
                explicitMargin: nil,
                hasCompactTabBar: false,
                hasBottomTabBar: false,
                environmentClearance: 118,
                includesFloatingActionButtonAllowance: true
            ),
            WorkbenchPageLayout.regularPadding + WorkspaceSessionFabMetrics.contentBottomAllowance
        )
    }

    @MainActor
    func testCompactPhoneWorkspacesTabClearsBottomTabBarForBothSessionsAndSuggestions() async throws {
        let sessionGap = try await measureWorkspaceBottomGap(openedWorkspaces: true, lastElementID: "workspace.session.sess-18")
        let suggestionGap = try await measureWorkspaceBottomGap(openedWorkspaces: false, lastElementID: "workspace.suggestions.footer")
        // 方案 B 紧凑单画布取消底部 4 Tab 栏并移除旧浮起 FAB，改为底部三段浮栏（.safeAreaInset ~64pt + 常规 24pt 留白）：
        // 两类页面底部都应干净让开三段浮栏，且不再叠加旧底栏/FAB 双重空洞。
        for (page, gap) in [("Sessions", sessionGap), ("Suggestions", suggestionGap)] {
            XCTAssertGreaterThanOrEqual(gap, 60, "\(page): bottom content must clear the floating compact bottom dock")
            XCTAssertLessThanOrEqual(gap, 140, "\(page): bottom content must not double-reserve legacy tab bar or FAB space")
        }
    }

    @MainActor
    func testCodexDirectoryScopeLinkOpensUnfilteredSessions() async throws {
        let (appStore, sessionStore, _) = makeOpenWorkspaceTestStores()
        try await sessionStore.refreshWorkspaceCatalog()
        await sessionStore.refreshAppServerModelOptions()
        let suite = "WorkspaceDirectoryScopeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferenceKey = WorkspaceSessionRuntimeChoice.preferenceKey
        let browseDefaultKey = WorkspaceSessionBrowseScope.defaultShowAllRuntimesPreferenceKey
        defaults.set(WorkspaceSessionRuntimeChoice.codex.rawValue, forKey: preferenceKey)
        defaults.set(false, forKey: browseDefaultKey)
        var route = WorkbenchRestorationRoute.workspaces
        // 宽屏 iPad 保持「仅显示当前目录 · 查看全部会话」入口；紧凑单画布已由顶部固定「全部」承担。
        let root = makeWorkbenchShell(
            appStore: appStore, sessionStore: sessionStore, defaults: defaults,
            route: Binding(get: { route }, set: { route = $0 }),
            interfaceIdiom: .pad, sizeClass: .regular
        )
        .environment(\.accessibilityEnabled, true)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let size = CGSize(width: 1_366, height: 1_024)
        window.frame = CGRect(origin: .zero, size: size)
        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        let buttonID = "workspace.viewAllSessions"
        let showsScopeLink = await waitUntil(timeout: .seconds(4)) {
            window.frame = CGRect(origin: .zero, size: size)
            host.view.frame = window.bounds
            window.layoutIfNeeded()
            return self.findAccessibilityElement(identifier: buttonID, in: window) != nil
        }
        XCTAssertTrue(showsScopeLink)
        XCTAssertNotNil(findAccessibilityElement(identifier: "workspace.currentDirectorySessions", in: window))
        sessionStore.sessionSearchQuery = "previous session filter"
        XCTAssertTrue(activateAccessibilityElement(identifier: buttonID, in: window))
        let clearedFilters = await waitUntil(timeout: .seconds(4)) {
            window.layoutIfNeeded()
            return route == .sessions && sessionStore.sessionSearchQuery.isEmpty
        }
        XCTAssertTrue(clearedFilters)
        XCTAssertEqual(defaults.string(forKey: preferenceKey), WorkspaceSessionRuntimeChoice.codex.rawValue)
        XCTAssertEqual(defaults.object(forKey: browseDefaultKey) as? Bool, false)
    }

    @MainActor
    func testWidePadSidebarUpdatesDeviceShortcutWhenWindowRotates() async throws {
        let (appStore, sessionStore, _) = makeOpenWorkspaceTestStores()
        try await sessionStore.refreshWorkspaceCatalog()
        let suite = "WorkspaceRotation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = makeWorkbenchShell(
            appStore: appStore, sessionStore: sessionStore, defaults: defaults,
            route: .constant(.workspaces), interfaceIdiom: .pad, sizeClass: .regular
        )
        .environment(\.accessibilityEnabled, true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: root)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }

        // 两个方向都有侧栏，不能借侧栏消失间接满足断言。
        for landscape in [true, false, true] {
            let size = landscape ? CGSize(width: 1_366, height: 1_024) : CGSize(width: 1_024, height: 1_366)
#if targetEnvironment(macCatalyst)
            let expectsMenu = true
#else
            let expectsMenu = landscape
#endif
            let updated = await waitUntil(timeout: .seconds(4)) {
                window.frame = CGRect(origin: .zero, size: size)
                host.view.frame = window.bounds
                window.layoutIfNeeded()
                guard self.findAccessibilityElement(identifier: "sidebar.devices", in: window) != nil,
                      self.findAccessibilityElement(identifier: "workspace.toolbar.openDirectory", in: window) != nil
                else { return false }
                let menu = self.findAccessibilityElement(identifier: "hostSwitcher.sidebar.menu", in: window)
                return (menu != nil) == expectsMenu
            }
            XCTAssertTrue(updated, "窗口 \(size) 应保留工作区和设备页，菜单可见性应为 \(expectsMenu)")
        }
    }

    // MARK: - Test Helpers

    @MainActor
    private func makeWorkbenchShell(
        appStore: AppStore, sessionStore: SessionStore, defaults: UserDefaults,
        route: Binding<WorkbenchRestorationRoute>,
        interfaceIdiom: UIUserInterfaceIdiom? = nil,
        sizeClass: UserInterfaceSizeClass = .compact
    ) -> some View {
        let keychain = TestKeychainOperations()
        return UnifiedWorkbenchShell(
            showingInspector: .constant(false),
            restorationRoute: route,
            interfaceIdiom: interfaceIdiom
        )
        .environment(\.horizontalSizeClass, sizeClass)
        .defaultAppStorage(defaults)
        .environmentObject(appStore)
        .environmentObject(sessionStore)
        .environmentObject(sessionStore.conversationStore)
        .environmentObject(sessionStore.logStore)
        .environmentObject(SessionContextStore())
        .environmentObject(ThemeStore(defaults: defaults))
        .environmentObject(WorkspaceAppearanceStore(defaults: defaults))
        .environmentObject(SessionNotificationResponseAdapter())
        .environmentObject(HostStatusStore())
        .environmentObject(TailcatExperimentController(appStore: appStore))
        .environmentObject(LockScreenApprovalStore(
            defaults: defaults,
            ticketStore: PushTicketStore(keychain: keychain),
            identityStore: PushInstallationIdentityStore(keychain: keychain)
        ))
        .environmentObject(ManagedConnectionEntitlementStore(
            storeKit: LiveManagedConnectionStoreKitClient(),
            entitlementAPI: LiveManagedConnectionEntitlementAPIClient()
        ))
    }

    @MainActor
    private func measureWorkspaceBottomGap(openedWorkspaces: Bool, lastElementID: String) async throws -> CGFloat {
        let (appStore, sessionStore, _) = makeOpenWorkspaceTestStores(
            projectCount: openedWorkspaces ? 1 : 20,
            sessionCount: openedWorkspaces ? 19 : 0,
            openedWorkspaces: openedWorkspaces
        )
        try await sessionStore.refreshWorkspaceCatalog()
        await sessionStore.refreshAppServerModelOptions()
        let suite = "WorkspaceTabInsetTest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(WorkspaceSessionRuntimeChoice.codex.rawValue, forKey: WorkspaceSessionRuntimeChoice.preferenceKey)
        defaults.set(false, forKey: WorkspaceSessionBrowseScope.defaultShowAllRuntimesPreferenceKey)
        let root = makeWorkbenchShell(
            appStore: appStore, sessionStore: sessionStore, defaults: defaults,
            route: .constant(.workspaces), interfaceIdiom: .phone
        )
        let testWindow = makePhoneTestWindow(rootView: root)
        defer { testWindow.tearDown() }
        let window = testWindow.window
        var bottomGap: CGFloat?
        var sawTabBar = false
        _ = await waitUntil(timeout: .seconds(4)) {
            testWindow.enforcePhoneBoundsAndLayout()
            let views = self.allDescendantViews(in: window).filter { self.isEffectivelyVisible($0) }
            sawTabBar = !views.compactMap({ $0 as? UITabBar }).isEmpty
            guard !sawTabBar,
                  let scroll = views.compactMap({ $0 as? UIScrollView })
                    .filter({
                        $0.bounds.height > 200
                            && $0.contentSize.height > $0.bounds.height
                            && window.bounds.intersection($0.convert($0.bounds, to: window)).width > 1
                    })
                    .max(by: { $0.contentSize.height < $1.contentSize.height }) else { return false }
            let bottom = max(-scroll.adjustedContentInset.top,
                             scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            if abs(scroll.contentOffset.y - bottom) > 0.5 {
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: bottom), animated: false)
                return false
            }
            guard let last = self.findAccessibilityElement(identifier: lastElementID, in: window),
                  last.accessibilityFrame.height > 0 else { return false }
            let lastFrame = window.convert(last.accessibilityFrame, from: window.screen.coordinateSpace)
            // 紧凑单画布第 0 页为「全部」，等待分页定位到目标项目/候选页进入当前视口后再度量底距。
            guard lastFrame.minX >= -1, lastFrame.maxX <= window.bounds.width + 1 else { return false }
            let safeBottomY = window.bounds.maxY - window.safeAreaInsets.bottom
            bottomGap = safeBottomY - lastFrame.maxY
            return true
        }
        XCTAssertFalse(sawTabBar, "Compact single-canvas phone layout must not mount a bottom UITabBar")
        return try XCTUnwrap(bottomGap, "Expected the last workspace element: \(lastElementID)")
    }

    @MainActor
    private func makeOpenWorkspaceTestStores(
        projectCount: Int = 2,
        sessionCount: Int = 2,
        openedWorkspaces: Bool = true,
        directoryListResults: [String: Result<DirectoryListResponse, Error>] = [:],
        resolveResults: [String: Result<AgentWorkspace, Error>] = [:],
        resolveWorkspaceHandler: ((String) async throws -> AgentWorkspace)? = nil
    ) -> (AppStore, SessionStore, MockSessionStoreClient) {
        let suite = "WorkspaceStripPresentationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let appStore = AppStore(defaults: defaults, tokenStore: TokenStore(keychain: TestKeychainOperations()))
        appStore.endpoint = "http://demo-mac.local:8787"
        appStore.token = "test-token"

        let projects = (0..<projectCount).map { index in
            AgentProject(id: "proj-\(index)", name: "project-\(index)", path: "/Users/me/code/project-\(index)")
        }
        let now = Date()
        let sessions = (0..<sessionCount).map { (index: Int) -> AgentSession in
            let project = projects[0]
            let sessionID = "sess-\(index)"
            let createdAt = now.addingTimeInterval(-TimeInterval(index) * 120)
            let updatedAt = now.addingTimeInterval(-TimeInterval(index) * 60)
            return AgentSession(
                id: sessionID,
                projectID: project.id,
                project: project.name,
                dir: project.path,
                title: "Session Row \(index)",
                status: SessionStatus.completed.rawValue,
                source: "codex",
                runtimeProvider: "codex",
                resumeID: sessionID,
                createdAt: createdAt,
                updatedAt: updatedAt
            )
        }
        var projectSessions: [String: [AgentSession]] = [:]
        var workspaceSessions: [String: [AgentSession]] = [:]
        var workspacePages: [String: SessionsPage] = [:]
        for (index, project) in projects.enumerated() {
            let list = index == 0 ? sessions : []
            projectSessions[project.id] = list
            workspaceSessions[project.id] = list
            workspacePages[project.id] = SessionsPage(
                sessions: list,
                nextCursor: nil,
                hasMore: index == 0 && sessionCount >= 20
            )
        }
        let workspaces = openedWorkspaces
            ? projects.enumerated().map { index, project in
                AgentWorkspace(project: project, lastOpenedAt: now.addingTimeInterval(TimeInterval(-(index + 1) * 60)))
            }
            : []
        let recentStore = makeRecentWorkspaceStore(workspaces: workspaces, endpoint: appStore.endpoint)
        let client = MockSessionStoreClient(
            projects: projects,
            sessions: [],
            projectSessions: projectSessions,
            workspaceSessions: workspaceSessions,
            workspacePages: workspacePages,
            resolveResults: resolveResults,
            resolveWorkspaceHandler: resolveWorkspaceHandler,
            directoryListResults: directoryListResults,
            runtimeChannelAvailability: ["codex": true, "claude": true]
        )
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: recentStore,
            clientFactory: { client }
        )
        sessionStore.reloadRecentWorkspaces()
        sessionStore.projects = projects
        sessionStore.sessions = sessions
        sessionStore.availableRuntimeProviders = ["codex", "claude"]
        return (appStore, sessionStore, client)
    }

    private struct PhoneTestWindow {
        static let phoneBounds = CGRect(x: 0, y: 0, width: 390, height: 844)

        let window: UIWindow
        let host: UIViewController
        weak var previousKeyWindow: UIWindow?

        @MainActor
        func enforcePhoneBoundsAndLayout() {
            if window.frame != Self.phoneBounds {
                window.frame = Self.phoneBounds
            }
            if host.view.frame != Self.phoneBounds {
                host.view.frame = Self.phoneBounds
            }
            window.setNeedsLayout()
            window.layoutIfNeeded()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
        }

        @MainActor
        func tearDown() {
            window.endEditing(true)
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
    }

    @MainActor
    private func makePhoneTestWindow<Content: View>(rootView: Content) -> PhoneTestWindow {
        let bounds = PhoneTestWindow.phoneBounds
        // 单测宿主没有外部辅助技术客户端，显式开启 accessibilityEnabled 让 SwiftUI 生成无障碍元素。
        let host = UIHostingController(
            rootView: rootView.environment(\.accessibilityEnabled, true)
        )
        host.traitOverrides.userInterfaceIdiom = UIUserInterfaceIdiom.phone
        host.traitOverrides.horizontalSizeClass = UIUserInterfaceSizeClass.compact
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let previousKeyWindow = scene?.windows.first(where: \.isKeyWindow)
        let window: UIWindow
        if let scene {
            window = UIWindow(windowScene: scene)
            window.frame = bounds
        } else {
            window = UIWindow(frame: bounds)
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        let handle = PhoneTestWindow(window: window, host: host, previousKeyWindow: previousKeyWindow)
        handle.enforcePhoneBoundsAndLayout()
        return handle
    }

    @MainActor
    private func isEffectivelyVisible(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let node = current {
            if node.isHidden || node.alpha <= 0.01 {
                return false
            }
            current = node.superview
        }
        return true
    }

    @MainActor
    private func allDescendantViews(in root: UIView) -> [UIView] {
        var result: [UIView] = [root]
        for subview in root.subviews {
            result.append(contentsOf: allDescendantViews(in: subview))
        }
        return result
    }

    @MainActor
    private func scrollPresentedSheetToBottom(in window: UIWindow) {
        guard let presentedRoot = window.rootViewController?.presentedViewController?.view else {
            return
        }
        presentedRoot.layoutIfNeeded()
        if let collectionView = allDescendantViews(in: presentedRoot)
            .compactMap({ $0 as? UIScrollView })
            .first(where: { $0.bounds.height > 200 }) {
            let maxY = max(
                0,
                collectionView.contentSize.height
                    - collectionView.bounds.height
                    + collectionView.adjustedContentInset.bottom
            )
            collectionView.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
            collectionView.layoutIfNeeded()
        }
    }

    @MainActor
    private func findLiveManualPathTextField(
        in window: UIWindow,
        searchRoot: UIView? = nil
    ) -> OpenWorkspaceManualPathTextField.ManualPathUITextField? {
        guard let root = searchRoot ?? window.rootViewController?.presentedViewController?.view else {
            return nil
        }
        root.layoutIfNeeded()
        return allDescendantViews(in: root)
            .compactMap { $0 as? OpenWorkspaceManualPathTextField.ManualPathUITextField }
            .first {
                $0.accessibilityIdentifier == "workspace.open.manualPath"
                    && $0.window === window
            }
    }

    @MainActor
    private func accessibilityIdentifier(of object: NSObject) -> String? {
        if let identifiable = object as? UIAccessibilityIdentification,
           let identifier = identifiable.accessibilityIdentifier {
            return identifier
        }
        let selector = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        guard object.responds(to: selector),
              let rawValue = object.perform(selector)?.takeUnretainedValue() as? String else {
            return nil
        }
        return rawValue
    }

    @MainActor
    private func activateAccessibilityElement(identifier: String, in root: UIView?) -> Bool {
        autoreleasepool {
            guard let element = findAccessibilityElement(identifier: identifier, in: root) else {
                return false
            }
            return element.accessibilityActivate()
        }
    }

    @MainActor
    private func pasteIntoLiveManualPathTextField(_ path: String, in window: UIWindow) async -> Bool {
        let focused: Bool = autoreleasepool {
            guard let textField = findLiveManualPathTextField(in: window) else {
                return false
            }
            textField.becomeFirstResponder()
            return true
        }
        guard focused else { return false }
        try? await Task.sleep(for: .milliseconds(100))
        return autoreleasepool {
            guard let textField = findLiveManualPathTextField(in: window) else {
                return false
            }
            UIPasteboard.general.string = path
            textField.paste(nil)
            return true
        }
    }

    @MainActor
    func findAccessibilityElement(identifier: String, in root: UIView?) -> NSObject? {
        guard let root else { return nil }
        var visited = Set<ObjectIdentifier>()

        func search(_ object: NSObject) -> NSObject? {
            let objectID = ObjectIdentifier(object)
            guard visited.insert(objectID).inserted else { return nil }

            if accessibilityIdentifier(of: object) == identifier {
                return object
            }

            if let elements = object.accessibilityElements {
                for element in elements {
                    if let child = element as? NSObject, let match = search(child) {
                        return match
                    }
                }
            }

            let count = object.accessibilityElementCount()
            if count != NSNotFound && count > 0 {
                for index in 0..<count {
                    if let child = object.accessibilityElement(at: index) as? NSObject,
                       let match = search(child) {
                        return match
                    }
                }
            }

            // 没有外部辅助技术客户端时，SwiftUI 滚动容器的 UIKit 子元素可能为空。
            // 测试宿主通过 SwiftUI 的私有只读接口取得滚动容器的节点，再沿其无障碍子树查找真实按钮。
            if object is UIScrollView {
                let selector = NSSelectorFromString("accessibilityNodeForPlatformElement")
                if object.responds(to: selector),
                   let node = object.perform(selector)?.takeUnretainedValue() as? NSObject,
                   let match = search(node) {
                    return match
                }
            }

            if let view = object as? UIView {
                for subview in view.subviews {
                    if let match = search(subview) {
                        return match
                    }
                }
            }

            return nil
        }

        return search(root)
    }

    @MainActor
    func testWorkspacePagerTransitionStateIsolatesDistantChipSlotsFromObservationInvalidation() {
        final class CounterBox: @unchecked Sendable {
            var counts: [Int: Int] = [:]
            var armedIndices: Set<Int> = []
            var parentSlotLookupInvalidations = 0
        }

        let state = WorkspacePagerTransitionState()
        let counters = CounterBox()
        let slots: [WorkspaceChipTransitionSlot] = withObservationTracking {
            (0..<10).map { state.slot(for: $0) }
        } onChange: {
            counters.parentSlotLookupInvalidations += 1
        }

        // 先落到第 0 页，所有槽位完成首帧初始化；远端槽位（index >= 4）已钳制在衰减底值。
        state.update(pagePosition: 0.0)
        XCTAssertEqual(counters.parentSlotLookupInvalidations, 0, "读取 slot(for:) 不应让父视图订阅 pagePosition 变更")
        XCTAssertEqual(slots[0].selectionProgress, 1.0)
        XCTAssertEqual(slots[1].selectionProgress, 0.0)
        XCTAssertEqual(slots[5].selectionProgress, 0.0)
        XCTAssertEqual(
            slots[5].clampedVisualDistance,
            WorkspacePagerTransition.maxEffectiveVisualDistance(restingNameDisclosure: 0)
        )

        func ensureTrackingSlot(_ index: Int) {
            guard counters.armedIndices.insert(index).inserted else { return }
            withObservationTracking {
                _ = slots[index].selectionProgress
                _ = slots[index].clampedVisualDistance
            } onChange: {
                counters.armedIndices.remove(index)
                counters.counts[index, default: 0] += 1
            }
        }

        // 拖动 0.0 -> 0.3：index 0/1/2 处于波形衰减范围内应收到通知，index 5/8 应保持零失效。
        for step in [CGFloat(0.1), 0.2, 0.3] {
            for idx in [0, 1, 2, 5, 8] {
                ensureTrackingSlot(idx)
            }
            state.update(pagePosition: step)
        }
        XCTAssertEqual(counters.counts[0], 3, "当前页胶囊应逐帧更新")
        XCTAssertEqual(counters.counts[1], 3, "目标相邻胶囊应逐帧更新")
        XCTAssertEqual(counters.counts[2], 3, "波形衰减区胶囊应随距离平滑更新")
        XCTAssertEqual(counters.counts[5, default: 0], 0, "超出衰减截止距离的远端胶囊不应被无效失效")
        XCTAssertEqual(counters.counts[8, default: 0], 0, "更远端胶囊不应被无效失效")

        // 宽屏 restingNameDisclosure = 1.0 时衰减截止距离收敛到 2.0，拖动 0.3 -> 0.8 期间 index 3 也保持零失效。
        state.update(restingNameDisclosure: 1.0)
        counters.counts.removeAll()
        for step in [CGFloat(0.45), 0.65, 0.8] {
            for idx in [0, 1, 3, 5] {
                ensureTrackingSlot(idx)
            }
            state.update(pagePosition: step)
        }
        XCTAssertEqual(counters.counts[0], 3)
        XCTAssertEqual(counters.counts[1], 3)
        XCTAssertEqual(counters.counts[3, default: 0], 0, "宽屏截止距离 2.0 之外的胶囊不应失效")
        XCTAssertEqual(counters.counts[5, default: 0], 0)

        // 当滑动进入 index 5 邻域（4.4），此前唯一挂载的观察者应准确唤醒 1 次并同步进度。
        counters.counts.removeAll()
        ensureTrackingSlot(5)
        state.update(pagePosition: 4.4)
        XCTAssertEqual(counters.counts[5], 1)
        XCTAssertEqual(slots[5].selectionProgress ?? -1, 0.4, accuracy: 0.0001)
        XCTAssertEqual(slots[5].clampedVisualDistance ?? -1, 0.6, accuracy: 0.0001)

        // 置空 pagePosition 复位全部槽位，且裁剪后旧索引不再保留。
        state.update(pagePosition: nil)
        XCTAssertNil(slots[5].selectionProgress)
        XCTAssertNil(slots[5].clampedVisualDistance)
        state.pruneSlots(keepingCount: 3)
        XCTAssertFalse(state.slot(for: 5) === slots[5], "pruneSlots 后越界索引应释放旧槽位实例")
    }

    func testWorkspacePagerTransitionClampedOpacityMatchesUnclampedFormula() {
        for disclosure in [CGFloat(0), 0.25, 0.5, 0.75, 1.0] {
            let maxDistance = WorkspacePagerTransition.maxEffectiveVisualDistance(
                restingNameDisclosure: disclosure
            )
            let floor = 0.42 + 0.26 * Double(disclosure)
            for rawDistanceStep in 0...100 {
                let rawDistance = CGFloat(rawDistanceStep) * 0.1
                let expected = max(floor, 1 - Double(rawDistance) * 0.16)
                let clamped = WorkspacePagerTransition.clampedVisualDistance(
                    projectIndex: 0,
                    pagePosition: rawDistance,
                    maxVisualDistance: maxDistance
                )
                let actual = WorkspacePagerTransition.chipOpacity(
                    visualDistance: clamped,
                    restingNameDisclosure: disclosure
                )
                XCTAssertEqual(
                    actual,
                    expected,
                    accuracy: 1e-12,
                    "钳制距离后的透明度必须与原公式逐点一致（disclosure=\(disclosure), d=\(rawDistance)）"
                )
            }
        }
    }

    @MainActor
    func testWorkspaceProjectChipIconExclusionsMatchesOtherProjectAssignmentsAndClearsWhenPoolExhausted() {
        let suite = "WorkspaceChipIconExclusions.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let appearanceStore = WorkspaceAppearanceStore(defaults: defaults)
        let profileID = "profile-a"
        let projectIDs = ["p-0", "p-1", "p-2"]

        appearanceStore.setCustomCharacterID("sun-wukong", style: .journey, profileID: profileID, projectID: "p-0")
        appearanceStore.setCustomCharacterID("zhu-bajie", style: .journey, profileID: profileID, projectID: "p-1")
        appearanceStore.setCustomCharacterID("white-bone-demon", style: .journey, profileID: profileID, projectID: "p-2")

        let excludedCharsForP0 = WorkspaceProjectChipIconExclusions.unavailableCharacterIDs(
            for: "p-0",
            allProjectIDs: projectIDs,
            style: .journey,
            profileID: profileID,
            appearanceStore: appearanceStore
        )
        XCTAssertEqual(excludedCharsForP0, ["zhu-bajie", "white-bone-demon"])
        XCTAssertFalse(excludedCharsForP0.contains("sun-wukong"))

        appearanceStore.setCustomEmoji("🚀", profileID: profileID, projectID: "p-0")
        appearanceStore.setCustomEmoji("🔥", profileID: profileID, projectID: "p-1")
        appearanceStore.setCustomEmoji("🌟", profileID: profileID, projectID: "p-2")

        let excludedEmojiForP0 = WorkspaceProjectChipIconExclusions.unavailableEmoji(
            for: "p-0",
            allProjectIDs: projectIDs,
            profileID: profileID,
            appearanceStore: appearanceStore
        )
        XCTAssertEqual(excludedEmojiForP0, ["🔥", "🌟"])
        XCTAssertFalse(excludedEmojiForP0.contains("🚀"))

        // 项目数量超过内置池容量时不再禁用任何选项，与原有语义一致。
        let overflowCharacterProjects = (0...(WorkspaceAppearanceStore.characters(for: .journey).count + 1))
            .map { "char-overflow-\($0)" }
        XCTAssertTrue(
            WorkspaceProjectChipIconExclusions.unavailableCharacterIDs(
                for: overflowCharacterProjects[0],
                allProjectIDs: overflowCharacterProjects,
                style: .journey,
                profileID: profileID,
                appearanceStore: appearanceStore
            ).isEmpty
        )
        let overflowEmojiProjects = (0...(WorkspaceAppearanceStore.builtInEmoji.count + 1))
            .map { "emoji-overflow-\($0)" }
        XCTAssertTrue(
            WorkspaceProjectChipIconExclusions.unavailableEmoji(
                for: overflowEmojiProjects[0],
                allProjectIDs: overflowEmojiProjects,
                profileID: profileID,
                appearanceStore: appearanceStore
            ).isEmpty
        )
    }

    func testWorkspaceStripChipChromePolicySelectsGlassContainerAndMaterialModes() {
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(isSelected: true), .fullGlass)
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(isSelected: false), .lightweightBackdrop)
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(selectionProgress: 0), .lightweightBackdrop)
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(selectionProgress: 0.0005), .lightweightBackdrop)
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(selectionProgress: 0.25), .fullGlass)
        XCTAssertEqual(WorkspaceStripChipChromePolicy.surfaceMode(selectionProgress: 1.0), .fullGlass)

        XCTAssertTrue(
            WorkspaceStripChipChromePolicy.usesGlassEffectContainer(
                interfaceStyle: .glass,
                reduceTransparency: false,
                increasedContrast: false,
                supportsLiquidGlass: true
            ),
            "iOS 26+ 玻璃模式应使用 GlassEffectContainer 包裹顶栏胶囊"
        )
        XCTAssertFalse(
            WorkspaceStripChipChromePolicy.usesGlassEffectContainer(
                interfaceStyle: .classic,
                reduceTransparency: false,
                increasedContrast: false,
                supportsLiquidGlass: true
            )
        )
        XCTAssertFalse(
            WorkspaceStripChipChromePolicy.usesGlassEffectContainer(
                interfaceStyle: .glass,
                reduceTransparency: true,
                increasedContrast: false,
                supportsLiquidGlass: true
            )
        )
        XCTAssertFalse(
            WorkspaceStripChipChromePolicy.usesGlassEffectContainer(
                interfaceStyle: .glass,
                reduceTransparency: false,
                increasedContrast: true,
                supportsLiquidGlass: true
            )
        )
        XCTAssertFalse(
            WorkspaceStripChipChromePolicy.usesGlassEffectContainer(
                interfaceStyle: .glass,
                reduceTransparency: false,
                increasedContrast: false,
                supportsLiquidGlass: false
            )
        )
    }

    @MainActor
    func testRefreshOwnerCancelsPreviousSelectedPageEvenWhenAdjacentWhileRetainingInWindowPrefetch() async {
        let owner = WorkspaceSessionRefreshOwner()
        let hostScope = HostScope(profileID: "host-a", installationID: "inst-a", generation: 1)
        func makeKey(_ id: String, runtime: String = "codex") -> WorkspaceSessionPresentationKey {
            WorkspaceSessionPresentationKey(
                hostScope: hostScope,
                workspaceID: id,
                workspacePath: "/code/\(id)",
                runtimeProvider: runtime
            )
        }

        let keyPrev = makeKey("ws-1")      // 上一选中页（切到 ws-2 后仍位于 index - 1）
        let keyNext = makeKey("ws-2")      // 独立邻页预取（切到 ws-2 后成为新选中页，应保留并复用）
        let keyOut = makeKey("ws-0")       // 离开 [index-1, index+1] 窗口的旧邻页预取（应取消）
        let keyOtherRuntime = makeKey("ws-2", runtime: "claude") // 不同 runtime 的预取（应取消）

        var cancelledByID: [String: Bool] = [:]
        var executionCounts: [WorkspaceSessionPresentationKey: Int] = [:]
        let allStarted = expectation(description: "all four tasks started")
        allStarted.expectedFulfillmentCount = 4

        final class GateBox: @unchecked Sendable {
            var release = false
        }
        let gate = GateBox()

        func launch(
            key: WorkspaceSessionPresentationKey,
            kind: WorkspaceSessionRefreshOwner.RefreshKind,
            label: String
        ) -> Task<Void, Never> {
            Task { @MainActor in
                await owner.refresh(key: key, kind: kind, reuseInFlight: true) {
                    executionCounts[key, default: 0] += 1
                    allStarted.fulfill()
                    while !gate.release && !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                    cancelledByID[label] = Task.isCancelled
                }
            }
        }

        let tPrev = launch(key: keyPrev, kind: .selectedPage, label: "prev-selected")
        let tNext = launch(key: keyNext, kind: .neighborPrefetch, label: "next-prefetch")
        let tOut = launch(key: keyOut, kind: .neighborPrefetch, label: "out-prefetch")
        let tOtherRuntime = launch(key: keyOtherRuntime, kind: .neighborPrefetch, label: "other-runtime-prefetch")
        await fulfillment(of: [allStarted], timeout: 2.0)

        // 从 ws-1 切到 ws-2：即使 ws-1 处于新选中页邻域 [index-1, index+1] 内，上一选中页刷新也必须被取消。
        let cancelledKeys = owner.cancelForSelectionChange(
            previousWorkspaceID: "ws-1",
            retainingPrefetchKeys: [keyNext, makeKey("ws-3")]
        )
        let cancelledSet = Set(cancelledKeys)
        XCTAssertTrue(cancelledSet.contains(keyPrev), "上一选中页刷新绝不可按邻域距离保留")
        XCTAssertTrue(cancelledSet.contains(keyOut), "离开窗口的旧邻页预取必须取消")
        XCTAssertTrue(cancelledSet.contains(keyOtherRuntime), "不同 runtime 的预取必须取消")
        XCTAssertFalse(cancelledSet.contains(keyNext), "新选中页命中的独立邻页预取应保留在途")

        await tPrev.value
        await tOut.value
        await tOtherRuntime.value
        XCTAssertEqual(cancelledByID["prev-selected"], true)
        XCTAssertEqual(cancelledByID["out-prefetch"], true)
        XCTAssertEqual(cancelledByID["other-runtime-prefetch"], true)

        // 新选中页 ws-2 发起非强刷同 key 请求：应复用在途预取而不重复启动，并升级为 .selectedPage。
        let reusedWaiter = Task { @MainActor in
            await owner.refresh(key: keyNext, kind: .selectedPage, reuseInFlight: true) {
                executionCounts[keyNext, default: 0] += 1
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(executionCounts[keyNext], 1, "同 key 非强刷必须复用在途任务，不得重复启动")

        // 随后用户再次从 ws-2 切走至 ws-3：已升级为 .selectedPage 的 ws-2 必须被取消（即使 ws-2 在 ws-3 邻域内）。
        let secondCancelled = owner.cancelForSelectionChange(
            previousWorkspaceID: "ws-2",
            retainingPrefetchKeys: [keyNext, makeKey("ws-3")]
        )
        XCTAssertEqual(secondCancelled, [keyNext], "升级为选中页后的任务在再次切页时必须被取消")
        gate.release = true
        await tNext.value
        await reusedWaiter.value
        XCTAssertEqual(cancelledByID["next-prefetch"], true)
    }

    @MainActor
    func testRefreshOwnerManualForceRestartReplacesInFlightAndDeactivateCancelsAll() async {
        let owner = WorkspaceSessionRefreshOwner()
        let hostScope = HostScope(profileID: "host-a", installationID: "inst-a", generation: 1)
        let key = WorkspaceSessionPresentationKey(
            hostScope: hostScope,
            workspaceID: "ws-1",
            workspacePath: "/code/ws-1",
            runtimeProvider: "codex"
        )
        let prefetchKey = WorkspaceSessionPresentationKey(
            hostScope: hostScope,
            workspaceID: "ws-2",
            workspacePath: "/code/ws-2",
            runtimeProvider: "codex"
        )

        let firstStarted = expectation(description: "first refresh started")
        var firstWasCancelled = false
        let firstTask = Task { @MainActor in
            await owner.refresh(key: key, kind: .selectedPage, reuseInFlight: true) {
                firstStarted.fulfill()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                firstWasCancelled = true
            }
        }
        await fulfillment(of: [firstStarted], timeout: 2.0)

        // 手动强刷（reuseInFlight: false, allowsCancelledWaiter: true）必须取消并替换在途任务。
        var secondExecuted = false
        await owner.refresh(
            key: key,
            kind: .selectedPage,
            reuseInFlight: false,
            allowsCancelledWaiter: true
        ) {
            secondExecuted = true
        }
        await firstTask.value
        XCTAssertTrue(firstWasCancelled, "手动强刷应取消同 key 旧任务")
        XCTAssertTrue(secondExecuted, "手动强刷应执行新请求")

        // 离开页面 deactivate() 必须彻底取消独立邻页预取。
        let prefetchStarted = expectation(description: "prefetch started")
        var prefetchCancelled = false
        let prefetchTask = Task { @MainActor in
            await owner.refresh(key: prefetchKey, kind: .neighborPrefetch, reuseInFlight: true) {
                prefetchStarted.fulfill()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                prefetchCancelled = true
            }
        }
        await fulfillment(of: [prefetchStarted], timeout: 2.0)
        owner.deactivate()
        await prefetchTask.value
        XCTAssertTrue(prefetchCancelled, "页面离开时邻页预取也必须彻底取消")
    }

    @MainActor
    func waitUntil(
        timeout: Duration,
        pollInterval: Duration = .milliseconds(25),
        condition: () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: pollInterval)
        }
        return condition()
    }
}
