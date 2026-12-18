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
    var interfaceIdiom: UIUserInterfaceIdiom? = nil
    @State var navigationState = WorkbenchNavigationState()
    @StateObject var settingsNavigation = SettingsNavigationState()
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
    @State private var sessionActionPresentation: SessionActionPresentation?
    @State private var transcriptPresentation = ConversationTranscriptPresentation()
    @State private var notificationVisibilitySceneID = UUID()
    @State var navigationBindingScheduler = WorkbenchNavigationBindingScheduler()
    @State private var layoutModeCommitGate = WorkbenchLayoutModeCommitGate()
    @State private var composerLayoutHandoff = ComposerLayoutHandoff()
    @StateObject private var sidebarHighlightCoordinator = SessionSidebarHighlightCoordinator()
    @State private var didApplyDebugLaunchRoute = false
    @State private var selectedRelatedSubagent: SessionContextSubagent?
    @State private var relatedSubagentParentID: SessionID?
    @AppStorage(WorkspaceSessionRuntimeChoice.preferenceKey)
    private var preferredWorkspaceRuntimeRawValue = WorkspaceSessionRuntimeChoice.codex.rawValue
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
    private var enabledWorkspaceRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
    @AppStorage(WorkspaceSessionBrowseScope.defaultShowAllRuntimesPreferenceKey)
    private var defaultShowAllWorkspaceRuntimes = false
    @State private var workspaceRuntimeSelection = WorkspaceRuntimeSelectionState()
    @State private var workspaceBrowseSelection = WorkspaceBrowseSelectionBox()
    @State private var compactSingleCanvasBridge = CompactSingleCanvasBridge()
    @StateObject private var draftOpenWorkspacePresenter = OpenWorkspaceSheetPresenter()
    @State private var allSessionsRequestID: UUID?
    @State var sessionHistory = WorkbenchSessionHistory()
    @State var isSessionJumpPanelPresented = false
    @State var sidebarShortcutCache = WorkbenchSidebarShortcutCache()

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let scope = sessionScopeSync

        GeometryReader { proxy in
            let interfaceIdiom = interfaceIdiom ?? UIDevice.current.userInterfaceIdiom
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

            Group {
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
            .sheet(
                item: sheetPresentationBinding,
                onDismiss: dismissSheet
            ) { presentation in
                workbenchSheetBox(
                    presentation: presentation,
                    layout: layout
                )
            }
            .focusedSceneValue(\.workbenchCommands, keyboardCommandActions(layout: layout))
            .sheet(isPresented: $isSessionJumpPanelPresented) {
                SessionJumpPanel(
                    sections: sidebarMonitorSections(now: Date()),
                    allSessions: SessionStore.sortedSessions(sessionStore.openedWorkspaceSessionLibrarySessions),
                    onOpen: { openSession($0, source: .sessions, layout: layout) }
                )
                .environmentObject(themeStore)
            }
            .onAppear {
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
            .task(id: pendingManagedConnectionRouteTaskID) {
                applyPendingManagedConnectionRoute(layout: layout)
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
        .environment(\.composerLayoutHandoff, composerLayoutHandoff)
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
        // 所有 setStatusMessage 写入口的统一可见呈现（#508）。
        .operationFeedbackToasts(
            showsHostSwitchNotice: hostSwitchNoticeVisibility(inSettingsSheet: false),
            presentedHostSwitchNoticeID: $presentedHostSwitchNoticeID
        )
    }

    var opensRepairInSettingsSheet: Bool { settingsSheetOpensRepair }
    var presentedHostSwitchNoticeIDBinding: Binding<UUID?> { $presentedHostSwitchNoticeID }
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
        source: NewSessionPresentationSource? = nil
    ) {
        isMigratingSettingsSheetToWide = false
        updateSheetPresentation {
            $0.present(destination, source: source, reduceMotion: reduceMotion)
        }
    }

    private func dismissSheet() {
        let dismissedDestination = lastPresentedSheetDestination
        // 关闭后必须清空来源，下一次键盘、恢复或程序化展示才能安全走 fallback。
        settingsSheetOpensRepair = false
        updateSheetPresentation { $0.dismiss() }
        if isMigratingSettingsSheetToWide {
            isMigratingSettingsSheetToWide = false
        } else if sheetPresentationState.presentation == nil {
            switch dismissedDestination {
            case .devices:
                if sessionStore.mimiRelaySetupProfileID == nil,
                   managedConnectionEntitlementStore.pendingRoute == nil {
                    settingsNavigation.devicePath = []
                }
            case .me:
                if sessionStore.mimiRelaySetupProfileID == nil,
                   managedConnectionEntitlementStore.pendingRoute == nil {
                    settingsNavigation.mePath = []
                }
            case .newSession, .settings, nil:
                break
            }
        }
    }

    private func updateSheetPresentation(_ update: (inout WorkbenchSheetPresentationState) -> Void) {
        let previous = sheetPresentationState
        var next = previous
        update(&next)
        guard next != previous else { return }
        if let destination = next.presentation?.destination {
            lastPresentedSheetDestination = destination
        }
        settingsNavigation.isPresentingDevicesSheet = (next.presentation?.destination == .devices)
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
            onCreated: { sessionID in
                open(.session(sessionID), layout: layout)
            },
            onOpenWorkspaces: {
                open(.workspaces, layout: layout)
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
    ) -> SessionNotificationRoute? {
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
        return SessionNotificationRoute.current(
            profileID: appStore.notificationRoutingProfileID,
            projectID: session.projectID,
            sessionID: session.id
        )
    }

    private func updateVisibleSessionNotificationRoute(_ route: SessionNotificationRoute?) {
        notificationResponseAdapter.setVisibleSessionRoute(
            route,
            for: notificationVisibilitySceneID,
            installationID: appStore.connectionProfiles.first { $0.id == route?.profileID }?.installationID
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

    func floatingLayout(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        bottomSafeAreaInset: CGFloat
    ) -> some View {
        let sidebarWidth = WorkbenchSidebarSurfaceMetrics.overlayWidth
        let renderTargetProgress = didRestoreFloatingSidebarVisibility
            ? floatingSidebarPresentation.renderTargetProgress
            : (storedFloatingSidebarVisible ? 1 : 0)
        let keepsOpenSurfaceInteractive = didRestoreFloatingSidebarVisibility
            ? floatingSidebarPresentation.keepsOpenSurfaceInteractive
            : storedFloatingSidebarVisible
        let showsClosedControls = didRestoreFloatingSidebarVisibility
            ? floatingSidebarPresentation.isIdleClosed
            : !storedFloatingSidebarVisible
        let keepsClosedEdgeInteractive = didRestoreFloatingSidebarVisibility
            ? floatingSidebarPresentation.keepsClosedEdgeInteractive
            : !storedFloatingSidebarVisible
        let reservesWorkspaceBackButton = navigationState.showsWorkspaceBackButton(
            usesCompactNavigation: layout.usesCompactNavigation
        )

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
        }
        .modifier(
            FloatingSidebarProgressModifier(
                progress: renderTargetProgress,
                tracker: floatingSidebarRenderedProgress
            )
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // gutter、主列表与会话画布共用宽屏基底，任何两块相邻面之间都不留同亮度色差。
        .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
        .overlay(alignment: .topLeading) {
            if showsClosedControls {
                WorkbenchFloatingSidebarRevealButton(tokens: tokens) {
                    toggleFloatingSidebarVisibility()
                }
                .avoidingWindowControls()
                .padding(.leading, WorkbenchSidebarSurfaceMetrics.outerInset)
                // 工作区会话详情已有 leading 返回按钮；侧栏关闭时把恢复入口放到导航栏下方。
                // 只横向移动仍会落在 NavigationBar 的命中表面内，视觉分开但按钮不可点击。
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
            if keepsClosedEdgeInteractive {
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
            if layout.usesFloatingSidebarSurface {
                // 浮动侧栏已经有 12pt 外围安全间距；移除 SidebarListStyle 额外添加的
                // scroll content leading margin，让导航、分组头和监视行整列一起左移。
                sidebarList(tokens: tokens, layout: layout)
                    .contentMargins(.leading, 0, for: .scrollContent)
            } else {
                // 覆盖式 / 系统侧栏继续使用平台默认边距，避免贴到设备安全区。
                sidebarList(tokens: tokens, layout: layout)
            }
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

    private func sidebarList(tokens: ThemeTokens, layout: WorkbenchLayout) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            sidebarListContent(tokens: tokens, layout: layout, now: context.date)
        }
    }

    private func sidebarListContent(tokens: ThemeTokens, layout: WorkbenchLayout, now: Date) -> some View {
        let sections = sidebarMonitorSections(now: now)
        // 派生家族先在全部分区上分好，再随领头成员落区；计数只数留在本区、本来就属于本区的会话。
        // 行的状态样式按会话自己原来的分区画，已完成的父会话跟着运行中的子会话前移时不会显示成运行中。
        let sectionByKind = Dictionary(sections.map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })
        var kindBySessionID: [SessionID: SessionSidebarSectionKind] = [:]
        for section in sections {
            for session in section.sessions where kindBySessionID[session.id] == nil {
                kindBySessionID[session.id] = section.kind
            }
        }
        let familySections = SessionHierarchy.sectionedFamilies(sections.map { (key: $0.kind, sessions: $0.sessions) })
        // 值班表与跳转器的分层规则见 WorkbenchSidebarDutyBoard.swift（#547）。
        let renderedKinds = familySections.map(\.key)
        let dividerKind = WorkbenchSidebarDutyBoardLayout.dividerKind(sectionKinds: renderedKinds)

        return List(selection: selectionBinding(layout: layout)) {
            Section {
                sidebarDestinationRow(
                    destination: .sessions,
                    title: L10n.text("ui.session"),
                    icon: .sessions,
                    tokens: tokens,
                    layout: layout
                )
                sidebarDestinationRow(
                    destination: .workspaces,
                    title: L10n.text("ui.workspace"),
                    icon: .workspaces,
                    tokens: tokens,
                    layout: layout
                )
            }

            if appStore.hasNoConfiguredHost {
                Section {
                    UnpairedHostEmptyStateView(
                        context: .sidebar,
                        onConnectComputer: {
                            openConnectionSettings(layout: layout)
                        }
                    )
                    .listRowInsets(.init(top: 6, leading: 12, bottom: 6, trailing: 12))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                }
            } else if WorkbenchSidebarDutyBoardLayout.showsQuietState(sectionKinds: renderedKinds) {
                Section {
                    WorkbenchSidebarQuietRow()
                }
            }

            ForEach(familySections) { familySection in
                let section = sectionByKind[familySection.key]
                    ?? SessionSidebarSection(kind: familySection.key, sessions: [])
                Section {
                    // previous 只判断相邻项目，行身份仍用 session.id，避免刷新时重建已选中行。
                    SessionHierarchyForEach(
                        families: familySection.families,
                        expansion: sessionStore.sessionHierarchyExpansion
                    ) { row, previous in
                        sidebarSessionLink(
                            row,
                            kind: kindBySessionID[row.session.id] ?? section.kind,
                            // 子会话跟随父会话，不另起项目组，也不重复画项目图标。
                            startsProjectGroup: row.isChild ? false : SessionListPresentation.startsSidebarProjectGroup(
                                for: row.session,
                                previousSession: previous
                            ),
                            layout: layout
                        )
                    }

                    if section.overflowCount > 0 {
                        Button {
                            open(.sessions, layout: layout)
                        } label: {
                            Text(L10n.format("ui.more_sessions_count", section.overflowCount))
                                .font(themeStore.uiFont(.footnote, weight: .medium))
                                .foregroundStyle(tokens.secondaryText)
                                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowInsets(.init(top: 0, leading: 36, bottom: 0, trailing: 10))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                } header: {
                    let ownCount = familySection.families.flatMap(\.members)
                        .filter { kindBySessionID[$0.id] == familySection.key }.count
                    WorkbenchSidebarSectionHeader(
                        title: sidebarSectionTitle(section.kind),
                        count: ownCount + section.overflowCount,
                        kind: section.kind,
                        showsDivider: familySection.key == dividerKind
                    )
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        // 浮动侧栏的拖动窄条只压行外边距，右侧与左侧一样不留滚动内容边距（#993）。
        .contentMargins(.trailing, 0, for: .scrollContent)
        .workbenchSidebarListGlobalFrameReader()
        .environment(\.defaultMinListRowHeight, 40)
        // 覆盖式侧栏可能只按 List 的理想内容高度提案；显式占用剩余空间后列表自行滚动。
        .frame(maxHeight: .infinity)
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

    @ViewBuilder
    private func sidebarSessionLink(
        _ row: SessionHierarchyRow,
        kind: SessionSidebarSectionKind,
        startsProjectGroup: Bool,
        layout: WorkbenchLayout
    ) -> some View {
        let session = row.session
        Group {
            if layout.usesFloatingSidebarSurface {
                Button {
                    openSession(session, source: .sessions, layout: layout)
                } label: {
                    sidebarSessionRow(
                        session,
                        kind: kind,
                        startsProjectGroup: startsProjectGroup,
                        isHierarchyChild: row.isChild
                    )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(
                    navigationState.selection == .session(session.id)
                        ? .isSelected
                        : []
                )
            } else {
                NavigationLink(value: AppDestination.session(session.id)) {
                    sidebarSessionRow(
                        session,
                        kind: kind,
                        startsProjectGroup: startsProjectGroup,
                        isHierarchyChild: row.isChild
                    )
                }
            }
        }
        .sessionRowActions(session, hostScope: appStore.activeHostScope)
        // 竖线对齐行首的状态标记；子行缩进后，它的状态标记正好落在父行图标下方。
        .sessionHierarchyRow(row, expansion: sessionStore.sessionHierarchyExpansion, guideX: 14, contentInset: 8)
        .sessionRowSwipeActions(session)
        .listRowInsets(.init(top: 0, leading: 8, bottom: 0, trailing: 8))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }

    private func sidebarSessionRow(
        _ session: AgentSession,
        kind: SessionSidebarSectionKind,
        startsProjectGroup: Bool,
        isHierarchyChild: Bool
    ) -> some View {
        SessionSidebarMonitorRow(
            session: session,
            kind: kind,
            isSelected: navigationState.selection == .session(session.id),
            isRecentlyCompleted: sidebarHighlightCoordinator.isHighlighted(session.id, in: appStore.activeHostScope),
            completionObservedAt: sessionStore.historyCompletionObservedAtBySessionID[session.id],
            // 各分区只在组头显示项目头像；运行分区同时隐藏后续同项目的重复状态菊花。
            // 派生子会话例外：它们挂在父会话下，自己的运行状态必须看得见。
            showsStateMarker: kind != .running || startsProjectGroup || isHierarchyChild,
            projectIcon: startsProjectGroup
                ? sidebarProjectIcons[session.projectID]
                    ?? workspaceAppearanceStore.projectIconContent(
                        profileID: appStore.activeHostScope.profileID,
                        projectID: session.projectID
                    )
                : nil,
            runtimeActivitySnapshot: sessionStore.runtimeActivitySnapshot(for: session.id),
            memberSlot: appStore.memberIndex.presentationSlot(for: session)
        )
    }

    func sidebarMonitorSections(now: Date) -> [SessionSidebarSection] {
        guard !appStore.hasNoConfiguredHost else { return [] }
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

    private var sidebarProjectIcons: [String: WorkspaceProjectIconContent] {
        workspaceAppearanceStore.projectIconContents(
            profileID: appStore.activeHostScope.profileID,
            projectIDs: sessionStore.sidebarProjects.map(\.id)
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

    private func sidebarSectionTitle(_ kind: SessionSidebarSectionKind) -> String {
        kind.localizedTitle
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
                presentSheet(
                    .newSession,
                    source: layout.usesFloatingSidebarSurface ? .sidebarNewSession : nil
                )
            },
            newSessionPresentationNamespace: layout.usesFloatingSidebarSurface
                ? presentationNamespace
                : nil
        )
    }

    private func sidebarDestinationRow(
        destination: AppDestination,
        title: String,
        icon: WorkbenchNavigationIcon,
        tokens: ThemeTokens,
        layout: WorkbenchLayout
    ) -> some View {
        let isSelected = navigationState.selection == destination

        return WorkbenchSidebarDestinationButton(
            title: title,
            icon: icon,
            isSelected: isSelected,
            tokens: tokens,
            accessibilityIdentifier: destination == .sessions
                ? "sidebar.sessions"
                : "sidebar.workspaces",
            action: { open(destination, layout: layout) }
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
        case .sessions:
            NavigationStack {
                sessionList(layout: layout)
            }
        case .workspaces:
            workspaces(layout: layout)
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
        SessionListView(
            allSessionsRequestID: $allSessionsRequestID,
            onNewSession: { source in
                presentSheet(.newSession, source: source)
            },
            onSelectSession: { session in
                openSession(session, source: .sessions, layout: layout)
            },
            onOpenWorkspaces: {
                // 首次使用空态与侧栏共用同一路由，紧凑布局切 Tab，宽屏切换详情列。
                open(.workspaces, layout: layout)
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
            newSessionPresentationNamespace: presentationNamespace
        )
    }

    private var preferredWorkspaceRuntime: WorkspaceSessionRuntimeChoice {
        WorkspaceSessionRuntimeChoice.resolvedPreferred(
            preferredRawValue: preferredWorkspaceRuntimeRawValue,
            enabledRawValue: enabledWorkspaceRuntimesRawValue
        )
    }

    private var resolvedWorkspaceScope: WorkspaceSessionBrowseScope {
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
            browseScope: Binding(
                get: { resolvedWorkspaceScope },
                set: { workspaceRuntimeSelection.setBrowseScope($0) }
            ),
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
                            onBack: {
                                let activeTab = navigationState.compactCanvasMode.compactTab
                                let lane: WorkbenchNavigationBindingScheduler.Lane = activeTab == .workspaces
                                    ? .compactWorkspacesPath
                                    : .compactSessionsPath
                                applyInteractiveNavigation(
                                    .compactPathChanged(tab: activeTab, path: []),
                                    lane: lane,
                                    layout: layout
                                )
                            },
                            onOpenOtherWorkspaceForDraft: {
                                draftOpenWorkspacePresenter.present()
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
                        if navigationState.showsWorkspaceBackButton(
                            usesCompactNavigation: layout.usesCompactNavigation
                        ) {
                            ToolbarItem(placement: .navigation) {
                                Button {
                                    open(.workspaces, layout: layout)
                                } label: {
                                    Label(L10n.text("ui.workspace"), systemImage: "chevron.backward")
                                }
                                // 宽屏需要显式动作，紧凑布局由外层 NavigationStack 提供系统返回。
                                // 保留原生 toolbar 样式，同时显式扩展交互形状，避免只按图标可见区域命中。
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
            OpenWorkspaceSheet(model: presentation.model) { workspaceID in
                if let draftID = sessionStore.selectedSession?.isLocalDraft == true
                    ? sessionStore.selectedSession?.id
                    : detailSessionID {
                    _ = sessionStore.bindLocalDraftWorkspaceAfterOpen(
                        sessionID: draftID,
                        projectID: workspaceID
                    )
                }
            }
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

    private func selectionBinding(layout: WorkbenchLayout) -> Binding<AppDestination?> {
        Binding(
            get: { navigationState.selection },
            set: { destination in
                // List 可能在数据刷新时短暂写 nil；忽略这一过渡值，避免无意关闭详情。
                guard let destination else { return }
                let expectedSelection = navigationState.selection
                guard destination != expectedSelection else { return }
                navigationBindingScheduler.schedule(on: .splitSelection) {
                    // 外部恢复或会话选择若已推进导航，丢弃旧的 List 规范化回写。
                    guard navigationState.selection == expectedSelection else { return }
                    let source: WorkbenchRootPage? = if case .session = destination { .sessions } else { nil }
                    applyNavigation(.open(destination, source: source), layout: layout)
                }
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
        applyNavigation(
            .synchronize(restorationRoute, preferredCompactTab: preferredCompactTab),
            layout: layout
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
        composerLayoutHandoff.capture()
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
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
                    settingsNavigation.mePath = [.connection] + settingsNavigation.devicePath
                    settingsNavigation.devicePath = []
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

        if let presentedDestination = sheetPresentationState.presentation?.destination,
           presentedDestination == .me || presentedDestination == .devices {
            let migratesToDevices = presentedDestination == .devices
                || settingsNavigation.mePath.first == .connection
            isMigratingSettingsSheetToWide = true
            updateSheetPresentation { $0.dismiss() }
            if migratesToDevices {
                if settingsNavigation.mePath.first == .connection {
                    settingsNavigation.devicePath = Array(settingsNavigation.mePath.dropFirst())
                    settingsNavigation.mePath = []
                }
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
        applyNavigation(.selectionCommitted(commit), layout: layout)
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
