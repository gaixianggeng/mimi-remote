import Observation
import SwiftUI

/// 工作区顶部胶囊的尺寸与宽屏信息密度策略。
/// 单独放在布局组件中，避免根页面同时承担视觉策略与会话编排职责。
enum WorkspaceStripLayout {
    static let horizontalPadding: CGFloat = 24
    /// 44pt 同时是 Apple 的最小命中尺寸和整条控件带的高度：选中项展开成带名称的胶囊，
    /// 其余收缩成头像圆，因此一行就能放下全部工作区，不再需要 138pt 的卡片。
    static let chipHeight: CGFloat = 44
    static let chipSpacing: CGFloat = 8
    static let compactControlSpacing: CGFloat = 4
    /// 胶囊行 + 上下呼吸；工作区身份和状态改由下方状态行承担。
    /// 顶部只收紧上下留白，保留 44pt 胶囊命中区。
    static let stripHeight: CGFloat = 56
    /// 头像在展开与收缩两种形态下保持同一光学尺寸，切换时只有胶囊在变宽。
    static let chipIconSize: CGFloat = 28
    /// 胶囊行、状态行与详情内容共用同一个最大宽度，宽屏下三者左右边界一致。
    static let maxContentWidth: CGFloat = 920
    /// 非选中项在宽屏下最多露出 64pt 名称。它只增加信息密度，不参与选中态材质高亮。
    static let restingNameWidth: CGFloat = 64
    /// Runtime 筛选器并入胶囊行所需的宽度，按扣除两侧内边距后的内容宽计算。
    ///
    /// 预算：筛选器 ~158 + 分隔 ~9 + 添加胶囊 52 + 选中胶囊 ~95 + 至少一屏可滑的胶囊余量 ~150。
    /// 结果：iPad mini 竖屏（744 屏宽 / 696 容器）与更宽的 iPad 进入合并态；
    /// iPhone 竖屏（393 / 345）、iPad 1/2 与 1/3 分屏落在阈值以下，退回列表上方独立一行。
    static let inlineRuntimePickerMinimumWidth: CGFloat = 640

    static func minimumContentWidth(viewportWidth: CGFloat, contentPadding: CGFloat = horizontalPadding) -> CGFloat {
        max(0, viewportWidth - contentPadding * 2)
    }

    /// 按已启用 Runtime 数量与动态字号计算内联分段筛选器所需的最小内容宽度。
    /// 默认 2 个运行时且标准字号维持 `inlineRuntimePickerMinimumWidth`（640pt）；
    /// 每多出 1 个运行时（5 段含「全部」约 445pt）追加 80pt 预算，避免挤压工作区胶囊；
    /// 更大动态字号按档位追加预算，辅助功能字号直接退回弹窗行。
    static func inlineRuntimePickerMinimumWidth(
        enabledRuntimeCount: Int,
        dynamicTypeSize: DynamicTypeSize = .large
    ) -> CGFloat {
        let extraRuntimeBudget = CGFloat(max(0, enabledRuntimeCount - 2)) * 80
        let dynamicTypeBudget: CGFloat
        switch dynamicTypeSize {
        case .xLarge:
            dynamicTypeBudget = 40
        case .xxLarge:
            dynamicTypeBudget = 80
        case .xxxLarge:
            dynamicTypeBudget = 120
        default:
            dynamicTypeBudget = 0
        }
        return inlineRuntimePickerMinimumWidth + extraRuntimeBudget + dynamicTypeBudget
    }

    /// 统一决定 Runtime 是否进入胶囊行，避免 Runtime 布局和行内新建入口分别判断。
    /// `viewportWidth` 是应用了内边距的外层容器宽，不是设备屏宽。
    static func usesInlineRuntimePicker(
        viewportWidth: CGFloat,
        hasBottomTabBar: Bool,
        contentPadding: CGFloat = horizontalPadding,
        enabledRuntimeCount: Int = 2,
        dynamicTypeSize: DynamicTypeSize = .large,
        isCompactSingleCanvas: Bool = false
    ) -> Bool {
        // 紧凑单画布项目条承载左侧固定「全部」与项目切换，「全部」模式不含单项目 Runtime 筛选；
        // 底部 Tab 栏时新建按钮必须留在筛选行；辅助功能字号下多段控件会挤压工作区胶囊。
        guard !isCompactSingleCanvas, !hasBottomTabBar, !dynamicTypeSize.isAccessibilitySize else { return false }

        let availableContentWidth = minimumContentWidth(viewportWidth: viewportWidth, contentPadding: contentPadding)
        let minimumWidth = inlineRuntimePickerMinimumWidth(
            enabledRuntimeCount: enabledRuntimeCount,
            dynamicTypeSize: dynamicTypeSize
        )
        return availableContentWidth >= minimumWidth
    }

    /// 紧凑单画布下允许非选中相邻项目露出短名的项目上限与宽度预算。
    static let compactFewProjectLimit: Int = 3
    static let compactMinimumRestingNameWidth: CGFloat = 40
    static let compactSelectedNameAllowance: CGFloat = 76

    /// 首帧只扣除固定的目录按钮和间距，之后使用已扣除全部控件的滚动区实测宽度。
    /// 窄屏优先保留一至两个完整的相邻头像（或少项目时的短名预算），更多项目可横滑查看。
    static func compactNameWidthLimit(
        projectCount: Int,
        viewportWidth: CGFloat,
        contentWidth: CGFloat,
        restingNameDisclosure: CGFloat = 0
    ) -> CGFloat? {
        guard projectCount > 1 else { return nil }
        let control = WorkbenchChromeIconMetrics.minimumHitTarget + compactControlSpacing
        let width = viewportWidth > 0 ? viewportWidth : contentWidth - control
        guard width > 0 else { return 112 }

        // 选中项两侧各比普通项多 4pt；相邻项如处于少项目短名露出态，同步计入其短名宽度避免挤出视口。
        let nameBudget = width - chipHeight - 8
        let neighbor = chipHeight + chipSpacing + restingNameWidth * min(max(restingNameDisclosure, 0), 1)
        let visibleNeighbors = min(projectCount - 1, nameBudget >= restingNameWidth + 2 * neighbor ? 2 : 1)
        return max(restingNameWidth, nameBudget - CGFloat(visibleNeighbors) * neighbor)
    }

    /// 使用胶囊滚动区的真实宽度，而不是设备宽度。浮动侧栏会持续改变详情区宽度，
    /// 因此这里同时受宽屏阈值和项目数量预算约束：空间不足时仍退回纯头像。
    /// 紧凑单画布且项目数较少（≤ 3）且宽度富余时，允许非选中相邻项目露出短名；超多项目自动收成头像圆。
    static func restingNameDisclosure(
        viewportWidth: CGFloat,
        projectCount: Int,
        allowsCompactFewProjectDisclosure: Bool = false
    ) -> CGFloat {
        guard viewportWidth > 0, projectCount > 0 else { return 0 }

        if allowsCompactFewProjectDisclosure, projectCount <= compactFewProjectLimit {
            if projectCount == 1 {
                let remainingWidth = max(0, viewportWidth - chipHeight)
                return remainingWidth >= compactMinimumRestingNameWidth
                    ? min(1, remainingWidth / restingNameWidth)
                    : 0
            }
            let collapsedWidth = CGFloat(projectCount) * chipHeight
                + CGFloat(projectCount - 1) * chipSpacing
                + 8
            let remainingWidth = max(
                0,
                viewportWidth - collapsedWidth - compactSelectedNameAllowance
            )
            let perNeighborWidth = remainingWidth / CGFloat(projectCount - 1)
            if perNeighborWidth >= compactMinimumRestingNameWidth {
                return min(1, perNeighborWidth / restingNameWidth)
            }
        }

        guard projectCount > 1 else { return 0 }

        let widthProgress = min(max((viewportWidth - 760) / 240, 0), 1)
        // 滚动区实测宽度已扣除固定的目录按钮，内部只计算项目和它们之间的间距。
        let collapsedWidth = CGFloat(projectCount) * chipHeight
            + CGFloat(projectCount - 1) * chipSpacing
        let selectedNameAllowance: CGFloat = 112
        let remainingWidth = max(
            0,
            viewportWidth - collapsedWidth - selectedNameAllowance
        )
        let restingBudget = CGFloat(projectCount - 1) * restingNameWidth
        let budgetProgress = min(max(remainingWidth / restingBudget, 0), 1)
        return min(widthProgress, budgetProgress)
    }
}

/// 触觉只跟随用户确实完成的项目选中变化；恢复状态和重复选择保持安静。
enum WorkspaceSelectionHapticPolicy {
    static func shouldFire(
        previousID: String?,
        selectedID: String?,
        isExplicitSelection: Bool,
        isUserPaging: Bool,
        isSuppressed: Bool
    ) -> Bool {
        guard let previousID, let selectedID, previousID != selectedID, !isSuppressed else {
            return false
        }
        return isExplicitSelection || isUserPaging
    }
}

/// 把分页 ScrollView 的像素偏移转换成项目索引空间。顶部胶囊只消费这个连续值，
/// 因而 25% 的横滑就是 25% 的收缩/展开，不需要等 selection 在中点切换。
enum WorkspacePagerTransition {
    nonisolated static let distanceOpacityStep: Double = 0.16

    nonisolated static func pagePosition(
        contentOffsetX: CGFloat,
        leadingInset: CGFloat,
        viewportWidth: CGFloat,
        pageCount: Int
    ) -> CGFloat? {
        guard viewportWidth > 0, pageCount > 0 else { return nil }
        let rawPosition = (contentOffsetX + leadingInset) / viewportWidth
        guard rawPosition.isFinite else { return nil }
        return min(max(rawPosition, 0), CGFloat(pageCount - 1))
    }

    nonisolated static func selectionProgress(
        projectIndex: Int,
        pagePosition: CGFloat
    ) -> CGFloat {
        min(max(1 - abs(CGFloat(projectIndex) - pagePosition), 0), 1)
    }

    nonisolated static func distanceOpacityFloor(restingNameDisclosure: CGFloat) -> Double {
        0.42 + 0.26 * Double(restingNameDisclosure)
    }

    /// 波形透明度衰减触底的最小视觉距离。超过该距离后，`selectionProgress` 恒为 0 且
    /// 胶囊透明度恒等于 `distanceOpacityFloor`，因此远端胶囊无需继续订阅滚动帧。
    nonisolated static func maxEffectiveVisualDistance(restingNameDisclosure: CGFloat) -> CGFloat {
        let floor = distanceOpacityFloor(restingNameDisclosure: restingNameDisclosure)
        return CGFloat(max(0, (1.0 - floor) / distanceOpacityStep))
    }

    nonisolated static func clampedVisualDistance(
        projectIndex: Int,
        pagePosition: CGFloat,
        maxVisualDistance: CGFloat
    ) -> CGFloat {
        min(abs(CGFloat(projectIndex) - pagePosition), maxVisualDistance)
    }

    nonisolated static func chipOpacity(
        visualDistance: CGFloat,
        restingNameDisclosure: CGFloat
    ) -> Double {
        let floor = distanceOpacityFloor(restingNameDisclosure: restingNameDisclosure)
        return max(floor, 1 - Double(visualDistance) * distanceOpacityStep)
    }
}

/// 单个胶囊独立的滚动过渡槽。仅当该胶囊自身的 `selectionProgress` 或
/// `clampedVisualDistance` 真正变化时才写入属性，避免远端胶囊在滑动期间被高频失效。
@MainActor
@Observable
final class WorkspaceChipTransitionSlot {
    fileprivate(set) var selectionProgress: CGFloat?
    fileprivate(set) var clampedVisualDistance: CGFloat?

    init(selectionProgress: CGFloat? = nil, clampedVisualDistance: CGFloat? = nil) {
        self.selectionProgress = selectionProgress
        self.clampedVisualDistance = clampedVisualDistance
    }

    fileprivate func apply(selectionProgress: CGFloat?, clampedVisualDistance: CGFloat?) {
        if self.selectionProgress != selectionProgress {
            self.selectionProgress = selectionProgress
        }
        if self.clampedVisualDistance != clampedVisualDistance {
            self.clampedVisualDistance = clampedVisualDistance
        }
    }
}

/// 第 0 页「全部」画布的离散视口探入槽：仅当 `pagePosition < 0.999` 布尔值真正翻转时写入一次，
/// 项目 1..N 之间 120Hz 横滑期间零失效，从项目 1 向右拖入「全部」的首帧立即解冻全库列表。
@MainActor
@Observable
final class CompactAllPageVisibilitySlot {
    fileprivate(set) var isPeeking = false

    fileprivate func apply(isPeeking: Bool) {
        if self.isPeeking != isPeeking {
            self.isPeeking = isPeeking
        }
    }
}

/// 高频滚动几何只分发到受影响的胶囊槽，避免横滑每一帧都重算完整工作区会话列表或远端胶囊。
/// 内部容器存储均标记为 `@ObservationIgnored`，读取 `slot(for:)` 不会让父视图订阅滚动帧。
@MainActor
@Observable
final class WorkspacePagerTransitionState {
    @ObservationIgnored private var currentPagePosition: CGFloat?
    @ObservationIgnored private var currentMaxVisualDistance: CGFloat =
        WorkspacePagerTransition.maxEffectiveVisualDistance(restingNameDisclosure: 0)
    @ObservationIgnored private var slotsByIndex: [Int: WorkspaceChipTransitionSlot] = [:]
    @ObservationIgnored let allPageVisibilitySlot = CompactAllPageVisibilitySlot()

    var pagePosition: CGFloat? {
        currentPagePosition
    }

    func slot(for index: Int) -> WorkspaceChipTransitionSlot {
        if let existing = slotsByIndex[index] {
            return existing
        }
        let slot: WorkspaceChipTransitionSlot
        if let currentPagePosition {
            slot = WorkspaceChipTransitionSlot(
                selectionProgress: WorkspacePagerTransition.selectionProgress(
                    projectIndex: index,
                    pagePosition: currentPagePosition
                ),
                clampedVisualDistance: WorkspacePagerTransition.clampedVisualDistance(
                    projectIndex: index,
                    pagePosition: currentPagePosition,
                    maxVisualDistance: currentMaxVisualDistance
                )
            )
        } else {
            slot = WorkspaceChipTransitionSlot()
        }
        slotsByIndex[index] = slot
        return slot
    }

    func update(restingNameDisclosure: CGFloat) {
        let nextMaxDistance = WorkspacePagerTransition.maxEffectiveVisualDistance(
            restingNameDisclosure: restingNameDisclosure
        )
        guard abs(currentMaxVisualDistance - nextMaxDistance) >= 0.0001 else { return }
        currentMaxVisualDistance = nextMaxDistance
        guard let currentPagePosition else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            syncSlots(for: currentPagePosition)
        }
    }

    func pruneSlots(keepingCount count: Int) {
        guard !slotsByIndex.isEmpty else { return }
        slotsByIndex = slotsByIndex.filter { $0.key >= 0 && $0.key < count }
    }

    func update(pagePosition: CGFloat?) {
        if let current = currentPagePosition, let pagePosition,
           abs(current - pagePosition) < 0.0001 {
            return
        }
        guard currentPagePosition != pagePosition else { return }
        currentPagePosition = pagePosition
        // 几何值已经是系统滚动的呈现帧；禁止再套动画，否则胶囊会落后于手指。
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            allPageVisibilitySlot.apply(isPeeking: pagePosition.map { $0 < 0.999 } ?? false)
            if !slotsByIndex.isEmpty {
                syncSlots(for: pagePosition)
            }
        }
        WorkspaceSwipeSignpost.recordGeometryTick(pagePosition.map(Double.init))
    }

    private func syncSlots(for pagePosition: CGFloat?) {
        guard !slotsByIndex.isEmpty else { return }
        if let pagePosition {
            for (index, slot) in slotsByIndex {
                slot.apply(
                    selectionProgress: WorkspacePagerTransition.selectionProgress(
                        projectIndex: index,
                        pagePosition: pagePosition
                    ),
                    clampedVisualDistance: WorkspacePagerTransition.clampedVisualDistance(
                        projectIndex: index,
                        pagePosition: pagePosition,
                        maxVisualDistance: currentMaxVisualDistance
                    )
                )
            }
        } else {
            for slot in slotsByIndex.values {
                slot.apply(selectionProgress: nil, clampedVisualDistance: nil)
            }
        }
    }
}

extension WorkspaceSwipeSignpost.ScrollPhaseTag {
    init(_ phase: ScrollPhase) {
        switch phase {
        case .idle: self = .idle
        case .tracking: self = .tracking
        case .interacting: self = .interacting
        case .decelerating: self = .decelerating
        case .animating: self = .animating
        }
    }
}

/// 顶栏胶囊材质 A 与容器策略：
/// - 静止时仅选中胶囊、1:1 横滑过渡期间仅正在参与缩放的相邻两颗胶囊启用完整玻璃与阴影；
/// - 其余非选中胶囊使用无模糊、无阴影的轻量底板，避免全顶栏 N 个玻璃离屏 pass；
/// - iOS 26+ 玻璃模式下使用 `GlassEffectContainer` 包裹整条顶栏胶囊。
enum WorkspaceStripChipChromePolicy {
    enum SurfaceMode: Equatable {
        case fullGlass
        case lightweightBackdrop
    }

    static func surfaceMode(selectionProgress: CGFloat) -> SurfaceMode {
        selectionProgress > 0.001 ? .fullGlass : .lightweightBackdrop
    }

    static func surfaceMode(isSelected: Bool) -> SurfaceMode {
        surfaceMode(selectionProgress: isSelected ? 1 : 0)
    }

    static func usesGlassEffectContainer(
        interfaceStyle: ThemeInterfaceStyle,
        reduceTransparency: Bool,
        increasedContrast: Bool,
        supportsLiquidGlass: Bool
    ) -> Bool {
        WorkbenchGlassChromeStyle.resolve(
            interfaceStyle: interfaceStyle,
            reduceTransparency: reduceTransparency,
            increasedContrast: increasedContrast,
            supportsLiquidGlass: supportsLiquidGlass
        ) == .liquidGlass
    }
}

/// 顶栏胶囊首帧展开与横滑 1:1 跟手宽度计算（纯函数，供 `WorkspaceProjectChip` 与单测共用）：
/// - 首帧尚未收到滚动几何回调（`slotProgress == nil`）或 Reduce Motion 下，直接按 `isSelected` 落到 1 / 0；
/// - 横滑期间实时消费本胶囊专属 `@Observable` 槽位 `slotProgress`，相邻两颗胶囊 1:1 逐帧变大变小，远端胶囊零失效；
/// - 首帧文字宽度尚未测得（`measuredNameWidth == 0`）且当前处于完全展开态时返回 `nil` 宽度，
///   由 SwiftUI 按自然宽度首帧直接展开，杜绝首次进入工作区 Tab 时全员收缩成小圆头像。
enum WorkspaceProjectChipPresentation {
    static func resolvedSelectionProgress(
        reduceMotion: Bool,
        slotProgress: CGFloat?,
        isSelected: Bool
    ) -> CGFloat {
        guard !reduceMotion, let slotProgress else {
            return isSelected ? 1 : 0
        }
        return min(max(slotProgress, 0), 1)
    }

    static func resolvedNameWidth(
        measuredNameWidth: CGFloat,
        restingNameDisclosure: CGFloat,
        selectionProgress: CGFloat
    ) -> CGFloat? {
        if measuredNameWidth <= 0 {
            return selectionProgress >= 0.999 ? nil : 0
        }
        let restingNameWidth = min(
            measuredNameWidth,
            WorkspaceStripLayout.restingNameWidth * restingNameDisclosure
        )
        return restingNameWidth + (measuredNameWidth - restingNameWidth) * selectionProgress
    }
}

/// D3 = (c) 工作区横滑拉取门控状态机（同时覆盖单运行时与「全部」模式）：
/// - 横滑切页必须同时满足「距上一次选中页变化 ≥ 180ms」且「`scrollPhase == .idle`」才放行目标页首屏拉取；
/// - 选中页再次变化时立刻返回需取消的上一页 ID 并撤回旧放行态，防止迟到结果闪现；
/// - 邻页预取在目标页放行后再延后 300ms；
/// - 硬规则：首次进入、显式点胶囊与目录恢复立刻放行，不等防抖。
struct WorkspaceSwipeFetchGate: Equatable {
    static let swipeDebounceInterval: TimeInterval = 0.18
    static let neighborPrefetchDelay: TimeInterval = 0.30

    enum TargetReadiness: Equatable {
        case none
        case ready(workspaceID: String)
        case waitForIdle(workspaceID: String)
        case waitForDebounce(workspaceID: String, remainingSeconds: TimeInterval)
    }

    private(set) var currentPhase: WorkspaceSwipeSignpost.ScrollPhaseTag = .idle
    private(set) var selectedWorkspaceID: String?
    private(set) var selectionChangedAt: TimeInterval?
    private(set) var requiresSwipeGate: Bool = false
    private(set) var committedFetchWorkspaceID: String?
    private(set) var committedPrefetchWorkspaceID: String?
    private(set) var generation: UInt64 = 0

    init(initialWorkspaceID: String? = nil) {
        self.selectedWorkspaceID = initialWorkspaceID
        self.committedFetchWorkspaceID = initialWorkspaceID
    }

    @discardableResult
    mutating func handleSelectionChange(
        previousID: String?,
        selectedID: String?,
        isExplicitTap: Bool,
        isRestore: Bool = false,
        now: TimeInterval
    ) -> (cancelledPreviousID: String?, readiness: TargetReadiness) {
        let cancelledPreviousID: String? = (previousID != nil && previousID != selectedID) ? previousID : nil
        selectedWorkspaceID = selectedID
        generation &+= 1
        committedPrefetchWorkspaceID = nil

        guard let selectedID else {
            requiresSwipeGate = false
            selectionChangedAt = nil
            committedFetchWorkspaceID = nil
            return (cancelledPreviousID, .none)
        }

        // 硬规则：首次进入、显式点胶囊、目录恢复立刻请求，不等防抖。
        if previousID == nil || isExplicitTap || isRestore {
            requiresSwipeGate = false
            selectionChangedAt = now
            committedFetchWorkspaceID = selectedID
            return (cancelledPreviousID, .ready(workspaceID: selectedID))
        }

        requiresSwipeGate = true
        selectionChangedAt = now
        committedFetchWorkspaceID = nil
        return (cancelledPreviousID, evaluateTargetReadiness(now: now))
    }

    @discardableResult
    mutating func handleScrollPhaseChange(
        _ phase: WorkspaceSwipeSignpost.ScrollPhaseTag,
        now: TimeInterval
    ) -> TargetReadiness {
        currentPhase = phase
        if phase != .idle {
            committedPrefetchWorkspaceID = nil
        }
        return evaluateTargetReadiness(now: now)
    }

    @discardableResult
    mutating func evaluateTargetReadiness(now: TimeInterval) -> TargetReadiness {
        guard let selectedID = selectedWorkspaceID else {
            return .none
        }
        if committedFetchWorkspaceID == selectedID {
            return .ready(workspaceID: selectedID)
        }
        if !requiresSwipeGate {
            committedFetchWorkspaceID = selectedID
            return .ready(workspaceID: selectedID)
        }
        let elapsed = selectionChangedAt.map { max(0, now - $0) } ?? 0
        if elapsed + 0.0001 < Self.swipeDebounceInterval {
            return .waitForDebounce(
                workspaceID: selectedID,
                remainingSeconds: max(0, Self.swipeDebounceInterval - elapsed)
            )
        }
        guard currentPhase == .idle else {
            return .waitForIdle(workspaceID: selectedID)
        }
        committedFetchWorkspaceID = selectedID
        return .ready(workspaceID: selectedID)
    }

    @discardableResult
    mutating func commitNeighborPrefetchIfCurrent(generation expectedGeneration: UInt64) -> String? {
        guard generation == expectedGeneration,
              currentPhase == .idle,
              let targetID = committedFetchWorkspaceID,
              targetID == selectedWorkspaceID else {
            return nil
        }
        committedPrefetchWorkspaceID = targetID
        return targetID
    }

    mutating func resetPendingTimers(preservingSelectedID workspaceID: String?) {
        generation &+= 1
        currentPhase = .idle
        requiresSwipeGate = false
        selectionChangedAt = nil
        selectedWorkspaceID = workspaceID
        committedFetchWorkspaceID = workspaceID
        committedPrefetchWorkspaceID = nil
    }
}

/// 驱动 D3 = (c) 防抖与 300ms 邻页延迟定时器的 `@MainActor` 控制器。
@MainActor
final class WorkspaceSwipeFetchGateController {
    private(set) var gate: WorkspaceSwipeFetchGate
    private var explicitTapWorkspaceID: String?
    private var restoreWorkspaceID: String?
    private var debounceTask: Task<Void, Never>?
    private var neighborPrefetchTask: Task<Void, Never>?
    private let nowProvider: () -> TimeInterval

    init(
        initialWorkspaceID: String?,
        nowProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.gate = WorkspaceSwipeFetchGate(initialWorkspaceID: initialWorkspaceID)
        self.nowProvider = nowProvider
    }

    func markExplicitTap(workspaceID: String) {
        restoreWorkspaceID = nil
        explicitTapWorkspaceID = workspaceID
    }

    func markRestore(workspaceID: String?) {
        explicitTapWorkspaceID = nil
        restoreWorkspaceID = workspaceID
    }

    func handleSelectionChange(
        previousID: String?,
        selectedID: String?,
        onCancelPrevious: (String) -> Void,
        onTargetCommit: @escaping @MainActor (String?) -> Void,
        onPrefetchCommit: @escaping @MainActor (String?) -> Void
    ) {
        let isExplicitTap = selectedID != nil && explicitTapWorkspaceID == selectedID
        let isRestore = selectedID != nil && restoreWorkspaceID == selectedID
        explicitTapWorkspaceID = nil
        restoreWorkspaceID = nil

        cancelTimers()
        onPrefetchCommit(nil)

        let result = gate.handleSelectionChange(
            previousID: previousID,
            selectedID: selectedID,
            isExplicitTap: isExplicitTap,
            isRestore: isRestore,
            now: nowProvider()
        )
        if let cancelledPreviousID = result.cancelledPreviousID {
            onCancelPrevious(cancelledPreviousID)
        }
        apply(
            readiness: result.readiness,
            onTargetCommit: onTargetCommit,
            onPrefetchCommit: onPrefetchCommit
        )
    }

    func handleScrollPhaseChange(
        _ phase: WorkspaceSwipeSignpost.ScrollPhaseTag,
        onTargetCommit: @escaping @MainActor (String?) -> Void,
        onPrefetchCommit: @escaping @MainActor (String?) -> Void
    ) {
        if phase != .idle {
            neighborPrefetchTask?.cancel()
            neighborPrefetchTask = nil
            onPrefetchCommit(nil)
        }
        let readiness = gate.handleScrollPhaseChange(phase, now: nowProvider())
        apply(
            readiness: readiness,
            onTargetCommit: onTargetCommit,
            onPrefetchCommit: onPrefetchCommit
        )
    }

    func scheduleInitialNeighborPrefetchIfNeeded(
        selectedWorkspaceID: String?,
        onTargetCommit: @escaping @MainActor (String?) -> Void,
        onPrefetchCommit: @escaping @MainActor (String?) -> Void
    ) {
        guard let selectedWorkspaceID else { return }
        if !gate.requiresSwipeGate {
            if gate.committedFetchWorkspaceID != selectedWorkspaceID {
                gate.resetPendingTimers(preservingSelectedID: selectedWorkspaceID)
            }
            // 重新进入页面时（例如上次在防抖或 .idle 门控等待期间离开并被 cancelAndReset 重置），
            // 即使内部 committedFetchWorkspaceID 已等于当前选中项，也要重新发布外部目标，避免冷页停留在 nil。
            onTargetCommit(selectedWorkspaceID)
        }
        if gate.committedFetchWorkspaceID == selectedWorkspaceID,
           gate.committedPrefetchWorkspaceID == nil,
           gate.currentPhase == .idle,
           neighborPrefetchTask == nil {
            scheduleNeighborPrefetch(
                generation: gate.generation,
                onPrefetchCommit: onPrefetchCommit
            )
        }
    }

    func cancelAndReset(preservingSelectedID workspaceID: String?) {
        cancelTimers()
        explicitTapWorkspaceID = nil
        restoreWorkspaceID = nil
        gate.resetPendingTimers(preservingSelectedID: workspaceID)
    }

    private func apply(
        readiness: WorkspaceSwipeFetchGate.TargetReadiness,
        onTargetCommit: @escaping @MainActor (String?) -> Void,
        onPrefetchCommit: @escaping @MainActor (String?) -> Void
    ) {
        switch readiness {
        case .none:
            debounceTask?.cancel()
            debounceTask = nil
            onTargetCommit(nil)
        case .ready(let workspaceID):
            debounceTask?.cancel()
            debounceTask = nil
            onTargetCommit(workspaceID)
            if gate.currentPhase == .idle,
               gate.committedPrefetchWorkspaceID != workspaceID,
               neighborPrefetchTask == nil {
                scheduleNeighborPrefetch(
                    generation: gate.generation,
                    onPrefetchCommit: onPrefetchCommit
                )
            }
        case .waitForIdle:
            debounceTask?.cancel()
            debounceTask = nil
            onTargetCommit(nil)
        case .waitForDebounce(_, let remainingSeconds):
            onTargetCommit(nil)
            scheduleDebounce(
                generation: gate.generation,
                remainingSeconds: remainingSeconds,
                onTargetCommit: onTargetCommit,
                onPrefetchCommit: onPrefetchCommit
            )
        }
    }

    private func scheduleDebounce(
        generation expectedGeneration: UInt64,
        remainingSeconds: TimeInterval,
        onTargetCommit: @escaping @MainActor (String?) -> Void,
        onPrefetchCommit: @escaping @MainActor (String?) -> Void
    ) {
        debounceTask?.cancel()
        let nanos = UInt64(max(0, remainingSeconds) * 1_000_000_000)
        debounceTask = Task { @MainActor [weak self] in
            if nanos > 0 {
                try? await Task.sleep(nanoseconds: nanos)
            }
            guard let self, !Task.isCancelled, self.gate.generation == expectedGeneration else {
                return
            }
            let readiness = self.gate.evaluateTargetReadiness(now: self.nowProvider())
            self.apply(
                readiness: readiness,
                onTargetCommit: onTargetCommit,
                onPrefetchCommit: onPrefetchCommit
            )
        }
    }

    private func scheduleNeighborPrefetch(
        generation expectedGeneration: UInt64,
        onPrefetchCommit: @escaping @MainActor (String?) -> Void
    ) {
        neighborPrefetchTask?.cancel()
        let nanos = UInt64(WorkspaceSwipeFetchGate.neighborPrefetchDelay * 1_000_000_000)
        neighborPrefetchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard let self, !Task.isCancelled else { return }
            guard let targetID = self.gate.commitNeighborPrefetchIfCurrent(
                generation: expectedGeneration
            ) else {
                return
            }
            self.neighborPrefetchTask = nil
            onPrefetchCommit(targetID)
        }
    }

    private func cancelTimers() {
        debounceTask?.cancel()
        debounceTask = nil
        neighborPrefetchTask?.cancel()
        neighborPrefetchTask = nil
    }
}

/// 非发布引用盒子：隔离工作区 Tab 切回时的目录 30s 冷却、正文翻页定位与目录调用权，
/// 写入不触发 `WorkspaceRootView.body` 重算。
@MainActor
final class WorkspaceTabReenterCoordinator {
    static let catalogRefreshCooldown: TimeInterval = 30

    var catalogLoad = WorkspaceCatalogLoadCoordinator()
    private var lastCatalogSuccessHostScope: HostScope?
    private var lastCatalogSuccessDate: Date?
    private var lastPositionedPagerTarget: (hostScope: HostScope, workspaceID: String)?

    func shouldSkipAutomaticCatalogRefresh(
        hostScope: HostScope,
        hasCachedProjects: Bool,
        now: Date
    ) -> Bool {
        guard hasCachedProjects,
              lastCatalogSuccessHostScope == hostScope,
              let lastDate = lastCatalogSuccessDate else {
            return false
        }
        let elapsed = now.timeIntervalSince(lastDate)
        return elapsed >= 0 && elapsed < Self.catalogRefreshCooldown
    }

    func recordCatalogRefreshSuccess(hostScope: HostScope, at now: Date) {
        lastCatalogSuccessHostScope = hostScope
        lastCatalogSuccessDate = now
    }

    func invalidateCatalogCooldown() {
        lastCatalogSuccessHostScope = nil
        lastCatalogSuccessDate = nil
    }

    func shouldPositionPager(hostScope: HostScope, workspaceID: String) -> Bool {
        if let last = lastPositionedPagerTarget,
           last.hostScope == hostScope,
           last.workspaceID == workspaceID {
            return false
        }
        lastPositionedPagerTarget = (hostScope, workspaceID)
        return true
    }

    func recordPositionedPagerSelection(hostScope: HostScope, workspaceID: String?) {
        guard let workspaceID else {
            invalidatePositioning()
            return
        }
        lastPositionedPagerTarget = (hostScope, workspaceID)
    }

    func invalidatePositioning() {
        lastPositionedPagerTarget = nil
    }
}

/// 每个横滚视图持有自己的非发布可见性记录，重建后由新视图的几何重新确认。
@MainActor
final class WorkspaceStripPositioning {
    struct Target: Hashable {
        let hostScope: HostScope
        let workspaceID: String
    }

    private var visibleTarget: Target?

    func recordVisibility(_ isVisible: Bool?, for target: Target) {
        guard let isVisible else { return }
        visibleTarget = isVisible ? target : nil
    }

    func shouldPosition(_ target: Target) -> Bool {
        visibleTarget != target
    }

    nonisolated static func horizontalVisibility(chipFrame: CGRect, viewport: CGSize?) -> Bool? {
        guard let viewport, viewport.width > 0, viewport.height > 0,
              chipFrame.width > 0, chipFrame.minX.isFinite, chipFrame.maxX.isFinite else { return nil }
        return chipFrame.maxX > 0 && chipFrame.minX < viewport.width
    }
}

struct WorkspaceStripScrollReader<Content: View>: View {
    let selection: () -> WorkspaceStripPositioning.Target?
    @ViewBuilder let content: (ScrollViewProxy, WorkspaceStripPositioning) -> Content
    @State private var positioning = WorkspaceStripPositioning()

    var body: some View {
        ScrollViewReader { proxy in
            content(proxy, positioning)
                .task {
                    guard let target = selection(), positioning.shouldPosition(target) else { return }
                    // 容器刚挂载时给内容一次布局机会，并拒绝已经离开或被替换的定位请求。
                    await Task.yield()
                    guard !Task.isCancelled, selection() == target, positioning.shouldPosition(target) else { return }
                    proxy.scrollTo(target.workspaceID, anchor: .center)
                }
        }
    }
}

struct WorkspaceStripChipVisibilityProbe: View {
    let onVisibilityChange: (Bool?) -> Void

    var body: some View {
        Color.clear
            .onGeometryChange(for: Bool?.self) { geometry in
                // 只测条带内的横向裁剪，父级 Tab 隐藏或切页的位移不会改变坐标。
                let space = NamedCoordinateSpace.scrollView(axis: .horizontal)
                return WorkspaceStripPositioning.horizontalVisibility(
                    chipFrame: geometry.frame(in: space), viewport: geometry.bounds(of: space)?.size
                )
            } action: { onVisibilityChange($0) }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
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
func workspaceSessionLoadFailureDisposition(
    _ error: Error,
    runtimeProvider: String? = nil
) -> WorkspaceSessionLoadFailureDisposition {
    guard !isCancellationError(error) else { return .cancelled }
    let failure = UserFacingError(error)
    guard runtimeProvider == "agy" else { return .failed(failure.message) }
    // 只读列表没有重复发送的风险。区分握手与列表读取，但保留电脑返回的登录、版本及权限诊断。
    switch error as? CodexAppServerConnectionError {
    case .outcomeUnknown("initialize", _, _)?, .timeout("initialize", _)?, .disconnected?, .notInitialized?:
        return .failed(L10n.text("ui.workspace_agy_connection_failed"))
    default:
        switch failure.category {
        case .connectionLost:
            return .failed(L10n.text("ui.workspace_agy_connection_failed"))
        case .sessionListUnavailable, .outcomeUnknown, .timedOut:
            return .failed(L10n.text("ui.workspace_agy_list_failed"))
        default:
            return .failed(failure.message)
        }
    }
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
