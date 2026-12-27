import SwiftUI

/// MeeGo / Harmattan 图标底板不是规则圆角矩形，也不是完全对称的超椭圆。
/// 归一化 Bézier 控制点让上下边略平、左右边轻微收腰，并保留四角细微不同的饱满度。
struct WorkspaceIconMeeGoShape: Shape {
    func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }

        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(
                x: rect.minX + rect.width * x,
                y: rect.minY + rect.height * y
            )
        }

        var path = Path()
        path.move(to: point(0.27, 0.045))
        path.addCurve(
            to: point(0.75, 0.035),
            control1: point(0.41, 0.018),
            control2: point(0.61, 0.015)
        )
        path.addCurve(
            to: point(0.955, 0.26),
            control1: point(0.88, 0.045),
            control2: point(0.945, 0.14)
        )
        path.addCurve(
            to: point(0.95, 0.72),
            control1: point(0.985, 0.40),
            control2: point(0.98, 0.59)
        )
        path.addCurve(
            to: point(0.71, 0.955),
            control1: point(0.93, 0.85),
            control2: point(0.84, 0.945)
        )
        path.addCurve(
            to: point(0.26, 0.96),
            control1: point(0.57, 0.985),
            control2: point(0.40, 0.985)
        )
        path.addCurve(
            to: point(0.045, 0.70),
            control1: point(0.14, 0.945),
            control2: point(0.055, 0.84)
        )
        path.addCurve(
            to: point(0.055, 0.25),
            control1: point(0.018, 0.57),
            control2: point(0.025, 0.39)
        )
        path.addCurve(
            to: point(0.27, 0.045),
            control1: point(0.065, 0.13),
            control2: point(0.15, 0.055)
        )
        path.closeSubpath()
        return path
    }
}

/// 项目图标的唯一视觉实现。工作区胶囊、会话项目锚点和侧栏都复用它，
/// 仅通过尺寸形成层级，不再各自维护底色、轮廓和 Emoji 比例。
struct WorkspaceProjectIconTile: View {
    @Environment(\.colorScheme) private var colorScheme

    let content: WorkspaceProjectIconContent
    let size: CGFloat
    let tokens: ThemeTokens

    var body: some View {
        Group {
            switch content {
            case let .character(character):
                Image(character.assetName)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(WorkspaceIconMeeGoShape())
            case let .emoji(emoji):
                Text(emoji)
                    .font(.system(size: size * 0.58))
                    .frame(width: size, height: size)
                    .background(
                        emojiTint(emoji).opacity(colorScheme == .dark ? 0.30 : 0.18),
                        in: WorkspaceIconMeeGoShape()
                    )
            }
        }
        .overlay {
            WorkspaceIconMeeGoShape()
                .stroke(
                    tokens.border.opacity(colorScheme == .dark ? 0.72 : 0.42),
                    lineWidth: size >= 20 ? 0.75 : 0.5
                )
        }
        .accessibilityHidden(true)
    }

    private func emojiTint(_ emoji: String) -> Color {
        let palette: [Color] = [
            Color(red: 0.91, green: 0.63, blue: 0.48),
            Color(red: 0.47, green: 0.67, blue: 0.78),
            Color(red: 0.76, green: 0.64, blue: 0.42),
            Color(red: 0.88, green: 0.72, blue: 0.34),
            Color(red: 0.64, green: 0.70, blue: 0.48),
            Color(red: 0.72, green: 0.53, blue: 0.72),
        ]
        return palette[WorkspaceAppearanceStore.tintIndex(for: emoji, count: palette.count)]
    }
}

/// 仅在图标选择器真正打开时按需计算其他工作区已占用的图标集合，
/// 避免顶部胶囊栏每次渲染都对全部项目做 O(N²) 集合构造。
enum WorkspaceProjectChipIconExclusions {
    @MainActor
    static func unavailableCharacterIDs(
        for projectID: String,
        allProjectIDs: [String],
        style: WorkspaceIconStyle,
        profileID: String,
        appearanceStore: WorkspaceAppearanceStore
    ) -> Set<String> {
        guard allProjectIDs.count <= WorkspaceAppearanceStore.characters(for: style).count else {
            return []
        }
        let assignments = appearanceStore.characterAssignments(
            style: style,
            profileID: profileID,
            projectIDs: allProjectIDs
        )
        return Set(
            assignments.compactMap { otherProjectID, character in
                otherProjectID == projectID ? nil : character.id
            }
        )
    }

    @MainActor
    static func unavailableEmoji(
        for projectID: String,
        allProjectIDs: [String],
        profileID: String,
        appearanceStore: WorkspaceAppearanceStore
    ) -> Set<String> {
        guard allProjectIDs.count <= WorkspaceAppearanceStore.builtInEmoji.count else {
            return []
        }
        let assignments = appearanceStore.emojiAssignments(
            profileID: profileID,
            projectIDs: allProjectIDs
        )
        return Set(
            assignments.compactMap { otherProjectID, emoji in
                otherProjectID == projectID ? nil : emoji
            }
        )
    }
}

/// 胶囊表面材质修饰符（材质 A）：
/// - 选中或正在参与 1:1 横滑过渡的胶囊将 `.workbenchGlassSurface` 直接应用在前景内容 `HStack` 上，
///   避免放入 `.background { Color.clear.workbenchGlassSurface(...) }` 时在 iOS 26/27 `GlassEffectContainer`
///   中被玻璃透镜覆盖导致头像与文字发灰模糊；
/// - 其余静止非选中胶囊使用轻量底板（无模糊、无阴影），避免全顶栏 N 个玻璃离屏 pass。
struct WorkspaceProjectChipSurfaceModifier: ViewModifier {
    let surfaceMode: WorkspaceStripChipChromePolicy.SurfaceMode
    let tintLevel: Double
    let tokens: ThemeTokens

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.themeInterfaceStyle) private var interfaceStyle

    private var increasedContrast: Bool {
        colorSchemeContrast == .increased
    }

    func body(content: Content) -> some View {
        switch surfaceMode {
        case .fullGlass:
            content
                .workbenchGlassSurface(
                    shape: Capsule(),
                    tokens: tokens,
                    tintLevel: tintLevel,
                    interactive: true
                )
        case .lightweightBackdrop:
            content
                .background {
                    Capsule()
                        .fill(lightweightFill)
                        .overlay {
                            Capsule()
                                .strokeBorder(
                                    lightweightBorder,
                                    lineWidth: (reduceTransparency || increasedContrast) ? 0.75 : 0.5
                                )
                        }
                }
        }
    }

    private var lightweightFill: Color {
        if reduceTransparency || increasedContrast {
            return tokens.elevatedSurface
        }
        if interfaceStyle == .classic {
            return tokens.surface.opacity(colorScheme == .light ? 0.86 : 0.78)
        }
        return tokens.elevatedSurface.opacity(colorScheme == .light ? 0.68 : 0.56)
    }

    private var lightweightBorder: Color {
        if reduceTransparency || increasedContrast {
            return tokens.border.opacity(increasedContrast ? 0.72 : 0.52)
        }
        return colorScheme == .light
            ? Color.black.opacity(0.06)
            : Color.white.opacity(0.10)
    }
}

/// 44pt 的项目胶囊：选中项展开成带名称的胶囊，其余收缩成头像圆，整行只占一条控件带。
/// 横滑期间读取本胶囊专属 `@Observable` 过渡槽实现 1:1 跟手展开/收缩（远端胶囊零失效）；
/// 仅活跃/选中胶囊使用完整玻璃表面，其余非选中胶囊使用无模糊轻量底板，并去掉外层组 `.opacity` 波形衰减。
struct WorkspaceProjectChip: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let project: AgentProject
    let profileID: String
    let appearanceStore: WorkspaceAppearanceStore
    let iconStyle: WorkspaceIconStyle
    let displayedIcon: WorkspaceProjectIconContent
    let allProjectIDs: [String]
    let isUnavailable: Bool
    /// 逻辑选中态（用于无障碍语义以及首帧未收到滚动几何回调时的展开兜底）。
    let isSelected: Bool
    /// 宽屏信息密度底值。名称可半展开，但选中材质仍只读取分页进度。
    let restingNameDisclosure: CGFloat
    var nameWidthLimit: CGFloat? = nil
    /// 当前胶囊专属的滚动过渡槽；仅当本胶囊位于受影响邻域内时才会产生属性更新。
    let transitionSlot: WorkspaceChipTransitionSlot?
    let allowsCustomization: Bool
    let tokens: ThemeTokens
    let action: () -> Void
    let onOpenGitChanges: () -> Void
    let onConfirmRemove: () -> Void

    @State private var isPresentingIconPicker = false
    @State private var isPresentingRemoveConfirmation = false
    @State private var measuredNameWidth: CGFloat = 0

    var body: some View {
        let progress = WorkspaceProjectChipPresentation.resolvedSelectionProgress(
            reduceMotion: reduceMotion,
            slotProgress: transitionSlot?.selectionProgress,
            isSelected: isSelected
        )
        let resolvedNameWidth = WorkspaceProjectChipPresentation.resolvedNameWidth(
            measuredNameWidth: min(measuredNameWidth, nameWidthLimit ?? .infinity),
            restingNameDisclosure: restingNameDisclosure,
            selectionProgress: progress
        )
        let restingNameOpacity = min(1, restingNameDisclosure * 1.6)
        let nameOpacity = restingNameOpacity + (1 - restingNameOpacity) * progress
        let surfaceMode = WorkspaceStripChipChromePolicy.surfaceMode(selectionProgress: progress)

        Button(action: action) {
            HStack(spacing: 0) {
                iconTile

                Text(project.name)
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(
                        tokens.secondaryText.mix(
                            with: tokens.primaryText,
                            by: Double(progress)
                        )
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, 8)
                    .frame(maxWidth: nameWidthLimit, alignment: .leading)
                    .fixedSize()
                    .frame(width: resolvedNameWidth, alignment: .leading)
                    .clipped()
                    .opacity(Double(nameOpacity))
                    .background {
                        // 非选中项首帧的可见文字宽度可能为 0；若直接测裁切后的 Text，
                        // 宽屏底值永远没有机会展开。背景副本固定按完整内容测量，但不参与布局。
                        Text(project.name)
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
        .contextMenu { contextActions }
        .popover(isPresented: $isPresentingIconPicker, arrowEdge: .top) {
            iconPicker
        }
        // iPad 会把 confirmationDialog 适配成 popover；挂在胶囊本身，
        // 让系统在旋转和分栏宽度变化时按当前位置计算箭头，而不是使用整页根视图。
        .confirmationDialog(
            L10n.text("ui.remove_directory"),
            isPresented: $isPresentingRemoveConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.format("ui.remove_directory_value", project.name), role: .destructive) {
                onConfirmRemove()
            }
            .accessibilityIdentifier("workspace.remove.confirm.\(project.id)")
            Button(L10n.text("ui.cancel"), role: .cancel) {
                isPresentingRemoveConfirmation = false
            }
        } message: {
            Text(L10n.text("ui.removing_a_directory_only_removes_it_from_the_workspace"))
        }
        .accessibilityLabel(accessibilitySummary)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("workspace.card.\(project.id)")
    }

    @ViewBuilder
    private var contextActions: some View {
        Button(action: onOpenGitChanges) {
            Label(L10n.text("ui.git_changes"), systemImage: "doc.text.magnifyingglass")
        }
        .accessibilityIdentifier("workspace.card.git.\(project.id)")

        if allowsCustomization {
            Button {
                isPresentingIconPicker = true
            } label: {
                Label(
                    L10n.text("ui.workspace_icon"),
                    systemImage: iconStyle == .emoji ? "face.smiling" : "person.crop.square"
                )
            }
            .accessibilityIdentifier("workspace.card.icon.\(project.id)")
        }

        Button(role: .destructive) {
            isPresentingRemoveConfirmation = true
        } label: {
            Label(L10n.text("ui.remove_directory"), systemImage: "xmark.circle")
        }
        .accessibilityIdentifier("workspace.remove.request.\(project.id)")
    }

    @ViewBuilder
    private var iconTile: some View {
        let size = WorkspaceStripLayout.chipIconSize
        WorkspaceProjectIconTile(
            content: displayedIcon,
            size: size,
            tokens: tokens
        )
        .opacity(isUnavailable ? 0.62 : 1)
    }

    @ViewBuilder
    private var iconPicker: some View {
        switch displayedIcon {
        case let .character(displayedCharacter):
            let unavailableCharacterIDs = WorkspaceProjectChipIconExclusions.unavailableCharacterIDs(
                for: project.id,
                allProjectIDs: allProjectIDs,
                style: iconStyle,
                profileID: profileID,
                appearanceStore: appearanceStore
            )
            WorkspaceCharacterPicker(
                project: project,
                profileID: profileID,
                appearanceStore: appearanceStore,
                style: iconStyle,
                currentCharacterID: displayedCharacter.id,
                unavailableCharacterIDs: unavailableCharacterIDs,
                tokens: tokens
            )
        case let .emoji(displayedEmoji):
            let unavailableEmoji = WorkspaceProjectChipIconExclusions.unavailableEmoji(
                for: project.id,
                allProjectIDs: allProjectIDs,
                profileID: profileID,
                appearanceStore: appearanceStore
            )
            WorkspaceEmojiPicker(
                project: project,
                profileID: profileID,
                appearanceStore: appearanceStore,
                currentEmoji: displayedEmoji,
                unavailableEmoji: unavailableEmoji,
                tokens: tokens
            )
        }
    }

    private var accessibilitySummary: String {
        let status = isUnavailable
            ? L10n.text("ui.need_to_retry")
            : L10n.text("ui.git_status_unknown")
        let selected = isSelected ? L10n.text("ui.selected_b4f8bea5") : ""
        return L10n.format(
            "ui.workspace_card_summary",
            project.name,
            project.path,
            status,
            selected
        )
    }
}
