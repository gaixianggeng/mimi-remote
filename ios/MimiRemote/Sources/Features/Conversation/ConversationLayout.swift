import SwiftUI

/// 未缩放的排版基准。字体按渲染路径交给 ThemeStore 或 MarkdownStyle 缩放一次。
enum ConversationMetrics {
    static let bodySize: CGFloat = 18
    static let phoneComposerSize: CGFloat = 16
    static let commentarySize: CGFloat = 16
    static let metadataSize: CGFloat = 14

    static let libraryRowHeight: CGFloat = 64
    static let sectionSpacing: CGFloat = 20
    static let phoneInset: CGFloat = 20
    static let textLineSpacing: CGFloat = 6
    static let paragraphSpacing: CGFloat = 16
    static let turnSpacing: CGFloat = 24
    // 尾部定位行不承载消息。露出一半时判定可见，保留 4pt 的贴底容差。
    static let timelineTailSentinelHeight: CGFloat = 8
    static let bubbleHorizontalPadding: CGFloat = 16
    static let bubbleVerticalPadding: CGFloat = 12

    static let collapsedComposerHeight = CompactBottomDockMetrics.controlSize
    static let composerSpacing: CGFloat = 8
    static let pillHeight: CGFloat = 32
    static let hitTarget: CGFloat = 44
}

/// SwiftUI 与 TextKit 都按当前窗口的动态字体计算正文。App 内的字体偏好在最终渲染时应用一次。
struct ConversationTypography: DynamicProperty {
    @ScaledMetric(relativeTo: .body) var bodySize = ConversationMetrics.bodySize

    func composerSize(phone: Bool) -> CGFloat {
        phone ? bodySize * ConversationMetrics.phoneComposerSize / ConversationMetrics.bodySize : bodySize
    }

    func scale(preference: Double) -> Double {
        preference * Double(bodySize / ConversationMetrics.bodySize)
    }
}

struct ConversationLayout: Equatable {
    let horizontalInset: CGFloat
    let composerHorizontalInset: CGFloat
    let messageSideSpacer: CGFloat
    let assistantSideSpacer: CGFloat
    let composerAvailableWidth: CGFloat
    let composerMaxWidth: CGFloat
    let composerTopPadding: CGFloat
    let composerBottomPadding: CGFloat
    let userBubbleMaxWidth: CGFloat
    let assistantBubbleMaxWidth: CGFloat
    let systemMaxWidth: CGFloat
    let runtimeCardMaxWidth: CGFloat
    let emptyStateMaxWidth: CGFloat

    var messageRowInsets: EdgeInsets {
        let halfGap = ConversationMetrics.paragraphSpacing / 2
        return EdgeInsets(top: halfGap, leading: horizontalInset, bottom: halfGap, trailing: horizontalInset)
    }

    func timelineRowInsets(
        at index: Int,
        in rows: [ConversationTimelineItem],
        hasTimestamp: Bool
    ) -> EdgeInsets {
        let item = rows[index]
        guard !item.isActivityStep else { return processStepRowInsets }
        var insets = messageRowInsets
        guard index > 0 else { return insets }
        let previous = rows[index - 1]
        let previousBottom = previous.isActivityStep ? processStepRowInsets.bottom : messageRowInsets.bottom
        if hasTimestamp {
            // 时间分隔上下平分轮次间距，分隔下方的一半由 VStack 提供。
            insets.top = ConversationMetrics.turnSpacing / 2 - previousBottom
        } else {
            // 文件入口跟随所属回合，不为布局改变投影模型或行 ID。
            let priorTurn: ConversationTimelineItem
            if case .fileChanges = previous, index >= 2 {
                priorTurn = rows[index - 2]
            } else {
                priorTurn = previous
            }
            if item.startsNewTurn(after: priorTurn) {
                insets.top = ConversationMetrics.turnSpacing - previousBottom
            }
        }
        return insets
    }

    /// 展开后的过程步骤连成一张紧凑列表：不叠加消息级间距，行距由步骤行自身决定。
    var processStepRowInsets: EdgeInsets {
        EdgeInsets(top: 0, leading: horizontalInset, bottom: 0, trailing: horizontalInset)
    }

    /// 紧凑指标 = 输入框档位不是宽档（#835）。只看宽度，不再看 size class；
    /// 宽度未知时 compact size class 视作窄档。
    static func usesCompactComposerMetrics(
        availableWidth: CGFloat?,
        horizontalSizeClass: UserInterfaceSizeClass?
    ) -> Bool {
        ComposerLayoutTier.resolve(
            width: availableWidth,
            previousBase: nil,
            dynamicTypeSize: .large,
            fallsBackToNarrow: horizontalSizeClass == .compact
        ) != .wide
    }

    static func compactComposerShowsFastModeIndicator(
        usesCompactMetrics: Bool,
        isFastModeSelected: Bool
    ) -> Bool {
        isFastModeSelected && !usesCompactMetrics
    }

    static func compactComposerModelTitleMaxWidth(availableWidth: CGFloat?) -> CGFloat {
        guard let availableWidth else { return 36 }
        if availableWidth < 300 { return 36 }
        if availableWidth < 340 { return 48 }
        if availableWidth < 360 { return 64 }
        // 标准 iPhone 宽度优先展示「5.6 Sol High」短标签；固定上限继续约束
        // 服务端可能返回的冗长标题，避免模型控件挤压语音和发送主行动。
        return 88
    }

    init(
        containerWidth: CGFloat,
        horizontalSizeClass: UserInterfaceSizeClass?,
        safeAreaInsets: EdgeInsets = EdgeInsets()
    ) {
        // NavigationSplitView 的 detail 在 iPad 横屏下可能仍收到整窗宽度提案，侧栏宽度则体现在
        // leading safe area 中。所有会话轨道必须按真实可见宽度计算，否则 composer 会伸到屏幕外。
        let visibleContainerWidth = max(
            0,
            containerWidth - safeAreaInsets.leading - safeAreaInsets.trailing
        )
        let isCompactWidth = horizontalSizeClass == .compact || visibleContainerWidth < 560
        let isWideCompact = horizontalSizeClass == .compact && visibleContainerWidth >= 600
        let isVeryCompactWidth = visibleContainerWidth < 360
        let isTightPadWidth = visibleContainerWidth < 820

        // 与会话库 20pt 的卡片轨道接近，同时给 320/344pt 极窄屏保留必要内容宽度。
        horizontalInset = isCompactWidth
            ? (isVeryCompactWidth ? 12 : ConversationMetrics.phoneInset)
            : (isTightPadWidth ? 16 : 24)
        // iPhone 的 Composer 是底部功能层，不应被正文轨道的页边距继续收窄。
        // 只放宽输入卡，不改变消息行长和左右身份感。
        composerHorizontalInset = isCompactWidth ? (isVeryCompactWidth ? 6 : 8) : horizontalInset
        messageSideSpacer = isCompactWidth ? 12 : (isTightPadWidth ? 24 : 56)
        // 常规手机上文档用满两侧页边距之间的宽度，用户气泡仍保留左侧缩进。
        assistantSideSpacer = isCompactWidth && !isVeryCompactWidth ? 0 : messageSideSpacer
        composerAvailableWidth = max(240, visibleContainerWidth - composerHorizontalInset * 2)
        // iPhone 横屏仍然是 compact size class，但不应该把输入卡拉满整条长边。
        // 居中的宽度上限同时缩短正文行长，并给系统返回手势留出清晰的边缘空间。
        composerMaxWidth = isWideCompact
            ? min(680, composerAvailableWidth)
            : (isCompactWidth ? .infinity : min(940, max(360, composerAvailableWidth)))
        composerTopPadding = isCompactWidth ? 10 : 12
        // safeAreaInset 已经负责系统手势区；这里只保留卡片与安全区之间的轻量呼吸感，
        // 避免两层底距叠加后让输入卡看起来悬得过高。
        composerBottomPadding = isCompactWidth ? 0 : 8

        // 气泡宽度按实际容器收缩，保留左右身份感，同时避免 iPhone/mini 竖屏横向溢出。
        let rowAvailableWidth = max(240, visibleContainerWidth - horizontalInset * 2 - messageSideSpacer)
        userBubbleMaxWidth = min(isCompactWidth ? 420 : 560, rowAvailableWidth)
        let assistantWidthCap: CGFloat = isWideCompact ? 660 : (isCompactWidth ? 520 : (isTightPadWidth ? 700 : 760))
        let assistantWidth = max(240, visibleContainerWidth - horizontalInset * 2 - assistantSideSpacer)
        assistantBubbleMaxWidth = min(assistantWidthCap, assistantWidth)
        systemMaxWidth = min(520, max(240, visibleContainerWidth - horizontalInset * 2))
        runtimeCardMaxWidth = min(560, max(260, visibleContainerWidth - horizontalInset * 2))
        emptyStateMaxWidth = min(420, max(260, visibleContainerWidth - horizontalInset * 2))
    }
}
