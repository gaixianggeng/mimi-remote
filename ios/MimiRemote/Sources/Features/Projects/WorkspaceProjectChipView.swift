import SwiftUI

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

/// D2 材质 A 胶囊底板：仅选中项保留完整玻璃与阴影，非选中项使用轻量底板（无模糊、无阴影）。
/// 放在 `.background` 层中，保持前景 `HStack` 视图身份稳定，确保停稳后 spring 展开名称平滑过渡。
private struct WorkspaceProjectChipBackdrop: View {
    let isSelected: Bool
    let tokens: ThemeTokens

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.themeInterfaceStyle) private var interfaceStyle

    private var increasedContrast: Bool {
        colorSchemeContrast == .increased
    }

    var body: some View {
        switch WorkspaceStripChipChromePolicy.surfaceMode(isSelected: isSelected) {
        case .fullGlass:
            Color.clear
                .workbenchGlassSurface(
                    shape: Capsule(),
                    tokens: tokens,
                    tintLevel: 1,
                    interactive: true
                )
        case .lightweightBackdrop:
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
/// D2（材质 A + 宽度 B）：拖动期不跟手改宽，停稳后 spring 展开名称；
/// 仅选中保留完整玻璃与阴影，非选中改用轻量底板，并移除外层组 `.opacity` 波形衰减。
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
    /// 逻辑选中态（用于无障碍语义）。
    let isSelected: Bool
    /// 呈现展开与材质选中态：拖动期保持冻结，停稳或点击胶囊后以 spring 切换。
    let isExpanded: Bool
    /// 宽屏信息密度底值。名称可半展开，但选中材质仍只随 `isExpanded` 切换。
    let restingNameDisclosure: CGFloat
    let allowsCustomization: Bool
    let tokens: ThemeTokens
    let action: () -> Void
    let onOpenGitChanges: () -> Void
    let onConfirmRemove: () -> Void

    @State private var isPresentingIconPicker = false
    @State private var isPresentingRemoveConfirmation = false
    @State private var measuredNameWidth: CGFloat = 0

    var body: some View {
        let restingNameWidth = min(
            measuredNameWidth,
            WorkspaceStripLayout.restingNameWidth
        ) * restingNameDisclosure
        let nameWidth = isExpanded ? measuredNameWidth : restingNameWidth
        let restingNameOpacity = min(1, restingNameDisclosure * 1.6)
        let nameOpacity: CGFloat = isExpanded ? 1 : restingNameOpacity

        Button(action: action) {
            HStack(spacing: 0) {
                iconTile

                Text(project.name)
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(
                        isExpanded ? tokens.primaryText : tokens.secondaryText
                    )
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.leading, 8)
                    .frame(width: nameWidth, alignment: .leading)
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
            .padding(.horizontal, isExpanded ? 12 : 8)
            .frame(height: WorkspaceStripLayout.chipHeight)
            .contentShape(Capsule())
            .background {
                WorkspaceProjectChipBackdrop(
                    isSelected: isExpanded,
                    tokens: tokens
                )
            }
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
