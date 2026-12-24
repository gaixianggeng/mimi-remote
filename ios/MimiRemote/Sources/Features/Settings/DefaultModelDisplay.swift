import Foundation
import SwiftUI

enum DefaultModelDisplay {
    static func inheritedTitle(
        for runtime: DefaultModelRuntime,
        allOptions: [CodexAppServerModelOption],
        isRefreshing: Bool
    ) -> String {
        // 默认项继续跟随解析策略，固定模型项则保存 ID；同名时也必须能区分。
        L10n.format("ui.default_model_inherited_name", title(
            for: runtime, allOptions: allOptions, isRefreshing: isRefreshing
        ))
    }

    static func title(
        for runtime: DefaultModelRuntime,
        allOptions: [CodexAppServerModelOption],
        isRefreshing: Bool
    ) -> String {
        // 展示复用发送策略，但不写入偏好或把空选项改成显式选择。
        // Claude 离线兜底只有稳定别名，不能把它当成已解析的实际版本。
        if let option = resolvedDefaultOption(for: runtime, allOptions: allOptions) {
            return option.menuTitle
        }
        return L10n.text(isRefreshing ? "ui.default_model_loading" : "ui.default_model_unconfirmed")
    }

    /// 列表总览行使用的极简单行摘要：例如 `GPT-6 Astra · Extra High`、`跟随默认 · High`、`跟随默认`。
    /// 不把「型号未确认（跟随默认）」或「此模型不支持推理强度」拼进总览行，避免窄屏折行。
    static func overviewSummary(
        for runtime: DefaultModelRuntime,
        modelOptionID: String,
        reasoningEffortRawValue: String,
        allOptions: [CodexAppServerModelOption],
        isRefreshing: Bool
    ) -> String {
        let candidates = DefaultModelPreferences.options(for: runtime.rawValue, allOptions: allOptions)
        let pinnedOption = DefaultModelPreferences.pinnedOption(id: modelOptionID, in: candidates)

        let modelTitle: String
        let effortOption: CodexAppServerModelOption?

        if let pinnedOption {
            modelTitle = shortModelTitle(for: pinnedOption)
            effortOption = pinnedOption
        } else if let defaultOption = resolvedDefaultOption(for: runtime, allOptions: allOptions) {
            modelTitle = shortModelTitle(for: defaultOption)
            effortOption = defaultOption
        } else if isRefreshing {
            return L10n.text("ui.default_model_loading")
        } else if runtime == .codex, !modelOptionID.isEmpty {
            return L10n.text("ui.default_model_unconfirmed")
        } else {
            modelTitle = L10n.text("ui.default_model_follow_default")
            // Claude 离线兜底虽未确认具体版本，但仍可配置默认推理强度，汇总到单行摘要。
            effortOption = ModelReasoningGridCatalog.preferredDefaultOption(
                runtimeProvider: runtime.rawValue,
                options: candidates
            )
        }

        guard let effortTitle = resolvedEffortTitle(
            for: runtime,
            option: effortOption,
            candidates: candidates,
            reasoningEffortRawValue: reasoningEffortRawValue
        ) else {
            return modelTitle
        }
        return "\(modelTitle) · \(effortTitle)"
    }

    /// 单个助手详情页里的「跟随默认」选项标题：已确认型号时区分于下方固定项，未确认时保持简洁。
    static func detailDefaultRowTitle(
        for runtime: DefaultModelRuntime,
        allOptions: [CodexAppServerModelOption],
        isRefreshing: Bool
    ) -> String {
        if runtime == .codex { return L10n.text("ui.default_model_follow_codex") }
        if resolvedDefaultOption(for: runtime, allOptions: allOptions) != nil {
            return inheritedTitle(for: runtime, allOptions: allOptions, isRefreshing: isRefreshing)
        }
        return L10n.text(isRefreshing ? "ui.default_model_loading" : "ui.default_model_follow_default")
    }

    static func codexDefaultSubtitle(
        allOptions: [CodexAppServerModelOption],
        isRefreshing: Bool
    ) -> String {
        guard let option = resolvedDefaultOption(for: .codex, allOptions: allOptions) else {
            return L10n.text(isRefreshing ? "ui.default_model_loading" : "ui.default_model_unconfirmed")
        }
        return L10n.format("ui.default_model_current_name", option.menuTitle)
    }

    static func resolvedDefaultOption(
        for runtime: DefaultModelRuntime,
        allOptions: [CodexAppServerModelOption]
    ) -> CodexAppServerModelOption? {
        // 内置目录只供离线选择和发送兜底，不能证明电脑当前的默认型号。
        if runtime == .codex {
            let catalog = CodexAppServerModelOption.visibleOptions(for: runtime.rawValue, in: allOptions)
            return CodexAppServerModelOption.catalogDefault(in: catalog)
        }
        let candidates = DefaultModelPreferences.options(for: runtime.rawValue, allOptions: allOptions)
        guard let option = ModelReasoningGridCatalog.preferredDefaultOption(
            runtimeProvider: runtime.rawValue,
            options: candidates
        ), !isUnresolvedClaudeAlias(option, runtime: runtime) else {
            return nil
        }
        return option
    }

    private static func resolvedEffortTitle(
        for runtime: DefaultModelRuntime,
        option: CodexAppServerModelOption?,
        candidates: [CodexAppServerModelOption],
        reasoningEffortRawValue: String
    ) -> String? {
        guard let option else { return nil }
        let layout = ModelReasoningGridCatalog.layout(
            runtimeProvider: runtime.rawValue,
            options: candidates
        )
        let availableEfforts = ModelReasoningGridCatalog.visibleEfforts(
            for: option,
            layout: layout
        )
        guard !availableEfforts.isEmpty else { return nil }

        let resolvedEffort: CodexAppServerReasoningEffort
        if let stored = CodexAppServerReasoningEffort(rawValue: reasoningEffortRawValue),
           availableEfforts.contains(stored) {
            resolvedEffort = stored
        } else {
            resolvedEffort = ModelReasoningGridCatalog.preferredDefaultEffort(
                runtimeProvider: runtime.rawValue,
                option: option,
                layout: layout
            ) ?? availableEfforts.first ?? .medium
        }
        return ModelReasoningGridCatalog.effortTitle(
            resolvedEffort,
            runtimeProvider: runtime.rawValue
        )
    }

    private static func shortModelTitle(for option: CodexAppServerModelOption) -> String {
        let trimmed = option.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? option.model : trimmed
    }

    private static func isUnresolvedClaudeAlias(
        _ option: CodexAppServerModelOption,
        runtime: DefaultModelRuntime
    ) -> Bool {
        guard runtime == .claude else { return false }
        let title = option.title.lowercased()
        if option.model == "default", title == "default" { return true }
        return CodexAppServerModelOption.builtInClaudeFallback.contains {
            $0.model == option.model && (title == $0.title.lowercased() || title == $0.model)
        }
    }
}

struct DefaultModelSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @AppStorage(WorkspaceSessionRuntimeChoice.preferenceKey)
    private var preferredRuntimeRawValue = WorkspaceSessionRuntimeChoice.codex.rawValue
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
    private var enabledRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
    @AppStorage(WorkspaceSessionBrowseScope.defaultShowAllRuntimesPreferenceKey)
    private var defaultShowAllRuntimes = false
    /// 定向补拉不经过 Store 的聚合刷新标记，页面自己记加载中。
    @State private var isLoadingCatalog = false
    @State private var didLoadCatalog = false
    @State private var catalogLoadGeneration = 0

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let runtimes = displayedRuntimes
        let isRefreshing = isLoadingCatalog || sessionStore.isRefreshingAppServerModels

        Form {
            // 第一组：已开启的助手，每行仅保留图标、名称和开关，说明统一收进分组脚注。
            Section {
                ForEach(WorkspaceSessionRuntimeChoice.allCases) { choice in
                    let isEnabled = isRuntimeEnabled(choice)
                    let isLastEnabled = isEnabled && enabledChoices.count <= 1

                    Toggle(
                        isOn: Binding(
                            get: { isRuntimeEnabled(choice) },
                            set: { updateRuntimeEnabled(choice, isEnabled: $0) }
                        )
                    ) {
                        HStack(spacing: SettingsLayoutMetrics.iconSpacing) {
                            RuntimeBrandMarkIcon(mark: choice.brandMark, size: 18)
                                .frame(
                                    width: SettingsLayoutMetrics.iconSlot,
                                    height: SettingsLayoutMetrics.iconSlot
                                )
                            Text(choice.choiceTitle)
                                .settingsTitleFont()
                                .foregroundStyle(tokens.primaryText)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                                .truncationMode(.tail)
                        }
                    }
                    .disabled(isLastEnabled)
                    .settingsRow(.standard)
                    .accessibilityIdentifier("settings.defaultModels.enabled.\(choice.rawValue)")
                }
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.enabled_assistants"), showsDivider: false)
            } footer: {
                Text(L10n.text("ui.enabled_assistants_footer"))
                    .settingsSectionFooterStyle()
            }
            .settingsGroupRowStyle()

            // 第二组：新建会话与工作区汇总偏好（仅开启多助手时展示，单助手无须选择）。
            if enabledChoices.count > 1 {
                Section {
                    Picker(selection: preferredRuntimeBinding) {
                        ForEach(enabledChoices) { choice in
                            Text(choice.choiceTitle).tag(choice)
                        }
                    } label: {
                        HStack(spacing: SettingsLayoutMetrics.iconSpacing) {
                            Image(systemName: "terminal")
                                .font(.system(size: SettingsLayoutMetrics.symbolPointSize, weight: .regular))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(tokens.settingsIconTint)
                                .frame(
                                    width: SettingsLayoutMetrics.iconSlot,
                                    height: SettingsLayoutMetrics.iconSlot
                                )
                                .accessibilityHidden(true)
                            Text(L10n.text("ui.default_assistant"))
                                .settingsTitleFont()
                                .foregroundStyle(tokens.primaryText)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                                .truncationMode(.tail)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(tokens.secondaryText)
                    .settingsRow(.standard)
                    .accessibilityIdentifier("settings.preferredRuntime")

                    Toggle(isOn: $defaultShowAllRuntimes) {
                        HStack(spacing: SettingsLayoutMetrics.iconSpacing) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: SettingsLayoutMetrics.symbolPointSize, weight: .regular))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(tokens.settingsIconTint)
                                .frame(
                                    width: SettingsLayoutMetrics.iconSlot,
                                    height: SettingsLayoutMetrics.iconSlot
                                )
                                .accessibilityHidden(true)
                            Text(L10n.text("ui.workspace_combine_all_assistants"))
                                .settingsTitleFont()
                                .foregroundStyle(tokens.primaryText)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                                .truncationMode(.tail)
                        }
                    }
                    .settingsRow(.standard)
                    .accessibilityIdentifier("settings.defaultShowAllRuntimes")
                } header: {
                    SettingsGroupHeader(title: L10n.text("ui.new_session_3da224c4"), showsDivider: true)
                } footer: {
                    Text(L10n.text("ui.workspace_combine_all_assistants_footer"))
                        .settingsSectionFooterStyle()
                }
                .settingsGroupRowStyle()
            }

            // 第三组：仅针对已启用的助手展示单行默认模型与推理强度摘要，点击进入详情页配置。
            Section {
                ForEach(runtimes) { runtime in
                    DefaultModelRuntimeOverviewRow(
                        runtime: runtime,
                        allOptions: sessionStore.appServerModelOptions,
                        isRefreshing: isRefreshing,
                        isCatalogUnavailable: !isRefreshing && didLoadCatalog
                            && sessionStore.modelCatalogIsMissing(runtimeProvider: runtime.rawValue),
                        tokens: tokens,
                        onRefreshCatalog: {
                            await loadCatalog(force: true)
                        }
                    )
                }
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.default_model"), showsDivider: true) {
                    DefaultModelCatalogRefreshButton(
                        isRefreshing: isRefreshing,
                        tokens: tokens,
                        action: {
                            Task { await loadCatalog(force: true) }
                        }
                    )
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(runtimes) { runtime in
                        if !isRefreshing && didLoadCatalog
                            && sessionStore.modelCatalogIsMissing(runtimeProvider: runtime.rawValue) {
                            Text(L10n.format("ui.default_model_catalog_unavailable", runtime.settingsTitle))
                                .accessibilityIdentifier("settings.defaultModels.unavailable.\(runtime.rawValue)")
                        }
                    }
                    Text(L10n.text("ui.default_models_footer"))
                }
                .settingsSectionFooterStyle()
            }
            .settingsGroupRowStyle()
        }
        .refreshable {
            await loadCatalog(force: true)
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        .navigationTitle(L10n.text("ui.assistants_and_default_models"))
        .navigationBarTitleDisplayMode(.inline)
        .tint(tokens.accent)
        .onAppear {
            normalizePreferredRuntimeIfNeeded()
            normalizeStoredEfforts()
        }
        .onChange(of: sessionStore.appServerModelOptions) { _, _ in
            normalizeStoredEfforts()
        }
        .task(id: catalogLoadKey) {
            // 进页总要跑一次（顺带复查 DeepSeek 等通道是否已开启）；之后只在换连接清空目录、
            // 有 Runtime 缺目录时补拉。补拉失败时缺口不变、key 不变，不会反复重试（#871）。
            guard !didLoadCatalog || !catalogLoadKey.missingRuntimes.isEmpty else { return }
            await loadCatalog(force: false)
        }
    }

    private var enabledChoices: [WorkspaceSessionRuntimeChoice] {
        WorkspaceSessionRuntimeChoice.enabledRuntimes(from: enabledRuntimesRawValue)
    }

    private func isRuntimeEnabled(_ choice: WorkspaceSessionRuntimeChoice) -> Bool {
        WorkspaceSessionRuntimeChoice.isEnabled(choice, in: enabledRuntimesRawValue)
    }

    private func updateRuntimeEnabled(_ choice: WorkspaceSessionRuntimeChoice, isEnabled: Bool) {
        let updated = WorkspaceSessionRuntimeChoice.updatingEnabledState(
            for: choice,
            isEnabled: isEnabled,
            enabledRawValue: enabledRuntimesRawValue,
            preferredRawValue: preferredRuntimeRawValue
        )
        enabledRuntimesRawValue = updated.enabledRawValue
        preferredRuntimeRawValue = updated.preferredRawValue
    }

    private func normalizePreferredRuntimeIfNeeded() {
        let resolved = WorkspaceSessionRuntimeChoice.resolvedPreferred(
            preferredRawValue: preferredRuntimeRawValue,
            enabledRawValue: enabledRuntimesRawValue
        )
        if preferredRuntimeRawValue != resolved.rawValue {
            preferredRuntimeRawValue = resolved.rawValue
        }
    }

    private var preferredRuntimeBinding: Binding<WorkspaceSessionRuntimeChoice> {
        Binding(
            get: {
                WorkspaceSessionRuntimeChoice.resolvedPreferred(
                    preferredRawValue: preferredRuntimeRawValue,
                    enabledRawValue: enabledRuntimesRawValue
                )
            },
            set: { preferredRuntimeRawValue = $0.rawValue }
        )
    }

    private var catalogLoadKey: DefaultModelCatalogLoadKey {
        DefaultModelCatalogLoadKey(
            hostScope: sessionStore.appStore.activeHostScope,
            missingRuntimes: displayedRuntimes.filter {
                sessionStore.modelCatalogIsMissing(runtimeProvider: $0.rawValue)
            }
        )
    }

    private func loadCatalog(force: Bool) async {
        catalogLoadGeneration &+= 1
        let generation = catalogLoadGeneration
        isLoadingCatalog = true
        didLoadCatalog = true
        await sessionStore.refreshPickerModelCatalog(
            runtimeProviders: displayedRuntimes.map(\.rawValue),
            force: force
        )
        // 被新一轮取代时由新一轮收尾，旧请求晚到不能提前撤掉加载态。
        guard catalogLoadGeneration == generation else { return }
        isLoadingCatalog = false
        normalizeStoredEfforts()
    }

    private func normalizeStoredEfforts() {
        for runtime in displayedRuntimes {
            normalizeStoredEffort(for: runtime)
        }
    }

    private var displayedRuntimes: [DefaultModelRuntime] {
        let enabledSet = Set(enabledChoices.map(\.rawValue))
        return DefaultModelRuntime.allCases.filter { enabledSet.contains($0.rawValue) }
    }

    private func normalizeStoredEffort(for runtime: DefaultModelRuntime) {
        // 模型目录为空时可能暂时只显示内置兜底；保留未知的历史模型与档位，
        // 等 model/list 返回 canonical id 后再恢复，避免网络短暂失败覆盖用户配置。
        let allOptions = sessionStore.appServerModelOptions
        let candidates = DefaultModelPreferences.options(
            for: runtime.rawValue,
            allOptions: allOptions
        )
        let storedID = DefaultModelPreferences.storedModelOptionID(for: runtime.rawValue)
        if runtime == .codex,
           CodexAppServerModelOption.visibleOptions(for: runtime.rawValue, in: allOptions).isEmpty {
            return
        }
        if let storedID, DefaultModelPreferences.pinnedOption(id: storedID, in: candidates) == nil {
            return
        }
        guard let storedEffort = DefaultModelPreferences.storedReasoningEffort(for: runtime.rawValue),
              let option = DefaultModelPreferences.resolvedSelection(
                  for: runtime.rawValue,
                  allOptions: allOptions
              )?.option
        else {
            return
        }
        let layout = ModelReasoningGridCatalog.layout(
            runtimeProvider: runtime.rawValue,
            options: candidates
        )
        let visibleEfforts = ModelReasoningGridCatalog.visibleEfforts(for: option, layout: layout)
        if !visibleEfforts.contains(storedEffort) {
            UserDefaults.standard.removeObject(
                forKey: DefaultModelPreferences.reasoningEffortKey(for: runtime.rawValue)
            )
        }
    }
}

private struct DefaultModelCatalogLoadKey: Equatable {
    let hostScope: HostScope
    let missingRuntimes: [DefaultModelRuntime]
}

/// 一级模型行：单行展示助手图标、名称和当前生效的默认模型/推理强度摘要，点击进入详情页配置。
private struct DefaultModelRuntimeOverviewRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let runtime: DefaultModelRuntime
    let allOptions: [CodexAppServerModelOption]
    let isRefreshing: Bool
    let isCatalogUnavailable: Bool
    let tokens: ThemeTokens
    let onRefreshCatalog: () async -> Void

    @AppStorage private var modelOptionID: String
    @AppStorage private var reasoningEffortRawValue: String

    init(
        runtime: DefaultModelRuntime,
        allOptions: [CodexAppServerModelOption],
        isRefreshing: Bool,
        isCatalogUnavailable: Bool,
        tokens: ThemeTokens,
        onRefreshCatalog: @escaping () async -> Void
    ) {
        self.runtime = runtime
        self.allOptions = allOptions
        self.isRefreshing = isRefreshing
        self.isCatalogUnavailable = isCatalogUnavailable
        self.tokens = tokens
        self.onRefreshCatalog = onRefreshCatalog
        _modelOptionID = AppStorage(
            wrappedValue: "",
            DefaultModelPreferences.modelOptionIDKey(for: runtime.rawValue)
        )
        _reasoningEffortRawValue = AppStorage(
            wrappedValue: "",
            DefaultModelPreferences.reasoningEffortKey(for: runtime.rawValue)
        )
    }

    var body: some View {
        NavigationLink {
            DefaultRuntimeModelDetailView(
                runtime: runtime,
                isRefreshing: isRefreshing,
                isCatalogUnavailable: isCatalogUnavailable,
                onRefreshCatalog: onRefreshCatalog
            )
        } label: {
            HStack(
                alignment: dynamicTypeSize.isAccessibilitySize ? .firstTextBaseline : .center,
                spacing: SettingsLayoutMetrics.iconSpacing
            ) {
                RuntimeBrandMarkIcon(mark: runtime.brandMark, size: 18)
                    .frame(
                        width: SettingsLayoutMetrics.iconSlot,
                        height: SettingsLayoutMetrics.iconSlot
                    )

                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(runtime.settingsTitle)
                            .settingsTitleFont()
                            .foregroundStyle(tokens.primaryText)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(overviewSummary)
                            .settingsDetailFont()
                            .foregroundStyle(tokens.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(runtime.settingsTitle)
                        .settingsTitleFont()
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)

                    Spacer(minLength: 8)

                    Text(overviewSummary)
                        .settingsDetailFont()
                        .foregroundStyle(tokens.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .settingsRow(.standard)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(runtime.settingsTitle)
        .accessibilityValue(overviewSummary)
        .accessibilityIdentifier("settings.defaultModels.model.\(runtime.rawValue)")
    }

    private var overviewSummary: String {
        DefaultModelDisplay.overviewSummary(
            for: runtime,
            modelOptionID: modelOptionID,
            reasoningEffortRawValue: reasoningEffortRawValue,
            allOptions: allOptions,
            isRefreshing: isRefreshing
        )
    }
}

/// 二级模型与推理强度配置页：用户先选择该通道下的具体默认模型，下方推理强度随之联动切换。
struct DefaultRuntimeModelDetailView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.settingsUsesTranslucentSheet) private var settingsUsesTranslucentSheet
    @Environment(\.settingsSheetDismiss) private var settingsSheetDismiss
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore

    let runtime: DefaultModelRuntime
    let isRefreshing: Bool
    let isCatalogUnavailable: Bool
    let onRefreshCatalog: () async -> Void

    @AppStorage private var modelOptionID: String
    @AppStorage private var reasoningEffortRawValue: String

    init(
        runtime: DefaultModelRuntime,
        isRefreshing: Bool,
        isCatalogUnavailable: Bool,
        onRefreshCatalog: @escaping () async -> Void
    ) {
        self.runtime = runtime
        self.isRefreshing = isRefreshing
        self.isCatalogUnavailable = isCatalogUnavailable
        self.onRefreshCatalog = onRefreshCatalog
        _modelOptionID = AppStorage(
            wrappedValue: "",
            DefaultModelPreferences.modelOptionIDKey(for: runtime.rawValue)
        )
        _reasoningEffortRawValue = AppStorage(
            wrappedValue: "",
            DefaultModelPreferences.reasoningEffortKey(for: runtime.rawValue)
        )
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let effectiveIsRefreshing = isRefreshing || sessionStore.isRefreshingAppServerModels

        Form {
            Section {
                modelOptionRow(
                    id: "",
                    title: DefaultModelDisplay.detailDefaultRowTitle(
                        for: runtime,
                        allOptions: allOptions,
                        isRefreshing: effectiveIsRefreshing
                    ),
                    subtitle: runtime == .codex ? DefaultModelDisplay.codexDefaultSubtitle(
                        allOptions: allOptions,
                        isRefreshing: effectiveIsRefreshing
                    ) : nil,
                    tokens: tokens
                )
                .accessibilityIdentifier("settings.defaultModels.option.\(runtime.rawValue).default")

                ForEach(modelOptions) { option in
                    modelOptionRow(
                        id: option.id,
                        title: option.menuTitle,
                        subtitle: option.description,
                        tokens: tokens
                    )
                    .accessibilityIdentifier("settings.defaultModels.option.\(runtime.rawValue).\(option.id)")
                }
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.model"), showsDivider: false) {
                    DefaultModelCatalogRefreshButton(
                        isRefreshing: effectiveIsRefreshing,
                        tokens: tokens,
                        action: {
                            Task { await onRefreshCatalog() }
                        }
                    )
                }
            } footer: {
                if isCatalogUnavailable {
                    Text(L10n.format("ui.default_model_catalog_unavailable", runtime.settingsTitle))
                        .accessibilityIdentifier("settings.defaultModels.unavailable.\(runtime.rawValue)")
                        .settingsSectionFooterStyle()
                }
            }
            .settingsGroupRowStyle()

            if selectedModelOption != nil {
                Section {
                    if availableEfforts.isEmpty {
                        LabeledContent(L10n.text("ui.reasoning_effort")) {
                            Text(L10n.text("ui.no_reasoning_effort_available"))
                                .foregroundStyle(tokens.secondaryText)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                                .truncationMode(.tail)
                        }
                        .accessibilityIdentifier(
                            "settings.defaultModels.reasoning.\(runtime.rawValue).unavailable"
                        )
                        .settingsRow(.standard)
                    } else {
                        SettingsChoiceRow(
                            title: L10n.text("ui.reasoning_effort"),
                            systemImage: "gauge.with.dots.needle.33percent",
                            options: availableEfforts,
                            selection: reasoningEffortChoiceBinding,
                            optionTitle: {
                                ModelReasoningGridCatalog.effortTitle($0, runtimeProvider: runtime.rawValue)
                            }
                        )
                        .settingsRow()
                        .accessibilityIdentifier("settings.defaultModels.reasoning.\(runtime.rawValue)")
                    }
                } header: {
                    SettingsGroupHeader(title: L10n.text("ui.reasoning_effort"), showsDivider: true)
                } footer: {
                    Text(L10n.text("ui.default_model_reasoning_dynamic_footer"))
                        .settingsSectionFooterStyle()
                }
                .settingsGroupRowStyle()
            }

            if hasCustomDefault {
                Section {
                    Button {
                        modelOptionID = ""
                        reasoningEffortRawValue = ""
                    } label: {
                        Label(
                            L10n.text("ui.reset_to_built_in_default"),
                            systemImage: "arrow.counterclockwise"
                        )
                    }
                    .foregroundStyle(tokens.warning)
                    .settingsRow(.standard)
                    .accessibilityIdentifier("settings.defaultModels.reset.\(runtime.rawValue)")
                } header: {
                    SettingsGroupHeader(showsDivider: true)
                }
                .settingsGroupRowStyle()
            }
        }
        .refreshable {
            await onRefreshCatalog()
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        .navigationTitle(runtime.settingsTitle)
        .navigationBarTitleDisplayMode(.inline)
        .tint(tokens.accent)
        .toolbar {
            if settingsUsesTranslucentSheet, let settingsSheetDismiss {
                ToolbarItem(placement: .topBarTrailing) {
                    SettingsSheetCloseButton(action: settingsSheetDismiss)
                }
            }
        }
    }

    private func modelOptionRow(
        id: String,
        title: String,
        subtitle: String?,
        tokens: ThemeTokens
    ) -> some View {
        let isSelected = modelSelectionBinding.wrappedValue == id
        let trimmedSubtitle = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSubtitle = trimmedSubtitle?.isEmpty == false
        return Button {
            modelSelectionBinding.wrappedValue = id
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .settingsTitleFont(weight: isSelected ? .semibold : .regular)
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                        .truncationMode(.tail)
                    if let trimmedSubtitle, !trimmedSubtitle.isEmpty {
                        Text(trimmedSubtitle)
                            .settingsDetailFont()
                            .foregroundStyle(tokens.secondaryText)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    }
                }

                Spacer(minLength: 8)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(tokens.accent)
                }
            }
            .padding(.vertical, hasSubtitle ? 8 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .settingsRow(hasSubtitle ? .descriptive : .standard)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var allOptions: [CodexAppServerModelOption] {
        sessionStore.appServerModelOptions
    }

    private var hasCustomDefault: Bool {
        !modelOptionID.isEmpty || !reasoningEffortRawValue.isEmpty
    }

    private var modelOptions: [CodexAppServerModelOption] {
        DefaultModelPreferences.options(for: runtime.rawValue, allOptions: allOptions)
    }

    private func resolvedOption(for optionID: String) -> CodexAppServerModelOption? {
        if !optionID.isEmpty,
           let storedOption = DefaultModelPreferences.pinnedOption(id: optionID, in: modelOptions) {
            return storedOption
        }
        return ModelReasoningGridCatalog.preferredDefaultOption(
            runtimeProvider: runtime.rawValue,
            options: modelOptions
        )
    }

    private var selectedModelOption: CodexAppServerModelOption? {
        resolvedOption(for: modelOptionID)
    }

    private func efforts(for optionID: String) -> [CodexAppServerReasoningEffort] {
        guard let option = resolvedOption(for: optionID) else {
            return []
        }
        let layout = ModelReasoningGridCatalog.layout(
            runtimeProvider: runtime.rawValue,
            options: modelOptions
        )
        return ModelReasoningGridCatalog.visibleEfforts(for: option, layout: layout)
    }

    private var availableEfforts: [CodexAppServerReasoningEffort] {
        efforts(for: modelOptionID)
    }

    private var modelSelectionBinding: Binding<String> {
        Binding(
            get: {
                if let pinned = DefaultModelPreferences.pinnedOption(id: modelOptionID, in: modelOptions) {
                    return pinned.id
                }
                if runtime == .codex, DefaultModelDisplay.resolvedDefaultOption(for: .codex, allOptions: allOptions) == nil {
                    return modelOptionID
                }
                return ""
            },
            set: { newValue in
                let nextEfforts = efforts(for: newValue)
                modelOptionID = newValue
                // 直接基于 newValue 计算目标模型的可见档位，避免 @AppStorage 值语义快照读取旧档位。
                if let storedEffort = CodexAppServerReasoningEffort(rawValue: reasoningEffortRawValue),
                   !nextEfforts.contains(storedEffort) {
                    reasoningEffortRawValue = ""
                }
            }
        )
    }

    private var reasoningEffortChoiceBinding: Binding<CodexAppServerReasoningEffort> {
        Binding(
            get: {
                CodexAppServerReasoningEffort(rawValue: reasoningEffortSelectionBinding.wrappedValue)
                    ?? availableEfforts.first
                    ?? .medium
            },
            set: { reasoningEffortSelectionBinding.wrappedValue = $0.rawValue }
        )
    }

    private var reasoningEffortSelectionBinding: Binding<String> {
        Binding(
            get: {
                if let storedEffort = CodexAppServerReasoningEffort(rawValue: reasoningEffortRawValue),
                   availableEfforts.contains(storedEffort) {
                    return storedEffort.rawValue
                }
                let layout = ModelReasoningGridCatalog.layout(
                    runtimeProvider: runtime.rawValue,
                    options: modelOptions
                )
                return ModelReasoningGridCatalog.preferredDefaultEffort(
                    runtimeProvider: runtime.rawValue,
                    option: selectedModelOption,
                    layout: layout
                )?.rawValue ?? availableEfforts.first?.rawValue ?? ""
            },
            set: { reasoningEffortRawValue = $0 }
        )
    }
}

/// 分组头右侧轻量模型目录刷新钮：半高弹窗内提供不与下滑手势冲突的 44×44 点击入口，
/// 避免占据导航栏右上角与原生关闭钮争位。
private struct DefaultModelCatalogRefreshButton: View {
    let isRefreshing: Bool
    let tokens: ThemeTokens
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tokens.secondaryText)
                }
            }
            .frame(width: 44, height: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -12)
        .disabled(isRefreshing)
        .accessibilityLabel(L10n.text("ui.refresh_model_list"))
        .accessibilityIdentifier("settings.defaultModels.catalogRefresh")
    }
}

private extension DefaultModelRuntime {
    var settingsTitle: String {
        switch self {
        case .codex:
            return "Codex"
        case .claude:
            return "Claude Code"
        case .agy:
            return "Antigravity"
        case .deepseek:
            return "DeepSeek"
        }
    }

    var brandMark: RuntimeBrandMark {
        switch self {
        case .codex:
            return .openAI
        case .claude:
            return .claude
        case .agy:
            return .antigravity
        case .deepseek:
            return .deepSeek
        }
    }
}
