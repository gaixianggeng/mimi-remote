import SwiftUI
import UIKit

struct ConnectionProfileRenameRoute: Identifiable, Equatable {
    let profileID: String
    let initialDisplayName: String

    var id: String { profileID }

    init(profile: ConnectionProfile) {
        profileID = profile.id
        initialDisplayName = profile.displayName
    }
}

struct ConnectionProfileRenamePresentationState: Equatable {
    private(set) var route: ConnectionProfileRenameRoute?

    mutating func present(_ profile: ConnectionProfile) {
        // 一个根级 item 只对应一个 presenter；Sheet 未关闭前不替换编辑目标。
        guard route == nil else { return }
        route = ConnectionProfileRenameRoute(profile: profile)
    }

    mutating func dismiss() {
        route = nil
    }
}

enum ConnectionProfileRenameAction {
    case cancel
    case save
}

@MainActor
struct ConnectionProfileRenameDraft: Equatable {
    private(set) var displayName: String
    private(set) var submitError: String?

    init(displayName: String) {
        self.displayName = displayName
    }

    var normalizedDisplayName: String {
        displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var validationMessage: String? {
        if normalizedDisplayName.isEmpty {
            return ConnectionProfileError.invalidDisplayName.localizedDescription
        }
        if normalizedDisplayName.count > AppStore.connectionProfileDisplayNameLimit {
            return ConnectionProfileError.displayNameTooLong(
                maximum: AppStore.connectionProfileDisplayNameLimit
            ).localizedDescription
        }
        return nil
    }

    var canSubmit: Bool {
        validationMessage == nil
    }

    mutating func updateDisplayName(_ nextValue: String) {
        displayName = nextValue
        submitError = nil
    }

    /// 返回值只表示 Sheet 是否应关闭；取消不会触发保存，保存失败则保留草稿和错误。
    mutating func perform(
        _ action: ConnectionProfileRenameAction,
        onRename: (String) throws -> Void
    ) -> Bool {
        switch action {
        case .cancel:
            return true
        case .save:
            guard canSubmit else { return false }
            do {
                try onRename(displayName)
                return true
            } catch {
                submitError = error.localizedDescription
                return false
            }
        }
    }
}

// 设置详情组件只持有局部值草稿、Binding 与回调，不引入额外引用状态层。
struct ConnectionProfileRenameSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.dismiss) private var dismiss

    let route: ConnectionProfileRenameRoute
    let onRename: (String) throws -> Void
    @State private var draft: ConnectionProfileRenameDraft

    init(route: ConnectionProfileRenameRoute, onRename: @escaping (String) throws -> Void) {
        self.route = route
        self.onRename = onRename
        _draft = State(initialValue: ConnectionProfileRenameDraft(displayName: route.initialDisplayName))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ConnectionProfileNameTextField(
                        placeholder: L10n.text("ui.mac_name"),
                        text: Binding(
                            get: { draft.displayName },
                            set: { draft.updateDisplayName($0) }
                        ),
                        onSubmit: { perform(.save) }
                    )
                        .settingsRow()
                        .accessibilityIdentifier("settings.profile.rename.name")
                } header: {
                    SettingsGroupHeader(showsDivider: false)
                } footer: {
                    Text(draft.validationMessage ?? L10n.format("ui.up_to_value_characters_only_the_local_display", AppStore.connectionProfileDisplayNameLimit))
                        .foregroundStyle(draft.validationMessage == nil ? themeStore.tokens(for: colorScheme).secondaryText : themeStore.tokens(for: colorScheme).warning)
                        .settingsSectionFooterStyle()
                }
                .settingsGroupRowStyle()

                if let submitError = draft.submitError {
                    Section {
                        Text(submitError)
                            .foregroundStyle(themeStore.tokens(for: colorScheme).warning)
                            .accessibilityIdentifier("settings.profile.rename.error")
                    } header: {
                        SettingsGroupHeader()
                    }
                    .settingsGroupRowStyle()
                }
            }
            .themedSettingsForm(tokens: themeStore.tokens(for: colorScheme))
            .settingsDetailPage(tokens: themeStore.tokens(for: colorScheme))
            .navigationTitle(L10n.text("ui.rename_mac"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.cancel")) { perform(.cancel) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("ui.save")) { perform(.save) }
                        .disabled(!draft.canSubmit)
                        .accessibilityIdentifier("settings.profile.rename.save")
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func perform(_ action: ConnectionProfileRenameAction) {
        if draft.perform(action, onRename: onRename) {
            dismiss()
        }
    }
}

/// 只服务 Mac 名称重命名：editingChanged 会包含输入法仍在组合中的可见文本。
/// Coordinator 先写回 SwiftUI 草稿，并阻止 updateUIView 反写 marked text，避免打断候选输入。
struct ConnectionProfileNameTextField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let onSubmit: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let textField = UITextField()
        textField.placeholder = placeholder
        textField.text = text
        textField.font = .preferredFont(forTextStyle: .body)
        textField.adjustsFontForContentSizeCategory = true
        textField.autocapitalizationType = .words
        textField.returnKeyType = .done
        textField.clearButtonMode = .whileEditing
        textField.delegate = context.coordinator
        textField.addTarget(
            context.coordinator,
            action: #selector(Coordinator.textDidChange(_:)),
            for: .editingChanged
        )
        context.coordinator.lastSyncedText = text
        return textField
    }

    func updateUIView(_ textField: UITextField, context: Context) {
        context.coordinator.parent = self
        textField.placeholder = placeholder

        // 拼音等输入法的预编辑文本已经可见，但系统尚未提交；此时反写会破坏 marked range。
        guard textField.markedTextRange == nil,
              context.coordinator.lastSyncedText != text
        else {
            return
        }
        textField.text = text
        context.coordinator.lastSyncedText = text
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: ConnectionProfileNameTextField
        var lastSyncedText = ""

        init(_ parent: ConnectionProfileNameTextField) {
            self.parent = parent
        }

        @objc func textDidChange(_ textField: UITextField) {
            let visibleText = textField.text ?? ""
            guard visibleText != lastSyncedText else { return }
            lastSyncedText = visibleText
            parent.text = visibleText
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onSubmit()
            textField.resignFirstResponder()
            return true
        }
    }
}

struct EndpointTransportNotice: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore

    let assessment: EndpointTransportAssessment

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        VStack(alignment: .leading, spacing: 5) {
            Label(assessment.title, systemImage: systemImage)
                .font(themeStore.uiFont(.callout, weight: .semibold))
                .foregroundStyle(tint(tokens: tokens))
            Text(assessment.guidance)
                .settingsDetailFont()
                .foregroundStyle(tokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 4)
        .settingsRow(.descriptive)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.endpointTransportNotice")
    }

    private var systemImage: String {
        switch assessment.status {
        case .empty:
            return "network"
        case .invalid, .blockedPublicHTTP:
            return "exclamationmark.shield.fill"
        case .allowedPrivateHTTP:
            return "lock.shield"
        case .allowedHTTPS:
            return "lock.fill"
        }
    }

    private func tint(tokens: ThemeTokens) -> Color {
        switch assessment.status {
        case .empty:
            return tokens.secondaryText
        case .invalid, .blockedPublicHTTP:
            return tokens.warning
        case .allowedPrivateHTTP:
            return tokens.warning
        case .allowedHTTPS:
            return tokens.success
        }
    }
}

/// 刷新失败时 SessionStore 保留上一次成功的清单，不能把它当成本次检查的结果。
struct CapabilityListPresentation {
    let list: CapabilityListResponse?
    let isRefreshing: Bool
    let error: String?

    /// MCP 地址可能包含登录信息或签名参数。界面只需要区分服务来源。
    static func serviceOrigin(_ address: String?) -> String? {
        guard let address, let url = URLComponents(string: address),
              let scheme = url.scheme, ["http", "https"].contains(scheme.lowercased()),
              let host = url.host, !host.isEmpty else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = url.port
        return origin.string
    }

    var failureTitle: String? {
        guard !isRefreshing, error != nil else { return nil }
        return hasItems ? L10n.text("ui.capabilities_last_result") : L10n.text("ui.capabilities_load_failed")
    }

    var hasItems: Bool {
        guard let list else { return false }
        return !list.skills.isEmpty || !list.mcpServers.isEmpty
    }

    var showsEmptyResult: Bool {
        list != nil && !isRefreshing && error == nil && !hasItems
    }

    func workspacePath(selectedPath: String?) -> String? {
        // 已有结果里缺少路径表示只含用户配置，不能套用后来选中的工作区。
        if let list { return list.path?.appServerNilIfEmpty }
        return selectedPath?.appServerNilIfEmpty
    }
}

struct CapabilitiesView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let state = CapabilityListPresentation(
            list: sessionStore.capabilityList,
            isRefreshing: sessionStore.isRefreshingCapabilities,
            error: sessionStore.capabilityErrorMessage
        )

        Form {
            Section {
                workspaceRow(path: state.workspacePath(selectedPath: sessionStore.selectedCommandActionPath))
                    .settingsStandardListRow()
                if let failureTitle = state.failureTitle, let message = state.error {
                    // 原始错误可能来自系统或电脑端，语言与应用不同。先显示本地化结论。
                    DisclosureGroup {
                        Text(message)
                            .settingsDetailFont()
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .padding(.bottom, 14)
                    } label: {
                        SettingsValueLabel(
                            title: failureTitle,
                            systemImage: "exclamationmark.triangle.fill",
                            iconTint: tokens.warning
                        )
                    }
                    .disclosureGroupStyle(SettingsDisclosureGroupStyle())
                    .settingsStandardListRow()
                    .accessibilityIdentifier("settings.capabilities.failure")
                }

                Button {
                    Task { await sessionStore.refreshCapabilities(forceReload: true) }
                } label: {
                    HStack(spacing: SettingsLayoutMetrics.trailingAccessorySpacing) {
                        SettingsValueLabel(
                            title: state.isRefreshing ? L10n.text("ui.refreshing_21eaf737") : L10n.text("ui.refresh_ability"),
                            systemImage: "arrow.clockwise",
                            titleTint: tokens.accent,
                            iconTint: tokens.accent
                        )
                        if state.isRefreshing { ProgressView() }
                    }
                }
                .disabled(state.isRefreshing)
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.capabilities.refresh")
            } header: {
                SettingsGroupHeader(showsDivider: false)
            } footer: {
                Text(L10n.text("ui.here_the_local_skills_and_mcp_configurations_discoverable"))
                    .settingsSectionFooterStyle()
            }
            .settingsGroupRowStyle()

            if state.showsEmptyResult {
                Section {
                    Text(L10n.text("ui.capabilities_none"))
                        .settingsDetailFont()
                        .foregroundStyle(tokens.secondaryText)
                        .padding(.vertical, 10)
                        .settingsRow()
                        .accessibilityIdentifier("settings.capabilities.empty")
                } header: {
                    SettingsGroupHeader()
                }
                .settingsGroupRowStyle()
            } else if let list = state.list, state.hasItems {
                capabilitySections(list, tokens: tokens)
            }
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        .navigationTitle(L10n.text("ui.competency_checklist"))
        .navigationBarTitleDisplayMode(.inline)
        .tint(tokens.accent)
        .task {
            if sessionStore.capabilityList == nil {
                await sessionStore.refreshCapabilities()
            }
        }
    }

    @ViewBuilder
    private func workspaceRow(path: String?) -> some View {
        if let path, let folder = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last {
            DisclosureGroup {
                Text(path)
                    .font(.footnote.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .padding(.bottom, 14)
            } label: {
                SettingsValueLabel(title: L10n.text("ui.workspace"), value: String(folder), systemImage: "folder")
            }
            .disclosureGroupStyle(SettingsDisclosureGroupStyle())
        } else {
            SettingsValueLabel(
                title: L10n.text("ui.workspace"),
                value: path ?? L10n.text("ui.user_level_configuration_only"),
                systemImage: "folder"
            )
        }
    }

    @ViewBuilder
    private func capabilitySections(_ list: CapabilityListResponse, tokens: ThemeTokens) -> some View {
        Section {
            if list.skills.isEmpty {
                emptyRow(L10n.text("ui.skills_not_found"))
            }
            ForEach(list.skills) { skill in
                CapabilityItemRow(
                    title: skill.presentationName,
                    status: skill.enabled ? scopeText(skill.scope) : L10n.text("ui.deactivated"),
                    subtitle: skill.shortDescription,
                    detail: [
                        skill.presentationName == skill.name ? nil : skill.name,
                        skill.description == skill.shortDescription ? nil : skill.description,
                        skill.enabled ? nil : scopeText(skill.scope),
                        skill.path
                    ],
                    statusColor: tokens.settingsIconTint
                )
            }
        } header: {
            SettingsGroupHeader(title: L10n.text("ui.skills")) {
                Text(list.skills.count, format: .number).settingsCaptionStyle()
            }
        }
        .settingsGroupRowStyle()

        Section {
            if list.mcpServers.isEmpty {
                emptyRow(L10n.text("ui.mcp_server_not_found"))
            }
            ForEach(list.mcpServers) { server in
                CapabilityItemRow(
                    title: serverTitle(server),
                    status: serverStatusText(server) ?? L10n.text("ui.unknown"),
                    subtitle: localizedStatusNote(server),
                    detail: [
                        scopeText(server.scope),
                        transportText(server.transport),
                        CapabilityListPresentation.serviceOrigin(server.url),
                        server.command,
                        server.configPath
                    ],
                    statusColor: serverStatusColor(server)
                )
            }
        } header: {
            SettingsGroupHeader(title: "MCP") {
                Text(list.mcpServers.count, format: .number).settingsCaptionStyle()
            }
        }
        .settingsGroupRowStyle()
    }

    private func emptyRow(_ title: String) -> some View {
        Text(title)
            .settingsDetailFont()
            .foregroundStyle(.secondary)
            .padding(.vertical, 10)
            .settingsRow()
    }

    private func serverTitle(_ server: MCPCapability) -> String {
        if let plugin = server.plugin, !plugin.isEmpty {
            return "\(server.name) · \(plugin)"
        }
        return server.name
    }

    /// `status_note` is server diagnostics currently authored in Chinese. The status and
    /// transport codes are stable, so render those locally and keep raw details out of UI.
    private func localizedStatusNote(_ server: MCPCapability) -> String? {
        switch (server.status, server.transport) {
        case ("disabled", _):
            return L10n.text("ui.mcp_status_disabled")
        case ("ready", "stdio"):
            return L10n.text("ui.mcp_status_command_available")
        case ("missing_command", "stdio"):
            return L10n.text("ui.mcp_status_command_missing")
        case ("invalid", "stdio"):
            return L10n.text("ui.mcp_status_stdio_command_required")
        case ("invalid", "http"):
            return L10n.text("ui.mcp_status_http_url_required")
        case ("configured", "http"):
            return L10n.text("ui.mcp_status_http_not_probed")
        case ("invalid", _):
            return L10n.text("ui.mcp_status_command_or_url_required")
        case ("ready", _), ("configured", _):
            return L10n.text("ui.mcp_status_ready")
        case (nil, _):
            return server.enabled ? L10n.text("ui.mcp_status_unknown") : L10n.text("ui.mcp_status_disabled")
        default:
            return L10n.text("ui.mcp_status_unknown")
        }
    }

    private func serverStatusText(_ server: MCPCapability) -> String? {
        switch server.status {
        case "ready":
            return L10n.text("ui.available")
        case "configured":
            return L10n.text("ui.configured")
        case "missing_command":
            return L10n.text("ui.missing_command")
        case "invalid":
            return L10n.text("ui.configuration_exception")
        case "disabled":
            return L10n.text("ui.deactivated")
        default:
            return server.enabled ? nil : L10n.text("ui.deactivated")
        }
    }

    private func serverStatusColor(_ server: MCPCapability) -> Color {
        switch server.status {
        case "ready":
            return themeStore.tokens(for: colorScheme).success
        case "missing_command", "invalid":
            return themeStore.tokens(for: colorScheme).warning
        default:
            return .secondary
        }
    }

    private func scopeText(_ scope: String) -> String {
        switch scope {
        case "repo":
            return L10n.text("ui.project")
        case "user":
            return L10n.text("ui.user")
        case "admin", "system":
            return L10n.text("ui.system")
        case "plugin":
            return L10n.text("ui.capabilities_plugin_scope")
        default:
            return L10n.text("ui.unknown_scope")
        }
    }

    private func transportText(_ transport: String?) -> String? {
        switch transport {
        case "stdio": return L10n.text("ui.mcp_transport_stdio")
        case "http": return L10n.text("ui.mcp_transport_http")
        case nil, "": return nil
        default: return L10n.text("ui.mcp_transport_unknown")
        }
    }
}

/// 狭窄窗口或大字号下，先把状态换到下一行，避免挤掉名称。
private struct CapabilityItemRow: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let status: String
    let subtitle: String?
    let detail: [String?]
    let statusColor: Color

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let name = Text(title).settingsTitleFont().foregroundStyle(tokens.primaryText)
        let state = Text(status).settingsDetailFont().foregroundStyle(statusColor)

        DisclosureGroup {
            Text(detail.compactMap { $0?.appServerNilIfEmpty }.joined(separator: "\n"))
                .font(.footnote.monospaced())
                .foregroundStyle(tokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.bottom, 14)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        name.fixedSize()
                        Spacer(minLength: 4)
                        state.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        name
                        state
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .settingsFont(size: 14, relativeTo: .footnote)
                        .foregroundStyle(tokens.settingsIconTint)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: SettingsLayoutMetrics.standardRowHeight, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
        .disclosureGroupStyle(SettingsDisclosureGroupStyle())
        .settingsStandardListRow()
    }
}

enum WorkspaceIconStylePickerLayout {
    /// iPhone 竖屏的 Form 内容区通常低于此宽度；iPad 详情区即使带侧栏，
    /// 也会进入单行横滑，避免因为 8 项无法一次放下就退回两行并留下大片空白。
    static let minimumSingleRowViewportWidth: CGFloat = 480

    /// 按真实容器宽度决定信息密度，不按设备型号判断。单行不要求全部项目同时放下，
    /// 超出的内容交给原生横向滚动；辅助功能字号继续两行，避免标题被过度压缩。
    static func usesSingleRow(
        viewportWidth: CGFloat,
        itemCount: Int,
        isAccessibilitySize: Bool
    ) -> Bool {
        guard viewportWidth > 0, itemCount > 0, !isAccessibilitySize else { return false }
        return viewportWidth >= minimumSingleRowViewportWidth
    }
}

struct AppearanceView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.themeSystemColorScheme) private var themeSystemColorScheme
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var workspaceAppearanceStore: WorkspaceAppearanceStore

    let profileID: String
    @State private var workspaceIconStyleViewportWidth: CGFloat = 0

    var body: some View {
        let systemColorScheme = themeSystemColorScheme ?? colorScheme
        let resolvedColorScheme = themeStore.resolvedColorScheme(for: systemColorScheme)
        let tokens = themeStore.tokens(for: systemColorScheme)
        let selectedWorkspaceIconStyle = workspaceAppearanceStore.style(profileID: profileID)

        Form {
            Section {
                // 与语言页同一套：三个选项就地平铺，点一下即生效，选中项的说明
                // 直接显示在标题下方，不再要求用户先记住「系统」和「浅色」的差别。
                SettingsChoiceRow(
                    title: L10n.text("ui.appearance"),
                    systemImage: "circle.lefthalf.filled",
                    options: ThemeMode.allCases,
                    selection: $themeStore.mode
                )
                .settingsRow(.descriptive)
                .accessibilityIdentifier("settings.appearance.mode")
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.dark_and_light_colors"), showsDivider: false)
            } footer: {
                Text(L10n.text("ui.system_mode_follows_the_current_device_appearance_light"))
                    .settingsSectionFooterStyle()
            }
            .settingsGroupRowStyle()

            Section {
                InterfaceStylePickerRow(
                    selection: $themeStore.interfaceStyle,
                    tokens: tokens
                )
                .padding(.vertical, 2)
                .settingsRow(.descriptive)
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.interface_style"))
            } footer: {
                Text(L10n.text("ui.interface_style_footer"))
                    .settingsSectionFooterStyle()
            }
            .settingsGroupRowStyle()

            Section {
                ScrollViewReader { scrollProxy in
                    ScrollView(.horizontal) {
                        LazyHGrid(
                            rows: workspaceIconStyleRows,
                            alignment: .center,
                            spacing: workspaceIconStyleColumnSpacing
                        ) {
                            ForEach(selectableWorkspaceIconStyles) { style in
                                workspaceIconStyleOption(
                                    style: style,
                                    selectedStyle: selectedWorkspaceIconStyle,
                                    tokens: tokens,
                                    fixedWidth: workspaceIconStyleItemWidth
                                )
                            }
                        }
                        // 单行与双行都使用同一滚动容器；末端留白让最后一项完整停靠。
                        .padding(.vertical, 6)
                        .padding(.trailing, 12)
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .onAppear {
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            // 只在进入页面时定位一次；避免双向 scrollPosition 在拖动期间
                            // 持续写回状态并让整个 Form 重绘，保持手指与内容 1:1 跟随。
                            scrollProxy.scrollTo(selectedWorkspaceIconStyle.id, anchor: .center)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.width
                    } action: { width in
                        guard width > 0, workspaceIconStyleViewportWidth != width else { return }
                        workspaceIconStyleViewportWidth = width
                    }
                    .accessibilityIdentifier("settings.workspaceIconStyle")
                }
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.workspace_avatar_style"))
            } footer: {
                Text(L10n.text("ui.workspace_avatar_style_description"))
                    .settingsSectionFooterStyle()
            }
            .settingsGroupRowStyle()

            Section {
                ForEach(ThemePreset.allCases) { preset in
                    ThemePresetRow(
                        preset: preset,
                        isSelected: themeStore.preset == preset,
                        tokens: tokens
                    ) {
                        themeStore.preset = preset
                    }
                }
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.topic"))
            }
            .settingsGroupRowStyle()

            Section {
                // 两种字体各只有两三个短选项，值不值得为它弹一层菜单：不值得。
                SettingsChoiceRow(
                    title: L10n.text("ui.ui_font"),
                    // 不能用 textformat：它有中文本地化变体，图标位会渲染成「格式」两个汉字，
                    // 整行读起来变成「格式 UI 字体」。
                    systemImage: "text.alignleft",
                    options: ThemeUIFontPreset.allCases,
                    selection: $themeStore.uiFontPreset
                )
                .settingsRow()
                .accessibilityIdentifier("settings.appearance.uiFont")

                SettingsChoiceRow(
                    title: L10n.text("ui.code_font"),
                    systemImage: "chevron.left.forwardslash.chevron.right",
                    options: ThemeCodeFontPreset.allCases,
                    selection: $themeStore.codeFontPreset
                )
                .settingsRow()
                .accessibilityIdentifier("settings.appearance.codeFont")

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(L10n.text("ui.font_size"))
                        Spacer()
                        Text(fontScaleText)
                            .foregroundStyle(tokens.secondaryText)
                    }
                    .font(themeStore.uiFont(size: 15, weight: .medium))

                    Slider(
                        value: Binding(
                            get: { themeStore.fontScale },
                            set: { themeStore.setFontScale($0) }
                        ),
                        in: ThemeStore.minimumFontScale...ThemeStore.maximumFontScale,
                        step: 0.05
                    )

                    HStack(alignment: .firstTextBaseline) {
                        Text("Aa")
                            .font(themeStore.uiFont(size: 13, weight: .medium))
                        Spacer()
                        Text("Aa")
                            .font(themeStore.uiFont(size: 22, weight: .semibold))
                    }
                    .foregroundStyle(tokens.secondaryText)
                }
                .padding(.vertical, 4)
                .settingsRow(.descriptive)
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.font"))
            }
            .settingsGroupRowStyle()

            Section {
                AppearanceConversationPreview()
                    .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.chat_preview"))
            }
            .settingsGroupRowStyle()

            Section {
                Button(role: .destructive) {
                    themeStore.reset()
                    workspaceAppearanceStore.setStyle(
                        .journey,
                        profileID: profileID
                    )
                } label: {
                    Label(L10n.text("ui.restore_default_appearance"), systemImage: "arrow.counterclockwise")
                }
                .settingsRow()
            } header: {
                SettingsGroupHeader()
            }
            .settingsGroupRowStyle()
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        .navigationTitle(L10n.text("ui.personalization"))
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(resolvedColorScheme)
        .environment(\.colorScheme, resolvedColorScheme)
        .environment(\.themeInterfaceStyle, themeStore.interfaceStyle)
        .tint(tokens.accent)
    }

    private var fontScaleText: String {
        "\(Int((themeStore.fontScale * 100).rounded()))%"
    }

    private var workspaceIconStyleRows: [GridItem] {
        let rowHeight: CGFloat = dynamicTypeSize.isAccessibilitySize ? 142 : 96
        let rowSpacing: CGFloat = dynamicTypeSize.isAccessibilitySize ? 14 : 10
        if WorkspaceIconStylePickerLayout.usesSingleRow(
            viewportWidth: workspaceIconStyleViewportWidth,
            itemCount: selectableWorkspaceIconStyles.count,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        ) {
            return [GridItem(.fixed(rowHeight), spacing: 0)]
        }
        return [
            GridItem(.fixed(rowHeight), spacing: rowSpacing),
            GridItem(.fixed(rowHeight), spacing: 0)
        ]
    }

    private var workspaceIconStyleColumnSpacing: CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 12 : 8
    }

    private var workspaceIconStyleItemWidth: CGFloat {
        // 普通字号压缩到接近头像实际宽度，在 iPhone 上展示四列并露出下一列；
        // 辅助功能字号仍保留两行标题所需空间和充足触控区域。
        dynamicTypeSize.isAccessibilitySize ? 132 : 88
    }

    private var selectableWorkspaceIconStyles: [WorkspaceIconStyle] {
        WorkspaceIconStyle.selectableStyles(
            currentStyle: workspaceAppearanceStore.style(profileID: profileID)
        )
    }

    private var workspaceIconStyleBinding: Binding<WorkspaceIconStyle> {
        Binding(
            get: {
                workspaceAppearanceStore.style(profileID: profileID)
            },
            set: {
                workspaceAppearanceStore.setStyle(
                    $0,
                    profileID: profileID
                )
            }
        )
    }

    private func workspaceIconStyleOption(
        style: WorkspaceIconStyle,
        selectedStyle: WorkspaceIconStyle,
        tokens: ThemeTokens,
        fixedWidth: CGFloat?
    ) -> some View {
        let isSelected = selectedStyle == style
        return Button {
            workspaceIconStyleBinding.wrappedValue = style
        } label: {
            WorkspaceIconStyleOptionLabel(
                style: style,
                isSelected: isSelected,
                tokens: tokens
            )
        }
        .buttonStyle(WorkspaceIconStylePressButtonStyle(reduceMotion: reduceMotion))
        .frame(width: fixedWidth)
        .accessibilityLabel(style.title)
        .accessibilityValue(isSelected ? L10n.text("ui.selected") : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("settings.workspaceIconStyle.option.\(style.rawValue)")
        .id(style.id)
    }
}

private struct WorkspaceIconStyleOptionLabel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var themeStore: ThemeStore
    @ScaledMetric(relativeTo: .caption) private var dynamicCaptionSize: CGFloat = 12
    @ScaledMetric(relativeTo: .body) private var dynamicAvatarSize: CGFloat = 56

    let style: WorkspaceIconStyle
    let isSelected: Bool
    let tokens: ThemeTokens

    var body: some View {
        VStack(spacing: dynamicTypeSize.isAccessibilitySize ? 9 : 7) {
            representativeImage

            Text(style.compactTitle)
                .font(
                    themeStore.uiFont(
                        size: dynamicCaptionSize,
                        weight: isSelected ? .semibold : .medium
                    )
                )
                .foregroundStyle(isSelected ? tokens.tint(for: .active) : tokens.primaryText)
                // 完整英文作品名需要两行空间；短标题仍自然保持单行。
                .lineLimit(2)
                .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.72)
                .allowsTightening(true)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 4)
        .frame(
            maxWidth: .infinity,
            minHeight: dynamicTypeSize.isAccessibilitySize ? 112 : 88,
            alignment: .top
        )
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var representativeImage: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let assetName = style.representativeAssetName {
                    Image(assetName)
                        .resizable()
                        .scaledToFill()
                } else {
                    Text(verbatim: "🦧")
                        .font(.system(size: avatarDiameter * 0.58))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(
                            Color(red: 0.88, green: 0.72, blue: 0.34).opacity(0.22)
                        )
                }
            }
            .frame(width: avatarDiameter, height: avatarDiameter)
            .clipShape(Circle())
            .overlay {
                Circle()
                    .stroke(
                        isSelected ? tokens.primaryAction : tokens.border.opacity(0.55),
                        lineWidth: isSelected ? 2.5 : 0.75
                    )
            }

            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(tokens.primaryActionForeground)
                    .frame(width: 20, height: 20)
                    .background(tokens.primaryAction, in: Circle())
                    .overlay {
                        // 分组不再有卡片底，对勾徽章直接和页面底色抠开。
                        Circle()
                            .stroke(tokens.background, lineWidth: 2)
                    }
                    .offset(x: 2, y: 2)
            }
        }
        .accessibilityHidden(true)
    }

    private var avatarDiameter: CGFloat {
        min(dynamicAvatarSize, dynamicTypeSize.isAccessibilitySize ? 68 : 60)
    }
}

private struct WorkspaceIconStylePressButtonStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            // 普通模式用轻微缩放提供按下即时反馈；Reduce Motion 下只改变透明度。
            .scaleEffect(reduceMotion || !configuration.isPressed ? 1 : 0.985)
            .opacity(configuration.isPressed ? 0.84 : 1)
            .animation(
                reduceMotion
                    ? .easeOut(duration: 0.08)
                    : .spring(response: 0.22, dampingFraction: 1),
                value: configuration.isPressed
            )
    }
}

/// 「外观」页双卡可视化界面风格选择器：左侧「经典」（不透明扁平圆），右侧「玻璃」（半透明液态玻璃圆）。
private struct InterfaceStylePickerRow: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @Binding var selection: ThemeInterfaceStyle
    let tokens: ThemeTokens

    var body: some View {
        HStack(spacing: 10) {
            ForEach(ThemeInterfaceStyle.allCases) { style in
                styleCard(style)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.appearance.interfaceStyle")
    }

    private func styleCard(_ style: ThemeInterfaceStyle) -> some View {
        let isSelected = selection == style
        return Button {
            guard selection != style else { return }
            if reduceMotion {
                selection = style
            } else {
                withAnimation(.easeInOut(duration: 0.2)) {
                    selection = style
                }
            }
        } label: {
            VStack(spacing: 5) {
                previewTile(for: style)
                    .padding(3)
                    .overlay {
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(
                                isSelected ? tokens.accent : Color.clear,
                                lineWidth: 2
                            )
                    }

                Text(style.title)
                    .font(themeStore.uiFont(.footnote, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(tokens.primaryText)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(style.title)
        .accessibilityValue(isSelected ? L10n.text("ui.selected") : L10n.text("ui.not_selected"))
        .accessibilityHint(style.subtitle)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("settings.appearance.interfaceStyle.\(style.rawValue)")
    }

    private func previewTile(for style: ThemeInterfaceStyle) -> some View {
        let tileShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let isDark = colorScheme == .dark
        return ZStack {
            // 跟随当前主题与明暗外观的微缩界面底纹，让「经典」实色遮挡与「玻璃」透底折射一眼可辨。
            LinearGradient(
                colors: isDark
                    ? [tokens.background, tokens.surface]
                    : [tokens.elevatedSurface, tokens.background],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            LinearGradient(
                colors: [
                    tokens.accent.opacity(isDark ? 0.16 : 0.10),
                    Color.clear
                ],
                startPoint: .topTrailing,
                endPoint: .bottomLeading
            )

            previewSurfaceStrips(isDark: isDark)

            previewOrb(for: style)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .clipShape(tileShape)
        .overlay {
            tileShape.strokeBorder(tokens.groupRule.opacity(isDark ? 0.9 : 0.85), lineWidth: 0.75)
        }
    }

    /// 模拟当前主题里的一小块对话界面条纹，居中穿过预览圆后方以衬托经典实色与玻璃通透的差别。
    private func previewSurfaceStrips(isDark: Bool) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Capsule()
                    .fill(tokens.primaryText.opacity(isDark ? 0.10 : 0.08))
                    .frame(height: 6)
                Capsule()
                    .fill(tokens.accent.opacity(isDark ? 0.34 : 0.24))
                    .frame(width: 34, height: 6)
            }

            Capsule()
                .fill(
                    LinearGradient(
                        colors: [
                            tokens.primaryText.opacity(isDark ? 0.12 : 0.09),
                            tokens.accent.opacity(isDark ? 0.30 : 0.22),
                            tokens.primaryText.opacity(isDark ? 0.08 : 0.06)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .frame(height: 7)

            HStack(spacing: 6) {
                Capsule()
                    .fill(tokens.secondaryText.opacity(isDark ? 0.16 : 0.13))
                    .frame(width: 42, height: 6)
                Capsule()
                    .fill(tokens.border.opacity(isDark ? 0.65 : 0.75))
                    .frame(height: 6)
            }
        }
        .padding(.horizontal, 12)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func previewOrb(for style: ThemeInterfaceStyle) -> some View {
        let orbSize: CGFloat = 32
        switch style {
        case .classic:
            Circle()
                .fill(colorScheme == .dark ? tokens.elevatedSurface : tokens.surface)
                .overlay {
                    Circle()
                        .strokeBorder(tokens.groupRule, lineWidth: 0.85)
                }
                .frame(width: orbSize, height: orbSize)
        case .glass:
            glassPreviewOrb(size: orbSize)
        }
    }

    /// 玻璃预览圆先画一层始终可见的磨砂高光圆，再在 iOS 26 叠液态玻璃。
    /// 快照宿主往往栅格化不出 `glassEffect`；若只用 `Color.clear` + `glassEffect`，右卡会只剩底纹。
    @ViewBuilder
    private func glassPreviewOrb(size: CGFloat) -> some View {
        let isDark = colorScheme == .dark
        let base = Circle()
            .fill(.ultraThinMaterial)
            .overlay {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isDark ? 0.20 : 0.45),
                                Color.clear
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
            }
            .overlay {
                Circle()
                    .strokeBorder(
                        LinearGradient(
                            colors: isDark
                                ? [
                                    Color.white.opacity(0.62),
                                    Color.white.opacity(0.16),
                                    Color.white.opacity(0.42)
                                ]
                                : [
                                    Color.white.opacity(0.88),
                                    tokens.border.opacity(0.55),
                                    tokens.primaryText.opacity(0.18)
                                ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            }
            .frame(width: size, height: size)

        if #available(iOS 26.0, *), !reduceTransparency {
            base.overlay {
                Color.clear
                    .glassEffect(.regular, in: Circle())
            }
        } else {
            base
        }
    }
}

struct ThemePresetRow: View {
    @EnvironmentObject private var themeStore: ThemeStore
    let preset: ThemePreset
    let isSelected: Bool
    let tokens: ThemeTokens
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(preset.swatchBackground)
                    Text("Aa")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(preset.swatchForeground)
                }
                .frame(width: 42, height: 42)
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(isSelected ? tokens.accent : tokens.border, lineWidth: isSelected ? 2 : 1)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(preset.title)
                        .settingsTitleFont(weight: .semibold)
                        .foregroundStyle(tokens.primaryText)
                    Text(preset.subtitle)
                        .settingsDetailFont()
                        .foregroundStyle(tokens.secondaryText)
                }

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(tokens.accent)
                }
            }
            .contentShape(Rectangle())
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .settingsRow(.descriptive)
    }
}

struct AppearanceConversationPreview: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.themeSystemColorScheme) private var themeSystemColorScheme
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        let tokens = themeStore.tokens(for: themeSystemColorScheme ?? colorScheme)

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(themeStore.preset.title, systemImage: "sparkles")
                    .font(themeStore.uiFont(size: 13, weight: .semibold))
                    .foregroundStyle(tokens.accent)
                Spacer()
                Text(themeStore.mode.title)
                    .font(themeStore.uiFont(size: 12, weight: .medium))
                    .foregroundStyle(tokens.secondaryText)
            }

            PreviewBubble(
                text: L10n.text("ui.help_me_check_the_risks_of_this_pr"),
                alignment: .trailing,
                fill: tokens.userBubble,
                textColor: tokens.primaryText,
                font: themeStore.uiFont(size: 15)
            )

            PreviewBubble(
                text: L10n.text("ui.checking_started_found_2_changes_that_need_to"),
                alignment: .leading,
                fill: tokens.assistantBubble,
                textColor: tokens.primaryText,
                font: themeStore.uiFont(size: 15)
            )

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "terminal")
                    Text(L10n.text("ui.command_summary"))
                    Spacer()
                    Text("go test ./...")
                        .lineLimit(1)
                }
                .font(themeStore.uiFont(size: 13, weight: .medium))

                Text("let theme = ThemePreset.\(themeStore.preset.rawValue)")
                    .font(themeStore.codeFont(size: 13))
                    .foregroundStyle(tokens.codeText)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(tokens.codeBlock, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .foregroundStyle(tokens.secondaryText)
            .padding(10)
            .background(tokens.systemBubble)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(tokens.border, lineWidth: 1)
            }
        }
        .padding(12)
        .background(tokens.background)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(tokens.border, lineWidth: 1)
        }
    }
}

struct StableEndpointTextField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String

    func makeUIView(context: Context) -> UITextField {
        let textField = UITextField()
        textField.placeholder = placeholder
        textField.text = text
        context.coordinator.lastSyncedText = text
        textField.delegate = context.coordinator
        textField.keyboardType = .URL
        textField.autocapitalizationType = .none
        textField.autocorrectionType = .no
        textField.spellCheckingType = .no
        textField.clearButtonMode = .whileEditing
        textField.returnKeyType = .done
        textField.addTarget(context.coordinator, action: #selector(Coordinator.textDidChange(_:)), for: .editingChanged)
        textField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return textField
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        context.coordinator.parent = self
        uiView.placeholder = placeholder

        guard context.coordinator.lastSyncedText != text else {
            return
        }

        let previousText = uiView.text ?? ""
        let selectedRange = context.coordinator.selectedRange(in: uiView)
        uiView.text = text
        context.coordinator.lastSyncedText = text
        context.coordinator.setSelectedRange(
            TextSelectionPolicy.rangeAfterExternalTextSync(
                previousText: previousText,
                nextText: text,
                previousRange: selectedRange
            ),
            in: uiView
        )
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: StableEndpointTextField
        var lastSyncedText = ""

        init(_ parent: StableEndpointTextField) {
            self.parent = parent
        }

        @objc func textDidChange(_ textField: UITextField) {
            let next = textField.text ?? ""
            guard next != lastSyncedText else {
                return
            }
            lastSyncedText = next
            parent.text = next
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder()
            return true
        }

        func selectedRange(in textField: UITextField) -> NSRange {
            guard let selectedTextRange = textField.selectedTextRange else {
                let length = ((textField.text ?? "") as NSString).length
                return NSRange(location: length, length: 0)
            }
            let location = textField.offset(from: textField.beginningOfDocument, to: selectedTextRange.start)
            let length = textField.offset(from: selectedTextRange.start, to: selectedTextRange.end)
            return NSRange(location: location, length: length)
        }

        func setSelectedRange(_ range: NSRange, in textField: UITextField) {
            guard
                let start = textField.position(from: textField.beginningOfDocument, offset: range.location),
                let end = textField.position(from: start, offset: range.length)
            else {
                return
            }
            textField.selectedTextRange = textField.textRange(from: start, to: end)
        }
    }
}

struct PreviewBubble: View {
    enum AlignmentSide {
        case leading
        case trailing
    }

    let text: String
    let alignment: AlignmentSide
    let fill: Color
    let textColor: Color
    let font: Font

    var body: some View {
        HStack {
            if alignment == .trailing {
                Spacer(minLength: 36)
            }

            Text(text)
                .font(font)
                .foregroundStyle(textColor)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(fill)
                .clipShape(RoundedRectangle(cornerRadius: 8))

            if alignment == .leading {
                Spacer(minLength: 36)
            }
        }
    }
}

/// 「连接方式」只有两个答案：用已保存的直连线路，还是走自建 Tailcat。
///
/// 已保存那一侧的名字必须取自档案本身。同样是「不走 Tailcat」，档案可能是 Tailscale、
/// 局域网或 HTTPS，写死成 Tailscale 会让局域网和 HTTPS 配对的电脑看到错误的线路名。
/// 设备首页那一行用的就是 `savedFallbackConnectionRoute?.title`，这里保持同一口径。
struct ConnectionMethodChoice: SettingsChoiceOption {
    enum Kind: String {
        case saved
        case tailcat
    }

    let kind: Kind
    let choiceTitle: String

    var id: String { kind.rawValue }

    static func options(savedRoute: ConnectionProfileRoute?) -> [ConnectionMethodChoice] {
        [
            ConnectionMethodChoice(
                kind: .saved,
                // 档案还没落盘时没有可展示的线路名，退回最常见的 Tailscale，
                // 与设备首页那一行的兜底一致。
                choiceTitle: savedRoute?.title ?? "Tailscale"
            ),
            ConnectionMethodChoice(
                kind: .tailcat,
                choiceTitle: L10n.text("ui.custom_tailcat")
            )
        ]
    }

    /// 选中态只按种类比对：换一台电脑会换掉标题，但「当前用的是已保存线路」这件事不变。
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.kind == rhs.kind
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
    }
}

struct TailcatExperimentSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var controller: TailcatExperimentController
    @State private var isRefreshingRoute = false

    /// 从首页「连接方式」进来的页面：第一组是开关与状态，第二组是线路探测。
    /// 配对说明、诊断说明和安全提示都是脚注，不再各占一张只有文字的卡。
    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Form {
            Section {
                // 过去这里是一个「使用自建 Tailcat」开关：关掉之后走的是哪条线路，
                // 开关本身答不上来。两条线路并排摆出来，当前用的是哪条一眼可见。
                SettingsChoiceRow(
                    title: L10n.text("ui.connection_method"),
                    systemImage: "point.3.connected.trianglepath.dotted",
                    options: methodOptions,
                    selection: methodBinding
                )
                // 曾用实验版开启过时，即使当前构建没有框架，也必须允许用户切回直连。
                .disabled(!controller.isAvailable && !controller.isEnabled)
                .settingsRow()
                .accessibilityIdentifier("settings.experimentalFeatures.tailcatToggle")

                ConnectionRowLabel(
                    title: L10n.text("ui.status"),
                    value: statusText,
                    systemImage: statusSystemImage,
                    valueTint: statusColor
                )
                .settingsRow()
                .accessibilityIdentifier("settings.experimentalFeatures.status")

                // 中转服务合并进「连接方式」二级页，不再在「电脑连接」一级页与「连接方式」重复并列。
                NavigationLink(value: SettingsDestination.managedConnectionDevices) {
                    ConnectionSingleLineRowLabel(
                        title: L10n.text("ui.relay_service_title"),
                        value: currentRelayTitle,
                        systemImage: "network"
                    )
                }
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.connection.managedConnection")
            } header: {
                SettingsGroupHeader(showsDivider: false)
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.text("ui.custom_tailcat_summary"))
                    Text(L10n.text("ui.tailcat_pairing_help"))
                }
                .settingsSectionFooterStyle()
                .padding(.top, 8)
            }
            .settingsGroupRowStyle()

            Section {
                RouteStatusRow(
                    value: controller.lastDiagnostic.map(ConnectionRouteFormatting.compactSummary)
                        ?? L10n.text("ui.route_not_probed"),
                    isFailed: controller.lastDiagnostic.map(ConnectionRouteFormatting.isFailure) ?? false,
                    isBusy: isRefreshingRoute,
                    isEnabled: appStore.isTailcatExperimentModeEnabled,
                    refreshAccessibilityIdentifier: "settings.experimentalFeatures.refreshPath"
                ) {
                    Task {
                        isRefreshingRoute = true
                        defer { isRefreshingRoute = false }
                        _ = await controller.refreshPathDiagnostic(
                            appStore: appStore,
                            reconnectIfNeeded: true
                        )
                    }
                }
                .settingsRow()

                // 复制的是脱敏后的诊断结果，与含访问码的「复制连接信息」明确区分。
                Button {
                    UIPasteboard.general.string = controller.redactedDiagnosticsText
                } label: {
                    ConnectionRowLabel(
                        title: L10n.text("ui.copy_redacted_diagnostics"),
                        systemImage: "doc.on.doc",
                        titleTint: tokens.accent
                    )
                }
                .buttonStyle(.plain)
                .disabled(controller.diagnostics.isEmpty && controller.connectionFailures.isEmpty)
                .settingsRow()
                .accessibilityIdentifier("settings.experimentalFeatures.copyDiagnostics")
            } header: {
                SettingsGroupHeader()
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.text("ui.tailcat_diagnostics_help"))
                    Text(L10n.text("ui.custom_tailcat_safety_note"))
                }
                .settingsSectionFooterStyle()
                .padding(.top, 8)
            }
            .settingsGroupRowStyle()

            if !controller.connectionFailures.isEmpty {
                Section {
                    ForEach(controller.connectionFailures.prefix(5)) { failure in
                        TailcatConnectionFailureRow(failure: failure, warningTint: tokens.warning)
                            .settingsRow()
                    }
                } header: {
                    SettingsGroupHeader(title: L10n.text("ui.tailcat_recent_failures_title"))
                }
                .settingsGroupRowStyle()
            }
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        // 首页那一行叫「连接方式」，进来的页面也叫这个名字，不让人怀疑走错了。
        .navigationTitle(L10n.text("ui.connection_method"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.experimentalFeatures.detail")
    }

    private var methodOptions: [ConnectionMethodChoice] {
        ConnectionMethodChoice.options(savedRoute: appStore.savedFallbackConnectionRoute)
    }

    private var methodBinding: Binding<ConnectionMethodChoice> {
        let options = methodOptions
        return Binding(
            get: { controller.isEnabled ? options[1] : options[0] },
            set: { enabledBinding.wrappedValue = $0.kind == .tailcat }
        )
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { controller.isEnabled },
            set: { nextValue in
                Task {
                    let routeReady = await controller.setEnabled(nextValue, appStore: appStore)
                    guard routeReady else { return }
                    _ = await appStore.preflightConnection(force: true)
                    _ = await sessionStore.refreshAfterConnectionCommit(maxWait: 10)
                }
            }
        )
    }

    private var currentConnectionRoute: ConnectionProfileRoute? {
        ManagedConnectionDevicesView.currentRoute(
            profileRoute: appStore.activeConnectionProfile?.connectionRoute,
            tailcatEnabled: controller.isEnabled,
            tailcatState: controller.state,
            fallbackRoute: appStore.savedFallbackConnectionRoute
        )
    }

    private var currentRelayTitle: String {
        let profileID = appStore.activeConnectionProfileID ?? ""
        return ManagedConnectionDevicesView.currentRelayTitle(
            route: currentConnectionRoute,
            savedChoice: controller.relayServiceChoice(profileID: profileID),
            freeChoice: controller.lastFreeRelayChoice(profileID: profileID)
        )
    }

    private var statusText: String {
        switch controller.state {
        case .disabled:
            return L10n.text("ui.tailcat_experiment_disabled")
        case .needsAddress:
            return L10n.text("ui.tailcat_needs_address")
        case .starting:
            return L10n.text("ui.connecting")
        case .connected:
            return L10n.text("ui.connected")
        case .usingTemporaryRoute(let route):
            return L10n.format("ui.managed_connection_using_temporary_route", route.title)
        case .failed(let message):
            return L10n.format("ui.tailcat_connection_failed_value", message)
        case .unavailable:
            return L10n.text("ui.tailcat_framework_unavailable")
        }
    }

    private var statusSystemImage: String {
        switch controller.state {
        case .connected, .usingTemporaryRoute:
            return "checkmark.circle.fill"
        case .failed, .unavailable:
            return "exclamationmark.triangle.fill"
        case .starting:
            return "arrow.trianglehead.2.clockwise.rotate.90"
        case .disabled, .needsAddress:
            return "circle.dashed"
        }
    }

    private var statusColor: Color {
        switch controller.state {
        case .connected, .usingTemporaryRoute:
            return .green
        case .failed, .unavailable:
            return .orange
        case .disabled, .needsAddress, .starting:
            return .secondary
        }
    }
}

extension View {
    func settingsCanvasBackground(tokens: ThemeTokens) -> some View {
        modifier(SettingsCanvasBackgroundModifier(tokens: tokens))
    }

    /// 每个 Section 显式接 settingsGroupRowStyle()，「我的」根页用的是同一个修饰符。
    /// 注意：listRowBackground 挂在 Form 外层不会下发到行，所以这里不设，只能在 Section 上设。
    ///
    /// 设置链路所有页面都每组一张卡片（#615）：分组间距归零，每个 Section 都要有
    /// `SettingsGroupHeader` 作标题——页面第一组 `showsDivider: false`，其余各组留出组间距。
    /// 漏了标题的分组会和上一张卡片贴在一起。
    func themedSettingsForm(tokens: ThemeTokens) -> some View {
        scrollContentBackground(.hidden)
            .textCase(nil)
            .dividedSettingsList()
            .settingsCanvasBackground(tokens: tokens)
    }
}

private struct SettingsCanvasBackgroundModifier: ViewModifier {
    @Environment(\.settingsUsesWorkbenchCanvas) private var settingsUsesWorkbenchCanvas
    @Environment(\.settingsUsesTranslucentSheet) private var settingsUsesTranslucentSheet
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let tokens: ThemeTokens

    func body(content: Content) -> some View {
        if settingsUsesTranslucentSheet && !reduceTransparency && colorSchemeContrast != .increased {
            content
                .background(Color.clear)
                .containerBackground(.clear, for: .navigation)
        } else {
            content.background(
                (settingsUsesWorkbenchCanvas
                    ? tokens.workbenchCanvasBackground
                    : tokens.background
                ).ignoresSafeArea()
            )
        }
    }
}

/// 同一套设置详情既会从“我的”进入，也会在独立设置 sheet 内导航；
/// 由入口传递画布类型，避免详情页自行猜测呈现方式。
private struct SettingsUsesWorkbenchCanvasKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var settingsUsesWorkbenchCanvas: Bool {
        get { self[SettingsUsesWorkbenchCanvasKey.self] }
        set { self[SettingsUsesWorkbenchCanvasKey.self] = newValue }
    }
}
