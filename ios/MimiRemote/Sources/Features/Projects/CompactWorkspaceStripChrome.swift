import SwiftUI

extension EnvironmentValues {
    /// 标识视图正嵌入在紧凑单画布容器内（方案 B：彻底 1 层顶部项目条 + 底部三段浮栏）。
    /// - `WorkspaceDetailView` 据此隐藏旧版两行目录作用域提示与旧右下角浮起 `+` 按钮，并接入统一搜索通道；
    /// - `WorkspaceRuntimePopoverPicker` 据此将 `.all` 显示为「全部助手」避免与顶部「全部」重名；
    /// - `SessionListView` 据此隐藏旧顶部搜索条、旧右下角 `+` 按钮并始终隐藏系统导航栏。
    @Entry var compactSingleCanvasEmbedded = false

    /// 紧凑单画布切到具体项目画布时冻结保活中的全库 `SessionListView` 渲染边界，
    /// 切回「全部」时零重载并保留原滚动位置。
    @Entry var sessionListRenderCovered = false

    /// 单项目态下用户把底部搜索作用域切到「全部项目」时，临时让全库层忽略单库保存的筛选条件，
    /// 退出跨项目搜索后无损恢复原筛选。
    @Entry var compactSearchOverridesAllWorkspaces = false
}

/// 紧凑单画布项目条与双层保活画布的纯规则集合，方便单测直接覆盖所有状态组合。
enum CompactSingleCanvasPolicy {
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

    /// 无已配对电脑时隐藏项目条，正文回落到 `UnpairedHostEmptyStateView`。
    static func showsProjectStrip(
        isCompactSingleCanvas: Bool,
        hasNoConfiguredHost: Bool
    ) -> Bool {
        _ = isCompactSingleCanvas
        return !hasNoConfiguredHost
    }

    /// 仅当停留在项目画布且其他工作区存在待处理会话时，在固定「全部」胶囊亮轻量警告微点。
    static func showsAllChipAttentionDot(
        mode: CompactCanvasMode,
        hasCrossProjectAttention: Bool
    ) -> Bool {
        mode == .workspace && hasCrossProjectAttention
    }

    /// 单项目页在紧凑单画布下由顶部固定「全部」承担一键直达，隐藏两行目录作用域提示；宽屏 iPad 保持原样。
    static func showsDirectoryScopeRow(
        isCodexSingleRuntime: Bool,
        hasOpenAllSessionsAction: Bool,
        isCompactSingleCanvasEmbedded: Bool
    ) -> Bool {
        isCodexSingleRuntime && hasOpenAllSessionsAction && !isCompactSingleCanvasEmbedded
    }

    /// 紧凑单画布无电脑空态按当前画布模式保留语义与既有无障碍标识。
    static func unpairedEmptyStateContext(
        compactCanvasMode: CompactCanvasMode?
    ) -> UnpairedHostEmptyStateContext {
        compactCanvasMode == .all ? .sessions : .workspaces
    }

    /// 双层 `ZStack` 的可见性与冻结态：两层同时挂载保活，绝不将全库列表塞入横向 `LazyHStack`。
    /// 单项目态搜索且作用域切到 `.allWorkspaces` 时直接切显保活的全库层复用统一搜索结果与分页。
    static func layerState(
        mode: CompactCanvasMode,
        hasAllSessionsOverlay: Bool,
        isSessionSearchActive: Bool = false,
        searchScope: CompactSearchScope = .currentWorkspace
    ) -> LayerState {
        let showsAllForCrossWorkspaceSearch = mode == .workspace
            && isSessionSearchActive
            && searchScope == .allWorkspaces
        let showAll = (mode == .all || showsAllForCrossWorkspaceSearch) && hasAllSessionsOverlay
        return LayerState(
            isAllLayerVisible: showAll,
            isAllLayerFrozen: !showAll,
            isProjectLayerVisible: !showAll,
            isProjectLayerFrozen: showAll,
            overridesAllOverlayFilters: showsAllForCrossWorkspaceSearch
        )
    }
}

/// 紧凑单画布项目条左侧固定的「全部」胶囊：点击切回全库会话层，
/// 停留在单项目且存在跨项目待处理会话时在标签右上角叠加轻量警告微点（不引发胶囊跳宽）。
struct CompactWorkspaceAllChip: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let isSelected: Bool
    let showsAttentionDot: Bool
    let tokens: ThemeTokens
    let action: () -> Void

    var body: some View {
        let surfaceMode = WorkspaceStripChipChromePolicy.surfaceMode(isSelected: isSelected)

        Button(action: action) {
            Text(L10n.text("ui.workspace_runtime_all"))
                .font(themeStore.uiFont(.subheadline, weight: .semibold))
                .foregroundStyle(isSelected ? tokens.primaryText : tokens.secondaryText)
                .lineLimit(1)
                .overlay(alignment: .topTrailing) {
                    if showsAttentionDot {
                        Circle()
                            .fill(tokens.warning)
                            .frame(
                                width: CompactSingleCanvasPolicy.attentionDotSize,
                                height: CompactSingleCanvasPolicy.attentionDotSize
                            )
                            .offset(x: 6, y: -3)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 14)
                .frame(minWidth: WorkspaceStripLayout.chipHeight, minHeight: WorkspaceStripLayout.chipHeight)
                .frame(height: WorkspaceStripLayout.chipHeight)
                .contentShape(Capsule())
                .modifier(
                    WorkspaceProjectChipSurfaceModifier(
                        surfaceMode: surfaceMode,
                        tintLevel: isSelected ? 1 : 0,
                        tokens: tokens
                    )
                )
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.workspace_runtime_all"))
        .accessibilityValue(showsAttentionDot ? L10n.text("ui.needs_you") : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("workspace.strip.all")
    }
}

/// 固定「全部」胶囊与可横向滚动项目胶囊之间的 1px 细竖分隔线。
struct CompactWorkspaceStripDivider: View {
    @Environment(\.displayScale) private var displayScale
    let tokens: ThemeTokens

    var body: some View {
        Rectangle()
            .fill(tokens.border.opacity(0.75))
            .frame(
                width: 1 / max(displayScale, 1),
                height: CompactSingleCanvasPolicy.dividerHeight
            )
            .accessibilityHidden(true)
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

/// 紧凑单画布正文双层保活容器：
/// - `projectLayer` 承载原生 `projectPager`（横滑仅在具体项目之间生效，完全不碰 D1/D3 门控）；
/// - `allSessionsOverlay` 承载独立保活的全库 `SessionListView`，切到单项目时隐藏并经
///   `SessionListRenderBoundary` 冻结，切回「全部」零重载且保留滚动位置；
/// - 仅在 `.workspace` 且搜索激活时按需读取 `bridge.searchScope`，严守 `@Observable` 细粒度观察隔离，
///   不把 `isSearchFocused` / `activeWorkspaceID` 扩散到上层 `WorkspaceRootView.body`。
struct CompactSingleCanvasBody<ProjectLayer: View>: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @Environment(\.compactSingleCanvasBridge) private var compactSingleCanvasBridge
    @Environment(\.workspaceSessionRowsCovered) private var externalWorkspaceRowsCovered

    let mode: CompactCanvasMode
    let projectLayer: () -> ProjectLayer
    let allSessionsOverlay: (() -> AnyView)?

    var body: some View {
        let isSearchActive = sessionStore.isSessionSearchActive
        let effectiveSearchScope: CompactSearchScope = (mode == .workspace && isSearchActive)
            ? (compactSingleCanvasBridge?.searchScope ?? .currentWorkspace)
            : .currentWorkspace
        let state = CompactSingleCanvasPolicy.layerState(
            mode: mode,
            hasAllSessionsOverlay: allSessionsOverlay != nil,
            isSessionSearchActive: isSearchActive,
            searchScope: effectiveSearchScope
        )
        ZStack(alignment: .top) {
            projectLayer()
                .environment(
                    \.workspaceSessionRowsCovered,
                    externalWorkspaceRowsCovered || state.isProjectLayerFrozen
                )
                .opacity(state.isProjectLayerVisible ? 1 : 0)
                .allowsHitTesting(state.isProjectLayerVisible)
                .zIndex(state.isProjectLayerVisible ? 1 : 0)
                .accessibilityHidden(!state.isProjectLayerVisible)

            if let allSessionsOverlay {
                allSessionsOverlay()
                    .environment(\.sessionListRenderCovered, state.isAllLayerFrozen)
                    .environment(\.compactSearchOverridesAllWorkspaces, state.overridesAllOverlayFilters)
                    .opacity(state.isAllLayerVisible ? 1 : 0)
                    .allowsHitTesting(state.isAllLayerVisible)
                    .zIndex(state.isAllLayerVisible ? 1 : 0)
                    // 隔离外层 `workspace.browser` 的 `.accessibilityIdentifier` 透传，
                    // 防止全库层内的按钮与列表控件标识符被覆盖。
                    .accessibilityElement(children: .contain)
                    .accessibilityHidden(!state.isAllLayerVisible)
            }
        }
        .environment(\.compactSingleCanvasEmbedded, true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // 不在此处加 `.clipped()`：底部外层由 `.safeAreaInset(edge: .bottom)` 挂载 Liquid Glass 三段浮栏，
        // 放开裁切才能让全库与工作区列表滚入浮栏后方产生玻璃折射；顶部由 `workspaceStrip` 的 `.zIndex(1)` 不透明画布底遮蔽。
    }
}

/// 独立细粒度桥接观察者：只订阅 `CompactSingleCanvasBridge` 的筛选与刷新字段，
/// 避免 `SessionListView.body` 订阅 `isSearchFocused` / `activeWorkspaceID` / `searchScope` 导致高频无效重算。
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
