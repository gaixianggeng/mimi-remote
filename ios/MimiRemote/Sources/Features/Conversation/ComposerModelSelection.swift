import Foundation
import SwiftUI

// 模型目录过滤、默认值选择和会话 runtime 锁定集中在这里，避免 ComposerView
// 同时承担视图布局与模型策略。成员保持 module-internal，供 ComposerView 跨文件扩展协作。
extension ComposerView {
    /// 目标模式只对通道声明了 thread/goal/* 的 Runtime 开放；规划模式不受影响（#791）。
    var supportsGoalMode: Bool {
        sessionStore.supportsThreadGoals(runtimeProvider: composerRuntimeProvider)
    }

    func preparedTurnOptionsForSubmit() -> CodexAppServerTurnOptions {
        var options = developerModeEnabled
            ? composerState.turnOptions
            : composerState.turnOptions.sanitizedForStandardComposer()
        // 普通发送也显式退出 Plan Mode，不能依赖 nil/absent。
        options.collaborationMode = composerState.isPlanModeSelected ? .plan : .default
        if options.modelSelectionPolicy == .inheritHarnessSession {
            // 目录投影只用于展示。即使电脑端刚换过模型，发送也不应写回旧投影。
            options.inheritHarnessSessionModel(nil)
            return options
        }
        options.modelSelectionPolicy = developerModeEnabled ? .allowUnlisted : .catalogOnly
        if developerModeEnabled,
           let effort = options.reasoningEffort,
           !supportsReasoningEffort(effort, modelID: options.model ?? effectiveModelID) {
            // 提交边界再兜底，避免目录刷新与发送之间的竞态把非法组合发给 runtime。
            options.reasoningEffort = nil
        } else if !developerModeEnabled {
            normalizeModelControlsForStandardComposer(&options)
        }
        normalizeCatalogCapabilitiesForSubmit(
            &options,
            allowsUnlistedCodexTier: developerModeEnabled
        )
        return options
    }

    func synchronizeAuthoritativeCollaborationMode() {
        guard activeComposerDraftScope == currentComposerDraftScope,
              case .session(let sessionID) = activeComposerDraftScope,
              RuntimeFeatureSupport.supportsPlanning(for: composerRuntimeProvider),
              let authoritativeMode = sessionStore.activeCollaborationMode(for: sessionID),
              let mode = ComposerCollaborationModeSync.resolvedSendMode(
                  authoritativeMode: authoritativeMode,
                  currentMode: composerState.sendMode,
                  userChoiceRevision: sendModeChoiceRevision,
                  baselineRevision: collaborationModeSyncBaselineRevision
              )
        else {
            return
        }
        guard sessionStore.composerSendModeCache.shouldApplyAuthoritativeMode(
            authoritativeMode,
            for: activeComposerDraftScope
        ) else { return }
        // 被动同步只更新当前 Composer 与本地重建缓存；不会触发 runtime settings 写入。
        composerState.setSendMode(mode)
        persistComposerSendMode(mode, for: activeComposerDraftScope)
    }

    var currentAuthoritativeCollaborationMode: CodexAppServerTurnOptions.CollaborationMode? {
        guard case .session(let sessionID) = currentComposerDraftScope else { return nil }
        return sessionStore.activeCollaborationMode(for: sessionID)
    }

    func suppressSubmittedCollaborationMode(
        _ submittedMode: CodexAppServerTurnOptions.CollaborationMode?,
        for scope: ComposerDraftScopeKey
    ) {
        guard case .session(let sessionID) = scope else { return }
        sessionStore.composerSendModeCache.suppressAuthoritativeMode(
            ComposerCollaborationModeSync.authoritativeModeToSuppressAfterSubmit(
                submittedMode: submittedMode,
                cachedAuthoritativeMode: sessionStore.activeCollaborationMode(for: sessionID)
            ),
            for: scope
        )
    }

    var unavailableModelControl: some View {
        Menu {
            Section {
                Button(action: {}) {
                    Label(L10n.text("ui.model"), systemImage: "cpu")
                }
                .disabled(true)

                Text(ComposerTurnSettingsPolicy.unavailableMenuNotice)
            }
        } label: {
            composerToolbarControlLabel(
                title: nil,
                systemImage: "cpu",
                trailingSystemImage: "lock.fill",
                accessibilityLabel: L10n.text("ui.model")
            )
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.model"))
        .accessibilityValue(ComposerTurnSettingsPolicy.unavailableMenuNotice)
        .accessibilityIdentifier("composer.model.unavailable")
        .help(ComposerTurnSettingsPolicy.unavailableMenuNotice)
    }

    @ViewBuilder
    var modelPickerControl: some View {
        modelPickerControl(showsTitle: true, usesCompactTitle: false)
    }

    @ViewBuilder
    func modelPickerControl(showsTitle: Bool, usesCompactTitle: Bool = false) -> some View {
        let visibleTitle = usesCompactTitle ? compactModelPickerTitle : modelPickerTriggerTitle
        Button {
            showsModelGridPicker.toggle()
        } label: {
            composerToolbarControlLabel(
                // iPhone 用短标签外显模型与推理档位；完整名称仍通过 accessibilityValue 提供。
                title: showsTitle ? visibleTitle : nil,
                // 窄档短标签不带图标；名称放不下时至少保留图标（#835）。
                systemImage: usesCompactTitle && showsTitle ? nil : "cpu",
                trailingSystemImage: ConversationLayout.compactComposerShowsFastModeIndicator(
                    usesCompactMetrics: usesCompactComposerMetrics,
                    isFastModeSelected: hasAcceleratedServiceTierSelected
                ) ? "bolt.fill" : nil,
                titleMaxWidth: ConversationLayout.composerModelTitleMaxWidth(
                    tier: composerTier,
                    availableWidth: availableWidth,
                    showsInlineDelivery: compactToolbarShowsInlineDeliveryControl
                ),
                usesCondensedTitle: usesCompactTitle,
                accessibilityLabel: L10n.text("ui.switch_model_and_inference_strength")
            )
            .contentTransition(.opacity)
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.switch_model_and_inference_strength"))
        .accessibilityValue(modelShortcutAccessibilityValue(for: modelPickerTriggerTitle))
        .accessibilityHint(L10n.text("ui.select_the_model_to_use_in_the_next"))
        .accessibilityIdentifier("composer.model")
        #if DEBUG
        .modifier(ComposerModelEntryTriggerRegistration(action: { showsModelGridPicker.toggle() }))
        #endif
        .popover(isPresented: $showsModelGridPicker, arrowEdge: .bottom) {
            modelGridPickerPopoverContent
        }
    }

    /// iPhone 展开输入卡内、文字输入区上方的小药丸模型选择器；点开后以半屏 Sheet 展示。
    /// 与顶部内嵌状态胶囊共用 28pt 视觉高度与轻透色板，同排并列时不出现高低差或实色灰块。
    func phoneModelPillControl(tokens: ThemeTokens) -> some View {
        let pillShape = Capsule(style: .continuous)
        let increasedContrast = colorSchemeContrast == .increased
        return Button {
            showsModelGridPicker.toggle()
        } label: {
            HStack(spacing: 5) {
                Text(modelPickerTriggerTitle)
                    .font(themeStore.uiFont(.caption, weight: .semibold))
                    .foregroundStyle(tokens.primaryText.opacity(0.86))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if hasAcceleratedServiceTierSelected {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tokens.accent)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tokens.secondaryText)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .frame(minHeight: 28)
            .background(
                ComposerEmbeddedPillPalette.fill(
                    tokens: tokens,
                    reduceTransparency: reduceTransparency,
                    increasedContrast: increasedContrast
                ),
                in: pillShape
            )
            .overlay {
                pillShape.strokeBorder(
                    ComposerEmbeddedPillPalette.border(
                        tokens: tokens,
                        reduceTransparency: reduceTransparency,
                        increasedContrast: increasedContrast
                    ),
                    lineWidth: 0.5
                )
            }
            .contentShape(pillShape)
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.switch_model_and_inference_strength"))
        .accessibilityValue(modelShortcutAccessibilityValue(for: modelPickerTriggerTitle))
        .accessibilityHint(L10n.text("ui.select_the_model_to_use_in_the_next"))
        .accessibilityIdentifier("composer.model")
        #if DEBUG
        .modifier(ComposerModelEntryTriggerRegistration(action: { showsModelGridPicker.toggle() }))
        #endif
        .popover(isPresented: $showsModelGridPicker, arrowEdge: .bottom) {
            modelGridPickerPopoverContent
        }
    }

    func unavailablePhoneModelPill(tokens: ThemeTokens) -> some View {
        let pillShape = Capsule(style: .continuous)
        let increasedContrast = colorSchemeContrast == .increased
        return Menu {
            Section {
                Button(action: {}) {
                    Label(L10n.text("ui.model"), systemImage: "cpu")
                }
                .disabled(true)

                Text(ComposerTurnSettingsPolicy.unavailableMenuNotice)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "cpu")
                    .font(.system(size: 11, weight: .medium))
                Image(systemName: "lock.fill")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(tokens.secondaryText)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .frame(minHeight: 28)
            .background(
                ComposerEmbeddedPillPalette.fill(
                    tokens: tokens,
                    reduceTransparency: reduceTransparency,
                    increasedContrast: increasedContrast
                ),
                in: pillShape
            )
            .overlay {
                pillShape.strokeBorder(
                    ComposerEmbeddedPillPalette.border(
                        tokens: tokens,
                        reduceTransparency: reduceTransparency,
                        increasedContrast: increasedContrast
                    ),
                    lineWidth: 0.5
                )
            }
            .contentShape(pillShape)
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.model"))
        .accessibilityValue(ComposerTurnSettingsPolicy.unavailableMenuNotice)
        .accessibilityIdentifier("composer.model.unavailable")
        .help(ComposerTurnSettingsPolicy.unavailableMenuNotice)
    }

    /// 会话输入卡、待发送预览、模型九宫格和「+」面板请求同一套悬浮玻璃。
    /// iPhone 与 iPad、窄档与宽档都不在这里分叉；经典模式、降低透明度、增强对比度
    /// 和 iOS 26 以下的回退由 `ComposerCardResolvedSurface` 统一决定。
    var composerUsesFloatingGlassSurface: Bool {
        true
    }

    private var modelGridPickerPopoverContent: some View {
        ModelReasoningGridPopoverHost(
            options: modelOptionsForMenu,
            layout: modelReasoningGridLayout,
            selection: selectedModelGridSelection,
            selectedModelID: composerState.turnOptions.model,
            isRefreshing: sessionStore.isRefreshingAppServerModels,
            selectedServiceTier: composerState.turnOptions.serviceTier,
            presentingHorizontalSizeClass: horizontalSizeClass,
            usesFloatingGlass: composerUsesFloatingGlassSurface,
            onSelectModel: { option, effort in
                selectModel(option, effort: effort)
            },
            onSelectDefaultModel: { option, effort in
                selectDefaultModel(option, effort: effort)
            },
            onServiceTierChange: { serviceTier in
                composerState.updateTurnOptions {
                    $0.serviceTier = serviceTier
                }
            },
            onRefresh: {
                Task { await refreshModelOptionsForComposerRuntime(force: true) }
            },
            onAppearEnsureCatalog: {
                await ensureModelOptionsForComposerRuntime()
            }
        )
        .environmentObject(themeStore)
        .environment(\.themeInterfaceStyle, themeStore.interfaceStyle)
    }

    /// 聚合刷新之后按当前会话的 Runtime 补齐目录：次要通道这次没进聚合目录（#778），或启动时
    /// 那次刷新赶在连接就绪前失败（#1000），菜单都不能停在内置兜底、等手动刷新才换成真实目录。
    func refreshModelOptionsForComposerRuntime(force: Bool = false) async {
        await sessionStore.refreshPickerModelCatalog(runtimeProviders: [composerRuntimeProvider], force: force)
    }

    func ensureModelOptionsForComposerRuntime() async {
        await sessionStore.refetchMissingModelCatalogs(runtimeProviders: [composerRuntimeProvider])
    }

    var modelPickerPresentationDetents: Set<PresentationDetent> {
        ModelReasoningGridPresentationChrome.presentationDetents(
            layout: modelReasoningGridLayout,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
    }

    var effectiveModelID: String? {
        if composerState.turnOptions.modelSelectionPolicy == .inheritHarnessSession {
            return composerState.turnOptions.model
        }
        return ModelReasoningGridCatalog.effectiveModelID(
            selectedModelID: composerState.turnOptions.model,
            options: modelOptionsForMenu
        )
    }

    var modelReasoningGridLayout: ModelReasoningGridLayout {
        ModelReasoningGridCatalog.layout(
            runtimeProvider: selectedSessionRuntimeProviderForModelMenu,
            options: modelOptionsForMenu
        )
    }

    var selectedModelOption: CodexAppServerModelOption? {
        modelOption(matching: effectiveModelID)
    }

    var effectiveServiceTier: CodexAppServerModelServiceTier? {
        ModelReasoningGridCatalog.effectiveServiceTier(
            selectedServiceTier: composerState.turnOptions.serviceTier,
            option: selectedModelOption,
            kind: modelReasoningGridLayout.kind
        )
    }

    var hasAcceleratedServiceTierSelected: Bool {
        ModelReasoningGridCatalog.isAcceleratedServiceTier(effectiveServiceTier)
    }

    func modelShortcutAccessibilityValue(for title: String) -> String {
        effectiveServiceTier.map { "\(title) · \($0.name)" } ?? title
    }

    var selectedModelGridSelection: ModelReasoningGridSelection? {
        ModelReasoningGridSelection.current(
            options: composerState.turnOptions,
            catalog: modelOptionsForMenu,
            layout: modelReasoningGridLayout
        )
    }

    var modelPickerTriggerTitle: String {
        if composerState.turnOptions.modelSelectionPolicy == .inheritHarnessSession {
            guard let effort = composerState.turnOptions.reasoningEffort else { return selectedModelSummaryTitle }
            return ModelReasoningGridCatalog.triggerTitle(
                modelTitle: selectedModelSummaryTitle, effort: effort, kind: .deepSeek
            )
        }
        guard let selectedModel = effectiveModelID,
              let selectedEffort = developerModeEnabled
                  ? composerState.turnOptions.reasoningEffort
                  : selectedModelGridSelection?.effort,
              let title = ModelReasoningGridCatalog.triggerTitle(
                  for: selectedModel,
                  effort: selectedEffort,
                  layout: modelReasoningGridLayout
              )
        else {
            return selectedModelSummaryTitle
        }
        return title
    }

    var compactModelPickerTitle: String {
        if composerState.turnOptions.modelSelectionPolicy == .inheritHarnessSession {
            return selectedModelSummaryTitle
        }
        guard let selectedModel = effectiveModelID,
              let selectedEffort = developerModeEnabled
                  ? composerState.turnOptions.reasoningEffort
                  : selectedModelGridSelection?.effort,
              let title = ModelReasoningGridCatalog.compactTriggerTitle(
                  for: selectedModel,
                  effort: selectedEffort,
                  layout: modelReasoningGridLayout
              )
        else {
            return selectedModelSummaryTitle
        }
        return title
    }

    func selectModel(
        _ option: CodexAppServerModelOption,
        effort: CodexAppServerReasoningEffort?
    ) {
        composerState.updateTurnOptions { options in
            ModelReasoningGridCatalog.applySelection(
                option: option,
                effort: effort,
                preservesServerDefault: false,
                fallbackRuntimeProvider: payloadRuntimeProviderForSelectedSessionLock(),
                to: &options
            )
        }
    }

    func selectDefaultModel(
        _ option: CodexAppServerModelOption,
        effort: CodexAppServerReasoningEffort?
    ) {
        composerState.updateTurnOptions { options in
            // Default Model 只借用服务端默认模型的强度菜单，协议层继续提交 model = nil。
            ModelReasoningGridCatalog.applySelection(
                option: option,
                effort: effort,
                preservesServerDefault: true,
                fallbackRuntimeProvider: payloadRuntimeProviderForSelectedSessionLock(),
                to: &options
            )
        }
    }

    var modelOptionsForMenu: [CodexAppServerModelOption] {
        let source = sessionStore.appServerModelOptions.isEmpty
            ? CodexAppServerModelOption.builtInFallback
            : sessionStore.appServerModelOptions
        let options = source.filter { !$0.hidden }
        guard let runtimeProvider = selectedSessionRuntimeProviderForModelMenu else {
            return options
        }
        let scoped = options.filter { option in
            normalizedRuntimeProvider(option.runtimeProvider) == runtimeProvider
        }
        if scoped.isEmpty, runtimeProvider == "claude" {
            return CodexAppServerModelOption.builtInClaudeFallback
        }
        if scoped.isEmpty, runtimeProvider == "codex" {
            return CodexAppServerModelOption.builtInFallback
        }
        return scoped
    }

    var isUsingBuiltInModelFallback: Bool {
        sessionStore.appServerModelOptions.isEmpty
    }

    var selectedModelSummaryTitle: String {
        guard let model = composerState.turnOptions.model?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !model.isEmpty
        else {
            return defaultModelSummaryTitle
        }
        if let option = modelOptionsForMenu.first(where: { item in
            item.model == model
                && item.runtimeProvider == composerState.turnOptions.runtimeProvider
                && (composerState.turnOptions.modelProvider == nil
                    || item.provider == composerState.turnOptions.modelProvider)
        }) {
            return developerModeEnabled ? option.menuTitle : option.title
        }
        if developerModeEnabled,
           let provider = composerState.turnOptions.modelProvider?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !provider.isEmpty {
            return "\(model) · \(provider)"
        }
        return model
    }

    var defaultModelSummaryTitle: String {
        if composerState.turnOptions.modelSelectionPolicy == .inheritHarnessSession {
            return L10n.text("ui.default_model")
        }
        guard let option = modelOptionsForMenu.first(where: \.isDefault)
            ?? modelOptionsForMenu.first
        else {
            return L10n.text("ui.default_model")
        }
        return developerModeEnabled ? option.menuTitle : option.title
    }

    var selectedSessionRuntimeProviderForModelMenu: String? {
        guard let session = sessionStore.selectedSession else {
            return nil
        }
        // 新建页已经选择了 runtime；本地草稿的 nil 是 Codex 的协议简写，不表示
        // 可以再由模型菜单切换到 Claude。
        if session.source == "local", session.runtimeProvider == nil {
            return "codex"
        }
        return normalizedRuntimeProvider(session.runtimeProvider ?? session.source)
    }

    func clampModelSelectionToSelectedSessionRuntime() {
        composerState.updateTurnOptions { ComposerModelSelectionCompatibility.apply(to: &$0) }
        guard let runtimeProvider = selectedSessionRuntimeProviderForModelMenu else {
            return
        }
        let runtimeChanged =
            normalizedRuntimeProvider(composerState.turnOptions.runtimeProvider) != runtimeProvider
        if !runtimeChanged, composerState.turnOptions.modelSelectionPolicy == .inheritHarnessSession {
            // 会话投影可能比模型目录先到，也可能指向未列出的模型。
            composerState.updateTurnOptions {
                $0.inheritHarnessSessionModel(sessionStore.selectedSession?.harnessModelSelection)
            }
            return
        }
        let explicitModelID = composerState.turnOptions.model?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .appServerNilIfEmpty
        let unsupportedModel = !developerModeEnabled
            && !isUsingBuiltInModelFallback
            && explicitModelID != nil
            && modelOption(matching: explicitModelID) == nil
        let normalizedEffort: CodexAppServerReasoningEffort?
        if developerModeEnabled {
            normalizedEffort = composerState.turnOptions.reasoningEffort.flatMap { effort in
                supportsReasoningEffort(effort, modelID: effectiveModelID) ? effort : nil
            }
        } else {
            let option = modelOption(matching: effectiveModelID)
            normalizedEffort = ModelReasoningGridCatalog.normalizedVisibleEffort(
                option: option,
                current: composerState.turnOptions.reasoningEffort,
                layout: modelReasoningGridLayout
            )
        }
        let unsupportedEffort = composerState.turnOptions.reasoningEffort != normalizedEffort
        let selectedOption = modelOption(matching: effectiveModelID)
        let normalizedServiceTier = ModelReasoningGridCatalog.normalizedServiceTier(
            composerState.turnOptions.serviceTier,
            option: selectedOption,
            kind: modelReasoningGridLayout.kind,
            allowsUnlistedCodexTier: developerModeEnabled
        )
        let unsupportedServiceTier = composerState.turnOptions.serviceTier != normalizedServiceTier
        let unsupportedPersonality = selectedOption?.supportsPersonality == false
            && composerState.turnOptions.personality != nil

        guard runtimeChanged || unsupportedModel || unsupportedEffort
            || unsupportedServiceTier || unsupportedPersonality
        else {
            return
        }
        composerState.updateTurnOptions { options in
            if runtimeChanged || unsupportedModel {
                // 切换 runtime 或目录刷新淘汰旧模型时，使用设置里的对应默认值；
                // 没有自定义设置时使用目录默认项，目录不可用才使用内置稳定 alias。
                applyPreferredDefaultModel(runtimeProvider: runtimeProvider, to: &options)
            } else if unsupportedEffort {
                options.reasoningEffort = normalizedEffort
            }
            let resultingOption = modelOption(matching: ModelReasoningGridCatalog.effectiveModelID(
                selectedModelID: options.model,
                options: modelOptionsForMenu
            ))
            options.serviceTier = ModelReasoningGridCatalog.normalizedServiceTier(
                options.serviceTier,
                option: resultingOption,
                kind: modelReasoningGridLayout.kind,
                allowsUnlistedCodexTier: developerModeEnabled
            )
            if resultingOption?.supportsPersonality == false {
                options.personality = nil
            }
        }
    }

    func applyPreferredDefaultModel(
        runtimeProvider: String,
        to options: inout CodexAppServerTurnOptions
    ) {
        DefaultModelPreferences.applyDefault(
            for: runtimeProvider,
            allOptions: modelOptionsForMenu,
            session: sessionStore.selectedSession,
            to: &options
        )
    }

    func supportsReasoningEffort(
        _ effort: CodexAppServerReasoningEffort,
        modelID: String?
    ) -> Bool {
        let option = modelOption(matching: modelID)
        guard let option else {
            // 未知/自定义模型继续走开发者模式原有能力，不能因本地目录不认识就擅自降级。
            return true
        }
        return ModelReasoningGridCatalog.supports(
            effort,
            option: option,
            kind: modelReasoningGridLayout.kind
        )
    }

    func normalizeModelControlsForStandardComposer(
        _ options: inout CodexAppServerTurnOptions
    ) {
        guard options.modelSelectionPolicy != .inheritHarnessSession else { return }
        ComposerModelSelectionCompatibility.apply(to: &options)
        let modelID = ModelReasoningGridCatalog.effectiveModelID(
            selectedModelID: options.model,
            options: modelOptionsForMenu
        )
        let option = modelOption(matching: modelID)
        options.reasoningEffort = ModelReasoningGridCatalog.normalizedVisibleEffort(
            option: option,
            current: options.reasoningEffort,
            layout: modelReasoningGridLayout
        )
        options.serviceTier = ModelReasoningGridCatalog.normalizedServiceTier(
            options.serviceTier,
            option: option,
            kind: modelReasoningGridLayout.kind
        )
        if option?.supportsPersonality == false {
            options.personality = nil
        }
    }

    func normalizeCatalogCapabilitiesForSubmit(
        _ options: inout CodexAppServerTurnOptions,
        allowsUnlistedCodexTier: Bool = false
    ) {
        let modelID = ModelReasoningGridCatalog.effectiveModelID(
            selectedModelID: options.model,
            options: modelOptionsForMenu
        )
        if modelReasoningGridLayout.kind != .codex {
            options.serviceTier = nil
        }
        guard let option = modelOption(matching: modelID) else {
            // 开发者模式允许目录外 API key 模型；Codex 没有能力证据时保留显式参数。
            return
        }
        options.serviceTier = ModelReasoningGridCatalog.normalizedServiceTier(
            options.serviceTier,
            option: option,
            kind: modelReasoningGridLayout.kind,
            runtimeProvider: options.runtimeProvider,
            allowsUnlistedCodexTier: allowsUnlistedCodexTier
        )
        if option.supportsPersonality == false {
            options.personality = nil
        }
    }

    func modelOption(matching modelID: String?) -> CodexAppServerModelOption? {
        guard let modelID else { return nil }
        let options = composerState.turnOptions
        if RuntimeFeatureSupport.isDeepSeek(options.runtimeProvider), let provider = options.modelProvider {
            return modelOptionsForMenu.first {
                $0.model.caseInsensitiveCompare(modelID) == .orderedSame && $0.provider == provider
            }
        }
        return modelOptionsForMenu.first {
            $0.model.caseInsensitiveCompare(modelID) == .orderedSame
        } ?? modelReasoningGridLayout.model(matching: modelID)
    }

    func payloadRuntimeProviderForSelectedSessionLock() -> String? {
        guard let runtimeProvider = selectedSessionRuntimeProviderForModelMenu else {
            return nil
        }
        return runtimeProvider == "codex" ? nil : runtimeProvider
    }

    func normalizedRuntimeProvider(_ rawValue: String?) -> String {
        CodexAppServerSessionRuntime.normalizedRuntimeProvider(rawValue)
    }
}

struct ModelReasoningGridSelection: Equatable {
    let modelID: String
    let effort: CodexAppServerReasoningEffort?
    var provider: String? = nil

    func matches(_ option: CodexAppServerModelOption) -> Bool {
        option.model.caseInsensitiveCompare(modelID) == .orderedSame
            && (!RuntimeFeatureSupport.isDeepSeek(option.runtimeProvider) || option.provider == provider)
    }
}

extension ModelReasoningGridSelection {
    init(option: CodexAppServerModelOption, effort: CodexAppServerReasoningEffort?) {
        self.init(modelID: option.model, effort: effort,
                  provider: RuntimeFeatureSupport.isDeepSeek(option.runtimeProvider) ? option.provider : nil)
    }

    static func current(
        options: CodexAppServerTurnOptions,
        catalog: [CodexAppServerModelOption],
        layout: ModelReasoningGridLayout
    ) -> Self? {
        if options.modelSelectionPolicy == .inheritHarnessSession {
            // 会话投影的 provider 和 model 一起标识路由；缺项时面板没有选中项。
            guard let model = options.model, let provider = options.modelProvider else { return nil }
            let projected = Self(modelID: model, effort: options.reasoningEffort, provider: provider)
            return catalog.first(where: projected.matches).map { Self(option: $0, effort: projected.effort) }
        }
        let modelID = ModelReasoningGridCatalog.effectiveModelID(selectedModelID: options.model, options: catalog)
        let option = catalog.first {
            $0.model.caseInsensitiveCompare(modelID ?? "") == .orderedSame
                && (layout.kind != .deepSeek || options.modelProvider == nil || $0.provider == options.modelProvider)
        } ?? layout.model(matching: modelID) ?? layout.models.first(where: \.isDefault) ?? layout.models.first
        guard let option else { return nil }
        return Self(option: option, effort: ModelReasoningGridCatalog.normalizedVisibleEffort(
            option: option, current: options.reasoningEffort, layout: layout
        ))
    }
}

/// 模型切换面板的展示容器：按呈现时的尺寸档位和当前输入卡形态，分别为紧凑 Sheet 和常规 iPad Popover
/// 配置共享表面与背景承载路径，避免常规 Popover 清除自身底色后依赖宿主决定材质。
struct ModelReasoningGridPopoverHost: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.themeInterfaceStyle) private var interfaceStyle

    let options: [CodexAppServerModelOption]
    let layout: ModelReasoningGridLayout
    let selection: ModelReasoningGridSelection?
    let selectedModelID: String?
    let isRefreshing: Bool
    let selectedServiceTier: String?
    let presentingHorizontalSizeClass: UserInterfaceSizeClass?
    let usesFloatingGlass: Bool
    let onSelectModel: (CodexAppServerModelOption, CodexAppServerReasoningEffort?) -> Void
    let onSelectDefaultModel: (CodexAppServerModelOption, CodexAppServerReasoningEffort?) -> Void
    let onServiceTierChange: (String?) -> Void
    let onRefresh: () -> Void
    let onAppearEnsureCatalog: () async -> Void

    private var presentationContainer: ModelReasoningGridPresentationContainer {
        ModelReasoningGridPresentationContainer.resolve(
            horizontalSizeClass: presentingHorizontalSizeClass,
            verticalSizeClass: verticalSizeClass,
            usesFloatingGlass: usesFloatingGlass,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
    }

    private var surfaceMode: ModelReasoningGridSurfaceMode {
        .presentation(
            container: presentationContainer,
            usesFloatingGlass: usesFloatingGlass
        )
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let increasedContrast = colorSchemeContrast == .increased
        let policy = ModelReasoningGridPresentationChrome.resolvePolicy(
            surfaceMode: surfaceMode,
            interfaceStyle: interfaceStyle,
            reduceTransparency: reduceTransparency,
            increasedContrast: increasedContrast
        )
        let usesCompactPopover = presentationContainer == .compactPopover
        let picker = ModelReasoningGridPicker(
            options: options,
            layout: layout,
            selection: selection,
            selectedModelID: selectedModelID,
            isRefreshing: isRefreshing,
            selectedServiceTier: selectedServiceTier,
            surfaceMode: surfaceMode,
            onSelectModel: onSelectModel,
            onSelectDefaultModel: onSelectDefaultModel,
            onServiceTierChange: onServiceTierChange,
            onRefresh: onRefresh
        )
        // 两个打开入口（按钮与布局交接）都经过这里；目录缺当前 Runtime 时打开即补齐。
        .task { await onAppearEnsureCatalog() }
        .presentationCompactAdaptation(
            horizontal: usesCompactPopover ? .popover : .sheet,
            vertical: .sheet
        )
        // compact popover 退化为 sheet（横屏、辅助功能大字号或 iPad 分屏）时，
        // 标准字号贴合实际模型行数，辅助功能大字号使用 large detent 避免裁切。
        .presentationDetents(
            ModelReasoningGridPresentationChrome.presentationDetents(
                layout: layout,
                isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
            )
        )
        .presentationDragIndicator(usesCompactPopover ? .hidden : .visible)

        picker.modifier(
            ComposerPopupPresentationBackgroundModifier(
                resolvedSurface: policy.surfaceStyle.composerCardSurface,
                tokens: tokens,
                colorScheme: colorScheme,
                cornerRadius: policy.surfaceStyle == .liquidGlass && !presentationContainer.isSheet
                    ? nil
                    : policy.cornerRadius
            )
        )
    }
}

#if DEBUG
/// 仅用于 Debug 测试中直接驱动真实 `ComposerView` 内的 `composer.model` 按钮，
/// 避免单元测试无 VoiceOver 时无法定位 SwiftUI Button 节点而退回到假按钮。
@MainActor
final class ComposerModelEntryTriggerBridge {
    private(set) var triggerFrameInGlobal: CGRect = .zero
    private var toggleAction: (() -> Void)?

    var isRegistered: Bool {
        toggleAction != nil && triggerFrameInGlobal.width > 0 && triggerFrameInGlobal.height > 0
    }

    func register(frame: CGRect, action: @escaping () -> Void) {
        triggerFrameInGlobal = frame
        toggleAction = action
    }

    func activate() -> Bool {
        guard let toggleAction else { return false }
        toggleAction()
        return true
    }
}

private struct ComposerModelEntryTriggerBridgeKey: EnvironmentKey {
    static let defaultValue: ComposerModelEntryTriggerBridge? = nil
}

private struct ComposerAddContentEntryTriggerBridgeKey: EnvironmentKey {
    static let defaultValue: ComposerModelEntryTriggerBridge? = nil
}

extension EnvironmentValues {
    var composerModelEntryTriggerBridge: ComposerModelEntryTriggerBridge? {
        get { self[ComposerModelEntryTriggerBridgeKey.self] }
        set { self[ComposerModelEntryTriggerBridgeKey.self] = newValue }
    }

    var composerAddContentEntryTriggerBridge: ComposerModelEntryTriggerBridge? {
        get { self[ComposerAddContentEntryTriggerBridgeKey.self] }
        set { self[ComposerAddContentEntryTriggerBridgeKey.self] = newValue }
    }
}

struct ComposerAddContentEntryTriggerRegistration: ViewModifier {
    @Environment(\.composerAddContentEntryTriggerBridge) private var bridge
    let action: () -> Void

    func body(content: Content) -> some View {
        if let bridge {
            content.onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                bridge.register(frame: frame, action: action)
            }
        } else {
            content
        }
    }
}

private struct ComposerModelEntryTriggerRegistration: ViewModifier {
    @Environment(\.composerModelEntryTriggerBridge) private var bridge
    let action: () -> Void

    func body(content: Content) -> some View {
        if let bridge {
            content.onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                bridge.register(frame: frame, action: action)
            }
        } else {
            content
        }
    }
}
#endif
