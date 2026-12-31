import SwiftUI

/// 允许壳层向会话详情注入「打开设备设置」动作，避免草稿断线引导直接耦合顶层路由实现。
struct ConversationDeviceSettingsOpener {
    let open: @MainActor () -> Void
}

extension EnvironmentValues {
    @Entry var conversationOpenDevices: ConversationDeviceSettingsOpener? = nil
    /// 顶栏悬浮胶囊已嵌入 `LocalDraftTargetMenuView` 时置为 `true`，避免草稿空态重复呈现目标切换胶囊。
    @Entry var workbenchHeaderEmbedsDraftTargetMenu: Bool = false
}

/// 宽屏 `NewSessionSheet` 与紧凑端本地草稿共用的助手可用性探测请求标识。
struct NewSessionRuntimeCheckRequest: Equatable {
    let hostScope: HostScope
    let credentialGeneration: UInt64
    let canCheck: Bool
    let retryCount: Int

    @MainActor
    init(
        sessionStore: SessionStore,
        retryCount: Int,
        requiresOpenedWorkspace: Bool = true,
        requiresConnectedHost: Bool = false
    ) {
        hostScope = sessionStore.appStore.activeHostScope
        credentialGeneration = sessionStore.appStore.credentialLifecycleGeneration
        let hasWorkspaceRequirement = !requiresOpenedWorkspace || !sessionStore.sidebarProjects.isEmpty
        let hasConnectionRequirement = !requiresConnectedHost
            || (!sessionStore.appStore.hasNoConfiguredHost && !sessionStore.isHostDisconnectedForSending)
        canCheck = sessionStore.canCheckRuntimeAvailability
            && hasWorkspaceRequirement
            && hasConnectionRequirement
        self.retryCount = retryCount
    }
}

/// 宽屏新建表单与紧凑端草稿共用的工作区/助手标题格式化与不可用提示策略。
enum LocalDraftRuntimeAvailability {
    static let versionUnsupportedStatuses: Set<String> = [
        "agy_unsupported",
        "claude_unsupported",
    ]

    static func runtimeTitle(for choice: WorkspaceSessionRuntimeChoice) -> String {
        switch choice {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .agy: "Antigravity"
        case .deepseek: "DeepSeek"
        case .pi: "Pi"
        }
    }

    static func runtimeTitle(forProvider rawProvider: String?) -> String {
        let normalized = CodexAppServerSessionRuntime.normalizedRuntimeProvider(rawProvider)
        if let choice = WorkspaceSessionRuntimeChoice(rawValue: normalized) {
            return runtimeTitle(for: choice)
        }
        return runtimeTitle(for: .codex)
    }

    static func compactWorkspacePath(_ path: String) -> String {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard path.hasPrefix("/"),
              components.count >= 2,
              components.first == "Users" else {
            return path
        }
        // 隐去本机用户名既能降低视觉噪音，也避免在远程屏幕共享时反复暴露完整绝对路径。
        let relativeComponents = components.dropFirst(2)
        return relativeComponents.isEmpty ? "~" : "~/" + relativeComponents.joined(separator: "/")
    }

    static func workspaceMenuTitle(for project: AgentProject, in projects: [AgentProject]) -> String {
        let hasDuplicateName = projects.filter { $0.name == project.name }.count > 1
        guard hasDuplicateName else { return project.name }

        let components = project.path.split(separator: "/", omittingEmptySubsequences: true)
        let parentName = components.dropLast().last.map(String.init) ?? compactWorkspacePath(project.path)
        return "\(project.name) — \(parentName)"
    }

    /// 仅当已验证的运行时诊断明确报告未登录状态时才提示「尚未登录」；
    /// 未知原因、探测失败或陈旧配额一律展示通用多助手不可用说明，避免误导用户重新登录。
    static func unavailableRuntimeMessage(
        diagnosticsByProvider: [String: RuntimeChannelDiagnostic],
        enabledRuntimes: Set<WorkspaceSessionRuntimeChoice>
    ) -> String {
        let orderedChoices = WorkspaceSessionRuntimeChoice.allCases.filter { enabledRuntimes.contains($0) }

        for choice in orderedChoices {
            guard let diagnostic = diagnosticsByProvider[choice.runtimeProvider] else { continue }
            guard diagnostic.provider == choice.runtimeProvider else { continue }
            if diagnostic.status == "signed_out" || diagnostic.status == "\(choice.runtimeProvider)_signed_out" {
                return L10n.format("ui.new_session_runtime_signed_out_hint", runtimeTitle(for: choice))
            }
        }
        for choice in orderedChoices {
            guard let diagnostic = diagnosticsByProvider[choice.runtimeProvider] else { continue }
            if versionUnsupportedStatuses.contains(diagnostic.status) {
                return diagnostic.localizedMessage
            }
        }
        return L10n.text("ui.runtime_unavailable_hint")
    }

    /// 针对草稿当前选中的单个助手返回不可用原因：优先匹配该助手的明确未登录或版本诊断。
    static func unavailableMessage(
        for runtimeProvider: String,
        diagnosticsByProvider: [String: RuntimeChannelDiagnostic]
    ) -> String {
        let normalized = CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider)
        if let diagnostic = diagnosticsByProvider[normalized],
           diagnostic.provider == normalized {
            if diagnostic.status == "signed_out" || diagnostic.status == "\(normalized)_signed_out" {
                return L10n.format("ui.new_session_runtime_signed_out_hint", runtimeTitle(forProvider: normalized))
            }
            if versionUnsupportedStatuses.contains(diagnostic.status) {
                return diagnostic.localizedMessage
            }
            let localized = diagnostic.localizedMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            if !localized.isEmpty {
                return localized
            }
        }
        return L10n.text("ui.runtime_unavailable_hint")
    }

    static func unavailableTitle(
        for runtimeProvider: String,
        diagnosticsByProvider: [String: RuntimeChannelDiagnostic]
    ) -> String {
        let normalized = CodexAppServerSessionRuntime.normalizedRuntimeProvider(runtimeProvider)
        if let diagnostic = diagnosticsByProvider[normalized],
           diagnostic.provider == normalized {
            let localized = diagnostic.localizedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !localized.isEmpty {
                return localized
            }
        }
        return L10n.text("ui.runtime_diagnostic_channel_unavailable_title")
    }

    static func confirmedAvailableChoices(
        observedAvailability: [String: Bool],
        enabledRuntimes: Set<WorkspaceSessionRuntimeChoice>
    ) -> [WorkspaceSessionRuntimeChoice] {
        WorkspaceSessionRuntimeChoice.confirmedAvailable(
            runtimeProviders: Set(observedAvailability.filter(\.value).keys),
            enabledRuntimes: enabledRuntimes
        )
    }

    static func allEnabledRuntimesObserved(
        observedAvailability: [String: Bool],
        enabledRuntimes: Set<WorkspaceSessionRuntimeChoice>
    ) -> Bool {
        enabledRuntimes.allSatisfy { observedAvailability[$0.runtimeProvider] != nil }
    }

    @MainActor
    static func alternativeAvailableChoices(
        sessionStore: SessionStore,
        excludingProvider rawProvider: String,
        enabledRuntimes: Set<WorkspaceSessionRuntimeChoice>,
        observedAvailability: [String: Bool]?
    ) -> [WorkspaceSessionRuntimeChoice] {
        let excluded = CodexAppServerSessionRuntime.normalizedRuntimeProvider(rawProvider)
        let availableProviders: Set<String>
        if let observedAvailability, !observedAvailability.isEmpty {
            availableProviders = Set(observedAvailability.filter(\.value).keys)
        } else {
            availableProviders = sessionStore.confirmedRuntimeProviders
        }
        return WorkspaceSessionRuntimeChoice.confirmedAvailable(
            runtimeProviders: availableProviders,
            enabledRuntimes: enabledRuntimes
        ).filter { $0.runtimeProvider != excluded }
    }
}

/// 供 `ConversationView` 与 `ConversationTimelineView` 传递草稿实时可用性检查快照。
struct LocalDraftRuntimeCheckState: Equatable {
    let isChecking: Bool
    let didFailCheck: Bool
    let observedAvailability: [String: Bool]
    let allEnabledRuntimesObserved: Bool

    static let idle = LocalDraftRuntimeCheckState(
        isChecking: false,
        didFailCheck: false,
        observedAvailability: [:],
        allEnabledRuntimesObserved: false
    )

    @MainActor
    static func resolve(
        request: NewSessionRuntimeCheckRequest?,
        completedCheck: (request: NewSessionRuntimeCheckRequest, result: SessionStore.RuntimeAvailabilityCheck)?,
        sessionStore: SessionStore,
        enabledRuntimesRawValue: String
    ) -> Self {
        guard let request, request.canCheck else {
            return .idle
        }
        guard let completedCheck, completedCheck.request == request else {
            return Self(
                isChecking: true,
                didFailCheck: false,
                observedAvailability: [:],
                allEnabledRuntimesObserved: false
            )
        }
        switch completedCheck.result {
        case .checked(let observation):
            let observed = sessionStore.runtimeAvailability(since: observation)
            let enabled = WorkspaceSessionRuntimeChoice.enabledRuntimeSet(from: enabledRuntimesRawValue)
            let allObserved = LocalDraftRuntimeAvailability.allEnabledRuntimesObserved(
                observedAvailability: observed,
                enabledRuntimes: enabled
            )
            return Self(
                isChecking: false,
                didFailCheck: !allObserved,
                observedAvailability: observed,
                allEnabledRuntimesObserved: allObserved
            )
        case .failed:
            return Self(
                isChecking: false,
                didFailCheck: true,
                observedAvailability: [:],
                allEnabledRuntimesObserved: false
            )
        case .cancelledOrStale:
            return .idle
        }
    }
}

/// 仅观察 `AppStore` 与连接闸门相关的状态变化，让不注入 `@EnvironmentObject AppStore` 的预览/快照同样安全运行。
struct LocalDraftHostConnectionSnapshot: Equatable {
    let allowsCodexHTMLPreview: Bool
    let allowsA2UIArtifact: Bool
    let hasNoConfiguredHost: Bool
    let connectionStatus: ConnectionStatus
    let connectionTermination: ConnectionTerminationStatus?
    let requiresRePairing: Bool
    let credentialLifecycleGeneration: UInt64
    let activeHostScope: HostScope

    @MainActor
    init(appStore: AppStore) {
        allowsCodexHTMLPreview = appStore.allowsCodexHTMLPreview
        allowsA2UIArtifact = appStore.allowsA2UIArtifact
        hasNoConfiguredHost = appStore.hasNoConfiguredHost
        connectionStatus = appStore.connectionStatus
        connectionTermination = appStore.connectionTermination
        requiresRePairing = appStore.requiresRePairing
        credentialLifecycleGeneration = appStore.credentialLifecycleGeneration
        activeHostScope = appStore.activeHostScope
    }
}

struct LocalDraftAppStoreObserver: View {
    @ObservedObject var appStore: AppStore
    let onChange: (LocalDraftHostConnectionSnapshot) -> Void

    var body: some View {
        let snapshot = LocalDraftHostConnectionSnapshot(appStore: appStore)
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: snapshot, initial: true) { _, next in
                onChange(next)
            }
    }
}

/// 可嵌入 `ConversationView` 或 `PhoneSessionFloatingCapsuleHeader` 的本地草稿 `项目 · 助手 ⌄` 目标切换菜单。
/// 首条消息发出转为真实会话后，同一组件自动退回普通单行标题，不再展示下拉切换交互。
struct LocalDraftTargetMenuView: View {
    enum Style {
        case inlineBar
        case floatingCapsule(workspaceIcon: WorkspaceProjectIconContent?, tokens: ThemeTokens)
    }

    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
    private var enabledRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue

    let session: AgentSession
    var style: Style = .inlineBar
    var observedRuntimeAvailability: [String: Bool]? = nil
    var onOpenOtherWorkspace: (() -> Void)? = nil
    var onRetryRuntimeCheck: (() -> Void)? = nil

    private var currentSession: AgentSession {
        sessionStore.sessionsByID[session.id] ?? session
    }

    private var enabledRuntimes: [WorkspaceSessionRuntimeChoice] {
        WorkspaceSessionRuntimeChoice.enabledRuntimes(from: enabledRuntimesRawValue)
    }

    private var workspaceDisplayTitle: String {
        let session = currentSession
        guard sessionStore.localDraftHasValidWorkspace(session) else {
            return L10n.text("ui.no_workspace_selected")
        }
        if let project = sessionStore.sidebarProjectsByID[session.projectID]
            ?? sessionStore.projectsByID[session.projectID] {
            return project.name
        }
        let trimmed = session.project.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L10n.text("ui.no_workspace_selected") : trimmed
    }

    private var runtimeDisplayTitle: String {
        LocalDraftRuntimeAvailability.runtimeTitle(
            forProvider: sessionStore.localDraftRuntimeProvider(currentSession)
        )
    }

    private var draftTargetSummaryTitle: String {
        "\(workspaceDisplayTitle) · \(runtimeDisplayTitle)"
    }

    private func isRuntimeConfirmedUnavailable(_ choice: WorkspaceSessionRuntimeChoice) -> Bool {
        if let observedRuntimeAvailability,
           let available = observedRuntimeAvailability[choice.runtimeProvider] {
            return !available
        }
        return sessionStore.confirmedUnavailableRuntimeProviders.contains(choice.runtimeProvider)
    }

    var body: some View {
        let session = currentSession
        if session.isLocalDraft {
            Menu {
                menuContent(for: session)
            } label: {
                targetLabel(for: session, isInteractiveDraft: true)
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .accessibilityLabel(draftTargetSummaryTitle)
            .disabled(sessionStore.isAwaitingSessionCreation(session))
            .accessibilityIdentifier("localDraft.targetMenu")
        } else {
            targetLabel(for: session, isInteractiveDraft: false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(session.title)
                .accessibilityIdentifier("sessionDetail.title")
        }
    }

    @ViewBuilder
    private func menuContent(for session: AgentSession) -> some View {
        Section(L10n.text("ui.workspace")) {
            ForEach(sessionStore.sidebarProjects) { candidate in
                Button {
                    _ = sessionStore.updateLocalDraftSession(
                        sessionID: session.id,
                        projectID: candidate.id,
                        runtimeProvider: nil
                    )
                } label: {
                    let title = LocalDraftRuntimeAvailability.workspaceMenuTitle(
                        for: candidate,
                        in: sessionStore.sidebarProjects
                    )
                    if candidate.id == session.projectID {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
                .disabled(sessionStore.isWorkspaceUnavailable(candidate.id))
            }

            if let onOpenOtherWorkspace {
                Button {
                    onOpenOtherWorkspace()
                } label: {
                    Label(L10n.text("ui.open_other_folder"), systemImage: "folder.badge.plus")
                }
                .disabled(sessionStore.appStore.hasNoConfiguredHost || sessionStore.isHostDisconnectedForSending)
            }
        }

        Section(L10n.text("ui.runtime")) {
            let activeProvider = sessionStore.localDraftRuntimeProvider(session)
            ForEach(enabledRuntimes) { choice in
                let isSelected = choice.runtimeProvider == activeProvider
                let unavailable = isRuntimeConfirmedUnavailable(choice)
                Button {
                    _ = sessionStore.updateLocalDraftSession(
                        sessionID: session.id,
                        projectID: nil,
                        runtimeProvider: choice.runtimeProvider
                    )
                } label: {
                    let title = LocalDraftRuntimeAvailability.runtimeTitle(for: choice)
                    if isSelected {
                        Label(title, systemImage: "checkmark")
                    } else {
                        Text(title)
                    }
                }
                .disabled(unavailable && !isSelected)
            }

            if let onRetryRuntimeCheck,
               isRuntimeConfirmedUnavailable(
                   WorkspaceSessionRuntimeChoice.stored(sessionStore.localDraftRuntimeProvider(session))
               ) {
                Button {
                    onRetryRuntimeCheck()
                } label: {
                    Label(L10n.text("ui.recheck"), systemImage: "arrow.clockwise")
                }
            }
        }
    }

    @ViewBuilder
    private func targetLabel(for session: AgentSession, isInteractiveDraft: Bool) -> some View {
        switch style {
        case .floatingCapsule(let workspaceIcon, let tokens):
            let hasIcon = workspaceIcon != nil
            let leadingPadding = hasIcon
                ? PhoneSessionFloatingCapsuleMetrics.centerCapsuleLeadingPaddingWithIcon
                : PhoneSessionFloatingCapsuleMetrics.centerCapsuleHorizontalPaddingTextOnly
            let trailingPadding = hasIcon
                ? PhoneSessionFloatingCapsuleMetrics.centerCapsuleTrailingPaddingWithIcon
                : PhoneSessionFloatingCapsuleMetrics.centerCapsuleHorizontalPaddingTextOnly

            HStack(spacing: PhoneSessionFloatingCapsuleMetrics.iconTitleSpacing) {
                if let workspaceIcon {
                    WorkspaceProjectIconTile(
                        content: workspaceIcon,
                        size: PhoneSessionFloatingCapsuleMetrics.workspaceIconSize,
                        tokens: tokens
                    )
                    .fixedSize()
                }

                Text(isInteractiveDraft ? draftTargetSummaryTitle : session.title)
                    .font(.headline)
                    .foregroundStyle(tokens.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if isInteractiveDraft {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(tokens.secondaryText)
                        .accessibilityHidden(true)
                }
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
                    interactive: isInteractiveDraft
                )
            )

        case .inlineBar:
            let tokens = themeStore.tokens(for: colorScheme)
            HStack(spacing: 6) {
                Image(systemName: sessionStore.localDraftHasValidWorkspace(session) ? "folder" : "folder.badge.plus")
                    .font(themeStore.uiFont(.caption, weight: .semibold))
                    .foregroundStyle(tokens.accentText)
                    .accessibilityHidden(true)

                Text(isInteractiveDraft ? draftTargetSummaryTitle : session.title)
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if isInteractiveDraft {
                    Image(systemName: "chevron.down")
                        .font(themeStore.uiFont(.caption2, weight: .semibold))
                        .foregroundStyle(tokens.secondaryText)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(tokens.elevatedSurface, in: Capsule())
            .overlay {
                Capsule()
                    .stroke(tokens.border.opacity(0.75), lineWidth: 1)
            }
            .contentShape(Capsule())
        }
    }
}

/// 草稿空态和首发失败后的消息列表共用同一组恢复操作。
struct LocalDraftGuidanceView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.conversationOpenDevices) private var openDevices
    @Environment(\.workbenchHeaderEmbedsDraftTargetMenu) private var headerEmbedsTargetMenu
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
    private var enabledRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue

    let draft: AgentSession
    let hasMessages: Bool
    let layout: ConversationLayout
    let runtimeCheckState: LocalDraftRuntimeCheckState
    let onOpenWorkspace: () -> Void
    let onRetryRuntimeCheck: () -> Void
    let onReconnectHost: () async -> Void

    @State private var isReconnecting = false

    private var currentDraft: AgentSession {
        sessionStore.sessionsByID[draft.id] ?? draft
    }

    private var enabledRuntimes: Set<WorkspaceSessionRuntimeChoice> {
        WorkspaceSessionRuntimeChoice.enabledRuntimeSet(from: enabledRuntimesRawValue)
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let session = currentDraft
        let blocker = sessionStore.sendBlocker(for: session)

        VStack(spacing: 18) {
            if let blocker {
                blockerCard(blocker, session: session, tokens: tokens)
            } else {
                if !hasMessages {
                    welcome(tokens: tokens)
                }
                readyDraftContent(session: session, tokens: tokens)
            }
        }
        .disabled(sessionStore.isAwaitingSessionCreation(session))
        .padding(.horizontal, 12)
        .padding(.vertical, 24)
        .frame(maxWidth: layout.emptyStateMaxWidth)
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func blockerCard(
        _ blocker: ConversationSendBlocker,
        session: AgentSession,
        tokens: ThemeTokens
    ) -> some View {
        switch blocker {
        case .noConfiguredHost:
            guidanceCard(
                systemImage: "desktopcomputer",
                tint: tokens.secondaryText,
                title: L10n.text("ui.no_host_connected_title"),
                description: L10n.text("ui.no_host_sessions_description"),
                tokens: tokens
            ) {
                if let openDevices {
                    Button {
                        openDevices.open()
                    } label: {
                        Label(L10n.text("ui.connect_computer"), systemImage: "desktopcomputer")
                            .frame(minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(tokens.primaryActionForeground)
                    .tint(tokens.primaryAction)
                    .accessibilityIdentifier("conversation.localDraft.connectComputer")
                }
            }
            .accessibilityIdentifier("conversation.localDraft.noHostGuidance")

        case .hostDisconnected(let message):
            let title = sessionStore.isNetworkUnavailable
                ? L10n.text("ui.offline")
                : L10n.text("ui.connection_failed")
            let symbol = sessionStore.isNetworkUnavailable
                ? "wifi.slash"
                : "exclamationmark.triangle.fill"
            let isBusy = isReconnecting || sessionStore.appStore.connectionStatus == .testing
            guidanceCard(
                systemImage: symbol,
                tint: tokens.warning,
                title: title,
                description: message ?? L10n.text("ui.connection_failed"),
                tokens: tokens
            ) {
                HStack(spacing: 10) {
                    if !sessionStore.appStore.requiresRePairing {
                        Button {
                            guard !isBusy else { return }
                            isReconnecting = true
                            Task { @MainActor in
                                defer { isReconnecting = false }
                                await onReconnectHost()
                            }
                        } label: {
                            if isBusy {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text(L10n.text("ui.connecting_699ade16"))
                                }
                                .frame(minHeight: 36)
                            } else {
                                Label(L10n.text("ui.reconnect"), systemImage: "arrow.clockwise")
                                    .frame(minHeight: 36)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(tokens.primaryActionForeground)
                        .tint(tokens.primaryAction)
                        .disabled(isBusy)
                        .accessibilityIdentifier("conversation.localDraft.reconnect")
                    }

                    if let openDevices {
                        Button {
                            openDevices.open()
                        } label: {
                            Label(L10n.text("ui.devices"), systemImage: "desktopcomputer")
                                .frame(minHeight: 36)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("conversation.localDraft.openDevices")
                    }
                }
            }
            .accessibilityIdentifier("conversation.localDraft.disconnectedGuidance")

        case .missingDraftWorkspace:
            let title = sessionStore.sidebarProjects.isEmpty
                ? L10n.text("ui.no_workspace_yet")
                : L10n.text("ui.no_workspace_selected")
            guidanceCard(
                systemImage: "folder.badge.plus",
                tint: tokens.accentText,
                title: title,
                description: L10n.text("ui.first_open_a_project_directory_on_your_mac"),
                tokens: tokens
            ) {
                HStack(spacing: 10) {
                    Button(action: onOpenWorkspace) {
                        Label(L10n.text("ui.open_directory"), systemImage: "folder.badge.plus")
                            .frame(minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(tokens.primaryActionForeground)
                    .tint(tokens.primaryAction)
                    .accessibilityIdentifier("conversation.localDraft.openWorkspace")

                    if !sessionStore.sidebarProjects.isEmpty {
                        Menu {
                            ForEach(sessionStore.sidebarProjects) { candidate in
                                Button {
                                    _ = sessionStore.updateLocalDraftSession(
                                        sessionID: session.id,
                                        projectID: candidate.id,
                                        runtimeProvider: nil
                                    )
                                } label: {
                                    Text(LocalDraftRuntimeAvailability.workspaceMenuTitle(
                                        for: candidate,
                                        in: sessionStore.sidebarProjects
                                    ))
                                }
                                .disabled(sessionStore.isWorkspaceUnavailable(candidate.id))
                            }
                        } label: {
                            Label(L10n.text("ui.select_workspace"), systemImage: "folder")
                                .frame(minHeight: 36)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("conversation.localDraft.selectWorkspace")
                    }
                }
            }
            .accessibilityIdentifier("conversation.localDraft.missingWorkspaceGuidance")

        case .unavailableDraftRuntime(let provider, let message):
            let title = LocalDraftRuntimeAvailability.unavailableTitle(
                for: provider,
                diagnosticsByProvider: sessionStore.runtimeChannelDiagnosticsByProvider
            )
            let alternatives = LocalDraftRuntimeAvailability.alternativeAvailableChoices(
                sessionStore: sessionStore,
                excludingProvider: provider,
                enabledRuntimes: enabledRuntimes,
                observedAvailability: runtimeCheckState.observedAvailability
            )
            guidanceCard(
                systemImage: "exclamationmark.triangle.fill",
                tint: tokens.warning,
                title: title,
                description: message,
                tokens: tokens
            ) {
                HStack(spacing: 10) {
                    Button(action: onRetryRuntimeCheck) {
                        Label(L10n.text("ui.recheck"), systemImage: "arrow.clockwise")
                            .frame(minHeight: 36)
                    }
                    .buttonStyle(.bordered)
                    .disabled(runtimeCheckState.isChecking)
                    .accessibilityIdentifier("conversation.localDraft.recheckRuntime")

                    if alternatives.count == 1, let alternative = alternatives.first {
                        Button {
                            _ = sessionStore.updateLocalDraftSession(
                                sessionID: session.id,
                                projectID: nil,
                                runtimeProvider: alternative.runtimeProvider
                            )
                        } label: {
                            Text(
                                L10n.format(
                                    "ui.switch_to_runtime",
                                    LocalDraftRuntimeAvailability.runtimeTitle(for: alternative)
                                )
                            )
                            .frame(minHeight: 36)
                        }
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(tokens.primaryActionForeground)
                        .tint(tokens.primaryAction)
                        .accessibilityIdentifier("conversation.localDraft.switchRuntime")
                    } else if alternatives.count > 1 {
                        Menu {
                            ForEach(alternatives) { choice in
                                Button {
                                    _ = sessionStore.updateLocalDraftSession(
                                        sessionID: session.id,
                                        projectID: nil,
                                        runtimeProvider: choice.runtimeProvider
                                    )
                                } label: {
                                    Text(LocalDraftRuntimeAvailability.runtimeTitle(for: choice))
                                }
                            }
                        } label: {
                            Label(L10n.text("ui.runtime"), systemImage: "arrow.left.arrow.right")
                                .frame(minHeight: 36)
                        }
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(tokens.primaryActionForeground)
                        .tint(tokens.primaryAction)
                        .accessibilityIdentifier("conversation.localDraft.switchRuntime")
                    }
                }
            }
            .accessibilityIdentifier("conversation.localDraft.runtimeUnavailableGuidance")
        }
    }

    @ViewBuilder
    private func welcome(tokens: ThemeTokens) -> some View {
        Image(systemName: "bubble.left.and.bubble.right.fill")
            .font(themeStore.uiFont(size: 32, weight: .regular))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(tokens.accentText)
            .accessibilityHidden(true)

        VStack(spacing: 10) {
            Text(L10n.text("ui.start_this_conversation"))
                .font(themeStore.uiFont(size: 22, weight: .semibold))
                .foregroundStyle(tokens.primaryText)
                .accessibilityAddTraits(.isHeader)
            Text(L10n.text("ui.enter_your_tasks_below_and_mimi_remote_retains"))
                .font(themeStore.uiFont(size: 16))
                .lineSpacing(4)
                .foregroundStyle(tokens.conversationSecondaryText)
                .frame(maxWidth: 320)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func readyDraftContent(session: AgentSession, tokens: ThemeTokens) -> some View {
        if !headerEmbedsTargetMenu {
            LocalDraftTargetMenuView(
                session: session,
                style: .inlineBar,
                observedRuntimeAvailability: runtimeCheckState.observedAvailability.isEmpty
                    ? nil : runtimeCheckState.observedAvailability,
                onOpenOtherWorkspace: onOpenWorkspace,
                onRetryRuntimeCheck: onRetryRuntimeCheck
            )
        }

        let directoryPath = session.dir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !directoryPath.isEmpty {
            HStack(spacing: 7) {
                Image(systemName: "folder")
                Text(LocalDraftRuntimeAvailability.compactWorkspacePath(directoryPath))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(themeStore.uiFont(size: ConversationMetrics.metadataSize))
            .foregroundStyle(tokens.conversationSecondaryText)
            .padding(.vertical, 2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.format("ui.directory_value", directoryPath))
        }

        let activeProvider = sessionStore.localDraftRuntimeProvider(session)
        let activeRuntimeConfirmed = runtimeCheckState.observedAvailability[activeProvider] == true
            || sessionStore.confirmedRuntimeProviders.contains(activeProvider)
        if runtimeCheckState.isChecking && !activeRuntimeConfirmed {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.text("ui.checking_agent_availability"))
                    .font(themeStore.uiFont(.caption))
                    .foregroundStyle(tokens.tertiaryText)
            }
            .accessibilityIdentifier("conversation.localDraft.runtimeChecking")
        } else if runtimeCheckState.didFailCheck && !activeRuntimeConfirmed {
            VStack(spacing: 8) {
                Label(L10n.text("ui.agent_availability_check_failed"), systemImage: "exclamationmark.triangle")
                    .font(themeStore.uiFont(.caption, weight: .medium))
                    .foregroundStyle(tokens.warning)
                    .multilineTextAlignment(.center)
                Button(L10n.text("ui.recheck"), action: onRetryRuntimeCheck)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("conversation.localDraft.runtimeCheckRetry")
            }
            .accessibilityIdentifier("conversation.localDraft.runtimeCheckFailed")
        }
    }

    private func guidanceCard<Actions: View>(
        systemImage: String,
        tint: Color,
        title: String,
        description: String,
        tokens: ThemeTokens,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(spacing: 14) {
            Image(systemName: systemImage)
                .font(themeStore.uiFont(size: 28, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                Text(title)
                    .font(themeStore.uiFont(.headline, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                    .multilineTextAlignment(.center)
                Text(description)
                    .font(themeStore.uiFont(.callout))
                    .foregroundStyle(tokens.conversationSecondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            actions()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 20)
        .frame(maxWidth: 420)
        .background(tokens.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(tokens.border.opacity(0.75), lineWidth: 1)
        }
    }
}
