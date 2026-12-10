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
    /// 胶囊行 + 上下呼吸；工作区身份和状态改由下方状态行承担。
    /// 顶部只收紧上下留白，保留 44pt 胶囊命中区。
    static let stripHeight: CGFloat = 56
    /// 头像在展开与收缩两种形态下保持同一光学尺寸，切换时只有胶囊在变宽。
    static let chipIconSize: CGFloat = 28
    /// 胶囊行、状态行与详情内容共用同一个最大宽度，宽屏下三者左右边界一致。
    static let maxContentWidth: CGFloat = 920
    /// 非选中项在宽屏下最多露出 64pt 名称。它只增加信息密度，不参与选中态材质高亮。
    static let restingNameWidth: CGFloat = 64
    /// 行末「添加工作区」虚线胶囊的可见尺寸。刻意比 `chipHeight` 小一圈：
    /// 它是次级动作，不该和承载工作区身份的项目胶囊等重。命中区仍由外层撑满 44pt。
    static let addChipVisualSize: CGFloat = 34
    /// Runtime 筛选器并入胶囊行所需的宽度，单位是扣掉两侧 `horizontalPadding`
    /// 和设备入口预算后的实际内容宽。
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
        showsHostSwitcherInStrip: Bool,
        hasBottomTabBar: Bool,
        contentPadding: CGFloat = horizontalPadding,
        enabledRuntimeCount: Int = 2,
        dynamicTypeSize: DynamicTypeSize = .large
    ) -> Bool {
        // 底部 Tab 栏时新建按钮必须留在筛选行，横屏 iPhone 也不能切到 inline 布局。
        // 辅助功能字号下多段控件会挤压工作区胶囊，退回弹窗筛选行保证可读性。
        guard !hasBottomTabBar, !dynamicTypeSize.isAccessibilitySize else { return false }

        let hostSwitcherBudget = showsHostSwitcherInStrip
            ? WorkbenchChromeIconMetrics.minimumHitTarget + chipSpacing
            : 0
        let availableContentWidth = minimumContentWidth(viewportWidth: viewportWidth, contentPadding: contentPadding)
        let minimumWidth = inlineRuntimePickerMinimumWidth(
            enabledRuntimeCount: enabledRuntimeCount,
            dynamicTypeSize: dynamicTypeSize
        )
        return availableContentWidth - hostSwitcherBudget >= minimumWidth
    }

    /// 使用胶囊滚动区的真实宽度，而不是设备宽度。浮动侧栏会持续改变详情区宽度，
    /// 因此这里同时受宽屏阈值和项目数量预算约束：空间不足时仍退回纯头像。
    static func restingNameDisclosure(
        viewportWidth: CGFloat,
        projectCount: Int
    ) -> CGFloat {
        guard viewportWidth > 0, projectCount > 1 else { return 0 }

        let widthProgress = min(max((viewportWidth - 760) / 240, 0), 1)
        // 行末的「添加工作区」虚线胶囊和项目胶囊同宽同间距，一起占用滚动区预算。
        let collapsedWidth = CGFloat(projectCount + 1) * chipHeight
            + CGFloat(projectCount) * chipSpacing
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

/// 高频滚动几何只分发到受影响的胶囊槽，避免横滑每一帧都重算完整工作区会话列表或远端胶囊。
/// 内部容器存储均标记为 `@ObservationIgnored`，读取 `slot(for:)` 不会让父视图订阅滚动帧。
@MainActor
@Observable
final class WorkspacePagerTransitionState {
    @ObservationIgnored private var currentPagePosition: CGFloat?
    @ObservationIgnored private var currentMaxVisualDistance: CGFloat =
        WorkspacePagerTransition.maxEffectiveVisualDistance(restingNameDisclosure: 0)
    @ObservationIgnored private var slotsByIndex: [Int: WorkspaceChipTransitionSlot] = [:]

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
        if !slotsByIndex.isEmpty {
            // 几何值已经是系统滚动的呈现帧；禁止再套动画，否则胶囊会落后于手指。
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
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

/// D2 材质 A 与容器策略：仅选中胶囊保留完整玻璃与阴影，非选中胶囊使用无模糊无阴影的轻量底板；
/// iOS 26+ 玻璃模式下使用 `GlassEffectContainer` 包裹整条顶栏胶囊。
enum WorkspaceStripChipChromePolicy {
    enum SurfaceMode: Equatable {
        case fullGlass
        case lightweightBackdrop
    }

    static func surfaceMode(isSelected: Bool) -> SurfaceMode {
        isSelected ? .fullGlass : .lightweightBackdrop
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

/// D2（宽度 B + 材质 A）胶囊展开与选中呈现状态机：
/// - 横滑拖动/减速/系统落定动画期间冻结已呈现胶囊，不随每帧滚动几何改宽或重排；
/// - 滚动停稳回到 `.idle` 后提交最新目标并以 spring 展开名称；
/// - 显式点胶囊或无动画恢复不受拖动冻结影响。
struct WorkspaceChipExpansionCoordinator: Equatable {
    enum UpdateAnimation: Equatable {
        case none
        case spring
    }

    private(set) var presentedWorkspaceID: String?
    private(set) var pendingWorkspaceID: String?
    private(set) var isPagerDragging: Bool = false

    init(initialWorkspaceID: String? = nil) {
        self.presentedWorkspaceID = initialWorkspaceID
        self.pendingWorkspaceID = initialWorkspaceID
    }

    @discardableResult
    mutating func handleScrollPhaseChange(
        _ phase: WorkspaceSwipeSignpost.ScrollPhaseTag,
        selectedWorkspaceID: String?
    ) -> UpdateAnimation? {
        switch phase {
        case .tracking, .interacting, .decelerating:
            isPagerDragging = true
            pendingWorkspaceID = selectedWorkspaceID
            return nil
        case .animating:
            // 用户拖动手势触发的分页落定动画继续保持冻结，直到彻底回到 `.idle`；
            // 点击胶囊触发的程序化滚页（`isPagerDragging == false`）保持立即展开态。
            if isPagerDragging {
                pendingWorkspaceID = selectedWorkspaceID
            }
            return nil
        case .idle:
            let wasDragging = isPagerDragging
            isPagerDragging = false
            pendingWorkspaceID = selectedWorkspaceID
            guard presentedWorkspaceID != selectedWorkspaceID else {
                return nil
            }
            presentedWorkspaceID = selectedWorkspaceID
            return wasDragging ? .spring : .none
        }
    }

    @discardableResult
    mutating func handleSelectionChange(
        previousID: String?,
        selectedID: String?,
        isRestore: Bool = false
    ) -> UpdateAnimation? {
        pendingWorkspaceID = selectedID
        if isRestore {
            isPagerDragging = false
            guard presentedWorkspaceID != selectedID else { return nil }
            presentedWorkspaceID = selectedID
            return .none
        }
        if isPagerDragging {
            return nil
        }
        guard presentedWorkspaceID != selectedID else { return nil }
        presentedWorkspaceID = selectedID
        return previousID == nil ? .none : .spring
    }
}

/// 非发布包装盒子：只在 `presentedWorkspaceID` 真正需要切换时通知视图更新，
/// 避免仅切换 `isPagerDragging` 或记录拖动期中间目标时触发 `WorkspaceRootView.body` 失效。
@MainActor
final class WorkspaceChipExpansionController {
    private(set) var coordinator: WorkspaceChipExpansionCoordinator

    init(initialWorkspaceID: String?) {
        self.coordinator = WorkspaceChipExpansionCoordinator(initialWorkspaceID: initialWorkspaceID)
    }

    func handleScrollPhaseChange(
        _ phase: WorkspaceSwipeSignpost.ScrollPhaseTag,
        selectedWorkspaceID: String?
    ) -> WorkspaceChipExpansionCoordinator.UpdateAnimation? {
        coordinator.handleScrollPhaseChange(phase, selectedWorkspaceID: selectedWorkspaceID)
    }

    func handleSelectionChange(
        previousID: String?,
        selectedID: String?,
        isRestore: Bool = false
    ) -> WorkspaceChipExpansionCoordinator.UpdateAnimation? {
        coordinator.handleSelectionChange(
            previousID: previousID,
            selectedID: selectedID,
            isRestore: isRestore
        )
    }
}

/// D4 顶栏胶囊居中时序状态机（紧凑屏与宽屏共用同一停稳触发点）：
/// - 横滑期间（`.tracking` / `.interacting` / `.decelerating` 及手势引发的 `.animating`）推迟居中，
///   仅记录最新目标，避免顶栏 `scrollTo` 动画与主分页跟手滚动争抢合成帧；
/// - `.animating` 中途再次触屏进入 `.tracking` / `.interacting` 时保持挂起，直到最终 `.idle` 一次居中；
/// - 点击胶囊与首次恢复（`previousID == nil`）立即居中（首次恢复无动画）。
struct WorkspaceStripCenteringCoordinator: Equatable {
    struct Command: Equatable {
        let workspaceID: String
        let animated: Bool
    }

    private(set) var currentPhase: WorkspaceSwipeSignpost.ScrollPhaseTag = .idle
    private(set) var isSwipeInFlight: Bool = false
    private(set) var pendingCenterWorkspaceID: String?
    private(set) var lastCenteredWorkspaceID: String?
    private var explicitSelectionWorkspaceID: String?
    private var restoreWorkspaceID: String?

    init(initialWorkspaceID: String? = nil) {
        self.lastCenteredWorkspaceID = initialWorkspaceID
    }

    mutating func markExplicitSelection(workspaceID: String) {
        isSwipeInFlight = false
        pendingCenterWorkspaceID = nil
        restoreWorkspaceID = nil
        explicitSelectionWorkspaceID = workspaceID
    }

    mutating func markRestoreSelection(workspaceID: String?) {
        isSwipeInFlight = false
        pendingCenterWorkspaceID = nil
        explicitSelectionWorkspaceID = nil
        restoreWorkspaceID = workspaceID
    }

    @discardableResult
    mutating func handleSelectionChange(
        previousID: String?,
        selectedID: String?
    ) -> Command? {
        let isExplicit = selectedID != nil && explicitSelectionWorkspaceID == selectedID
        let isRestore = selectedID != nil && restoreWorkspaceID == selectedID
        explicitSelectionWorkspaceID = nil
        restoreWorkspaceID = nil

        guard let selectedID else {
            pendingCenterWorkspaceID = nil
            lastCenteredWorkspaceID = nil
            return nil
        }

        if previousID == nil || isRestore {
            isSwipeInFlight = false
            pendingCenterWorkspaceID = nil
            lastCenteredWorkspaceID = selectedID
            return Command(workspaceID: selectedID, animated: false)
        }

        if isExplicit {
            isSwipeInFlight = false
            pendingCenterWorkspaceID = nil
            lastCenteredWorkspaceID = selectedID
            return Command(workspaceID: selectedID, animated: true)
        }

        if isSwipeInFlight || currentPhase != .idle {
            pendingCenterWorkspaceID = selectedID
            return nil
        }

        pendingCenterWorkspaceID = nil
        lastCenteredWorkspaceID = selectedID
        return Command(workspaceID: selectedID, animated: true)
    }

    @discardableResult
    mutating func handleScrollPhaseChange(
        _ phase: WorkspaceSwipeSignpost.ScrollPhaseTag,
        selectedWorkspaceID: String?
    ) -> Command? {
        currentPhase = phase
        switch phase {
        case .tracking, .interacting, .decelerating:
            isSwipeInFlight = true
            return nil
        case .animating:
            // 横滑进入系统分页落定动画期间继续等待 `.idle`；
            // 点击胶囊触发的程序化滚动（`isSwipeInFlight == false`）此前已立即居中。
            return nil
        case .idle:
            let wasSwipeInFlight = isSwipeInFlight
            isSwipeInFlight = false
            guard let targetID = pendingCenterWorkspaceID ?? (wasSwipeInFlight ? selectedWorkspaceID : nil) else {
                return nil
            }
            pendingCenterWorkspaceID = nil
            guard targetID != lastCenteredWorkspaceID else {
                return nil
            }
            lastCenteredWorkspaceID = targetID
            return Command(workspaceID: targetID, animated: true)
        }
    }

    mutating func cancelPending() {
        isSwipeInFlight = false
        currentPhase = .idle
        pendingCenterWorkspaceID = nil
        explicitSelectionWorkspaceID = nil
        restoreWorkspaceID = nil
    }
}

struct WorkspaceStripCenteringRequest: Equatable {
    let token = UUID()
    let workspaceID: String
    let animated: Bool
}

@MainActor
final class WorkspaceStripCenteringController {
    private(set) var coordinator: WorkspaceStripCenteringCoordinator

    init(initialWorkspaceID: String?) {
        self.coordinator = WorkspaceStripCenteringCoordinator(initialWorkspaceID: initialWorkspaceID)
    }

    func markExplicitSelection(workspaceID: String) {
        coordinator.markExplicitSelection(workspaceID: workspaceID)
    }

    func markRestoreSelection(workspaceID: String?) {
        coordinator.markRestoreSelection(workspaceID: workspaceID)
    }

    func handleSelectionChange(
        previousID: String?,
        selectedID: String?
    ) -> WorkspaceStripCenteringCoordinator.Command? {
        coordinator.handleSelectionChange(previousID: previousID, selectedID: selectedID)
    }

    func handleScrollPhaseChange(
        _ phase: WorkspaceSwipeSignpost.ScrollPhaseTag,
        selectedWorkspaceID: String?
    ) -> WorkspaceStripCenteringCoordinator.Command? {
        coordinator.handleScrollPhaseChange(phase, selectedWorkspaceID: selectedWorkspaceID)
    }

    func cancelPending() {
        coordinator.cancelPending()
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
