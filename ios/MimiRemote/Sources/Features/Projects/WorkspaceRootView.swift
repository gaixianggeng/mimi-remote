import SwiftUI

/// MeeGo / Harmattan 图标底板不是规则圆角矩形，也不是完全对称的超椭圆。
/// 归一化 Bézier 控制点让上下边略平、左右边轻微收腰，并保留四角细微不同的饱满度。
struct WorkspaceIconMeeGoShape: Shape {
    func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }

        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(
                x: rect.minX + rect.width * x,
                y: rect.minY + rect.height * y
            )
        }

        var path = Path()
        path.move(to: point(0.27, 0.045))
        path.addCurve(
            to: point(0.75, 0.035),
            control1: point(0.41, 0.018),
            control2: point(0.61, 0.015)
        )
        path.addCurve(
            to: point(0.955, 0.26),
            control1: point(0.88, 0.045),
            control2: point(0.945, 0.14)
        )
        path.addCurve(
            to: point(0.95, 0.72),
            control1: point(0.985, 0.40),
            control2: point(0.98, 0.59)
        )
        path.addCurve(
            to: point(0.71, 0.955),
            control1: point(0.93, 0.85),
            control2: point(0.84, 0.945)
        )
        path.addCurve(
            to: point(0.26, 0.96),
            control1: point(0.57, 0.985),
            control2: point(0.40, 0.985)
        )
        path.addCurve(
            to: point(0.045, 0.70),
            control1: point(0.14, 0.945),
            control2: point(0.055, 0.84)
        )
        path.addCurve(
            to: point(0.055, 0.25),
            control1: point(0.018, 0.57),
            control2: point(0.025, 0.39)
        )
        path.addCurve(
            to: point(0.27, 0.045),
            control1: point(0.065, 0.13),
            control2: point(0.15, 0.055)
        )
        path.closeSubpath()
        return path
    }
}

/// 项目图标的唯一视觉实现。工作区胶囊、会话项目锚点和侧栏都复用它，
/// 仅通过尺寸形成层级，不再各自维护底色、轮廓和 Emoji 比例。
struct WorkspaceProjectIconTile: View {
    @Environment(\.colorScheme) private var colorScheme

    let content: WorkspaceProjectIconContent
    let size: CGFloat
    let tokens: ThemeTokens

    var body: some View {
        Group {
            switch content {
            case let .character(character):
                Image(character.assetName)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(WorkspaceIconMeeGoShape())
            case let .emoji(emoji):
                Text(emoji)
                    .font(.system(size: size * 0.58))
                    .frame(width: size, height: size)
                    .background(
                        emojiTint(emoji).opacity(colorScheme == .dark ? 0.30 : 0.18),
                        in: WorkspaceIconMeeGoShape()
                    )
            }
        }
        .overlay {
            WorkspaceIconMeeGoShape()
                .stroke(
                    tokens.border.opacity(colorScheme == .dark ? 0.72 : 0.42),
                    lineWidth: size >= 20 ? 0.75 : 0.5
                )
        }
        .accessibilityHidden(true)
    }

    private func emojiTint(_ emoji: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.91, green: 0.63, blue: 0.48),
            Color(red: 0.47, green: 0.67, blue: 0.78),
            Color(red: 0.76, green: 0.64, blue: 0.42),
            Color(red: 0.88, green: 0.72, blue: 0.34),
            Color(red: 0.64, green: 0.70, blue: 0.48),
            Color(red: 0.72, green: 0.53, blue: 0.72),
        ]
        return palette[WorkspaceAppearanceStore.tintIndex(for: emoji, count: palette.count)]
    }
}

enum WorkspaceSessionAgeBoundary {
    static let staleInterval: TimeInterval = 12 * 60 * 60

    static func firstStaleIndex(
        in sessions: [AgentSession],
        excludingSessionIDs: Set<SessionID> = [],
        now: Date = Date()
    ) -> Int? {
        // 工作区会话已经按 SessionIndexStore.orderingDate 倒序排列；
        // 置顶会话可以跨越时间分组，因此排除后再寻找普通会话的 12 小时边界。
        sessions.firstIndex { session in
            !excludingSessionIDs.contains(session.id) &&
            now.timeIntervalSince(SessionIndexStore.orderingDate(for: session)) > staleInterval
        }
    }

    /// 只有分界线上方确实有较新的会话时才值得画 12 小时分界。
    static func showsBoundary(firstStaleIndex: Int?) -> Bool {
        guard let firstStaleIndex else { return false }
        return firstStaleIndex > 0
    }
}

/// View 层只记录“哪次调用仍有资格回写”，真实请求复用继续由 SessionStore single-flight 决定。
struct WorkspaceSessionLoadInvocationTokens {
    private var latestByKey: [WorkspaceSessionPresentationKey: UUID] = [:]

    @discardableResult
    mutating func begin(for key: WorkspaceSessionPresentationKey) -> UUID {
        let invocationID = UUID()
        latestByKey[key] = invocationID
        return invocationID
    }

    func isCurrent(_ invocationID: UUID, for key: WorkspaceSessionPresentationKey) -> Bool {
        latestByKey[key] == invocationID
    }

    mutating func remove(where shouldRemove: (WorkspaceSessionPresentationKey) -> Bool) {
        latestByKey = latestByKey.filter { !shouldRemove($0.key) }
    }
}

enum WorkspaceCatalogLoadState: Equatable {
    case idle
    case loading
    case loaded
    case failed(String)
}

enum WorkspaceCatalogLoadResult: Equatable {
    case loaded
    case cancelled
    case failed(String)
}

enum WorkspaceSessionLoadFailureDisposition: Equatable {
    case cancelled
    case failed(String)
}

/// Session 首屏和 catalog/open 使用同一套明确取消分类，避免 URL transport 取消落入用户错误态。
func workspaceSessionLoadFailureDisposition(_ error: Error) -> WorkspaceSessionLoadFailureDisposition {
    isCancellationError(error) ? .cancelled : .failed(UserFacingError(error).message)
}

struct WorkspaceCatalogRefreshScope: Equatable {
    let hostScope: HostScope
    let credentialsSuspended: Bool
    var hasNoConfiguredHost: Bool = false
}

struct WorkspaceSessionRefreshScope: Equatable {
    let presentationKey: WorkspaceSessionPresentationKey?
    let needsInitialLoad: Bool
    var hasNoConfiguredHost: Bool = false
}

private struct WorkspaceMergedAvailabilityReconcileScope: Equatable {
    let key: WorkspaceMergedPresentationKey?
    let availableRuntimeProviders: Set<String>
    let hasNoConfiguredHost: Bool
}

/// Catalog 没有底层 single-flight；这里只隔离 View 调用的提交权，避免旧请求回写或把取消留成永久 loading。
struct WorkspaceCatalogLoadCoordinator {
    private(set) var state: WorkspaceCatalogLoadState = .idle
    private var currentInvocationID: UUID?

    @discardableResult
    mutating func begin(showsLoadingState: Bool = true) -> UUID {
        let invocationID = UUID()
        currentInvocationID = invocationID
        if showsLoadingState {
            state = .loading
        }
        return invocationID
    }

    func isCurrent(_ invocationID: UUID) -> Bool {
        currentInvocationID == invocationID
    }

    mutating func reset() {
        currentInvocationID = nil
        state = .idle
    }

    @discardableResult
    mutating func complete(
        _ invocationID: UUID,
        result: WorkspaceCatalogLoadResult,
        hasCachedProjects: Bool
    ) -> Bool {
        guard isCurrent(invocationID) else {
            return false
        }
        switch result {
        case .loaded:
            state = .loaded
        case .cancelled:
            state = hasCachedProjects ? .loaded : .idle
        case .failed(let message):
            state = .failed(message)
        }
        return true
    }
}

private struct WorkspaceGitInspectionTarget: Identifiable {
    let id: String
    let name: String
    let path: String

    init(project: AgentProject) {
        id = project.id
        name = project.name
        path = project.path
    }
}

/// 统一计算工作区根页（候选项目列表与工作区会话详情）的滚动底部边距（#1108）。
///
/// 规则与 `SessionListView` / `SettingsView` 一致：
/// - 紧凑导航显式传入 `bottomContentMargin` 时直接使用（iPhone 底部 Tab 栏为 118pt，iPadOS 26 顶部 Tab 为 24pt）；
/// - 未显式传入且处于底部 Tab 栏时回落到环境 `workbenchBottomChromeClearance`；
/// - 宽屏或顶部 Tab 栏不额外预留底部 Tab 高度，仅在存在右下角浮起新建按钮时补充 FAB 让位高度。
enum WorkspaceBottomContentMarginPolicy {
    static func resolvedMargin(
        explicitMargin: CGFloat?,
        hasCompactTabBar: Bool,
        hasBottomTabBar: Bool,
        environmentClearance: CGFloat,
        includesFloatingActionButtonAllowance: Bool
    ) -> CGFloat {
        let baseMargin: CGFloat
        if let explicitMargin {
            baseMargin = explicitMargin
        } else if hasCompactTabBar && hasBottomTabBar {
            baseMargin = environmentClearance
        } else {
            baseMargin = WorkbenchPageLayout.regularPadding
        }
        let fabAllowance: CGFloat = (includesFloatingActionButtonAllowance && !hasBottomTabBar)
            ? WorkspaceSessionFabMetrics.contentBottomAllowance
            : 0
        return baseMargin + fabAllowance
    }
}

/// 工作区只维护本地浏览选择。只有用户明确进入会话或新建会话时，才交给 SessionStore 改变活动上下文。
struct WorkspaceRootView: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.themeInterfaceStyle) private var interfaceStyle
    @Environment(\.workbenchBottomChromeClearance) private var bottomChromeClearance
    @Environment(\.workbenchHasBottomTabBar) private var hasBottomTabBar
    @Environment(\.workbenchHasCompactTabBar) private var hasCompactTabBar
    @Environment(\.compactWorkspaceWidth) private var compactWorkspaceWidth
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
    private var enabledRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
    @ScaledMetric(relativeTo: .callout) private var emptyActionSize: CGFloat = 16
    @ScaledMetric(relativeTo: .title3) private var emptyTitleSize: CGFloat = 20
    @StateObject private var appearanceStore: WorkspaceAppearanceStore
    @State private var pagerTransitionState = WorkspacePagerTransitionState()
    /// 非发布持有：由各 `WorkspaceMergedDetailPageView` 按 `WorkspaceMergedPresentationKey` 逐页订阅，
    /// 避免单页刷新时令 `WorkspaceRootView.body` 与其他已挂载页面连带失效。
    @State private var mergedCoordinator = WorkspaceMergedSessionCoordinator()

    let onStartSession: (AgentProject, WorkspaceSessionRuntimeChoice) -> Void
    let onOpenSession: (AgentSession) -> Void
    let manageConnections: (() -> Void)?
    let onConnectComputer: (() -> Void)?
    let embedsNavigationStack: Bool
    // 完整调用边界包含目录发布后的 Git 尾部工作；供确定性测试观察，不影响加载态。
    private let onCatalogRefreshEvent: ((UUID, Bool) -> Void)?
    private let currentDate: () -> Date
    /// 重建前最后浏览的工作区；当前选择失效时优先回到它，而不是列表第一项。
    private let rememberedWorkspaceID: String?
    private let bottomContentMargin: CGFloat?
    private let onWorkspaceSelectionChange: ((String?) -> Void)?
    private let preferredRuntime: WorkspaceSessionRuntimeChoice

    @State private var selectedWorkspaceID: String?
    /// D3 = (c)：横滑满足「≥180ms 且 .idle」后才放行首屏请求，邻页预取再晚 300ms；
    /// 点胶囊、首次进入与目录恢复直接放行。
    @State private var gatedFetchWorkspaceID: String?
    @State private var gatedPrefetchWorkspaceID: String?
    @State private var swipeFetchGateController: WorkspaceSwipeFetchGateController
    @Binding private var browseScope: WorkspaceSessionBrowseScope
    @State private var catalogLoadState: WorkspaceCatalogLoadState = .idle
    @State private var tabReenterCoordinator = WorkspaceTabReenterCoordinator()
    @State private var manualCatalogRefreshTask: Task<Void, Never>?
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
    @State private var workspaceStripViewportWidth: CGFloat = 0
    /// 整条胶囊行的容器宽。与 `workspaceStripViewportWidth` 不同，它不受行内控件增减影响，
    /// 因此可以安全地用来决定要不要把 Runtime 筛选器并进这一行。
    @State private var workspaceStripContainerWidth: CGFloat = 0
    @State private var pagerSelectionIsUserDriven = false
    @State private var pendingHapticWorkspaceID: String?
    @State private var suppressedHapticWorkspaceID: String?
    @State private var dragSignpostTracker = WorkspacePagerDragSignpostTracker()

    init(
        browseScope: Binding<WorkspaceSessionBrowseScope>,
        preferredRuntime: WorkspaceSessionRuntimeChoice = .codex,
        onStartSession: @escaping (AgentProject, WorkspaceSessionRuntimeChoice) -> Void,
        onOpenSession: @escaping (AgentSession) -> Void = { _ in },
        manageConnections: (() -> Void)? = nil,
        onConnectComputer: (() -> Void)? = nil,
        embedsNavigationStack: Bool = true,
        appearanceStore: WorkspaceAppearanceStore? = nil,
        openWorkspacePresenter: OpenWorkspaceSheetPresenter? = nil,
        initialWorkspaceID: String? = nil,
        bottomContentMargin: CGFloat? = nil,
        onWorkspaceSelectionChange: ((String?) -> Void)? = nil,
        onCatalogRefreshEvent: ((UUID, Bool) -> Void)? = nil,
        currentDate: @escaping () -> Date = Date.init
    ) {
        self.onStartSession = onStartSession
        self.onOpenSession = onOpenSession
        self.manageConnections = manageConnections
        self.onConnectComputer = onConnectComputer
        self.embedsNavigationStack = embedsNavigationStack
        self.onCatalogRefreshEvent = onCatalogRefreshEvent
        self.currentDate = currentDate
        self.rememberedWorkspaceID = initialWorkspaceID
        self.bottomContentMargin = bottomContentMargin
        self.onWorkspaceSelectionChange = onWorkspaceSelectionChange
        self.preferredRuntime = preferredRuntime
        _browseScope = browseScope
        _appearanceStore = StateObject(wrappedValue: appearanceStore ?? WorkspaceAppearanceStore())
        _openWorkspacePresenter = StateObject(
            wrappedValue: openWorkspacePresenter ?? OpenWorkspaceSheetPresenter()
        )
        // 初值来自 Shell 记住的浏览选择（或预览、快照的固定值）：首帧分页就停在该工作区，
        // 不会先渲染第一页再跳转；它不在目录中时由 synchronizeSelection 回落。
        _selectedWorkspaceID = State(initialValue: initialWorkspaceID)
        _gatedFetchWorkspaceID = State(initialValue: initialWorkspaceID)
        _gatedPrefetchWorkspaceID = State(initialValue: nil)
        _swipeFetchGateController = State(
            initialValue: WorkspaceSwipeFetchGateController(initialWorkspaceID: initialWorkspaceID)
        )
    }

    init(
        selectedSessionRuntime: Binding<WorkspaceSessionRuntimeChoice>,
        onStartSession: @escaping (AgentProject, WorkspaceSessionRuntimeChoice) -> Void,
        onOpenSession: @escaping (AgentSession) -> Void = { _ in },
        manageConnections: (() -> Void)? = nil,
        onConnectComputer: (() -> Void)? = nil,
        embedsNavigationStack: Bool = true,
        appearanceStore: WorkspaceAppearanceStore? = nil,
        openWorkspacePresenter: OpenWorkspaceSheetPresenter? = nil,
        initialWorkspaceID: String? = nil,
        bottomContentMargin: CGFloat? = nil,
        onWorkspaceSelectionChange: ((String?) -> Void)? = nil,
        onCatalogRefreshEvent: ((UUID, Bool) -> Void)? = nil,
        currentDate: @escaping () -> Date = Date.init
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
            manageConnections: manageConnections,
            onConnectComputer: onConnectComputer,
            embedsNavigationStack: embedsNavigationStack,
            appearanceStore: appearanceStore,
            openWorkspacePresenter: openWorkspacePresenter,
            initialWorkspaceID: initialWorkspaceID,
            bottomContentMargin: bottomContentMargin,
            onWorkspaceSelectionChange: onWorkspaceSelectionChange,
            onCatalogRefreshEvent: onCatalogRefreshEvent,
            currentDate: currentDate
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
        let gatedSelectedProject = gatedFetchWorkspaceID.flatMap { targetID in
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

        Group {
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
        .onAppear {
            sessionRefreshOwner.activate()
            if selectedWorkspaceID == nil, !sessionStore.sidebarProjects.isEmpty {
                synchronizeSelection()
            }
            swipeFetchGateController.scheduleInitialNeighborPrefetchIfNeeded(
                selectedWorkspaceID: selectedWorkspaceID ?? effectiveSelectedWorkspaceID,
                onTargetCommit: {
                    if gatedFetchWorkspaceID != $0 {
                        gatedFetchWorkspaceID = $0
                    }
                },
                onPrefetchCommit: { gatedPrefetchWorkspaceID = $0 }
            )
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
            swipeFetchGateController.cancelAndReset(preservingSelectedID: selectedWorkspaceID)
            gatedFetchWorkspaceID = selectedWorkspaceID
            gatedPrefetchWorkspaceID = nil
            tabReenterCoordinator.invalidateCatalogCooldown()
            tabReenterCoordinator.invalidatePositioning()
            cancelManualCatalogRefresh()
            gitInspectionTarget = nil
            mergedCoordinator.resetAll()
        }
        .onChange(of: appStore.hasNoConfiguredHost) { _, hasNoHost in
            if hasNoHost {
                sessionRefreshOwner.cancelAll(cause: .hostChange)
                swipeFetchGateController.cancelAndReset(preservingSelectedID: nil)
                gatedFetchWorkspaceID = nil
                gatedPrefetchWorkspaceID = nil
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
                swipeFetchGateController.cancelAndReset(preservingSelectedID: selectedWorkspaceID)
                gatedPrefetchWorkspaceID = nil
                tabReenterCoordinator.invalidateCatalogCooldown()
                cancelManualCatalogRefresh()
            } else {
                swipeFetchGateController.scheduleInitialNeighborPrefetchIfNeeded(
                    selectedWorkspaceID: selectedWorkspaceID,
                    onTargetCommit: {
                        if gatedFetchWorkspaceID != $0 {
                            gatedFetchWorkspaceID = $0
                        }
                    },
                    onPrefetchCommit: { gatedPrefetchWorkspaceID = $0 }
                )
            }
        }
        .onChange(of: selectedWorkspaceID) { previousID, selectedID in
            swipeFetchGateController.handleSelectionChange(
                previousID: previousID,
                selectedID: selectedID,
                onCancelPrevious: { cancelledWorkspaceID in
                    let cancelledKeys = sessionRefreshOwner.cancelForSelectionChange(
                        previousWorkspaceID: cancelledWorkspaceID,
                        retainingPrefetchKeys: retainedNeighborPrefetchKeys(
                            selectedWorkspaceID: selectedID,
                            excludingWorkspaceID: cancelledWorkspaceID
                        ),
                        cause: .scopeChange
                    )
                    let cancelledSet = Set(cancelledKeys)
                    sessionLoadInvocationTokens.remove {
                        cancelledSet.contains($0) || $0.workspaceID == cancelledWorkspaceID
                    }
                    mergedCoordinator.cancelActiveRefresh(forWorkspaceID: cancelledWorkspaceID)
                },
                onTargetCommit: { gatedFetchWorkspaceID = $0 },
                onPrefetchCommit: { gatedPrefetchWorkspaceID = $0 }
            )
            dragSignpostTracker.recordSelectionChange(
                previousID: previousID, nextID: selectedID,
                isExplicitTap: selectedID != nil && pendingHapticWorkspaceID == selectedID,
                isUserPaging: pagerSelectionIsUserDriven
            )
            tabReenterCoordinator.recordPositionedPagerSelection(
                hostScope: appStore.activeHostScope,
                workspaceID: selectedID
            )
            onWorkspaceSelectionChange?(selectedID)
        }
        .onChange(of: mergedRefreshScope.key) { previousKey, _ in
            if let previousKey {
                mergedCoordinator.cancelActiveRefresh(for: previousKey)
            }
        }
        .onDisappear {
            dragSignpostTracker.endIfActive(selectedID: selectedWorkspaceID)
            sessionStore.setWorkspaceHorizontalScrollActive(false)
            swipeFetchGateController.cancelAndReset(preservingSelectedID: selectedWorkspaceID)
            gatedPrefetchWorkspaceID = nil
            sessionRefreshOwner.deactivate()
            mergedCoordinator.cancelActiveRefresh()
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
        .task(id: sessionRefreshScope) {
            guard !sessionRefreshScope.hasNoConfiguredHost,
                  sessionRefreshScope.needsInitialLoad,
                  let presentationKey = sessionRefreshScope.presentationKey,
                  let project = sessionStore.sidebarProjects.first(where: {
                      $0.id == presentationKey.workspaceID && $0.path == presentationKey.workspacePath
                  })
            else { return }
            let reason = dragSignpostTracker.refreshReasonForSelection(project.id, isUserPaging: pagerSelectionIsUserDriven)
            dragSignpostTracker.consumePendingTap(ifMatching: project.id)
            await refreshWorkspaceSessions(project: project, presentationKey: presentationKey, reason: reason)
        }
        .task(id: mergedRefreshScope) {
            guard !mergedRefreshScope.hasNoConfiguredHost,
                  let mergedKey = mergedRefreshScope.key,
                  mergedCoordinator.needsInitialPages(for: mergedKey),
                  let project = sessionStore.sidebarProjects.first(where: {
                      $0.id == mergedKey.workspaceID && $0.path == mergedKey.workspacePath
                  })
            else { return }
            let reason = dragSignpostTracker.refreshReasonForSelection(project.id, isUserPaging: pagerSelectionIsUserDriven)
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
            guard !isInNoHostEmptyState,
                  !browseScope.isAll,
                  gatedPrefetchWorkspaceID != nil else { return }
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
        .onChange(of: sessionStore.sidebarProjects.map(\.id)) { _, _ in
            tabReenterCoordinator.invalidatePositioning()
            pagerTransitionState.update(pagePosition: nil)
            pagerTransitionState.pruneSlots(keepingCount: sessionStore.sidebarProjects.count)
            pagerTransitionState.update(
                restingNameDisclosure: WorkspaceStripLayout.restingNameDisclosure(
                    viewportWidth: workspaceStripViewportWidth,
                    projectCount: sessionStore.sidebarProjects.count
                )
            )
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
            NavigationStack {
                DiffPanelView(workspacePath: target.path)
                    .navigationTitle(target.name)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(L10n.text("ui.complete")) {
                                gitInspectionTarget = nil
                            }
                        }
                    }
            }
            .presentationDetents([.large])
        }
        // 与侧栏 gutter、会话画布同底，宽屏下三块相邻面不出现同亮度色差。
        .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
    }

    private func migrateLegacyWorkspaceAppearance() {
        appearanceStore.migrateLegacyValueIfNeeded(
            profileID: appStore.activeHostScope.profileID,
            endpoint: appStore.endpoint,
            profiles: appStore.connectionProfiles
        )
    }

    /// iPad 紧凑导航需要把设备入口放进系统顶栏与会话页对齐；iPhone 保留原来的
    /// 工作区胶囊行布局，避免窄屏导航出现一条额外的顶栏占位。
    private var usesTabletTopBarHostSwitcher: Bool {
        UIDevice.current.userInterfaceIdiom == .pad && manageConnections != nil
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

    /// 设备入口是否占用胶囊行的横向预算。宽屏由顶栏或侧栏承载它，这一行就整条留给工作区。
    private var showsHostSwitcherInStrip: Bool {
        !usesTabletTopBarHostSwitcher && manageConnections != nil
    }

    /// 正文此刻是连接过渡或目录加载态：整块版面中央已经有一处"正在进行"的表达，
    /// 设备入口就不该再叠一枚转圈。判据与 `workspaceBrowser` 的分支完全同源。
    private var showsInPlaceConnectionProgress: Bool {
        !appStore.hasNoConfiguredHost
            && sessionStore.sidebarProjects.isEmpty
            && (sessionStore.isEstablishingConnection || catalogLoadState == .loading)
    }

    /// 宽度够时 Runtime 筛选器并入胶囊行，内容头部整条消失；不够时退回列表上方独立一行。
    /// 判定统一由 `WorkspaceStripLayout` 处理，保证底部 Tab 栏始终保留行内新建入口。
    private var usesInlineRuntimePicker: Bool {
        WorkspaceStripLayout.usesInlineRuntimePicker(
            viewportWidth: stripLayoutWidth,
            showsHostSwitcherInStrip: showsHostSwitcherInStrip,
            hasBottomTabBar: hasBottomTabBar,
            contentPadding: stripContentPadding,
            enabledRuntimeCount: enabledWorkspaceRuntimes.count,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    @ViewBuilder
    private func navigationContent(tokens: ThemeTokens) -> some View {
        if usesTabletTopBarHostSwitcher, let manageConnections {
            // 会话页把设备切换器放在顶栏左侧；工作区也复用同一位置，避免切换 Tab 时垂直跳动。
            workspaceBrowser(tokens: tokens)
                .accessibilityIdentifier("workspace.browser")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if #available(iOS 26.0, *) {
                        ToolbarItem(placement: .topBarLeading) {
                            HostSwitcherMenu(
                                presentation: .toolbar,
                                suppressesProgressBadge: showsInPlaceConnectionProgress,
                                manageConnections: manageConnections
                            )
                            .workbenchToolbarChromeCircle(tokens: tokens)
                        }
                        // 按钮自带磨砂圆；关掉系统共享玻璃，否则两层背景叠在一起。
                        .sharedBackgroundVisibility(.hidden)
                        // 与会话页保持相同的顶栏分组间距，避免设备入口和其他 leading 控件粘连。
                        ToolbarSpacer(.fixed, placement: .topBarLeading)
                    } else {
                        ToolbarItem(placement: .topBarLeading) {
                            HostSwitcherMenu(
                                presentation: .toolbar,
                                suppressesProgressBadge: showsInPlaceConnectionProgress,
                                manageConnections: manageConnections
                            )
                            .workbenchToolbarChromeCircle(tokens: tokens)
                        }
                    }
                }
        } else {
            // 宽屏由侧栏承载设备入口，工作区内容列继续隐藏空导航栏，避免多出一条空白顶栏。
            workspaceBrowser(tokens: tokens)
                .accessibilityIdentifier("workspace.browser")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .navigationBar)
        }
    }

    /// 目录操作固定在滚动区外，用文件夹区别于下方的新建会话。
    private func addWorkspaceChip(tokens: ThemeTokens) -> some View {
        Button {
            presentOpenWorkspaceSheet()
        } label: {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(tokens.conversationSecondaryText)
                .frame(
                    width: WorkspaceStripLayout.chipHeight,
                    height: WorkspaceStripLayout.chipHeight
                )
                .contentShape(Capsule())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.open_directory"))
        .accessibilityIdentifier("workspace.toolbar.openDirectory")
    }

    @ViewBuilder
    private func workspaceBrowser(tokens: ThemeTokens) -> some View {
        if appStore.hasNoConfiguredHost {
            UnpairedHostEmptyStateView(
                context: .workspaces,
                bottomContentMargin: suggestionsBottomContentMargin,
                onConnectComputer: onConnectComputer ?? manageConnections
            )
        } else if sessionStore.sidebarProjects.isEmpty {
            if sessionStore.isEstablishingConnection {
                // 首次连接这台电脑期间，catalog/open 的失败只是本轮尝试的结果；此时展示
                // "无法加载工作区" 会把仍在建立的连接说成结论。预热窗口结束后再落回原有空态。
                workspaceConnectingState(tokens: tokens)
            } else if catalogLoadState == .loading {
                workspaceLoadingState(tokens: tokens)
            } else if showsWorkspaceSuggestions {
                ScrollView {
                    WorkspaceSuggestionsView(
                        projects: sessionStore.projects,
                        onOpen: openSuggestedWorkspace,
                        onBrowseOther: presentOpenWorkspaceSheet
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 24)
                }
                .contentMargins(.bottom, suggestionsBottomContentMargin, for: .scrollContent)
                .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
                .workbenchClearBottomScrollEdge()
            } else {
                workspaceEmptyState(tokens: tokens)
            }
        } else {
            VStack(spacing: 0) {
                workspaceStrip(tokens: tokens)

                // 原来这里是一条硬分割线。控件带与内容之间的边界改由 scroll edge effect 表达，
                // 选中工作区的分支、Git 状态和活跃时间收进一行状态摘要。
                projectPager()
            }
            .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
        }
    }

    /// 每个工作区一页，横向分页切换。用 ScrollView 的分页行为而不是 TabView：
    /// `scrollPosition(id:)` 是连续绑定，胶囊行能跟着滑动过程走；TabView 的 selection
    /// 要等落定才更新，滑到一半上方胶囊不动、松手才跳，正好丢掉跟手感。
    /// 分页物理特性（跟手、速度投射、可中断反向）由系统提供，不自己写 DragGesture。
    private func projectPager() -> some View {
        ScrollViewReader { proxy in
            projectPagerScrollView()
                .onAppear {
                    // 宽屏会话详情返回、切换布局容器时分页会整个重建：`scrollPosition(id:)` 不会把
                    // 首帧之前已有的选择应用到 LazyHStack，正文会停在第一页而胶囊仍标着原工作区
                    // （#501）。若本实例已定位过同一 (hostScope, targetID)，切 Tab 返回跳过重复异步 scrollTo。
                    let hostScope = appStore.activeHostScope
                    guard let targetID = effectiveSelectedWorkspaceID,
                          tabReenterCoordinator.shouldPositionPager(hostScope: hostScope, workspaceID: targetID) else {
                        return
                    }
                    DispatchQueue.main.async {
                        guard appStore.activeHostScope == hostScope,
                              let currentTargetID = effectiveSelectedWorkspaceID else { return }
                        proxy.scrollTo(currentTargetID, anchor: .center)
                    }
                }
        }
    }

    private func projectPagerScrollView() -> some View {
        let projectCount = sessionStore.sidebarProjects.count

        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 0) {
                ForEach(sessionStore.sidebarProjects) { project in
                    // 状态行下沉进详情视图，与会话列表共用同一组内边距并紧贴列表：
                    // 它描述的是“这个列表属于哪个工作区”，悬在胶囊行下方会读成孤立的元数据。
                    workspaceDetail(
                        project: project,
                        showsStatusLine: sessionStore.isWorkspaceUnavailable(project.id)
                    )
                    .refreshable {
                        await refreshWorkspaceContent(projectID: project.id)
                    }
                    .containerRelativeFrame(.horizontal)
                    // D1 方案 B：去掉整页 scrollTransition 的缩放与组透明度衰减，
                    // 采用纯原生平推分页，避免整屏离屏合成与纹理带宽开销。
                    .id(project.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        // 直接绑定唯一的选择来源：点胶囊会滚动分页，滑动分页会回写胶囊选中态。
        .scrollPosition(id: $selectedWorkspaceID, anchor: .center)
        .onScrollGeometryChange(for: CGFloat?.self) { geometry in
            WorkspacePagerTransition.pagePosition(
                contentOffsetX: geometry.contentOffset.x,
                leadingInset: geometry.contentInsets.leading,
                viewportWidth: geometry.containerSize.width,
                pageCount: projectCount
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
                onTargetCommit: { gatedFetchWorkspaceID = $0 },
                onPrefetchCommit: { gatedPrefetchWorkspaceID = $0 }
            )
            switch phase {
            case .tracking, .interacting, .decelerating:
                if !pagerSelectionIsUserDriven {
                    MimiHaptics.prepare(.snap)
                }
                pagerSelectionIsUserDriven = true
                sessionStore.setWorkspaceHorizontalScrollActive(true)
            case .idle:
                pagerSelectionIsUserDriven = false
                sessionStore.setWorkspaceHorizontalScrollActive(false)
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

    private func workspaceLoadingState(tokens: ThemeTokens) -> some View {
        // 与连接过渡同一块版面：正文正中一处表达，顶部胶囊行的设备入口不再叠转圈。
        workspaceWaitingPage(tokens: tokens) {
            ConnectionWarmUpView(
                headline: L10n.text("ui.loading_workspace"),
                message: L10n.text("ui.reading_the_workspace_list_from_this_mac")
            )
        }
        .accessibilityIdentifier("workspace.loadingState")
    }

    /// 与加载态同构：顶部保留工作区胶囊行的位置，正文换成连接过渡，
    /// 目录真正到手时替换的是同一块版面。
    private func workspaceConnectingState(tokens: ThemeTokens) -> some View {
        workspaceWaitingPage(tokens: tokens) {
            ConnectionWarmUpView(
                message: L10n.text("ui.workspaces_on_this_mac_appear_as_soon_as")
            )
        }
        .accessibilityIdentifier("workspace.connectingState")
    }

    /// 等待态的整页骨架：胶囊行照常在顶部，加载圆环铺在整页之上。
    ///
    /// 圆环对准的是整页正中（含胶囊行），而不是胶囊行下方剩余区域的正中——
    /// 会话页的居中范围同样包含顶部搜索框，两页的圆环因此落在同一点，切 Tab 时不跳。
    private func workspaceWaitingPage(
        tokens: ThemeTokens,
        @ViewBuilder indicator: () -> some View
    ) -> some View {
        VStack(spacing: 0) {
            workspaceStrip(tokens: tokens)

            Divider()
                .overlay(tokens.border.opacity(0.7))

            Spacer(minLength: 0)
        }
        .overlay {
            indicator()
        }
        .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
    }

    private func workspaceEmptyState(tokens: ThemeTokens) -> some View {
        let isFailure: Bool
        if case .failed = catalogLoadState {
            isFailure = true
        } else {
            isFailure = false
        }
        let tint = isFailure ? tokens.warning : tokens.accentText
        let actionTitle = isFailure ? L10n.text("ui.reload") : L10n.text("ui.open_directory")
        let actionSymbol = isFailure ? "arrow.clockwise" : "folder.badge.plus"
        let actionShape = RoundedRectangle(
            cornerRadius: dynamicTypeSize.isAccessibilitySize ? 12 : 22,
            style: .continuous
        )
        let cardContent = VStack(spacing: 18) {
            Image(systemName: emptyWorkspaceSymbol)
                .font(themeStore.uiFont(size: 28, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
                .frame(width: 64, height: 64)
                .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .accessibilityHidden(true)

            VStack(spacing: 7) {
                Text(emptyWorkspaceTitle)
                    .font(themeStore.uiFont(size: emptyTitleSize, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)

                Text(emptyWorkspaceMessage)
                    .font(themeStore.uiFont(size: emptyActionSize))
                    .foregroundStyle(tokens.secondaryText)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                if isFailure {
                    Task { await refreshCatalog(force: true) }
                } else {
                    presentOpenWorkspaceSheet()
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Image(systemName: actionSymbol)
                            .accessibilityHidden(true)
                        Text(actionTitle)
                            .fixedSize(horizontal: true, vertical: true)
                    }
                    VStack(spacing: 4) {
                        Image(systemName: actionSymbol)
                            .accessibilityHidden(true)
                        Text(actionTitle)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(themeStore.uiFont(size: emptyActionSize, weight: .semibold))
                .foregroundStyle(tokens.primaryActionForeground)
                .padding(.horizontal, 20)
                .padding(.vertical, 11)
                .frame(minWidth: 44, minHeight: 44)
                .frame(maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil)
                .background(tokens.primaryAction, in: actionShape)
                .contentShape(Rectangle())
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .accessibilityIdentifier("workspace.emptyAction")
        }
        .frame(maxWidth: 420)
        .padding(.horizontal, 32)
        .padding(.vertical, 36)

        return ViewThatFits(in: .vertical) {
            VStack(spacing: 0) {
                Spacer(minLength: 40)
                cardContent
                Spacer(minLength: 40)
            }
            .padding(.bottom, suggestionsBottomContentMargin)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            ScrollView {
                cardContent
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, suggestionsBottomContentMargin)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.emptyState")
    }

    private var workspaceStripTarget: WorkspaceStripPositioning.Target? {
        effectiveSelectedWorkspaceID.map {
            WorkspaceStripPositioning.Target(hostScope: appStore.activeHostScope, workspaceID: $0)
        }
    }

    private func workspaceStrip(tokens: ThemeTokens) -> some View {
        HStack(spacing: hasCompactTabBar ? WorkspaceStripLayout.compactControlSpacing : 8) {
            if !usesTabletTopBarHostSwitcher, let manageConnections {
                // iPhone 保留原有工作区布局：设备入口与工作区文件夹胶囊共用这一行。
                HostSwitcherMenu(
                    presentation: .toolbar,
                    suppressesProgressBadge: showsInPlaceConnectionProgress,
                    manageConnections: manageConnections
                )
                .workbenchChromeCircle(tokens: tokens)
            }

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
                        restingNameDisclosure: WorkspaceStripLayout.restingNameDisclosure(
                            viewportWidth: workspaceStripViewportWidth,
                            projectCount: sessionStore.sidebarProjects.count
                        )
                    )
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width > 0, workspaceStripViewportWidth != width else { return }
                    workspaceStripViewportWidth = width
                    pagerTransitionState.update(
                        restingNameDisclosure: WorkspaceStripLayout.restingNameDisclosure(
                            viewportWidth: width,
                            projectCount: sessionStore.sidebarProjects.count
                        )
                    )
                }
                .onChange(of: selectedWorkspaceID) { previousID, selectedID in
                    handleWorkspaceSelectionHaptic(previousID: previousID, selectedID: selectedID)
                    guard let selectedID else { return }
                    // 首次恢复选择直接定位，避免页面刚出现就自行滑动；后续切换与正文分页
                    // 共用同一个临界阻尼 token，快速反向点击或连续横滑时顶栏实时跟手联动。
                    withAnimation(previousID == nil ? nil : workspaceSelectionAnimation) {
                        proxy.scrollTo(selectedID, anchor: .center)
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
        .padding(.leading, stripContentPadding)
        .padding(.trailing, hasCompactTabBar ? WorkbenchPageLayout.compactPadding : stripContentPadding)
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

    private func compactProjectNameLimit(count: Int) -> CGFloat? {
        guard hasCompactTabBar else { return nil }
        return WorkspaceStripLayout.compactNameWidthLimit(
            projectCount: count,
            viewportWidth: workspaceStripViewportWidth,
            contentWidth: stripLayoutWidth - stripContentPadding - WorkbenchPageLayout.compactPadding,
            showsHostSwitcher: showsHostSwitcherInStrip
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
        let nameWidthLimit = compactProjectNameLimit(count: projects.count)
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
                if (catalogLoadState == .loading || sessionStore.isEstablishingConnection)
                    && projects.isEmpty {
                    ForEach(0..<4, id: \.self) { index in
                        let placeholderID = "loading-\(index)"
                        let placeholderIcon: WorkspaceProjectIconContent = iconStyle.usesCharacters
                            ? .character(
                                appearanceStore.character(
                                    style: iconStyle,
                                    profileID: profileID,
                                    projectID: placeholderID
                                )
                            )
                            : .emoji(
                                appearanceStore.emoji(
                                    profileID: profileID,
                                    projectID: placeholderID
                                )
                            )
                        WorkspaceProjectChip(
                            project: AgentProject(
                                id: placeholderID,
                                name: L10n.text("ui.loading_workspace"),
                                path: "/Users/you/code/project"
                            ),
                            profileID: profileID,
                            appearanceStore: appearanceStore,
                            iconStyle: iconStyle,
                            displayedIcon: placeholderIcon,
                            allProjectIDs: [],
                            isUnavailable: false,
                            isSelected: index == 0,
                            restingNameDisclosure: restingNameDisclosure,
                            transitionSlot: nil,
                            allowsCustomization: false,
                            tokens: tokens,
                            action: {},
                            onOpenGitChanges: {},
                            onConfirmRemove: {}
                        )
                        .redacted(reason: .placeholder)
                    }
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
                            isSelected: activeSelectedID == project.id,
                            restingNameDisclosure: restingNameDisclosure,
                            nameWidthLimit: nameWidthLimit,
                            transitionSlot: pagerTransitionState.slot(for: projectIndex),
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
        .padding(.vertical, 8)
    }

    /// 项目切换属于高频状态变化，使用无回弹、可重定向的统一 spring。
    /// Reduce Motion 下禁用空间动画，保留明确的静态选中态。
    private var workspaceSelectionAnimation: Animation? {
        let motion = MimiMotion.stateTransition.resolve(reduceMotion: reduceMotion)
        return motion.allowsSpatialMotion ? motion.animation : nil
    }
    private func selectWorkspace(_ project: AgentProject) {
        selectWorkspace(id: project.id, providesHaptic: true)
    }
    private func selectWorkspace(id: String, providesHaptic: Bool = false) {
        guard selectedWorkspaceID != id else { return }
        // 硬规则：点胶囊或显式打开目录切换必须立刻请求，不等防抖。
        swipeFetchGateController.markExplicitTap(workspaceID: id)
        if providesHaptic {
            dragSignpostTracker.markExplicitTap(id: id)
            pendingHapticWorkspaceID = id
            suppressedHapticWorkspaceID = nil
            MimiHaptics.prepare(.snap)
        } else {
            pendingHapticWorkspaceID = nil
            suppressedHapticWorkspaceID = id
        }
        withAnimation(workspaceSelectionAnimation) {
            selectedWorkspaceID = id
        }
    }
    private func handleWorkspaceSelectionHaptic(previousID: String?, selectedID: String?) {
        let shouldFire = WorkspaceSelectionHapticPolicy.shouldFire(
            previousID: previousID,
            selectedID: selectedID,
            isExplicitSelection: pendingHapticWorkspaceID == selectedID,
            isUserPaging: pagerSelectionIsUserDriven,
            isSuppressed: suppressedHapticWorkspaceID == selectedID
        )
        pendingHapticWorkspaceID = nil
        suppressedHapticWorkspaceID = nil
        if shouldFire {
            MimiHaptics.fire(.snap)
        }
    }
    /// 目录恢复和数据同步不代表用户发起了导航；禁止隐式动画，避免首次进入工作区自行滑动。
    private func restoreWorkspaceSelection(_ id: String?) {
        guard selectedWorkspaceID != id else { return }
        swipeFetchGateController.markRestore(workspaceID: id)
        pendingHapticWorkspaceID = nil
        suppressedHapticWorkspaceID = id
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            selectedWorkspaceID = id
        }
    }

    @ViewBuilder
    private func workspaceDetail(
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
            let cachedPageState = runtimeSessionPagesByKey[presentationKey]
            // Store 已有首屏时先按当前 Runtime 投影，避免进入工作区或切换筛选后先退回骨架屏；
            // authoritative 请求仍会在后台刷新，并在返回后接管独立 cursor 与 hasMore。
            let (storedRuntimeSessions, loadedSessions): ([AgentSession], [AgentSession]) = {
                let token = WorkspaceSwipeSignpost.beginDetailProjection(workspaceID: project.id, mode: .single)
                let stored = sessionStore.directoryScopedSessions(workspaceID: project.id, runtimeProvider: presentationKey.runtimeProvider)
                let loaded = cachedPageState?.reconciledSessions(with: stored) ?? stored
                WorkspaceSwipeSignpost.endDetailProjection(token, rawCount: stored.count, visibleCount: loaded.count)
                return (stored, loaded)
            }()
            let loadState = sessionLoadState(for: presentationKey)
            let visibleLimit = workspaceSessionVisibleLimit(for: presentationKey)
            WorkspaceDetailView(
                statusLine: WorkspaceUnavailableStatusLine(isUnavailable: showsStatusLine),
                showsStatusLine: showsStatusLine,
                // 胶囊行已经承载筛选器时，详情页不再自己画一条筛选行。
                showsInlineRuntimePicker: usesInlineRuntimePicker,
                // Store 保留全部已取回 root 作为预取缓冲；工作区详情按 20 条窗口逐步展开，
                // 不能让一次超采样把首屏从 20 条直接放大到 50 条。
                recentSessions: WorkspaceSessionPresentation.visibleSessions(
                    loadedSessions,
                    limit: visibleLimit
                ),
                unreadHistorySessionIDs: sessionStore.unreadHistorySessionIDs,
                sessionLoadState: loadState,
                hasInitialSessionContent: cachedPageState?.hasLoadedFirstPage == true || !storedRuntimeSessions.isEmpty,
                canLoadMoreSessions: WorkspaceSessionPresentation.canLoadMore(
                    loadedCount: loadedSessions.count,
                    visibleLimit: visibleLimit,
                    remoteHasMore: cachedPageState?.hasMore == true
                ),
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

    private func presentOpenWorkspaceSheet() {
        openWorkspacePresenter.present()
    }

    private var suggestionsBottomContentMargin: CGFloat {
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

    /// 一个工作区都没打开、但电脑端已经给出候选项目时，空态直接列出它们（#554）。
    /// 目录加载失败时仍走原有的错误空态和「重新加载」。
    private var showsWorkspaceSuggestions: Bool {
        if case .failed = catalogLoadState { return false }
        return !sessionStore.projects.isEmpty
    }

    private func openSuggestedWorkspace(_ project: AgentProject) async -> WorkspaceOpenOutcome {
        let outcome = await sessionStore.openWorkspaceOutcome(path: project.path)
        if case .opened(let workspaceID) = outcome {
            // 与「打开文件夹」Sheet 成功后的处理一致：显式切到新工作区。
            selectWorkspace(id: workspaceID)
        }
        return outcome
    }

    private var emptyWorkspaceTitle: String {
        if case .failed = catalogLoadState { return L10n.text("ui.unable_to_load_workspace") }
        return L10n.text("ui.no_workspace_yet")
    }

    private var emptyWorkspaceSymbol: String {
        if case .failed = catalogLoadState { return "exclamationmark.triangle" }
        return "folder.badge.plus"
    }

    private var emptyWorkspaceMessage: String {
        if case .failed(let message) = catalogLoadState { return message }
        return L10n.text("ui.once_the_directory_is_open_you_can_browse")
    }

    /// 当前有效选中工作区；首帧 `selectedWorkspaceID` 尚未由 `synchronizeSelection()` 写入时
    /// 按同一恢复优先级回落到有效目录项，确保首次进入工作区首帧即展开对应胶囊。
    private var effectiveSelectedWorkspaceID: String? {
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
        guard let targetID = gatedPrefetchWorkspaceID,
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
             browseScope.id,
             enabledRuntimesRawValue,
             gatedPrefetchWorkspaceID ?? ""]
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
                        excludingListableSessionIDs: Set(pageState.sessions.map(\.id))
                    )
                }
                pageState.append(page)
                runtimeSessionPagesByKey[presentationKey] = pageState
                sessionLoadStates[presentationKey] = .loaded
            } catch {
                guard !isCancellationError(error) else { return }
                sessionLoadStates[presentationKey] = .failed(UserFacingError(error).message)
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

    private func refreshCatalog(force: Bool = false) async {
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

    private func refreshWorkspaceContent(projectID: String) async {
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
            let page = try await WorkspaceSwipeSignpost.$rpcContext.withValue(rpcContext) {
                try await sessionStore.workspaceRuntimeSessionsPage(
                    projectID: project.id,
                    runtimeProvider: presentationKey.runtimeProvider,
                    cursor: nil,
                    limit: SessionStore.initialSessionPageLimit,
                    restartFromFirst: restartFromFirst
                )
            }
            guard sessionLoadInvocationTokens.isCurrent(invocationID, for: presentationKey) else {
                logicalOutcome = .superseded
                return
            }
            guard !Task.isCancelled,
                  appStore.activeHostScope == presentationKey.hostScope,
                  sessionStore.sidebarProjects.contains(where: {
                      $0.id == project.id && $0.path == presentationKey.workspacePath
                  })
            else {
                sessionLoadStates[presentationKey] = fallbackSessionLoadState(for: presentationKey)
                logicalOutcome = .cancelled
                return
            }
            var nextState = WorkspaceRuntimeSessionPageState()
            nextState.replace(
                with: page,
                canonicalSessionIDsBeforeLoad: canonicalSessionIDsBeforeLoad
            )
            runtimeSessionPagesByKey[presentationKey] = nextState
            workspaceSessionVisibleLimitByKey[presentationKey] = SessionStore.initialSessionPageLimit
            sessionLoadStates[presentationKey] = .loaded
            logicalOutcome = .ok
        } catch {
            guard sessionLoadInvocationTokens.isCurrent(invocationID, for: presentationKey) else {
                logicalOutcome = .superseded
                return
            }
            switch workspaceSessionLoadFailureDisposition(error) {
            case .cancelled:
                sessionLoadStates[presentationKey] = fallbackSessionLoadState(for: presentationKey)
                logicalOutcome = .cancelled
            case .failed(let message):
                sessionLoadStates[presentationKey] = .failed(message)
                logicalOutcome = .failed
            }
        }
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
        sessionLoadStates[key] ?? fallbackSessionLoadState(for: key)
    }

    private func fallbackSessionLoadState(for key: WorkspaceSessionPresentationKey) -> WorkspaceSessionLoadState {
        runtimeSessionPagesByKey[key]?.hasLoadedFirstPage == true ? .loaded : .idle
    }
}
