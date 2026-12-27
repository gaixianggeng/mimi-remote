import SwiftUI

/// 侧栏标题旁的 AI 账号剩余用量入口。与设置页共享三环和窗口选择规则，
/// 在窄侧栏里只缩小图形，仍保留完整的 44pt 点击区。
struct AIUsageRingsControl: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let codexDisplay: CodexUsageWindowsDisplay
    let claudeDisplay: CodexUsageWindowsDisplay
    let includesCodex: Bool
    let includesClaude: Bool
    let agyDisplay: CodexUsageWindowsDisplay
    let includesAgy: Bool
    let usesCondensedVisual: Bool
    let onRefresh: () async -> Void

    init(
        codexDisplay: CodexUsageWindowsDisplay,
        claudeDisplay: CodexUsageWindowsDisplay,
        includesCodex: Bool = true,
        includesClaude: Bool,
        agyDisplay: CodexUsageWindowsDisplay = CodexUsageWindowsDisplay.make(
            rateLimit: nil,
            fallbackDisplayName: "Gemini"
        ),
        includesAgy: Bool = false,
        usesCondensedVisual: Bool = false,
        onRefresh: @escaping () async -> Void
    ) {
        self.codexDisplay = codexDisplay
        self.claudeDisplay = claudeDisplay
        self.includesCodex = includesCodex
        self.includesClaude = includesClaude
        self.agyDisplay = agyDisplay
        self.includesAgy = includesAgy
        self.usesCondensedVisual = usesCondensedVisual
        self.onRefresh = onRefresh
    }

    @State private var showsDetails = false
    @State private var isRefreshing = false

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let metrics = CodexUsageRingMetrics(
            isCompact: horizontalSizeClass == .compact,
            usesCondensedVisual: usesCondensedVisual
        )
        let items = usageItems()

        CombinedUsageRingsGraphic(
            items: items,
            // 仅有两个窗口时（如纯 Gemini）画 2 环避免空内轨；空态或单窗口保留 3 环识别。
            expectedRingCount: items.count == 2 ? 2 : 3,
            diameter: metrics.diameter,
            lineWidth: metrics.lineWidth,
            ringSpacing: metrics.ringSpacing
        )
        .frame(width: metrics.hitSize, height: metrics.hitSize)
        .contentShape(Rectangle())
        .onTapGesture {
            showsDetails.toggle()
        }
        .hoverEffect(.highlight)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(L10n.text("ui.token_quota"))
        .accessibilityValue(accessibilityValue(items: items))
        .accessibilityIdentifier("sidebar.codexUsageRings")
        .accessibilityAction {
            showsDetails.toggle()
        }
        .popover(isPresented: $showsDetails, arrowEdge: .top) {
            usageDetails(tokens: tokens)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents([.height(360), .medium])
                .presentationDragIndicator(.visible)
        }
    }

    private func usageDetails(tokens: ThemeTokens) -> some View {
        let items = usageItems()

        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("ui.token_quota"))
                        .font(themeStore.uiFont(.headline, weight: .semibold))
                        .foregroundStyle(tokens.primaryText)
                    Text(windowSummaryText)
                        .font(themeStore.uiFont(.caption))
                        .foregroundStyle(tokens.secondaryText)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                Button {
                    Task { await refreshUsage() }
                } label: {
                    Group {
                        if isRefreshing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 14, weight: .semibold))
                        }
                    }
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(tokens.secondaryText)
                .background(tokens.surface.opacity(0.72), in: Circle())
                .overlay {
                    Circle()
                        .stroke(tokens.border.opacity(0.72), lineWidth: 1)
                }
                .disabled(isRefreshing)
                .accessibilityLabel(L10n.format("ui.refresh_value_usage", "AI"))
            }

            VStack(spacing: 14) {
                if items.isEmpty {
                    Text(L10n.text("ui.after_refreshing_the_account_window_currently_returned_by"))
                        .font(themeStore.uiFont(.caption))
                        .foregroundStyle(tokens.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Divider().overlay(tokens.border.opacity(0.72))
                        }
                        usageWindowRow(item: item, tokens: tokens)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                if includesCodex {
                    usageCreditLine(name: "Codex", display: codexDisplay)
                }
                if includesClaude {
                    usageCreditLine(name: "Claude", display: claudeDisplay)
                }
                if includesAgy {
                    usageCreditLine(name: "Gemini", display: agyDisplay)
                }
            }
            .foregroundStyle(tokens.secondaryText)
        }
        .padding(16)
        .frame(width: horizontalSizeClass == .compact ? nil : 320)
        .frame(maxWidth: horizontalSizeClass == .compact ? .infinity : nil, alignment: .leading)
    }

    private func usageWindowRow(item: CombinedUsageItem, tokens: ThemeTokens) -> some View {
        let progress = item.window.remainingProgress ?? 0

        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle()
                    .stroke(item.tint, lineWidth: 2.5)
                    .frame(width: 12, height: 12)
                Text("\(item.providerName) · \(item.window.label)")
                    .font(themeStore.uiFont(.callout, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                    .monospacedDigit()
                Text(item.window.title)
                    .font(themeStore.uiFont(.caption, weight: .medium))
                    .foregroundStyle(tokens.secondaryText)

                Spacer(minLength: 8)

                Text(item.window.remainingText)
                    .font(themeStore.uiFont(.callout, weight: .semibold))
                    .foregroundStyle(
                        item.window.remainingProgress == nil ? tokens.secondaryText : tokens.primaryText
                    )
                    .monospacedDigit()
            }

            ProgressView(value: progress)
                .tint(item.tint)
                .opacity(item.window.remainingProgress == nil ? 0.3 : 1)

            Text(item.window.resetText)
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.secondaryText)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            L10n.format("ui.value_remaining_usage", item.window.accessibilityName)
        )
        .accessibilityValue(
            L10n.format(
                "ui.usage_window_accessibility_value",
                item.window.remainingText,
                item.window.resetText
            )
        )
    }

    private func refreshUsage() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await onRefresh()
    }

    private func usageItems() -> [CombinedUsageItem] {
        CombinedUsageItem.make(
            codexDisplay: codexDisplay,
            claudeDisplay: claudeDisplay,
            includesCodex: includesCodex,
            includesClaude: includesClaude,
            agyDisplay: agyDisplay,
            includesAgy: includesAgy,
            colorScheme: colorScheme
        )
    }

    private var windowSummaryText: String {
        var summaries: [String] = []
        if includesCodex {
            summaries.append(codexDisplay.windowSummaryText)
        }
        if includesClaude {
            summaries.append(claudeDisplay.windowSummaryText)
        }
        if includesAgy {
            summaries.append(agyDisplay.windowSummaryText)
        }
        if summaries.isEmpty {
            return L10n.text("ui.account_usage_has_not_been_obtained_yet")
        }
        return summaries.joined(separator: " · ")
    }

    private func usageCreditLine(
        name: String,
        display: CodexUsageWindowsDisplay
    ) -> some View {
        HStack(spacing: 7) {
            Image(systemName: display.hasLiveData ? "checkmark.seal" : "info.circle")
                .font(.system(size: 12, weight: .semibold))
            // name 与 creditText 已分别完成本地化；按原文组合，避免 Xcode 抽取裸 `%@: %@` key。
            Text(verbatim: "\(name): \(display.creditText)")
                .font(themeStore.uiFont(.caption, weight: .medium))
                .lineLimit(2)
        }
    }

    private func accessibilityValue(items: [CombinedUsageItem]) -> String {
        guard !items.isEmpty else {
            return L10n.text("ui.account_usage_has_not_been_obtained_yet")
        }
        return items
            .map { "\($0.providerName)\($0.window.accessibilityName)\($0.window.remainingText)" }
            .joined(separator: L10n.text("ui.list_separator"))
    }
}

/// 顶层导航只维护语义与 outline / fill 配对，避免 iPhone Tab 与 iPad 侧栏各自挑选图标。
enum WorkbenchNavigationIcon {
    case sessions
    case workspaces
    case devices
    case me

    var assetName: String {
        switch self {
        case .sessions: return "SessionsNavigation"
        case .workspaces: return "WorkspaceNavigation"
        case .devices: return "DevicesNavigation"
        case .me: return "MeNavigation"
        }
    }

    /// 底部 Tab、侧栏导航行和侧栏「我的」共用这一张模板图，避免同一个入口在三处
    /// 长得不一样。原生 Tab 按图片固有尺寸排版，所以四个资源共用 24pt 矢量画布。
    /// 选中态由各自的容器表达（系统 Tab 胶囊、侧栏自绘背景与色条），不再依赖
    /// SF Symbol 的 outline/fill 变体。
    func navigationImage() -> Image {
        Image(assetName).renderingMode(.template)
    }
}

/// 固定导航入口自绘选中态，避免 iOS 26 SidebarListStyle 自动套用过圆的胶囊背景。
struct WorkbenchSidebarDestinationButton: View {
    @EnvironmentObject private var themeStore: ThemeStore
    /// 与会话行、设置行同一条字号通路：先跟随系统字号，再叠应用内比例（#563）。
    @ScaledMetric(relativeTo: .body) private var titlePointSize: CGFloat = 17

    let title: String
    let icon: WorkbenchNavigationIcon
    let isSelected: Bool
    let tokens: ThemeTokens
    let accessibilityIdentifier: String
    let action: () -> Void

    private var titleColor: Color {
        isSelected ? tokens.primaryText : tokens.listTitleText
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                // 照 Notion 的导航页签：未选中的图标和文字同为列表标题灰，选中才提亮。
                icon.navigationImage()
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
                    .font(themeStore.uiFont(size: 18, weight: isSelected ? .semibold : .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isSelected ? tokens.accentText : titleColor)
                    .frame(width: 24)

                Text(title)
                    .font(themeStore.uiFont(size: titlePointSize, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(titleColor)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .listRowInsets(.init(top: 2, leading: 8, bottom: 2, trailing: 8))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
        .accessibilityLabel(title)
        .accessibilityValue(isSelected ? L10n.text("ui.selected") : L10n.text("ui.not_selected"))
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

/// 宽屏浮动侧栏让列表铺满整列，底部入口叠在列表下沿；
/// 其他布局仍保留稳定 Footer，避免改变 iPhone 与覆盖式侧栏行为。
struct WorkbenchSidebarContentLayout<Content: View, Footer: View>: View {
    let usesFloatingSurface: Bool
    private let content: Content
    private let footer: Footer

    init(
        usesFloatingSurface: Bool,
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.usesFloatingSurface = usesFloatingSurface
        self.content = content()
        self.footer = footer()
    }

    @ViewBuilder
    var body: some View {
        if usesFloatingSurface {
            content
                // 列表视口仍延伸到面板底部，滚动内容的底部留白随 Footer 实际高度（含收边渐隐、
                // 大字号）变化：滚到底时最后一行完整停在渐隐上方。之前固定 64pt 再 overlay，
                // 按钮后方没有底色，行文字会从胶囊之间和旁边露出来（#993）。
                // SidebarListStyle 自带的底部内容边距会叠在 inset 上，多出一截空白，这里归零。
                .contentMargins(.bottom, 0, for: .scrollContent)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    footer
                }
        } else {
            VStack(spacing: 0) {
                content
                footer
            }
        }
    }
}

/// 贴边侧栏：全局配置固定在左侧；只有主内容没有独立 FAB 的布局才在右侧补充创建入口。
/// 浮动侧栏：没有创建入口，「设备」「我的」合成一枚等分胶囊，在侧栏内水平居中（#993）。
struct WorkbenchSidebarFooter: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let tokens: ThemeTokens
    let usesFloatingSurface: Bool
    let bottomSafeAreaInset: CGFloat
    let isMeSelected: Bool
    let isDevicesSelected: Bool
    let onOpenDevices: (() -> Void)?
    let onOpenSettings: () -> Void
    let onNewSession: () -> Void
    let newSessionPresentationNamespace: Namespace.ID?

    init(
        tokens: ThemeTokens,
        usesFloatingSurface: Bool = false,
        bottomSafeAreaInset: CGFloat = 0,
        isMeSelected: Bool = false,
        isDevicesSelected: Bool = false,
        onOpenDevices: (() -> Void)? = nil,
        onOpenSettings: @escaping () -> Void,
        onNewSession: @escaping () -> Void,
        newSessionPresentationNamespace: Namespace.ID? = nil
    ) {
        self.tokens = tokens
        self.usesFloatingSurface = usesFloatingSurface
        self.bottomSafeAreaInset = bottomSafeAreaInset
        self.isMeSelected = isMeSelected
        self.isDevicesSelected = isDevicesSelected
        self.onOpenDevices = onOpenDevices
        self.onOpenSettings = onOpenSettings
        self.onNewSession = onNewSession
        self.newSessionPresentationNamespace = newSessionPresentationNamespace
    }

    @ViewBuilder
    var body: some View {
        if usesFloatingSurface {
            floatingFooter
        } else {
            attachedFooter
        }
    }

    private var attachedFooter: some View {
        // footer 下方还包含系统安全区；向下补偿其一半（最多 10pt），让控件在整块可见底栏中视觉居中，
        // 同时仍把完整触控区域留在安全区之上。
        let safeAreaVisualOffset = min(max(bottomSafeAreaInset, 0) / 2, 10)

        return footerButtonRow
            .offset(y: safeAreaVisualOffset)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(tokens.border.opacity(0.55))
                    .frame(height: 1)
            }
    }

    /// 浮动侧栏的列表滚到这里时先淡出、再被同色底板接住：胶囊后方和间隙里不再露出行文字。
    /// 渐隐和侧栏上沿同一组 smoothstep 色标，只是方向相反；渐隐不接收触摸，点按穿到下面的行。
    private var floatingFooter: some View {
        VStack(spacing: 0) {
            LinearGradient(
                stops: WorkbenchSidebarTopScrollEdgeFade.stops(
                    color: tokens.sidebarSurfaceBackground,
                    intensity: 1
                ),
                startPoint: .bottom,
                endPoint: .top
            )
            .frame(height: WorkbenchSidebarTopScrollEdgeFade.fadeHeight)
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            floatingDestinationBar
                // 左右与底边同一档内距，胶囊与面板圆角之间的留白看起来一样宽。
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 10)
                .background(tokens.sidebarSurfaceBackground)
        }
    }

    /// 两个入口共用一枚透明玻璃胶囊、等分宽度，读法与紧凑布局的底部玻璃 Tab 一致：
    /// 选中项是胶囊里的一块中性提亮，不再一个有底、一个透明。
    private var floatingDestinationBar: some View {
        HStack(spacing: 0) {
            if let onOpenDevices {
                floatingDestinationButton(
                    title: L10n.text("ui.devices"),
                    icon: .devices,
                    isSelected: isDevicesSelected,
                    accessibilityIdentifier: "sidebar.devices",
                    action: onOpenDevices
                )
            }
            floatingDestinationButton(
                title: L10n.text("ui.me"),
                icon: .me,
                isSelected: isMeSelected,
                accessibilityIdentifier: "sidebar.me",
                action: onOpenSettings
            )
        }
        .workbenchGlassSurface(shape: Capsule(), tokens: tokens, interactive: true)
    }

    private func floatingDestinationButton(
        title: String,
        icon: WorkbenchNavigationIcon,
        isSelected: Bool,
        accessibilityIdentifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label {
                Text(title)
                    .font(themeStore.uiFont(.subheadline, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            } icon: {
                destinationIcon(icon)
            }
            .frame(maxWidth: .infinity, minHeight: 38)
            .background {
                if isSelected {
                    Capsule().fill(
                        WorkbenchChromeMaterial<Capsule>.selectionTint(
                            tokens: tokens,
                            reduceTransparency: reduceTransparency
                        )
                    )
                }
            }
            // 内距放在按钮里：胶囊边缘也算点按区域，整枚胶囊保持 44pt 高。
            .padding(3)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? tokens.accentText : tokens.secondaryText)
        .accessibilityLabel(title)
        .accessibilityValue(
            isSelected ? L10n.text("ui.selected") : L10n.text("ui.not_selected")
        )
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    /// 与侧栏导航行、底部 Tab 用同一张图；尺寸对齐 WorkbenchChromeIcon 的符号框，
    /// 免得同一列里资源图比 SF Symbol 大一圈。
    private func destinationIcon(_ icon: WorkbenchNavigationIcon) -> some View {
        icon.navigationImage()
            .resizable()
            .scaledToFit()
            .frame(
                width: WorkbenchChromeIconMetrics.symbolFrame,
                height: WorkbenchChromeIconMetrics.symbolFrame
            )
    }

    private var footerButtonRow: some View {
        HStack(spacing: 4) {
            if let onOpenDevices {
                Button(action: onOpenDevices) {
                    Label(L10n.text("ui.devices"), systemImage: "laptopcomputer.and.iphone")
                        .font(themeStore.uiFont(.subheadline, weight: .medium))
                        .padding(.horizontal, 12)
                        .frame(height: 44)
                        // .plain 与未选中态的 .clear 外层背景不会给 label 补出整枚胶囊命中区。
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(isDevicesSelected ? tokens.accentText : tokens.secondaryText)
                .background(Capsule().fill(isDevicesSelected ? tokens.selectionFill : .clear))
                .accessibilityAddTraits(isDevicesSelected ? .isSelected : [])
                .accessibilityIdentifier("sidebar.devices")
            }
            meButton

            Spacer(minLength: 0)

            if Self.showsNewSessionButton(usesFloatingSurface: usesFloatingSurface) {
                newSessionButton
            }
        }
    }

    /// 宽 iPad 浮动侧栏与主内容同时可见，主内容右下角已经提供创建入口。
    /// 侧栏只保留“我的”，避免同一屏出现两个同级的新建会话按钮。
    static func showsNewSessionButton(usesFloatingSurface: Bool) -> Bool {
        !usesFloatingSurface
    }

    private var meButton: some View {
        Button(action: onOpenSettings) {
            meButtonLabel
        }
        .buttonStyle(.plain)
        .foregroundStyle(isMeSelected ? tokens.accentText : tokens.secondaryText)
        .background {
            // 贴边侧栏本身就是实色板，磨砂在实色上只会发灰；这里用实色填充表达选中。
            // 浮动侧栏的「我的」在 floatingDestinationBar 里，不走这里。
            Capsule().fill(
                isMeSelected ? tokens.selectionFill : tokens.surface.opacity(0.72)
            )
        }
        .overlay {
            Capsule()
                .stroke(tokens.border.opacity(0.6), lineWidth: 1)
        }
        .accessibilityLabel(L10n.text("ui.me"))
        .accessibilityValue(
            isMeSelected ? L10n.text("ui.selected") : L10n.text("ui.not_selected")
        )
        .accessibilityAddTraits(isMeSelected ? .isSelected : [])
        .accessibilityIdentifier("sidebar.me")
    }

    private var meButtonLabel: some View {
        compactMeButtonLabel
            .padding(.horizontal, 12)
            .frame(height: 44)
            .contentShape(Capsule())
    }

    private var compactMeButtonLabel: some View {
        Label {
            Text(L10n.text("ui.me"))
                .font(themeStore.uiFont(.subheadline, weight: .medium))
        } icon: {
            destinationIcon(.me)
        }
    }

    @ViewBuilder
    private var newSessionButton: some View {
        if let newSessionPresentationNamespace {
            newSessionButtonContent
                .matchedTransitionSource(
                    id: NewSessionPresentationSource
                        .sidebarNewSession
                        .transitionSourceID,
                    in: newSessionPresentationNamespace
                )
        } else {
            newSessionButtonContent
        }
    }

    private var newSessionButtonContent: some View {
        // 主操作是这一屏唯一不走磨砂的 chrome：它靠实心主题色说明“下一步在这里”，
        // 全系统一致。之前 iOS 26 走 glassProminent，同一枚加号在新旧系统上分别是
        // 玻璃和实色，还会和旁边的磨砂「我的」凑成两种材质。
        Button(action: onNewSession) {
            newSessionIcon
                .frame(width: 36, height: 36)
                .background(tokens.primaryAction, in: Circle())
                .overlay {
                    Circle()
                        .stroke(tokens.primaryAction.opacity(0.72), lineWidth: 1)
                }
                .contentShape(Circle())
                .frame(
                    width: WorkbenchChromeIconMetrics.minimumHitTarget,
                    height: WorkbenchChromeIconMetrics.minimumHitTarget
                )
        }
        .buttonStyle(.plain)
        .foregroundStyle(tokens.primaryActionForeground)
        .accessibilityLabel(L10n.text("ui.new_session_3da224c4"))
        .accessibilityIdentifier("sidebar.newSession")
    }

    private var newSessionIcon: some View {
        // 加号在通用 15pt 规格下实际墨迹偏小且略向下；主创建动作单独做光学校正，避免误伤其他图标。
        Image(systemName: "plus")
            .font(.system(size: 17, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .frame(width: 20, height: 20)
            .offset(y: -0.5)
    }
}

/// 侧边栏是任务监视器，不重复主列表的路径和完整状态；形状先表达优先级，
/// 文字只补充“为什么需要回来”与紧凑时间，灰阶和窄栏下仍可扫读。
///
/// 与详情列表行的分工（#547）：iPad 横屏两列并排时，同一条会话不能读成复印件。
/// - 侧栏行：只有状态标记、项目头像（组头一次）、标题和一个尾部值。尾部值按分区说
///   「为什么要回来」：待你处理写状态文案，运行中写已运行时长，刚完成 / 最近写时间。
///   不显示路径、预览、运行时与完整状态。
/// - 详情行：完整状态、路径与预览，时间是会话自己的活动时间。
/// - 值班表（待你处理 / 运行中 / 刚完成）的标题保持列表标题色；跳转器（置顶 / 最近）
///   不画状态标记，标题降到二级灰，选中时才提亮。
struct SessionSidebarMonitorRow: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// 侧栏最近条目比导航入口低一档：标题 subheadline 15、时间 footnote 13；
    /// 同样先跟随系统字号，再叠应用内比例（#563）。
    @ScaledMetric(relativeTo: .subheadline) private var titlePointSize: CGFloat = 15
    @ScaledMetric(relativeTo: .footnote) private var detailPointSize: CGFloat = 13

    let session: AgentSession
    let kind: SessionSidebarSectionKind
    let isSelected: Bool
    let isRecentlyCompleted: Bool
    let completionObservedAt: Date?
    var showsStateMarker: Bool = true
    let projectIcon: WorkspaceProjectIconContent?
    let runtimeActivitySnapshot: RuntimeActivitySnapshot?
    var memberSlot: MemberActivitySlot? = nil

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        HStack(spacing: 8) {
            // 所有状态共用固定 leading 槽；同项目后续行只隐藏视觉菊花，
            // 仍保留“进行中”无障碍语义，同时避免标题横向跳动。
            Group {
                if isRecentlyCompleted {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tokens.success)
                        .accessibilityHidden(true)
                } else if showsStateMarker {
                    stateMarker(tokens: tokens)
                } else if kind == .running {
                    Color.clear
                        .accessibilityLabel(L10n.text("ui.in_progress"))
                } else {
                    Color.clear
                        .accessibilityHidden(true)
                }
            }
                .frame(width: 12, height: 12)

            Group {
                if let projectIcon {
                    WorkspaceProjectIconTile(content: projectIcon, size: 20, tokens: tokens)
                } else {
                    Color.clear
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 20, height: 20)

            let accessibility = dynamicTypeSize.isAccessibilitySize
            let layout = accessibility
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SessionListPresentation.titleDisplayText(for: session))
                        .font(themeStore.uiFont(size: titlePointSize, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(titleColor(tokens: tokens))
                        .lineLimit(accessibility ? nil : 1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let memberSlot { MemberActivityLabel(slot: memberSlot) }
                }

                detail(tokens: tokens)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(rowFill(tokens: tokens))
                .padding(.vertical, 2)
        }
        .animation(
            MimiMotion.stateTransition.animation(reduceMotion: reduceMotion),
            value: isRecentlyCompleted
        )
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func stateMarker(tokens: ThemeTokens) -> some View {
        switch kind {
        case .needYou:
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(tokens.warning.opacity(0.20))
                .overlay {
                    Image(systemName: "exclamationmark")
                        .font(themeStore.uiFont(size: 7, weight: .bold))
                        .foregroundStyle(tokens.warning)
                }
                .accessibilityLabel(L10n.text("ui.needs_you"))
        case .running:
            // 运行态直接使用系统不定进度菊花：由系统负责持续动画、Reduce Motion
            // 与前后台恢复，避免自绘缺口圆环停留在静态帧。
            ProgressView()
                .controlSize(.mini)
                .tint(tokens.tint(for: .active))
                .accessibilityLabel(L10n.text("ui.in_progress"))
        case .justCompleted, .pinned, .recent:
            Color.clear
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func detail(tokens: ThemeTokens) -> some View {
        Group {
            switch kind {
            case .needYou:
                // 与会话页、工作区页和对话顶部同一份状态文案（#546）：审批载荷还没到时
                // 也按活动状态写「待审批」，失败写「失败」。
                Text(session.displayStatus(foregroundActivity: nil).title)
            case .running:
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(runningDuration(at: context.date))
                }
            case .justCompleted:
                if let date = completionObservedAt {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(timestampText(for: date, now: context.date))
                    }
                }
            case .pinned, .recent:
                if let date = session.recencyAt ?? session.updatedAt ?? session.createdAt {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(timestampText(for: date, now: context.date))
                    }
                }
            }
        }
        .font(themeStore.uiFont(size: detailPointSize))
        .foregroundStyle(kind == .needYou ? tokens.conversationSecondaryText : tokens.conversationTertiaryText)
        .monospacedDigit()
        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
        .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
    }

    private func titleColor(tokens: ThemeTokens) -> Color {
        if isSelected {
            return tokens.primaryText
        }
        return kind.isDutyBoard ? tokens.listTitleText : tokens.secondaryText
    }

    private func rowFill(tokens: ThemeTokens) -> Color {
        if isSelected {
            return tokens.selectionFill
        }
        return .clear
    }

    private func runningDuration(at now: Date) -> String {
        // 电脑端在跑时没有本端的 turn 开始时间，用持有方切到执行态的时刻。
        let computerBusySince = session.isRunningOnComputer ? session.claudeOwner?.statusUpdatedAt : nil
        let start = runtimeActivitySnapshot?.turnStartedAt
            ?? computerBusySince
            ?? session.updatedAt
            ?? session.createdAt
            ?? now
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        if seconds < 60 { return "<1m" }
        if seconds < 3_600 { return "\(seconds / 60)m" }
        return "\(seconds / 3_600)h"
    }

    /// 与会话页、工作区页的会话行同一种时间写法（今天 HH:mm / 昨天 / 月日），
    /// iPad 横屏一屏之内同一条会话不再出现「6m」和「22:15」两种表示（#546）。
    private func timestampText(for date: Date, now: Date) -> String {
        SessionListPresentation.timestampText(
            for: date,
            now: now,
            calendar: calendar,
            locale: locale,
            timeZone: timeZone
        )
    }

}

struct CodexUsageRingMetrics {
    let diameter: CGFloat
    let lineWidth: CGFloat
    let ringSpacing: CGFloat
    let hitSize: CGFloat

    init(isCompact: Bool, usesCondensedVisual: Bool = false) {
        if usesCondensedVisual {
            diameter = 30
            lineWidth = 3
            ringSpacing = 1.4
        } else {
            diameter = isCompact ? 32 : 36
            lineWidth = isCompact ? 3 : 3.2
            ringSpacing = isCompact ? 1.5 : 1.8
        }
        // 图形在 iPhone 上收紧，但点击区始终保持 44pt，兼顾窄屏排版和触控可用性。
        hitSize = 44
    }
}

#if DEBUG
#Preview(L10n.text("ui.token_quota")) {
    let codex = CodexUsageWindowsDisplay.make(
        rateLimit: RateLimitSummary(
            limitName: "Codex",
            secondaryUsedPercent: 44,
            secondaryWindowDurationMins: 10_080
        )
    )
    let claude = CodexUsageWindowsDisplay.make(
        rateLimit: RateLimitSummary(
            limitName: "Claude",
            primaryUsedPercent: 48,
            secondaryUsedPercent: 0,
            primaryWindowDurationMins: 10_080,
            secondaryWindowDurationMins: 300
        ),
        fallbackDisplayName: "Claude"
    )
    let pending = CodexUsageWindowsDisplay.make(rateLimit: nil)

    HStack(spacing: 24) {
        AIUsageRingsControl(
            codexDisplay: codex,
            claudeDisplay: claude,
            includesClaude: true,
            onRefresh: {}
        )
            .environment(\.horizontalSizeClass, .regular)
        AIUsageRingsControl(
            codexDisplay: codex,
            claudeDisplay: claude,
            includesClaude: true,
            onRefresh: {}
        )
            .environment(\.horizontalSizeClass, .compact)
        AIUsageRingsControl(
            codexDisplay: pending,
            claudeDisplay: pending,
            includesClaude: true,
            onRefresh: {}
        )
            .environment(\.horizontalSizeClass, .compact)
    }
    .environmentObject(ThemeStore())
    .padding(20)
}
#endif
