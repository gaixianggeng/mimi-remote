import SwiftUI
import UIKit

/// 紧凑导航会话详情页三件式悬浮玻璃顶栏的度量与开关策略。iPhone 与 iPad 窄窗共用。
/// 视觉结构为三块独立悬浮玻璃件：左侧圆形返回按钮、中间水平居中单行标题胶囊（工作区图标 + 标题）、
/// 右侧圆形更多菜单按钮；三者高度一致、垂直居中对齐、视觉完全分离。
enum PhoneSessionFloatingCapsuleMetrics {
    /// 三件统一标准高度（44pt，满足 HIG 触控目标且与左右圆形按钮直径一致）。
    static let itemHeight: CGFloat = 44
    /// 左右独立圆形玻璃按钮直径。
    static let buttonSize: CGFloat = itemHeight
    /// 中间标题胶囊最小高度（与左右按钮等高；大字体下向上自适应而不裁切）。
    static let minimumHeight: CGFloat = itemHeight
    /// 中间标题胶囊固定最大宽度上限；较窄屏幕上按 `min(304, 可用宽度)` 兜底。
    static let maximumWidth: CGFloat = 304
    /// 左右圆形按钮贴屏幕左右边缘的边距。
    static let horizontalScreenMargin: CGFloat = 16
    /// 中间胶囊与左右圆形按钮之间的最小水平间距（至少 8pt，确保三者永不重叠或粘连）。
    static let interItemSpacing: CGFloat = 8
    /// 顶栏距顶部安全区（状态栏 / 动态岛下沿）的呼吸间距。
    static let topPadding: CGFloat = 4
    /// 顶栏底部与列表首条消息之间的呼吸间距。
    static let bottomPadding: CGFloat = 8
    /// 中间胶囊水平内边距（有工作区图标时左侧略紧以匹配圆弧视觉重心，右侧给文字/省略号留足余量）。
    static let centerCapsuleLeadingPaddingWithIcon: CGFloat = 12
    static let centerCapsuleTrailingPaddingWithIcon: CGFloat = 16
    static let centerCapsuleHorizontalPaddingTextOnly: CGFloat = 16
    static let centerCapsuleVerticalPadding: CGFloat = 8
    /// 工作区图标与标题文字之间的水平间距。
    static let iconTitleSpacing: CGFloat = 8
    /// 中间胶囊内工作区图标尺寸。
    static let workspaceIconSize: CGFloat = 24

    /// 紧凑导航的会话详情（iPhone，以及 iPad mini 竖屏、窄窗、分屏）使用悬浮玻璃顶栏。
    /// 宽屏侧栏 / 分栏仍留系统导航栏，检查器、刷新和侧栏入口不被这套三件式顶栏替换。
    static func isEnabled(layout: WorkbenchLayout) -> Bool {
        layout.usesCompactNavigation
    }

    /// 计算当前容器宽度下中间胶囊可用的最大空间（扣除左右屏边距、左右按钮及最小间距）。
    static func availableCenterWidth(containerWidth: CGFloat) -> CGFloat {
        guard containerWidth.isFinite, containerWidth > 0 else {
            return maximumWidth
        }
        let reserved = (horizontalScreenMargin + buttonSize + interItemSpacing) * 2
        return max(0, containerWidth - reserved)
    }

    /// 计算当前容器宽度下中间胶囊允许的最大宽度，按 `min(304, 可用宽度)` 兜底。
    static func resolvedMaxWidth(containerWidth: CGFloat) -> CGFloat {
        min(maximumWidth, availableCenterWidth(containerWidth: containerWidth))
    }
}

/// 供布局回归测试读取的三件式悬浮顶栏真实渲染几何（顶栏容器局部坐标系）。
struct PhoneSessionFloatingHeaderLayoutSnapshot: Equatable {
    var containerWidth: CGFloat = 0
    var backButtonFrame: CGRect = .zero
    var centerCapsuleFrame: CGRect = .zero
    var moreButtonFrame: CGRect = .zero

    var isComplete: Bool {
        containerWidth > 0
            && backButtonFrame.width > 0
            && centerCapsuleFrame.width > 0
            && moreButtonFrame.width > 0
    }
}

/// 顶栏标题、副标题与工作区图标的展示数据，供 iPad 原生导航栏与 iPhone 悬浮顶栏共用。
struct SessionNavigationTitleDisplayData {
    let title: String
    let subtitle: String
    let showsStatus: Bool
    let subtitleColor: Color
    let subtitleFont: Font
    let accessibilityValue: String
    let workspaceIcon: WorkspaceProjectIconContent?
}

/// 紧凑导航会话详情页三件式悬浮玻璃顶栏：
/// 左侧独立圆形返回按钮、中间独立居中标题胶囊（仅含工作区图标 + 单行截断标题）、右侧独立圆形更多菜单按钮。
/// 三者高度一致、垂直居中对齐，按系统版本自动采用 iOS 26 Liquid Glass、旧版 `.ultraThinMaterial` 或减少透明度实色。
struct PhoneSessionFloatingCapsuleHeader<MoreMenuContent: View>: View {
    private static var coordinateSpaceName: String { "phoneSessionFloatingHeader" }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let data: SessionNavigationTitleDisplayData
    let tokens: ThemeTokens
    let availableWidth: CGFloat
    let isMenuDisabled: Bool
    let draftSession: AgentSession?
    let onBack: () -> Void
    let onOpenOtherWorkspaceForDraft: (() -> Void)?
    let onMeasuredLayout: ((PhoneSessionFloatingHeaderLayoutSnapshot) -> Void)?
    private let moreMenuContent: MoreMenuContent

    @State private var measuredSnapshot = PhoneSessionFloatingHeaderLayoutSnapshot()

    init(
        data: SessionNavigationTitleDisplayData,
        tokens: ThemeTokens,
        availableWidth: CGFloat,
        isMenuDisabled: Bool,
        draftSession: AgentSession? = nil,
        onBack: @escaping () -> Void,
        onOpenOtherWorkspaceForDraft: (() -> Void)? = nil,
        onMeasuredLayout: ((PhoneSessionFloatingHeaderLayoutSnapshot) -> Void)? = nil,
        @ViewBuilder moreMenuContent: () -> MoreMenuContent
    ) {
        self.data = data
        self.tokens = tokens
        self.availableWidth = availableWidth
        self.isMenuDisabled = isMenuDisabled
        self.draftSession = draftSession
        self.onBack = onBack
        self.onOpenOtherWorkspaceForDraft = onOpenOtherWorkspaceForDraft
        self.onMeasuredLayout = onMeasuredLayout
        self.moreMenuContent = moreMenuContent()
    }

    private var centerCapsuleMaxWidth: CGFloat {
        PhoneSessionFloatingCapsuleMetrics.resolvedMaxWidth(containerWidth: availableWidth)
    }

    var body: some View {
        headerRowContainer
            .padding(.horizontal, PhoneSessionFloatingCapsuleMetrics.horizontalScreenMargin)
            .padding(.top, PhoneSessionFloatingCapsuleMetrics.topPadding)
            .padding(.bottom, PhoneSessionFloatingCapsuleMetrics.bottomPadding)
            .coordinateSpace(name: Self.coordinateSpaceName)
            .background {
                if onMeasuredLayout != nil {
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear { updateMeasuredContainerWidth(proxy.size.width) }
                            .onChange(of: proxy.size.width) { _, newWidth in
                                updateMeasuredContainerWidth(newWidth)
                            }
                    }
                }
            }
            // 隐藏系统导航栏后，登记悬浮顶栏下沿作为应用内顶部提示的保护边界，防止提示条压住顶栏。
            .inAppNoticeProtectedRegion()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("sessionDetail.floatingCapsuleHeader")
    }

    @ViewBuilder
    private var headerRowContainer: some View {
        if !reduceTransparency, #available(iOS 26.0, *) {
            // spacing: 0 让三件共享同一组 Liquid Glass 渲染通道，同时严格保持三块分离形状不粘连。
            GlassEffectContainer(spacing: 0) {
                headerRow
            }
        } else {
            headerRow
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 0) {
            backButton
                .background { frameReporter { updateMeasuredBackFrame($0) } }

            Spacer(minLength: PhoneSessionFloatingCapsuleMetrics.interItemSpacing)

            Group {
                if let draftSession, draftSession.isLocalDraft {
                    LocalDraftTargetMenuView(
                        session: draftSession,
                        style: .floatingCapsule(workspaceIcon: data.workspaceIcon, tokens: tokens),
                        onOpenOtherWorkspace: onOpenOtherWorkspaceForDraft
                    )
                } else {
                    centerTitleCapsule
                }
            }
            .background { frameReporter { updateMeasuredCenterFrame($0) } }
            .frame(maxWidth: centerCapsuleMaxWidth, alignment: .center)
            .layoutPriority(0)

            Spacer(minLength: PhoneSessionFloatingCapsuleMetrics.interItemSpacing)

            moreMenuButton
                .background { frameReporter { updateMeasuredMoreFrame($0) } }
        }
    }

    private var backButton: some View {
        Button(action: onBack) {
            WorkbenchChromeIcon(systemName: "chevron.backward")
                .foregroundStyle(tokens.primaryText.opacity(0.92))
                .frame(
                    width: PhoneSessionFloatingCapsuleMetrics.buttonSize,
                    height: PhoneSessionFloatingCapsuleMetrics.buttonSize
                )
                .contentShape(Circle())
                .modifier(
                    PhoneFloatingGlassChromeModifier(
                        shape: Circle(),
                        tokens: tokens,
                        colorScheme: colorScheme,
                        reduceTransparency: reduceTransparency,
                        interactive: true
                    )
                )
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .fixedSize()
        .layoutPriority(1)
        .accessibilityLabel(L10n.text("ui.return_to_previous_level"))
        .accessibilityIdentifier("sessionDetail.back")
    }

    private var centerTitleCapsule: some View {
        let hasIcon = data.workspaceIcon != nil
        let leadingPadding = hasIcon
            ? PhoneSessionFloatingCapsuleMetrics.centerCapsuleLeadingPaddingWithIcon
            : PhoneSessionFloatingCapsuleMetrics.centerCapsuleHorizontalPaddingTextOnly
        let trailingPadding = hasIcon
            ? PhoneSessionFloatingCapsuleMetrics.centerCapsuleTrailingPaddingWithIcon
            : PhoneSessionFloatingCapsuleMetrics.centerCapsuleHorizontalPaddingTextOnly

        return HStack(spacing: PhoneSessionFloatingCapsuleMetrics.iconTitleSpacing) {
            if let workspaceIcon = data.workspaceIcon {
                WorkspaceProjectIconTile(
                    content: workspaceIcon,
                    size: PhoneSessionFloatingCapsuleMetrics.workspaceIconSize,
                    tokens: tokens
                )
                .fixedSize()
            }

            Text(data.title)
                .font(.headline)
                .foregroundStyle(tokens.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.leading, leadingPadding)
        .padding(.trailing, trailingPadding)
        .padding(.vertical, PhoneSessionFloatingCapsuleMetrics.centerCapsuleVerticalPadding)
        .frame(minHeight: PhoneSessionFloatingCapsuleMetrics.minimumHeight)
        .clipShape(Capsule())
        .modifier(
            PhoneFloatingGlassChromeModifier(
                shape: Capsule(),
                tokens: tokens,
                colorScheme: colorScheme,
                reduceTransparency: reduceTransparency,
                interactive: false
            )
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(data.title)
        .accessibilityValue(data.accessibilityValue)
        .accessibilityIdentifier("sessionDetail.title")
    }

    private var moreMenuButton: some View {
        Menu {
            moreMenuContent
        } label: {
            WorkbenchChromeIcon(systemName: "ellipsis")
                .foregroundStyle(tokens.primaryText.opacity(0.92))
                .frame(
                    width: PhoneSessionFloatingCapsuleMetrics.buttonSize,
                    height: PhoneSessionFloatingCapsuleMetrics.buttonSize
                )
                .contentShape(Circle())
                .modifier(
                    PhoneFloatingGlassChromeModifier(
                        shape: Circle(),
                        tokens: tokens,
                        colorScheme: colorScheme,
                        reduceTransparency: reduceTransparency,
                        interactive: true
                    )
                )
        }
        .menuOrder(.fixed)
        .disabled(isMenuDisabled)
        .fixedSize()
        .layoutPriority(1)
        .accessibilityLabel(L10n.text("ui.options"))
        .accessibilityIdentifier("sessionDetail.more")
    }

    @ViewBuilder
    private func frameReporter(_ report: @escaping (CGRect) -> Void) -> some View {
        if onMeasuredLayout != nil {
            GeometryReader { proxy in
                let frame = proxy.frame(in: .named(Self.coordinateSpaceName))
                Color.clear
                    .onAppear { report(frame) }
                    .onChange(of: frame) { _, newFrame in
                        report(newFrame)
                    }
            }
        }
    }

    private func updateMeasuredContainerWidth(_ width: CGFloat) {
        guard measuredSnapshot.containerWidth != width else { return }
        measuredSnapshot.containerWidth = width
        emitMeasuredLayoutIfReady()
    }

    private func updateMeasuredBackFrame(_ frame: CGRect) {
        guard measuredSnapshot.backButtonFrame != frame else { return }
        measuredSnapshot.backButtonFrame = frame
        emitMeasuredLayoutIfReady()
    }

    private func updateMeasuredCenterFrame(_ frame: CGRect) {
        guard measuredSnapshot.centerCapsuleFrame != frame else { return }
        measuredSnapshot.centerCapsuleFrame = frame
        emitMeasuredLayoutIfReady()
    }

    private func updateMeasuredMoreFrame(_ frame: CGRect) {
        guard measuredSnapshot.moreButtonFrame != frame else { return }
        measuredSnapshot.moreButtonFrame = frame
        emitMeasuredLayoutIfReady()
    }

    private func emitMeasuredLayoutIfReady() {
        guard let onMeasuredLayout, measuredSnapshot.isComplete else { return }
        onMeasuredLayout(measuredSnapshot)
    }
}

/// 手机悬浮顶栏与底部玻璃输入卡共用的表面策略，便于单元测试核对各环境回退分支。
enum FloatingGlassChromeStyle: Equatable {
    case opaqueFallback
    case classicFrosted
    case liquidGlass
    case ultraThinMaterial

    static func resolve(
        interfaceStyle: ThemeInterfaceStyle = .glass,
        reduceTransparency: Bool,
        increasedContrast: Bool = false,
        supportsLiquidGlass: Bool
    ) -> Self {
        if reduceTransparency || increasedContrast {
            return .opaqueFallback
        }
        if interfaceStyle == .classic {
            return .classicFrosted
        }
        return supportsLiquidGlass ? .liquidGlass : .ultraThinMaterial
    }
}

/// 悬浮顶栏与底部输入框共用的统一材质修饰符：
/// 玻璃模式下 iOS 26 采用原生 Liquid Glass、旧系统采用 `.ultraThinMaterial`；
/// 经典模式下采用扁平磨砂 `.regularMaterial` + 细描边；
/// 开启减少透明度或增强对比度时退回实色表面以保持可读性。
struct PhoneFloatingGlassChromeModifier<ChromeShape: InsettableShape>: ViewModifier {
    let shape: ChromeShape
    let tokens: ThemeTokens
    let colorScheme: ColorScheme
    let reduceTransparency: Bool
    let interactive: Bool
    var increasedContrast: Bool = false
    var opaqueFillColor: Color? = nil
    var accentBorderColor: Color? = nil
    var accentBorderWidth: CGFloat = 0.75
    var opaqueBorderColor: Color? = nil
    var opaqueBorderWidth: CGFloat = 0.75

    @Environment(\.themeInterfaceStyle) private var interfaceStyle
    @Environment(\.pixelLength) private var pixelLength

    private var defaultOpaqueBorderColor: Color {
        colorScheme == .light
            ? Color.black.opacity(0.14)
            : Color.white.opacity(0.22)
    }

    private var defaultMaterialBorderColor: Color {
        colorScheme == .light
            ? Color.black.opacity(0.08)
            : Color.white.opacity(0.16)
    }

    func body(content: Content) -> some View {
        let glassColors = tokens.glassChromeColors
        if reduceTransparency || increasedContrast {
            let shadowOpacity: Double = increasedContrast
                ? 0.05
                : (colorScheme == .light ? 0.10 : 0.30)
            content
                .background(opaqueFillColor ?? tokens.elevatedSurface, in: shape)
                .overlay {
                    shape
                        .strokeBorder(
                            accentBorderColor ?? opaqueBorderColor ?? defaultOpaqueBorderColor,
                            lineWidth: accentBorderColor != nil ? accentBorderWidth : opaqueBorderWidth
                        )
                }
                .shadow(
                    color: Color.black.opacity(shadowOpacity),
                    radius: 8,
                    x: 0,
                    y: 3
                )
        } else if interfaceStyle == .classic {
            content
                .background(WorkbenchMaterial.surface, in: shape)
                .overlay {
                    shape
                        .strokeBorder(
                            accentBorderColor ?? defaultMaterialBorderColor,
                            lineWidth: accentBorderColor != nil ? accentBorderWidth : 0.75
                        )
                }
                .shadow(
                    color: Color.black.opacity(colorScheme == .light ? 0.07 : 0.22),
                    radius: 6,
                    x: 0,
                    y: 2
                )
        } else if #available(iOS 26.0, *) {
            content
                .glassEffect(
                    .regular.tint(glassColors?.tint).interactive(interactive),
                    in: shape
                )
                .overlay {
                    if let accentBorderColor {
                        shape.strokeBorder(accentBorderColor, lineWidth: accentBorderWidth)
                    } else if let glassColors {
                        shape.strokeBorder(glassColors.border, lineWidth: pixelLength)
                            .allowsHitTesting(false)
                    }
                }
        } else {
            content
                .background {
                    if let glassColors {
                        shape.fill(glassColors.tint)
                    }
                }
                .background(.ultraThinMaterial, in: shape)
                .overlay {
                    shape
                        .strokeBorder(
                            accentBorderColor ?? glassColors?.border ?? defaultMaterialBorderColor,
                            lineWidth: accentBorderColor != nil ? accentBorderWidth : (glassColors == nil ? 0.75 : pixelLength)
                        )
                }
                .shadow(
                    color: Color.black.opacity(colorScheme == .light ? 0.08 : 0.28),
                    radius: 10,
                    x: 0,
                    y: 4
                )
        }
    }
}

/// 隐藏系统导航栏后，确保 `NavigationStack` 底层 `UINavigationController` 仍保持系统原生交互式返回可用。
/// iOS 26 起系统同时使用 `interactivePopGestureRecognizer`（左缘）与
/// `interactiveContentPopGestureRecognizer`（内容区右滑）；当 `isNavigationBarHidden == true` 时，
/// UIKit 默认代理 `_UINavigationInteractiveTransition` 会通过 `_shouldInteractivePopGestureBeEnabled`
/// 拒绝这两条手势。这里仅在当前详情页位于栈顶时接管代理，保留系统原生转场动画、跟手进度与中途取消语义，
/// 并在离开栈顶或销毁时恢复系统原代理。
struct NavigationInteractivePopEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        uiViewController.attachIfPossible()
    }

    static func dismantleUIViewController(_ uiViewController: Controller, coordinator: ()) {
        uiViewController.restoreIfNeeded()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        private weak var observedNavigationController: UINavigationController?
        private weak var previousEdgeDelegate: (any UIGestureRecognizerDelegate)?
        private weak var previousContentDelegate: (any UIGestureRecognizerDelegate)?
        private var didOverrideDelegates = false

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil {
                restoreIfNeeded()
            } else {
                attachIfPossible()
            }
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            attachIfPossible()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            attachIfPossible()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            attachIfPossible()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            // 交互式右滑返回一旦开始，UIKit 就会立即触发 viewWillDisappear；
            // 此时不能提前恢复代理，否则中途松手取消后可能失去接管。
            transitionCoordinator?.notifyWhenInteractionChanges { [weak self] context in
                guard let self, context.isCancelled else { return }
                self.attachIfPossible()
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            guard let nav = observedNavigationController else { return }
            let stackEntry = stackEntryViewController(in: nav)
            let isStillTopOfStack = stackEntry != nil && nav.topViewController === stackEntry
            if isMovingFromParent || navigationController == nil || !isStillTopOfStack {
                restoreIfNeeded()
            }
        }

        func attachIfPossible() {
            guard let nav = navigationController else {
                return
            }
            if nav.viewControllers.count <= 1 {
                restoreIfNeeded()
                return
            }
            if let stackEntry = stackEntryViewController(in: nav),
               nav.topViewController !== stackEntry {
                restoreIfNeeded()
                return
            }

            if observedNavigationController !== nav {
                restoreIfNeeded()
                observedNavigationController = nav
                if let edgeGesture = nav.interactivePopGestureRecognizer,
                   !(edgeGesture.delegate is Controller) {
                    previousEdgeDelegate = edgeGesture.delegate
                }
                if #available(iOS 26.0, *),
                   let contentGesture = nav.interactiveContentPopGestureRecognizer,
                   !(contentGesture.delegate is Controller) {
                    previousContentDelegate = contentGesture.delegate
                }
                didOverrideDelegates = true
            }

            if let edgeGesture = nav.interactivePopGestureRecognizer {
                edgeGesture.delegate = self
                edgeGesture.isEnabled = true
            }
            if #available(iOS 26.0, *),
               let contentGesture = nav.interactiveContentPopGestureRecognizer {
                contentGesture.delegate = self
                contentGesture.isEnabled = true
            }
        }

        func restoreIfNeeded() {
            guard didOverrideDelegates,
                  let nav = observedNavigationController else {
                return
            }
            if let edgeGesture = nav.interactivePopGestureRecognizer,
               edgeGesture.delegate === self {
                edgeGesture.delegate = previousEdgeDelegate
            }
            if #available(iOS 26.0, *),
               let contentGesture = nav.interactiveContentPopGestureRecognizer,
               contentGesture.delegate === self {
                contentGesture.delegate = previousContentDelegate
            }
            didOverrideDelegates = false
            observedNavigationController = nil
            previousEdgeDelegate = nil
            previousContentDelegate = nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let nav = observedNavigationController ?? navigationController,
                  nav.viewControllers.count > 1,
                  nav.transitionCoordinator == nil else {
                return false
            }
            if let stackEntry = stackEntryViewController(in: nav),
               nav.topViewController !== stackEntry {
                return false
            }
            if let pan = gestureRecognizer as? UIPanGestureRecognizer {
                let translation = pan.translation(in: pan.view)
                let isRTL = nav.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
                let isEdgeGesture = gestureRecognizer === nav.interactivePopGestureRecognizer
                return Self.shouldBeginInteractivePop(
                    translation: translation,
                    isRTL: isRTL,
                    isEdgeGesture: isEdgeGesture
                )
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let nav = observedNavigationController ?? navigationController,
                  nav.viewControllers.count > 1 else {
                return false
            }
            if gestureRecognizer === nav.interactivePopGestureRecognizer {
                return true
            }
            return Self.shouldContentPopReceiveTouch(on: touch.view, boundedBy: nav.view)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard let nav = observedNavigationController ?? navigationController else {
                return false
            }
            // 左缘返回手势优先于列表滚动及其他平移手势，防止 List 抢占左缘右滑。
            if gestureRecognizer === nav.interactivePopGestureRecognizer,
               otherGestureRecognizer is UIPanGestureRecognizer {
                return true
            }
            return false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard let nav = observedNavigationController ?? navigationController else {
                return false
            }
            if #available(iOS 26.0, *),
               gestureRecognizer === nav.interactiveContentPopGestureRecognizer {
                if otherGestureRecognizer === nav.interactivePopGestureRecognizer {
                    return true
                }
                if let scrollView = otherGestureRecognizer.view as? UIScrollView,
                   otherGestureRecognizer === scrollView.panGestureRecognizer {
                    let isRTL = nav.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
                    return Self.shouldYieldToHorizontalScrollView(scrollView, isRTL: isRTL)
                }
            }
            return false
        }

        static func shouldBeginInteractivePop(
            translation: CGPoint,
            isRTL: Bool,
            isEdgeGesture: Bool
        ) -> Bool {
            let primaryDelta = isRTL ? -translation.x : translation.x
            guard primaryDelta >= 0 else { return false }
            if isEdgeGesture {
                return true
            }
            // 与 UIKit `_UINavigationInteractiveTransition.gestureRecognizerShouldBegin:` 保持一致：
            // 触发初期 translation 可能仍为 (0, 0)（由 `_UIParallaxTransitionPanGestureRecognizer`
            // 内部 hysteresis 与 `exceededYTranslation` 先行把关）；已有位移时要求水平分量不小于纵向，
            // 避免内容区手势劫持列表纵向滚动。
            return abs(translation.x) >= abs(translation.y)
        }

        static func shouldContentPopReceiveTouch(
            on touchedView: UIView?,
            boundedBy containerView: UIView?
        ) -> Bool {
            var current = touchedView
            while let view = current, view !== containerView {
                if view is UISlider || view is UISwitch {
                    return false
                }
                if let textField = view as? UITextField, textField.isFirstResponder {
                    return false
                }
                if let textView = view as? UITextView, textView.isEditable || textView.isSelectable {
                    return false
                }
                current = view.superview
            }
            return true
        }

        static func shouldYieldToHorizontalScrollView(
            _ scrollView: UIScrollView,
            isRTL: Bool
        ) -> Bool {
            guard scrollView.isScrollEnabled,
                  scrollView.contentSize.width > scrollView.bounds.width + 1 else {
                return false
            }
            if isRTL {
                let maxOffsetX = scrollView.contentSize.width
                    - scrollView.bounds.width
                    + scrollView.adjustedContentInset.right
                return scrollView.contentOffset.x < maxOffsetX - 1
            }
            let minOffsetX = -scrollView.adjustedContentInset.left
            return scrollView.contentOffset.x > minOffsetX + 1
        }

        private func stackEntryViewController(in nav: UINavigationController) -> UIViewController? {
            var current: UIViewController? = self
            while let candidate = current {
                if candidate.parent === nav {
                    return candidate
                }
                current = candidate.parent
            }
            return nil
        }
    }
}

/// 紧凑底栏选中 Tab 的非发布持久化盒子：
/// 仅在启动恢复时读一次，切 Tab 时静默写回 `UserDefaults`，不再通过 `@SceneStorage`
/// 驱动第二轮 `UnifiedWorkbenchShell.body` 全树失效。
@MainActor
final class CompactSelectedTabPersistenceBox {
    nonisolated static let defaultStorageKey = "workbench.compactSelectedTab.v1"

    private let defaults: UserDefaults
    private let storageKey: String
    private var cachedRawValue: String?
    private var hasLoaded = false

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = defaultStorageKey
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
    }

    func restoredTab(legacyRawValue: String? = nil) -> CompactWorkbenchTab? {
        if !hasLoaded {
            if let stored = defaults.string(forKey: storageKey),
               let storedTab = CompactWorkbenchTab(rawValue: stored) {
                cachedRawValue = storedTab.rawValue
            } else if let legacyRawValue,
                      let legacyTab = CompactWorkbenchTab(rawValue: legacyRawValue) {
                // 升级后首启一次性迁移旧版 @SceneStorage 值到 UserDefaults；后续切换只写 UserDefaults。
                cachedRawValue = legacyTab.rawValue
                defaults.set(legacyTab.rawValue, forKey: storageKey)
            } else {
                cachedRawValue = nil
            }
            hasLoaded = true
        }
        guard let cachedRawValue, !cachedRawValue.isEmpty else {
            return nil
        }
        return CompactWorkbenchTab(rawValue: cachedRawValue)
    }

    func record(_ tab: CompactWorkbenchTab) {
        let rawValue = tab.rawValue
        if hasLoaded, cachedRawValue == rawValue {
            return
        }
        cachedRawValue = rawValue
        hasLoaded = true
        defaults.set(rawValue, forKey: storageKey)
    }
}

/// 紧凑导航没有侧栏，跳过侧栏生命周期全量映射。
enum WorkbenchShellSidebarComputationPolicy {
    static func shouldComputeSidebarData(usesCompactNavigation: Bool) -> Bool {
        !usesCompactNavigation
    }

    static func sidebarLifecycleObservations(
        usesCompactNavigation: Bool,
        makeObservations: () -> [SessionLifecycleObservation]
    ) -> [SessionLifecycleObservation] {
        guard shouldComputeSidebarData(usesCompactNavigation: usesCompactNavigation) else {
            return []
        }
        return makeObservations()
    }
}

/// 交互返回和点击的副作用可能在下一轮主线程才执行，不能越过更新的点击、通知或切机。
@MainActor
struct WorkbenchNavigationLease {
    let selection: SessionSelectionLease
    private let revision: UInt64

    init(_ store: SessionStore) {
        selection = store.currentSelectionLease()
        revision = store.notificationNavigation.navigationRevision
    }

    func isCurrent(in store: SessionStore) -> Bool {
        selection.hostScope == store.appStore.activeHostScope
            && revision == store.notificationNavigation.navigationRevision
    }

    static func observe(
        _ event: WorkbenchNavigationEvent, origin: WorkbenchNavigationOrigin,
        from previous: WorkbenchNavigationState, commit: WorkbenchNavigationCommit, store: SessionStore
    ) {
        // 再点当前行也是一次明确选择。只忽略系统对未改变的 path/tab 的回写。
        if commit.state == previous, commit.effect == nil {
            guard case .open = event else { return }
        }
        store.notificationNavigation.observe(event, origin: origin)
        if origin == .user, case .open = event, case .selectSession = commit.effect {
            // 先预留点击意图，避免启动时晚到的默认工作区抢在选择任务之前提交。
            _ = store.reserveSelectionIntent()
        }
    }
}

/// 列表行可能在点击后被权威页替换或移除。所有直接打开请求按同一顺序核验，
/// 只有目标仍可选择时才同时发布详情和恢复路由。
@MainActor
struct WorkbenchSessionOpen {
    private let id: SessionID
    private let preferred: AgentSession?
    private let preview: AgentSession?
    private let searchOnly: Bool
    private let navigation: WorkbenchNavigationState
    private let lease: WorkbenchNavigationLease

    init?(
        effect: WorkbenchNavigationEffect?, preferred: AgentSession?,
        navigation: WorkbenchNavigationState, store: SessionStore
    ) {
        guard case let .selectSession(id) = effect else { return nil }
        self.id = id
        self.preferred = preferred?.id == id ? preferred : nil
        let row = self.preferred ?? store.sessionsByID[id]
        preview = row?.sessionIndexPreviewOrigin != nil ? row : nil
        searchOnly = store.sessionsByID[id] == nil && store.remoteSessionSearchResults.contains { $0.id == id }
        self.navigation = navigation
        lease = WorkbenchNavigationLease(store)
    }

    /// 已返回列表但返回副作用尚未执行时，新点的行也可能消失。此时仍须结束旧详情。
    func unfinishedReturn(from saved: WorkbenchRestorationRoute) -> WorkbenchNavigationCommit? {
        guard navigation.route.detailSessionID == nil, let id = saved.detailSessionID,
              id == lease.selection.sessionID else { return nil }
        return WorkbenchNavigationCommit(state: navigation, effect: .returnToSessionList)
    }

    func perform(
        in store: SessionStore, navigation current: WorkbenchNavigationState,
        missing: () -> Void = {}, present: () -> Void
    ) async {
        // 之前选择的回调可能刚清掉 pending，不应丢掉紧接着的新点击。
        guard lease.isCurrent(in: store), store.isSelectionLeaseCurrent(lease.selection),
              current.route == navigation.route, current.selection == navigation.selection,
              current.compactSelectedTab == navigation.compactSelectedTab,
              current.compactSessionPath == navigation.compactSessionPath,
              current.compactWorkspacePath == navigation.compactWorkspacePath else { return }
        // 侧栏只传 ID，远端搜索结果也可能仅存在于当前投影中。
        guard let row = preferred ?? store.openedWorkspaceSessionLibrarySessions.first(where: { $0.id == id }) else {
            missing()
            return
        }
        // 只在远端搜索中的候选被撤销后，即使调用方仍保留 preferred，也不能用它恢复详情。
        let candidate = preview ?? (searchOnly ? store.sessionsByID[id] : nil) ?? row
        if searchOnly, store.sessionsByID[id] == nil, !store.remoteSessionSearchResults.contains(candidate) {
            missing()
            return
        }
        // 收回目录时搜索行也可能刚从投影消失。先复核，未通过时不发布空详情或恢复路由。
        if candidate.sessionIndexPreviewOrigin != nil {
            guard store.sessionForExplicitSelection(candidate) != nil else {
                missing()
                return
            }
        } else if store.invalidatedSessionPreviewIDs.contains(id), !store.canRecoverSearchedPreview(candidate) {
            missing()
            return
        }
        present()
        await store.selectSession(candidate, ifCurrent: lease.selection)
    }
}

extension UnifiedWorkbenchShell {
    /// 外接键盘快捷键（#828）：⌘O / ⌘F 跳转，⌘1～9 侧栏前 9 条，⌘N 新建，⌘. 停止，⌘[ / ⌘] 前后会话。
    func keyboardCommandActions(layout: WorkbenchLayout) -> WorkbenchCommandActions {
        let now = Date()
        let sidebarShortcuts = sidebarShortcutCache.shortcuts(
            layout: layout,
            hasConfiguredHost: !appStore.hasNoConfiguredHost,
            sessionStore: sessionStore,
            now: now
        ) {
            makeSidebarMonitorSections(now: now)
        }
        let visibleID = navigationState.visibleSessionID(usesCompactNavigation: layout.usesCompactNavigation)
        let canStop = sessionStore.selectedSession.map { session in
            session.id == visibleID && session.isRunning && session.activeTurnID != nil
                && sessionStore.canControlSession(session) && !sessionStore.isStoppingSelectedTurn
        } ?? false
        let stopCurrentReply: (() -> Void)? = canStop ? { sessionStore.interruptSelectedTurn() } : nil
        return WorkbenchCommandActions(
            sidebarShortcuts: sidebarShortcuts,
            openJumpPanel: { isSessionJumpPanelPresented = true },
            openSession: { id in
                if !layout.usesCompactNavigation {
                    openWideSidebarSession(id, layout: layout)
                } else {
                    open(.session(id), source: .sessions, layout: layout)
                }
            },
            newSession: {
                if !layout.usesCompactNavigation, navigationState.selection == .workspaces {
                    startNewSessionInWideScope(source: nil)
                } else {
                    presentSheet(.newSession)
                }
            },
            stopCurrentReply: stopCurrentReply,
            goBack: sessionHistory.canGoBack ? { stepSessionHistory(back: true, layout: layout) } : nil,
            goForward: sessionHistory.canGoForward ? { stepSessionHistory(back: false, layout: layout) } : nil
        )
    }

    private func stepSessionHistory(back: Bool, layout: WorkbenchLayout) {
        var history = sessionHistory
        // 已归档的会话仍留在 sessions 里，只是从列表投影中隐藏；前后切换要一起跳过。
        let isAvailable: (SessionID) -> Bool = { id in
            !sessionStore.archivedSessionIDs.contains(id) && sessionStore.sessions.contains { $0.id == id }
        }
        let target = back ? history.goBack(isAvailable: isAvailable) : history.goForward(isAvailable: isAvailable)
        sessionHistory = history
        if let target {
            open(.session(target), source: .sessions, layout: layout)
        }
    }

    func applyNavigation(
        _ event: WorkbenchNavigationEvent,
        layout: WorkbenchLayout,
        preferredSession: AgentSession? = nil,
        origin: WorkbenchNavigationOrigin = .user
    ) {
        let commit = makeNavigationCommit(event, layout: layout, origin: origin)
        if let attempt = WorkbenchSessionOpen(
            effect: commit.effect, preferred: preferredSession, navigation: navigationState, store: sessionStore
        ) {
            Task {
                await attempt.perform(in: sessionStore, navigation: navigationState, missing: {
                    if let back = attempt.unfinishedReturn(from: restorationRoute) {
                        commitNonSelectionNavigation(back, layout: layout)
                    }
                }) {
                    commitVisualNavigation(commit)
                    persistNavigation(commit, layout: layout)
                }
            }
            return
        }
        commitVisualNavigation(commit)
        commitNonSelectionNavigation(commit, layout: layout)
    }

    /// 交互栈的视觉状态须在 Binding setter 内提交。返回等副作用延后到本轮事务结束。
    func applyInteractiveNavigation(
        _ event: WorkbenchNavigationEvent,
        lane: WorkbenchNavigationBindingScheduler.Lane,
        layout: WorkbenchLayout
    ) {
        navigationBindingScheduler.commit(
            on: lane,
            visualUpdate: {
                let commit = makeNavigationCommit(event, layout: layout)
                commitVisualNavigation(commit)
                let attempt = WorkbenchSessionOpen(
                    effect: commit.effect, preferred: nil, navigation: commit.state, store: sessionStore
                )
                return (commit, WorkbenchNavigationLease(sessionStore), attempt)
            },
            deferredSideEffect: { pending in
                let (commit, lease, attempt) = pending
                guard navigationState == commit.state, lease.isCurrent(in: sessionStore) else { return }
                guard let attempt else {
                    commitNonSelectionNavigation(commit, layout: layout)
                    return
                }
                Task {
                    await attempt.perform(in: sessionStore, navigation: navigationState, missing: {
                        // 栈已由系统先行提交；目标失效时回到来源页，不能留下空白详情。
                        let root: AppDestination = commit.state.route.rootPage == .sessions ? .sessions : .workspaces
                        applyNavigation(.open(root, source: nil), layout: layout)
                    }) {
                        persistNavigation(commit, layout: layout)
                    }
                }
            }
        )
    }

    private func makeNavigationCommit(
        _ event: WorkbenchNavigationEvent,
        layout: WorkbenchLayout,
        origin: WorkbenchNavigationOrigin = .user
    ) -> WorkbenchNavigationCommit {
        var nextState = navigationState
        let effect = nextState.reduce(
            event,
            usesCompactNavigation: layout.usesCompactNavigation,
            selectedSessionID: sessionStore.selectedSessionID,
            usesPhoneIntegratedBottomChrome: layout.usesPhoneIntegratedBottomChrome
        )
        let commit = WorkbenchNavigationCommit(state: nextState, effect: effect)
        WorkbenchNavigationLease.observe(event, origin: origin, from: navigationState, commit: commit, store: sessionStore)
        return commit
    }

    private func commitVisualNavigation(_ commit: WorkbenchNavigationCommit) {
        // 一个事件只提交一个本地导航状态，避免 NavigationStack 在同一帧接收多次 path 写入。
        if commit.state != navigationState {
            navigationState = commit.state
        }
    }

    private func persistNavigation(_ commit: WorkbenchNavigationCommit, layout: WorkbenchLayout) {
        if restorationRoute != commit.state.route {
            restorationRoute = commit.state.route
        }
        if layout.usesCompactNavigation {
            compactSelectedTabStorage.record(commit.state.compactCanvasMode.compactTab)
        }
    }

    private func commitNonSelectionNavigation(_ commit: WorkbenchNavigationCommit, layout: WorkbenchLayout) {
        persistNavigation(commit, layout: layout)
        if commit.effect == .returnToSessionList {
            sessionStore.returnToSessionList()
        }
    }

    @ToolbarContentBuilder
    func inspectorToolbarItem(
        layout: WorkbenchLayout,
        tokens: ThemeTokens
    ) -> some ToolbarContent {
        if layout.usesSheetInspectorNavigation, #available(iOS 26.0, *) {
            ToolbarItem(placement: .topBarTrailing) {
                inspectorToolbarButton(
                    layout: layout,
                    tokens: tokens,
                    source: .sessionToolbarInspector
                )
            }
            // 只有中等宽度的独立按钮是稳定锚点；attached Inspector 不参与 Sheet zoom。
            .matchedTransitionSource(
                id: InspectorPresentationSource
                    .sessionToolbarInspector
                    .transitionSourceID,
                in: presentationNamespace
            )
            // 按钮自带磨砂圆，系统共享玻璃必须关掉，否则是两层背景。
            .sharedBackgroundVisibility(.hidden)
        } else {
            // iOS 18–25 仍可打开 Inspector，只取消依赖新 Toolbar API 的 zoom 来源。
            workbenchChromeToolbarItem(placement: .topBarTrailing) {
                inspectorToolbarButton(
                    layout: layout,
                    tokens: tokens,
                    source: nil
                )
            }
        }
    }

    private func inspectorToolbarButton(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        source: InspectorPresentationSource?
    ) -> some View {
        workbenchToolbarIconButton(
            systemImage: "sidebar.right",
            accessibilityLabel: showingInspector
                ? L10n.text("ui.hide_details")
                : L10n.text("ui.show_details"),
            tokens: tokens,
            isActive: showingInspector
        ) {
            toggleInspector(layout: layout, source: source)
        }
        .accessibilityIdentifier("sessionDetail.inspector")
    }

    /// 顶栏图标按钮的统一形态：44pt 扁平磨砂圆，和工作区胶囊、侧栏控件同一档材质。
    /// 调用方必须把它放进 `workbenchChromeToolbarItem`（或自行 `sharedBackgroundVisibility(.hidden)`），
    /// 否则 iOS 26 的系统玻璃底板会叠在这层磨砂下面。
    func workbenchToolbarIconButton(
        systemImage: String,
        accessibilityLabel: String,
        tokens: ThemeTokens,
        isActive: Bool = false,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            // 磨砂圆只作为背景，不参与布局；外层 ToolbarItem 负责关掉
            // iOS 26 自动附加的系统玻璃底板。
            WorkbenchChromeIcon(systemName: systemImage)
                .workbenchToolbarChromeCircle(tokens: tokens)
        }
        .foregroundStyle(isActive ? tokens.tint(for: .active) : tokens.secondaryText)
        .disabled(isDisabled)
        .accessibilityLabel(accessibilityLabel)
    }

    func sessionNavigationTitleDisplayData(
        session: AgentSession?,
        usesSelectedSessionState: Bool,
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        now: Date,
        includesLiveElapsedInAccessibilityValue: Bool = true
    ) -> SessionNavigationTitleDisplayData {
        let showsStatus = usesSelectedSessionState && selectedSessionShowsNavigationStatus
        let subtitle = usesSelectedSessionState
            ? sessionTitleSubtitle(now: now)
            : SessionNavigationTitlePresentation.pendingSubtitle(session: session)
        let subtitleColor = usesSelectedSessionState
            ? sessionTitleSubtitleColor(tokens: tokens, now: now)
            : tokens.secondaryText
        let workspaceIcon: WorkspaceProjectIconContent? = {
            guard SessionNavigationTitlePresentation.showsWorkspaceIcon(
                layout: layout,
                projectID: session?.projectID
            ),
            let projectID = session?.projectID.trimmingCharacters(in: .whitespacesAndNewlines) else {
                return nil
            }
            return workspaceAppearanceStore.projectIconContent(
                profileID: appStore.activeHostScope.profileID,
                projectID: projectID
            )
        }()
        return SessionNavigationTitleDisplayData(
            title: session?.title ?? L10n.text("ui.session"),
            subtitle: subtitle,
            showsStatus: showsStatus,
            subtitleColor: subtitleColor,
            subtitleFont: SessionNavigationTitlePresentation.subtitleFont(
                layout: layout,
                themeStore: themeStore
            ),
            accessibilityValue: usesSelectedSessionState
                ? sessionTitleAccessibilityValue(
                    now: now,
                    includesLiveElapsed: includesLiveElapsedInAccessibilityValue
                )
                : subtitle,
            workspaceIcon: workspaceIcon
        )
    }

    func phoneSessionDetailFloatingCapsuleHeader<MoreMenuContent: View>(
        session: AgentSession?,
        canPresentSessionDetail: Bool,
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        onBack: @escaping () -> Void,
        onOpenOtherWorkspaceForDraft: (() -> Void)? = nil,
        @ViewBuilder moreMenuContent: @escaping () -> MoreMenuContent
    ) -> some View {
        // 中间胶囊仅展示工作区图标与单行标题，无秒级定时器；无障碍值改用不依赖冻结秒数的稳定状态与连接摘要，
        // 避免 VoiceOver 在长时间无状态变化时播报过期的运行时长（实时计时由底部实时状态行持续更新）。
        PhoneSessionFloatingCapsuleHeader(
            data: sessionNavigationTitleDisplayData(
                session: session,
                usesSelectedSessionState: canPresentSessionDetail,
                layout: layout,
                tokens: tokens,
                now: Date(),
                includesLiveElapsedInAccessibilityValue: false
            ),
            tokens: tokens,
            availableWidth: layout.containerWidth,
            isMenuDisabled: !canPresentSessionDetail,
            draftSession: session?.isLocalDraft == true ? session : nil,
            onBack: onBack,
            onOpenOtherWorkspaceForDraft: onOpenOtherWorkspaceForDraft,
            moreMenuContent: moreMenuContent
        )
    }

    func sessionDetailNavigationTitle(
        session: AgentSession?,
        usesSelectedSessionState: Bool,
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        now: Date
    ) -> some View {
        let data = sessionNavigationTitleDisplayData(
            session: session,
            usesSelectedSessionState: usesSelectedSessionState,
            layout: layout,
            tokens: tokens,
            now: now
        )
        let textAlignment: HorizontalAlignment = data.workspaceIcon == nil ? .center : .leading
        let titleStack = VStack(alignment: textAlignment, spacing: 1) {
            // 标题只保留一行当前任务；普通状态收进固定副标题槽，
            // 避免 running / idle 切换时把整条时间线向下推。
            Text(data.title)
                .font(.headline)
                .foregroundStyle(tokens.primaryText)
                .lineLimit(1)
                .truncationMode(.tail)

            HStack(spacing: 5) {
                if data.showsStatus {
                    Circle()
                        .fill(data.subtitleColor)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                }
                Text(data.subtitle)
                    .font(data.subtitleFont)
                    .foregroundStyle(data.subtitleColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .multilineTextAlignment(data.workspaceIcon == nil ? .center : .leading)

        return Group {
            if let workspaceIcon = data.workspaceIcon {
                HStack(spacing: 7) {
                    WorkspaceProjectIconTile(content: workspaceIcon, size: 22, tokens: tokens)
                    titleStack
                }
                .frame(maxWidth: layout.titleMaxWidth)
            } else {
                titleStack
                    .frame(width: layout.titleMaxWidth)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(data.title)
        .accessibilityValue(data.accessibilityValue)
        .accessibilityIdentifier("sessionDetail.title")
    }

    private func sessionTitleSubtitle(now: Date) -> String {
        guard let session = sessionStore.selectedSession else {
            return L10n.text("ui.session")
        }

        if selectedSessionShowsNavigationStatus {
            let status = session.displayStatus(foregroundActivity: sessionStore.selectedForegroundActivity)
            if let snapshot = sessionStore.selectedRuntimeActivitySnapshot {
                let elapsed = RuntimeActivityDisplay.compactClockDuration(
                    now.timeIntervalSince(snapshot.turnStartedAt)
                )
                return "\(status.title) · \(elapsed)"
            }
            return status.title
        }

        let project = session.project.trimmingCharacters(in: .whitespacesAndNewlines)
        return project.isEmpty ? session.displayStatus(foregroundActivity: sessionStore.selectedForegroundActivity).title : project
    }

    private func sessionTitleAccessibilityValue(
        now: Date,
        includesLiveElapsed: Bool = true
    ) -> String {
        guard let session = sessionStore.selectedSession else {
            return L10n.text("ui.session")
        }
        guard selectedSessionShowsNavigationStatus else {
            return sessionTitleSubtitle(now: now)
        }

        let status = session.displayStatus(foregroundActivity: sessionStore.selectedForegroundActivity)
        if includesLiveElapsed,
           let runtimeDisplay = RuntimeActivityDisplay.make(
               snapshot: sessionStore.selectedRuntimeActivitySnapshot,
               webSocketStatus: sessionStore.webSocketStatus,
               now: now
           ) {
            // 视觉副标题只留状态和时长；连接诊断仍完整提供给 VoiceOver。
            return "\(status.title) · \(runtimeDisplay.detailText)"
        }
        return Self.stableSessionTitleAccessibilityValue(
            statusTitle: status.title,
            webSocketStatus: sessionStore.webSocketStatus,
            hasRuntimeActivity: sessionStore.selectedRuntimeActivitySnapshot != nil
        )
    }

    /// 无秒级定时器场景（如 iPhone 三件式悬浮标题胶囊）的无障碍状态值：
    /// 仅暴露稳定的状态标题与非计时连接状态，避免播报停留在上次重算时的过期秒数。
    static func stableSessionTitleAccessibilityValue(
        statusTitle: String,
        webSocketStatus: WebSocketStatus,
        hasRuntimeActivity: Bool
    ) -> String {
        guard hasRuntimeActivity else {
            return statusTitle
        }
        switch webSocketStatus {
        case .connected:
            return statusTitle
        case .connecting:
            return "\(statusTitle) · \(L10n.text("ui.live_status_reconnecting"))"
        case .disconnected, .failed, .agyAdapterFailed:
            return "\(statusTitle) · \(L10n.text("ui.live_status_disconnected"))"
        case .terminated(let reason):
            return "\(statusTitle) · \(reason.title)"
        }
    }

    private var selectedSessionShowsNavigationStatus: Bool {
        guard let session = sessionStore.selectedSession else {
            return false
        }
        return session.isRunning ||
            sessionStore.selectedForegroundActivity != nil ||
            session.pendingApproval != nil ||
            session.status == SessionStatus.failed.rawValue ||
            session.status == SessionStatus.waitingForInput.rawValue ||
            session.status == SessionStatus.waitingForApproval.rawValue
    }

    private func sessionTitleSubtitleColor(tokens: ThemeTokens, now: Date) -> Color {
        guard selectedSessionShowsNavigationStatus else {
            return tokens.tertiaryText
        }
        if let runtimeDisplay = RuntimeActivityDisplay.make(
            snapshot: sessionStore.selectedRuntimeActivitySnapshot,
            webSocketStatus: sessionStore.webSocketStatus,
            now: now
        ) {
            return tokens.tint(for: runtimeDisplay.tone)
        }
        return selectedSessionStatusColor(tokens: tokens)
    }

    private func selectedSessionStatusColor(tokens: ThemeTokens) -> Color {
        guard let session = sessionStore.selectedSession else {
            return tokens.tertiaryText
        }
        switch session.displayStatus(foregroundActivity: sessionStore.selectedForegroundActivity).tone {
        case .active:
            return tokens.tint(for: .active)
        case .warning:
            return tokens.warning
        case .danger:
            return .red
        case .complete:
            return tokens.success
        case .neutral:
            return tokens.tertiaryText
        }
    }

}
