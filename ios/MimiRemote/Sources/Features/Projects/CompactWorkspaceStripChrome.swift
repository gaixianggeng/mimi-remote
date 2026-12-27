import SwiftUI

extension EnvironmentValues {
    /// 标识视图正嵌入在紧凑单画布容器内（方案 B：彻底 1 层顶部项目条 + 底部三段浮栏）。
    /// - `WorkspaceDetailView` 据此隐藏旧版两行目录作用域提示与旧右下角浮起 `+` 按钮；
    /// - `WorkspaceRuntimePopoverPicker` 据此将 `.all` 显示为「全部助手」避免与顶部「全部」重名；
    /// - `SessionListView` 据此隐藏旧顶部搜索条、旧右下角 `+` 按钮、关闭行尾滑动并始终隐藏系统导航栏。
    @Entry var compactSingleCanvasEmbedded = false

    /// 紧凑单画布停留在项目页时冻结第 0 页保活中的全库 `SessionListView` 渲染边界，
    /// 横滑或点回「全部」时零重载并保留原滚动位置。
    @Entry var sessionListRenderCovered = false

    /// 紧凑单画布在项目页激活全局搜索时，临时让第 0 页全库层忽略全库保存的筛选条件，
    /// 清空搜索词返回原项目页后无损保留原筛选。
    @Entry var compactSearchOverridesAllWorkspaces = false
}

/// 紧凑单画布项目条、第 0 页「全部」统一分页与全局搜索的纯规则集合，方便单测直接覆盖所有状态组合。
enum CompactSingleCanvasPolicy {
    /// 紧凑单画布横向分页第 0 页「全部」稳定哨兵 ID（绝不传给工作区 RPC、预取、Git 探测或浏览选择盒）。
    static let allPageID = "__compact_all__"
    /// 已配对但 `sidebarProjects.isEmpty` 时第 1 页空工作区兜底哨兵 ID。
    static let emptyWorkspacePageID = "__compact_empty_workspace__"

    /// 与底部三段浮栏对齐的左右外边距，为左侧固定「全部」与右侧固定「打开目录」留足中间项目滚动空间。
    static let stripHorizontalPadding: CGFloat = SessionListTopChromeLayout.phoneHeaderHorizontalPadding
    static let dividerHeight: CGFloat = 20
    static let trailingFadeWidth: CGFloat = 12
    static let attentionDotSize: CGFloat = 6

    struct LayerState: Equatable {
        let isAllLayerVisible: Bool
        let isAllLayerFrozen: Bool
        let isProjectLayerVisible: Bool
        let isProjectLayerFrozen: Bool
        let overridesAllOverlayFilters: Bool

        init(
            isAllLayerVisible: Bool,
            isAllLayerFrozen: Bool,
            isProjectLayerVisible: Bool,
            isProjectLayerFrozen: Bool,
            overridesAllOverlayFilters: Bool = false
        ) {
            self.isAllLayerVisible = isAllLayerVisible
            self.isAllLayerFrozen = isAllLayerFrozen
            self.isProjectLayerVisible = isProjectLayerVisible
            self.isProjectLayerFrozen = isProjectLayerFrozen
            self.overridesAllOverlayFilters = overridesAllOverlayFilters
        }
    }

    static func isAllPageID(_ id: String?) -> Bool {
        id == allPageID
    }

    static func isSentinelPageID(_ id: String?) -> Bool {
        id == allPageID || id == emptyWorkspacePageID
    }

    /// 过滤哨兵 ID，确保仅真实项目 ID 进入 `browseSelection`、`swipeFetchGateController` 与桥接盒。
    static func projectID(fromPagerSelection id: String?) -> String? {
        guard let id, !isSentinelPageID(id) else { return nil }
        return id
    }

    /// 紧凑态把「全部」排在第 0 页，真实项目顺移至 `1...N`；宽屏非紧凑态维持 `0...(N-1)`。
    static func pageIndex(forProjectIndex index: Int, includesAllPage: Bool) -> Int {
        includesAllPage ? index + 1 : index
    }

    static func totalPageCount(
        projectCount: Int,
        includesAllPage: Bool,
        includesEmptyWorkspaceFallbackPage: Bool = false
    ) -> Int {
        let contentCount = projectCount > 0
            ? projectCount
            : (includesEmptyWorkspaceFallbackPage ? 1 : 0)
        return includesAllPage ? contentCount + 1 : contentCount
    }

    /// 无已配对电脑时隐藏项目条，正文回落到 `UnpairedHostEmptyStateView`。
    static func showsProjectStrip(
        isCompactSingleCanvas: Bool,
        hasNoConfiguredHost: Bool
    ) -> Bool {
        _ = isCompactSingleCanvas
        return !hasNoConfiguredHost
    }

    /// 仅当停留在项目画布（且未处于全局搜索覆盖态）且其他工作区存在待处理会话时，在固定「全部」胶囊亮轻量警告微点。
    static func showsAllChipAttentionDot(
        mode: CompactCanvasMode,
        hasCrossProjectAttention: Bool,
        isGlobalSearchOverrideActive: Bool = false
    ) -> Bool {
        mode == .workspace && !isGlobalSearchOverrideActive && hasCrossProjectAttention
    }

    /// 单项目页在紧凑单画布下由顶部固定「全部」承担一键直达，隐藏两行目录作用域提示；宽屏 iPad 保持原样。
    static func showsDirectoryScopeRow(
        isCodexSingleRuntime: Bool,
        hasOpenAllSessionsAction: Bool,
        isCompactSingleCanvasEmbedded: Bool
    ) -> Bool {
        isCodexSingleRuntime && hasOpenAllSessionsAction && !isCompactSingleCanvasEmbedded
    }

    /// 仅当紧凑导航顶部压入会话详情时才冻结外层整块画布；
    /// 停留在 `.all` 态时仅由 `WorkspaceRootView` 冻结项目页，避免误将第 0 页「全部」列表自身冻结。
    static func isOuterCanvasCovered(
        usesCompactNavigation: Bool,
        visibleSessionID: SessionID?
    ) -> Bool {
        usesCompactNavigation && visibleSessionID != nil
    }

    /// 紧凑单画布无电脑空态按当前画布模式保留语义与既有无障碍标识。
    static func unpairedEmptyStateContext(
        compactCanvasMode: CompactCanvasMode?
    ) -> UnpairedHostEmptyStateContext {
        compactCanvasMode == .all ? .sessions : .workspaces
    }

    /// 紧凑单画布分页中第 0 页「全部」与项目页的可见/冻结态：
    /// - 在 `.all` 模式或从项目页激活极简全局搜索（`isGlobalSearchOverrideActive`）时，第 0 页处于激活未冻结态；
    /// - 当用户从项目 1 向右拖入第 0 页（`isAllPagePeeking == true`）时立即提前解冻第 0 页避免拖出空白/旧快照；
    /// - 其余时间停在项目 1..N 时第 0 页经 `SessionListRenderBoundary` 彻底冻结。
    static func layerState(
        mode: CompactCanvasMode,
        hasAllSessionsOverlay: Bool,
        isSessionSearchActive: Bool = false,
        isAllPagePeeking: Bool = false
    ) -> LayerState {
        let overridesAllOverlayFilters = mode == .workspace && isSessionSearchActive && hasAllSessionsOverlay
        let isAllActive = (mode == .all || overridesAllOverlayFilters) && hasAllSessionsOverlay
        let isAllFrozen = !(isAllActive || (hasAllSessionsOverlay && isAllPagePeeking))
        return LayerState(
            isAllLayerVisible: isAllActive,
            isAllLayerFrozen: isAllFrozen,
            isProjectLayerVisible: !isAllActive,
            isProjectLayerFrozen: isAllActive,
            overridesAllOverlayFilters: overridesAllOverlayFilters
        )
    }
}

/// 紧凑单画布顶部胶囊条第 0 位的「全部」芯片：
/// - 与 `WorkspaceProjectChip` 共用完全一致的 44pt 胶囊结构、28pt MeeGo 图标底板、1:1 名称展开/收起曲线与玻璃材质；
/// - 停留在单项目且存在跨项目待处理会话时在图标右上角叠加轻量警告微点，无论展开或收起成圆形都清晰可见。
struct CompactWorkspaceAllChip: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let isSelected: Bool
    let showsAttentionDot: Bool
    var restingNameDisclosure: CGFloat = 0
    var transitionSlot: WorkspaceChipTransitionSlot? = nil
    let tokens: ThemeTokens
    let action: () -> Void

    @State private var measuredNameWidth: CGFloat = 0

    var body: some View {
        let progress = WorkspaceProjectChipPresentation.resolvedSelectionProgress(
            reduceMotion: reduceMotion,
            slotProgress: transitionSlot?.selectionProgress,
            isSelected: isSelected
        )
        let resolvedNameWidth = WorkspaceProjectChipPresentation.resolvedNameWidth(
            measuredNameWidth: measuredNameWidth,
            restingNameDisclosure: restingNameDisclosure,
            selectionProgress: progress
        )
        let restingNameOpacity = min(1, restingNameDisclosure * 1.6)
        let nameOpacity = restingNameOpacity + (1 - restingNameOpacity) * progress
        let surfaceMode = WorkspaceStripChipChromePolicy.surfaceMode(selectionProgress: progress)
        let title = L10n.text("ui.workspace_runtime_all")

        Button(action: action) {
            HStack(spacing: 0) {
                iconTile

                Text(title)
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(
                        tokens.secondaryText.mix(
                            with: tokens.primaryText,
                            by: Double(progress)
                        )
                    )
                    .lineLimit(1)
                    .padding(.leading, 8)
                    .fixedSize()
                    .frame(width: resolvedNameWidth, alignment: .leading)
                    .clipped()
                    .opacity(Double(nameOpacity))
                    .background {
                        Text(title)
                            .font(themeStore.uiFont(.subheadline, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.leading, 8)
                            .hidden()
                            .onGeometryChange(for: CGFloat.self) { proxy in
                                proxy.size.width
                            } action: { width in
                                guard width > 0, measuredNameWidth != width else { return }
                                measuredNameWidth = width
                            }
                    }
            }
            .padding(.horizontal, 8 + 4 * progress)
            .frame(height: WorkspaceStripLayout.chipHeight)
            .contentShape(Capsule())
            .modifier(
                WorkspaceProjectChipSurfaceModifier(
                    surfaceMode: surfaceMode,
                    tintLevel: Double(progress),
                    tokens: tokens
                )
            )
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(title)
        .accessibilityValue(showsAttentionDot ? L10n.text("ui.needs_you") : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("workspace.strip.all")
    }

    private var iconTile: some View {
        Image(systemName: "square.grid.2x2.fill")
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(tokens.accent)
            .frame(
                width: WorkspaceStripLayout.chipIconSize,
                height: WorkspaceStripLayout.chipIconSize
            )
            .background(
                tokens.accent.opacity(colorScheme == .dark ? 0.24 : 0.14),
                in: WorkspaceIconMeeGoShape()
            )
            .overlay {
                WorkspaceIconMeeGoShape()
                    .stroke(
                        tokens.border.opacity(colorScheme == .dark ? 0.72 : 0.42),
                        lineWidth: 0.75
                    )
            }
            .overlay(alignment: .topTrailing) {
                if showsAttentionDot {
                    Circle()
                        .fill(tokens.warning)
                        .frame(
                            width: CompactSingleCanvasPolicy.attentionDotSize,
                            height: CompactSingleCanvasPolicy.attentionDotSize
                        )
                        .overlay {
                            Circle()
                                .stroke(tokens.workbenchCanvasBackground, lineWidth: 1.25)
                        }
                        .offset(x: 3, y: -3)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityHidden(true)
    }
}

/// 紧凑单画布顶部「全部」芯片宿主：直接根据当前实时 `currentWorkspaceID` 与 `sessionStore.sessions`
/// 计算跨项目待处理红点，避免依赖外层非发布 `WorkspaceBrowseSelectionBox` 导致横滑切页后红点滞后。
struct CompactWorkspaceAllChipHost: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore

    let mode: CompactCanvasMode
    let isSelected: Bool
    let isGlobalSearchOverrideActive: Bool
    let currentWorkspaceID: String?
    let explicitHasCrossProjectAttention: Bool?
    var restingNameDisclosure: CGFloat = 0
    var transitionSlot: WorkspaceChipTransitionSlot? = nil
    let tokens: ThemeTokens
    let action: () -> Void

    private var hasCrossProjectAttention: Bool {
        if let explicitHasCrossProjectAttention {
            return explicitHasCrossProjectAttention
        }
        return CompactCrossProjectAttentionPolicy.hasCrossProjectAttention(
            mode: mode,
            hasNoConfiguredHost: appStore.hasNoConfiguredHost,
            currentWorkspaceID: currentWorkspaceID,
            sessions: sessionStore.sessions,
            isListable: sessionStore.isListableSession(_:),
            now: sessionStore.sessionListNow(),
            members: appStore.memberIndex.groups
        )
    }

    var body: some View {
        CompactWorkspaceAllChip(
            isSelected: isSelected,
            showsAttentionDot: CompactSingleCanvasPolicy.showsAllChipAttentionDot(
                mode: mode,
                hasCrossProjectAttention: hasCrossProjectAttention,
                isGlobalSearchOverrideActive: isGlobalSearchOverrideActive
            ),
            restingNameDisclosure: restingNameDisclosure,
            transitionSlot: transitionSlot,
            tokens: tokens,
            action: action
        )
    }
}

/// 横向滚动项目胶囊末端的柔和渐隐，提示右侧还有可滚项目且不与固定「打开目录」按钮硬切。
struct CompactWorkspaceStripTrailingFadeModifier: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.mask {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(
                        colors: [.black, .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: CompactSingleCanvasPolicy.trailingFadeWidth)
                }
            }
        } else {
            content
        }
    }
}

/// 紧凑单画布横向分页第 0 页（「全部」）宿主容器：
/// - 直接挂载在 `projectPagerScrollView()` `LazyHStack` 的第 0 页，与项目页共享同一纯 SwiftUI 横滑与点胶囊物理动画；
/// - 独立订阅 `CompactAllPageVisibilitySlot`（仅进出视口边界时单次翻转），项目 1..N 横滑期间零失效、完全冻结；
/// - 嵌入态已取消行右滑快捷方式（操作统一收拢在长按预览菜单），彻底去除 UIKit 手势仲裁；
/// - 用 `.accessibilityElement(children: .contain)` 隔离外层 `workspace.browser` 标识符透传。
struct CompactPagerAllPageHost: View {
    @Environment(\.workspaceSessionRowsCovered) private var externalRowsCovered

    let isAllActive: Bool
    let overridesAllOverlayFilters: Bool
    let visibilitySlot: CompactAllPageVisibilitySlot
    let content: () -> AnyView

    var body: some View {
        let isLive = isAllActive || visibilitySlot.isPeeking
        let isFrozen = externalRowsCovered || !isLive
        content()
            .environment(\.sessionListRenderCovered, isFrozen)
            .environment(\.compactSearchOverridesAllWorkspaces, overridesAllOverlayFilters)
            .environment(\.compactSingleCanvasEmbedded, true)
            .accessibilityElement(children: .contain)
            .accessibilityHidden(!isAllActive)
    }
}

/// 独立细粒度全局搜索激活观察者：仅在 `sessionStore.isSessionSearchActive` 布尔翻转时回调，
/// 避免把逐字变化的 `sessionSearchQuery` 引入 `WorkspaceRootView.body`。
struct CompactGlobalSearchActivationObserver: View {
    @EnvironmentObject private var sessionStore: SessionStore
    let onSearchActiveChange: (Bool) -> Void

    var body: some View {
        let isActive = sessionStore.isSessionSearchActive
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: isActive, initial: true) { _, nextActive in
                onSearchActiveChange(nextActive)
            }
    }
}

/// 独立细粒度桥接观察者：只订阅 `CompactSingleCanvasBridge` 的筛选与刷新字段，
/// 避免 `SessionListView.body` 订阅 `isSearchFocused` / `activeWorkspaceID` 导致高频无效重算。
struct CompactSessionListBridgeSyncView: View {
    let bridge: CompactSingleCanvasBridge
    @Binding var selectedStatus: SessionLibraryStatusFilter
    @Binding var selectedWorkspaceID: String
    let onRefreshRequested: () -> Void

    var body: some View {
        let statusRaw = bridge.statusFilterRawValue
        let workspaceID = bridge.workspaceFilterID
        let refreshToken = bridge.refreshRequestToken

        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: statusRaw, initial: true) { _, nextRaw in
                let resolved = SessionLibraryStatusFilter(rawValue: nextRaw) ?? .all
                if selectedStatus != resolved {
                    selectedStatus = resolved
                }
            }
            .onChange(of: workspaceID, initial: true) { _, nextWorkspaceID in
                if selectedWorkspaceID != nextWorkspaceID {
                    selectedWorkspaceID = nextWorkspaceID
                }
            }
            .onChange(of: refreshToken) { _, nextToken in
                guard nextToken != nil else { return }
                onRefreshRequested()
            }
    }
}

extension View {
    /// 紧凑单画布项目条已直接提供顶部画布背景与裁切边界；在 iOS 26+ 关掉 ScrollView 默认的顶部自动
    /// edge effect 避免首行助手筛选条被误加雾带或顶缘裁切，底部继续保持清晰供玻璃浮栏折射。
    @ViewBuilder
    func workbenchCompactSingleCanvasScrollEdges(isEmbedded: Bool) -> some View {
        if isEmbedded, #available(iOS 26.0, *) {
            scrollEdgeEffectHidden(true, for: [.top, .bottom])
        } else {
            workbenchClearBottomScrollEdge()
        }
    }
}

/// 候选目录滚动列表（未打开任何目录且电脑端返回候选项目时展示）。
struct WorkspaceSuggestionsScrollView: View {
    @Environment(\.compactSingleCanvasEmbedded) private var isCompactSingleCanvasEmbedded
    let projects: [AgentProject]
    let bottomContentMargin: CGFloat
    let tokens: ThemeTokens
    let onOpen: (AgentProject) async -> WorkspaceOpenOutcome
    let onBrowseOther: () -> Void

    var body: some View {
        ScrollView {
            WorkspaceSuggestionsView(
                projects: projects,
                onOpen: onOpen,
                onBrowseOther: onBrowseOther
            )
            .padding(.horizontal, 20)
            .padding(.top, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentMargins(.bottom, bottomContentMargin, for: .scrollContent)
        .background(
            tokens.workbenchCanvasBackground.ignoresSafeArea(
                edges: isCompactSingleCanvasEmbedded ? .bottom : .all
            )
        )
        .workbenchCompactSingleCanvasScrollEdges(isEmbedded: isCompactSingleCanvasEmbedded)
    }
}

/// 工作区空态 / 目录加载失败兜底卡片（紧凑单画布与宽屏共用）。
struct WorkspaceEmptyStateView: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .callout) private var emptyActionSize: CGFloat = 16
    @ScaledMetric(relativeTo: .title3) private var emptyTitleSize: CGFloat = 20

    let catalogLoadState: WorkspaceCatalogLoadState
    let bottomContentMargin: CGFloat
    let tokens: ThemeTokens
    let onReload: () -> Void
    let onOpenDirectory: () -> Void

    private var failureMessage: String? {
        if case .failed(let message) = catalogLoadState {
            return message
        }
        return nil
    }

    var body: some View {
        let isFailure = failureMessage != nil
        let tint = isFailure ? tokens.warning : tokens.accentText
        let title = isFailure ? L10n.text("ui.unable_to_load_workspace") : L10n.text("ui.no_workspace_yet")
        let symbol = isFailure ? "exclamationmark.triangle" : "folder.badge.plus"
        let message = failureMessage ?? L10n.text("ui.once_the_directory_is_open_you_can_browse")
        let actionTitle = isFailure ? L10n.text("ui.reload") : L10n.text("ui.open_directory")
        let actionSymbol = isFailure ? "arrow.clockwise" : "folder.badge.plus"
        let actionShape = RoundedRectangle(
            cornerRadius: dynamicTypeSize.isAccessibilitySize ? 12 : 22,
            style: .continuous
        )
        let cardContent = VStack(spacing: 18) {
            Image(systemName: symbol)
                .font(themeStore.uiFont(size: 28, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
                .frame(width: 64, height: 64)
                .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .accessibilityHidden(true)

            VStack(spacing: 7) {
                Text(title)
                    .font(themeStore.uiFont(size: emptyTitleSize, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)

                Text(message)
                    .font(themeStore.uiFont(size: emptyActionSize))
                    .foregroundStyle(tokens.secondaryText)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                if isFailure {
                    onReload()
                } else {
                    onOpenDirectory()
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
            .padding(.bottom, bottomContentMargin)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            ScrollView {
                cardContent
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, bottomContentMargin)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.emptyState")
    }
}

/// 紧凑单画布已配对但尚无已打开目录时的第 1 页空态链：
/// `isEstablishingConnection` → `loading` → `WorkspaceSuggestionsView` → `WorkspaceEmptyStateView`。
struct CompactEmptyWorkspaceFallbackView: View {
    let isEstablishingConnection: Bool
    let catalogLoadState: WorkspaceCatalogLoadState
    let showsWorkspaceSuggestions: Bool
    let suggestedProjects: [AgentProject]
    let bottomContentMargin: CGFloat
    let tokens: ThemeTokens
    let onOpenSuggested: (AgentProject) async -> WorkspaceOpenOutcome
    let onReload: () -> Void
    let onOpenDirectory: () -> Void

    var body: some View {
        if isEstablishingConnection {
            ConnectionWarmUpView(
                message: L10n.text("ui.workspaces_on_this_mac_appear_as_soon_as")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
            .accessibilityIdentifier("workspace.connectingState")
        } else if catalogLoadState == .loading {
            LoadingStateView(
                title: L10n.text("ui.loading_workspace"),
                message: L10n.text("ui.reading_the_workspace_list_from_this_mac"),
                indicator: .connection
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
            .accessibilityIdentifier("workspace.loadingState")
        } else if showsWorkspaceSuggestions {
            WorkspaceSuggestionsScrollView(
                projects: suggestedProjects,
                bottomContentMargin: bottomContentMargin,
                tokens: tokens,
                onOpen: onOpenSuggested,
                onBrowseOther: onOpenDirectory
            )
        } else {
            WorkspaceEmptyStateView(
                catalogLoadState: catalogLoadState,
                bottomContentMargin: bottomContentMargin,
                tokens: tokens,
                onReload: onReload,
                onOpenDirectory: onOpenDirectory
            )
        }
    }
}

/// 项目胶囊长按打开「Git 变更」时的独立 Sheet 目标与页面封装。
struct WorkspaceGitInspectionTarget: Identifiable {
    let id: String
    let name: String
    let path: String

    init(project: AgentProject) {
        id = project.id
        name = project.name
        path = project.path
    }
}

struct WorkspaceGitInspectionSheet: View {
    let target: WorkspaceGitInspectionTarget
    let onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            DiffPanelView(workspacePath: target.path)
                .navigationTitle(target.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.text("ui.complete"), action: onDismiss)
                    }
                }
        }
        .presentationDetents([.large])
    }
}

/// 顶栏目录打开按钮（固定在胶囊行右侧，不随项目列表滚动）。
struct WorkspaceAddDirectoryChip: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tokens: ThemeTokens
    let action: () -> Void

    var body: some View {
        Button(action: action) {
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
}

/// 目录加载或建立连接期间的顶部胶囊占位行。
struct WorkspaceStripPlaceholderChips: View {
    let profileID: String
    let appearanceStore: WorkspaceAppearanceStore
    let iconStyle: WorkspaceIconStyle
    let restingNameDisclosure: CGFloat
    let tokens: ThemeTokens

    var body: some View {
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
    }
}

/// 等待态保留顶部胶囊行。连接字标和加载圆环都与会话页居中范围对齐。
struct WorkspaceWaitingPageView<Header: View, Indicator: View>: View {
    let tokens: ThemeTokens
    @ViewBuilder let header: () -> Header
    @ViewBuilder let indicator: () -> Indicator

    var body: some View {
        VStack(spacing: 0) {
            header()

            Divider()
                .overlay(tokens.border.opacity(0.7))

            Spacer(minLength: 0)
        }
        .overlay {
            indicator()
        }
        .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
    }
}
