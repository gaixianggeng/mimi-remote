import SwiftUI

/// 会话行的几何档位。
///
/// 只保留 `compact` 与 `table` 两档：`rail` 曾经为侧栏准备，但 `resolved` 从不返回它、
/// 也没有任何调用点显式传入，留着只会让人以为侧栏复用了这个组件（侧栏有自己的
/// `ProjectSidebarView.SessionRow`）。
///
/// 两档共用字号与最小行高。
enum SessionIndexRowDensity: Equatable {
    case compact
    case table

    var horizontalPadding: CGFloat {
        switch self {
        case .compact: 12
        case .table: 14
        }
    }

    /// 标题与元数据行之间的间距。比行与行之间的留白小得多，两行才会读成一个整体。
    var contentSpacing: CGFloat { 4 }

    /// 前导槽。宽度恒定预留，标题因此在所有行上落在同一条竖线上。
    ///
    /// 与设置行的图标槽同宽（`SettingsLayoutMetrics.iconSlot`，#563）。设置行装进卡片后
    /// 图标到文字多留 4pt（#615），会话与工作区的行文字仍落在同一条竖线上。
    var stateGutterWidth: CGFloat { 24 }

    /// 来源图标的绘制尺寸，在前导槽里居中。
    static let runtimeIconSize: CGFloat = 14

    /// 前导槽左缘到来源图标的距离。
    static var runtimeIconInset: CGFloat { (compact.stateGutterWidth - runtimeIconSize) / 2 }

    /// 几何图形左侧的未读点向前探出槽位的距离。层级线也要让出这段空间。
    var geometricUnreadInset: CGFloat { self == .table ? 10 : 9 }

    /// 状态字形在槽内的绘制尺寸，比槽略小以便居中。
    var stateGlyphSize: CGFloat { 16 }

    var stateGutterSpacing: CGFloat {
        switch self {
        case .compact: 8
        case .table: 10
        }
    }

    /// 分组标题与会话标题对齐；工作区按单运行时筛选时没有前导图标。
    func titleInset(showsRuntime: Bool) -> CGFloat {
        horizontalPadding + (showsRuntime ? stateGutterWidth + stateGutterSpacing : 0)
    }

    /// 无来源图标时，6pt 未读点占用标题前的内边距，派生会话的连接线停在点前。
    static let unreadInset: CGFloat = 9

    /// 第二行末端的分支列宽度，也是工作区名称的宽度上限。
    ///
    /// 分支只是丰富信息、不是判断依据，因此紧凑宽度刻意压到可用宽度的四分之一上下：
    /// 116pt 在 iPhone 上会把分支图标顶到行的正中间，读起来像是一列主要信息。
    var identityColumnWidth: CGFloat {
        switch self {
        case .compact: 92
        case .table: 180
        }
    }

    /// 宽屏优先表格密度；辅助功能字号必须回退紧凑布局，避免固定列截断状态和时间。
    static func resolved(
        prefersTable: Bool,
        dynamicTypeSize: DynamicTypeSize
    ) -> SessionIndexRowDensity {
        prefersTable && !dynamicTypeSize.isAccessibilitySize ? .table : .compact
    }

    /// 会话 tab 与工作区共用的宽度判据。
    ///
    /// 过去两边各用一套信号——会话 tab 读页面身份 (`prefersSessionTableDensity`)、
    /// 工作区量实际宽度——同一个窗口宽度可能得到两个不同的密度答案，Split View
    /// 拖动过程中尤其明显。判据必须只有一个。
    /// 阈值必须把手机和窄分栏留在 compact 一侧。
    ///
    /// 曾经取 360，结果 393pt 的 iPhone 落进 `.table`：那一档用 180pt 的定宽身份列，
    /// 在手机上接近半行宽度，分支被顶到行的正中间、摘要被压成两三个字。
    /// 600 复现了页面身份时代的意图——iPhone 390 与分栏 375 走 compact，
    /// iPad mini 竖屏 744 及以上走 table。
    static let tableWidthThreshold: CGFloat = 600

    static func resolved(
        availableWidth: CGFloat,
        dynamicTypeSize: DynamicTypeSize
    ) -> SessionIndexRowDensity {
        resolved(
            prefersTable: availableWidth >= tableWidthThreshold,
            dynamicTypeSize: dynamicTypeSize
        )
    }
}

struct SessionRuntimePresentation: Equatable {
    enum Kind: String {
        case codex
        case claude
        case antigravity = "agy"
        case deepSeek = "deepseek"
        case pi
    }

    let kind: Kind

    init(session: AgentSession) {
        self.init(runtimeProvider: session.runtimeProvider, source: session.source)
    }

    init(runtimeProvider: String?, source: String) {
        let provider = CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider?.trimmedNonEmpty ?? source)
        kind = Kind(rawValue: provider) ?? .codex
    }

    private init(kind: Kind) {
        self.kind = kind
    }

    static func listPresentation(for session: AgentSession) -> Self? {
        // 仅有明确但未识别的 provider 才显示未知。旧会话仍按来源决定标记。
        guard let explicitProvider = session.runtimeProvider?.trimmedNonEmpty else {
            return Self(session: session)
        }
        let provider = CodexAppServerSessionRuntime.normalizedRuntimeProvider(explicitProvider)
        return Kind(rawValue: provider).map(Self.init(kind:))
    }

    static func listAccessibilityTitle(for session: AgentSession) -> String {
        listPresentation(for: session)?.title
            ?? L10n.format("ui.labeled_value", L10n.text("ui.runtime"), L10n.text("ui.unknown"))
    }

    var title: String {
        switch kind {
        case .codex:
            return L10n.text("ui.runtime_default")
        case .claude:
            return L10n.text("ui.runtime_optional")
        case .antigravity:
            return "Antigravity"
        case .deepSeek:
            return "DeepSeek"
        case .pi:
            return "Pi"
        }
    }

    /// 宽屏方案 1 右侧元数据用的精简助手标签（替代含义模糊的 `Other`）。
    var compactBadgeTitle: String {
        switch kind {
        case .codex:
            return "Codex"
        case .claude:
            return "Claude"
        case .antigravity:
            return "Agy"
        case .deepSeek:
            return "DeepSeek"
        case .pi:
            return "Pi"
        }
    }

    var brandMark: RuntimeBrandMark {
        switch kind {
        case .codex:
            return .openAI
        case .claude:
            return .claude
        case .antigravity:
            return .antigravity
        case .deepSeek:
            return .deepSeek
        case .pi:
            return .pi
        }
    }
}

/// 未读只是一条历史结果的轻量提示，不承担进行状态，也不参与点击命中区域。
/// 视觉点隐藏给 VoiceOver，完整语义由会话行的 accessibilityValue 提供。
///
/// 会话行本身已经改用合并后的 `SessionRowStateGlyph`；这个组件保留给侧栏
/// (`ProjectSidebarView`) 继续使用。
struct SessionUnreadIndicator: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Circle()
            .fill(tokens.primaryAction)
            .frame(width: 7, height: 7)
            .overlay {
                Circle()
                    .stroke(tokens.background.opacity(0.72), lineWidth: 0.75)
            }
            .fixedSize()
            .accessibilityHidden(true)
    }
}

/// 会话行前导槽里那一枚字形所表达的状态。
///
/// 过去这些信息散落在三个位置：左侧导轨（只画失败/等待，普通行恒空）、第二行的状态
/// 图标、第一行末尾的未读点。未读点尤其糟——它跟在变宽的时间后面，每行落在不同的
/// 横坐标上，根本没法当成一列来扫。
///
/// 合并成一枚字形放在固定横坐标上之后，顺着一条竖线就能读完整列状态。
enum SessionRowState: Equatable {
    case failed
    case waiting
    case running
    case unread

    /// 优先级：失败 > 等待 > 运行中 > 未读。一行只画一枚，越需要人介入的越靠前。
    static func resolve(
        status: AgentSessionDisplayStatus,
        isUnread: Bool
    ) -> SessionRowState? {
        switch status.tone {
        case .danger:
            return .failed
        case .warning:
            return .waiting
        case .active:
            return .running
        case .complete, .neutral:
            return isUnread ? .unread : nil
        }
    }
}

/// 会话行前导槽放什么。
///
/// - 会话 tab 汇集多种来源，未读小点在来源图标正下方居中。
/// - 工作区顶部已经按 Codex / Claude 筛选，每行来源都一样，不画前导槽（`.none`），
///   标题直接与分组标题对齐。
/// - `.state` 是旧式详细行，槽里放会话状态字形。
enum SessionIndexRowLeadingSlot: Equatable {
    case state
    case runtimeIcon
    case geometricGlyph
    case none
}

/// 身份槽没有可展示分支时使用什么信息。
///
/// 会话 tab 跨项目，项目名是必要身份；工作区已经固定项目，目录末段更能区分不同 worktree。
enum SessionIndexRowIdentityFallback: Equatable {
    case project
    case directory
    /// 当前列表只有一个项目时，身份已由页面上下文说明。
    case none
}

/// 前导状态字形。需要处理与运行中的状态保留独立形状；
/// 未读只用小点与 VoiceOver 文案提示，不改变整行标题的视觉权重。
struct SessionRowStateGlyph: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let state: SessionRowState?
    let size: CGFloat
    /// 无状态时是否画一枚灰色空心环兜底。
    ///
    /// 这一列要能当作小节标题的基准线，前提是它**每一行都有东西**——否则整段完成态
    /// 会话会让标题悬在空白左边。系统之外的参照是 Linear：待办行同样画一枚空心灰环，
    /// 那一列因此从不缺席。
    var drawsIdlePlaceholder = false

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let animatesRunningRing = Self.shouldAnimate(state: state, reduceMotion: reduceMotion)

        Group {
            switch state {
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .font(themeStore.uiFont(size: size, weight: .semibold))
                    .foregroundStyle(Color.red)
            case .waiting:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(themeStore.uiFont(size: size - 1, weight: .semibold))
                    .foregroundStyle(tokens.warning)
            case .running:
                // 旋转角度只由当前时间决定，不从 onAppear 反复提交 repeatForever。
                // 行视图即使被列表重复复用，也始终只有一个动画时间源，不会叠加加速；
                // 按 D7 限频 30fps（对齐 ConversationLiveStatusRow），降低运行态列表重绘频率。
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animatesRunningRing)) { context in
                    Circle()
                        .trim(from: 0.08, to: 0.86)
                        .stroke(
                            tokens.primaryAction,
                            style: StrokeStyle(lineWidth: 2, lineCap: .round)
                        )
                        .rotationEffect(
                            .degrees(
                                Self.runningRotation(
                                    at: context.date,
                                    animates: animatesRunningRing
                                )
                            )
                        )
                        .frame(width: size, height: size)
                }
            case .unread:
                Circle()
                    .fill(tokens.sessionUnreadAccent)
                    .frame(width: 6, height: 6)
            case nil:
                if drawsIdlePlaceholder {
                    // 虚线环。和"运行中"那枚缺口环的区别落在**形状**上，而不是靠颜色深浅——
                    // 虚实之分即使在色觉障碍或纯灰度下也读得出来，这是细一档描边做不到的。
                    //
                    // 描边不能再细了：1.25pt 配 border 色在实机上糊成一团灰雾，读不出是个环。
                    // 这一列是小节标题的基准线，它必须看得清才立得住。
                    Circle()
                        .strokeBorder(
                            tokens.tertiaryText,
                            style: StrokeStyle(lineWidth: 1.75, dash: [2, 2.5])
                        )
                        .frame(width: size - 2, height: size - 2)
                } else {
                    Color.clear
                }
            }
        }
        // 宽度恒定：普通行也占同样的槽位，标题才不会因为有没有状态而左右跳。
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    static let runningCycleDuration = 0.9

    static func runningRotation(at date: Date, animates: Bool) -> Double {
        guard animates else { return 0 }

        let elapsedInCycle = date.timeIntervalSinceReferenceDate
            .truncatingRemainder(dividingBy: runningCycleDuration)
        return elapsedInCycle / runningCycleDuration * 360
    }

    static func shouldAnimate(
        state: SessionRowState?,
        reduceMotion: Bool
    ) -> Bool {
        state == .running && !reduceMotion
    }
}

/// 会话列表里的运行时标识使用中性胶囊承载品牌图标和名称。
/// 它需要比普通元数据更容易扫读，但不能抢过会话标题和需要处理的状态。
struct SessionRuntimeBadge: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    let presentation: SessionRuntimePresentation
    var compact = false

    init(session: AgentSession, compact: Bool = false) {
        presentation = SessionRuntimePresentation(session: session)
        self.compact = compact
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let iconSize: CGFloat = compact ? 10 : 12

        HStack(spacing: compact ? 3 : 4) {
            RuntimeBrandMarkIcon(mark: presentation.brandMark, size: iconSize)

            Text(presentation.title)
                .lineLimit(1)
        }
        .font(themeStore.uiFont(size: compact ? 9 : 10, weight: .medium))
        .foregroundStyle(tokens.secondaryText)
        .padding(.horizontal, compact ? 5 : 6)
        .padding(.vertical, compact ? 1.5 : 2)
        .background(tokens.elevatedSurface.opacity(0.76), in: Capsule())
        .overlay {
            Capsule()
                .stroke(tokens.border.opacity(0.54), lineWidth: 0.5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(presentation.title)
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// 混合列表的助手名由行级 VoiceOver 标签完整朗读。
private struct SessionListAssistantBadge: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    let title: String

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Text(title)
            .font(themeStore.uiFont(size: 9.5, weight: .medium))
            .foregroundStyle(tokens.secondaryText)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                tokens.elevatedSurface.opacity(0.56),
                in: Capsule()
            )
            .overlay {
                Capsule()
                    .stroke(tokens.border.opacity(0.44), lineWidth: 0.5)
            }
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityHidden(true)
    }
}

/// 等待回复/确认的轻量圆环问号图标：右上角开口嵌入暖琥珀提示点，与右轨时间戳同宽对齐。
struct SessionAwaitingReplyIcon: View {
    let size: CGFloat
    let strokeColor: Color
    let dotColor: Color

    var body: some View {
        let ringLineWidth = max(1.2, size * 0.082)
        let dotDiameter = max(4.5, size * 0.285)
        let radius = (size - ringLineWidth) / 2
        // SwiftUI 坐标系 y 轴向下：-42° 落在右上角，与 [-70°, -14°] 的圆弧缺口居中对齐。
        let dotAngle = Angle.degrees(-42)
        let dotRadius = radius * 1.04

        ZStack {
            Canvas { context, canvasSize in
                let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
                var arc = Path()
                arc.addArc(
                    center: center,
                    radius: radius,
                    startAngle: .degrees(-14),
                    endAngle: .degrees(290),
                    clockwise: false
                )
                context.stroke(
                    arc,
                    with: .color(strokeColor),
                    style: StrokeStyle(lineWidth: ringLineWidth, lineCap: .round)
                )
            }

            Image(systemName: "questionmark")
                .font(.system(size: size * 0.50, weight: .medium))
                .foregroundStyle(strokeColor)

            Circle()
                .fill(dotColor)
                .frame(width: dotDiameter, height: dotDiameter)
                .offset(
                    x: cos(dotAngle.radians) * dotRadius,
                    y: sin(dotAngle.radians) * dotRadius
                )
        }
        .frame(width: size, height: size)
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// 置顶属于用户主动设置的稳定状态，用品牌紫实底与白色钉子提升扫读辨识度。
/// 组件统一服务规划 Tab、工作区最近规划和侧栏，避免三个入口各自使用不同强调方式。
struct SessionPinnedBadge: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    var compact = false

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        // 色块只承担置顶强调，不应比同一列表中的运行时图标更抢眼。
        let side: CGFloat = compact ? 14 : 17
        let cornerRadius: CGFloat = compact ? 4 : 5

        Image(systemName: "pin.fill")
            .font(themeStore.uiFont(size: compact ? 7 : 8, weight: .bold))
            .foregroundStyle(tokens.primaryActionForeground)
            .frame(width: side, height: side)
            .background(
                tokens.primaryAction,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(tokens.primaryActionForeground.opacity(0.18), lineWidth: 0.5)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.text("ui.pinned"))
            .fixedSize()
    }
}

/// 使用 Codex 与 Claude Code 桌面端都采用的经典三节点分支拓扑。
/// 自绘可以避免 SF Symbol 的三角轮廓，同时维持小尺寸下的圆角描边与清晰度。
struct SessionBranchIcon: View {
    let size: CGFloat

    var body: some View {
        SessionBranchGlyph()
            .stroke(
                style: StrokeStyle(
                    lineWidth: max(0.75, size * 0.08125),
                    lineCap: .round,
                    lineJoin: .round
                )
            )
            .frame(width: size, height: size)
            .fixedSize()
    }
}

private struct SessionBranchGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let origin = CGPoint(
            x: rect.midX - side / 2,
            y: rect.midY - side / 2
        )
        let point: (CGFloat, CGFloat) -> CGPoint = { x, y in
            CGPoint(x: origin.x + side * x, y: origin.y + side * y)
        }
        let nodeRadius = side * 0.11875
        let upperNode = point(0.296875, 0.234375)
        let lowerNode = point(0.296875, 0.765625)
        let branchNode = point(0.75, 0.65625)

        var path = Path()
        for center in [upperNode, lowerNode, branchNode] {
            path.addEllipse(
                in: CGRect(
                    x: center.x - nodeRadius,
                    y: center.y - nodeRadius,
                    width: nodeRadius * 2,
                    height: nodeRadius * 2
                )
            )
        }

        path.move(to: point(0.296875, 0.353125))
        path.addLine(to: point(0.296875, 0.646875))
        path.move(to: point(0.296875, 0.40625))
        path.addCurve(
            to: point(0.63125, 0.65625),
            control1: point(0.296875, 0.5875),
            control2: point(0.44375, 0.65625)
        )
        return path
    }
}

/// 会话行的按压反馈。会话 tab 与工作区共用同一套扁平行语言，按压手感也必须是同一份，
/// 否则同一个对象在两页里连"按下去什么感觉"都不一样。
struct SessionIndexRowButtonStyle: ButtonStyle {
    let pressedFill: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                if configuration.isPressed {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(pressedFill.opacity(0.72))
                        .padding(.vertical, 3)
                }
            }
            .opacity(configuration.isPressed ? 0.82 : 1)
    }
}

/// 会话库与工作区共用同一种会话行：来源图标 + 标题 + 时间（宽屏 iPad 多一行摘要）。
/// 同一个对象在两页里长得不一样，是四个 Tab 读起来像两个系统的原因之一（#563）。
struct SessionIndexRow: View {
    /// 来源标记与标题首行居中对齐。摘要、状态换行和目录提示都不参与这条对齐线。
    private enum TitleCenter: AlignmentID {
        static func defaultValue(in dimensions: ViewDimensions) -> CGFloat {
            dimensions[VerticalAlignment.center]
        }
    }

    /// 会话列表、工作区与加载骨架共用下限，换行或放大字号时允许增高。
    static let libraryRowMinimumHeight = ConversationMetrics.libraryRowHeight
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.calendar) private var environmentCalendar
    @Environment(\.locale) private var environmentLocale
    @Environment(\.timeZone) private var environmentTimeZone
    /// 先跟随系统 Dynamic Type，再由 ThemeStore 叠加应用内比例。
    @ScaledMetric(relativeTo: .body) private var titlePointSize = ConversationMetrics.bodySize
    @ScaledMetric(relativeTo: .subheadline) private var previewPointSize: CGFloat = 15
    @ScaledMetric(relativeTo: .footnote) private var metadataPointSize = ConversationMetrics.metadataSize
    @ScaledMetric(relativeTo: .footnote) private var timestampPointSize: CGFloat = 13
    @ScaledMetric(relativeTo: .footnote) private var statusIconPointSize: CGFloat = 10
    @ScaledMetric(relativeTo: .caption) private var compactStatusPillFontSize: CGFloat = 11
    @ScaledMetric(relativeTo: .footnote) private var computerIconPointSize: CGFloat = 12.5

    let session: AgentSession
    let foregroundActivity: SessionForegroundActivity?
    var isCachedPreview = false
    let isSelected: Bool
    let isPinned: Bool
    let isArchived: Bool
    let reminder: SessionReminder?
    let isObserving: Bool
    var isUnread = false
    let density: SessionIndexRowDensity
    var searchSnippet: String? = nil
    /// 会话库 iPad 宽列跨项目时才传入右轨标签；不改变工作区中的单项目行。
    var projectIdentity: String? = nil
    /// 紧凑「全部」复用同名消歧时算出的标题。单项目和宽列按需计算。
    var preparedTitle: String? = nil
    /// 紧凑会话行仅在同屏同名冲突时传入的轻量消歧副标题；不与搜索命中和 iPad 项目右轨冲突。
    var disambiguationSubtitle: String? = nil
    /// 详细行可选的 Git 分支；为 nil 时身份槽按调用方指定的规则回退。
    var branch: String? = nil
    /// 会话库默认回退项目名；目录身份仍可用于辅助技术说明 worktree。
    var identityFallback: SessionIndexRowIdentityFallback = .project
    /// 前导槽承载什么。默认会话列表（iPad 与 iPhone）统一传 `.geometricGlyph`；`.state` 留给旧式详细行。
    var leadingSlot: SessionIndexRowLeadingSlot = .state
    /// `.geometricGlyph` 行是否在尾部展示精简助手标签（如 `Codex` / `Agy`）。单助手筛选视图可关闭以腾出标题宽度。
    var showsRuntimeBadge = true
    /// 会话 tab 只在 iPad 宽列保留普通摘要；窄屏仅为搜索命中增加第二行。
    var showsSessionPreview = false
    /// `.state` 槽在无状态时是否画灰环兜底；工作区总览关闭它来降低重复噪声。
    var showsIdleStateGlyph = false
    /// 会话库有置顶分组，工作区则在每条置顶记录的尾部标注。
    var showsWorkspacePin = false
    var drawsSelectionBackground = true
    var showsNeutralHistoryStatus = false
    /// 默认读取系统时钟；工作区和确定性快照可注入固定时间，避免行内时间漂移。
    var currentDate: () -> Date = Date.init
    var calendar: Calendar? = nil
    var locale: Locale? = nil
    var timeZone: TimeZone? = nil
    var memberSlot: MemberActivitySlot? = nil

    static func metadataDirectoryText(for session: AgentSession) -> String {
        // 同一项目可能同时存在多个 worktree；优先展示真实工作目录，
        // 只有旧数据缺少 dir 时才回退项目名，避免列表行失去区分度。
        session.dir.isEmpty ? session.project : session.dir
    }

    static func identityFallbackText(
        for session: AgentSession,
        fallback: SessionIndexRowIdentityFallback
    ) -> String {
        switch fallback {
        case .project:
            return session.project
        case .directory:
            return SessionListPresentation.directoryDisplayText(for: session)
        case .none:
            return ""
        }
    }

    static func identityFallbackAccessibilityLabel(
        for session: AgentSession,
        fallback: SessionIndexRowIdentityFallback
    ) -> String {
        switch fallback {
        case .project:
            return "\(L10n.text("ui.project")) \(session.project)"
        case .directory:
            return L10n.format("ui.directory_value", metadataDirectoryText(for: session))
        case .none:
            return ""
        }
    }

    static func compactSupplementaryPreviewLineLimit(
        hasSearchSnippet: Bool,
        dynamicTypeSize: DynamicTypeSize
    ) -> Int? {
        if dynamicTypeSize.isAccessibilitySize {
            return nil
        }
        return hasSearchSnippet ? 2 : 1
    }

    /// 来源属于会话详情，列表中的标签只回答它属于哪个助手。
    static func badgeTitle(
        for session: AgentSession,
        leadingSlot: SessionIndexRowLeadingSlot,
        showsRuntimeBadge: Bool
    ) -> String? {
        guard leadingSlot == .geometricGlyph, showsRuntimeBadge else {
            return nil
        }
        return SessionRuntimePresentation.listPresentation(for: session)?.compactBadgeTitle
    }

    /// 视觉上省略的默认状态仍要交给 VoiceOver；已经显示在行内的状态不重复朗读。
    static func accessibilityValue(
        status: AgentSessionDisplayStatus,
        sessionStatus: String,
        isUnread: Bool,
        showsNeutralHistoryStatus: Bool,
        statusIsVisible: Bool = true,
        runtime: String? = nil,
        identity: String? = nil
    ) -> String {
        var values: [String] = []
        if let runtime, !runtime.isEmpty {
            values.append(runtime)
        }
        if !statusIsVisible || !showsStatusLabel(
            status: status,
            sessionStatus: sessionStatus,
            showsNeutralHistoryStatus: showsNeutralHistoryStatus
        ) {
            values.append(status.title)
        }
        if isUnread {
            values.append(L10n.text("ui.unread_result"))
        }
        if let identity, !identity.isEmpty {
            values.append(identity)
        }
        return values.joined(separator: ", ")
    }

    private static func showsStatusLabel(
        status: AgentSessionDisplayStatus,
        sessionStatus: String,
        showsNeutralHistoryStatus: Bool
    ) -> Bool {
        if showsNeutralHistoryStatus {
            return true
        }
        switch status.tone {
        case .warning, .danger, .active:
            return true
        case .complete:
            return false
        case .neutral:
            return status.staysVisibleInList || sessionStatus != SessionStatus.history.rawValue
        }
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        let title = preparedTitle ?? SessionListPresentation.titleDisplayText(for: session)
        let titleAlignment = (leadingSlot == .runtimeIcon || leadingSlot == .geometricGlyph)
            ? VerticalAlignment(TitleCenter.self)
            : .center
        HStack(alignment: titleAlignment, spacing: density.stateGutterSpacing) {
            leadingGutter(tokens: tokens)

            VStack(alignment: .leading, spacing: density.contentSpacing) {
                titleBlock(title, tokens: tokens)
                if let memberSlot { MemberActivityLabel(slot: memberSlot) }
                if isSessionLibrary {
                    sessionLibraryPreviewLine(librarySupportingText(title: title), tokens: tokens)
                } else {
                    standardMetadataLine(title: title, tokens: tokens)
                }

                if !isSessionLibrary, let searchSnippet, !searchSnippet.isEmpty {
                    supplementaryPreviewText(searchSnippet, tokens: tokens, hasSearchSnippet: true)
                }
            }
        }
        .padding(.horizontal, density.horizontalPadding)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: showsSessionPreview ? 68 : Self.libraryRowMinimumHeight, alignment: .leading)
        .background {
            if isSelected && drawsSelectionBackground {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(tokens.selectionFill)
                    .padding(.vertical, 3)
            }
        }
        .observeDesktopStatus(session.id)
        // 选中态过去还在最左画一条 3pt 胶囊。前导状态槽占的正是同一个位置，
        // 两者叠在一起会读成"状态变了"；选中只留背景填充。
    }

    private enum TitleMetadata {
        case timestamp
        case statusText
        case computerIcon
    }

    private var titleMetadata: TitleMetadata {
        guard isSessionLibrary else { return .timestamp }
        let status = self.status
        guard shouldShowStatusLabel(status) else { return .timestamp }
        // 运行和待确认也使用同一电脑符号，须保留具体状态文案。
        if status.tone == .neutral && status.staysVisibleInList && status.systemImage == "desktopcomputer" {
            return .computerIcon
        }
        return .statusText
    }

    private var usesCompactStatusPill: Bool {
        leadingSlot == .geometricGlyph && !dynamicTypeSize.isAccessibilitySize
    }

    private var suppressesObservingEyeIcon: Bool {
        usesCompactStatusPill && titleMetadata == .statusText
    }

    private var showsObservingEyeIcon: Bool {
        isObserving && !suppressesObservingEyeIcon
    }

    private var highlightsUnreadTitle: Bool {
        leadingSlot == .geometricGlyph
            && isUnread
            && !isSelected
            && SessionGeometricGlyphResolver.visualState(
                for: session,
                foregroundActivity: foregroundActivity
            ) == .normal
    }

    static func showsGeometricStatusPip(for status: AgentSessionDisplayStatus) -> Bool {
        status.tone == .danger
    }

    struct CompactStatusPillSpec: Equatable {
        enum LeadingVisual: Equatable {
            case systemImage(String)
            case activeDot
            case none
        }

        enum Tone: Equatable {
            case computerRunningIcon
            case localRunning
            case awaitingReplyIcon
            case danger
            case neutral
        }

        let leading: LeadingVisual
        let title: String
        let accessibilityLabel: String
        let tone: Tone
    }

    static func compactStatusPillSpec(
        for session: AgentSession,
        status: AgentSessionDisplayStatus
    ) -> CompactStatusPillSpec {
        switch status.tone {
        case .active:
            if status.systemImage == "desktopcomputer" {
                return CompactStatusPillSpec(
                    leading: .systemImage("desktopcomputer"),
                    title: "",
                    accessibilityLabel: status.title,
                    tone: .computerRunningIcon
                )
            }
            return CompactStatusPillSpec(
                leading: .activeDot,
                title: status.title,
                accessibilityLabel: status.title,
                tone: .localRunning
            )
        case .warning:
            return CompactStatusPillSpec(
                leading: .none,
                title: "",
                accessibilityLabel: status.title,
                tone: .awaitingReplyIcon
            )
        case .danger:
            return CompactStatusPillSpec(
                leading: .none,
                title: status.title,
                accessibilityLabel: status.title,
                tone: .danger
            )
        case .complete, .neutral:
            return CompactStatusPillSpec(
                leading: .none,
                title: status.title,
                accessibilityLabel: status.title,
                tone: .neutral
            )
        }
    }

    private struct RowTitle {
        let text: String
        let metadata: TitleMetadata
        let timestamp: String
    }

    @ViewBuilder
    private func titleBlock(_ text: String, tokens: ThemeTokens) -> some View {
        let hasBadge = session.cwdMissing == true
        let metadata = titleMetadata
        // ViewThatFits 的两套排版共用一次格式化，运行中等无时间的行无需读取时钟。
        let title = RowTitle(text: text, metadata: metadata, timestamp: metadata == .timestamp ? timestampText : "")
        let keepsStatusPillInline = usesCompactStatusPill && metadata == .statusText
        let canMoveMetadata = isSessionLibrary && (
            (!keepsStatusPillInline && metadata == .statusText)
                || isArchived
                || reminder != nil
                || showsObservingEyeIcon
                || (showsWorkspacePin && isPinned)
                || (metadata == .timestamp && dynamicTypeSize.isAccessibilitySize)
        )
        if hasBadge || canMoveMetadata {
            // 用标题和状态的实际宽度判断，父行展开按钮和子行缩进都会改变可用空间。
            ViewThatFits(in: .horizontal) {
                titleLine(title, tokens: tokens, showsCwdMissingBadge: hasBadge)
                VStack(alignment: .leading, spacing: density.contentSpacing) {
                    titleLine(title, tokens: tokens, showsCwdMissingBadge: false, showsMetadata: !canMoveMetadata)
                    if canMoveMetadata {
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            trailingMetadata(title, tokens: tokens)
                        }
                    }
                    if hasBadge {
                        cwdMissingBadge(tokens: tokens, allowsWrapping: true)
                    }
                }
            }
        } else {
            titleLine(title, tokens: tokens, showsCwdMissingBadge: false)
        }
    }

    private func titleLine(
        _ title: RowTitle,
        tokens: ThemeTokens,
        showsCwdMissingBadge: Bool,
        showsMetadata: Bool = true
    ) -> some View {
        let metadata = title.metadata
        let centersTrailingControls = metadata == .computerIcon || (usesCompactStatusPill && metadata == .statusText)
        let alignment: VerticalAlignment = centersTrailingControls
            ? VerticalAlignment(TitleCenter.self)
            : (dynamicTypeSize.isAccessibilitySize ? .top : .firstTextBaseline)
        let titleWeight: Font.Weight = if isSelected {
            isSessionLibrary ? .medium : .semibold
        } else if highlightsUnreadTitle {
            .medium
        } else {
            .regular
        }
        let titleColor = (isSelected || highlightsUnreadTitle) ? tokens.primaryText : tokens.listTitleText
        return HStack(alignment: alignment, spacing: 7) {
            if isPinned && !isSessionLibrary {
                SessionPinnedBadge(compact: true)
            }

            Text(title.text)
                .font(themeStore.uiFont(size: titlePointSize, weight: titleWeight))
                .foregroundStyle(titleColor)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .truncationMode(.tail)
                .layoutPriority(1)
                .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                .alignmentGuide(VerticalAlignment(TitleCenter.self)) { dimensions in
                    let baselineSpan = dimensions[VerticalAlignment.lastTextBaseline]
                        - dimensions[VerticalAlignment.firstTextBaseline]
                    return (dimensions.height - baselineSpan) / 2
                }
                .overlay(alignment: Alignment(horizontal: .leading, vertical: VerticalAlignment(TitleCenter.self))) {
                    if leadingSlot == .none, isUnread {
                        unreadIndicator(tokens: tokens)
                            .offset(x: -SessionIndexRowDensity.unreadInset)
                    }
                }

            // 两侧各有 7pt 栈间距，窄屏无需额外预留 12pt。
            Spacer(minLength: isSessionLibrary && density == .compact ? 0 : 12)

            if showsCwdMissingBadge {
                cwdMissingBadge(tokens: tokens, allowsWrapping: false)
            }

            if let badgeTitle = Self.badgeTitle(
                for: session,
                leadingSlot: leadingSlot,
                showsRuntimeBadge: showsRuntimeBadge
            ) {
                SessionListAssistantBadge(title: badgeTitle)
                    .layoutPriority(2)
            }

            if showsMetadata {
                trailingMetadata(title, tokens: tokens)
            }
            // 即使置顶、提醒等标记换行，电脑图标也始终留在标题首行末尾。
            if metadata == .computerIcon {
                let status = self.status
                computerStatusIcon(
                    systemImage: status.systemImage,
                    tint: tokens.conversationSecondaryText.opacity(0.82),
                    accessibilityLabel: status.title
                )
            }
        }
    }

    @ViewBuilder
    private func trailingMetadata(_ title: RowTitle, tokens: ThemeTokens) -> some View {
        if isSessionLibrary {
            stableStateIcons(tokens: tokens)
        }
        switch title.metadata {
        case .statusText:
            animatedStatusLabel(tokens: tokens)
        case .timestamp:
            timestamp(title.timestamp, tokens: tokens)
        case .computerIcon:
            EmptyView()
        }
    }

    private func cwdMissingBadge(tokens: ThemeTokens, allowsWrapping: Bool) -> some View {
        let badgeText = L10n.text("ui.session_cwd_missing_badge")
        return Text(badgeText)
            .font(themeStore.uiFont(.caption2, weight: .medium))
            .foregroundStyle(tokens.warning)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: !allowsWrapping, vertical: allowsWrapping)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tokens.warning.opacity(0.12), in: Capsule())
            .accessibilityIdentifier("session.cwdMissingBadge")
            .accessibilityLabel(badgeText)
            .layoutPriority(2)
    }

    /// 只有会话库 iPad 宽列才画项目右轨；密度再兜一次底，防止调用方传错。
    private var showsProjectRail: Bool {
        guard isSessionLibrary, density == .table, !dynamicTypeSize.isAccessibilitySize,
              let projectIdentity else { return false }
        return !projectIdentity.isEmpty
    }

    private var resolvedDisambiguationSubtitle: String? {
        guard let disambiguationSubtitle else { return nil }
        let trimmed = disambiguationSubtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @ViewBuilder
    private func sessionLibraryPreviewLine(_ preview: String, tokens: ThemeTokens) -> some View {
        if showsProjectRail, let projectIdentity {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                if !preview.isEmpty {
                    libraryPreviewText(preview, tokens: tokens)
                }
                Spacer(minLength: 12)
                Text(projectIdentity)
                    .font(themeStore.uiFont(size: timestampPointSize))
                    .foregroundStyle(tokens.conversationTertiaryText)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: density.identityColumnWidth, alignment: .trailing)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityHidden(true)
            }
        } else if !preview.isEmpty {
            libraryPreviewText(preview, tokens: tokens)
        } else if let subtitle = resolvedDisambiguationSubtitle {
            Text(subtitle)
                .font(themeStore.uiFont(size: timestampPointSize))
                .foregroundStyle(tokens.conversationTertiaryText)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
        }
    }

    private func libraryPreviewText(_ preview: String, tokens: ThemeTokens) -> some View {
        Text(preview)
            .font(themeStore.uiFont(size: previewPointSize))
            .foregroundStyle(tokens.conversationSecondaryText)
            .lineLimit(
                dynamicTypeSize.isAccessibilitySize ? nil : (searchSnippet?.isEmpty == false ? 2 : 1)
            )
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
    }

    private func librarySupportingText(title: String) -> String {
        let ordinaryPreview = showsSessionPreview
            ? SessionListPresentation.distinctPreviewDisplayText(title: title, preview: session.preview)
            : ""
        return Self.librarySupportingText(
            searchSnippet: searchSnippet,
            ordinaryPreview: ordinaryPreview
        )
    }

    static func librarySupportingText(
        searchSnippet: String?,
        ordinaryPreview: String
    ) -> String {
        let snippet = searchSnippet?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let preview = snippet.isEmpty ? ordinaryPreview : snippet
        // 项目名只在 iPad 宽列第二行右侧展示，不并入摘要文字。
        return preview.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func standardMetadataLine(title: String, tokens: ThemeTokens) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            let preview = SessionListPresentation.distinctPreviewDisplayText(title: title, preview: session.preview)
            if !preview.isEmpty {
                Text(preview)
                    .font(themeStore.uiFont(size: previewPointSize))
                    .foregroundStyle(tokens.conversationSecondaryText)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    // 标准省略号而不是渐隐蒙版：蒙版过去无条件施加，没溢出的短摘要
                    // 末尾也被洗淡，而且没截断时用户失去"还有更多"的提示。
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
                    .layoutPriority(1)
            }

            Spacer(minLength: 8)

            stableStateIcons(tokens: tokens)
            animatedStatusLabel(tokens: tokens)
            identityColumn(tokens: tokens)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 会话库第二行末端的身份槽。
    ///
    /// 定宽 + 右对齐，让它在所有行上形成一条右轨。
    @ViewBuilder
    private func identityColumn(tokens: ThemeTokens) -> some View {
        if branch != nil || !Self.identityFallbackText(
            for: session,
            fallback: identityFallback
        ).isEmpty {
            identityColumnBody(tokens: tokens)
        }
    }

    private func identityColumnBody(tokens: ThemeTokens) -> some View {
        HStack(spacing: 5) {
            if let branch {
                SessionBranchIcon(size: density == .table ? 11 : 10)
                    .foregroundStyle(tokens.conversationTertiaryText)
                    .accessibilityHidden(true)

                Text(branch)
                    .font(themeStore.uiFont(size: metadataPointSize))
                    .foregroundStyle(tokens.conversationTertiaryText)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    // 头部截断而不是中间截断。`codex/` `feature/` 这类命名空间前缀在
                    // 一页里恒定、零信息量，中间截断恰好把唯一有区分度的尾段吃掉。
                    // 这一列本来就右对齐，从头部截断也和视觉方向一致。
                    .truncationMode(.head)
            } else {
                Text(Self.identityFallbackText(for: session, fallback: identityFallback))
                    .font(
                        themeStore.uiFont(
                            size: metadataPointSize,
                            weight: identityFallback == .project ? .medium : .regular
                        )
                    )
                    .foregroundStyle(tokens.conversationTertiaryText)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(identityFallback == .project ? .head : .tail)
            }
        }
        .frame(width: identityColumnWidth, alignment: .trailing)
        .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(identityAccessibilityLabel)
    }

    private var identityColumnWidth: CGFloat {
        // 辅助功能字号下放开定宽，让文字自己换行而不是把两个字塞进固定列里。
        dynamicTypeSize.isAccessibilitySize
            ? density.identityColumnWidth * 1.4
            : density.identityColumnWidth
    }

    private var identityAccessibilityLabel: String {
        if let branch {
            return "\(L10n.text("ui.branch")) \(branch)"
        }
        return Self.identityFallbackAccessibilityLabel(for: session, fallback: identityFallback)
    }

    @ViewBuilder
    private func leadingGutter(tokens: ThemeTokens) -> some View {
        switch leadingSlot {
        case .state:
            SessionRowStateGlyph(
                state: rowState,
                size: density.stateGlyphSize,
                drawsIdlePlaceholder: showsIdleStateGlyph
            )
            .frame(width: density.stateGutterWidth, alignment: .center)
        case .runtimeIcon:
            Group {
                if let mark = SessionRuntimePresentation.listPresentation(for: session)?.brandMark {
                    RuntimeBrandMarkIcon(mark: mark, size: SessionIndexRowDensity.runtimeIconSize)
                } else {
                    Image(systemName: "cpu")
                        .font(.system(size: SessionIndexRowDensity.runtimeIconSize, weight: .medium))
                        .foregroundStyle(tokens.conversationSecondaryText)
                        .accessibilityHidden(true)
                }
            }
            // 以图标底边为基准，不让未读点改变图标与标题首行的对齐。
            .overlay(alignment: .top) {
                if isUnread {
                    unreadIndicator(tokens: tokens)
                        .offset(y: SessionIndexRowDensity.runtimeIconSize + 3)
                }
            }
            .frame(width: density.stateGutterWidth, height: density.stateGutterWidth)
        case .geometricGlyph:
            let glyphState = SessionGeometricGlyphResolver.visualState(
                for: session,
                foregroundActivity: foregroundActivity
            )
            let glyphSize: CGFloat = density == .compact ? 19 : 22
            SessionGeometricGlyph(
                sessionID: session.id,
                state: glyphState,
                size: glyphSize,
                showsStatusPip: Self.showsGeometricStatusPip(for: status),
                pipCutoutColor: tokens.workbenchCanvasBackground
            )
            .frame(width: density.stateGutterWidth, height: density.stateGutterWidth)
            // 未读点落在图标左侧留白轨内，与标题同一水平中轴，避免垂挂在图标正下方打歪节奏。
            .overlay(alignment: .leading) {
                if isUnread && glyphState == .normal {
                    unreadIndicator(tokens: tokens, size: 5.5)
                        .offset(x: -density.geometricUnreadInset)
                }
            }
        case .none:
            // 不占位：HStack 不会为空视图留间距，标题从行内边距处开始。
            EmptyView()
        }
    }

    private func unreadIndicator(tokens: ThemeTokens, size: CGFloat = 6) -> some View {
        Circle()
            .fill(tokens.sessionUnreadAccent)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func stableStateIcons(tokens: ThemeTokens) -> some View {
        if showsWorkspacePin && isPinned {
            Image(systemName: "pin.fill")
                .font(themeStore.uiFont(size: statusIconPointSize))
                .foregroundStyle(tokens.conversationSecondaryText)
                .accessibilityLabel(L10n.text("ui.pinned"))
        }
        if isArchived {
            Image(systemName: "archivebox.fill")
                .font(themeStore.uiFont(size: statusIconPointSize, weight: .semibold))
                .foregroundStyle(tokens.conversationTertiaryText)
                .accessibilityLabel(L10n.text("ui.archived"))
        }
        if reminder != nil {
            Image(systemName: "bell.fill")
                .font(themeStore.uiFont(size: statusIconPointSize, weight: .semibold))
                .foregroundStyle(tokens.warning)
                .accessibilityLabel(L10n.text("ui.reminder"))
        }
        if showsObservingEyeIcon {
            Image(systemName: "eye")
                .font(themeStore.uiFont(size: statusIconPointSize, weight: .semibold))
                .foregroundStyle(tokens.conversationTertiaryText)
                .accessibilityLabel(L10n.text("ui.just_observe"))
        }
    }

    private func supplementaryPreviewText(
        _ text: String,
        tokens: ThemeTokens,
        hasSearchSnippet: Bool
    ) -> some View {
        Text(text)
            .font(themeStore.uiFont(size: metadataPointSize))
            .foregroundStyle(tokens.conversationSecondaryText)
            .lineLimit(
                Self.compactSupplementaryPreviewLineLimit(
                    hasSearchSnippet: hasSearchSnippet,
                    dynamicTypeSize: dynamicTypeSize
                )
            )
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: dynamicTypeSize.isAccessibilitySize)
    }

    @ViewBuilder
    private func animatedStatusLabel(tokens: ThemeTokens) -> some View {
        ZStack(alignment: .trailing) {
            if shouldShowStatusLabel(status) {
                if usesCompactStatusPill {
                    compactStatusPill(tokens: tokens)
                        .id(status)
                        .transition(.opacity)
                } else {
                    statusLabel(tokens: tokens)
                        .id(status)
                        .transition(.opacity)
                }
            }
        }
        .animation(
            MimiMotion.stateTransition.animation(reduceMotion: reduceMotion),
            value: status
        )
    }

    private func computerStatusIcon(
        systemImage: String,
        tint: Color,
        accessibilityLabel: String
    ) -> some View {
        let iconSize = density == .table ? computerIconPointSize + 0.5 : computerIconPointSize
        return Image(systemName: systemImage)
            .font(themeStore.uiFont(size: iconSize, weight: .medium))
            .foregroundStyle(tint)
            .frame(minWidth: 18, alignment: .trailing)
            .fixedSize()
            .layoutPriority(3)
            .accessibilityLabel(accessibilityLabel)
    }

    @ViewBuilder
    private func compactStatusPill(tokens: ThemeTokens) -> some View {
        let spec = Self.compactStatusPillSpec(for: session, status: status)
        switch spec.tone {
        case .computerRunningIcon:
            let runningColor = SessionGeometricGlyphResolver.strokeColor(
                paletteIndex: 0,
                state: .running,
                colorScheme: colorScheme
            )
            computerStatusIcon(
                systemImage: "desktopcomputer",
                tint: runningColor,
                accessibilityLabel: spec.accessibilityLabel
            )
        case .awaitingReplyIcon:
            SessionAwaitingReplyIcon(
                size: density == .table ? 19 : 18,
                strokeColor: tokens.conversationSecondaryText,
                dotColor: tokens.warning
            )
            .layoutPriority(3)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spec.accessibilityLabel)
        case .localRunning, .danger, .neutral:
            compactStatusCapsule(spec: spec, tokens: tokens)
        }
    }

    private func compactStatusCapsule(spec: CompactStatusPillSpec, tokens: ThemeTokens) -> some View {
        let isDark = colorScheme == .dark
        let runningColor = SessionGeometricGlyphResolver.strokeColor(
            paletteIndex: 0,
            state: .running,
            colorScheme: colorScheme
        )
        let foreground: Color
        let fill: Color
        let border: Color
        switch spec.tone {
        case .localRunning:
            foreground = tokens.conversationSecondaryText
            fill = tokens.elevatedSurface.opacity(isDark ? 0.72 : 0.84)
            border = tokens.border.opacity(0.60)
        case .danger:
            let dangerColor = Self.statusColor(for: status, tokens: tokens)
            foreground = dangerColor
            fill = dangerColor.opacity(isDark ? 0.14 : 0.10)
            border = dangerColor.opacity(isDark ? 0.28 : 0.22)
        case .computerRunningIcon, .awaitingReplyIcon, .neutral:
            foreground = tokens.conversationSecondaryText
            fill = tokens.elevatedSurface.opacity(isDark ? 0.64 : 0.78)
            border = tokens.border.opacity(0.54)
        }

        return HStack(spacing: 4) {
            switch spec.leading {
            case .systemImage(let name):
                Image(systemName: name)
                    .font(themeStore.uiFont(size: compactStatusPillFontSize - 0.5, weight: .medium))
                    .accessibilityHidden(true)
            case .activeDot:
                Circle()
                    .fill(runningColor)
                    .frame(width: 5.5, height: 5.5)
                    .accessibilityHidden(true)
            case .none:
                EmptyView()
            }

            Text(spec.title)
                .font(themeStore.uiFont(
                    size: compactStatusPillFontSize,
                    weight: spec.tone == .danger ? .semibold : .medium
                ))
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(fill, in: Capsule())
        .overlay {
            Capsule()
                .stroke(border, lineWidth: 0.5)
        }
        .fixedSize()
        .layoutPriority(3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spec.accessibilityLabel)
    }

    /// 状态只出文案，不再自带图标或 spinner——前导槽已经画了同一件事的字形，
    /// 在同一行里重复一遍既占横向空间又是两份需要同步的真相。
    private func statusLabel(tokens: ThemeTokens) -> some View {
        Text(status.title)
            .font(themeStore.uiFont(
                size: metadataPointSize,
                weight: status.tone == .danger || status.tone == .warning ? .semibold : .medium
            ))
            .foregroundStyle(Self.statusColor(for: status, tokens: tokens))
            .lineLimit(isSessionLibrary ? nil : 1)
            .fixedSize(horizontal: !isSessionLibrary, vertical: isSessionLibrary)
            .accessibilityLabel(status.title)
    }

    @ViewBuilder
    private func timestamp(_ timestampText: String, tokens: ThemeTokens) -> some View {
        if !timestampText.isEmpty {
            Text(timestampText)
                .font(themeStore.uiFont(size: timestampPointSize))
                .foregroundStyle(tokens.conversationTertiaryText)
                .monospacedDigit()
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: dynamicTypeSize.isAccessibilitySize)
        }
    }

    /// 会话 tab 与工作区共用的布局（有无来源标记都算）。
    private var isSessionLibrary: Bool {
        leadingSlot != .state
    }

    private var status: AgentSessionDisplayStatus {
        SessionListPresentation.rowStatus(
            for: session, isCachedPreview: isCachedPreview, foregroundActivity: foregroundActivity
        )
    }

    private var rowState: SessionRowState? {
        SessionRowState.resolve(status: status, isUnread: isUnread)
    }

    /// `.complete` 不再出文案。
    ///
    /// 历史列表里绝大多数行都是完成态，逐行写一遍"完成"等于把默认值念 15 遍——
    /// 恒定即无信息。需要人处理的等待与失败、以及仍在跑的活动态才值得占位置。
    private func shouldShowStatusLabel(_ status: AgentSessionDisplayStatus) -> Bool {
        Self.showsStatusLabel(
            status: status,
            sessionStatus: session.status,
            showsNeutralHistoryStatus: showsNeutralHistoryStatus
        )
    }

    static func statusColor(for status: AgentSessionDisplayStatus, tokens: ThemeTokens) -> Color {
        switch status.tone {
        case .active: return tokens.conversationSecondaryText
        case .warning: return tokens.warning
        case .danger:
            return tokens.preset == .codex && tokens.resolvedScheme == .light
                ? Color(red: 0.72, green: 0.13, blue: 0.12) : .red
        case .neutral where status.staysVisibleInList: return tokens.primaryText
        case .complete, .neutral: return tokens.conversationTertiaryText
        }
    }

    private var timestampText: String {
        SessionListPresentation.timestampText(
            for: session.recencyAt ?? session.updatedAt ?? session.createdAt,
            now: currentDate(),
            calendar: resolvedCalendar,
            locale: locale ?? environmentLocale
        )
    }

    private var resolvedCalendar: Calendar {
        var value = calendar ?? environmentCalendar
        if let timeZone {
            value.timeZone = timeZone
        } else if calendar == nil {
            value.timeZone = environmentTimeZone
        }
        return value
    }
}
