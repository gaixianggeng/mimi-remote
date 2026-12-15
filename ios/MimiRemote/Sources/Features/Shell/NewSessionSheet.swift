import SwiftUI

/// 新会话配置独立于工作台路由实现，避免主 Shell 同时承担创建表单职责。
struct NewSessionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage("newSession.lastWorkspaceID") private var lastWorkspaceID = ""
    @AppStorage("newSession.lastRuntime") private var lastRuntimeID = ""
    @AppStorage(WorkspaceSessionRuntimeChoice.preferenceKey)
    private var preferredRuntimeRawValue = WorkspaceSessionRuntimeChoice.codex.rawValue
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
    private var enabledRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
    @State private var selectedWorkspaceID = ""
    @State private var creationHostScope: HostScope?
    @State private var didLeaveSheetForCreation = false
    @State private var creationErrorMessage: String?
    @State private var runtimeRetryCount = 0
    @State private var runtimeCheck: (request: RuntimeCheckRequest, result: SessionStore.RuntimeAvailabilityCheck)?

    struct RuntimeCheckRequest: Equatable {
        let hostScope: HostScope
        let credentialGeneration: UInt64
        let canCheck: Bool
        let retryCount: Int

        @MainActor
        init(sessionStore: SessionStore, retryCount: Int) {
            hostScope = sessionStore.appStore.activeHostScope
            credentialGeneration = sessionStore.appStore.credentialLifecycleGeneration
            canCheck = sessionStore.canCheckRuntimeAvailability && !sessionStore.sidebarProjects.isEmpty
            self.retryCount = retryCount
        }
    }

    let onCreated: (SessionID) -> Void
    let onOpenWorkspaces: () -> Void

    private var isCreating: Bool { creationHostScope != nil }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let request = runtimeCheckRequest

        NavigationStack {
            Group {
                if sessionStore.sidebarProjects.isEmpty {
                    ContentUnavailableView {
                        Label(L10n.text("ui.no_workspace_yet"), systemImage: "folder.badge.plus")
                    } description: {
                        Text(L10n.text("ui.first_open_a_project_directory_on_your_mac"))
                    } actions: {
                        Button(L10n.text("ui.go_to_work_area")) {
                            dismiss()
                            onOpenWorkspaces()
                        }
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(tokens.primaryActionForeground)
                        .tint(tokens.primaryAction)
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 26) {
                            workspaceSection(tokens: tokens)
                            runtimeSection(tokens: tokens)

                            if let creationErrorMessage {
                                Label(creationErrorMessage, systemImage: "exclamationmark.circle.fill")
                                    .font(themeStore.uiFont(.caption))
                                    .foregroundStyle(tokens.warning)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                                    .background(tokens.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .accessibilityIdentifier("newSession.creationError")
                            }
                        }
                        .frame(maxWidth: 520)
                        .padding(.horizontal, horizontalSizeClass == .compact ? 20 : 24)
                        .padding(.top, 22)
                        .padding(.bottom, 32)
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .background(tokens.background)
                }
            }
            .navigationTitle(L10n.text("ui.new_session"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.cancel")) { dismiss() }
                        .disabled(isCreating)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("newSession.cancel")
                }
                if !sessionStore.sidebarProjects.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            Task { await createSession() }
                        } label: {
                            if isCreating {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text(L10n.text("ui.creating"))
                                }
                            } else {
                                Text(L10n.text("ui.create"))
                            }
                        }
                        .frame(minWidth: 48)
                        .workbenchProminentActionStyle()
                        .foregroundStyle(tokens.primaryActionForeground)
                        .disabled(isCreating || selectedProject == nil || runtimeChoices.isEmpty)
                        .tint(tokens.primaryAction)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("newSession.create")
                    }
                }
            }
        }
        .onAppear {
            synchronizeWorkspaceSelection()
        }
        .task(id: request) {
            await checkRuntimeAvailability(request)
        }
        .onChange(of: sessionStore.sidebarProjects.map(\.id)) { _, _ in
            synchronizeWorkspaceSelection()
        }
        .onChange(of: runtimeChoices) { _, _ in
            normalizeRuntimeSelection()
        }
        .onChange(of: preferredRuntimeRawValue) { _, newValue in
            lastRuntimeID = WorkspaceSessionRuntimeChoice.resolvedPreferred(
                preferredRawValue: newValue,
                enabledRawValue: enabledRuntimesRawValue
            ).rawValue
            normalizeRuntimeSelection()
        }
        .onChange(of: enabledRuntimesRawValue) { _, _ in
            normalizeRuntimeSelection()
        }
        .onChange(of: sessionStore.selectedSessionID) { _, sessionID in
            guard creationHostScope == appStore.activeHostScope,
                  let sessionID,
                  sessionID.hasPrefix("local:") else { return }
            leaveSheetForCreatedSession(sessionID)
        }
        // iPhone 默认用紧凑高度展示完整配置，减少大面积空白；iPad 继续交给系统 form 尺寸适配。
        .modifier(NewSessionPresentationModifier(isCompact: horizontalSizeClass == .compact))
        .interactiveDismissDisabled(isCreating)
    }

    private func workspaceSection(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(
                title: L10n.text("ui.workspace"),
                subtitle: L10n.text("ui.the_session_will_run_in_the_selected_directory"),
                tokens: tokens
            )

            if let project = selectedProject ?? sessionStore.sidebarProjects.first {
                Menu {
                    ForEach(sessionStore.sidebarProjects) { candidate in
                        Button {
                            // 工作区属于创建参数，选择时只更新 Sheet 本地状态，不提前切换全局会话上下文。
                            selectedWorkspaceID = candidate.id
                            creationErrorMessage = nil
                        } label: {
                            if candidate.id == selectedWorkspaceID {
                                Label(workspaceMenuTitle(for: candidate), systemImage: "checkmark")
                            } else {
                                Text(workspaceMenuTitle(for: candidate))
                            }
                        }
                    }
                } label: {
                    workspaceSummary(project, tokens: tokens)
                }
                .buttonStyle(.plain)
                .disabled(isCreating)
                .accessibilityLabel(L10n.text("ui.select_workspace"))
                .accessibilityValue(L10n.format("ui.workspace_selection_accessibility", project.name, compactWorkspacePath(project.path)))
                .accessibilityIdentifier("newSession.workspace")
            }
        }
    }

    private func runtimeSection(tokens: ThemeTokens) -> some View {
        let choices = runtimeChoices
        let check = runtimeCheck?.request == runtimeCheckRequest ? runtimeCheck?.result : nil

        return VStack(alignment: .leading, spacing: 12) {
            sectionHeader(
                title: L10n.text("ui.runtime"),
                subtitle: L10n.text("ui.select_the_agent_responsible_for_performing_the_task"),
                tokens: tokens
            )

            if check == nil {
                ProgressView(L10n.text("ui.checking_agent_availability"))
                    .accessibilityIdentifier("newSession.runtimeLoading")
            } else if choices.count > 1 {
                Picker(L10n.text("ui.runtime"), selection: $lastRuntimeID) {
                    ForEach(choices) { choice in
                        Text(runtimeTitle(for: choice))
                            .tag(choice.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(isCreating)
                .accessibilityIdentifier("newSession.runtime")
            } else if let onlyChoice = choices.first {
                HStack(spacing: 12) {
                    RuntimeBrandMarkIcon(mark: onlyChoice.brandMark, size: 16)
                        .frame(width: 36, height: 36)
                        .background(tokens.accentSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(runtimeTitle(for: onlyChoice))
                            .font(themeStore.uiFont(.body, weight: .semibold))
                            .foregroundStyle(tokens.primaryText)
                        if allEnabledRuntimesObserved {
                            Text(L10n.text("ui.the_only_runtime_currently_available"))
                                .font(themeStore.uiFont(.caption))
                                .foregroundStyle(tokens.tertiaryText)
                        }
                    }

                    Spacer(minLength: 8)

                    Image(systemName: "checkmark.circle.fill")
                        .font(themeStore.uiFont(size: 20, weight: .semibold))
                        .foregroundStyle(tokens.accentText)
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, minHeight: 64)
                .background(tokens.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(tokens.border.opacity(0.76), lineWidth: 1)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("newSession.runtime")
            } else if allEnabledRuntimesObserved {
                Label(unavailableRuntimeMessage, systemImage: "exclamationmark.triangle")
                    .font(themeStore.uiFont(.callout, weight: .medium))
                    .foregroundStyle(tokens.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("newSession.runtimeUnavailable")
            }

            if check != nil {
                if !allEnabledRuntimesObserved {
                    Label(L10n.text("ui.agent_availability_check_failed"), systemImage: "exclamationmark.triangle")
                        .font(themeStore.uiFont(.callout))
                        .foregroundStyle(tokens.warning)
                        .accessibilityIdentifier("newSession.runtimeCheckFailed")
                }
                if choices.isEmpty || !allEnabledRuntimesObserved {
                    Button(L10n.text("ui.retry")) { runtimeRetryCount += 1 }
                        .disabled(isCreating)
                        .accessibilityIdentifier("newSession.runtimeRetry")
                }
            }

            Text(L10n.text("ui.cannot_be_switched_during_runtime_after_creation"))
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.tertiaryText)
        }
    }

    private func sectionHeader(title: String, subtitle: String, tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(themeStore.uiFont(.headline, weight: .semibold))
                .foregroundStyle(tokens.primaryText)
            Text(subtitle)
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.tertiaryText)
        }
    }

    private func workspaceSummary(_ project: AgentProject, tokens: ThemeTokens) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "folder.fill")
                .font(themeStore.uiFont(size: 17, weight: .semibold))
                .foregroundStyle(tokens.accentText)
                .frame(width: 38, height: 38)
                .background(tokens.accentSoft, in: RoundedRectangle(cornerRadius: 11, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text(project.name)
                    .font(themeStore.uiFont(.body, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                    .lineLimit(1)

                Text(compactWorkspacePath(project.path))
                    .font(themeStore.codeFont(.caption))
                    .foregroundStyle(tokens.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            Image(systemName: "chevron.up.chevron.down")
                .font(themeStore.uiFont(.caption, weight: .semibold))
                .foregroundStyle(tokens.tertiaryText)
                .frame(width: 24, height: 24)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 70)
        .background(tokens.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(tokens.border.opacity(0.76), lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private static let versionUnsupportedStatuses: Set<String> = [
        "agy_unsupported",
        "claude_unsupported",
    ]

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

    private var unavailableRuntimeMessage: String {
        Self.unavailableRuntimeMessage(
            diagnosticsByProvider: sessionStore.runtimeChannelDiagnosticsByProvider,
            enabledRuntimes: WorkspaceSessionRuntimeChoice.enabledRuntimeSet(from: enabledRuntimesRawValue)
        )
    }

    private func runtimeTitle(for choice: WorkspaceSessionRuntimeChoice) -> String {
        Self.runtimeTitle(for: choice)
    }

    static func runtimeTitle(for choice: WorkspaceSessionRuntimeChoice) -> String {
        switch choice {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .agy: "Antigravity"
        case .deepseek: "DeepSeek Harness"
        }
    }

    private func compactWorkspacePath(_ path: String) -> String {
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

    private func workspaceMenuTitle(for project: AgentProject) -> String {
        let hasDuplicateName = sessionStore.sidebarProjects.filter { $0.name == project.name }.count > 1
        guard hasDuplicateName else { return project.name }

        let components = project.path.split(separator: "/", omittingEmptySubsequences: true)
        let parentName = components.dropLast().last.map(String.init) ?? compactWorkspacePath(project.path)
        return "\(project.name) — \(parentName)"
    }

    private var selectedProject: AgentProject? {
        sessionStore.sidebarProjects.first { $0.id == selectedWorkspaceID }
    }

    private func synchronizeWorkspaceSelection() {
        let projects = sessionStore.sidebarProjects
        guard !projects.contains(where: { $0.id == selectedWorkspaceID }) else { return }

        if projects.contains(where: { $0.id == lastWorkspaceID }) {
            selectedWorkspaceID = lastWorkspaceID
        } else if let selected = sessionStore.selectedProject,
                  projects.contains(where: { $0.id == selected.id }) {
            selectedWorkspaceID = selected.id
        } else {
            selectedWorkspaceID = projects.first?.id ?? ""
        }
    }

    private func normalizeRuntimeSelection() {
        let choices = runtimeChoices
        guard choices.contains(where: { $0.rawValue == lastRuntimeID }) else {
            let preferred = WorkspaceSessionRuntimeChoice.resolvedPreferred(
                preferredRawValue: preferredRuntimeRawValue,
                enabledRawValue: enabledRuntimesRawValue
            )
            if choices.contains(preferred) {
                lastRuntimeID = preferred.rawValue
            } else if let first = choices.first {
                lastRuntimeID = first.rawValue
            }
            return
        }
    }

    private func createSession() async {
        guard !isCreating, let project = selectedProject,
              let choice = runtimeChoices.first(where: { $0.rawValue == lastRuntimeID })
                ?? runtimeChoices.first else { return }
        let hostScope = appStore.activeHostScope
        creationHostScope = hostScope
        creationErrorMessage = nil
        defer { creationHostScope = nil }
        // 创建前再次按当前通道能力校验，避免 Sheet 打开期间通道状态变化造成错误路由。
        lastWorkspaceID = project.id
        await sessionStore.startNewSession(in: project, runtimeProvider: choice.runtimeProvider)
        guard appStore.activeHostScope == hostScope else { return }
        guard let sessionID = sessionStore.selectedSessionID, sessionID.hasPrefix("local:") else {
            creationErrorMessage = sessionStore.userFacingErrorMessage ?? L10n.text("ui.creation_failed_please_try_again_later")
            return
        }
        leaveSheetForCreatedSession(sessionID)
    }

    private var runtimeChoices: [WorkspaceSessionRuntimeChoice] {
        WorkspaceSessionRuntimeChoice.confirmedAvailable(
            runtimeProviders: Set(observedRuntimeAvailability.filter(\.value).keys),
            enabledRuntimes: enabledRuntimes
        )
    }

    private var enabledRuntimes: Set<WorkspaceSessionRuntimeChoice> {
        WorkspaceSessionRuntimeChoice.enabledRuntimeSet(from: enabledRuntimesRawValue)
    }

    private var allEnabledRuntimesObserved: Bool {
        let observed = observedRuntimeAvailability
        return enabledRuntimes.allSatisfy { observed[$0.runtimeProvider] != nil }
    }

    private var observedRuntimeAvailability: [String: Bool] {
        guard let runtimeCheck, runtimeCheck.request == runtimeCheckRequest,
              case .checked(let observation) = runtimeCheck.result else { return [:] }
        return sessionStore.runtimeAvailability(since: observation)
    }

    private var runtimeCheckRequest: RuntimeCheckRequest {
        RuntimeCheckRequest(sessionStore: sessionStore, retryCount: runtimeRetryCount)
    }

    private func checkRuntimeAvailability(_ request: RuntimeCheckRequest) async {
        guard !Task.isCancelled, request == runtimeCheckRequest else { return }
        runtimeCheck = nil
        guard request.canCheck else { return }
        let result = await sessionStore.checkRuntimeAvailability(expectedHostScope: request.hostScope, now: Date())
        guard !Task.isCancelled, request == runtimeCheckRequest else { return }
        switch result {
        case .cancelledOrStale:
            break
        case .failed, .checked:
            runtimeCheck = (request, result)
        }
    }

    private func leaveSheetForCreatedSession(_ sessionID: SessionID) {
        guard !didLeaveSheetForCreation else { return }
        didLeaveSheetForCreation = true
        dismiss()
        onCreated(sessionID)
    }
}
