import SwiftUI

private struct WorkspaceMergedAvailabilityReconcileScope: Equatable {
    let key: WorkspaceMergedPresentationKey?
    let availableRuntimeProviders: Set<String>
    let hasNoConfiguredHost: Bool
}

/// 手势来源只供触感和请求归因回调使用。开始拖动、停稳都无需重建整个分页。
@MainActor
final class WorkspacePagerInteraction {
    var isUserPaging = false
    var pendingHapticID: String?
    var suppressedHapticID: String?
    /// 仅在首次定位或非用户发起的目录恢复时关闭滚动动画，避免与静音触感标志耦合。
    var suppressedAnimationID: String?
}

/// 请求放行和撤回只改变下方任务的生命周期，不应使顶栏和已挂载的分页重新布局。
@MainActor @Observable
final class WorkspaceFetchTargets {
    var selected: String?
    var prefetch: String?

    init(selected: String?) {
        self.selected = selected
    }
}

/// 在独立的 body 中读取请求目标。目标变化时沿用上次传入的页面，列表仍由各自的数据源驱动。
private struct WorkspaceRefreshTasks<Page: View, Results: View>: View {
    let page: Page
    let attach: (Page) -> Results

    var body: some View { attach(page) }
}

private struct WorkspaceRuntimeRecheckScope: Equatable {
    let hostScope: HostScope
    let enabledRuntimes: [WorkspaceSessionRuntimeChoice]
}

/// 工作区只维护本地浏览选择。只有用户明确进入会话或新建会话时，才交给 SessionStore 改变活动上下文。
struct WorkspaceRootView: View {
    @EnvironmentObject var appStore: AppStore
    @EnvironmentObject var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.themeInterfaceStyle) private var interfaceStyle
    @Environment(\.workbenchBottomChromeClearance) private var bottomChromeClearance
    @Environment(\.workbenchHasBottomTabBar) private var hasBottomTabBar
    @Environment(\.workbenchHasCompactTabBar) private var hasCompactTabBar
    @Environment(\.compactWorkspaceWidth) private var compactWorkspaceWidth
    @Environment(\.workspaceSessionRowsCovered) var externalWorkspaceRowsCovered
    @Environment(\.compactSingleCanvasBridge) var compactSingleCanvasBridge
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
    private var enabledRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
    @StateObject private var appearanceStore: WorkspaceAppearanceStore
    @State var pagerTransitionState = WorkspacePagerTransitionState()
    /// 非发布持有：由各 `WorkspaceMergedDetailPageView` 按 `WorkspaceMergedPresentationKey` 逐页订阅，
    /// 避免单页刷新时令 `WorkspaceRootView.body` 与其他已挂载页面连带失效。
    @State private var mergedCoordinator = WorkspaceMergedSessionCoordinator()

    let onStartSession: (AgentProject, WorkspaceSessionRuntimeChoice) -> Void
    let onOpenSession: (AgentSession) -> Void
    let onConnectComputer: (() -> Void)?
    let embedsNavigationStack: Bool
    // 完整调用边界包含目录发布后的 Git 尾部工作；供确定性测试观察，不影响加载态。
    private let onCatalogRefreshEvent: ((UUID, Bool) -> Void)?
    private let currentDate: () -> Date
    /// 重建前最后浏览的工作区；当前选择失效时优先回到它，而不是列表第一项。
    private let rememberedWorkspaceID: String?
    private let bottomContentMargin: CGFloat?
    let onWorkspaceSelectionChange: ((String?) -> Void)?
    private let preferredRuntime: WorkspaceSessionRuntimeChoice
    let compactCanvasMode: Binding<CompactCanvasMode>?
    private let hasCrossProjectAttention: Bool?
    let compactAllSessionsOverlay: (() -> AnyView)?

    @State var selectedWorkspaceID: String?
    /// 本地紧凑单画布根模式，驱动分页与顶部条实时状态；
    /// 避免每次「全部 ↔ 项目」切页动画第 1 帧就写回外层 `compactCanvasMode` 导致 `UnifiedWorkbenchShell.body` 整树重建。
    @State var localCompactCanvasMode: CompactCanvasMode
    @State var pendingExternalCanvasModeTask: Task<Void, Never>?
    /// 紧凑单画布统一水平分页的真实当前页 ID（第 0 页为 `CompactSingleCanvasPolicy.allPageID`，
    /// 其余页为真实项目 ID 或空工作区兜底哨兵 ID），与 `selectedWorkspaceID` 解耦以防哨兵 ID 污染 RPC/预取/浏览选择。
    @State var compactPagerPositionID: String?
    /// 在单项目页触发极简全局搜索时记录返回目标；清空搜索词后平滑滚回该工作区。
    @State var searchReturnWorkspaceID: String?
    @State var isCompactGlobalSearchActive = false
    /// 记录水平分页是否已完成首帧有效布局（容器与内容宽度均 > 0），避免在 0 宽帧调用 `scrollTo` 落空。
    @State var isPagerGeometryReady = false
    /// D3 = (c)：横滑满足「≥180ms 且 .idle」后才放行首屏请求，邻页预取再晚 300ms；
    /// 点胶囊、首次进入与目录恢复直接放行。
    @State var fetchTargets: WorkspaceFetchTargets
    @State var swipeFetchGateController: WorkspaceSwipeFetchGateController
    @Binding var browseScope: WorkspaceSessionBrowseScope
    @State var catalogLoadState: WorkspaceCatalogLoadState = .idle
    @State var tabReenterCoordinator = WorkspaceTabReenterCoordinator()
    @State private var manualCatalogRefreshTask: Task<Void, Never>?
    @State private var piListRefreshTask: Task<Void, Never>?
    @State private var manualCatalogRefreshInvocationID: UUID?
    @State private var runtimeSessionPagesByKey: [WorkspaceSessionPresentationKey: WorkspaceRuntimeSessionPageState] = [:]
    @State private var sessionLoadStates: [WorkspaceSessionPresentationKey: WorkspaceSessionLoadState] = [:]
    @State private var sessionRefreshOwner = WorkspaceSessionRefreshOwner()
    @State private var sessionLoadInvocationTokens = WorkspaceSessionLoadInvocationTokens()
    /// canonical Store 可以持有超采样得到的额外 root；这里仅记录每个工作区已经向用户展开多少条。
    /// key 带 HostScope、路径和 Runtime，避免跨 Mac、目录身份或引擎复用旧窗口。
    @State private var workspaceSessionVisibleLimitByKey: [WorkspaceSessionPresentationKey: Int] = [:]
    @StateObject private var openWorkspacePresenter: OpenWorkspaceSheetPresenter
    @State private var gitInspectionTarget: WorkspaceGitInspectionTarget?
    @State var workspaceStripViewportWidth: CGFloat = 0
    /// 整条胶囊行的容器宽。与 `workspaceStripViewportWidth` 不同，它不受行内控件增减影响，
    /// 因此可以安全地用来决定要不要把 Runtime 筛选器并进这一行。
    @State private var workspaceStripContainerWidth: CGFloat = 0
    @State var interaction = WorkspacePagerInteraction()
    @State var dragSignpostTracker = WorkspacePagerDragSignpostTracker()

    init(
        browseScope: Binding<WorkspaceSessionBrowseScope>,
        preferredRuntime: WorkspaceSessionRuntimeChoice = .codex,
        onStartSession: @escaping (AgentProject, WorkspaceSessionRuntimeChoice) -> Void,
        onOpenSession: @escaping (AgentSession) -> Void = { _ in },
        onConnectComputer: (() -> Void)? = nil,
        embedsNavigationStack: Bool = true,
        appearanceStore: WorkspaceAppearanceStore? = nil,
        openWorkspacePresenter: OpenWorkspaceSheetPresenter? = nil,
        initialWorkspaceID: String? = nil,
        bottomContentMargin: CGFloat? = nil,
        onWorkspaceSelectionChange: ((String?) -> Void)? = nil,
        onCatalogRefreshEvent: ((UUID, Bool) -> Void)? = nil,
        currentDate: @escaping () -> Date = Date.init,
        compactCanvasMode: Binding<CompactCanvasMode>? = nil,
        hasCrossProjectAttention: Bool? = nil,
        compactAllSessionsOverlay: (() -> AnyView)? = nil
    ) {
        self.onStartSession = onStartSession
        self.onOpenSession = onOpenSession
        self.onConnectComputer = onConnectComputer
        self.embedsNavigationStack = embedsNavigationStack
        self.onCatalogRefreshEvent = onCatalogRefreshEvent
        self.currentDate = currentDate
        self.rememberedWorkspaceID = initialWorkspaceID
        self.bottomContentMargin = bottomContentMargin
        self.onWorkspaceSelectionChange = onWorkspaceSelectionChange
        self.preferredRuntime = preferredRuntime
        self.compactCanvasMode = compactCanvasMode
        self.hasCrossProjectAttention = hasCrossProjectAttention
        self.compactAllSessionsOverlay = compactAllSessionsOverlay
        _browseScope = browseScope
        _appearanceStore = StateObject(wrappedValue: appearanceStore ?? WorkspaceAppearanceStore())
        _openWorkspacePresenter = StateObject(
            wrappedValue: openWorkspacePresenter ?? OpenWorkspaceSheetPresenter()
        )
        // 初值来自 Shell 记住的浏览选择（或预览、快照的固定值）：首帧分页就停在该工作区，
        // 不会先渲染第一页再跳转；它不在目录中时由 synchronizeSelection 回落。
        let normalizedInitialWorkspaceID = CompactSingleCanvasPolicy.projectID(fromPagerSelection: initialWorkspaceID)
        let includesAllPage = compactCanvasMode != nil && compactAllSessionsOverlay != nil
        let initialMode = compactCanvasMode?.wrappedValue ?? .workspace
        let initialPagerID: String?
        if includesAllPage {
            initialPagerID = initialMode == .all
                ? CompactSingleCanvasPolicy.allPageID
                : (normalizedInitialWorkspaceID ?? CompactSingleCanvasPolicy.emptyWorkspacePageID)
        } else {
            initialPagerID = normalizedInitialWorkspaceID
        }
        _selectedWorkspaceID = State(initialValue: normalizedInitialWorkspaceID)
        _localCompactCanvasMode = State(initialValue: initialMode)
        _compactPagerPositionID = State(initialValue: initialPagerID)
        let initialFetchID = (includesAllPage && initialMode == .all) ? nil : normalizedInitialWorkspaceID
        _fetchTargets = State(initialValue: WorkspaceFetchTargets(selected: initialFetchID))
        _swipeFetchGateController = State(
            initialValue: WorkspaceSwipeFetchGateController(initialWorkspaceID: initialFetchID)
        )
    }

    init(
        selectedSessionRuntime: Binding<WorkspaceSessionRuntimeChoice>,
        onStartSession: @escaping (AgentProject, WorkspaceSessionRuntimeChoice) -> Void,
        onOpenSession: @escaping (AgentSession) -> Void = { _ in },
        onConnectComputer: (() -> Void)? = nil,
        embedsNavigationStack: Bool = true,
        appearanceStore: WorkspaceAppearanceStore? = nil,
        openWorkspacePresenter: OpenWorkspaceSheetPresenter? = nil,
        initialWorkspaceID: String? = nil,
        bottomContentMargin: CGFloat? = nil,
        onWorkspaceSelectionChange: ((String?) -> Void)? = nil,
        onCatalogRefreshEvent: ((UUID, Bool) -> Void)? = nil,
        currentDate: @escaping () -> Date = Date.init,
        compactCanvasMode: Binding<CompactCanvasMode>? = nil,
        hasCrossProjectAttention: Bool? = nil,
        compactAllSessionsOverlay: (() -> AnyView)? = nil
    ) {
        self.init(
            browseScope: Binding(
                get: { .single(selectedSessionRuntime.wrappedValue) },
                set: {
                    if case let .single(choice) = $0 {
                        selectedSessionRuntime.wrappedValue = choice
                    }
                }
            ),
            preferredRuntime: selectedSessionRuntime.wrappedValue,
            onStartSession: onStartSession,
            onOpenSession: onOpenSession,
            onConnectComputer: onConnectComputer,
            embedsNavigationStack: embedsNavigationStack,
            appearanceStore: appearanceStore,
            openWorkspacePresenter: openWorkspacePresenter,
            initialWorkspaceID: initialWorkspaceID,
            bottomContentMargin: bottomContentMargin,
            onWorkspaceSelectionChange: onWorkspaceSelectionChange,
            onCatalogRefreshEvent: onCatalogRefreshEvent,
            currentDate: currentDate,
            compactCanvasMode: compactCanvasMode,
            hasCrossProjectAttention: hasCrossProjectAttention,
            compactAllSessionsOverlay: compactAllSessionsOverlay
        )
    }

    static func shouldEmbedNavigationStack(usesCompactNavigation: Bool) -> Bool {
        // 紧凑布局的 destination 已经在根导航栈内；只有独立/宽屏入口需要自己建栈。
        !usesCompactNavigation
    }

    var body: some View {
        WorkspaceSwipeSignpost.measureSync(
            WorkspaceSwipeSignpost.beginRootBody(
                projectCount: sessionStore.sidebarProjects.count,
                isAll: browseScope.isAll
            )
        ) { rootBodyContent() }
    }

    @ViewBuilder
    private func rootBodyContent() -> some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let isInNoHostEmptyState = appStore.hasNoConfiguredHost
        let catalogRefreshScope = WorkspaceCatalogRefreshScope(
            hostScope: appStore.activeHostScope,
            credentialsSuspended: appStore.isCredentialMemorySuspended,
            hasNoConfiguredHost: isInNoHostEmptyState
        )
        let runtimeAvailabilityHostScope = !isInNoHostEmptyState && sessionStore.canCheckRuntimeAvailability
            ? appStore.activeHostScope : nil
        let page = Group {
            if embedsNavigationStack {
                NavigationStack {
                    navigationContent(tokens: tokens)
                }
            } else {
                // iPhone 紧凑布局已由 UnifiedWorkbenchShell 持有绑定 path 的导航栈。
                // 这里再嵌套 NavigationStack 会让 SwiftUI 在首次打开工作区时同时重算两层导航状态。
                navigationContent(tokens: tokens)
            }
        }
        WorkspaceRefreshTasks(page: page, attach: attachingRefreshTasks)
        .onAppear {
            sessionRefreshOwner.activate()
            if selectedWorkspaceID == nil, !sessionStore.sidebarProjects.isEmpty {
                synchronizeSelection()
            }
            if !isCompactAllOverlayVisible {
                swipeFetchGateController.scheduleInitialNeighborPrefetchIfNeeded(
                    selectedWorkspaceID: CompactSingleCanvasPolicy.projectID(
                        fromPagerSelection: selectedWorkspaceID ?? effectiveSelectedWorkspaceID
                    ),
                    onTargetCommit: { fetchTargets.selected = $0 },
                    onPrefetchCommit: { fetchTargets.prefetch = $0 }
                )
            }
        }
        .task(id: catalogRefreshScope) {
            // 后台会主动清空内存凭据；恢复完成发布 false 后，完整 scope 会确定性触发一次新刷新。
            guard !catalogRefreshScope.credentialsSuspended,
                  !catalogRefreshScope.hasNoConfiguredHost else {
                return
            }
            migrateLegacyWorkspaceAppearance()
            synchronizeSelection()
            // 每次进入工作区按 30s 冷却策略做轻量目录同步，同时执行旧版自动候选数据清理；
            // 该请求不改变当前会话和 WebSocket，上层选择保持稳定。
            await refreshCatalog()
            synchronizeSelection()
        }
        .onChange(of: appStore.activeHostScope) { _, _ in
            sessionRefreshOwner.cancelAll(cause: .hostChange)
            searchReturnWorkspaceID = nil
            let preservedID = isCompactAllOverlayVisible ? nil : selectedWorkspaceID
            swipeFetchGateController.cancelAndReset(preservingSelectedID: preservedID)
            fetchTargets.selected = preservedID
            fetchTargets.prefetch = nil
            tabReenterCoordinator.invalidateCatalogCooldown()
            tabReenterCoordinator.invalidatePositioning()
            cancelManualCatalogRefresh()
            gitInspectionTarget = nil
            mergedCoordinator.resetAll()
        }
        .onChange(of: appStore.hasNoConfiguredHost) { _, hasNoHost in
            if hasNoHost {
                sessionRefreshOwner.cancelAll(cause: .hostChange)
                searchReturnWorkspaceID = nil
                swipeFetchGateController.cancelAndReset(preservingSelectedID: nil)
                fetchTargets.selected = nil
                fetchTargets.prefetch = nil
                tabReenterCoordinator.invalidateCatalogCooldown()
                tabReenterCoordinator.invalidatePositioning()
                tabReenterCoordinator.catalogLoad.reset()
                syncCatalogLoadState()
                cancelManualCatalogRefresh()
                mergedCoordinator.resetAll()
            }
        }
        .onChange(of: appStore.isCredentialMemorySuspended) { _, isSuspended in
            if isSuspended {
                sessionRefreshOwner.cancelAll(cause: .hostChange)
                swipeFetchGateController.cancelAndReset(
                    preservingSelectedID: isCompactAllOverlayVisible ? nil : selectedWorkspaceID
                )
                fetchTargets.prefetch = nil
                tabReenterCoordinator.invalidateCatalogCooldown()
                cancelManualCatalogRefresh()
            } else if !isCompactAllOverlayVisible {
                swipeFetchGateController.scheduleInitialNeighborPrefetchIfNeeded(
                    selectedWorkspaceID: selectedWorkspaceID,
                    onTargetCommit: { fetchTargets.selected = $0 },
                    onPrefetchCommit: { fetchTargets.prefetch = $0 }
                )
            }
        }
        .onChange(of: selectedWorkspaceID) { previousID, selectedID in
            let normalizedSelectedID = CompactSingleCanvasPolicy.projectID(fromPagerSelection: selectedID)
            let normalizedPreviousID = CompactSingleCanvasPolicy.projectID(fromPagerSelection: previousID)
            if !isCompactAllOverlayVisible {
                swipeFetchGateController.handleSelectionChange(
                    previousID: normalizedPreviousID,
                    selectedID: normalizedSelectedID,
                    onCancelPrevious: { cancelledWorkspaceID in
                        cancelWorkspaceRefresh(for: cancelledWorkspaceID, nextSelectedID: normalizedSelectedID)
                    },
                    onTargetCommit: { fetchTargets.selected = $0 },
                    onPrefetchCommit: { fetchTargets.prefetch = $0 }
                )
            }
            dragSignpostTracker.recordSelectionChange(
                previousID: normalizedPreviousID, nextID: normalizedSelectedID,
                isExplicitTap: normalizedSelectedID != nil && interaction.pendingHapticID == normalizedSelectedID,
                isUserPaging: interaction.isUserPaging
            )
            tabReenterCoordinator.recordPositionedPagerSelection(
                hostScope: appStore.activeHostScope,
                workspaceID: normalizedSelectedID
            )
            onWorkspaceSelectionChange?(normalizedSelectedID)
        }
        .onChange(of: compactPagerPositionID) { previousID, nextID in
            guard includesCompactAllPage else { return }
            handleCompactPagerPositionChange(previousID: previousID, nextID: nextID)
        }
        .onChange(of: compactCanvasMode?.wrappedValue) { _, nextMode in
            guard includesCompactAllPage, let nextMode else { return }
            syncCompactPagerToExternalMode(nextMode)
        }
        .onAppear {
            if includesCompactAllPage, let bridge = compactSingleCanvasBridge, bridge.activeCanvasMode != localCompactCanvasMode {
                bridge.activeCanvasMode = localCompactCanvasMode
            }
        }
        .onDisappear {
            flushPendingExternalCanvasMode()
            interaction.isUserPaging = false
            dragSignpostTracker.endIfActive(selectedID: selectedWorkspaceID)
            sessionStore.setWorkspaceHorizontalScrollActive(false)
            swipeFetchGateController.cancelAndReset(preservingSelectedID: selectedWorkspaceID)
            fetchTargets.prefetch = nil
            sessionRefreshOwner.deactivate()
            mergedCoordinator.cancelActiveRefresh()
            piListRefreshTask?.cancel()
            cancelManualCatalogRefresh()
        }
        .onChange(of: appStore.connectionProfiles) { _, _ in
            // 这里只重试本地偏好迁移，不重新请求目录。删除或修改重复 endpoint 后，
            // 当前 Profile 一旦成为唯一匹配，就应立即恢复旧版自定义图标值。
            migrateLegacyWorkspaceAppearance()
        }
        .task(id: runtimeAvailabilityHostScope) {
            guard let runtimeAvailabilityHostScope else { return }
            let now = currentDate()
            await sessionStore.refreshWorkspaceRuntimeAvailability(expectedHostScope: runtimeAvailabilityHostScope, now: now)
            await sessionStore.refreshAppServerModelOptions(
                expectedHostScope: runtimeAvailabilityHostScope,
                refreshRuntimeCapabilities: false,
                now: now
            )
        }
        .onChange(of: sessionStore.sidebarProjects.map(\.id)) { _, _ in
            tabReenterCoordinator.invalidatePositioning()
            pagerTransitionState.update(pagePosition: nil)
            pagerTransitionState.pruneSlots(keepingCount: totalPagerPageCount)
            pagerTransitionState.update(restingNameDisclosure: resolvedRestingNameDisclosure)
            synchronizeSelection()
        }
        .sheet(item: $openWorkspacePresenter.presentation) { presentation in
            OpenWorkspaceSheet(model: presentation.model) { workspaceID in
                // 工作区页使用本地浏览选择；Sheet 成功打开目录后要显式切到新工作区，
                // 不能依赖全局 selectedProjectID，否则会破坏浏览选择与会话上下文的解耦。
                selectWorkspace(id: workspaceID)
            }
        }
        .sheet(item: $gitInspectionTarget) { target in
            WorkspaceGitInspectionSheet(target: target) {
                gitInspectionTarget = nil
            }
        }
        // 与侧栏 gutter、会话画布同底，宽屏下三块相邻面不出现同亮度色差。
        .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
    }

    private func attachingRefreshTasks<Page: View>(to page: Page) -> some View {
        let isInNoHostEmptyState = appStore.hasNoConfiguredHost
        let isProjectLayerPaused = isInNoHostEmptyState || isCompactAllOverlayVisible
        let gatedSelectedProject = isProjectLayerPaused ? nil : fetchTargets.selected.flatMap { targetID in
            sessionStore.sidebarProjects.first { $0.id == targetID }
        }
        let selectedSessionPresentationKey = browseScope.isAll
            ? nil
            : gatedSelectedProject.map(workspaceSessionPresentationKey(for:))
        let sessionRefreshScope = WorkspaceSessionRefreshScope(
            presentationKey: selectedSessionPresentationKey,
            needsInitialLoad: selectedSessionPresentationKey.map {
                runtimeSessionPagesByKey[$0]?.hasLoadedFirstPage != true
            } ?? false,
            hasNoConfiguredHost: isInNoHostEmptyState
        )
        let selectedMergedKey = browseScope.isAll
            ? gatedSelectedProject.map(workspaceMergedPresentationKey(for:))
            : nil
        let mergedRefreshScope = WorkspaceMergedSessionRefreshScope(
            key: selectedMergedKey,
            sessionStore: sessionStore,
            hasNoConfiguredHost: isInNoHostEmptyState
        )
        let mergedAvailabilityReconcileScope = WorkspaceMergedAvailabilityReconcileScope(
            key: mergedRefreshScope.key,
            availableRuntimeProviders: sessionStore.availableRuntimeProviders,
            hasNoConfiguredHost: isInNoHostEmptyState
        )

        return page
            .onReceive(appStore.piThreadListChanges) { cwd in
                guard let project = gatedSelectedProject,
                      sessionStore.standardizedSessionListPath(project.path) == cwd,
                      enabledWorkspaceRuntimes.contains(.pi),
                      browseScope.isAll || selectedSingleRuntime == .pi else { return }
                let host = appStore.activeHostScope
                piListRefreshTask?.cancel()
                piListRefreshTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled, appStore.activeHostScope == host,
                          WorkspaceMergedSessionRefreshScope.canLoadPages(in: sessionStore),
                          fetchTargets.selected == project.id, !isCompactAllOverlayVisible,
                          enabledWorkspaceRuntimes.contains(.pi) else { return }
                    if browseScope.isAll {
                        await mergedCoordinator.refreshRuntime(
                            .pi, project: project, key: workspaceMergedPresentationKey(for: project), sessionStore: sessionStore
                        )
                    } else if selectedSingleRuntime == .pi {
                        await refreshWorkspaceSessions(
                            project: project, presentationKey: workspaceSessionPresentationKey(for: project), restartFromFirst: true
                        )
                    }
                }
            }
            .onChange(of: mergedRefreshScope.key) { previousKey, _ in
                if let previousKey {
                    piListRefreshTask?.cancel()
                    mergedCoordinator.cancelActiveRefresh(for: previousKey)
                }
            }
            .task(id: sessionRefreshScope) {
                guard !sessionRefreshScope.hasNoConfiguredHost,
                      let presentationKey = sessionRefreshScope.presentationKey,
                      let project = sessionStore.sidebarProjects.first(where: {
                          $0.id == presentationKey.workspaceID && $0.path == presentationKey.workspacePath
                      })
                else { return }
                // 已有首屏时，回到曾失败的 AGY 筛选时，如果连接已恢复，就补读该目录。
                // 混合页可能还没提交，因此以连接诊断为准。不要把失败态放进任务标识，避免循环重试。
                if !sessionRefreshScope.needsInitialLoad {
                    guard presentationKey.runtimeProvider == "agy",
                          case .failed = sessionLoadStates[presentationKey],
                          appStore.currentAgyListError == nil
                    else { return }
                }
                let reason = dragSignpostTracker.refreshReasonForSelection(project.id, isUserPaging: interaction.isUserPaging)
                dragSignpostTracker.consumePendingTap(ifMatching: project.id)
                await refreshWorkspaceSessions(
                    project: project, presentationKey: presentationKey,
                    restartFromFirst: !sessionRefreshScope.needsInitialLoad, reason: reason
                )
            }
            .task(id: mergedRefreshScope) {
                guard !mergedRefreshScope.hasNoConfiguredHost,
                      let mergedKey = mergedRefreshScope.key,
                      mergedCoordinator.needsInitialPages(for: mergedKey),
                      let project = sessionStore.sidebarProjects.first(where: {
                          $0.id == mergedKey.workspaceID && $0.path == mergedKey.workspacePath
                      })
                else { return }
                let reason = dragSignpostTracker.refreshReasonForSelection(project.id, isUserPaging: interaction.isUserPaging)
                dragSignpostTracker.consumePendingTap(ifMatching: project.id)
                await mergedCoordinator.refresh(
                    project: project,
                    key: mergedKey,
                    sessionStore: sessionStore,
                    reason: reason,
                    resumingMissingFirstPages: true
                )
            }
            .task(id: mergedAvailabilityReconcileScope) {
                guard !mergedAvailabilityReconcileScope.hasNoConfiguredHost,
                      let mergedKey = mergedAvailabilityReconcileScope.key,
                      let project = sessionStore.sidebarProjects.first(where: {
                          $0.id == mergedKey.workspaceID && $0.path == mergedKey.workspacePath
                      })
                else { return }
                await mergedCoordinator.reconcileAvailableRuntimeProviders(
                    project: project,
                    key: mergedKey,
                    sessionStore: sessionStore
                )
                if Task.isCancelled {
                    WorkspaceSwipeSignpost.recordCancel(layer: .pageTask, mode: .all, workspaceID: mergedKey.workspaceID, runtime: "all", cause: .scopeChange)
                }
            }
            .task(id: neighborPrefetchScope) {
                // 「全部」视图每切一个工作区都会并发请求多个运行时；不预先拉取左右相邻工作区，
                // 避免首屏进入或紧接着下拉刷新时消耗网关 thread/list 预算。
                guard !isProjectLayerPaused,
                      !browseScope.isAll,
                      fetchTargets.prefetch != nil else { return }
                // 当前页优先：等它自己的 task 先占住 single-flight，再补相邻页。
                for project in neighborWorkspaceProjects {
                    guard !Task.isCancelled else { return }
                    let presentationKey = workspaceSessionPresentationKey(for: project)
                    // 全局工作区可能已由会话库加载，但当前 Runtime 仍没有独立首屏；
                    // 预取必须按 Host、路径和 Runtime 的完整 key 判断，不能复用全局完成状态。
                    guard WorkspaceSessionPresentation.needsFirstPagePrefetch(
                        cachedPageState: runtimeSessionPagesByKey[presentationKey]
                    ) else {
                        continue
                    }
                    await refreshWorkspaceSessions(
                        project: project,
                        presentationKey: presentationKey,
                        reason: .prefetch
                    )
                }
            }
    }

    private func migrateLegacyWorkspaceAppearance() {
        appearanceStore.migrateLegacyValueIfNeeded(
            profileID: appStore.activeHostScope.profileID,
            endpoint: appStore.endpoint,
            profiles: appStore.connectionProfiles
        )
    }

    private var stripLayoutWidth: CGFloat {
        workspaceStripContainerWidth > 0
            ? workspaceStripContainerWidth
            : min(compactWorkspaceWidth ?? 0, WorkspaceStripLayout.maxContentWidth)
    }

    private var stripContentPadding: CGFloat {
        let pagePadding = hasCompactTabBar
            ? WorkbenchPageLayout.compactPadding : WorkbenchPageLayout.regularPadding
        let rowPadding = SessionIndexRowDensity.resolved(
            availableWidth: stripLayoutWidth,
            dynamicTypeSize: dynamicTypeSize
        ).horizontalPadding
        return pagePadding + rowPadding
    }

    /// 宽度够时 Runtime 筛选器并入胶囊行，内容头部整条消失；不够时退回列表上方独立一行。
    /// 判定统一由 `WorkspaceStripLayout` 处理，保证底部 Tab 栏与紧凑单画布保持一致布局。
    private var usesInlineRuntimePicker: Bool {
        WorkspaceStripLayout.usesInlineRuntimePicker(
            viewportWidth: stripLayoutWidth,
            hasBottomTabBar: hasBottomTabBar,
            contentPadding: stripContentPadding,
            enabledRuntimeCount: enabledWorkspaceRuntimes.count,
            dynamicTypeSize: dynamicTypeSize,
            isCompactSingleCanvas: isCompactSingleCanvas
        )
    }

    private func navigationContent(tokens: ThemeTokens) -> some View {
        workspaceBrowser(tokens: tokens)
            .accessibilityIdentifier("workspace.browser")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)
    }

    /// 目录操作固定在滚动区外，用文件夹区别于下方的新建会话。
    private func addWorkspaceChip(tokens: ThemeTokens) -> some View {
        WorkspaceAddDirectoryChip(tokens: tokens, action: presentOpenWorkspaceSheet)
    }

    @ViewBuilder
    private func workspaceBrowser(tokens: ThemeTokens) -> some View {
        if appStore.hasNoConfiguredHost {
            UnpairedHostEmptyStateView(
                context: CompactSingleCanvasPolicy.unpairedEmptyStateContext(
                    compactCanvasMode: compactCanvasMode?.wrappedValue
                ),
                bottomContentMargin: suggestionsBottomContentMargin,
                onConnectComputer: onConnectComputer
            )
        } else if compactCanvasMode != nil {
            VStack(spacing: 0) {
                workspaceStrip(tokens: tokens)
                    .background(tokens.workbenchCanvasBackground.ignoresSafeArea(edges: .top))
                    .zIndex(1)

                compactSingleCanvasContent(tokens: tokens)
                    .environment(\.compactSingleCanvasEmbedded, true)
            }
            .background {
                if includesCompactAllPage {
                    CompactGlobalSearchActivationObserver { isActive in
                        handleCompactGlobalSearchActiveChange(isActive)
                    }
                }
            }
            .task(id: runtimeRecheckScope) { await recheckUnavailableRuntimes() }
            .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
        } else if sessionStore.sidebarProjects.isEmpty {
            if sessionStore.isEstablishingConnection {
                // 首次连接这台电脑期间，catalog/open 的失败只是本轮尝试的结果；此时展示
                // "无法加载工作区" 会把仍在建立的连接说成结论。预热窗口结束后再落回原有空态。
                workspaceConnectingState(tokens: tokens)
            } else if catalogLoadState == .loading {
                workspaceLoadingState(tokens: tokens)
            } else if showsWorkspaceSuggestions {
                workspaceSuggestionsScrollView(tokens: tokens)
            } else {
                workspaceEmptyState(tokens: tokens)
            }
        } else {
            VStack(spacing: 0) {
                workspaceStrip(tokens: tokens)

                // 原来这里是一条硬分割线。控件带与内容之间的边界改由 scroll edge effect 表达，
                // 选中工作区的分支、Git 状态和活跃时间收进一行状态摘要。
                projectPager(tokens: tokens)
            }
            // 左右页共享同一台主机。只在浏览器出现、切换主机或更改启用项时自动复查，
            // 避免 LazyHStack 预装相邻页时逐页重读配置并刷新所有会话行。
            .task(id: runtimeRecheckScope) { await recheckUnavailableRuntimes() }
            .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
        }
    }

    private var runtimeRecheckScope: WorkspaceRuntimeRecheckScope {
        WorkspaceRuntimeRecheckScope(
            hostScope: appStore.activeHostScope,
            enabledRuntimes: enabledWorkspaceRuntimes
        )
    }

    private func recheckUnavailableRuntimes() async {
        let providers = sessionStore.confirmedRuntimeProviders
        guard !providers.isEmpty else { return }
        await WorkspaceSessionRuntimeChoice.recheckUnavailable(
            in: providers,
            enabledRuntimes: Set(enabledWorkspaceRuntimes)
        ) { choice in
            await sessionStore.retryRuntimeAvailability(choice.runtimeProvider)
        }
    }

    @ViewBuilder
    private func workspaceSuggestionsScrollView(tokens: ThemeTokens) -> some View {
        WorkspaceSuggestionsScrollView(
            projects: sessionStore.projects,
            bottomContentMargin: suggestionsBottomContentMargin,
            tokens: tokens,
            onOpen: openSuggestedWorkspace,
            onBrowseOther: presentDirectoryBrowser
        )
    }

    private func workspaceLoadingState(tokens: ThemeTokens) -> some View {
        WorkspaceWaitingPageView(tokens: tokens, header: { workspaceStrip(tokens: tokens) }) {
            LoadingStateView(
                title: L10n.text("ui.loading_workspace"),
                message: L10n.text("ui.reading_the_workspace_list_from_this_mac"),
                indicator: .connection
            )
        }
        .accessibilityIdentifier("workspace.loadingState")
    }

    private func workspaceConnectingState(tokens: ThemeTokens) -> some View {
        WorkspaceWaitingPageView(tokens: tokens, header: { workspaceStrip(tokens: tokens) }) {
            ConnectionWarmUpView(
                message: L10n.text("ui.workspaces_on_this_mac_appear_as_soon_as")
            )
        }
        .accessibilityIdentifier("workspace.connectingState")
    }

    private func workspaceEmptyState(tokens: ThemeTokens) -> some View {
        WorkspaceEmptyStateView(
            catalogLoadState: catalogLoadState,
            bottomContentMargin: suggestionsBottomContentMargin,
            tokens: tokens,
            onReload: { Task { await refreshCatalog(force: true) } },
            onOpenDirectory: presentDirectoryBrowser
        )
    }

    private var workspaceStripTarget: WorkspaceStripPositioning.Target? {
        if includesCompactAllPage, isCompactAllSelected {
            return WorkspaceStripPositioning.Target(
                hostScope: appStore.activeHostScope,
                workspaceID: CompactSingleCanvasPolicy.allPageID
            )
        }
        return effectiveSelectedWorkspaceID.map {
            WorkspaceStripPositioning.Target(hostScope: appStore.activeHostScope, workspaceID: $0)
        }
    }

    private func workspaceStrip(tokens: ThemeTokens) -> some View {
        let stripLeadingPadding = isCompactSingleCanvas
            ? CompactSingleCanvasPolicy.stripHorizontalPadding
            : stripContentPadding
        let stripTrailingPadding = isCompactSingleCanvas
            ? CompactSingleCanvasPolicy.stripHorizontalPadding
            : (hasCompactTabBar ? WorkbenchPageLayout.compactPadding : stripContentPadding)

        return HStack(spacing: hasCompactTabBar ? WorkspaceStripLayout.compactControlSpacing : 8) {
            WorkspaceStripScrollReader(selection: { workspaceStripTarget }) { proxy, positioning in
                // 收缩成头像是一种压缩手法：只有横向真的放不下时才该发生，
                // 而且必须渐进——只有“全展开”和“只展开选中项”两档时，
                // 项目一多就会整体跌到最压缩那一档，宽屏上白白浪费空间。
                //
                // 这里不用 ViewThatFits：它只会渲染被选中的那一个候选，
                // 于是“放得下”的档位全都是不可滚动的 HStack，一旦估算与实际渲染有出入，
                // 超出屏幕的胶囊就永远够不到。改成自己按可用宽度挑档位，
                // 外层恒为 ScrollView，估偏了最多是多展开/少展开一个名字。
                // 不用 GeometryReader：它会贪婪占满、首帧报 0 宽度，在离屏渲染
                // （视觉快照）里和真机行为不一致。onGeometryChange 只观测已经排好的
                // 真实宽度，不参与布局协商。
                ScrollView(.horizontal, showsIndicators: false) {
                    projectChips(
                        tokens: tokens,
                        positioning: positioning,
                        restingNameDisclosure: resolvedRestingNameDisclosure
                    )
                }
                .modifier(CompactWorkspaceStripTrailingFadeModifier(enabled: isCompactSingleCanvas))
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width > 0, workspaceStripViewportWidth != width else { return }
                    workspaceStripViewportWidth = width
                    pagerTransitionState.update(
                        restingNameDisclosure: WorkspaceStripLayout.restingNameDisclosure(
                            viewportWidth: effectiveProjectStripViewportWidth(rawWidth: width),
                            projectCount: totalStripChipCount,
                            allowsCompactFewProjectDisclosure: isCompactSingleCanvas
                        )
                    )
                }
                .onChange(of: selectedWorkspaceID) { previousID, selectedID in
                    handleWorkspaceSelectionHaptic(previousID: previousID, selectedID: selectedID)
                    guard !includesCompactAllPage, let selectedID else { return }
                    // 首次恢复选择直接定位，避免页面刚出现就自行滑动；后续切换与正文分页
                    // 共用同一个临界阻尼 token，快速反向点击或连续横滑时顶栏实时跟手联动。
                    withAnimation(previousID == nil ? nil : workspaceSelectionAnimation) {
                        proxy.scrollTo(selectedID, anchor: .center)
                    }
                }
                .onChange(of: compactPagerPositionID) { previousID, nextID in
                    guard includesCompactAllPage,
                          let nextID,
                          nextID != CompactSingleCanvasPolicy.emptyWorkspacePageID else { return }
                    let animation = (previousID == nil || interaction.suppressedAnimationID == nextID)
                        ? nil
                        : workspaceSelectionAnimation
                    withAnimation(animation) {
                        proxy.scrollTo(nextID, anchor: .center)
                    }
                }
            }

            if !sessionStore.sidebarProjects.isEmpty
                || (catalogLoadState != .loading && !sessionStore.isEstablishingConnection) {
                addWorkspaceChip(tokens: tokens)
                    .fixedSize()
            }

            // 宽屏把 Runtime 筛选器收进这一行，整条内容头部因此可以整体消失。
            // 分隔线和间距是刻意的：让这一行读成「左导航／右工具」的工具条，
            // 而不是一排并列的同级选择器——项目、添加目录和 Runtime 筛选并不同级。
            if usesInlineRuntimePicker {
                Divider()
                    .frame(height: 22)
                    .padding(.horizontal, 4)

                WorkspaceRuntimePicker(
                    browseScope: $browseScope,
                    availableRuntimeProviders: sessionStore.confirmedRuntimeProviders,
                    onRetryUnavailable: { choice in
                        await sessionStore.retryRuntimeAvailability(choice.runtimeProvider)
                    }
                )
            }
        }
        .padding(.leading, stripLeadingPadding)
        .padding(.trailing, stripTrailingPadding)
        .frame(height: WorkspaceStripLayout.stripHeight)
        .frame(maxWidth: WorkspaceStripLayout.maxContentWidth, alignment: .leading)
        // 只观测已经排好的整行宽度，不参与布局协商；插不插筛选器都读到同一个值。
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0, workspaceStripContainerWidth != width else { return }
            workspaceStripContainerWidth = width
        }
        .frame(maxWidth: .infinity, alignment: .center)
        // 项目与固定的目录按钮是独立操作，分组名称不能覆盖子控件的无障碍标识。
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("ui.workspace_list"))
    }

    @ViewBuilder
    private func chipStripGlassContainer<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        let usesGlassContainer = WorkspaceStripChipChromePolicy.usesGlassEffectContainer(
            interfaceStyle: interfaceStyle,
            reduceTransparency: reduceTransparency,
            increasedContrast: colorSchemeContrast == .increased,
            supportsLiquidGlass: WorkbenchGlassChromeStyle.supportsSystemLiquidGlass
        )
        if usesGlassContainer, #available(iOS 26.0, *) {
            // spacing: 0 让顶栏胶囊共享同一组 Liquid Glass 渲染通道，同时保持各胶囊边界分离不粘连。
            GlassEffectContainer(spacing: 0) {
                content()
            }
        } else {
            content()
        }
    }

    private func compactProjectNameLimit(count: Int, restingNameDisclosure: CGFloat) -> CGFloat? {
        guard hasCompactTabBar else { return nil }
        let contentWidth = isCompactSingleCanvas
            ? stripLayoutWidth - CompactSingleCanvasPolicy.stripHorizontalPadding * 2
            : stripLayoutWidth - stripContentPadding - WorkbenchPageLayout.compactPadding
        return WorkspaceStripLayout.compactNameWidthLimit(
            projectCount: count,
            viewportWidth: effectiveProjectStripViewportWidth(rawWidth: workspaceStripViewportWidth),
            contentWidth: contentWidth,
            restingNameDisclosure: restingNameDisclosure
        )
    }

    /// 所有项目始终保留同一份 View 身份；横滑期间通过逐胶囊 `@Observable` 过渡槽 1:1 裁切宽度，
    /// 仅相邻两颗胶囊响应滚动帧，远端胶囊零失效。
    private func projectChips(
        tokens: ThemeTokens,
        positioning: WorkspaceStripPositioning,
        restingNameDisclosure: CGFloat
    ) -> some View {
        let profileID = appStore.activeHostScope.profileID
        let projects = sessionStore.sidebarProjects
        let projectIDs = projects.map(\.id)
        let selectedTarget = workspaceStripTarget
        let activeSelectedID = selectedTarget?.workspaceID
        let nameWidthLimit = compactProjectNameLimit(
            count: projects.count,
            restingNameDisclosure: restingNameDisclosure
        )
        let iconStyle = appearanceStore.style(profileID: profileID)
        let characterAssignments: [String: WorkspaceCharacterIcon] = iconStyle.usesCharacters
            ? appearanceStore.characterAssignments(
                style: iconStyle,
                profileID: profileID,
                projectIDs: projectIDs
            )
            : [:]
        let emojiAssignments: [String: String] = iconStyle.usesCharacters
            ? [:]
            : appearanceStore.emojiAssignments(
                profileID: profileID,
                projectIDs: projectIDs
            )

        // 胶囊数量等于本机工作区数量，且每个都很轻；用 HStack 而不是 LazyHStack，
        // 否则选中项展开时宽度动画会因为懒加载复用而跳变。
        return chipStripGlassContainer {
            HStack(spacing: WorkspaceStripLayout.chipSpacing) {
                if compactCanvasMode != nil {
                    CompactWorkspaceAllChipHost(
                        mode: effectiveCompactCanvasMode,
                        isSelected: isCompactAllSelected,
                        isGlobalSearchOverrideActive: isCompactGlobalSearchOverrideActive,
                        currentWorkspaceID: effectiveSelectedWorkspaceID,
                        explicitHasCrossProjectAttention: hasCrossProjectAttention,
                        restingNameDisclosure: restingNameDisclosure,
                        transitionSlot: includesCompactAllPage ? pagerTransitionState.slot(for: 0) : nil,
                        tokens: tokens,
                        action: selectCompactAllCanvas
                    )
                    .background {
                        if let selectedTarget, selectedTarget.workspaceID == CompactSingleCanvasPolicy.allPageID {
                            WorkspaceStripChipVisibilityProbe { isVisible in
                                guard workspaceStripTarget == selectedTarget else { return }
                                positioning.recordVisibility(isVisible, for: selectedTarget)
                            }
                            .id(selectedTarget)
                        }
                    }
                    .id(CompactSingleCanvasPolicy.allPageID)
                }

                if (catalogLoadState == .loading || sessionStore.isEstablishingConnection)
                    && projects.isEmpty {
                    WorkspaceStripPlaceholderChips(
                        profileID: profileID,
                        appearanceStore: appearanceStore,
                        iconStyle: iconStyle,
                        restingNameDisclosure: restingNameDisclosure,
                        tokens: tokens
                    )
                } else {
                    ForEach(Array(projects.enumerated()), id: \.element.id) { projectIndex, project in
                        let displayedIcon: WorkspaceProjectIconContent = if iconStyle.usesCharacters {
                            .character(
                                characterAssignments[project.id]
                                    ?? appearanceStore.character(
                                        style: iconStyle,
                                        profileID: profileID,
                                        projectID: project.id
                                    )
                            )
                        } else {
                            .emoji(
                                emojiAssignments[project.id]
                                    ?? appearanceStore.emoji(profileID: profileID, projectID: project.id)
                            )
                        }
                        WorkspaceProjectChip(
                            project: project,
                            profileID: profileID,
                            appearanceStore: appearanceStore,
                            iconStyle: iconStyle,
                            displayedIcon: displayedIcon,
                            allProjectIDs: projectIDs,
                            isUnavailable: sessionStore.isWorkspaceUnavailable(project.id),
                            isSelected: isProjectLayerActive && activeSelectedID == project.id,
                            restingNameDisclosure: restingNameDisclosure,
                            nameWidthLimit: nameWidthLimit,
                            transitionSlot: pagerTransitionState.slot(
                                for: CompactSingleCanvasPolicy.pageIndex(
                                    forProjectIndex: projectIndex,
                                    includesAllPage: includesCompactAllPage
                                )
                            ),
                            allowsCustomization: true,
                            tokens: tokens
                        ) {
                            // 工作区页面只更新本地浏览选择，避免切换胶囊时意外改变当前会话上下文。
                            selectWorkspace(project)
                        } onOpenGitChanges: {
                            gitInspectionTarget = WorkspaceGitInspectionTarget(project: project)
                        } onConfirmRemove: {
                            removeWorkspace(project)
                        }
                        .background {
                            if let selectedTarget, selectedTarget.workspaceID == project.id {
                                WorkspaceStripChipVisibilityProbe { isVisible in
                                    guard workspaceStripTarget == selectedTarget else { return }
                                    positioning.recordVisibility(isVisible, for: selectedTarget)
                                }
                                .id(selectedTarget)
                            }
                        }
                        .id(project.id)
                    }
                }
            }
        }
        .padding(.vertical, isCompactSingleCanvas ? 6 : 8)
        .padding(.trailing, isCompactSingleCanvas ? CompactSingleCanvasPolicy.trailingFadeWidth : 0)
    }

    func cancelWorkspaceRefresh(for cancelledWorkspaceID: String, nextSelectedID: String?) {
        let cancelledKeys = sessionRefreshOwner.cancelForSelectionChange(
            previousWorkspaceID: cancelledWorkspaceID,
            retainingPrefetchKeys: retainedNeighborPrefetchKeys(
                selectedWorkspaceID: nextSelectedID,
                excludingWorkspaceID: cancelledWorkspaceID
            ),
            cause: .scopeChange
        )
        let cancelledSet = Set(cancelledKeys)
        for key in cancelledKeys where sessionLoadStates[key]?.isLoading == true {
            sessionLoadStates[key] = fallbackSessionLoadState(for: key)
        }
        sessionLoadInvocationTokens.remove {
            cancelledSet.contains($0) || $0.workspaceID == cancelledWorkspaceID
        }
        mergedCoordinator.cancelActiveRefresh(forWorkspaceID: cancelledWorkspaceID)
    }

    @ViewBuilder
    func workspaceDetail(
        project: AgentProject,
        showsStatusLine: Bool
    ) -> some View {
        if browseScope.isAll {
            let mergedKey = workspaceMergedPresentationKey(for: project)
            WorkspaceMergedDetailPageView(
                mergedCoordinator: mergedCoordinator,
                project: project,
                mergedKey: mergedKey,
                showsStatusLine: showsStatusLine,
                showsInlineRuntimePicker: usesInlineRuntimePicker,
                browseScope: $browseScope,
                preferredRuntime: preferredRuntime,
                currentDate: currentDate,
                onStartSession: onStartSession,
                onOpenSession: onOpenSession,
                bottomContentMargin: bottomContentMargin
            )
        } else {
            let presentationKey = workspaceSessionPresentationKey(for: project)
            // Store 已有首屏时先按当前 Runtime 投影，避免进入工作区或切换筛选后先退回骨架屏；
            // authoritative 请求仍会在后台刷新，并在返回后接管独立 cursor 与 hasMore。
            let projection: WorkspaceSingleRuntimeProjection = {
                let token = WorkspaceSwipeSignpost.beginDetailProjection(workspaceID: project.id, mode: .single)
                let value = sessionStore.cachedSingleRuntimeProjection(
                    workspaceID: project.id,
                    runtimeProvider: presentationKey.runtimeProvider,
                    pageState: runtimeSessionPagesByKey[presentationKey],
                    visibleLimit: workspaceSessionVisibleLimit(for: presentationKey)
                )
                WorkspaceSwipeSignpost.endDetailProjection(
                    token, rawCount: value.storedSessions.count, visibleCount: value.visibleSessions.count
                )
                return value
            }()
            let loadState = sessionLoadState(for: presentationKey)
            WorkspaceDetailView(
                statusLine: WorkspaceUnavailableStatusLine(isUnavailable: showsStatusLine),
                showsStatusLine: showsStatusLine,
                // 胶囊行已经承载筛选器时，详情页不再自己画一条筛选行。
                showsInlineRuntimePicker: usesInlineRuntimePicker,
                // Store 保留全部已取回 root 作为预取缓冲；工作区详情按 20 条窗口逐步展开，
                // 不能让一次超采样把首屏从 20 条直接放大到 50 条。
                recentSessions: projection.visibleSessions,
                unreadHistorySessionIDs: sessionStore.unreadHistorySessionIDs,
                sessionLoadState: loadState,
                hasInitialSessionContent: projection.hasInitialContent,
                canLoadMoreSessions: projection.canLoadMore,
                browseScope: $browseScope,
                preferredRuntime: preferredRuntime,
                confirmedRuntimeProviders: sessionStore.confirmedRuntimeProviders,
                runtimeDiagnostic: sessionStore.workspaceRuntimeNotice(for: selectedSingleRuntime),
                onRetryUnavailable: { choice in
                    await sessionStore.retryRuntimeAvailability(choice.runtimeProvider)
                },
                currentDate: currentDate,
                onRefreshSessions: {
                    Task {
                        await refreshWorkspaceSessions(
                            project: project,
                            presentationKey: presentationKey,
                            restartFromFirst: true,
                            reason: .manual
                        )
                    }
                },
                onLoadMoreSessions: {
                    await loadMoreWorkspaceSessions(project: project, presentationKey: presentationKey)
                },
                onStartSession: { runtimeChoice in
                    onStartSession(project, runtimeChoice)
                },
                onOpenSession: onOpenSession,
                bottomContentMargin: bottomContentMargin
            )
        }
    }

    func presentDirectoryBrowser() {
        openWorkspacePresenter.present(model: OpenWorkspaceSheetModel(startsInBrowser: true))
    }

    func presentOpenWorkspaceSheet() {
        openWorkspacePresenter.present()
    }

    var suggestionsBottomContentMargin: CGFloat {
        WorkspaceBottomContentMarginPolicy.resolvedMargin(
            explicitMargin: bottomContentMargin,
            hasCompactTabBar: hasCompactTabBar,
            hasBottomTabBar: hasBottomTabBar,
            environmentClearance: bottomChromeClearance,
            includesFloatingActionButtonAllowance: false
        )
    }

    private var selectedProject: AgentProject? {
        guard let selectedWorkspaceID else {
            return nil
        }
        return sessionStore.sidebarProjects.first { $0.id == selectedWorkspaceID }
    }

    /// 成功加载后即使没有候选项目，也要保留直接浏览文件夹的入口。
    /// 目录加载失败时仍走原有的错误空态和「重新加载」。
    var showsWorkspaceSuggestions: Bool {
        if case .failed = catalogLoadState { return false }
        return catalogLoadState == .loaded || !sessionStore.projects.isEmpty
    }

    func openSuggestedWorkspace(_ project: AgentProject) async -> WorkspaceOpenOutcome {
        let outcome = await sessionStore.openWorkspaceOutcome(path: WorkspacePathIdentity.hostDirectoryPath(project.path))
        if case .opened(let workspaceID) = outcome {
            // 与「打开文件夹」Sheet 成功后的处理一致：显式切到新工作区。
            selectWorkspace(id: workspaceID)
        }
        return outcome
    }

    /// 当前有效选中工作区；首帧 `selectedWorkspaceID` 尚未由 `synchronizeSelection()` 写入时
    /// 按同一恢复优先级回落到有效目录项，确保首次进入工作区首帧即展开对应胶囊。
    var effectiveSelectedWorkspaceID: String? {
        WorkspaceBrowseSelectionState.resolvedWorkspaceID(
            current: selectedWorkspaceID,
            retainedCurrent: selectedWorkspaceID.map { sessionStore.retainedWorkspaceID(for: $0) },
            remembered: rememberedWorkspaceID,
            activeProjectID: sessionStore.selectedProjectID,
            projectIDs: sessionStore.sidebarProjects.map(\.id)
        )
    }

    private func synchronizeSelection() {
        restoreWorkspaceSelection(effectiveSelectedWorkspaceID)
    }

    private func removeWorkspace(_ project: AgentProject) {
        // 当前浏览选择可以被移出；目录列表变化后，现有同步逻辑会选择剩余目录。
        runtimeSessionPagesByKey = runtimeSessionPagesByKey.filter { $0.key.workspaceID != project.id }
        sessionLoadStates = sessionLoadStates.filter { $0.key.workspaceID != project.id }
        sessionLoadInvocationTokens.remove { $0.workspaceID == project.id }
        workspaceSessionVisibleLimitByKey = workspaceSessionVisibleLimitByKey.filter {
            $0.key.workspaceID != project.id
        }
        mergedCoordinator.removeWorkspace(workspaceID: project.id)
        sessionStore.forgetWorkspace(project)
    }

    private var enabledWorkspaceRuntimes: [WorkspaceSessionRuntimeChoice] {
        WorkspaceSessionRuntimeChoice.enabledRuntimes(from: enabledRuntimesRawValue)
    }

    private var selectedSingleRuntime: WorkspaceSessionRuntimeChoice {
        browseScope.singleRuntimeChoice ?? preferredRuntime
    }

    /// LazyHStack 会预先构建左右相邻页；提前取回它们的首屏窗口，
    /// 否则滑动落地时才开始请求，会先看到骨架屏再跳成列表。
    /// 只取紧邻的前后各一页，且只取当前浏览范围——不做整库预热。
    private var neighborWorkspaceProjects: [AgentProject] {
        let projects = sessionStore.sidebarProjects
        guard let targetID = fetchTargets.prefetch,
              let index = projects.firstIndex(where: { $0.id == targetID }) else {
            return []
        }
        return [index - 1, index + 1]
            .filter { projects.indices.contains($0) }
            .map { projects[$0] }
    }

    private var neighborPrefetchScope: String {
        (
            [appStore.activeHostScope.profileID,
             appStore.hasNoConfiguredHost ? "no-host" : "host",
             isCompactAllOverlayVisible ? "all-overlay" : "workspace",
             browseScope.id,
             enabledRuntimesRawValue,
             fetchTargets.prefetch ?? ""]
                + neighborWorkspaceProjects.map(\.id)
        ).joined(separator: "|")
    }

    /// 计算新选中页 `[index - 1, index + 1]` 窗口内允许继续保留的独立邻页预取 key 集合；
    /// 始终排除 `excludingWorkspaceID`（上一选中页），确保上一页刷新永远被取消。
    private func retainedNeighborPrefetchKeys(
        selectedWorkspaceID: String?,
        excludingWorkspaceID: String?
    ) -> Set<WorkspaceSessionPresentationKey> {
        guard !browseScope.isAll, let selectedWorkspaceID else {
            return []
        }
        let projects = sessionStore.sidebarProjects
        guard let index = projects.firstIndex(where: { $0.id == selectedWorkspaceID }) else {
            return []
        }
        let windowProjects = [index - 1, index, index + 1]
            .filter { projects.indices.contains($0) }
            .map { projects[$0] }
            .filter { $0.id != excludingWorkspaceID }
        return Set(windowProjects.map(workspaceSessionPresentationKey(for:)))
    }

    private func workspaceSessionPresentationKey(for project: AgentProject) -> WorkspaceSessionPresentationKey {
        WorkspaceSessionPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            runtimeProvider: selectedSingleRuntime.runtimeProvider
        )
    }

    private func workspaceMergedPresentationKey(for project: AgentProject) -> WorkspaceMergedPresentationKey {
        WorkspaceMergedPresentationKey(
            hostScope: appStore.activeHostScope,
            workspaceID: project.id,
            workspacePath: project.path,
            enabledRuntimes: enabledWorkspaceRuntimes
        )
    }

    private func workspaceSessionVisibleLimit(for key: WorkspaceSessionPresentationKey) -> Int {
        max(
            SessionStore.initialSessionPageLimit,
            workspaceSessionVisibleLimitByKey[key] ?? SessionStore.initialSessionPageLimit
        )
    }

    private func canCommitWorkspaceSessions(for key: WorkspaceSessionPresentationKey) -> Bool {
        !Task.isCancelled && sessionRefreshOwner.isActive
            && !appStore.hasNoConfiguredHost && !appStore.isCredentialMemorySuspended
            && appStore.activeHostScope == key.hostScope
            && sessionStore.sidebarProjects.contains { $0.id == key.workspaceID && $0.path == key.workspacePath }
    }

    private func loadMoreWorkspaceSessions(
        project: AgentProject,
        presentationKey: WorkspaceSessionPresentationKey
    ) async {
        let currentVisibleLimit = workspaceSessionVisibleLimit(for: presentationKey)
        let targetVisibleLimit = WorkspaceSessionPresentation.nextVisibleLimit(
            current: currentVisibleLimit,
            pageSize: SessionStore.expandedSessionPageLimit
        )
        var pageState = runtimeSessionPagesByKey[presentationKey] ?? WorkspaceRuntimeSessionPageState()
        let loadedCount = pageState.sessions.count
        if WorkspaceSessionPresentation.shouldRequestRemotePage(
            loadedCount: loadedCount,
            targetVisibleLimit: targetVisibleLimit,
            remoteHasMore: pageState.hasMore
        ) {
            // 重新加载会替换整个首屏。旧游标请求不得覆盖新首屏或把刚消失的错误横幅写回来。
            guard !sessionLoadState(for: presentationKey).isLoading,
                  canCommitWorkspaceSessions(for: presentationKey) else { return }
            let invocationID = sessionLoadInvocationTokens.begin(for: presentationKey)
            let isCurrent = {
                sessionLoadInvocationTokens.isCurrent(invocationID, for: presentationKey)
                    && canCommitWorkspaceSessions(for: presentationKey)
            }
            do {
                let loadMoreContext = WorkspaceSwipeSignpost.derivedRPCContext(
                    workspaceID: project.id, runtime: presentationKey.runtimeProvider,
                    mode: .single, pageIndex: pageState.observedNextPageIndex, isRetry: false
                )
                let page = try await WorkspaceSwipeSignpost.$rpcContext.withValue(loadMoreContext) {
                    try await sessionStore.workspaceRuntimeSessionsPage(
                        projectID: project.id,
                        runtimeProvider: presentationKey.runtimeProvider,
                        cursor: pageState.nextCursor,
                        limit: SessionStore.expandedSessionPageLimit,
                        excludingListableSessionIDs: Set(pageState.sessions.map(\.id)),
                        isRequestCurrent: presentationKey.runtimeProvider == "agy" ? isCurrent : nil
                    )
                }
                guard isCurrent() else { return }
                pageState.append(page)
                runtimeSessionPagesByKey[presentationKey] = pageState
                sessionLoadStates[presentationKey] = .loaded
            } catch {
                guard isCurrent(), case .failed(let message) = workspaceSessionLoadFailureDisposition(
                    error, runtimeProvider: presentationKey.runtimeProvider
                ) else { return }
                recordSessionLoadFailure(error, message: message, project: project, key: presentationKey)
            }
        }

        guard appStore.activeHostScope == presentationKey.hostScope,
              let currentProject = sessionStore.sidebarProjects.first(where: { $0.id == project.id }),
              currentProject.path == presentationKey.workspacePath
        else {
            return
        }
        workspaceSessionVisibleLimitByKey[presentationKey] = WorkspaceSessionPresentation.committedVisibleLimit(
            current: currentVisibleLimit,
            target: targetVisibleLimit,
            loadedCount: runtimeSessionPagesByKey[presentationKey]?.sessions.count ?? pageState.sessions.count
        )
    }

    private func syncCatalogLoadState() {
        let nextState = tabReenterCoordinator.catalogLoad.state
        if catalogLoadState != nextState {
            catalogLoadState = nextState
        }
    }

    func refreshCatalog(force: Bool = false) async {
        guard !appStore.hasNoConfiguredHost else { return }
        let hostScope = appStore.activeHostScope
        let hasCachedProjects = !sessionStore.sidebarProjects.isEmpty
        if !force,
           tabReenterCoordinator.shouldSkipAutomaticCatalogRefresh(
               hostScope: hostScope,
               hasCachedProjects: hasCachedProjects,
               now: currentDate()
           ) {
            return
        }
        // 已有缓存目录时后台静默刷新，不再把 catalogLoadState 切为 .loading 触发二次 body 震荡。
        let invocationID = tabReenterCoordinator.catalogLoad.begin(showsLoadingState: !hasCachedProjects)
        syncCatalogLoadState()
        onCatalogRefreshEvent?(invocationID, false)
        defer { onCatalogRefreshEvent?(invocationID, true) }
        do {
            try await sessionStore.refreshWorkspaceCatalog()
            guard tabReenterCoordinator.catalogLoad.isCurrent(invocationID) else {
                return
            }
            guard !Task.isCancelled else {
                tabReenterCoordinator.catalogLoad.complete(
                    invocationID,
                    result: .cancelled,
                    hasCachedProjects: !sessionStore.sidebarProjects.isEmpty
                )
                syncCatalogLoadState()
                return
            }
            // D5：进入工作区 Tab 与目录同步不再批量探测所有目录的 Git 摘要，
            // 改由用户点开「Git 变更」按需探测，避免每次进页触发 N×(5~6) 个只读 git 子进程。
            tabReenterCoordinator.recordCatalogRefreshSuccess(
                hostScope: hostScope,
                at: currentDate()
            )
            tabReenterCoordinator.catalogLoad.complete(
                invocationID,
                result: .loaded,
                hasCachedProjects: !sessionStore.sidebarProjects.isEmpty
            )
            syncCatalogLoadState()
        } catch {
            tabReenterCoordinator.catalogLoad.complete(
                invocationID,
                result: isCancellationError(error) ? .cancelled : .failed(UserFacingError(error).message),
                hasCachedProjects: !sessionStore.sidebarProjects.isEmpty
            )
            syncCatalogLoadState()
        }
    }

    func refreshWorkspaceContent(projectID: String) async {
        let startedAt = ProcessInfo.processInfo.systemUptime
        SessionListDiagnostics.refreshStage("manual_begin", startedAt: startedAt, source: .workspaceForeground)
        defer {
            // 取消或失效响应也必须留下总耗时，不能只依赖 Store 成功提交的日志。
            SessionListDiagnostics.refreshStage("manual_end", startedAt: startedAt, source: .workspaceForeground)
        }
        guard sessionRefreshOwner.isActive,
              !appStore.hasNoConfiguredHost,
              !appStore.isCredentialMemorySuspended,
              selectedWorkspaceID == projectID,
              let project = sessionStore.sidebarProjects.first(where: { $0.id == projectID })
        else {
            return
        }
        let hostScope = appStore.activeHostScope
        if browseScope.isAll {
            let mergedKey = workspaceMergedPresentationKey(for: project)
            await mergedCoordinator.refresh(
                project: project,
                key: mergedKey,
                sessionStore: sessionStore,
                restartFromFirst: true,
                reason: .manual
            )
        } else {
            let presentationKey = workspaceSessionPresentationKey(for: project)
            // 下拉先提交用户正在看的会话列表，目录和全部工作区的 Git 摘要不能挡住它。
            await refreshWorkspaceSessions(
                project: project,
                presentationKey: presentationKey,
                restartFromFirst: true,
                reason: .manual
            )
        }
        // 目录同步要活过这次下拉手势本身，所以不能用 refreshable 任务的取消状态当门槛：
        // 指示器结束时这个任务就会被取消，拿它当条件会让后台同步永远起不来。
        // 页面离开和 Host 切换由 onDisappear 与 onChange 取消后台任务，语义不受影响。
        guard appStore.activeHostScope == hostScope else { return }
        // 下拉完成只等待会话；目录同步在后台补齐，同一页面尚未完成的请求直接复用。
        startManualCatalogRefresh(hostScope: hostScope)
    }

    private func refreshWorkspaceSessions(
        project: AgentProject,
        presentationKey: WorkspaceSessionPresentationKey,
        restartFromFirst: Bool = false,
        reason: WorkspaceSwipeSignpost.RefreshReason = .initial
    ) async {
        // 有效手动操作在进入 owner 前也可能被 SwiftUI 取消等待者。
        // 页面 owner 的活动状态与 Store 的 Host/路径 lease 决定它是否还能启动。
        guard !appStore.hasNoConfiguredHost,
              !appStore.isCredentialMemorySuspended,
              appStore.activeHostScope == presentationKey.hostScope,
              sessionStore.sidebarProjects.contains(where: {
                  $0.id == project.id && $0.path == presentationKey.workspacePath
              }) else { return }
        let kind: WorkspaceSessionRefreshOwner.RefreshKind = (reason == .prefetch)
            ? .neighborPrefetch
            : .selectedPage
        await sessionRefreshOwner.refresh(
            key: presentationKey,
            kind: kind,
            reuseInFlight: !restartFromFirst,
            allowsCancelledWaiter: restartFromFirst
        ) {
            await performWorkspaceSessionsRefresh(
                project: project, presentationKey: presentationKey, restartFromFirst: restartFromFirst, reason: reason
            )
        }
    }

    private func performWorkspaceSessionsRefresh(
        project: AgentProject,
        presentationKey: WorkspaceSessionPresentationKey,
        restartFromFirst: Bool,
        reason: WorkspaceSwipeSignpost.RefreshReason = .initial
    ) async {
        let logicalToken = WorkspaceSwipeSignpost.beginLogicalRefresh(
            workspaceID: project.id, runtime: presentationKey.runtimeProvider, mode: .single, reason: reason
        )
        var logicalOutcome: WorkspaceSwipeSignpost.LogicalOutcome = .cancelled
        defer { WorkspaceSwipeSignpost.endLogicalRefresh(logicalToken, outcome: logicalOutcome) }
        // 每个 Runtime 独立占有提交 token；切换筛选不会让旧请求覆盖当前 Runtime 的缓存。
        let invocationID = sessionLoadInvocationTokens.begin(for: presentationKey)
        let isCurrent = {
            sessionLoadInvocationTokens.isCurrent(invocationID, for: presentationKey)
                && canCommitWorkspaceSessions(for: presentationKey)
        }
        let canonicalSessionIDsBeforeLoad = Set<SessionID>(
            sessionStore.directoryScopedSessions(
                workspaceID: project.id,
                runtimeProvider: presentationKey.runtimeProvider
            ).map(\.id)
        )
        sessionLoadStates[presentationKey] = .loading
        let rpcContext = WorkspaceSwipeSignpost.derivedRPCContext(
            workspaceID: project.id, runtime: presentationKey.runtimeProvider, mode: .single, isRetry: false
        )
        do {
            // 仅在通道配置曾不可用时重读配置。单助手握手失败直接重试该助手，保留其余连接。
            if restartFromFirst, presentationKey.runtimeProvider == "agy",
               sessionStore.runtimeChannelDiagnosticsByProvider["agy"] != nil
                || sessionStore.confirmedUnavailableRuntimeProviders.contains("agy") {
                _ = await sessionStore.retryRuntimeAvailability("agy")
                guard isCurrent() else { throw CancellationError() }
            }
            let page = try await WorkspaceSwipeSignpost.$rpcContext.withValue(rpcContext) {
                try await sessionStore.workspaceRuntimeSessionsPage(
                    projectID: project.id,
                    runtimeProvider: presentationKey.runtimeProvider,
                    cursor: nil,
                    limit: SessionStore.initialSessionPageLimit,
                    restartFromFirst: restartFromFirst,
                    preservesWireOrder: true,
                    isRequestCurrent: presentationKey.runtimeProvider == "agy" ? isCurrent : nil
                )
            }
            guard sessionLoadInvocationTokens.isCurrent(invocationID, for: presentationKey) else {
                logicalOutcome = .superseded
                return
            }
            guard canCommitWorkspaceSessions(for: presentationKey) else {
                sessionLoadStates[presentationKey] = fallbackSessionLoadState(for: presentationKey)
                logicalOutcome = .cancelled
                return
            }
            var nextState = WorkspaceRuntimeSessionPageState()
            nextState.replace(
                with: page,
                canonicalSessionIDsBeforeLoad: canonicalSessionIDsBeforeLoad,
                retainingCachedPreviewIDs: sessionStore.cachedPreviewSessionIDs
            )
            runtimeSessionPagesByKey[presentationKey] = nextState
            mergedCoordinator.applySingleRuntimeFirstPage(
                page, for: presentationKey, to: workspaceMergedPresentationKey(for: project), sessionStore: sessionStore
            )
            workspaceSessionVisibleLimitByKey[presentationKey] = SessionStore.initialSessionPageLimit
            sessionLoadStates[presentationKey] = .loaded
            logicalOutcome = .ok
        } catch {
            guard sessionLoadInvocationTokens.isCurrent(invocationID, for: presentationKey) else {
                logicalOutcome = .superseded
                return
            }
            guard canCommitWorkspaceSessions(for: presentationKey) else {
                sessionLoadStates[presentationKey] = fallbackSessionLoadState(for: presentationKey)
                logicalOutcome = .cancelled
                return
            }
            switch workspaceSessionLoadFailureDisposition(error, runtimeProvider: presentationKey.runtimeProvider) {
            case .cancelled:
                sessionLoadStates[presentationKey] = fallbackSessionLoadState(for: presentationKey)
                logicalOutcome = .cancelled
            case .failed(let message):
                recordSessionLoadFailure(error, message: message, project: project, key: presentationKey)
                logicalOutcome = .failed
            }
        }
    }

    private func recordSessionLoadFailure(
        _ error: Error,
        message: String,
        project: AgentProject,
        key: WorkspaceSessionPresentationKey
    ) {
        sessionLoadStates[key] = .failed(message)
        // 只有 AGY 握手、适配器等连接故障应影响同目录下另一种筛选。
        // 单次翻页失败、取消和别的助手的错误留在当前页。
        guard key.runtimeProvider == "agy", SessionStore.isAgyListConnectionFailure(error) else { return }
        mergedCoordinator.applyAgyListFailure(
            message, for: key, to: workspaceMergedPresentationKey(for: project), sessionStore: sessionStore
        )
    }

    private func startManualCatalogRefresh(hostScope: HostScope) {
        guard manualCatalogRefreshTask == nil,
              !appStore.hasNoConfiguredHost,
              !appStore.isCredentialMemorySuspended,
              appStore.activeHostScope == hostScope else {
            return
        }
        let invocationID = UUID()
        manualCatalogRefreshInvocationID = invocationID
        manualCatalogRefreshTask = Task { @MainActor in
            guard !Task.isCancelled,
                  !appStore.hasNoConfiguredHost,
                  appStore.activeHostScope == hostScope,
                  !appStore.isCredentialMemorySuspended else {
                guard manualCatalogRefreshInvocationID == invocationID else { return }
                manualCatalogRefreshTask = nil
                manualCatalogRefreshInvocationID = nil
                return
            }
            await refreshCatalog(force: true)
            // 被取消的旧任务可能晚于新任务返回，只允许当前 owner 清理句柄。
            guard manualCatalogRefreshInvocationID == invocationID else { return }
            manualCatalogRefreshTask = nil
            manualCatalogRefreshInvocationID = nil
        }
    }

    private func cancelManualCatalogRefresh() {
        manualCatalogRefreshTask?.cancel()
        manualCatalogRefreshTask = nil
        manualCatalogRefreshInvocationID = nil
    }

    private func sessionLoadState(for key: WorkspaceSessionPresentationKey) -> WorkspaceSessionLoadState {
        let state = sessionLoadStates[key] ?? fallbackSessionLoadState(for: key)
        if key.runtimeProvider == "agy", !state.isLoading, key.hostScope == appStore.activeHostScope,
           let message = appStore.currentAgyListError {
            return .failed(message)
        }
        return state
    }

    private func fallbackSessionLoadState(for key: WorkspaceSessionPresentationKey) -> WorkspaceSessionLoadState {
        runtimeSessionPagesByKey[key]?.hasLoadedFirstPage == true ? .loaded : .idle
    }
}
