import SwiftUI

extension EnvironmentValues {
    /// 标识视图正嵌入在紧凑单画布容器内（iPhone 与紧凑分屏 iPad 无底部 4 Tab 栏形态）。
    /// - `WorkspaceDetailView` 据此隐藏旧版两行「仅显示当前目录 / 查看全部会话」（顶部「全部」已固定一键直达）；
    /// - `SessionListView` 据此始终隐藏系统导航栏并内联单行搜索/筛选栏，避免与 `CompactSingleCanvasTopBar` 冲突。
    @Entry var compactSingleCanvasEmbedded = false

    /// 紧凑单画布切到具体项目画布时冻结保活中的全库 `SessionListView` 渲染边界，
    /// 切回「全部」时零重载并保留原滚动位置。
    @Entry var sessionListRenderCovered = false
}

/// 紧凑单画布项目条与双层保活画布的纯规则集合，方便单测直接覆盖所有状态组合。
enum CompactSingleCanvasPolicy {
    /// 与顶栏紧凑按钮对齐的左右外边距，为左侧固定「全部」与右侧固定「打开目录」留足中间项目滚动空间。
    static let stripHorizontalPadding: CGFloat = SessionListTopChromeLayout.phoneHeaderHorizontalPadding
    static let dividerHeight: CGFloat = 20
    static let trailingFadeWidth: CGFloat = 12
    static let attentionDotSize: CGFloat = 6

    struct LayerState: Equatable {
        let isAllLayerVisible: Bool
        let isAllLayerFrozen: Bool
        let isProjectLayerVisible: Bool
        let isProjectLayerFrozen: Bool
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
    static func layerState(
        mode: CompactCanvasMode,
        hasAllSessionsOverlay: Bool
    ) -> LayerState {
        let showAll = mode == .all && hasAllSessionsOverlay
        return LayerState(
            isAllLayerVisible: showAll,
            isAllLayerFrozen: !showAll,
            isProjectLayerVisible: !showAll,
            isProjectLayerFrozen: showAll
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
///   `SessionListRenderBoundary` 冻结，切回「全部」零重载且保留滚动位置。
struct CompactSingleCanvasBody<ProjectLayer: View>: View {
    @Environment(\.workspaceSessionRowsCovered) private var externalWorkspaceRowsCovered

    let mode: CompactCanvasMode
    let projectLayer: () -> ProjectLayer
    let allSessionsOverlay: (() -> AnyView)?

    var body: some View {
        let state = CompactSingleCanvasPolicy.layerState(
            mode: mode,
            hasAllSessionsOverlay: allSessionsOverlay != nil
        )
        ZStack {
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
                    .opacity(state.isAllLayerVisible ? 1 : 0)
                    .allowsHitTesting(state.isAllLayerVisible)
                    .zIndex(state.isAllLayerVisible ? 1 : 0)
                    // 隔离外层 `workspace.browser` 的 `.accessibilityIdentifier` 透传，
                    // 防止全库层内的按钮与搜索控件（如 `sessions.newSession` / `sessions.search`）标识符被覆盖。
                    .accessibilityElement(children: .contain)
                    .accessibilityHidden(!state.isAllLayerVisible)
            }
        }
        .environment(\.compactSingleCanvasEmbedded, true)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
