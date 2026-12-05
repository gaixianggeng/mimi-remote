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
    @State private var runtimeForm = NewSessionRuntimeForm()
    @State private var isCreating = false
    @State private var didLeaveSheetForCreation = false
    @State private var creationErrorMessage: String?
    @State private var showsModelSettings = false

    let onCreated: (SessionID) -> Void
    let onOpenWorkspaces: () -> Void

    private var probeRequest: NewSessionRuntimeForm.Request {
        runtimeForm.request(scope: appStore.activeHostScope, retiredThrough: sessionStore.runtimeCapabilityProbeHistory.retiredThrough,
                            enabledRawValue: enabledRuntimesRawValue)
    }

    private var runtimeOptions: NewSessionRuntimeForm.Options {
        runtimeForm.options(for: probeRequest, in: sessionStore)
    }

    private var createAction: (() async -> Void)? {
        runtimeOptions.createAction(in: sessionStore, project: selectedProject, selectedRuntimeID: lastRuntimeID)
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let request = probeRequest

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
            .navigationDestination(isPresented: $showsModelSettings) {
                DefaultModelSettingsView()
            }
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
                        .disabled(isCreating || createAction == nil)
                        .tint(tokens.primaryAction)
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("newSession.create")
                    }
                }
            }
        }
        .onAppear {
            synchronizeWorkspaceSelection()
            normalizeRuntimeSelection()
        }
        .task(id: request) {
            // 从会话页直接打开表单时，工作区和设置页可能都还没有探测过通道。
            await runtimeForm.refresh(request, in: sessionStore)
        }
        .onChange(of: sessionStore.sidebarProjects.map(\.id)) { _, _ in
            synchronizeWorkspaceSelection()
        }
        .onChange(of: runtimeOptions.choices) { _, _ in
            normalizeRuntimeSelection()
        }
        .onChange(of: preferredRuntimeRawValue) { _, newValue in
            lastRuntimeID = WorkspaceSessionRuntimeChoice.resolvedPreferred(
                preferredRawValue: newValue,
                enabledRawValue: enabledRuntimesRawValue
            ).rawValue
            normalizeRuntimeSelection()
        }
        .onChange(of: sessionStore.selectedSessionID) { _, sessionID in
            guard isCreating,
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
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader(
                title: L10n.text("ui.runtime"),
                subtitle: L10n.text("ui.select_the_agent_responsible_for_performing_the_task"),
                tokens: tokens
            )

            switch runtimeOptions {
            case .available(let choices) where choices.count > 1:
                Picker(L10n.text("ui.runtime"), selection: $lastRuntimeID) {
                    ForEach(choices) { choice in
                        Text(runtimeTitle(for: choice))
                            .tag(choice.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(isCreating)
                .accessibilityIdentifier("newSession.runtime")
            case .available(let choices):
                if let onlyChoice = choices.first {
                    HStack(spacing: 12) {
                        RuntimeBrandMarkIcon(mark: onlyChoice.brandMark, size: 16)
                            .frame(width: 36, height: 36)
                            .background(tokens.accentSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(runtimeTitle(for: onlyChoice))
                                .font(themeStore.uiFont(.body, weight: .semibold))
                                .foregroundStyle(tokens.primaryText)
                            Text(L10n.text("ui.the_only_runtime_currently_available"))
                                .font(themeStore.uiFont(.caption))
                                .foregroundStyle(tokens.tertiaryText)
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
                }
            case .loading:
                ProgressView()
                    .frame(minHeight: 64)
                    .accessibilityLabel(L10n.text("ui.loading"))
            case .failed(let message):
                HStack {
                    if let message {
                        runtimeWarning(message, tokens: tokens)
                            .accessibilityIdentifier("newSession.runtimeProbeError")
                    }
                    Button(L10n.text("ui.retry")) { runtimeForm.retry() }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("newSession.retry")
                }
            case .unavailable(let message):
                runtimeWarning(message, tokens: tokens)
                    .accessibilityIdentifier("newSession.runtimeUnavailable")
            case .locallyDisabled(let recovery):
                runtimeWarning(recovery.message, tokens: tokens)
                    .accessibilityIdentifier("newSession.runtimeUnavailable")
                Button(recovery.buttonTitle) {
                    recovery.perform(enabledRawValue: $enabledRuntimesRawValue) { showsModelSettings = true }
                }
                .buttonStyle(.borderless)
            }

            Text(L10n.text("ui.cannot_be_switched_during_runtime_after_creation"))
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.tertiaryText)
        }
    }

    private func runtimeWarning(_ message: String, tokens: ThemeTokens) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(themeStore.uiFont(.callout, weight: .medium))
            .foregroundStyle(tokens.warning)
            .fixedSize(horizontal: false, vertical: true)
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
        let preferred = WorkspaceSessionRuntimeChoice.resolvedPreferred(
            preferredRawValue: preferredRuntimeRawValue, enabledRawValue: enabledRuntimesRawValue
        )
        if let choice = runtimeOptions.selection(lastRuntimeID: lastRuntimeID, preferred: preferred) {
            lastRuntimeID = choice.rawValue
        }
    }

    private func createSession() async {
        guard !isCreating, let createAction else { return }
        isCreating = true
        creationErrorMessage = nil
        defer { isCreating = false }
        // 创建前再次按当前通道能力校验，避免 Sheet 打开期间通道状态变化造成错误路由。
        lastWorkspaceID = selectedWorkspaceID
        await createAction()
        guard let sessionID = sessionStore.selectedSessionID else {
            creationErrorMessage = sessionStore.userFacingErrorMessage ?? L10n.text("ui.creation_failed_please_try_again_later")
            return
        }
        leaveSheetForCreatedSession(sessionID)
    }

    private func leaveSheetForCreatedSession(_ sessionID: SessionID) {
        guard !didLeaveSheetForCreation else { return }
        didLeaveSheetForCreation = true
        dismiss()
        onCreated(sessionID)
    }
}

/// 表单接受本次及后续探测确认的通道，再应用本机开关。重试期间暂停创建。
@MainActor @Observable
final class NewSessionRuntimeForm {
    struct Request: Equatable {
        let scope: HostScope
        let retiredThrough: UInt64
        let enabled: Set<WorkspaceSessionRuntimeChoice>
        let attempt: Int
    }

    enum LocalRecovery: Equatable {
        case enable(WorkspaceSessionRuntimeChoice)
        case modelSettings([WorkspaceSessionRuntimeChoice])

        @MainActor var message: String {
            switch self {
            case .enable(let choice):
                return L10n.format("ui.new_session_runtime_disabled_locally", NewSessionSheet.runtimeTitle(for: choice))
            case .modelSettings(let choices):
                let names = choices.map { NewSessionSheet.runtimeTitle(for: $0) }
                    .joined(separator: L10n.text("ui.new_session_runtime_name_separator"))
                return L10n.format("ui.new_session_runtimes_disabled_locally", names)
            }
        }

        @MainActor var buttonTitle: String {
            switch self {
            case .enable(let choice):
                return L10n.format("ui.new_session_enable_runtime", NewSessionSheet.runtimeTitle(for: choice))
            case .modelSettings:
                return L10n.text("ui.new_session_open_model_settings")
            }
        }

        @MainActor
        func perform(enabledRawValue: Binding<String>, openModelSettings: () -> Void) {
            switch self {
            case .enable(let choice):
                // 改动绑定的本机设置也会改变表单请求，让原有 task 立即重新探测。
                let enabled = WorkspaceSessionRuntimeChoice.enabledRuntimeSet(from: enabledRawValue.wrappedValue)
                enabledRawValue.wrappedValue = WorkspaceSessionRuntimeChoice.encodeEnabledRuntimes(enabled.union([choice]))
            case .modelSettings:
                openModelSettings()
            }
        }
    }

    enum Options: Equatable {
        case loading
        case failed(String?)
        case unavailable(String)
        case locallyDisabled(LocalRecovery)
        case available([WorkspaceSessionRuntimeChoice])

        var choices: [WorkspaceSessionRuntimeChoice] {
            if case let .available(choices) = self { return choices }
            return []
        }

        func selection(lastRuntimeID: String, preferred: WorkspaceSessionRuntimeChoice) -> WorkspaceSessionRuntimeChoice? {
            choices.first { $0.rawValue == lastRuntimeID } ?? (choices.contains(preferred) ? preferred : choices.first)
        }

        @MainActor
        func createAction(in store: SessionStore, project: AgentProject?, selectedRuntimeID: String) -> (() async -> Void)? {
            guard let project,
                  let choice = choices.first(where: { $0.rawValue == selectedRuntimeID }) ?? choices.first else { return nil }
            return {
                guard store.creationRuntimeProviders.contains(choice.runtimeProvider) else { return }
                await store.startNewSession(in: project, runtimeProvider: choice.runtimeProvider)
            }
        }
    }

    private enum ProbeResult {
        case confirmed(since: UInt64)
        case failed(String?)
    }

    private var attempt = 0
    private var result: (request: Request, providers: ProbeResult)?

    func request(scope: HostScope, retiredThrough: UInt64, enabledRawValue: String) -> Request {
        Request(scope: scope, retiredThrough: retiredThrough,
                enabled: WorkspaceSessionRuntimeChoice.enabledRuntimeSet(from: enabledRawValue), attempt: attempt)
    }

    func retry() {
        attempt += 1
    }

    func refresh(_ request: Request, in store: SessionStore) async {
        guard !Task.isCancelled else { return }
        let previous = result
        result = nil
        let providers: ProbeResult
        do {
            let enabledProviders = Set(request.enabled.map(\.runtimeProvider))
            let probe = try await store.probeConfiguredRuntimeAvailability(enabledForCreation: enabledProviders)
            providers = .confirmed(since: probe.revision)
        } catch where isCancellationError(error) {
            // 配置换代也会取消底层请求。页面还在时恢复同一表单，首次探测则保留原有重试按钮。
            if let previous, previous.request.scope == request.scope, previous.request.retiredThrough == request.retiredThrough,
               previous.request.enabled == request.enabled {
                providers = previous.providers
            } else {
                providers = .failed(nil)
            }
        } catch {
            providers = .failed(UserFacingError(error).message)
        }
        guard !Task.isCancelled, request.scope == store.appStore.activeHostScope,
              request.retiredThrough == store.runtimeCapabilityProbeHistory.retiredThrough,
              request.attempt == attempt else { return }
        result = (request, providers)
    }

    func options(for request: Request, in store: SessionStore) -> Options {
        guard let result, result.request == request else { return .loading }
        switch result.providers {
        case .failed(let message):
            return .failed(message)
        case .confirmed(let revision):
            let history = store.runtimeCapabilityProbeHistory
            let since: UInt64
            switch history.creationProbe {
            case .loading: return .loading
            case .failed(let message): return .failed(message)
            case .checked(let current): since = max(current, revision)
            }
            let available = store.availableRuntimeProviders.filter {
                history.hasConfirmedAvailability(since: since, for: $0)
            }
            let choices = WorkspaceSessionRuntimeChoice.available(runtimeProviders: available, enabledRuntimes: request.enabled)
            if !choices.isEmpty { return .available(choices) }
            // 健康请求抛错不会留下确认记录。仍有待核实的本机通道时应允许重试。
            let unresolved = WorkspaceSessionRuntimeChoice.allCases.filter {
                !history.hasConfirmedAvailability(since: since, for: $0.runtimeProvider)
            }
            let unresolvedEnabled = unresolved.filter(request.enabled.contains)
            let disabled = WorkspaceSessionRuntimeChoice.available(runtimeProviders: available)
            if unresolvedEnabled.isEmpty, let first = disabled.first {
                return .locallyDisabled(disabled.count == 1 ? .enable(first) : .modelSettings(disabled))
            }
            if !unresolved.isEmpty {
                let candidates = unresolvedEnabled.isEmpty ? unresolved : unresolvedEnabled
                return .failed(candidates.compactMap { history.availabilityError(since: since, for: $0.runtimeProvider) }.first)
            }
            return .unavailable(NewSessionSheet.unavailableRuntimeMessage(
                diagnosticsByProvider: store.runtimeChannelDiagnosticsByProvider, enabledRuntimes: request.enabled
            ))
        }
    }
}
