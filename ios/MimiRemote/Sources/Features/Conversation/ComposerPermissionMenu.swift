import SwiftUI

/// 权限入口分别展示服务端报告的当前权限，以及本地将在下一轮发送的选择。
struct ComposerPermissionMenu: View {
    let runtimeProvider: String
    let permissionModes: [ComposerPermissionMode]
    let permissionProfiles: [CodexAppServerPermissionProfileSummary]
    let selectedMode: ComposerPermissionMode
    let selectedProfileID: String?
    let activeProfileID: String?
    let preservesThreadPermissionSettings: Bool
    let permissionAccessibilityValue: String
    let tint: Color
    var activePermissionTint: Color? = nil
    let reduceMotion: Bool
    var wrapsTitle = false
    var iconOnly = false
    /// 窄档收进「选项」菜单时作为子菜单出现，入口用普通菜单行而不是工具栏胶囊（#835 D3）。
    var presentsAsSubmenu = false
    let onSelectMode: (ComposerPermissionMode) -> Void
    let onSelectProfile: (CodexAppServerPermissionProfileSummary) -> Void

    var body: some View {
        Menu {
            Section(statusTitle) {
                ForEach(permissionModes) { mode in
                    let detail = mode.menuDetail(for: runtimeProvider)
                    let title = presentsAsSubmenu
                        ? mode.submenuTitle(for: runtimeProvider)
                        : mode.shortTitle(for: runtimeProvider)
                    Button {
                        onSelectMode(mode)
                    } label: {
                        Label(title, systemImage: selection.mode == mode ? "checkmark" : mode.systemImage)
                        Text(detail)
                    }
                    .accessibilityLabel(mode.title)
                    .accessibilityHint(detail)
                    .accessibilityAddTraits(selection.mode == mode ? .isSelected : [])
                }
            }
            if !permissionProfiles.isEmpty {
                Section(L10n.text("ui.advanced_permission_profiles")) {
                    ForEach(permissionProfiles) { profile in
                        Button {
                            onSelectProfile(profile)
                        } label: {
                            Label(profile.id, systemImage: selection.matchesProfile(profile.id) ? "checkmark" : "shield.lefthalf.filled")
                            if let description = profile.description { Text(description) }
                        }
                        .accessibilityHint(profile.description ?? L10n.text("ui.use_named_permission_profile"))
                        .accessibilityAddTraits(selection.matchesProfile(profile.id) ? .isSelected : [])
                    }
                }
            }
        } label: {
            if presentsAsSubmenu {
                Label(
                    selection == .inherited ? L10n.text("ui.permission_mode") : selection.capsuleTitle(for: runtimeProvider),
                    systemImage: selection.capsuleSymbol
                )
            } else {
                toolbarLabel
            }
        }
        .menuOrder(.fixed)
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.permission_mode"))
        .accessibilityValue(permissionAccessibilityValue)
        .accessibilityIdentifier(presentsAsSubmenu ? "" : "composer.permission")
    }

    private var toolbarLabel: some View {
        ComposerPermissionCapsule(
            title: selection.capsuleTitle(for: runtimeProvider),
            systemImage: selection.capsuleSymbol,
            risk: selection.mode == .fullAccess,
            wrapsTitle: wrapsTitle || selection.mode == .fullAccess,
            iconOnly: iconOnly,
            showsChevron: true
        )
        .overlay(alignment: .topTrailing) {
            if hasDivergentActiveSessionPermission {
                Circle()
                    .fill(activePermissionTint ?? tint)
                    .frame(width: 6, height: 6)
                    .offset(x: -4, y: 5)
                    .accessibilityHidden(true)
            }
        }
    }

    private var hasDivergentActiveSessionPermission: Bool {
        ComposerPermissionMenuLabel.hasDivergentActiveSessionPermission(
            preservesThreadSettings: preservesThreadPermissionSettings,
            selectedMode: selectedMode,
            selectedProfileID: selectedProfileID,
            activeProfileID: activeProfileID
        )
    }

    private var statusTitle: String {
        if preservesThreadPermissionSettings {
            guard activeProfileID != nil else { return L10n.text("ui.follow_the_current_thread_permissions") }
            return L10n.format("ui.composer_inherited_permission_value", selection.menuTitle)
        }
        if hasDivergentActiveSessionPermission { return permissionAccessibilityValue }
        return L10n.format("ui.next_turn_permission_value", selection.menuTitle)
    }

    private var selection: ComposerPermissionMenuLabel {
        ComposerPermissionMenuLabel.resolve(
            preservesThreadSettings: preservesThreadPermissionSettings,
            selectedMode: selectedMode,
            selectedProfileID: selectedProfileID,
            activeProfileID: activeProfileID
        )
    }
}

extension ComposerPermissionMode {
    // DeepSeek 的完全文件访问仍可能要求审批。未知运行时也不承诺免审批。
    private func usesTurboLabel(for provider: String) -> Bool {
        let runtime = CodexAppServerSessionRuntime.normalizedRuntimeProvider(provider)
        return self == .fullAccess && RuntimeFeatureSupport.appServerRuntimeProviders.contains(runtime)
    }

    func shortTitle(for provider: String) -> String {
        switch self {
        case .requestApproval: L10n.text("ui.composer_review_short")
        case .acceptEdits: L10n.text("ui.composer_accept_edits_short")
        case .readOnly: L10n.text("ui.composer_read_only_short")
        case .autoApprove: L10n.text("ui.composer_auto_approve_short")
        case .fullAccess:
            usesTurboLabel(for: provider) ? L10n.text("ui.composer_turbo_short") : L10n.text("ui.composer_full_access_short")
        }
    }

    // iOS 的嵌套菜单不显示第二行；在「会话选项」里把关键区别放进标题。
    func submenuTitle(for provider: String) -> String {
        switch self {
        case .requestApproval: L10n.text("ui.composer_review_option")
        case .acceptEdits: L10n.text("ui.composer_accept_edits_option")
        case .readOnly: L10n.text("ui.composer_read_only_option")
        case .autoApprove: L10n.text("ui.composer_auto_approve_option")
        case .fullAccess:
            usesTurboLabel(for: provider) ? L10n.text("ui.composer_turbo_option") : L10n.text("ui.composer_full_access_option")
        }
    }

    func menuDetail(for provider: String) -> String {
        switch self {
        case .requestApproval: L10n.text("ui.composer_review_detail")
        case .acceptEdits: L10n.text("ui.composer_accept_edits_detail")
        case .readOnly: detail
        case .autoApprove: L10n.text("ui.composer_auto_approve_detail")
        case .fullAccess:
            usesTurboLabel(for: provider) ? L10n.text("ui.composer_turbo_detail") : L10n.text("ui.composer_full_access_detail")
        }
    }
}

enum ComposerPermissionMenuLabel: Equatable {
    case inherited
    case sessionProfile(String)
    case nextMode(ComposerPermissionMode)
    case nextProfile(String)

    var mode: ComposerPermissionMode? {
        switch self {
        case .inherited: nil
        case .sessionProfile(let id), .nextProfile(let id): ComposerPermissionMode(builtInPermissionProfileID: id)
        case .nextMode(let mode): mode
        }
    }

    func capsuleTitle(for provider: String) -> String {
        mode?.shortTitle(for: provider) ?? menuTitle
    }

    var menuTitle: String {
        if let mode { return mode.title }
        switch self {
        case .inherited: return L10n.text("ui.composer_inherited_permissions_short")
        case .sessionProfile(let id), .nextProfile(let id): return id
        case .nextMode(let mode): return mode.title
        }
    }

    var capsuleSymbol: String {
        mode?.systemImage ?? "shield"
    }

    func matchesProfile(_ profileID: String) -> Bool {
        switch self {
        case .sessionProfile(let id), .nextProfile(let id):
            mode == nil && id.caseInsensitiveCompare(profileID) == .orderedSame
        default: false
        }
    }

    static func resolve(
        preservesThreadSettings: Bool,
        selectedMode: ComposerPermissionMode,
        selectedProfileID: String?,
        activeProfileID: String?
    ) -> Self {
        if preservesThreadSettings {
            return activeProfileID.map(Self.sessionProfile) ?? .inherited
        }
        return selectedProfileID.map(Self.nextProfile) ?? .nextMode(selectedMode)
    }

    static func hasDivergentActiveSessionPermission(
        preservesThreadSettings: Bool,
        selectedMode: ComposerPermissionMode,
        selectedProfileID: String?,
        activeProfileID: String?
    ) -> Bool {
        guard !preservesThreadSettings,
              let activeProfileID = activeProfileID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !activeProfileID.isEmpty else {
            return false
        }
        if let selectedProfileID = selectedProfileID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !selectedProfileID.isEmpty {
            return activeProfileID.caseInsensitiveCompare(selectedProfileID) != .orderedSame
        }
        if let activeMode = ComposerPermissionMode(builtInPermissionProfileID: activeProfileID) {
            return activeMode != selectedMode
        }
        return true
    }
}

extension ComposerView {
    var showsInlineNarrowPermissionControl: Bool {
        ConversationLayout.composerShowsInlineNarrowPermissionControl(
            tier: composerTier,
            usesIntegratedPhoneComposer: usesIntegratedPhoneComposer,
            availableWidth: availableWidth,
            allowsTurnSettingsEditing: composerTurnSettingsPolicy.allowsTurnSettingsEditing
        )
    }

    var showsCollapsedPermissionWarning: Bool {
        if usesPhoneGlassDock {
            // 复用选项入口的图标，不额外占宽。窄屏和辅助字号同样需要全权限警示。
            guard composerTurnSettingsPolicy.allowsTurnSettingsEditing else { return false }
        } else {
            guard showsInlineNarrowPermissionControl, !dynamicTypeSize.isAccessibilitySize else { return false }
        }
        return ComposerPermissionMenuLabel.resolve(
            preservesThreadSettings: composerState.turnOptions.preservesThreadPermissionSettings,
            selectedMode: composerState.permissionMode,
            selectedProfileID: selectedPermissionProfileID,
            activeProfileID: activePermissionProfile?.id
        ).mode == .fullAccess
    }

    var activePermissionTint: Color? {
        guard let activeProfileID = activePermissionProfile?.id else {
            return nil
        }
        if let mode = ComposerPermissionMode(builtInPermissionProfileID: activeProfileID) {
            return permissionTint(for: mode)
        }
        return themeStore.tokens(for: colorScheme).accent
    }
}

/// “发到电脑”和普通输入框的权限入口使用同一个外观。大字号允许独占一行，不截掉风险提示。
struct ComposerPermissionCapsule: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .subheadline) private var labelSize: CGFloat = ConversationMetrics.metadataSize

    let title: String
    let systemImage: String
    let risk: Bool
    var wrapsTitle = false
    var iconOnly = false
    var showsChevron = false

    var body: some View {
        Group {
            if iconOnly {
                symbol.composerCircle()
            } else {
                label.composerCapsule(horizontalPadding: 9)
            }
        }
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var label: some View {
        if wrapsTitle {
            fullLabel
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 6)
        } else {
            ViewThatFits(in: .horizontal) {
                fullLabel.lineLimit(1).fixedSize()
                symbol
            }
        }
    }

    private var symbol: some View {
        Image(systemName: systemImage)
            .font(themeStore.uiFont(size: iconOnly ? 16 : 14, weight: .medium))
            .foregroundStyle(risk ? Color(rgb: scheme == .dark ? 0xFFAA98 : 0xB73418) : Color.primary)
            .accessibilityHidden(true)
    }

    private var fullLabel: some View {
        HStack(spacing: 4) {
            symbol
            Text(title)
                .font(themeStore.uiFont(size: labelSize, weight: .medium))
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(themeStore.uiFont(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }
}
