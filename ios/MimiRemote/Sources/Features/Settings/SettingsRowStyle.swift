import SwiftUI

/// 设置链路的行只约束最小高度；大字号和多行说明继续按内容自然增长。
enum SettingsRowKind {
    case standard
    case descriptive
}

extension View {
    func settingsFont(
        size: CGFloat,
        relativeTo style: Font.TextStyle,
        weight: Font.Weight = .regular
    ) -> some View {
        modifier(SettingsFontModifier(size: size, style: style, weight: weight))
    }

    func settingsTitleFont(weight: Font.Weight = .regular) -> some View {
        settingsFont(size: 17, relativeTo: .body, weight: weight)
    }

    func settingsDetailFont(weight: Font.Weight = .regular) -> some View {
        settingsFont(size: 15, relativeTo: .subheadline, weight: weight)
    }

    func settingsRow(_ kind: SettingsRowKind = .standard) -> some View {
        modifier(SettingsRowModifier(kind: kind))
    }

    /// 内容收到 `width` 居中，画布底色由这里在收窄之后铺满整个详情栏（#676）。
    /// 页面上 `themedSettingsForm` 挂的背景只跟着 Form 走，iPad 宽屏时会被收窄成中间一列，
    /// 两侧露出导航容器的底色；调用方不要再在后面手补 `settingsCanvasBackground`。
    func settingsDetailPage(tokens: ThemeTokens, width: CGFloat = 720) -> some View {
        modifier(SettingsDetailPageModifier(tokens: tokens, width: width))
    }

    /// 分组标题在四个一级页面（会话、工作区、设备、我的）、iPad 侧栏与整条设置链路
    /// 只有这一套排版。过去会话 11pt 半粗、工作区 13pt 半粗带计数、设置 13pt 中粗、
    /// 侧栏 13pt 三级灰各写一份，四个 Tab 并排时最先被读成「不是一个系统」（#563）。
    func pageSectionHeaderStyle() -> some View {
        modifier(PageSectionCaptionModifier(weight: .medium))
    }

    /// 设置链路沿用原名，与 `pageSectionHeaderStyle()` 是同一套排版。
    func settingsSectionHeaderStyle() -> some View {
        pageSectionHeaderStyle()
    }

    /// 设置分组装进一张圆角卡片，卡片内行与行之间画分隔线（#615）。
    ///
    /// 规则按页面类型分：会话、工作区是内容列表，保持平铺；设备、我的与设置详情页是设置类页面，
    /// 每组一张卡片。09-25 试过给内容列表也加局部卡片，同一列表一半卡片一半平铺，读起来很乱（#575），
    /// 所以卡片只在设置链路出现。分隔线从行文字起点画起（行上的 `listRowSeparatorLeading`）。
    /// 行背景只能挂在 Section 上（挂在 Form 外层不会下发到行），所以每个设置分组都要显式接这一个修饰符，
    /// 不能留系统默认的分组卡片色。
    func settingsGroupRowStyle() -> some View {
        modifier(SettingsGroupCardModifier())
    }

    /// 分组脚注。左右边距显式给定、与分组标题同一条边线：系统脚注比标题多缩进约 4pt，
    /// 上下两行文字一错位就很显眼（#563）。只用于 Section 的 footer。
    func settingsSectionFooterStyle() -> some View {
        modifier(PageSectionCaptionModifier(weight: .regular))
            .listRowInsets(
                EdgeInsets(
                    top: SettingsLayoutMetrics.groupFooterTopSpacing,
                    leading: SettingsLayoutMetrics.rowHorizontalInset,
                    bottom: 0,
                    trailing: SettingsLayoutMetrics.rowHorizontalInset
                )
            )
    }

    /// 行内说明文字：字号与颜色同分组脚注，不带脚注的边距。
    func settingsCaptionStyle() -> some View {
        modifier(PageSectionCaptionModifier(weight: .regular))
    }

    func settingsScrollContent(width: CGFloat = 720) -> some View {
        frame(maxWidth: width, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .top)
            .padding(.horizontal, SettingsLayoutMetrics.rowHorizontalInset)
            .padding(.top, SettingsLayoutMetrics.rowHorizontalInset)
            .padding(.bottom, SettingsLayoutMetrics.sectionSpacing)
    }
}

/// ThemeStore 的显式字号只处理应用内字体比例；设置行另外跟随系统辅助功能字号。
private struct SettingsFontModifier: ViewModifier {
    @EnvironmentObject private var themeStore: ThemeStore
    @ScaledMetric private var pointSize: CGFloat
    let weight: Font.Weight

    init(size: CGFloat, style: Font.TextStyle, weight: Font.Weight) {
        _pointSize = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.weight = weight
    }

    func body(content: Content) -> some View {
        content.font(themeStore.uiFont(size: pointSize, weight: weight))
    }
}

private struct SettingsDetailPageModifier: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.workbenchBottomChromeClearance) private var bottomChromeClearance
    @Environment(\.workbenchHasCompactTabBar) private var hasCompactTabBar
    @Environment(\.settingsUsesTranslucentSheet) private var usesTranslucentSheet

    let tokens: ThemeTokens
    let width: CGFloat

    func body(content: Content) -> some View {
        content
            // Form 内未使用专用行 modifier 的系统控件也遵守同一基础节奏。
            .environment(
                \.defaultMinListRowHeight,
                dynamicTypeSize.isAccessibilitySize
                    ? SettingsLayoutMetrics.accessibilityRowHeight
                    : SettingsLayoutMetrics.standardRowHeight
            )
            .frame(maxWidth: width)
            .frame(maxWidth: .infinity)
            // 必须挂在撑满的 frame 之后：挂在前面只会铺到中间那一列。
            .settingsCanvasBackground(tokens: tokens)
            .contentMargins(
                .bottom,
                (hasCompactTabBar && !usesTranslucentSheet)
                    ? max(bottomChromeClearance, SettingsLayoutMetrics.sectionSpacing)
                    : SettingsLayoutMetrics.sectionSpacing,
                for: .scrollContent
            )
    }
}

/// 设置页的分组标题：卡片上方的一行小标题，与卡内图标列左对齐（#615）。
///
/// 分组之间靠卡片本身分开，不再画 #575 的标题细线。字号字重与会话、工作区的分组标题同一套；
/// 附加内容（累计值、刷新）靠右排在同一行。`showsDivider` 只决定与上一组之间留不留组间距：
/// 页面第一组传 false，只留很小的顶部间距。留白上大下小：上一张卡离标题远、标题离本组卡片近，
/// 标题读作下一张卡的名字，而不是悬在两张卡正中间。
///
/// 没有标题的分组只留组间距；第一组既无标题也不留组间距时只留顶部间距，
/// 否则系统会按无标题分组的默认上边距空出一大截，各页起点高低不一。
///
/// 分组之间的留白全部由这里给出，所在页面要把分组间距和 `defaultMinListHeaderHeight`
/// 都设为 0（见 `dividedSettingsList()`）：系统分组标题至少约 28pt 高、内容垂直居中，
/// 无标题的分组会被上下各垫十几点，带文字的标题却几乎不垫，两种组间距就不一样宽。
struct SettingsGroupHeader<Accessory: View>: View {
    @Environment(\.settingsUsesTranslucentSheet) private var usesTranslucentSheet

    private let title: String?
    private let showsDivider: Bool
    private let accessory: Accessory

    init(
        title: String? = nil,
        showsDivider: Bool = true,
        @ViewBuilder accessory: () -> Accessory
    ) {
        self.title = title
        self.showsDivider = showsDivider
        self.accessory = accessory()
    }

    var body: some View {
        let titleSeparation = usesTranslucentSheet ? 16 : SettingsLayoutMetrics.groupTitleSeparation
        let titleTopInset = usesTranslucentSheet ? 4 : SettingsLayoutMetrics.groupTitleTopInset
        let titleBottomSpacing = usesTranslucentSheet ? 6 : SettingsLayoutMetrics.groupTitleBottomSpacing
        let cardSpacing = usesTranslucentSheet ? 14 : SettingsLayoutMetrics.groupCardSpacing

        Group {
            if let title {
                HStack(alignment: .center, spacing: SettingsLayoutMetrics.groupTitleAccessorySpacing) {
                    Text(title)
                        .settingsSectionHeaderStyle()
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    accessory
                }
                .padding(
                    .top,
                    showsDivider ? titleSeparation : titleTopInset
                )
                .padding(.bottom, titleBottomSpacing)
            } else {
                Color.clear
                    .frame(
                        height: showsDivider ? cardSpacing : titleTopInset
                    )
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // 显式给出左右边距：系统给分组标题的边距会随分组内容浮动几点，
        // 标题就会和卡内的图标列错开。与卡内行内容同一条左右边线。
        .listRowInsets(
            EdgeInsets(
                top: 0,
                leading: SettingsLayoutMetrics.rowHorizontalInset,
                bottom: 0,
                trailing: SettingsLayoutMetrics.rowHorizontalInset
            )
        )
    }
}

/// 设置链路内嵌信息微格（我的弹窗英雄卡、电脑连接状态大卡等）共用的表面填充色。
enum SettingsSurfaceStyle {
    static func tileFill(
        colorScheme: ColorScheme,
        reduceTransparency: Bool
    ) -> Color {
        if colorScheme == .dark {
            return Color.white.opacity(reduceTransparency ? 0.11 : 0.06)
        }
        return Color(red: 120.0 / 255.0, green: 116.0 / 255.0, blue: 130.0 / 255.0)
            .opacity(reduceTransparency ? 0.13 : 0.08)
    }
}

/// 紧凑「我的」半高毛玻璃弹窗环境标识：根页与全部二级页据此统一透明玻璃底与半透明分组卡片，
/// 不影响 iPad 侧栏与独立设置页既有视觉与快照。
private struct SettingsUsesTranslucentSheetKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var settingsUsesTranslucentSheet: Bool {
        get { self[SettingsUsesTranslucentSheetKey.self] }
        set { self[SettingsUsesTranslucentSheetKey.self] = newValue }
    }
}

/// 紧凑「我的」弹窗根页与全部二级页共用的原生玻璃关闭钮：
/// iOS 26+ 使用 `Button(role: .close)` 呈现系统原生圆形玻璃 `✕`，iOS 18–25 回退 `xmark`。
struct SettingsSheetCloseButton: View {
    let action: () -> Void
    var identifier: String = "settings.close"

    var body: some View {
        if #available(iOS 26.0, *) {
            Button(role: .close, action: action)
                .accessibilityLabel(L10n.text("ui.close_settings"))
                .accessibilityIdentifier(identifier)
        } else {
            Button(action: action) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
            }
            .accessibilityLabel(L10n.text("ui.close_settings"))
            .accessibilityIdentifier(identifier)
        }
    }
}

/// 设置分组的卡片底与卡内分隔线（#615）。卡片形状直接用系统 insetGrouped 分组：
/// 圆角、左右边距和按下高亮都与系统设置一致；在半高玻璃弹窗内自动切换为通透玻璃分组底。
private struct SettingsGroupCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.settingsUsesTranslucentSheet) private var usesTranslucentSheet
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @EnvironmentObject private var themeStore: ThemeStore

    func body(content: Content) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let usesGlassCard = usesTranslucentSheet && !reduceTransparency && colorSchemeContrast != .increased
        let cardBackground: Color = usesGlassCard
            ? (colorScheme == .dark ? Color.white.opacity(0.075) : Color.white.opacity(0.62))
            : tokens.settingsGroupBackground

        content
            .listRowBackground(cardBackground)
            .listRowSeparatorTint(usesGlassCard ? translucentRowSeparatorTint : rowSeparatorTint)
    }

    /// 外观切换后系统列表不会给已有的行重新套用 `listRowSeparatorTint`：卡片底换成了深色，
    /// 分隔线却停在浅色的 #EDEBE8，成了一条白线（#631）。交给 UIKit 一个按 trait 求值的
    /// 动态颜色，深浅色切换时由系统重新解析。
    private var rowSeparatorTint: Color {
        let themeStore = themeStore
        return Color(uiColor: UIColor { traits in
            let scheme: ColorScheme = traits.userInterfaceStyle == .dark ? .dark : .light
            return UIColor(themeStore.tokens(for: scheme).settingsRowSeparator)
        })
    }

    private var translucentRowSeparatorTint: Color {
        Color(uiColor: UIColor { traits in
            if traits.userInterfaceStyle == .dark {
                return UIColor.white.withAlphaComponent(0.09)
            }
            return UIColor(red: 24.0 / 255.0, green: 23.0 / 255.0, blue: 28.0 / 255.0, alpha: 0.08)
        })
    }
}

extension SettingsGroupHeader where Accessory == EmptyView {
    init(title: String? = nil, showsDivider: Bool = true) {
        self.init(title: title, showsDivider: showsDivider) { EmptyView() }
    }
}

extension View {
    /// 用卡片分组的页面（设备、我的、设置详情）：分组间距与系统标题最小高度都归零，
    /// 卡片之间的距离只由 `SettingsGroupHeader` 决定。必须挂在离 Form 最近的位置，
    /// 外层的 listSectionSpacing 会被内层覆盖。
    func dividedSettingsList() -> some View {
        listSectionSpacing(0)
            .environment(\.defaultMinListHeaderHeight, 0)
    }
}

private struct SettingsRowModifier: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let kind: SettingsRowKind

    private var minimumHeight: CGFloat {
        if dynamicTypeSize.isAccessibilitySize {
            return SettingsLayoutMetrics.accessibilityRowHeight
        }
        switch kind {
        case .standard:
            return SettingsLayoutMetrics.standardRowHeight
        case .descriptive:
            return SettingsLayoutMetrics.accessibilityRowHeight
        }
    }

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, minHeight: minimumHeight, alignment: .leading)
            .listRowInsets(
                EdgeInsets(
                    top: 0,
                    leading: SettingsLayoutMetrics.rowHorizontalInset,
                    bottom: 0,
                    trailing: SettingsLayoutMetrics.rowHorizontalInset
                )
            )
    }
}


/// 标题和脚注共用同一个字号与文字色，只靠字重区分主次。
/// 字号与行文字一样先跟随系统辅助功能字号，再交给 ThemeStore 叠应用内比例。
private struct PageSectionCaptionModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore
    @ScaledMetric(relativeTo: .footnote) private var pointSize: CGFloat = 13

    let weight: Font.Weight

    func body(content: Content) -> some View {
        content
            .font(themeStore.uiFont(size: pointSize, weight: weight))
            .foregroundStyle(themeStore.tokens(for: colorScheme).secondaryText)
            .textCase(nil)
    }
}

/// 设置页的展开行（安装指引、手动连接、命令行安装）。
///
/// 系统样式在列表里的展开箭头由 UIKit 绘制：纯黑、比导航箭头粗一号，
/// tint、前景色和主题都改不动它，和同页的导航箭头放在一起像两套控件（#563）。
/// 这里换成与导航箭头、线路刷新标记同色同宽的箭头，展开时转向下方。
/// 自定义样式下展开内容与标题同在一行，不再被系统当成子行多缩进一级。
struct SettingsDisclosureGroupStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        SettingsDisclosureGroupBody(configuration: configuration)
    }
}

private struct SettingsDisclosureGroupBody: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let configuration: DisclosureGroupStyleConfiguration

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .default) {
                    configuration.isExpanded.toggle()
                }
            } label: {
                HStack(spacing: SettingsLayoutMetrics.trailingAccessorySpacing) {
                    configuration.label

                    SettingsTrailingAccessory(
                        systemImage: "chevron.right",
                        rotation: .degrees(configuration.isExpanded ? 90 : 0)
                    )
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(
                configuration.isExpanded ? L10n.text("ui.expanded") : L10n.text("ui.collected")
            )

            if configuration.isExpanded {
                configuration.content
            }
        }
    }
}

/// 行尾标记（线路刷新、展开箭头、外链、Token 刷新）与系统导航箭头长得一样：同宽、同字重、同色。
///
/// 系统导航箭头不跟主题，固定是 tertiaryLabel；主题的三级文字色在浅色下更深、深色下更亮，
/// 两种标记并排时一深一浅，读起来像两套控件（#563）。系统箭头也跟正文一起随辅助功能字号放大，
/// 这里按正文缩放；刷新中换成同宽的 spinner，标记列不跳动。
struct SettingsTrailingAccessory: View {
    let systemImage: String
    var rotation: Angle = .zero
    var isBusy = false
    /// 行尾标记通常只是装饰，行本身已经说清楚动作；单独成钮时（Token 刷新）要留给旁白。
    var isDecorative = true

    @ScaledMetric(relativeTo: .body)
    private var pointSize: CGFloat = SettingsLayoutMetrics.trailingAccessoryPointSize
    @ScaledMetric(relativeTo: .body)
    private var width: CGFloat = SettingsLayoutMetrics.trailingAccessoryWidth

    var body: some View {
        Group {
            if isBusy {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: pointSize, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .tertiaryLabel))
                    .rotationEffect(rotation)
            }
        }
        .frame(width: width)
        .accessibilityHidden(isDecorative)
    }
}
