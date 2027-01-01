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
        options.modelSelectionPolicy = developerModeEnabled ? .allowUnlisted : .catalogOnly
        if options.prepareHarnessComposerModelForSubmit() { return options }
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
        let tokens = themeStore.tokens(for: colorScheme)
        return Menu {
            Section {
                Button(action: {}) {
                    Label(L10n.text("ui.model"), systemImage: "cpu")
                }
                .disabled(true)

                Text(ComposerTurnSettingsPolicy.unavailableMenuNotice)
            }
        } label: {
            if usesIntegratedPhoneComposer {
                phoneUnavailableModelLabel(tokens: tokens)
                    .contentShape(Rectangle())
            } else {
                ViewThatFits(in: .horizontal) {
                    Label(L10n.text("ui.model"), systemImage: "lock.fill")
                        .font(themeStore.uiFont(size: modelLabelSize, weight: .medium))
                        .fixedSize()
                    Image(systemName: "lock.fill")
                }
                .composerCapsule()
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.model"))
        .accessibilityValue(ComposerTurnSettingsPolicy.unavailableMenuNotice)
        .accessibilityIdentifier("composer.model.unavailable")
        #if DEBUG
        // 仅读取锁定入口的实际位置，不注册打开模型选择器的动作。
        .modifier(ComposerModelEntryTriggerRegistration(action: nil))
        #endif
        .help(ComposerTurnSettingsPolicy.unavailableMenuNotice)
    }

    // 手机工具栏里的 Menu 会隐藏 Label 标题却仍为其占位。显式排列锁和标题，窄宽度下再退为圆钮。
    private func phoneUnavailableModelLabel(tokens: ThemeTokens) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                Image(systemName: "lock.fill")
                    .font(themeStore.uiFont(size: 12, weight: .semibold))
                    .foregroundStyle(tokens.conversationSecondaryText)
                Text(L10n.text("ui.model"))
                    .font(themeStore.uiFont(size: modelLabelSize, weight: .medium))
                    .foregroundStyle(tokens.conversationPrimaryText)
            }
            .lineLimit(1)
            .fixedSize()
            .composerCapsule()
            .frame(minWidth: 44, minHeight: 44)

            Image(systemName: "lock.fill")
                .font(themeStore.uiFont(size: 14, weight: .medium))
                .foregroundStyle(tokens.conversationSecondaryText)
                .composerCircle()
                .frame(width: 44, height: 44)
        }
    }

    @ViewBuilder
    var modelPickerControl: some View {
        modelPickerControl(showsTitle: true, usesCompactTitle: false)
    }

    private var piModelTitle: String {
        let model = piComposerModel
        return model?.name ?? model?.id ?? L10n.text("ui.pi_model_unknown")
    }

    @inline(never)
    func phoneOptionsBox() -> AnyView {
        AnyView(presentingModelPicker(from: composerOptionsMenu))
    }

    var phoneModelMenuItem: some View {
        Button {
            showsModelGridPicker = true
        } label: {
            Label(L10n.text("ui.model"), systemImage: "cpu")
            if RuntimeFeatureSupport.isPi(composerRuntimeProvider) {
                Text(piModelTitle)
            } else {
                Text(selectedModelOption?.title ?? selectedModelSummaryTitle)
            }
        }
        .accessibilityIdentifier("composer.model")
    }

    @ViewBuilder
    func modelPickerControl(showsTitle: Bool, usesCompactTitle: Bool = false) -> some View {
        let isPi = RuntimeFeatureSupport.isPi(composerRuntimeProvider)
        let trigger = Button {
            showsModelGridPicker.toggle()
        } label: {
            if isPi && (showsTitle || usesIntegratedPhoneComposer) {
                Text(piModelTitle)
                    .font(themeStore.uiFont(size: modelLabelSize, weight: .medium))
                    .foregroundStyle(themeStore.tokens(for: colorScheme).conversationPrimaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .truncationMode(.middle)
                    .composerCapsule()
                    .frame(minWidth: 44, maxWidth: usesCompactTitle ? nil : modelCapsuleWidth, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            } else if showsTitle || usesIntegratedPhoneComposer {
                ComposerModelCapsule(
                    title: selectedModelOption?.title ?? selectedModelSummaryTitle,
                    effort: modelCapsuleEffort,
                    showsFastIndicator: hasAcceleratedServiceTierSelected
                )
                .frame(maxWidth: usesCompactTitle ? nil : modelCapsuleWidth, alignment: .leading)
                .contentTransition(.opacity)
            } else {
                Image(systemName: "cpu")
                    .font(themeStore.uiFont(size: 17, weight: .medium))
                    .foregroundStyle(themeStore.tokens(for: colorScheme).conversationPrimaryText)
                    .composerCircle()
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text(isPi ? "ui.model" : "ui.switch_model_and_inference_strength"))
        .accessibilityValue(isPi ? piModelTitle : modelShortcutAccessibilityValue(for: modelPickerTriggerTitle))
        .accessibilityHint(L10n.text(isPi ? "ui.pi_model_managed" : "ui.select_the_model_to_use_in_the_next"))
        .accessibilityIdentifier("composer.model")
        presentingModelPicker(from: trigger)
    }

    private func presentingModelPicker<Trigger: View>(from trigger: Trigger) -> some View {
        trigger
        #if DEBUG
        .modifier(ComposerModelEntryTriggerRegistration(
            action: { showsModelGridPicker.toggle() },
            enabled: composerTurnSettingsPolicy.allowsTurnSettingsEditing
        ))
        #endif
        .popover(isPresented: $showsModelGridPicker, arrowEdge: .bottom) {
            modelPickerPopover
        }
    }

    @ViewBuilder
    var modelPickerPopover: some View {
        if RuntimeFeatureSupport.isPi(composerRuntimeProvider) {
            let piModel = piComposerModel
            let piTitle = piModelTitle
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "terminal")
                    Text("Pi")
                    switch piModel?.source {
                    case .live: Text(L10n.text("ui.pi_model_live"))
                    case .history: Text(L10n.text("ui.pi_model_history"))
                    case .default: Text(L10n.text("ui.default_model"))
                    case nil: EmptyView()
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                Text(piTitle).font(.headline)
                if let piModel, piModel.provider != nil || piModel.id != piTitle {
                    Text([piModel.provider, piModel.id].compactMap { $0 }.joined(separator: "/"))
                        .font(.callout).textSelection(.enabled)
                }
                Text(L10n.text("ui.pi_model_managed"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(18)
            .frame(idealWidth: 310, maxWidth: 360, alignment: .leading)
            .presentationCompactAdaptation(dynamicTypeSize.isAccessibilitySize ? .sheet : .popover)
            .accessibilityIdentifier("composer.piModel")
        } else {
            modelGridPickerPopoverContent
        }
    }

    private var piComposerModel: PiSessionModel? {
        if let session = sessionStore.selectedSession, !session.isLocalDraft { return session.piModel }
        return PiSessionModel(draftDefault: CodexAppServerModelOption.catalogDefault(in: modelOptionsForMenu))
    }

    private var modelCapsuleWidth: CGFloat {
        ConversationLayout.composerModelTitleMaxWidth(
            tier: composerTier,
            availableWidth: availableWidth,
            showsInlineDelivery: compactToolbarShowsInlineDeliveryControl,
            fontScale: themeStore.fontScale
        ) + 20
    }

    /// 和模型矩阵使用相同的档位来源。默认模型尚未确认时不推断一个推理档位。
    private var modelCapsuleEffort: String? {
        guard effectiveModelID != nil else { return nil }
        let effort = developerModeEnabled && modelReasoningGridLayout.kind != .deepSeek
            ? composerState.turnOptions.reasoningEffort
            : selectedModelGridSelection.effort
        return effort.map { ModelReasoningGridCatalog.effortTitle($0, kind: modelReasoningGridLayout.kind) }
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
        if composerState.turnOptions.harnessComposerModelSource == .session {
            return composerState.turnOptions.model
        }
        if isUnconfirmedDefault { return nil }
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

    var selectedModelGridSelection: ModelReasoningGridSelection {
        let layout = modelReasoningGridLayout
        if composerState.turnOptions.harnessComposerModelSource == .session || isUnconfirmedDefault {
            return ModelReasoningGridSelection(
                modelID: composerState.turnOptions.model ?? "",
                effort: composerState.turnOptions.reasoningEffort,
                provider: composerState.turnOptions.modelProvider
            )
        }
        let selectedOption = modelOption(matching: effectiveModelID)
        let option = selectedOption
            ?? layout.model(matching: effectiveModelID)
            ?? layout.models.first(where: \.isDefault)
            ?? layout.models.first
        let effort = ModelReasoningGridCatalog.normalizedVisibleEffort(
            option: option,
            current: composerState.turnOptions.reasoningEffort,
            layout: layout,
            followsDefault: composerState.turnOptions.model == nil
        )
        return ModelReasoningGridSelection(
            modelID: option?.model ?? "",
            effort: effort,
            provider: layout.kind == .deepSeek ? option?.provider : nil
        )
    }

    var modelPickerTriggerTitle: String {
        if modelReasoningGridLayout.kind == .deepSeek,
           let effort = selectedModelGridSelection.effort {
            return "\(selectedModelSummaryTitle) · \(ModelReasoningGridCatalog.effortTitle(effort, kind: .deepSeek))"
        }
        guard let selectedModel = effectiveModelID,
              let selectedEffort = developerModeEnabled
                  ? composerState.turnOptions.reasoningEffort
                  : selectedModelGridSelection.effort,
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
        // 已有 Harness 和 agy 会话会接收模型回执。显式点击目录默认项后保留用户选的档位。
        if sessionStore.selectedSession?.isLocalDraft == false,
           RuntimeFeatureSupport.isDeepSeek(option.runtimeProvider) || option.runtimeProvider == "agy" {
            selectModel(option, effort: effort)
            return
        }
        composerState.updateTurnOptions { options in
            // 草稿保留跟随意图，发送前由 SessionStore 根据最新目录补齐型号。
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
        let catalog = sessionStore.appServerModelOptions
        if let runtime = selectedSessionRuntimeProviderForModelMenu {
            return DefaultModelPreferences.options(for: runtime, allOptions: catalog, session: sessionStore.selectedSession)
        }
        return catalog.isEmpty ? CodexAppServerModelOption.builtInFallback : catalog.filter { !$0.hidden }
    }

    var isMissingModelCatalog: Bool {
        !DefaultModelPreferences.hasResolvedCatalog(for: composerRuntimeProvider, in: sessionStore.appServerModelOptions)
    }

    private var isUnconfirmedDefault: Bool {
        composerState.turnOptions.model == nil && (isMissingModelCatalog || composerState.turnOptions.pendingModelOptionID != nil)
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
        if composerState.turnOptions.harnessComposerModelSource == .session { return L10n.text("ui.default_model") }
        if isUnconfirmedDefault {
            return L10n.text(composerState.turnOptions.pendingModelOptionID == nil
                ? "ui.default_model_follow_default" : "ui.default_model_unconfirmed")
        }
        guard let option = CodexAppServerModelOption.catalogDefault(in: modelOptionsForMenu) else {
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

    func restoreComposerModelSelection(for scope: ComposerDraftScopeKey) {
        if let snapshot = sessionStore.composerModelSelection(for: scope) {
            composerState.restoreModelSelectionSnapshot(snapshot)
            return
        }

        let runtimeProvider = selectedSessionRuntimeProviderForModelMenu
            ?? normalizedRuntimeProvider(composerState.turnOptions.runtimeProvider)
        composerState.updateTurnOptions { options in
            applyPreferredDefaultModel(runtimeProvider: runtimeProvider, to: &options)
            sessionStore.selectedSession?.agyModel?.synchronize(&options, previous: nil, catalog: modelOptionsForMenu)
        }
    }

    func clampModelSelectionToSelectedSessionRuntime() {
        composerState.updateTurnOptions {
            ComposerModelSelectionCompatibility.apply(to: &$0)
            DefaultModelPreferences.resolvePendingModelPin(in: &$0, allOptions: sessionStore.appServerModelOptions)
        }
        guard let runtimeProvider = selectedSessionRuntimeProviderForModelMenu else {
            return
        }
        let runtimeChanged =
            normalizedRuntimeProvider(composerState.turnOptions.runtimeProvider) != runtimeProvider
        if !runtimeChanged, composerState.turnOptions.harnessComposerModelSource == .session {
            composerState.updateTurnOptions { $0.useHarnessSessionModel(sessionStore.selectedSession?.harnessModelSelection) }
            return
        }
        // 会话投影不依赖目录。其他选择等到实际目录到达后再校验。
        if !runtimeChanged, isMissingModelCatalog { return }
        let explicitModelID = composerState.turnOptions.model?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .appServerNilIfEmpty
        // 目录刷新淘汰并不等于用户撤回了路由选择，发送时由模型校验给出提示。
        if !runtimeChanged, RuntimeFeatureSupport.isDeepSeek(runtimeProvider),
           composerState.turnOptions.harnessModelSelection != nil, modelOption(matching: explicitModelID) == nil {
            return
        }
        let unsupportedModel = !developerModeEnabled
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
                layout: modelReasoningGridLayout,
                followsDefault: composerState.turnOptions.model == nil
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
        // 默认模型统一从本机设置读取；没有保存配置时使用当前目录默认项。
        DefaultModelPreferences.applyDefault(
            for: runtimeProvider,
            allOptions: sessionStore.appServerModelOptions,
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
        guard options.harnessComposerModelSource != .session else { return }
        guard !isMissingModelCatalog else { return }
        ComposerModelSelectionCompatibility.apply(to: &options)
        let modelID = ModelReasoningGridCatalog.effectiveModelID(
            selectedModelID: options.model,
            options: modelOptionsForMenu
        )
        let option = modelOption(matching: modelID)
        options.reasoningEffort = ModelReasoningGridCatalog.normalizedVisibleEffort(
            option: option,
            current: options.reasoningEffort,
            layout: modelReasoningGridLayout,
            followsDefault: options.model == nil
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
        if RuntimeFeatureSupport.isDeepSeek(composerRuntimeProvider) {
            if composerState.turnOptions.model == nil {
                // 目录中同名模型可来自不同供应商，跟随时必须使用完整的默认项。
                return CodexAppServerModelOption.catalogDefault(in: modelOptionsForMenu)
            }
            if let provider = composerState.turnOptions.modelProvider {
                return modelOptionsForMenu.first { option in
                    option.provider == provider && option.model.caseInsensitiveCompare(modelID) == .orderedSame
                }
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

extension ModelReasoningGridSelection {
    init(option: CodexAppServerModelOption, effort: CodexAppServerReasoningEffort?) {
        self.init(modelID: option.model, effort: effort,
                  provider: RuntimeFeatureSupport.isDeepSeek(option.runtimeProvider) ? option.provider : nil)
    }

    func matches(_ option: CodexAppServerModelOption) -> Bool {
        modelID.caseInsensitiveCompare(option.model) == .orderedSame
            && (!RuntimeFeatureSupport.isDeepSeek(option.runtimeProvider) || provider == option.provider)
    }
}

/// 模型切换面板的展示容器形态：
/// - iPhone 标准字号竖屏与常规宽档保持悬浮 Popover（无全屏压暗遮罩，与输入框和「+」面板视觉统一）；
/// - 横屏、辅助功能大字号与 iPad 分屏窄档退化为 Sheet。
enum ModelReasoningGridPresentationContainer: Equatable {
    case compactSheet
    case compactPopover
    case regularPopover

    static func resolve(
        horizontalSizeClass: UserInterfaceSizeClass?,
        verticalSizeClass: UserInterfaceSizeClass?,
        usesFloatingGlass: Bool = false,
        isAccessibilitySize: Bool = false
    ) -> Self {
        if verticalSizeClass == .compact {
            return .compactSheet
        }
        if horizontalSizeClass == .compact {
            if usesFloatingGlass && !isAccessibilitySize {
                return .compactPopover
            }
            return .compactSheet
        }
        return .regularPopover
    }

    var isSheet: Bool {
        self == .compactSheet
    }
}

/// 模型切换面板的表面呈现模式。
enum ModelReasoningGridSurfaceMode: Equatable {
    /// 独立嵌入或既有快照基线使用的实色底板（`tokens.surface`）。
    case standaloneOpaque
    /// 展示态：按实际输入卡形态（悬浮玻璃或实色输入卡）与容器形态（Popover 或 Sheet）选择表面与承载路径。
    case presentation(
        container: ModelReasoningGridPresentationContainer,
        usesFloatingGlass: Bool
    )

    /// 紧凑玻璃 Popover 简写。
    static var presentationChrome: Self {
        .presentation(container: .compactPopover, usesFloatingGlass: true)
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
    let selection: ModelReasoningGridSelection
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

    private var pickerDetents: Set<PresentationDetent> {
        ModelReasoningGridPresentationChrome.presentationDetents(
            layout: layout,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
    }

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
        .presentationDetents(pickerDetents)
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

    func register(frame: CGRect, action: (() -> Void)?) {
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
    let action: (() -> Void)?
    var enabled = true

    func body(content: Content) -> some View {
        if enabled, let bridge {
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

/// 模型文字在 3× 屏幕上可能占用非整数点宽度。给候选标题向上取整，
/// 避免 ViewThatFits 在嵌套布局时因不足一个像素的差异连续退到图标。
private struct ModelTitleLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let label = subviews.first else { return .zero }
        let size = label.sizeThatFits(.unspecified)
        return CGSize(width: ceil(size.width), height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: .unspecified)
    }
}

/// 普通会话和发到电脑共用。只收缩可见文字，按钮上的读屏值和模型矩阵始终保留完整设置。
struct ComposerModelCapsule: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .subheadline) private var labelSize: CGFloat = ConversationMetrics.metadataSize

    let title: String
    var effort: String? = nil
    var showsFastIndicator = false

    static func compactName(_ title: String) -> String {
        if title.lowercased().hasPrefix("gpt-"), title.count > 4 {
            return String(title.dropFirst(4)).replacingOccurrences(of: "-", with: " ")
        }
        if title.hasPrefix("Claude "), title.count > 7 {
            return String(title.dropFirst(7))
        }
        return title
    }

    var body: some View {
        let short = Self.compactName(title)
        let compactEffort = effort == "Extra High" ? "XH" : effort
        let tokens = themeStore.tokens(for: colorScheme)
        HStack(spacing: 4) {
            ViewThatFits(in: .horizontal) {
                modelName(title, strength: effort)
                if short != title || compactEffort != effort {
                    modelName(short, strength: compactEffort)
                }
                if effort != nil {
                    modelName(short, strength: nil)
                }
                if labelSize <= 16 {
                    Text(short)
                        .font(themeStore.uiFont(size: 12, weight: .medium))
                        .tracking(-0.3)
                        .lineLimit(1)
                        .fixedSize()
                }
                Image(systemName: "cpu")
                    .font(themeStore.uiFont(size: 16, weight: .medium))
            }
            if showsFastIndicator {
                Image(systemName: "bolt.fill")
                    .font(themeStore.uiFont(size: 11, weight: .semibold))
                    .foregroundStyle(tokens.accent)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(tokens.conversationPrimaryText)
        .composerCapsule()
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func modelName(_ name: String, strength: String?) -> some View {
        let label = HStack(spacing: 4) {
            Text(name).font(themeStore.uiFont(size: labelSize, weight: .medium))
            if let strength {
                Text(strength)
                    .font(themeStore.uiFont(size: labelSize))
                    .foregroundStyle(themeStore.tokens(for: colorScheme).conversationSecondaryText)
            }
        }
        .lineLimit(1)
        // 2× 屏保留半点宽度，避免把紧邻标题的加速图标推移一个像素。
        if displayScale > 2 {
            ModelTitleLayout { label }
        } else {
            label.fixedSize()
        }
    }
}

extension AgySessionModel {
    /// 只跟随服务端默认值或上一次已确认的值，保留用户给下一轮单独选好的型号和档位。
    func synchronize(
        _ options: inout CodexAppServerTurnOptions,
        previous: AgySessionModel?,
        catalog: [CodexAppServerModelOption]
    ) {
        guard options.runtimeProvider == "agy", options.pendingModelOptionID == nil,
              options.model == nil || (previous != nil && options.model == previous?.model
                  && options.reasoningEffort == previous?.effort),
              let choice = catalog.first(where: { $0.runtimeProvider == "agy" && $0.model == model && !$0.hidden })
        else { return }
        let current = menuOption(choice)
        let confirmed = effort.flatMap { current.supportedReasoningEfforts.contains($0.rawValue) ? $0 : nil }
        ModelReasoningGridCatalog.applySelection(
            option: current, effort: confirmed, preservesServerDefault: false,
            fallbackRuntimeProvider: "agy", to: &options
        )
    }
}
