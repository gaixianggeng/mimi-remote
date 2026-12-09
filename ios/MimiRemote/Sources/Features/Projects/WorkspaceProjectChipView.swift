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

/// 44pt 的项目胶囊：选中项展开成带名称的胶囊，其余收缩成头像圆，整行只占一条控件带。
/// 原来 316×138pt 卡片上有三个可见操作，胶囊只留得下“选中”；Git 变更、换图标和移除目录
/// 都是低频操作，收进长按菜单。分支与 Git 状态改由页面的状态行承担。
struct WorkspaceProjectChip: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let project: AgentProject
    let profileID: String
    let appearanceStore: WorkspaceAppearanceStore
    let iconStyle: WorkspaceIconStyle
    let displayedIcon: WorkspaceProjectIconContent
    let allProjectIDs: [String]
    /// 胶囊本身不再展示 Git 摘要；直接观察 WorkspaceGitStore 决定“Git 变更”菜单项是否可用，
    /// 不再通过 SessionStore 广播牵连整个工作区与详情页重算。
    @ObservedObject var gitStore: WorkspaceGitStore
    let isUnavailable: Bool
    let isSelected: Bool
    /// 距选中项的档数。只用来做透明度和图标微缩的衰减，不改变行高——
    /// 行高一旦随选中位置起伏，横向滚动时整条控件带会上下抖动。
    let distanceFromSelection: Int
    /// 宽屏信息密度底值。名称可半展开，但选中材质仍只读取分页进度。
    let restingNameDisclosure: CGFloat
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
        let progress = selectionProgress
        let restingNameWidth = min(
            measuredNameWidth,
            WorkspaceStripLayout.restingNameWidth
        ) * restingNameDisclosure
        let nameWidth = restingNameWidth + (measuredNameWidth - restingNameWidth) * progress
        let restingNameOpacity = min(1, restingNameDisclosure * 1.6)
        let nameOpacity = restingNameOpacity + (1 - restingNameOpacity) * progress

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
            .padding(.horizontal, 8 + 4 * progress)
            .frame(height: WorkspaceStripLayout.chipHeight)
            // 统一使用交互式透明玻璃胶囊；中性提亮和名称宽度读取同一份 0...1 进度，
            // 旧项目退场与新项目进入同帧发生。
            .contentShape(Capsule())
            .workbenchGlassSurface(
                shape: Capsule(),
                tokens: tokens,
                tintLevel: Double(progress),
                interactive: true
            )
            // 波形衰减：越远离选中项越淡。只动透明度，不动行高——
            // 行高一旦随选中位置起伏，横向滚动时整条控件带会上下抖。
            .opacity(
                WorkspacePagerTransition.chipOpacity(
                    visualDistance: visualDistance,
                    restingNameDisclosure: restingNameDisclosure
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

    /// Reduce Motion 下只在分页落定后静态切换；正常模式读取本胶囊专属槽位。
    private var selectionProgress: CGFloat {
        guard !reduceMotion, let progress = transitionSlot?.selectionProgress else {
            return isSelected ? 1 : 0
        }
        return progress
    }

    private var visualDistance: CGFloat {
        guard !reduceMotion, let distance = transitionSlot?.clampedVisualDistance else {
            return CGFloat(distanceFromSelection)
        }
        return distance
    }

    @ViewBuilder
    private var contextActions: some View {
        Button(action: onOpenGitChanges) {
            Label(L10n.text("ui.git_changes"), systemImage: "doc.text.magnifyingglass")
        }
        .disabled(gitStore.workspaceGitSummaryByPath[project.path]?.isRepository == false)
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
