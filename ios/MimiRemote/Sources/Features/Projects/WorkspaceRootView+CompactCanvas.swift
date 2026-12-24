import SwiftUI
import UIKit

extension WorkspaceRootView {
    var isCompactSingleCanvas: Bool {
        compactCanvasMode != nil
    }

    var includesCompactAllPage: Bool {
        compactCanvasMode != nil && compactAllSessionsOverlay != nil
    }

    var effectiveCompactCanvasMode: CompactCanvasMode {
        compactCanvasMode != nil ? localCompactCanvasMode : .workspace
    }

    var isCompactAllMode: Bool {
        compactCanvasMode != nil && localCompactCanvasMode == .all
    }

    var totalStripChipCount: Int {
        sessionStore.sidebarProjects.count + (compactCanvasMode != nil ? 1 : 0)
    }

    var isCompactGlobalSearchOverrideActive: Bool {
        includesCompactAllPage && isCompactGlobalSearchActive && searchReturnWorkspaceID != nil
    }

    var isCompactAllSelected: Bool {
        isCompactAllMode || isCompactGlobalSearchOverrideActive
    }

    var isCompactAllOverlayVisible: Bool {
        includesCompactAllPage && isCompactAllSelected
    }

    var isProjectLayerActive: Bool {
        !isCompactAllSelected
    }

    var includesCompactEmptyWorkspacePage: Bool {
        includesCompactAllPage && sessionStore.sidebarProjects.isEmpty
    }

    var totalPagerPageCount: Int {
        CompactSingleCanvasPolicy.totalPageCount(
            projectCount: sessionStore.sidebarProjects.count,
            includesAllPage: includesCompactAllPage,
            includesEmptyWorkspaceFallbackPage: includesCompactEmptyWorkspacePage
        )
    }

    var resolvedInitialPagerTargetID: String? {
        if includesCompactAllPage {
            if isCompactAllSelected {
                return CompactSingleCanvasPolicy.allPageID
            }
            return effectiveSelectedWorkspaceID ?? CompactSingleCanvasPolicy.emptyWorkspacePageID
        }
        return effectiveSelectedWorkspaceID
    }

    func effectiveProjectStripViewportWidth(rawWidth: CGFloat) -> CGFloat {
        isCompactSingleCanvas
            ? max(0, rawWidth - CompactSingleCanvasPolicy.trailingFadeWidth)
            : rawWidth
    }

    var resolvedRestingNameDisclosure: CGFloat {
        WorkspaceStripLayout.restingNameDisclosure(
            viewportWidth: effectiveProjectStripViewportWidth(rawWidth: workspaceStripViewportWidth),
            projectCount: totalStripChipCount,
            allowsCompactFewProjectDisclosure: isCompactSingleCanvas
        )
    }

    @ViewBuilder
    func compactSingleCanvasContent(tokens: ThemeTokens) -> some View {
        if includesCompactAllPage {
            projectPager(tokens: tokens)
        } else if sessionStore.sidebarProjects.isEmpty {
            compactEmptyWorkspaceFallback(tokens: tokens)
        } else {
            projectPager(tokens: tokens)
        }
    }

    func compactEmptyWorkspaceFallback(tokens: ThemeTokens) -> some View {
        CompactEmptyWorkspaceFallbackView(
            isEstablishingConnection: sessionStore.isEstablishingConnection,
            catalogLoadState: catalogLoadState,
            showsWorkspaceSuggestions: showsWorkspaceSuggestions,
            suggestedProjects: sessionStore.projects,
            bottomContentMargin: suggestionsBottomContentMargin,
            tokens: tokens,
            onOpenSuggested: openSuggestedWorkspace,
            onReload: { Task { await refreshCatalog(force: true) } },
            onOpenDirectory: presentOpenWorkspaceSheet
        )
    }

    /// 每个工作区一页，横向分页切换（紧凑单画布态把「全部」排在第 0 页实现 1:1 丝滑直达）。
    /// 用 ScrollView 的分页行为而不是 TabView：`scrollPosition(id:)` 是连续绑定，胶囊行能跟着滑动过程走；
    /// 分页物理特性（跟手、速度投射、可中断反向）由系统提供，不自己写 DragGesture。
    func projectPager(tokens: ThemeTokens) -> some View {
        ScrollViewReader { proxy in
            projectPagerScrollView(tokens: tokens)
                .onAppear {
                    positionPagerToInitialTargetIfNeeded(proxy: proxy)
                }
                .onChange(of: isPagerGeometryReady) { _, isReady in
                    guard isReady else { return }
                    positionPagerToInitialTargetIfNeeded(proxy: proxy)
                }
                .onChange(of: compactPagerPositionID) { _, nextID in
                    guard includesCompactAllPage,
                          let nextID,
                          !interaction.isUserPaging else { return }
                    // 程序化切页（点顶栏胶囊、外部路由、全局搜索进出）：同步驱动 ScrollViewReader，
                    // 避免 LazyHStack 尚未构建目标页时仅改 scrollPosition 绑定落空。
                    let disablesAnimation = interaction.suppressedAnimationID == nextID
                    if disablesAnimation {
                        interaction.suppressedAnimationID = nil
                    }
                    let animation = disablesAnimation ? nil : workspaceSelectionAnimation
                    withAnimation(animation) {
                        proxy.scrollTo(nextID, anchor: .top)
                    }
                }
        }
    }

    func positionPagerToInitialTargetIfNeeded(proxy: ScrollViewProxy) {
        // 宽屏会话详情返回、切换布局容器时分页会整个重建：`scrollPosition(id:)` 不会把
        // 首帧之前已有的选择应用到 LazyHStack，正文会停在第一页而胶囊仍标着原工作区（#501）。
        // 紧凑单画布在容器尚为 0 宽时调用 scrollTo 会落到 x=0；等首次非零布局就绪后再定位一次。
        let hostScope = appStore.activeHostScope
        guard let targetID = resolvedInitialPagerTargetID else { return }
        let needsCompactOffsetCorrection = includesCompactAllPage
            && targetID != CompactSingleCanvasPolicy.allPageID
            && (pagerTransitionState.pagePosition ?? 0) < 0.5
        if let realWorkspaceID = CompactSingleCanvasPolicy.projectID(fromPagerSelection: targetID) {
            let shouldPosition = tabReenterCoordinator.shouldPositionPager(
                hostScope: hostScope,
                workspaceID: realWorkspaceID
            )
            guard shouldPosition || needsCompactOffsetCorrection else { return }
        } else if targetID == CompactSingleCanvasPolicy.allPageID {
            // 第 0 页已在滚动起点，无需重复定位，也不把哨兵 ID 写入 tabReenterCoordinator。
            return
        }
        DispatchQueue.main.async {
            guard appStore.activeHostScope == hostScope,
                  let currentTargetID = resolvedInitialPagerTargetID,
                  currentTargetID != CompactSingleCanvasPolicy.allPageID else { return }
            if includesCompactAllPage, compactPagerPositionID != currentTargetID {
                interaction.suppressedHapticID = currentTargetID
                interaction.suppressedAnimationID = currentTargetID
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    compactPagerPositionID = currentTargetID
                }
            }
            // 使用 `.top`（水平居中 0.5、垂直顶对齐 0.0）：避免页面高度与视口短暂差值导致整页垂直居中上移、
            // 把首行助手筛选条顶进顶部项目条下方裁切。
            proxy.scrollTo(currentTargetID, anchor: .top)
        }
    }

    func projectPagerScrollView(tokens: ThemeTokens) -> some View {
        let pageCount = totalPagerPageCount
        let activeProjectID = includesCompactAllPage && isProjectLayerActive ? effectiveSelectedWorkspaceID : nil
        let pagerPositionBinding: Binding<String?> = includesCompactAllPage
            ? $compactPagerPositionID
            : $selectedWorkspaceID

        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 0) {
                if let compactAllSessionsOverlay, includesCompactAllPage {
                    CompactPagerAllPageHost(
                        isAllActive: isCompactAllSelected,
                        overridesAllOverlayFilters: isCompactGlobalSearchOverrideActive,
                        visibilitySlot: pagerTransitionState.allPageVisibilitySlot,
                        content: compactAllSessionsOverlay
                    )
                    .containerRelativeFrame(.horizontal)
                    .id(CompactSingleCanvasPolicy.allPageID)
                }

                if includesCompactEmptyWorkspacePage {
                    compactEmptyWorkspaceFallback(tokens: tokens)
                        .containerRelativeFrame(.horizontal)
                        .accessibilityHidden(isCompactAllOverlayVisible)
                        .id(CompactSingleCanvasPolicy.emptyWorkspacePageID)
                } else {
                    ForEach(sessionStore.sidebarProjects) { project in
                        // 状态行下沉进详情视图，与会话列表共用同一组内边距并紧贴列表：
                        // 它描述的是“这个列表属于哪个工作区”，悬在胶囊行下方会读成孤立的元数据。
                        workspaceDetail(
                            project: project,
                            showsStatusLine: sessionStore.isWorkspaceUnavailable(project.id)
                        )
                        .environment(
                            \.workspaceSessionRowsCovered,
                            externalWorkspaceRowsCovered
                        )
                        .environment(
                            \.workspaceSessionPageSelected,
                            !includesCompactAllPage || activeProjectID == project.id
                        )
                        .refreshable {
                            await refreshWorkspaceContent(projectID: project.id)
                        }
                        .containerRelativeFrame(.horizontal)
                        .accessibilityHidden(isCompactAllOverlayVisible)
                        // D1 方案 B：去掉整页 scrollTransition 的缩放与组透明度衰减，
                        // 采用纯原生平推分页，避免整屏离屏合成与纹理带宽开销。
                        .id(project.id)
                    }
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        // 直接绑定唯一的选择来源：点胶囊会滚动分页，滑动分页会回写胶囊选中态。
        // 锚点使用 `.top`（水平仍居中 0.5），杜绝纵向偏移裁切首行。
        .scrollPosition(id: pagerPositionBinding, anchor: .top)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.containerSize.width > 0 && geometry.contentSize.width > geometry.containerSize.width
        } action: { _, isReady in
            if isPagerGeometryReady != isReady {
                isPagerGeometryReady = isReady
            }
        }
        .onScrollGeometryChange(for: CGFloat?.self) { geometry in
            WorkspacePagerTransition.pagePosition(
                contentOffsetX: geometry.contentOffset.x,
                leadingInset: geometry.contentInsets.leading,
                viewportWidth: geometry.containerSize.width,
                pageCount: pageCount
            )
        } action: { _, pagePosition in
            pagerTransitionState.update(pagePosition: pagePosition)
#if DEBUG || MIMI_PERF_SIGNPOST
            dragSignpostTracker.recordGeometryChanged(selectedID: selectedWorkspaceID)
#endif
        }
        .onScrollPhaseChange { _, phase in
            let phaseTag = WorkspaceSwipeSignpost.ScrollPhaseTag(phase)
            dragSignpostTracker.handlePhaseChange(phaseTag, selectedID: selectedWorkspaceID, browseScope: browseScope.id)
            swipeFetchGateController.handleScrollPhaseChange(
                phaseTag,
                onTargetCommit: { fetchTargets.selected = $0 },
                onPrefetchCommit: { fetchTargets.prefetch = $0 }
            )
            switch phase {
            case .tracking, .interacting, .decelerating:
                if !interaction.isUserPaging {
                    MimiHaptics.prepare(.snap)
                }
                interaction.isUserPaging = true
                sessionStore.setWorkspaceHorizontalScrollActive(true)
            case .idle:
                interaction.isUserPaging = false
                sessionStore.setWorkspaceHorizontalScrollActive(false)
                flushPendingExternalCanvasMode()
            case .animating:
                // 系统分页可能在手势后进入动画阶段；保留来源直到真正停止。
                break
            }
        }
        .scrollIndicators(.hidden)
#if DEBUG
        .modifier(DebugWorkspacePagerIdentifierModifier())
#endif
    }

    /// 项目切换属于高频状态变化，使用无回弹、可重定向的统一 spring。
    /// Reduce Motion 下禁用空间动画，保留明确的静态选中态。
    var workspaceSelectionAnimation: Animation? {
        let motion = MimiMotion.stateTransition.resolve(reduceMotion: reduceMotion)
        return motion.allowsSpatialMotion ? motion.animation : nil
    }

    /// 更新本地紧凑画布模式并立刻同步到 `@Observable` 桥接盒（供底栏筛选按钮与新建按钮实时响应），
    /// 同时在横滑/点选动画期间延迟写回外层 `compactCanvasMode` 绑定，避免动画第 1 帧整树重建 `UnifiedWorkbenchShell`。
    func applyLocalCompactCanvasMode(
        _ mode: CompactCanvasMode,
        commitImmediately: Bool = false
    ) {
        if localCompactCanvasMode != mode {
            localCompactCanvasMode = mode
        }
        if let bridge = compactSingleCanvasBridge, bridge.activeCanvasMode != mode {
            bridge.activeCanvasMode = mode
        }
        guard compactCanvasMode != nil else { return }
        if commitImmediately || workspaceSelectionAnimation == nil {
            flushPendingExternalCanvasMode()
            return
        }
        pendingExternalCanvasModeTask?.cancel()
        pendingExternalCanvasModeTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
            flushPendingExternalCanvasMode()
        }
    }

    func flushPendingExternalCanvasMode() {
        pendingExternalCanvasModeTask?.cancel()
        pendingExternalCanvasModeTask = nil
        guard let compactCanvasMode else { return }
        let mode = localCompactCanvasMode
        if compactCanvasMode.wrappedValue != mode {
            compactCanvasMode.wrappedValue = mode
        }
    }

    func selectCompactAllCanvas() {
        guard compactCanvasMode != nil else { return }
        if searchReturnWorkspaceID != nil {
            searchReturnWorkspaceID = nil
            applyLocalCompactCanvasMode(.all, commitImmediately: true)
            return
        }
        guard localCompactCanvasMode != .all
                || (includesCompactAllPage && compactPagerPositionID != CompactSingleCanvasPolicy.allPageID) else {
            return
        }
        interaction.pendingHapticID = CompactSingleCanvasPolicy.allPageID
        interaction.suppressedHapticID = nil
        interaction.suppressedAnimationID = nil
        MimiHaptics.prepare(.snap)
        withAnimation(workspaceSelectionAnimation) {
            applyLocalCompactCanvasMode(.all)
            if includesCompactAllPage {
                compactPagerPositionID = CompactSingleCanvasPolicy.allPageID
            }
        }
    }

    func selectWorkspace(_ project: AgentProject) {
        selectWorkspace(id: project.id, providesHaptic: true)
    }

    func selectWorkspace(id: String, providesHaptic: Bool = false) {
        let switchesFromAllCanvas = isCompactAllSelected
            || (includesCompactAllPage && compactPagerPositionID != id)
        if isCompactGlobalSearchActive || searchReturnWorkspaceID != nil {
            exitCompactGlobalSearchIfNeeded()
        }
        if selectedWorkspaceID == id {
            guard switchesFromAllCanvas else { return }
            // 硬规则：从「全部」点胶囊进入已记住项目同样立刻放行，不等防抖。
            swipeFetchGateController.markExplicitTap(workspaceID: id)
            if providesHaptic {
                interaction.pendingHapticID = id
                interaction.suppressedHapticID = nil
                MimiHaptics.prepare(.snap)
            } else {
                interaction.pendingHapticID = nil
                interaction.suppressedHapticID = id
            }
            withAnimation(workspaceSelectionAnimation) {
                applyLocalCompactCanvasMode(.workspace)
                if includesCompactAllPage {
                    compactPagerPositionID = id
                }
            }
            return
        }
        // 硬规则：点胶囊或显式打开目录切换必须立刻请求，不等防抖。
        swipeFetchGateController.markExplicitTap(workspaceID: id)
        if providesHaptic {
            dragSignpostTracker.markExplicitTap(id: id)
            interaction.pendingHapticID = id
            interaction.suppressedHapticID = nil
            MimiHaptics.prepare(.snap)
        } else {
            interaction.pendingHapticID = nil
            interaction.suppressedHapticID = id
        }
        withAnimation(workspaceSelectionAnimation) {
            if switchesFromAllCanvas {
                applyLocalCompactCanvasMode(.workspace)
            }
            selectedWorkspaceID = id
            if includesCompactAllPage {
                compactPagerPositionID = id
            }
        }
    }

    func handleCompactPagerPositionChange(previousID: String?, nextID: String?) {
        guard let nextID else { return }
        if nextID == CompactSingleCanvasPolicy.allPageID {
            let isExplicitAllSelection = interaction.pendingHapticID == CompactSingleCanvasPolicy.allPageID
            let isUserDrivenAllTransition = interaction.isUserPaging || isExplicitAllSelection
            if searchReturnWorkspaceID == nil, localCompactCanvasMode != .all {
                // 首帧 LazyHStack 在 x=0 布局时系统会回写第 0 页 ID；若当前应处于 `.workspace` 且非用户主动滑动/点击，
                // 绝不把外部 `.workspace` 路由误改写为 `.all`。
                guard isUserDrivenAllTransition else { return }
                applyLocalCompactCanvasMode(.all)
            }
            // 滑到或点回第 0 页「全部」：取消上一项目在途刷新，绝不触发任何工作区 RPC 或 Git 探测。
            swipeFetchGateController.handleSelectionChange(
                previousID: CompactSingleCanvasPolicy.projectID(fromPagerSelection: previousID),
                selectedID: nil,
                onCancelPrevious: { cancelledWorkspaceID in
                    cancelWorkspaceRefresh(for: cancelledWorkspaceID, nextSelectedID: nil)
                },
                onTargetCommit: { fetchTargets.selected = $0 },
                onPrefetchCommit: { fetchTargets.prefetch = $0 }
            )
            handleWorkspaceSelectionHaptic(previousID: previousID, selectedID: nextID)
            return
        }
        if nextID == CompactSingleCanvasPolicy.emptyWorkspacePageID {
            if isCompactGlobalSearchActive || searchReturnWorkspaceID != nil {
                exitCompactGlobalSearchIfNeeded()
            }
            if localCompactCanvasMode != .workspace {
                applyLocalCompactCanvasMode(.workspace)
            }
            handleWorkspaceSelectionHaptic(previousID: previousID, selectedID: nextID)
            return
        }
        guard let nextProjectID = CompactSingleCanvasPolicy.projectID(fromPagerSelection: nextID) else { return }
        if isCompactGlobalSearchActive || searchReturnWorkspaceID != nil {
            exitCompactGlobalSearchIfNeeded()
        }
        if localCompactCanvasMode != .workspace {
            applyLocalCompactCanvasMode(.workspace)
        }
        if selectedWorkspaceID != nextProjectID {
            selectedWorkspaceID = nextProjectID
        } else {
            // `selectedWorkspaceID` 已记住同一项目时，`.onChange(of: selectedWorkspaceID)` 不会再次触发，
            // 此处按同一 D3 门控放行该项目的首屏检查并触发单次落定触感。
            swipeFetchGateController.handleSelectionChange(
                previousID: previousID,
                selectedID: nextProjectID,
                onCancelPrevious: { cancelledID in
                    guard let realCancelledID = CompactSingleCanvasPolicy.projectID(fromPagerSelection: cancelledID) else {
                        return
                    }
                    cancelWorkspaceRefresh(for: realCancelledID, nextSelectedID: nextProjectID)
                },
                onTargetCommit: { fetchTargets.selected = $0 },
                onPrefetchCommit: { fetchTargets.prefetch = $0 }
            )
            handleWorkspaceSelectionHaptic(previousID: previousID, selectedID: nextProjectID)
            onWorkspaceSelectionChange?(nextProjectID)
        }
    }

    func syncCompactPagerToExternalMode(_ nextMode: CompactCanvasMode) {
        if localCompactCanvasMode != nextMode {
            pendingExternalCanvasModeTask?.cancel()
            pendingExternalCanvasModeTask = nil
            localCompactCanvasMode = nextMode
        }
        if let bridge = compactSingleCanvasBridge, bridge.activeCanvasMode != nextMode {
            bridge.activeCanvasMode = nextMode
        }
        guard !isCompactGlobalSearchOverrideActive else { return }
        let targetID: String
        switch nextMode {
        case .all:
            targetID = CompactSingleCanvasPolicy.allPageID
        case .workspace:
            targetID = effectiveSelectedWorkspaceID ?? CompactSingleCanvasPolicy.emptyWorkspacePageID
        }
        guard compactPagerPositionID != targetID else { return }
        if interaction.pendingHapticID != targetID {
            interaction.suppressedHapticID = targetID
            interaction.suppressedAnimationID = targetID
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                compactPagerPositionID = targetID
            }
            return
        }
        withAnimation(workspaceSelectionAnimation) {
            compactPagerPositionID = targetID
        }
    }

    func handleCompactGlobalSearchActiveChange(_ isActive: Bool) {
        guard includesCompactAllPage else {
            isCompactGlobalSearchActive = false
            searchReturnWorkspaceID = nil
            return
        }
        guard isCompactGlobalSearchActive != isActive else { return }
        isCompactGlobalSearchActive = isActive
        if isActive {
            guard localCompactCanvasMode == .workspace else {
                searchReturnWorkspaceID = nil
                return
            }
            searchReturnWorkspaceID = effectiveSelectedWorkspaceID ?? CompactSingleCanvasPolicy.emptyWorkspacePageID
            interaction.pendingHapticID = nil
            interaction.suppressedHapticID = CompactSingleCanvasPolicy.allPageID
            withAnimation(workspaceSelectionAnimation) {
                compactPagerPositionID = CompactSingleCanvasPolicy.allPageID
            }
        } else {
            guard let returnID = searchReturnWorkspaceID else { return }
            searchReturnWorkspaceID = nil
            let restoredID: String
            if let realReturnID = CompactSingleCanvasPolicy.projectID(fromPagerSelection: returnID),
               sessionStore.sidebarProjects.contains(where: { $0.id == realReturnID }) {
                restoredID = realReturnID
            } else {
                restoredID = effectiveSelectedWorkspaceID ?? CompactSingleCanvasPolicy.emptyWorkspacePageID
            }
            if let realRestoredID = CompactSingleCanvasPolicy.projectID(fromPagerSelection: restoredID) {
                swipeFetchGateController.markRestore(workspaceID: realRestoredID)
            }
            interaction.pendingHapticID = nil
            interaction.suppressedHapticID = restoredID
            withAnimation(workspaceSelectionAnimation) {
                compactPagerPositionID = restoredID
            }
        }
    }

    func exitCompactGlobalSearchIfNeeded() {
        let hadSearch = isCompactGlobalSearchActive || searchReturnWorkspaceID != nil || sessionStore.isSessionSearchActive
        searchReturnWorkspaceID = nil
        isCompactGlobalSearchActive = false
        guard hadSearch else { return }
        if !sessionStore.sessionSearchQuery.isEmpty {
            sessionStore.sessionSearchQuery = ""
        }
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    func handleWorkspaceSelectionHaptic(previousID: String?, selectedID: String?) {
        let shouldFire = WorkspaceSelectionHapticPolicy.shouldFire(
            previousID: previousID,
            selectedID: selectedID,
            isExplicitSelection: interaction.pendingHapticID == selectedID,
            isUserPaging: interaction.isUserPaging,
            isSuppressed: interaction.suppressedHapticID == selectedID
        )
        interaction.pendingHapticID = nil
        interaction.suppressedHapticID = nil
        if shouldFire {
            MimiHaptics.fire(.snap)
        }
    }

    /// 目录恢复和数据同步不代表用户发起了导航；禁止隐式动画，避免首次进入工作区自行滑动。
    func restoreWorkspaceSelection(_ id: String?) {
        let normalizedID = CompactSingleCanvasPolicy.projectID(fromPagerSelection: id)
        if selectedWorkspaceID != normalizedID {
            swipeFetchGateController.markRestore(workspaceID: normalizedID)
            interaction.pendingHapticID = nil
            interaction.suppressedHapticID = normalizedID
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                selectedWorkspaceID = normalizedID
            }
        }
        if includesCompactAllPage, !isCompactAllSelected {
            let nextPagerID = normalizedID ?? CompactSingleCanvasPolicy.emptyWorkspacePageID
            if compactPagerPositionID != nextPagerID {
                interaction.pendingHapticID = nil
                interaction.suppressedHapticID = nextPagerID
                interaction.suppressedAnimationID = nextPagerID
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    compactPagerPositionID = nextPagerID
                }
            }
        }
    }
}
