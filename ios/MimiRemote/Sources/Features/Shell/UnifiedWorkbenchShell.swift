import SwiftUI

/// iPad 和 iPhone 共用同一套路由；宽屏使用侧栏，窄屏使用真正的 push 导航。
/// 不能只依赖 NavigationSplitView 自动折叠：折叠后的详情列没有返回栈，也就没有系统左缘返回手势。
struct UnifiedWorkbenchShell: View {
    @EnvironmentObject var appStore: AppStore
    @EnvironmentObject var sessionStore: SessionStore
    @EnvironmentObject var themeStore: ThemeStore
    @EnvironmentObject var workspaceAppearanceStore: WorkspaceAppearanceStore
    @EnvironmentObject private var notificationResponseAdapter: SessionNotificationResponseAdapter
    @EnvironmentObject var managedConnectionEntitlementStore: ManagedConnectionEntitlementStore
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency
    @Namespace var presentationNamespace

    @Binding var showingInspector: Bool
    @Binding var restorationRoute: WorkbenchRestorationRoute
    var notificationDetail: NotificationDetailPresentation? = nil
    var interfaceIdiom: UIUserInterfaceIdiom? = nil
    @State var navigationState = WorkbenchNavigationState()
    @StateObject var settingsNavigation = SettingsNavigationState(isWorkbench: true)
    @StateObject var settingsQRCodeScanner = ConnectionQRCodeScannerPresentation()
    @State private var lastCompactNavigation: Bool?
    @State private var isLandscapeWindow = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @SceneStorage("workbench.floatingSidebarVisible") private var storedFloatingSidebarVisible = true
    /// 仅供升级后首启一次性读取旧版 `@SceneStorage` 值并迁移至 `compactSelectedTabStorage`；
    /// 运行期永不回写，也不在 `body` 读取，避免切 Tab 触发第二轮 Shell 失效。
    @SceneStorage(CompactSelectedTabPersistenceBox.defaultStorageKey)
    private var legacySceneStoredCompactTabRawValue = ""
    @State var compactSelectedTabStorage = CompactSelectedTabPersistenceBox()
    @State private var floatingSidebarPresentation = FloatingSidebarPresentationState()
    @State private var floatingSidebarRenderedProgress = FloatingSidebarRenderedProgressTracker(
        initialValue: FloatingSidebarVisibility.open.progress
    )
    @State private var didRestoreFloatingSidebarVisibility = false
    @State private var sheetPresentationState = WorkbenchSheetPresentationState()
    @State private var presentedHostSwitchNoticeID: UUID?
    /// 横幅的「重新配对」打开设置 sheet 时，要直接落到设备页并弹出扫码页（#554）。
    /// 只对那一次呈现出 true，sheet 关闭时复位，普通打开设置不受影响。
    @State private var settingsSheetOpensRepair = false
    @State private var isMigratingSettingsSheetToWide = false
    @State private var lastPresentedSheetDestination: WorkbenchSheetDestination?
    @State private var inspectorPresentationState = InspectorPresentationState()
    @State var sessionActionPresentation: SessionActionPresentation?
    @State private var transcriptPresentation = ConversationTranscriptPresentation()
    @State private var notificationVisibilitySceneID = UUID()
    @State var navigationBindingScheduler = WorkbenchNavigationBindingScheduler()
    @State private var layoutModeCommitGate = WorkbenchLayoutModeCommitGate()
    @StateObject private var sidebarHighlightCoordinator = SessionSidebarHighlightCoordinator()
    @State private var didApplyDebugLaunchRoute = false
    @State private var selectedRelatedSubagent: SessionContextSubagent?
    @State private var relatedSubagentParentID: SessionID?
    @AppStorage(WorkspaceSessionRuntimeChoice.preferenceKey)
    private var preferredWorkspaceRuntimeRawValue = WorkspaceSessionRuntimeChoice.codex.rawValue
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
    var enabledWorkspaceRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
    @AppStorage(WorkspaceSessionBrowseScope.defaultShowAllRuntimesPreferenceKey)
    private var defaultShowAllWorkspaceRuntimes = false
    @State var workspaceRuntimeSelection = WorkspaceRuntimeSelectionState()
    @State var workspaceBrowseSelection = WorkspaceBrowseSelectionBox()
    @State private var compactSingleCanvasBridge = CompactSingleCanvasBridge()
    @StateObject private var draftOpenWorkspacePresenter = OpenWorkspaceSheetPresenter()
    @State var wideSelectedWorkspaceID = "all"
    @State var wideRuntimeFilter: WorkspaceSessionBrowseScope = .all
    @StateObject var wideOpenWorkspacePresenter = OpenWorkspaceSheetPresenter()
    @State var wideGitInspectionTarget: WorkspaceGitInspectionTarget?
    @State var wideIconPickerTarget: AgentProject?
    @State var wideRemoveWorkspaceTarget: AgentProject?
    @State private var allSessionsRequestID: UUID?
    @State var sessionHistory = WorkbenchSessionHistory()
    @State var isSessionJumpPanelPresented = false
    @State var sidebarShortcutCache = WorkbenchSidebarShortcutCache()

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let scope = sessionScopeSync
        let interfaceIdiom = interfaceIdiom ?? UIDevice.current.userInterfaceIdiom

        GeometryReader { proxy in
            let makeLayout = { (keepsCompactNavigation: Bool?) in
                WorkbenchLayout(
                    containerWidth: proxy.size.width,
                    horizontalSizeClass: horizontalSizeClass,
                    isPad: interfaceIdiom == .pad,
                    isPhone: interfaceIdiom == .phone,
                    keepsCompactNavigation: keepsCompactNavigation
                )
            }
            // 相机权限、扫码和重命名期间保留呈现宿主；关闭后再切换导航容器，
            // 防止系统把仍在编辑的 sheet 当作旧视图的一部分销毁。
            let proposedLayout = makeLayout(settingsModalIsPresented ? lastCompactNavigation : nil)
            // 越过分界时先按已提交的导航形态排版，换树交给 layoutModeCommitGate（#755）。
            let layout = lastCompactNavigation.map { committed in
                committed == proposedLayout.usesCompactNavigation
                    ? proposedLayout
                    : makeLayout(committed)
            } ?? proposedLayout

            // 分开推断展示层与生命周期修饰器，避免 Xcode 26 在整条链上类型检查超时。
            let presentedWorkbench = Group {
                // 三种布局各自擦除类型，见 WorkbenchShellErasedLayouts.swift（#865）。
                if layout.usesCompactNavigation {
                    compactLayoutBox(
                        layout: layout,
                        tokens: tokens,
                        bottomSafeAreaInset: proxy.safeAreaInsets.bottom
                    )
                } else if layout.usesFloatingSidebarSurface {
                    floatingLayoutBox(
                        layout: layout,
                        tokens: tokens,
                        top: proxy.frame(in: .global).minY,
                        bottomSafeAreaInset: proxy.safeAreaInsets.bottom
                    )
                } else {
                    splitLayoutBox(
                        layout: layout,
                        tokens: tokens,
                        bottomSafeAreaInset: proxy.safeAreaInsets.bottom
                    )
                }
            }
            // 前台提醒和操作反馈属于工作台，不盖住正在核验来源的通知。
            .operationFeedbackToasts(
                showsHostSwitchNotice: hostSwitchNoticeVisibility(inSettingsSheet: false),
                presentedHostSwitchNoticeID: $presentedHostSwitchNoticeID
            )
            .foregroundSessionNoticeToasts()
            // 保持真实导航栈和时间线挂载，在同一详情列完成选路、测高与定位。
            .disabled(notificationDetail != nil)
            .allowsHitTesting(notificationDetail == nil)
            .accessibilityHidden(notificationDetail != nil)
            .overlay {
                if let notificationDetail {
                    notificationDetailBox(notificationDetail, layout: layout, tokens: tokens)
                        .id(notificationDetail.intent)
                }
            }
            .sheet(
                item: sheetPresentationBinding,
                onDismiss: dismissSheet
            ) { presentation in
                workbenchSheetBox(
                    presentation: presentation,
                    layout: layout
                )
            }
            .focusedSceneValue(\.workbenchCommands, notificationDetail == nil ? keyboardCommandActions(layout: layout) : nil)
            .sheet(isPresented: $isSessionJumpPanelPresented) {
                SessionJumpPanel(
                    sections: sidebarMonitorSections(now: Date()),
                    allSessions: SessionStore.sortedSessions(sessionStore.openedWorkspaceSessionLibrarySessions),
                    cachedPreviewSessionIDs: sessionStore.cachedPreviewSessionIDs,
                    onOpen: { openSession($0, source: .sessions, layout: layout) }
                )
                .environmentObject(themeStore)
            }

            presentedWorkbench.onAppear {
                lastCompactNavigation = layout.usesCompactNavigation
                restoreFloatingSidebarVisibilityIfNeeded()
                synchronizeNavigation(for: layout, restoresCompactTab: true)
                applyDebugLaunchRouteIfNeeded(layout: layout)
                if !appStore.canEnterWorkbench && !appStore.hasNoConfiguredHost && !didApplyDebugLaunchRoute {
                    openConnectionSettings(layout: layout)
                }
            }
            .task(id: pendingRelaySetupTaskID) {
                applyPendingRelaySetup(layout: layout)
            }
            .onChange(
                of: sidebarLifecycleInput(usesCompactNavigation: layout.usesCompactNavigation),
                initial: true
            ) { _, input in
                guard input.usesCompactNavigation == (lastCompactNavigation ?? layout.usesCompactNavigation),
                      input.hostScope == appStore.activeHostScope else { return }
                sidebarHighlightCoordinator.synchronize(input)
            }
            .onChange(of: appStore.activeHostScope.profileID) { _, _ in
                workspaceRuntimeSelection.reset()
                workspaceBrowseSelection.reset()
                wideSelectedWorkspaceID = "all"
                wideRuntimeFilter = .all
                compactSingleCanvasBridge.resetForHostSwitch()
                // 会话 ID 只在同一台电脑内唯一，换电脑后旧历史不能再用于 ⌘[ / ⌘]。
                sessionHistory = WorkbenchSessionHistory()
            }
            .onChange(of: preferredWorkspaceRuntimeRawValue) { _, _ in
                workspaceRuntimeSelection.reset()
            }
            .onChange(of: defaultShowAllWorkspaceRuntimes) { _, _ in
                workspaceRuntimeSelection.reset()
            }
            .onChange(of: enabledWorkspaceRuntimesRawValue) { _, newValue in
                let enabledSet = WorkspaceSessionRuntimeChoice.enabledRuntimeSet(from: newValue)
                if let manual = workspaceRuntimeSelection.manualRuntime,
                   !enabledSet.contains(manual) {
                    workspaceRuntimeSelection.reset()
                } else if enabledSet.count <= 1, workspaceRuntimeSelection.manualBrowseScope == .all {
                    workspaceRuntimeSelection.reset()
                }
                if let selectedWideRuntime = wideRuntimeFilter.singleRuntimeChoice,
                   !enabledSet.contains(selectedWideRuntime) {
                    wideRuntimeFilter = .all
                }
            }
            .onChange(of: proposedLayout.usesCompactNavigation) { _, _ in
                layoutModeCommitGate.request {
                    commitLayoutMode(proposedLayout)
                }
            }
            .onChange(of: layout.usesAttachedInspector) { _, _ in
                handleRelatedPresentationChange(layout: layout)
            }
            .onChange(of: layout.usesFloatingSidebarSurface) { _, usesFloatingSidebarSurface in
                handleFloatingSidebarLayoutModeChange(
                    usesFloatingSidebarSurface: usesFloatingSidebarSurface
                )
            }
            .onChange(of: sessionStore.lastSelectionCommit) { _, commit in
                guard let commit else { return }
                handleSelectionCommit(commit, layout: layout)
            }
            .onChange(of: restorationRoute) { _, route in
                guard navigationState.route != route else { return }
                applyNavigation(.synchronize(route), layout: layout)
            }
            .onAppear {
                updateVisibleSessionNotificationRoute(
                    visibleSessionNotificationRoute(layout: layout)
                )
            }
            .onChange(of: visibleSessionNotificationRoute(layout: layout)) { _, route in
                updateVisibleSessionNotificationRoute(route)
            }
            .onChange(of: visibleTranscriptScope(layout: layout)) { _, _ in
                transcriptPresentation.reset()
            }
            .onDisappear {
                transcriptPresentation.reset()
                updateVisibleSessionNotificationRoute(nil)
            }
        }
        .environment(\.composerLayoutHandoff, layoutModeCommitGate.composerHandoff)
        .environment(\.timelineLayoutHandoff, interfaceIdiom == .pad ? layoutModeCommitGate.timelineHandoff : nil)
        .task(id: scope) { await synchronizeSessionScope(scope) }
        .background {
            WorkbenchSizeTransitionObserver(gate: layoutModeCommitGate)
                .accessibilityHidden(true)
        }
        .background {
            // 只测量整个窗口。键盘或顶部横幅压缩正文时，竖屏侧栏不应误显示设备菜单。
            tokens.background
                .onGeometryChange(for: Bool.self) { proxy in
                    proxy.size.width > proxy.size.height
                } action: { isLandscape in
                    isLandscapeWindow = isLandscape
                }
                .ignoresSafeArea()
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if appStore.requiresRePairing {
                credentialsInvalidBanner(tokens: tokens)
            } else if sessionStore.isNetworkUnavailable {
                networkUnavailableBanner(tokens: tokens)
            }
        }
        .modifier(PadComposerKeyboardScope())
    }

    var opensRepairInSettingsSheet: Bool { settingsSheetOpensRepair }
    var pendingDeviceRouteHost: PendingDeviceRouteHost {
        .resolve(
            usesCompactNavigation: isCompactCanvasActive,
            sheet: sheetPresentationState.presentation?.destination,
            lastPresentedSheet: lastPresentedSheetDestination,
            settingsModalIsPresented: settingsModalIsPresented
        )
    }
    var presentedHostSwitchNoticeIDBinding: Binding<UUID?> { $presentedHostSwitchNoticeID }
    var isCompactCanvasActive: Bool { lastCompactNavigation != false }
    var rememberedWorkspaceID: String? { workspaceBrowseSelection.workspaceID }
    var singleCanvasBridge: CompactSingleCanvasBridge { compactSingleCanvasBridge }
    var resolvedCompactWorkspaceRuntimeProvider: String? { resolvedWorkspaceScope.singleRuntimeChoice?.runtimeProvider }

    func hostSwitchNoticeVisibility(inSettingsSheet: Bool) -> Binding<Bool> {
        Binding(
            get: { (sheetPresentationState.presentation?.destination.isSettingsFamily == true) == inSettingsSheet },
            set: { _ in }
        )
    }

    private var sheetPresentationBinding: Binding<WorkbenchSheetPresentation?> {
        Binding(
            get: { sheetPresentationState.presentation },
            set: { presentation in updateSheetPresentation { $0.replace(with: presentation) } }
        )
    }

    func presentSheet(
        _ destination: WorkbenchSheetDestination,
        source: NewSessionPresentationSource? = nil,
        workspace: NewSessionWorkspaceTarget? = nil
    ) {
        isMigratingSettingsSheetToWide = false
        updateSheetPresentation {
            $0.present(destination, source: source, workspace: workspace, reduceMotion: reduceMotion)
        }
    }

    private func dismissSheet() {
        let dismissedDestination = lastPresentedSheetDestination
        settingsSheetOpensRepair = false
        updateSheetPresentation { $0.dismiss() }
        if isMigratingSettingsSheetToWide {
            isMigratingSettingsSheetToWide = false
        } else if dismissedDestination == .me {
            settingsNavigation.mePath = []
        }
        // SwiftUI 会先将 sheet 绑定写回 nil。等到 onDismiss 完成清理才允许消费下一次跳转。
        lastPresentedSheetDestination = nil
    }

    private func updateSheetPresentation(_ update: (inout WorkbenchSheetPresentationState) -> Void) {
        let previous = sheetPresentationState
        var next = previous
        update(&next)
        guard next != previous else { return }
        if let destination = next.presentation?.destination {
            lastPresentedSheetDestination = destination
        }
        let previousIsSettings = previous.presentation?.destination.isSettingsFamily == true
        let nextIsSettings = next.presentation?.destination.isSettingsFamily == true
        if previousIsSettings != nextIsSettings {
            // 只结束旧宿主已显示的提示。关闭后的 onDismiss 和迟到的旧计时器都不能清掉新通知。
            if let id = presentedHostSwitchNoticeID {
                OperationFeedbackToastHost.dismissHostSwitchNotice(id: id, in: sessionStore)
            }
            presentedHostSwitchNoticeID = nil
        }
        sheetPresentationState = next
    }

    @ViewBuilder
    func newSessionSheet(
        presentation: WorkbenchSheetPresentation,
        layout: WorkbenchLayout
    ) -> some View {
        let sheet = NewSessionSheet(
            initialWorkspace: presentation.workspace,
            onCreated: { sessionID in
                open(.session(sessionID), layout: layout)
            },
            onOpenWorkspaces: {
                if layout.usesCompactNavigation {
                    open(.workspaces, layout: layout)
                } else {
                    wideOpenWorkspacePresenter.present()
                }
            }
        )

        switch presentation.transition {
        case .systemSheet:
            sheet
        case .zoom(let sourceID):
            sheet.navigationTransition(
                .zoom(sourceID: sourceID, in: presentationNamespace)
            )
        }
    }

    private func visibleTranscriptScope(layout: WorkbenchLayout) -> ScopedSessionID? {
        // 通知可见性还受前后台和弹层影响；详细记录只随会话导航或电脑切换重置。
        navigationState.visibleSessionID(usesCompactNavigation: layout.usesCompactNavigation)
            .map { sessionStore.conversationStore.scopedSessionID(for: $0) }
    }

    private func visibleSessionNotificationRoute(
        layout: WorkbenchLayout
    ) -> VisibleSessionNotificationRoute? {
        guard scenePhase == .active,
              sheetPresentationState.presentation == nil,
              !(showingInspector && !layout.usesAttachedInspector),
              let visibleSessionID = navigationState.visibleSessionID(
                  usesCompactNavigation: layout.usesCompactNavigation
              ),
              let session = sessionStore.sessionsByID[visibleSessionID]
        else {
            return nil
        }
        let profileID = appStore.notificationRoutingProfileID
        return VisibleSessionNotificationRoute(
            route: .current(
                profileID: profileID,
                projectID: session.projectID,
                sessionID: session.id,
                runtimeProvider: session.runtimeProvider
            ),
            installationID: appStore.connectionProfiles.first { $0.id == profileID }?.installationID,
            resumeID: session.resumeID
        )
    }

    private func updateVisibleSessionNotificationRoute(_ visible: VisibleSessionNotificationRoute?) {
        notificationResponseAdapter.setVisibleSessionRoute(
            visible?.route,
            for: notificationVisibilitySceneID,
            installationID: visible?.installationID,
            resumeID: visible?.resumeID
        )
    }

    func splitLayout(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        bottomSafeAreaInset: CGFloat
    ) -> some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar(tokens: tokens, layout: layout, bottomSafeAreaInset: bottomSafeAreaInset)
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 340)
        } detail: {
            detail(layout: layout, tokens: tokens)
        }
        .navigationSplitViewStyle(.balanced)
    }

    func floatingSidebarProgress(for layout: WorkbenchLayout) -> CGFloat {
        guard layout.hasRoomForFloatingSidebar else { return 0 }
        return didRestoreFloatingSidebarVisibility
            ? floatingSidebarPresentation.renderTargetProgress
            : (storedFloatingSidebarVisible ? 1 : 0)
    }

    func floatingLayout(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        top: CGFloat,
        bottomSafeAreaInset: CGFloat
    ) -> some View {
        let sidebarWidth = WorkbenchSidebarSurfaceMetrics.overlayWidth
        let keepsOpenSurfaceInteractive = layout.hasRoomForFloatingSidebar && (didRestoreFloatingSidebarVisibility
            ? floatingSidebarPresentation.keepsOpenSurfaceInteractive
            : storedFloatingSidebarVisible)
        let showsClosedControls = didRestoreFloatingSidebarVisibility
            ? floatingSidebarPresentation.isIdleClosed
            : !storedFloatingSidebarVisible
        let keepsClosedEdgeInteractive = didRestoreFloatingSidebarVisibility
            ? floatingSidebarPresentation.keepsClosedEdgeInteractive
            : !storedFloatingSidebarVisible
        let reservesWorkspaceBackButton: Bool = {
            if navigationState.showsWorkspaceBackButton(usesCompactNavigation: layout.usesCompactNavigation) {
                return true
            }
            if case .session = navigationState.selection {
                return true
            }
            return false
        }()

        return FloatingSidebarAnimatedScene(sidebarWidth: sidebarWidth) {
            // detail 与 sidebar 从同一个 animatableData 排版，避免目标状态与屏幕位置分裂。
            detail(layout: layout, tokens: tokens)
        } sidebar: {
            sidebar(
                tokens: tokens,
                layout: layout,
                bottomSafeAreaInset: bottomSafeAreaInset
            )
            .disabled(!keepsOpenSurfaceInteractive)
            .accessibilityHidden(!keepsOpenSurfaceInteractive)
            .overlay(alignment: .trailing) {
                if keepsOpenSurfaceInteractive {
                    // recognizer 真正只安装在空白拖动带；row 与按钮不进入命中树。
                    Rectangle()
                        // Color.clear 在部分 SwiftUI 层级会被省略，极低 alpha 保留真实命中表面且不可见。
                        .fill(Color.primary.opacity(0.001))
                        .frame(width: WorkbenchSidebarSurfaceMetrics.openDragStripWidth)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .allowsHitTesting(true)
                        .simultaneousGesture(floatingSidebarDragGesture())
                        .accessibilityHidden(true)
                        // padding 必须位于 gesture 外层，确保顶部/底部不进入命中区；
                        // 右侧不再让出浮层外边距，窄条从面板外的间隙跨进行外边距（#993）。
                        .padding(
                            .vertical,
                            WorkbenchSidebarSurfaceMetrics.openDragStripVerticalInset
                        )
                }
            }
            .modifier(FloatingSidebarKeyboardHeight(top: top))
        }
        .modifier(
            FloatingSidebarProgressModifier(
                progress: floatingSidebarProgress(for: layout),
                tracker: floatingSidebarRenderedProgress
            )
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // gutter、主列表与会话画布共用宽屏基底，任何两块相邻面之间都不留同亮度色差。
        .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
        .overlay(alignment: .topLeading) {
            if showsClosedControls && layout.hasRoomForFloatingSidebar {
                WorkbenchFloatingSidebarRevealButton(
                    tokens: tokens,
                    showsAttentionBadge: hasWideSidebarAttention
                ) {
                    toggleFloatingSidebarVisibility()
                }
                .avoidingWindowControls()
                .padding(.leading, WorkbenchSidebarSurfaceMetrics.outerInset)
                // 会话详情已有左上返回面包屑；侧栏关闭时把恢复入口放在导航栏下方，避免与返回按钮命中冲突。
                .padding(
                    .top,
                    6 + (reservesWorkspaceBackButton
                        ? WorkbenchChromeIconMetrics.minimumHitTarget + 12
                        : 0)
                )
                .accessibilitySortPriority(10)
            }
        }
        .overlay(alignment: .topLeading) {
            if keepsClosedEdgeInteractive && layout.hasRoomForFloatingSidebar {
                GeometryReader { proxy in
                    let hitFrame = FloatingSidebarGestureHitRegion.closedEdgeFrame(
                        containerSize: proxy.size,
                        edgeWidth: WorkbenchSidebarSurfaceMetrics.closedEdgeDragWidth,
                        verticalInset: WorkbenchSidebarSurfaceMetrics.closedEdgeDragVerticalInset
                    )

                    if !hitFrame.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            // 用真实布局占出顶部保护区，不依赖 offset 的命中变换语义。
                            Spacer()
                                .frame(height: hitFrame.minY)
                                .allowsHitTesting(false)
                            Rectangle()
                                .fill(Color.primary.opacity(0.001))
                                // 只让 Rectangle 命中；GeometryReader 与上下 Spacer 都没有 recognizer。
                                .frame(width: hitFrame.width, height: hitFrame.height)
                                .contentShape(Rectangle())
                                .allowsHitTesting(true)
                                .simultaneousGesture(floatingSidebarDragGesture())
                                .accessibilityHidden(true)
                            Spacer(minLength: 0)
                                .allowsHitTesting(false)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
        }
    }

    private func toggleFloatingSidebarVisibility() {
        let currentVisibility: FloatingSidebarVisibility
        if didRestoreFloatingSidebarVisibility {
            currentVisibility = floatingSidebarPresentation.committedVisibility
        } else {
            currentVisibility = storedFloatingSidebarVisible ? .open : .closed
        }
        settleFloatingSidebar(
            to: currentVisibility.toggled,
            progressVelocity: 0
        )
    }

    private func floatingSidebarDragGesture() -> some Gesture {
        DragGesture(
            minimumDistance: FloatingSidebarGestureArbitration.minimumDistance,
            // 拖动带会跟随侧栏移动；全局坐标避免局部原点位移污染 translation 与投影。
            coordinateSpace: .global
        )
        .onChanged { value in
            let axis = floatingSidebarPresentation.resolveGestureAxis(
                translation: value.translation
            )
            guard axis == .horizontal else { return }

            if !floatingSidebarPresentation.isInteracting {
                // 顺序不可改变：先读取真实 animatableData，再 fencing 旧动画并进入 interaction。
                let renderedProgress = floatingSidebarRenderedProgress.value
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) {
                    floatingSidebarPresentation.beginInteraction(
                        renderedProgress: renderedProgress,
                        consumedHysteresisTranslation: FloatingSidebarGestureArbitration
                            .consumedHysteresisTranslation(for: value.translation.width)
                    )
                }
                MimiHaptics.prepare(.snap)
            }

            var transaction = Transaction()
            transaction.animation = nil
            _ = withTransaction(transaction) {
                floatingSidebarPresentation.updateInteraction(
                    translation: value.translation.width,
                    sidebarWidth: WorkbenchSidebarSurfaceMetrics.overlayWidth
                )
            }
        }
        .onEnded { value in
            guard floatingSidebarPresentation.gestureAxis == .horizontal,
                  let decision = floatingSidebarPresentation.releaseDecision(
                      translation: value.translation.width,
                      predictedEndTranslation: value.predictedEndTranslation.width,
                      velocity: value.velocity.width,
                      sidebarWidth: WorkbenchSidebarSurfaceMetrics.overlayWidth
                  ) else {
                floatingSidebarPresentation.resetGesture()
                return
            }

            settleFloatingSidebar(
                to: decision.target,
                progressVelocity: decision.progressVelocity
            )
        }
    }

    private func settleFloatingSidebar(
        to target: FloatingSidebarVisibility,
        progressVelocity: CGFloat
    ) {
        // 必须先读取屏幕当前插值，再递增 revision/进入 settling；否则会用目标值归一化速度。
        let currentPresentationProgress = floatingSidebarRenderedProgress.value
        let springInitialVelocity = reduceMotion
            ? 0
            : FloatingSidebarProjection.springInitialVelocity(
                progressVelocity: progressVelocity,
                currentPresentationProgress: currentPresentationProgress,
                targetProgress: target.progress
            )
        let settling = floatingSidebarPresentation.prepareSettling(
            target: target,
            springInitialVelocity: springInitialVelocity
        )
        storedFloatingSidebarVisible = target == .open

        withAnimation(
            MimiMotion.gestureSettling.animation(
                reduceMotion: reduceMotion,
                initialVelocity: settling.springInitialVelocity
            ),
            completionCriteria: .logicallyComplete
        ) {
            floatingSidebarPresentation.startSettling(settling)
        } completion: {
            guard floatingSidebarPresentation.completeSettling(
                revision: settling.revision
            ) else {
                return
            }
            floatingSidebarRenderedProgress.record(settling.target.progress)
            MimiHaptics.fire(.snap)
        }
    }

    private func restoreFloatingSidebarVisibilityIfNeeded() {
        guard !didRestoreFloatingSidebarVisibility else { return }
        didRestoreFloatingSidebarVisibility = true
        let visibility: FloatingSidebarVisibility = storedFloatingSidebarVisible
            ? .open
            : .closed
        floatingSidebarPresentation.restore(visibility)
        floatingSidebarRenderedProgress.record(visibility.progress)
    }

    private func handleFloatingSidebarLayoutModeChange(
        usesFloatingSidebarSurface: Bool
    ) {
        guard didRestoreFloatingSidebarVisibility,
              !usesFloatingSidebarSurface else {
            return
        }

        // 离开浮动布局时取消在途动画但保留 committed 语义；返回宽布局从同一状态恢复。
        let visibility = floatingSidebarPresentation.committedVisibility
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            floatingSidebarPresentation.restore(visibility)
        }
        floatingSidebarRenderedProgress.record(visibility.progress)
    }

    func openConnectionSettings(layout: WorkbenchLayout) {
        open(.devices, layout: layout)
    }

    private var settingsModalIsPresented: Bool {
        settingsQRCodeScanner.isCoverPresented
            || settingsQRCodeScanner.intent != nil
            || settingsQRCodeScanner.isRequestingCameraAuthorization
            || settingsNavigation.profileRenamePresentation.route != nil
    }

    func settingsPage(tab: CompactWorkbenchTab, layout: WorkbenchLayout) -> some View {
        WorkbenchSettingsPage(
            navigation: settingsNavigation,
            qrScannerPresentation: settingsQRCodeScanner,
            tab: tab,
            usesCompactNavigation: layout.usesCompactNavigation,
            onOpenDevices: { open(.devices, layout: layout) },
            onReturnToMe: { open(.me, layout: layout) }
        )
    }

    private func credentialsInvalidBanner(tokens: ThemeTokens) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.trianglebadge.exclamationmark")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(tokens.warning)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text("ui.access_code_has_expired"))
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                Text(L10n.text("ui.automatic_retries_stopped_existing_sessions_remain_please_rescan"))
                    .font(themeStore.uiFont(.caption))
                    .foregroundStyle(tokens.secondaryText)
            }

            Spacer(minLength: 8)

            Button(L10n.text("ui.re_pair")) {
                // 文案承诺的是「重新扫描二维码」，就直接把用户带到扫码页，
                // 而不是丢在设置首页让他自己再找两层（#554）。
                settingsSheetOpensRepair = true
                presentSheet(.settings)
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(tokens.primaryActionForeground)
            .controlSize(.small)
            .accessibilityIdentifier("connection.repairPairing")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(tokens.elevatedSurface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(tokens.border)
                .frame(height: 1)
        }
    }

    private func networkUnavailableBanner(tokens: ThemeTokens) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(tokens.warning)

            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text("ui.network_is_unavailable"))
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                Text(L10n.text("ui.synchronization_and_reconnection_have_been_paused_it_will"))
                    .font(themeStore.uiFont(.caption))
                    .foregroundStyle(tokens.secondaryText)
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(tokens.elevatedSurface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(tokens.border)
                .frame(height: 1)
        }
        .accessibilityIdentifier("connection.networkUnavailable")
    }

    func sidebar(
        tokens: ThemeTokens,
        layout: WorkbenchLayout,
        bottomSafeAreaInset: CGFloat
    ) -> some View {
        WorkbenchSidebarContainer(
            tokens: tokens,
            usesFloatingSurface: layout.usesFloatingSidebarSurface
        ) {
            sidebarContent(
                tokens: tokens,
                layout: layout,
                bottomSafeAreaInset: layout.usesFloatingSidebarSurface
                    ? 0
                    : bottomSafeAreaInset
            )
        } floatingHeader: {
            WorkbenchFloatingSidebarHeader(
                tokens: tokens,
                onCollapse: {
                    if layout.usesFloatingSidebarSurface {
                        toggleFloatingSidebarVisibility()
                    } else {
                        columnVisibility = .detailOnly
                    }
                }
            ) {
                sidebarBrandHeader(
                    tokens: tokens,
                    layout: layout,
                    constrainedWidth: nil,
                    usesFloatingChrome: true
                )
            }
        } toolbarHeader: {
            sidebarBrandHeader(tokens: tokens, layout: layout)
        }
        .task(id: "\(appStore.activeHostScope.profileID)|\(appStore.activeHostScope.generation)|\(appStore.hasNoConfiguredHost)") {
            guard !appStore.hasNoConfiguredHost else { return }
            await sessionStore.refreshSessionLibraryIndex()
        }
    }

    private func sidebarContent(tokens: ThemeTokens, layout: WorkbenchLayout, bottomSafeAreaInset: CGFloat) -> some View {
        WorkbenchSidebarContentLayout(
            usesFloatingSurface: layout.usesFloatingSidebarSurface
        ) {
            wideSidebarBody(tokens: tokens, layout: layout)
        } footer: {
            sidebarFooter(
                tokens: tokens,
                layout: layout,
                bottomSafeAreaInset: bottomSafeAreaInset
            )
        }
        // NavigationSplitView 在 iPad 竖屏以 overlay 展开侧栏时不会保证内容采用整列理想高度，
        // 根容器必须主动填满列高，Footer 才能稳定锚定到底部安全区。
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func sidebarBrandHeader(
        tokens: ThemeTokens,
        layout: WorkbenchLayout,
        constrainedWidth: CGFloat? = 190,
        usesFloatingChrome: Bool = false
    ) -> some View {
        HStack(spacing: usesFloatingChrome ? 6 : 8) {
            AIUsageRingsControl(
                codexDisplay: sessionStore.accountCodexUsageWindowsDisplay,
                claudeDisplay: sessionStore.accountClaudeUsageWindowsDisplay,
                includesCodex: sessionStore.hasCodexUsageChannel,
                includesClaude: sessionStore.hasClaudeRuntimeChannel,
                agyDisplay: sessionStore.accountAgyUsageWindowsDisplay,
                includesAgy: sessionStore.hasAgyRuntimeChannel,
                usesCondensedVisual: usesFloatingChrome,
                onRefresh: {
                    guard !appStore.hasNoConfiguredHost else { return }
                    async let codexQuota: Void = sessionStore.isCodexRuntimeChannelAvailable
                        ? sessionStore.refreshCodexUsage()
                        : ()
                    async let claudeQuota: Void = sessionStore.hasClaudeRuntimeChannel
                        ? sessionStore.refreshClaudeUsage()
                        : ()
                    async let agyQuota: Void = sessionStore.hasAgyRuntimeChannel
                        ? sessionStore.refreshAgyUsage()
                        : ()
                    _ = await (codexQuota, claudeQuota, agyQuota)
                }
            )
            .fixedSize()

            if layout.showsSidebarHostSwitcher(isLandscapeWindow: isLandscapeWindow) {
                HostSwitcherMenu(
                    usesCondensedSidebarMetrics: usesFloatingChrome,
                    manageConnections: {
                        openConnectionSettings(layout: layout)
                    }
                )
                .layoutPriority(1)
            }
        }
        .frame(width: constrainedWidth, alignment: .leading)
    }

    func sidebarMonitorSections(now: Date) -> [SessionSidebarSection] {
        sidebarSnapshot(now: now).sections
    }

    func sidebarSnapshot(now: Date) -> WorkbenchSidebarShortcutCache.Snapshot {
        guard !appStore.hasNoConfiguredHost else {
            return .init(sections: [], workspaceCounts: [:], shortcuts: [])
        }
        return sidebarShortcutCache.snapshot(sessionStore: sessionStore, now: now) {
            makeSidebarMonitorSections(now: now)
        }
    }

    func makeSidebarMonitorSections(now: Date) -> [SessionSidebarSection] {
        let chronologicallySortedSessions = SessionStore.sortedSessions(
            sessionStore.openedWorkspaceSessionLibrarySessions
        )
        return SessionListPresentation.sidebarSections(
            sessions: chronologicallySortedSessions,
            pinnedIDs: sessionStore.pinnedSessionIDs,
            completionObservedAtByID: sessionStore.historyCompletionObservedAtBySessionID,
            now: now,
            members: appStore.memberIndex.groups
        )
    }

    private func sidebarLifecycleInput(usesCompactNavigation: Bool) -> SessionSidebarLifecycleInput {
        let hostScope = appStore.activeHostScope
        let observations = WorkbenchShellSidebarComputationPolicy.sidebarLifecycleObservations(
            usesCompactNavigation: usesCompactNavigation
        ) {
            sessionStore.sessions.map { session in
                SessionLifecycleObservation(
                    session: session,
                    foregroundActivity: sessionStore.foregroundActivity(for: session.id)
                )
            }
        }
        return SessionSidebarLifecycleInput(
            usesCompactNavigation: usesCompactNavigation,
            hostScope: hostScope,
            observations: observations
        )
    }

    private func sidebarFooter(
        tokens: ThemeTokens,
        layout: WorkbenchLayout,
        bottomSafeAreaInset: CGFloat
    ) -> some View {
        WorkbenchSidebarFooter(
            tokens: tokens,
            usesFloatingSurface: layout.usesFloatingSidebarSurface,
            bottomSafeAreaInset: bottomSafeAreaInset,
            isMeSelected: navigationState.selection == .me,
            isDevicesSelected: navigationState.selection == .devices,
            onOpenDevices: { open(.devices, layout: layout) },
            onOpenSettings: {
                // “我的”是一级入口，但不覆盖后台保留的会话/工作区恢复路由。
                open(.me, layout: layout)
            },
            onNewSession: {
                // 只有宽 iPad 浮动侧栏是已确认的稳定来源；其余布局 fail closed。
                let source: NewSessionPresentationSource? = layout.usesFloatingSidebarSurface ? .sidebarNewSession : nil
                if navigationState.selection == .workspaces {
                    startNewSessionInWideScope(source: source)
                } else {
                    presentSheet(.newSession, source: source)
                }
            },
            newSessionPresentationNamespace: layout.usesFloatingSidebarSurface
                ? presentationNamespace
                : nil
        )
    }

    @ViewBuilder
    func compactDestination(
        _ destination: AppDestination,
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        shouldHideTabBar: Bool
    ) -> some View {
        switch destination {
        case .sessions:
            sessionList(layout: layout)
        case .workspaces:
            workspaces(layout: layout)
        case .me, .devices:
            settingsPage(tab: destination == .devices ? .devices : .me, layout: layout)
        case .session(let sessionID):
            sessionDetailBox(
                destinationSessionID: sessionID,
                layout: layout,
                tokens: tokens,
                shouldHideTabBar: shouldHideTabBar
            )
        case .subagent(let parentID, let childID):
            if let relation = selectedRelatedSubagent,
               relation.id == childID,
               relatedSubagentParentID == parentID {
                RelatedSessionConversationView(
                    relation: relation,
                    parentSessionID: parentID,
                    showsCloseButton: false,
                    shouldHideTabBar: shouldHideTabBar || layout.usesPhoneIntegratedBottomChrome,
                    onClose: {}
                )
            } else {
                let unavailable = ContentUnavailableView(
                    L10n.text("ui.sub_agent"),
                    systemImage: "person.2.slash",
                    description: Text(L10n.text("ui.sub_agent_unavailable"))
                )
                if layout.usesPhoneIntegratedBottomChrome {
                    unavailable.toolbar(.hidden, for: .tabBar)
                } else {
                    unavailable
                }
            }
        }
    }

    @ViewBuilder
    private func detail(layout: WorkbenchLayout, tokens: ThemeTokens) -> some View {
        switch navigationState.selection ?? .sessions {
        case .sessions, .workspaces:
            // v4 宽屏不再保留「会话 / 工作区」双入口；右侧统一为作用域驱动的会话列表。
            NavigationStack {
                sessionList(layout: layout)
            }
        case .me, .devices:
            settingsPage(tab: navigationState.selection == .devices ? .devices : .me, layout: layout)
        case .session, .subagent:
            if layout.usesFloatingSidebarSurface {
                // 浮层路径不再由 NavigationSplitView 提供 detail 导航上下文，父会话与子会话路由都显式使用原生导航栈。
                NavigationStack {
                    sessionDetailBox(layout: layout, tokens: tokens)
                }
            } else {
                sessionDetailBox(layout: layout, tokens: tokens)
            }
        }
    }

    func sessionList(
        layout: WorkbenchLayout,
        bottomContentMargin: CGFloat? = nil
    ) -> some View {
        let wideContext = wideSessionListContext(layout: layout)
        return SessionListView(
            allSessionsRequestID: $allSessionsRequestID,
            onNewSession: { source in
                if wideContext != nil {
                    startNewSessionInWideScope(source: source)
                } else {
                    presentSheet(.newSession, source: source)
                }
            },
            onSelectSession: { session in
                let source: WorkbenchRootPage = wideContext?.selectedProject == nil ? .sessions : .workspaces
                openSession(session, source: source, layout: layout)
            },
            onOpenWorkspaces: {
                if wideContext != nil {
                    wideOpenWorkspacePresenter.present()
                } else {
                    // 首次使用空态与侧栏共用同一路由，紧凑布局切 Tab，宽屏切换详情列。
                    open(.workspaces, layout: layout)
                }
            },
            onConnectComputer: {
                openConnectionSettings(layout: layout)
            },
            isPhone: layout.isPhone,
            prefersTableDensity: layout.prefersSessionTableDensity,
            usesCompactNavigation: layout.usesCompactNavigation,
            visibleSessionID: navigationState.visibleSessionID(usesCompactNavigation: layout.usesCompactNavigation),
            bottomContentMargin: bottomContentMargin
                ?? (layout.usesCompactNavigation
                    ? WorkbenchPageLayout.defaultCompactBottomChromeClearance
                    : 16),
            newSessionPresentationNamespace: presentationNamespace,
            wideContext: wideContext
        )
    }

    var preferredWorkspaceRuntime: WorkspaceSessionRuntimeChoice {
        WorkspaceSessionRuntimeChoice.resolvedPreferred(
            preferredRawValue: preferredWorkspaceRuntimeRawValue,
            enabledRawValue: enabledWorkspaceRuntimesRawValue
        )
    }

    var workspaceBrowseScopeBinding: Binding<WorkspaceSessionBrowseScope> {
        Binding(
            get: { resolvedWorkspaceScope },
            set: { workspaceRuntimeSelection.setBrowseScope($0) }
        )
    }

    var resolvedWorkspaceScope: WorkspaceSessionBrowseScope {
        workspaceRuntimeSelection.resolvedBrowseScope(
            preferredRuntime: preferredWorkspaceRuntime,
            defaultShowAllRuntimes: defaultShowAllWorkspaceRuntimes,
            availableRuntimeProviders: sessionStore.confirmedRuntimeProviders,
            enabledRuntimes: WorkspaceSessionRuntimeChoice.enabledRuntimeSet(from: enabledWorkspaceRuntimesRawValue)
        )
    }

    private struct SessionScopeSync: Equatable {
        let host: HostScope
        let generation: Int
        let enabled: [WorkspaceSessionRuntimeChoice]
        let selection: WorkspaceSessionBrowseScope
    }

    private var sessionScopeSync: SessionScopeSync? {
        guard scenePhase == .active, appStore.connectionStatus.isConnected,
              !appStore.isCredentialMemorySuspended, !appStore.requiresRePairing else { return nil }
        return SessionScopeSync(
            host: appStore.activeHostScope,
            generation: appStore.connectionGeneration,
            enabled: WorkspaceSessionRuntimeChoice.enabledRuntimes(from: enabledWorkspaceRuntimesRawValue),
            selection: resolvedWorkspaceScope
        )
    }

    private func synchronizeSessionScope(_ input: SessionScopeSync?) async {
        guard let input, !Task.isCancelled, input == sessionScopeSync,
              let token = try? appStore.client().token,
              let scope = MimiClientPresence.rememberScope(
                  token: token, enabled: input.enabled.map(\.runtimeProvider), selection: input.selection.id
              ) else { return }
        await MimiClientPresence.synchronize(scope) {
            guard input == sessionScopeSync, let client = try? appStore.client(), client.token == token else { return nil }
            return client
        }
    }

    func workspaces(
        layout: WorkbenchLayout,
        bottomContentMargin: CGFloat? = nil,
        compactCanvasMode: Binding<CompactCanvasMode>? = nil,
        hasCrossProjectAttention: Bool? = nil,
        compactAllSessionsOverlay: (() -> AnyView)? = nil
    ) -> some View {
        // 仅在会话详情压盖整块画布时标记外层遮盖；停留在 `.all` 态时由 `WorkspaceRootView`
        // 单独冻结项目页，绝不能经此环境键把第 0 页「全部」列表自身也冻住。
        let isWorkspaceCovered = CompactSingleCanvasPolicy.isOuterCanvasCovered(
            usesCompactNavigation: layout.usesCompactNavigation,
            visibleSessionID: navigationState.visibleSessionID(usesCompactNavigation: true)
        )
        return WorkspaceWorkbenchRootView(
            usesCompactNavigation: layout.usesCompactNavigation,
            bottomContentMargin: bottomContentMargin,
            onConnectComputer: {
                openConnectionSettings(layout: layout)
            },
            onOpenSession: { session in
                // 选择会话和切换路由由同一个入口发起，避免 selectedSessionID 的回调再次 open。
                openSession(session, source: .workspaces, layout: layout)
            },
            browseScope: workspaceBrowseScopeBinding,
            preferredRuntime: preferredWorkspaceRuntime,
            browseSelection: workspaceBrowseSelection,
            compactCanvasMode: compactCanvasMode,
            hasCrossProjectAttention: hasCrossProjectAttention,
            compactAllSessionsOverlay: compactAllSessionsOverlay
        )
        .environment(\.workspaceSessionRowsCovered, isWorkspaceCovered)
        .environment(\.workspaceOpenAllSessions, {
            allSessionsRequestID = UUID()
            compactSingleCanvasBridge.resetAllSessionsFilters()
            open(.sessions, layout: layout)
        })
    }

    private func detailedTranscriptMenuToggle(_ selection: Binding<Bool>) -> some View {
        Toggle(isOn: selection) {
            Label(L10n.text("ui.detailed_transcript"), systemImage: "text.page")
        }
        .accessibilityIdentifier("conversation.detailedTranscript")
    }

    @ViewBuilder
    private func compactSessionMoreMenuContent(
        detailedTranscript: Binding<Bool>,
        layout: WorkbenchLayout
    ) -> some View {
        CurrentSessionRefreshMenuButton()
        detailedTranscriptMenuToggle(detailedTranscript)

        Button {
            toggleInspector(layout: layout)
        } label: {
            Label(
                showingInspector ? L10n.text("ui.hide_details") : L10n.text("ui.show_details"),
                systemImage: "sidebar.right"
            )
        }

        if let session = sessionStore.selectedSession {
            Divider()
            SessionActionMenuContent(
                session: session,
                hostScope: appStore.activeHostScope,
                presentation: $sessionActionPresentation
            )
        }
    }

    func returnFromCompactSession(layout: WorkbenchLayout) {
        let activeTab = navigationState.compactCanvasMode.compactTab
        applyInteractiveNavigation(
            .compactPathChanged(tab: activeTab, path: []),
            lane: activeTab == .workspaces ? .compactWorkspacesPath : .compactSessionsPath,
            layout: layout
        )
    }

    func sessionDetail(
        destinationSessionID: SessionID? = nil,
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        shouldHideTabBar: Bool = false
    ) -> some View {
        // 紧凑导航的退出页必须保留自己的会话身份。pop 同帧全局 route 已回到根页，
        // 若继续从 route 取 ID，退出中的标题会在转场结束前被替换。
        let detailSessionID = destinationSessionID ?? navigationState.route.detailSessionID
        let hidesTabBarForRelatedSession: Bool
        if layout.usesPhoneIntegratedBottomChrome,
           case .subagent(let parentID, _) = navigationState.compactSingleCanvasPath.last {
            // 父详情仍留在栈内，子页路由激活时同步隐藏可能残留的底栏修饰。
            hidesTabBarForRelatedSession = parentID == detailSessionID
        } else {
            hidesTabBarForRelatedSession = false
        }
        let canPresentSessionDetail = layout.usesPhoneIntegratedBottomChrome
            ? detailSessionID == sessionStore.selectedSessionID
            : navigationState.canPresentSessionDetail(selectedSessionID: sessionStore.selectedSessionID)
        let isDetailActiveOnScreen = !layout.usesPhoneIntegratedBottomChrome
            || navigationState.isSessionDetailActiveOnScreen(
                sessionID: detailSessionID,
                usesCompactNavigation: layout.usesCompactNavigation
            )
        let detailSession = detailSessionID.flatMap { sessionStore.sessionsByID[$0] }
        let transcriptScope = detailSessionID.map { sessionStore.conversationStore.scopedSessionID(for: $0) }
        let detailedTranscript = Binding(
            get: { transcriptPresentation.isEnabled(for: transcriptScope) },
            set: { transcriptPresentation.setEnabled($0, for: transcriptScope) }
        )
        let detailTitle = detailSession?.title
            ?? (canPresentSessionDetail ? sessionStore.selectedSession?.title : nil)
            ?? L10n.text("ui.session")
        let navigationTitleSession = detailSession
            ?? (canPresentSessionDetail ? sessionStore.selectedSession : nil)
        let usesFloatingCapsuleHeader = PhoneSessionFloatingCapsuleMetrics.isEnabled(layout: layout)
        let resolvedColorScheme = themeStore.resolvedColorScheme(for: colorScheme)

        let baseDetailContent = Group {
            if canPresentSessionDetail {
                WorkspaceView {
                    open(.workspaces, layout: layout)
                }
            } else {
                // 导航已经指向目标会话、SessionStore 还未提交选择时，只保留稳定底板。
                // 这段窗口通常不足一帧，但不能让上一个会话的正文或空态借机出现。
                tokens.conversationCanvasBackground
                    .accessibilityHidden(true)
            }
        }
        .environment(\.conversationDetailedTranscript, detailedTranscript)
        .environment(\.workbenchUsesFloatingCapsuleHeader, usesFloatingCapsuleHeader)
        .environment(\.workbenchHeaderEmbedsDraftTargetMenu, usesFloatingCapsuleHeader)
        .environment(
            \.conversationOpenDevices,
            ConversationDeviceSettingsOpener {
                openConnectionSettings(layout: layout)
            }
        )

        return Group {
            if usesFloatingCapsuleHeader {
                baseDetailContent
                    .navigationTitle(detailTitle)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar(.hidden, for: .navigationBar)
                    .toolbarColorScheme(resolvedColorScheme, for: .navigationBar)
                    .background {
                        NavigationInteractivePopEnabler()
                            .frame(width: 0, height: 0)
                            .accessibilityHidden(true)
                    }
                    .safeAreaInset(edge: .top, spacing: 0) {
                        phoneSessionDetailFloatingCapsuleHeader(
                            session: navigationTitleSession,
                            canPresentSessionDetail: canPresentSessionDetail,
                            layout: layout,
                            tokens: tokens,
                            onBack: { returnFromCompactSession(layout: layout) },
                            onOpenOtherWorkspaceForDraft: {
                                guard let detailSessionID else { return }
                                draftOpenWorkspacePresenter.present(draftSessionID: detailSessionID)
                            },
                            moreMenuContent: {
                                compactSessionMoreMenuContent(
                                    detailedTranscript: detailedTranscript,
                                    layout: layout
                                )
                            }
                        )
                    }
            } else {
                baseDetailContent
                    .navigationTitle(detailTitle)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if !layout.usesCompactNavigation {
                            if #available(iOS 26.0, *) {
                                ToolbarItem(placement: .navigation) {
                                    wideSessionDetailBackBreadcrumb(
                                        session: navigationTitleSession,
                                        tokens: tokens,
                                        layout: layout
                                    )
                                }
                                .sharedBackgroundVisibility(.hidden)
                            } else {
                                ToolbarItem(placement: .navigation) {
                                    wideSessionDetailBackBreadcrumb(
                                        session: navigationTitleSession,
                                        tokens: tokens,
                                        layout: layout
                                    )
                                }
                            }
                        } else if navigationState.showsWorkspaceBackButton(
                            usesCompactNavigation: layout.usesCompactNavigation
                        ) {
                            ToolbarItem(placement: .navigation) {
                                Button {
                                    open(.workspaces, layout: layout)
                                } label: {
                                    Label(L10n.text("ui.workspace"), systemImage: "chevron.backward")
                                }
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(.interaction, Rectangle())
                                .accessibilityLabel(L10n.text("ui.workspace"))
                                .accessibilityHint(L10n.text("ui.return_to_previous_level"))
                                .accessibilityIdentifier("sessionDetail.workspaceBack")
                            }
                        }
                        // 第一帧就使用最终的两行标题和右侧菜单槽。目标会话尚未完成选择时只禁用动作，
                        // 不替换 ToolbarContent，避免 push 过程中导航栏重新测量。
                        ToolbarItem(placement: .principal) {
                            Group {
                                if canPresentSessionDetail,
                                   isDetailActiveOnScreen,
                                   sessionStore.selectedRuntimeActivitySnapshot != nil {
                                    TimelineView(.periodic(from: .now, by: 1)) { context in
                                        sessionDetailNavigationTitle(
                                            session: navigationTitleSession,
                                            usesSelectedSessionState: true,
                                            layout: layout,
                                            tokens: tokens,
                                            now: context.date
                                        )
                                    }
                                } else {
                                    sessionDetailNavigationTitle(
                                        session: navigationTitleSession,
                                        usesSelectedSessionState: canPresentSessionDetail,
                                        layout: layout,
                                        tokens: tokens,
                                        now: Date()
                                    )
                                }
                            }
                        }
                        if layout.usesCompactNavigation {
                            workbenchChromeToolbarItem(placement: .topBarTrailing) {
                                Menu {
                                    compactSessionMoreMenuContent(
                                        detailedTranscript: detailedTranscript,
                                        layout: layout
                                    )
                                } label: {
                                    WorkbenchChromeIcon(systemName: "ellipsis")
                                        .foregroundStyle(tokens.primaryText.opacity(0.72))
                                        .workbenchToolbarChromeCircle(tokens: tokens)
                                }
                                .menuOrder(.fixed)
                                .disabled(!canPresentSessionDetail)
                                .accessibilityLabel(L10n.text("ui.options"))
                            }
                        } else if canPresentSessionDetail {
                            if let session = sessionStore.selectedSession {
                                workbenchChromeToolbarItem(placement: .topBarTrailing) {
                                    Menu {
                                        CurrentSessionRefreshMenuButton()
                                        detailedTranscriptMenuToggle(detailedTranscript)
                                        Divider()
                                        SessionActionMenuContent(
                                            session: session,
                                            hostScope: appStore.activeHostScope,
                                            presentation: $sessionActionPresentation
                                        )
                                    } label: {
                                        WorkbenchChromeIcon(systemName: "ellipsis")
                                            .foregroundStyle(tokens.secondaryText)
                                            .workbenchToolbarChromeCircle(tokens: tokens)
                                    }
                                    .menuOrder(.fixed)
                                    .accessibilityLabel(L10n.text("ui.options"))
                                }
                                if #available(iOS 26.0, *) {
                                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                                }
                            }

                            workbenchChromeToolbarItem(placement: .topBarTrailing) {
                                workbenchToolbarIconButton(
                                    systemImage: "arrow.clockwise",
                                    accessibilityLabel: L10n.text("ui.refresh_current_session"),
                                    tokens: tokens,
                                    isDisabled: sessionStore.isRefreshingSelectedSession || sessionStore.isLoading
                                ) {
                                    Task { await sessionStore.refreshCurrentContext(origin: .routine) }
                                }
                            }
                            // 顶栏按钮各自独立，用固定间隔把磨砂圆之间的距离钉死，不靠系统按内容估算。
                            if #available(iOS 26.0, *) {
                                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                            }
                            inspectorToolbarItem(layout: layout, tokens: tokens)
                        }
                    }
                    .modifier(
                        SessionNavigationMaterialModifier(
                            usesCompactNavigation: layout.usesCompactNavigation,
                            tokens: tokens,
                            colorScheme: resolvedColorScheme,
                            reduceTransparency: reduceTransparency
                        )
                    )
            }
        }
        .background(tokens.conversationCanvasBackground.ignoresSafeArea())
        .modifier(SessionBottomTabBarModifier(
            usesPhoneIntegratedBottomChrome: layout.usesPhoneIntegratedBottomChrome,
            shouldHideTabBar: shouldHideTabBar || hidesTabBarForRelatedSession,
            isActiveDetail: isDetailActiveOnScreen
        ))
        .sessionActionSheets(presentation: $sessionActionPresentation, appStore: appStore)
        .sheet(item: $draftOpenWorkspacePresenter.presentation) { presentation in
            OpenWorkspaceSheet(model: presentation.model, draftSessionID: presentation.draftSessionID)
            .environmentObject(sessionStore)
            .environmentObject(themeStore)
        }
        .environment(
            \.openSubagentSession,
            OpenSubagentSessionAction { subagent in
                if subagent.displayedTurn != nil, sessionStore.presentMemberQuestion(subagent, fromProgress: true) { return }
                openRelatedSubagent(subagent, layout: layout)
            }
        )
        .sessionInspectorPresentation(
            isPresented: $showingInspector,
            layout: layout,
            transitionContext: inspectorPresentationState.context,
            presentationNamespace: presentationNamespace,
            relatedSubagent: $selectedRelatedSubagent,
            parentSessionID: $relatedSubagentParentID,
            onOpenSubagent: { subagent in
                openRelatedSubagent(subagent, layout: layout)
            },
            onCloseRelatedSubagent: {
                closeRelatedSubagent(keepInspectorVisible: true)
            },
            onRequestDismiss: {
                // 只有用户明确结束当前 Inspector 时才清理子 Agent 导航。
                // 布局迁移也会关闭 Sheet，但必须保留关系以迁移到 compact/attached host。
                closeRelatedSubagent(keepInspectorVisible: false)
            },
            onDismiss: {
                // Sheet 的返回动画完成后再清来源，保证 zoom 能回到原按钮。
                inspectorPresentationState.dismiss()
            }
        )
    }

    func open(
        _ destination: AppDestination,
        source: WorkbenchRootPage? = nil,
        layout: WorkbenchLayout,
        origin: WorkbenchNavigationOrigin = .user
    ) {
        if layout.usesCompactNavigation {
            switch destination {
            case .devices:
                if settingsNavigation.mePath.first != .connection {
                    settingsNavigation.mePath = [.connection]
                }
                presentSheet(.me)
                return
            case .me:
                presentSheet(.me)
                return
            default:
                break
            }
        }
        if case .subagent = destination {
            // 由 openRelatedSubagent 先保存展示元数据。
        } else if selectedRelatedSubagent != nil {
            closeRelatedSubagent(keepInspectorVisible: false)
        }
        applyNavigation(.open(destination, source: source), layout: layout, origin: origin)
    }

    func openSession(
        _ session: AgentSession,
        source: WorkbenchRootPage,
        layout: WorkbenchLayout
    ) {
        applyNavigation(
            .open(.session(session.id), source: source),
            layout: layout,
            preferredSession: session
        )
    }

    private func synchronizeNavigation(
        for layout: WorkbenchLayout,
        restoresCompactTab: Bool = false
    ) {
        let preferredCompactTab = restoresCompactTab
            && layout.usesCompactNavigation
            && restorationRoute.detailSessionID == nil
            ? compactSelectedTabStorage.restoredTab(
                legacyRawValue: legacySceneStoredCompactTabRawValue
            )?.compactCanvasMode?.compactTab
            : nil
        // 手势的持久化副作用可能还在下一轮主线程任务中。布局迁移直接采用已提交的可见路由。
        let route = restoresCompactTab ? restorationRoute : navigationState.route
        applyNavigation(
            .synchronize(route, preferredCompactTab: preferredCompactTab),
            layout: layout,
            origin: .layoutSynchronization
        )
    }

    private func applyDebugLaunchRouteIfNeeded(layout: WorkbenchLayout) {
#if DEBUG
        guard !didApplyDebugLaunchRoute else { return }
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--debug-show-repair-banner"),
           appStore.debugLaunchConfiguration.seedsStoreScreenshotUI {
            // 只用内存中的演示档案走横幅点击链路，不触碰真实配对凭据。
            appStore.markCredentialsInvalid()
        }
        // App Store 截图需要在 Simulator 与真机上得到完全相同的页面状态。
        // 这些入口只存在于 Debug 构建，不改变正常启动、恢复或 Release 路由。
        if arguments.contains("--debug-open-devices") {
            didApplyDebugLaunchRoute = true
            open(.devices, layout: layout)
        } else if arguments.contains("--debug-open-compact-me-sheet"),
                  appStore.debugLaunchConfiguration.seedsStoreScreenshotUI {
            // 宽屏测试宿主也要通过真实的 sheet 呈现链路验证系统关闭按钮。
            didApplyDebugLaunchRoute = true
            presentSheet(.me)
        } else if arguments.contains("--debug-open-me") {
            didApplyDebugLaunchRoute = true
            open(.me, layout: layout)
        } else if arguments.contains("--debug-open-conversation") {
            didApplyDebugLaunchRoute = true
            open(.session("debug-session-layout"), source: .sessions, layout: layout)
        } else if arguments.contains("--debug-open-sessions") {
            didApplyDebugLaunchRoute = true
            open(.sessions, layout: layout)
        } else if arguments.contains("--debug-open-workspaces") {
            didApplyDebugLaunchRoute = true
            open(.workspaces, layout: layout)
        } else if arguments.contains("--debug-open-settings")
            || arguments.contains("--debug-open-mac-connection") {
            didApplyDebugLaunchRoute = true
            presentSheet(.settings)
        }
#endif
    }

    /// 导航同步与换树同属一个无动画事务：紧凑栈第一帧就带着当前会话，不会先显示根页再 push。
    private func commitLayoutMode(_ layout: WorkbenchLayout) {
        guard layout.usesCompactNavigation != lastCompactNavigation else { return }
        layoutModeCommitGate.composerHandoff.capture()
        layoutModeCommitGate.timelineHandoff.capture(lease: sessionStore.currentSelectionLease())
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if lastCompactNavigation == true, !layout.usesCompactNavigation {
                // 换树可能早于分页动画结束，先同步当前画布，再按同一条路由恢复宽屏。
                if let event = navigationState.compactCanvasCommit(for: singleCanvasBridge.activeCanvasMode) {
                    applyNavigation(event, layout: layout, origin: .layoutSynchronization)
                }
                wideSelectedWorkspaceID = workspaceBrowseSelection.wideWorkspaceID(for: navigationState.route)
            } else if layout.usesCompactNavigation {
                singleCanvasBridge.activeCanvasMode = CompactCanvasMode(rootPage: navigationState.route.rootPage)
                singleCanvasBridge.activeWorkspaceID = rememberedWorkspaceID
            }
            lastCompactNavigation = layout.usesCompactNavigation
            // 即使两次换树落在同一轮渲染，也要按每次实际提交暂停或重建观察基线。
            sidebarHighlightCoordinator.synchronize(
                sidebarLifecycleInput(usesCompactNavigation: layout.usesCompactNavigation)
            )
            handleLayoutModeChange(
                usesCompactNavigation: layout.usesCompactNavigation,
                layout: layout
            )
        }
        layoutModeCommitGate.layoutCommittedTreeWithoutAnimation()
    }

    private func handleLayoutModeChange(
        usesCompactNavigation: Bool,
        layout: WorkbenchLayout
    ) {
        inspectorPresentationState.layoutHostDidChange(
            to: inspectorPresentationHost(for: layout)
        )
        if usesCompactNavigation {
            if let relation = selectedRelatedSubagent,
               let parentID = relatedSubagentParentID {
                showingInspector = false
                applyNavigation(
                    .open(
                        .subagent(parentID: parentID, childID: relation.id),
                        source: navigationState.route.rootPage
                    ),
                    layout: layout,
                    origin: .layoutSynchronization
                )
                return
            }
            if navigationState.selection == .me || navigationState.selection == .devices {
                let wasDevices = navigationState.selection == .devices
                if wasDevices {
                    settingsNavigation.migrateDevicesToCompact()
                }
                // 宽屏切紧凑时把底层画布恢复到会话/工作区路由，再用「我的」Sheet 承接同一份设置导航栈。
                applyNavigation(
                    .synchronize(navigationState.route, clearsGlobalSettings: true),
                    layout: layout,
                    origin: .layoutSynchronization
                )
                presentSheet(.me)
            } else {
                synchronizeNavigation(for: layout)
            }
            return
        }

        if selectedRelatedSubagent != nil {
            prepareInspectorPresentation(layout: layout)
            showingInspector = true
        }

        if sheetPresentationState.presentation?.destination == .me {
            let migratesToDevices = settingsNavigation.mePath.first == .connection
            isMigratingSettingsSheetToWide = true
            updateSheetPresentation { $0.dismiss() }
            if migratesToDevices {
                settingsNavigation.migrateDevicesToWide()
                open(.devices, layout: layout, origin: .layoutSynchronization)
            } else {
                open(.me, layout: layout, origin: .layoutSynchronization)
            }
        } else if navigationState.compactSelectedTab.isGlobalSettings {
            open(
                navigationState.compactSelectedTab.destination,
                layout: layout,
                origin: .layoutSynchronization
            )
        } else {
            synchronizeNavigation(for: layout)
        }
    }

    private func handleRelatedPresentationChange(layout: WorkbenchLayout) {
        inspectorPresentationState.layoutHostDidChange(
            to: inspectorPresentationHost(for: layout)
        )
        guard selectedRelatedSubagent != nil, !layout.usesCompactNavigation else { return }
        prepareInspectorPresentation(layout: layout)
        showingInspector = true
    }

    func toggleInspector(
        layout: WorkbenchLayout,
        source: InspectorPresentationSource? = nil
    ) {
        if showingInspector {
            closeRelatedSubagent(keepInspectorVisible: false)
            showingInspector = false
            if layout.usesAttachedInspector {
                // Attached host 没有 Sheet onDismiss，且从未使用 zoom，可同步结束动画上下文。
                inspectorPresentationState.dismiss()
            }
        } else {
            // SwiftUI 可能在 Bool 写入的同一事务创建 Sheet；来源必须先锁定。
            prepareInspectorPresentation(layout: layout, source: source)
            showingInspector = true
        }
    }

    private func openRelatedSubagent(
        _ relation: SessionContextSubagent,
        layout: WorkbenchLayout
    ) {
        guard !relation.id.isEmpty, let parentID = sessionStore.selectedSessionID else { return }
        selectedRelatedSubagent = relation
        relatedSubagentParentID = parentID

        if layout.usesCompactNavigation {
            showingInspector = false
            DispatchQueue.main.async {
                open(
                    .subagent(parentID: parentID, childID: relation.id),
                    source: navigationState.route.rootPage,
                    layout: layout
                )
            }
        } else {
            // 宽屏替换附着检查器；中等宽度复用当前系统 sheet 并在其中 push，
            // 两种形态都保留父会话上下文。
            prepareInspectorPresentation(layout: layout)
            showingInspector = true
        }
    }

    func closeRelatedSubagent(keepInspectorVisible: Bool) {
        if let childID = selectedRelatedSubagent?.id {
            sessionStore.stopRelatedSessionObservation(sessionID: childID)
        }
        selectedRelatedSubagent = nil
        relatedSubagentParentID = nil
        if keepInspectorVisible {
            showingInspector = true
        }
    }

    private func inspectorPresentationHost(
        for layout: WorkbenchLayout
    ) -> InspectorPresentationHost {
        if layout.usesCompactNavigation {
            return .compactSheet
        }
        return layout.usesAttachedInspector ? .attached : .mediumSheet
    }

    private func prepareInspectorPresentation(
        layout: WorkbenchLayout,
        source: InspectorPresentationSource? = nil
    ) {
        inspectorPresentationState.present(
            on: inspectorPresentationHost(for: layout),
            source: source,
            hasNamespace: true,
            reduceMotion: reduceMotion
        )
    }

    private func handleSelectionCommit(
        _ commit: SessionSelectionCommit,
        layout: WorkbenchLayout
    ) {
        if layout.usesCompactNavigation,
           commit.reason == .notification,
           sheetPresentationState.presentation?.destination.isSettingsFamily == true {
            updateSheetPresentation { $0.dismiss() }
        }
        recordSessionHistory(commit)
        if commit.reason == .notification {
            // 加载页撤下时直接呈现目标，不能再从底下的列表播放一次 push 动画。
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { applyNavigation(.selectionCommitted(commit), layout: layout) }
        } else {
            applyNavigation(.selectionCommitted(commit), layout: layout)
        }
    }

    private func recordSessionHistory(_ commit: SessionSelectionCommit) {
        guard let sessionID = commit.sessionID else { return }
        switch commit.reason {
        case .identityReplacement(let previousID):
            sessionHistory.replace(previousID, with: sessionID)
        case .userOpen, .notification, .restoration:
            sessionHistory.visit(sessionID)
        case .invalidation:
            break
        }
    }
}
