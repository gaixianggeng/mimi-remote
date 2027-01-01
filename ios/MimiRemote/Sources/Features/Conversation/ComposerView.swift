import AVFoundation
import AudioToolbox
import ImageIO
import PhotosUI
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum VoiceTranscriptionDefaults {
    // 语音识别跟随系统首选语言，避免英文系统仍以中文模型转写。
    static var languageCode: String {
        Locale.autoupdatingCurrent.language.languageCode?.identifier ?? "en"
    }
}

private struct ComposerModelObservation: Equatable {
    let menuOptions: [CodexAppServerModelOption]
    let sessionSelection: HarnessModelSelection?
    let sessionID: SessionID?
    let agyModel: AgySessionModel?
}

/// 合并观察当前草稿/会话的 Runtime 与工作目录：原地切换草稿项目或助手时，
/// 在不增加 `composerDraftObservers` 泛型层深的前提下联动刷新模型与权限档位，且不丢草稿正文。
private struct ComposerTargetObservation: Equatable {
    let runtimeProvider: String?
    let permissionCWD: String?
}

struct ComposerView: View {
    // 相关实现按职责分布在 Composer* 扩展文件中；这些成员保持 module-internal，
    // 仅用于跨文件扩展协作，不构成对外 API。
    @EnvironmentObject var sessionStore: SessionStore
    @EnvironmentObject var themeStore: ThemeStore
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.colorSchemeContrast) var colorSchemeContrast
    @Environment(\.horizontalSizeClass) var horizontalSizeClass
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency
    @Environment(\.composerLayoutHandoff) var composerLayoutHandoff
    @Environment(\.phoneConversationKeyboardVisible) var phoneKeyboardVisible
    @Environment(\.phoneConversationDetailIsActive) var isPhoneDetailActive
    @Environment(\.phoneConversationAvailableHeight) var phoneConversationAvailableHeight
    @Environment(\.padComposerEditorLimit) private var padEditorLimit
    var typography = ConversationTypography()
    @ScaledMetric(relativeTo: .subheadline) var modelLabelSize: CGFloat = ConversationMetrics.metadataSize
    @State var composerState = ComposerState()
    @State var activeComposerDraftScope = ComposerDraftScopeKey.none
    @State var composerTextExternalRevision = 0
    @StateObject var voiceInput = VoiceInputController()
    @State var photoLibraryPickerRequest: PhotoLibraryPickerRequest?
    @State var cameraAttachmentPickerRequest: CameraAttachmentPickerRequest?
    @State var cameraAttachmentAccessIssue: CameraAttachmentAccessIssue?
    @State var isRequestingCameraAuthorization = false
    @State var fileImporterPresentation = FileImporterPresentationState()
    @State var pendingAddContentAction: PendingAddContentAction?
    @State var showsAddContentPanel = false
    @State var showsSkillPicker = false
    @State var showsModelGridPicker = false
    @State var manualSkillInputRequest: ManualSkillInputRequest?
    @State var showsAdvancedOptionsSheet = false
    @State var previewingAttachment: CodexAppServerUserInput?
    @State var goalEditor: ThreadGoalEditorDraft?
    @State var presentedPendingUserInput: PendingUserInputPresentation?
    @State var pendingUserInputFormState = PendingUserInputFormState()
    @State var isGoalStatusExpanded = false
    @State var isClaudeTakeoverConfirmationPresented = false
    @State var attachmentErrorMessage: String?
    @State var permissionAlert: (lease: SessionSelectionLease, message: String)?
    @State var isVoicePressActive = false
    @State var isVoiceTranscribing = false
    @State var voiceTranscriptionTask: Task<Void, Never>?
    @State var activeVoiceTranscriptionContext: VoiceTranscriptionContext?
    @State var retryableVoiceTranscription: RetryableVoiceTranscription?
    @State var measuredComposerTextHeight: CGFloat = 0
    @State var measuredPhoneComposerCardHeight: CGFloat = 0
    @State var isComposerTextComposing = false
    @State var isComposerTextEditing = false
    @State var composerTextSubmitBridge = ComposerTextSubmitBridge()
    @State var composerTextFocusRequestID: UUID?
    // 收起状态服务 iPad 的显式操作，以及提问卡片内联输入框聚焦时的自动让位。
    @State var isComposerCollapsed: Bool
    @State var isExternalQuestionFieldEditing = false
    @State var activeSkillQuery: ComposerSkillQuery?
    @State var selectedSkillSuggestionIndex = 0
    @AppStorage("agentd.developerMode") var developerModeEnabled = false
    @AppStorage(ComposerPermissionMode.defaultStorageKey) var defaultPermissionModeID = ComposerPermissionMode.defaultMode.rawValue
    @AppStorage(VoiceInputProvider.storageKey) var voiceInputProviderRawValue = VoiceInputProvider.resolved(rawValue: nil).rawValue
    @AppStorage(RunningTurnDelivery.defaultStorageKey) var defaultRunningTurnDeliveryID = RunningTurnDelivery.fallbackDefault.rawValue
    @State var guidedFollowUpEnabled = false
    @State var composerInstanceID = UUID()
    @State var composerScopeRevision: UInt64 = 0
    @State var followUpDeliveryChoiceRevision: UInt64 = 0
    @State var sendModeChoiceRevision: UInt64 = 0
    @State var collaborationModeSyncBaselineRevision: UInt64 = 0
    @State var editingQueuedTurn: QueuedTurnEditorDraft?
    @State var showsQueuedTurnManager = false
    @State var isSelectingVoiceDraftText = false
    @State var clipboardImageState = ComposerClipboardImageState()
    /// 上一次提交的宽度档位，只用于迟滞判断（#835）。
    @State var composerLayoutBaseTier: ComposerLayoutTier?

    var availableWidth: CGFloat?
    private let onPadEditingChange: ((Bool) -> Void)?

    init(
        availableWidth: CGFloat? = nil,
        initialGoalStatusExpanded: Bool = false,
        initialComposerCollapsed: Bool? = nil,
        onPadEditingChange: ((Bool) -> Void)? = nil
    ) {
        self.availableWidth = availableWidth
        self.onPadEditingChange = onPadEditingChange
        _isGoalStatusExpanded = State(initialValue: initialGoalStatusExpanded)
        _isComposerCollapsed = State(initialValue: initialComposerCollapsed ?? false)
    }

    static let minimumUsableVoiceDuration: TimeInterval = 0.35
    static let maximumImageAttachmentCount = 8

    var composerMotionAnimation: Animation {
        MimiMotion.stateTransition.animation(reduceMotion: reduceMotion)
    }

    // 能力按主机缓存。仅向 Claude 查询，避免把其他运行时的结果当作 Claude 的能力。
    private var takeoverProbeLease: HostSessionLease? {
        guard let notice = sessionStore.selectedOwnershipNotice,
              selectedSessionRuntimeProviderForModelMenu == "claude" else { return nil }
        return HostSessionLease(hostScope: sessionStore.appStore.activeHostScope, sessionID: notice.sessionID)
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let probe = takeoverProbeLease

        // 修饰链按职责分段，每段经 ComposerErasedControls.swift 的盒子构建后只留下 AnyView。
        // 整条链写在 body 里时，每个中间值都包着整块输入区，body 单帧在真机上约 400 KB（#869）。
        let presentedContent = composerPresentationsBox(presentedContentBox(tokens: tokens))
        let scopeObservedContent = composerScopeObserversBox(presentedContent)
        let observedContent = composerDraftObserversBox(scopeObservedContent)

        return observedContent
        .onChange(of: runningTurnDeliveryContext) { _, context in
            // 引导只在当前 turn 内有效。即使可用性始终为 true，直接换到
            // 下一条活动回复时也要丢弃上一条回复的一次性选择。
            resetFollowUpDeliveryToDefault(canGuide: context.canGuide)
        }
        .onChange(of: defaultRunningTurnDeliveryID) { _, _ in
            // 设置页改完默认发送方式，当前打开的输入区立即跟上，不必先切走再切回。
            resetFollowUpDeliveryToDefault()
        }
        .onChange(of: sessionStore.appStore.activeHostScope) { _, _ in
            cameraAttachmentAccessIssue = nil
            resetFollowUpDeliveryToDefault()
        }
        .onChange(of: sessionStore.latestCompletedComposerModeReset) { _, event in
            guard let event,
                  sessionStore.activeComposerInstanceID == composerInstanceID,
                  activeComposerDraftScope == event.scope,
                  currentComposerDraftScope == event.scope else { return }
            composerState.setSendMode(
                sessionStore.composerSendModeCache.modeForReappearance(of: event.scope)
            )
            collaborationModeSyncBaselineRevision = sendModeChoiceRevision
        }
        .onChange(of: sessionStore.latestCompletedComposerDeliveryReset) { _, event in
            synchronizeCompletedComposerDeliveryReset(event)
        }
        .onChange(of: sessionStore.latestSatisfiedPermissionTurnBoundary) { _, boundary in
            guard let boundary,
                  activeComposerDraftScope == .session(boundary.sessionID) else {
                return
            }
            composerState.markPermissionSelectionApplied(boundary.permissionSelection)
            sessionStore.saveComposerPermissionSelection(
                composerState.permissionSelectionSnapshot(),
                for: activeComposerDraftScope
            )
        }
        .onChange(of: sessionStore.selectedSessionID) { previousID, nextID in
            synchronizeFollowUpDeliveryForSelectionChange(previousID: previousID, nextID: nextID)
        }
        .onChange(of: currentAuthoritativeCollaborationMode) { _, _ in
            // 只响应当前会话的新值，避免其他会话通知重新应用本会话的旧缓存。
            synchronizeAuthoritativeCollaborationMode()
        }
        .onChange(of: sessionStore.selectedThreadGoal) { previousGoal, goal in
            syncGoalStatusBarExpansion(from: previousGoal, to: goal)
        }
        // 收起时状态托盘不在视图树中，首次打开也必须能发现接管入口。
        .task(id: probe) {
            guard let probe, probe == takeoverProbeLease else { return }
            await sessionStore.refreshClaudeTakeoverSupportIfNeeded(sessionID: probe.sessionID)
        }
        .task(id: voiceInput.errorMessage) {
            await autoDismissVoiceErrorIfNeeded(voiceInput.errorMessage)
        }
        .onAppear {
            if isPhoneDetailActive {
                sessionStore.activeComposerInstanceID = composerInstanceID
            }
            switchComposerDraftScope(to: currentComposerDraftScope)
            restoreUnobservedQuote()
            restoreFollowUpDeliveryForReappearance()
            composerState.setSendMode(
                sessionStore.composerSendModeCache.modeForReappearance(of: activeComposerDraftScope)
            )
            synchronizeAuthoritativeCollaborationMode()
            enforceComposerTurnSettingsPolicy()
            restorePendingUserInputFormStateFromCache()
            synchronizePendingUserInputPresentation(previous: nil, current: pendingUserInputSelectionIdentity)
            clampModelSelectionToSelectedSessionRuntime()
            attachLayoutHandoff()
        }
        .task {
            await prepareComposer()
        }
        .onDisappear {
            sessionStore.invalidateNativePromptSuggestion()
            if sessionStore.activeComposerInstanceID == composerInstanceID {
                sessionStore.activeComposerInstanceID = nil
            }
            composerLayoutHandoff?.unregister(composerInstanceID)
            isComposerTextEditing = false
            onPadEditingChange?(false)
            synchronizeComposerTextBeforeDraftScopeChange()
            sessionStore.saveObservedComposerDraft(composerState.draftSnapshot(), for: activeComposerDraftScope)
            sessionStore.saveComposerModelSelection(
                composerState.modelSelectionSnapshot(),
                for: activeComposerDraftScope
            )
            sessionStore.saveComposerPermissionSelection(
                composerState.permissionSelectionSnapshot(),
                for: activeComposerDraftScope
            )
            cancelVoiceInteraction(clearStatus: true)
            activeSkillQuery = nil
        }
    }

    /// 托盘、提示、附件条和输入卡。
    func composerPresentedContent(tokens: ThemeTokens) -> some View {
        // 外层保持透明，由底部输入面板承担唯一主表面；面板内部依靠实色和间距分组，
        // 不再叠加玻璃材质、键帽高光或投影。
        VStack(alignment: .leading, spacing: usesIntegratedPhoneComposer ? ConversationMetrics.composerSpacing : 10) {
            queuedTurnTray
            pendingApprovalAction
            pendingUserInputAction
            voiceErrorMessage
            voiceNoticeMessage
            attachmentErrorNotice
            ComposerPhotoProgress(preparations: sessionStore.photoPreparations, scope: activeComposerDraftScope)
            contextWindowNoticeBox()
            FileUploadJobsStrip(store: sessionStore.fileUploadStore, scope: activeComposerDraftScope)
                .environmentObject(themeStore)
            attachmentStrip
            composerStatusRow
            nativePromptSuggestionNotice
            composerInputRow(tokens: tokens)
        }
        // 零尺寸键盘快捷键不能作为 VStack 的 arranged child：即使自身是 0×0，
        // 它仍会吃掉一段 spacing，让 iPhone 输入卡无故悬高。
        .background(alignment: .topLeading) {
            voiceKeyboardShortcutButton
                .overlay {
                    composerKeyboardShortcutButtons
                }
        }
    }

    /// 输入区发起的弹窗、全屏相机、文件选择和确认框。
    func composerPresentations(_ content: AnyView) -> some View {
        content
        .onChange(of: manualSkillInputTarget) { _, target in
            if let request = manualSkillInputRequest, request.target != target {
                manualSkillInputRequest = nil
            }
        }
        .sheet(item: $manualSkillInputRequest) { request in
            ManualSkillInputSheet { input in
                guard request.accepts(manualSkillInputTarget, presentedID: manualSkillInputRequest?.id) else { return }
                composerState.addManualSkill(input)
            }
        }
        .sheet(isPresented: $showsAdvancedOptionsSheet) {
            AdvancedTurnOptionsSheet(
                options: composerState.turnOptions,
                modelOptions: modelOptionsForMenu
            ) { options in
                composerState.applyAdvancedTurnOptions(options)
            }
        }
        .sheet(item: $previewingAttachment) { item in
            AttachmentPreviewSheet(item: item, onAnnotate: annotationHandler(for: item))
                .environmentObject(themeStore)
        }
        .sheet(item: $goalEditor) { draft in
            ThreadGoalEditorSheet(draft: draft, appStore: sessionStore.appStore)
                .environmentObject(sessionStore)
                .environmentObject(themeStore)
        }
        .sheet(item: $presentedPendingUserInput) { presentation in
            PendingUserInputSheet(
                presentation: presentation,
                isSubmitting: sessionStore.isUserInputResponsePending(presentation.request),
                draft: pendingUserInputDraftBinding(for: presentation.request),
                onCancel: { sessionStore.respondToUserInput(presentation.request, answers: nil) },
                onSubmit: { answers in
                    sessionStore.respondToUserInput(presentation.request, answers: answers)
                }
            )
            .environmentObject(themeStore)
            .environmentObject(sessionStore.contextStore)
        }
        .sheet(item: $editingQueuedTurn) { draft in
            QueuedTurnEditorSheet(draft: draft) { payload in
                _ = sessionStore.updateQueuedTurn(
                    clientMessageID: draft.id,
                    payload: payload
                )
            }
            .environmentObject(themeStore)
        }
        .sheet(isPresented: $showsQueuedTurnManager) {
            QueuedTurnManagerSheet(
                turns: sessionStore.selectedQueuedTurns,
                showsGuideCurrentTurn: sessionStore.supportsTurnSteer(runtimeProvider: composerRuntimeProvider),
                canGuideCurrentTurn: canUseGuidedFollowUp,
                onUpdate: { turn, payload in
                    _ = sessionStore.updateQueuedTurn(clientMessageID: turn.id, payload: payload)
                },
                onDelete: { _ = sessionStore.deleteQueuedTurn(clientMessageID: $0.id) },
                onRetry: { _ = sessionStore.retryQueuedTurn(clientMessageID: $0.id) },
                onGuideNow: { _ = sessionStore.guideQueuedTurnNow(clientMessageID: $0.id) },
                onMove: { source, destination in
                    _ = sessionStore.moveSelectedQueuedTurns(fromOffsets: source, toOffset: destination)
                }
            )
            .environmentObject(themeStore)
        }
        .sheet(item: $photoLibraryPickerRequest) { request in
            PhotoLibraryPicker(selectionLimit: request.selectionLimit) { results in
                guard photoLibraryPickerRequest?.id == request.id else { return }
                photoLibraryPickerRequest = nil
                guard request.host == sessionStore.appStore.activeHostScope else { return }
                guard !results.isEmpty else {
                    return
                }
                loadPhotoAttachments(results, targetScope: request.targetScope)
            }
            .ignoresSafeArea()
        }
        .fullScreenCover(item: $cameraAttachmentPickerRequest) { request in
            CameraAttachmentPicker { result in
                guard cameraAttachmentPickerRequest?.id == request.id else { return }
                guard request.host == sessionStore.appStore.activeHostScope else {
                    cameraAttachmentPickerRequest = nil
                    return
                }
                handleCameraAttachmentCapture(result, targetScope: request.targetScope)
            }
            .ignoresSafeArea()
        }
        .fileImporter(
            isPresented: $fileImporterPresentation.isPresented,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            guard let request = fileImporterPresentation.consumeRequest() else {
                return
            }
            handleSelectedFile(result, request: request)
        }
        .confirmationDialog(
            cameraAttachmentAccessIssue?.title ?? "",
            isPresented: Binding(
                get: { cameraAttachmentAccessIssue != nil },
                set: { isPresented in
                    if !isPresented {
                        cameraAttachmentAccessIssue = nil
                    }
                }
            ),
            titleVisibility: .visible,
            presenting: cameraAttachmentAccessIssue
        ) { issue in
            Button(L10n.text("ui.choose_photos")) {
                choosePhotosAfterCameraIssue(issue)
            }
            if issue.canOpenSettings {
                Button(L10n.text("ui.open_settings")) {
                    cameraAttachmentAccessIssue = nil
                    openCameraPrivacySettings()
                }
            }
            Button(L10n.text("ui.cancel"), role: .cancel) {
                cameraAttachmentAccessIssue = nil
            }
        } message: { issue in
            Text(issue.message)
        }
    }

    /// 草稿作用域、宽度档位、设置项与待答输入的变化。
    func composerScopeObservers(_ content: AnyView) -> some View {
        content
        .onReceive(NotificationCenter.default.publisher(for: .agentQuestionInputFocusDidChange)) { notification in
            if let focused = notification.userInfo?["isFocused"] as? Bool {
                isExternalQuestionFieldEditing = focused
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            if isExternalQuestionFieldEditing {
                isExternalQuestionFieldEditing = false
            }
        }
        .onChange(of: availableWidth, initial: true) { _, width in
            guard let width else { return }
            composerLayoutBaseTier = ComposerLayoutTier.baseTier(width: width, previous: composerLayoutBaseTier)
        }
        .onChange(of: developerModeEnabled) { _, enabled in
            guard !enabled else {
                return
            }
            composerState.updateTurnOptions { options in
                options = options.sanitizedForStandardComposer()
                normalizeModelControlsForStandardComposer(&options)
            }
            showsAdvancedOptionsSheet = false
        }
        .onChange(of: defaultPermissionModeID) { _, _ in
            applyDefaultPermissionModeForActiveScope()
        }
        .onChange(of: voiceInputProviderRawValue) { _, _ in
            // 提供方变化是语音会话边界；旧引擎的迟到结果不能写入新选择下的草稿。
            cancelVoiceInteraction(clearStatus: true)
        }
        .onChange(of: currentComposerDraftScope) { _, newScope in
            switchComposerDraftScope(to: newScope)
            restoreUnobservedQuote()
            enforceComposerTurnSettingsPolicy()
            Task { @MainActor in
                await refreshPermissionProfilesForCurrentCWD()
            }
        }
        .onChange(of: composerTurnSettingsPolicy) { _, _ in
            enforceComposerTurnSettingsPolicy()
        }
        .onChange(of: supportsGoalMode) { _, _ in
            enforceComposerTurnSettingsPolicy()
        }
        .onChange(of: pendingUserInputSelectionIdentity) { previous, current in
            synchronizePendingUserInputPresentation(previous: previous, current: current)
        }
        .onReceive(sessionStore.memberQuestionPresentations) { id in
            guard isPhoneDetailActive, !sessionStore.isSelectedSessionObserving,
                  let request = sessionStore.selectedSession?.pendingUserInput,
                  request.sourceMemberID != nil, PendingUserInputPresentation.id(for: request) == id else { return }
            presentPendingUserInputSheet(request)
        }
    }

    /// 草稿与模型选择的保存、上传完成和外部追加的正文。
    func composerDraftObservers(_ content: AnyView) -> some View {
        let modelObservation = ComposerModelObservation(
            menuOptions: modelOptionsForMenu,
            sessionSelection: sessionStore.selectedSession?.harnessModelSelection,
            sessionID: sessionStore.selectedSessionID,
            agyModel: sessionStore.selectedSession?.agyModel
        )
        let targetObservation = ComposerTargetObservation(
            runtimeProvider: selectedSessionRuntimeProviderForModelMenu,
            permissionCWD: permissionProfileCWD
        )

        return content
        .onChange(of: isPhoneDetailActive) { _, isActive in
            handlePhoneDetailActiveChange(isActive)
        }
        .onChange(of: composerState.draftSnapshot()) { _, snapshot in
            // 每次确认文字或附件变化都写入稳定内存仓，视图突然重建时也能恢复最新草稿。
            sessionStore.saveObservedComposerDraft(snapshot, for: activeComposerDraftScope)
        }
        .onChange(of: composerState.modelSelectionSnapshot()) { _, snapshot in
            // 模型偏好独立于正文保存；空输入、发送成功和视图重建都不能清掉会话选择。
            sessionStore.saveComposerModelSelection(snapshot, for: activeComposerDraftScope)
        }
        .onChange(of: sessionStore.latestFileUploadCompletion) { _, completion in
            guard isPhoneDetailActive,
                  let completion,
                  completion.targetScope == activeComposerDraftScope,
                  !composerState.attachments.contains(where: {
                      $0.id == "uploadedFile:\(completion.attachment.uploadID)"
                  })
            else {
                return
            }
            composerState.addAttachment(.uploadedFile(completion.attachment))
        }
        .onReceive(sessionStore.composerDraftAppends) { event in
            guard isPhoneDetailActive else { return }
            applyExternalDraftAppend(event)
        }
        .onChange(of: targetObservation) { previous, current in
            let runtimeChanged = previous.runtimeProvider != current.runtimeProvider
            let cwdChanged = previous.permissionCWD != current.permissionCWD
            if runtimeChanged {
                sessionStore.invalidateNativePromptSuggestion()
            }
            // 会话 scope 的 onChange 可能稍晚到达。此时仍显示旧 Composer，不能先用新
            // runtime 改写并保存旧会话的模型；scope 切换完成后会统一恢复并校验。
            guard activeComposerDraftScope == currentComposerDraftScope else {
                return
            }
            if runtimeChanged {
                enforceComposerTurnSettingsPolicy()
                restoreComposerPermissionSelection(for: activeComposerDraftScope)
                clampModelSelectionToSelectedSessionRuntime()
                Task { @MainActor in
                    await refreshModelOptionsForComposerRuntime()
                    await refreshClaudeSlashCommandCatalog()
                }
            }
            if runtimeChanged || cwdChanged {
                Task { @MainActor in
                    await refreshPermissionProfilesForCurrentCWD()
                }
            }
        }
        .onChange(of: modelObservation) { previous, current in
            guard activeComposerDraftScope == currentComposerDraftScope else { return }
            if previous.sessionID == current.sessionID, let model = current.agyModel {
                composerState.updateTurnOptions {
                    model.synchronize(&$0, previous: previous.agyModel, catalog: current.menuOptions)
                }
            }
            guard previous.menuOptions != current.menuOptions
                    || composerState.turnOptions.harnessComposerModelSource == .session
            else {
                return
            }
            clampModelSelectionToSelectedSessionRuntime()
        }
        .onChange(of: sessionStore.preserveThreadPermissionRuntimeProviders) { _, _ in
            guard activeComposerDraftScope == currentComposerDraftScope else {
                return
            }
            restoreComposerPermissionSelection(for: activeComposerDraftScope)
        }
    }

    @MainActor
    private func prepareComposer() async {
        switchComposerDraftScope(to: currentComposerDraftScope)
        clampModelSelectionToSelectedSessionRuntime()
        restoreComposerPermissionSelection(for: currentComposerDraftScope)
        voiceInput.prewarm()
        // 模型目录会先等在途的聚合刷新收尾（#1000）；连接还没就绪时那次刷新可能要等到超时，
        // 不能让技能、权限档位和斜杠命令排在它后面。
        async let modelCatalog: Void = refreshModelOptionsForComposerRuntime()
        await sessionStore.refreshCapabilities()
        await refreshPermissionProfilesForCurrentCWD()
        await refreshClaudeSlashCommandCatalog()
        await modelCatalog
    }

    @MainActor
    private func refreshPermissionProfilesForCurrentCWD() async {
        let requestedCWD = permissionProfileCWD
        await sessionStore.refreshPermissionProfiles(cwd: requestedCWD)
        guard !Task.isCancelled,
              requestedCWD == permissionProfileCWD,
              sessionStore.permissionProfilesCWD == requestedCWD
        else { return }
        clampPermissionProfileToAvailableOptions()
    }

    @discardableResult
    func submitDraft() -> Bool {
        guard !sessionStore.photoPreparations.isPreparing(activeComposerDraftScope) else {
            sessionStore.photoPreparations.showWaitHint(for: activeComposerDraftScope)
            return false
        }
        let runtimeProvider = selectedSessionRuntimeProviderForModelMenu ?? composerState.turnOptions.runtimeProvider
        if RuntimeFeatureSupport.isDeepSeek(runtimeProvider) || RuntimeFeatureSupport.isPi(runtimeProvider),
           activeComposerDraftScope == currentComposerDraftScope,
           canSubmitDraft {
            // Match the store's runtime lock and normalization before taking the draft.
            var options = preparedTurnOptionsForSubmit()
            options.runtimeProvider = runtimeProvider
            if let error = RuntimeFeatureSupport.fullAccessError(options.sanitizedForRuntimePolicy()) {
                permissionAlert = (sessionStore.currentSelectionLease(), error)
                return false
            }
        }
        guard synchronizeComposerTextBeforeSubmit() else {
            return false
        }
        guard !sessionStore.fileUploadStore.hasBlockingJob(for: activeComposerDraftScope) else {
            attachmentErrorMessage = L10n.text("ui.wait_for_file_upload_to_complete")
            return false
        }
        guard !clipboardImageState.isPreparing(activeComposerDraftScope) else {
            attachmentErrorMessage = L10n.text("ui.wait_for_image_processing_to_complete")
            return false
        }
        let pendingPayload = CodexAppServerTurnPayload(
            input: CodexAppServerTurnPayload.defaultInput(for: composerState.draft) + composerState.attachments
        )
        guard pendingPayload.encodedAppServerInputByteCount <= CodexAppServerTurnPayload.maximumEncodedInputBytes else {
            attachmentErrorMessage = L10n.text("ui.message_attachments_are_too_large")
            return false
        }
        if composerState.isGoalModeSelected {
            return submitGoalDraft()
        }
        let submittedDraftScope = activeComposerDraftScope
        var selectionCheckpoint = transientSelectionCheckpoint
        // 点击时就固定目标；Task 开始执行前，返回手势可能已经清空当前会话。
        let submissionContext = sessionStore.captureTurnSubmissionContext()
        let options = preparedTurnOptionsForSubmit()
        selectionCheckpoint.submittedCollaborationMode = options.collaborationMode
        guard let submitted = composerState.takeDraftForSubmit(isLoading: sessionStore.isLoading, turnOptionsOverride: options) else {
            return false
        }
        resetPhoneComposerAfterSubmit()
        sessionStore.removeComposerDraft(for: submittedDraftScope)
        let runningDelivery = runningTurnDeliveryForSubmit
        cancelVoiceInteraction(clearStatus: false)
        clearVoiceTransientStatus()
        Task { @MainActor in
            let accepted = await sessionStore.sendTurn(
                submitted.payload,
                runningDelivery: runningDelivery,
                permissionSelection: submitted.permissionSelection,
                submissionContext: submissionContext
            )
            guard submissionContext.hostScope == sessionStore.appStore.activeHostScope else { return }
            if !accepted {
                // Pi 已创建真实线程时，原气泡保留重试身份。恢复成新草稿会绕过防重。
                if RuntimeFeatureSupport.isPi(runtimeProvider),
                   isOptimisticSessionHandoff(from: submittedDraftScope, to: currentComposerDraftScope) { return }
                restoreSubmittedDraft(submitted, originalScope: submittedDraftScope)
            } else {
                restoreTransientSelectionsAfterSubmit(selectionCheckpoint)
            }
        }
        return true
    }

    @discardableResult
    func submitGoalDraft() -> Bool {
        var options = preparedTurnOptionsForSubmit()
        // 目标模式不是 Plan Mode：目标元数据走 thread/goal/set，turn/start 仍显式声明 default，
        // 防止 app-server 沿用上一轮规划协作状态。
        options.collaborationMode = .default
        let submittedDraftScope = activeComposerDraftScope
        var selectionCheckpoint = transientSelectionCheckpoint
        selectionCheckpoint.submittedCollaborationMode = options.collaborationMode
        let submissionContext = sessionStore.captureTurnSubmissionContext()
        guard let submitted = composerState.takeDraftForSubmit(
            isLoading: sessionStore.isLoading || sessionStore.isUpdatingThreadGoal,
            turnOptionsOverride: options
        ) else {
            return false
        }
        resetPhoneComposerAfterSubmit()
        sessionStore.removeComposerDraft(for: submittedDraftScope)
        let objective = submitted.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !objective.isEmpty else {
            composerState.restore(submitted)
            sessionStore.saveComposerDraft(composerState.draftSnapshot(), for: submittedDraftScope)
            return false
        }
        let runningDelivery = runningTurnDeliveryForSubmit
        cancelVoiceInteraction(clearStatus: false)
        clearVoiceTransientStatus()
        Task { @MainActor in
            let accepted = await sessionStore.startGoalTurn(
                payload: submitted.payload,
                objective: objective,
                runningDelivery: runningDelivery,
                permissionSelection: submitted.permissionSelection,
                submissionContext: submissionContext
            )
            guard submissionContext.hostScope == sessionStore.appStore.activeHostScope else { return }
            if !accepted {
                restoreSubmittedDraft(submitted, originalScope: submittedDraftScope)
            } else {
                restoreTransientSelectionsAfterSubmit(selectionCheckpoint)
            }
        }
        return true
    }

    func synchronizeComposerTextBeforeSubmit() -> Bool {
        guard let snapshot = composerTextSubmitBridge.finalSnapshotForSubmit() else {
            return true
        }
        if composerState.draft != snapshot.text {
            // 只在提交边界同步 UIKit 最终文本，输入过程中仍维持单向的低频状态回写。
            composerState.draft = snapshot.text
        }
        isComposerTextComposing = false
        activeSkillQuery = nil
        selectedSkillSuggestionIndex = 0
        return true
    }

    var currentComposerDraftScope: ComposerDraftScopeKey {
        ComposerDraftScopeKey.current(
            selectedSessionID: sessionStore.selectedSessionID,
            selectedProjectID: sessionStore.selectedProjectID
        )
    }

    var composerTurnSettingsPolicy: ComposerTurnSettingsPolicy {
        let scope = currentComposerDraftScope
        guard case .session(let sessionID) = scope,
              let session = sessionStore.selectedSession,
              session.id == sessionID else {
            return .editable
        }
        return ComposerTurnSettingsPolicy.resolve(
            canControlSession: sessionStore.canControlSession(session)
        )
    }

    func enforceComposerTurnSettingsPolicy() {
        if !RuntimeFeatureSupport.supportsPlanning(for: composerRuntimeProvider)
            || (composerState.isGoalModeSelected && !supportsGoalMode) {
            // Harness 不消费 collaboration/goal 参数，未声明目标能力的通道也发不了 goal；
            // 恢复旧草稿时必须回到普通发送。
            setSendMode(.standard)
        }
        guard !composerTurnSettingsPolicy.allowsTurnSettingsEditing else {
            return
        }
        showsModelGridPicker = false
        showsAdvancedOptionsSheet = false
        showsAddContentPanel = false
    }

    func switchComposerDraftScope(to nextScope: ComposerDraftScopeKey) {
        guard activeComposerDraftScope != nextScope else {
            return
        }
        composerTextSubmitBridge.collapsedSelection = nil
        let previousScope = activeComposerDraftScope
        let isOptimisticHandoff = isOptimisticSessionHandoff(from: previousScope, to: nextScope)
        let restoredSendMode = sessionStore.composerSendModeForScopeActivation(
            previousScope: previousScope,
            nextScope: nextScope,
            currentMode: composerState.sendMode,
            isOptimisticSessionHandoff: isOptimisticHandoff
        )
        synchronizeComposerTextBeforeDraftScopeChange()
        let outgoingDraft = composerState.draftSnapshot()
        let outgoingModelSelection = composerState.modelSelectionSnapshot()
        let outgoingPermissionSelection = composerState.permissionSelectionSnapshot()
        sessionStore.saveObservedComposerDraft(outgoingDraft, for: previousScope)
        sessionStore.saveComposerModelSelection(outgoingModelSelection, for: previousScope)
        sessionStore.saveComposerPermissionSelection(outgoingPermissionSelection, for: previousScope)
        if isOptimisticHandoff {
            // local:* 只是创建接口返回前的临时身份。服务端 ID 回来时迁移当前可见草稿，
            // 避免用户正在输入的追加指令和模型选择被新 scope 的默认值覆盖。
            sessionStore.saveComposerDraft(outgoingDraft, for: nextScope)
            if outgoingModelSelection.harnessModelSource != .draftDefault {
                sessionStore.saveComposerModelSelection(outgoingModelSelection, for: nextScope)
            }
            sessionStore.saveComposerPermissionSelection(outgoingPermissionSelection, for: nextScope)
            sessionStore.removeComposerDraft(for: previousScope)
            sessionStore.removeComposerModelSelection(for: previousScope)
            sessionStore.removeComposerPermissionSelection(for: previousScope)
        }
        cancelVoiceInteraction(clearStatus: true)

        // 先切 scope 再恢复，避免 restore 触发的 onChange 把新会话草稿误写回旧 scope。
        activeComposerDraftScope = nextScope
        if !isOptimisticHandoff {
            composerScopeRevision &+= 1
        }
        composerState.setSendMode(restoredSendMode)
        if !isOptimisticHandoff {
            collaborationModeSyncBaselineRevision = sendModeChoiceRevision
        }
        if isOptimisticHandoff {
            sessionStore.composerSendModeCache.migrateScope(
                from: previousScope, to: nextScope, mode: restoredSendMode
            )
            sessionStore.composerDeliverySelectionCache.migrateScope(from: previousScope, to: nextScope)
        } else {
            persistComposerSendMode(restoredSendMode, for: nextScope)
        }
        composerState.restoreDraftSnapshot(sessionStore.composerDraft(for: nextScope))
        restoreComposerModelSelection(for: nextScope)
        restoreComposerPermissionSelection(for: nextScope)
        clampModelSelectionToSelectedSessionRuntime()
        composerTextExternalRevision += 1
        if previousScope == .none || isOptimisticHandoff {
            restoreFollowUpDeliveryForReappearance()
        } else {
            resetFollowUpDeliveryToDefault()
        }
        measuredComposerTextHeight = 0
        isComposerTextComposing = false
        synchronizeAuthoritativeCollaborationMode()
        // iPad 的收起是用户对当前会话输入画布的显式选择；切会话时不自动改写。
        // iPhone 复用同一个编辑器，外部 revision 会把新会话草稿同步进 TextKit。
    }

    func isOptimisticSessionHandoff(
        from previousScope: ComposerDraftScopeKey,
        to nextScope: ComposerDraftScopeKey
    ) -> Bool {
        guard case .session(let previousSessionID) = previousScope,
              case .session(let nextSessionID) = nextScope
        else {
            return false
        }
        guard previousSessionID.hasPrefix("local:"),
              !nextSessionID.hasPrefix("local:"),
              let commit = sessionStore.lastSelectionCommit,
              case .identityReplacement(let replacedID) = commit.reason else { return false }
        return replacedID == previousSessionID && commit.sessionID == nextSessionID
    }

    func persistComposerSendMode(_ mode: ComposerSendMode, for scope: ComposerDraftScopeKey) {
        sessionStore.saveComposerSendMode(mode, for: scope)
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

    func restoreComposerPermissionSelection(for scope: ComposerDraftScopeKey) {
        let snapshot = sessionStore.restoredComposerPermissionSelection(
            for: scope,
            runtimeProvider: selectedSessionRuntimeProviderForModelMenu,
            defaultMode: ComposerPermissionMode.stored(defaultPermissionModeID)
        )
        composerState.restorePermissionSelectionSnapshot(snapshot)
        sessionStore.saveComposerPermissionSelection(
            composerState.permissionSelectionSnapshot(),
            for: scope
        )
    }

    func resetComposerSendModeAfterSubmit(submittedMode: CodexAppServerTurnOptions.CollaborationMode?) {
        composerState.resetSendModeAfterSubmit()
        collaborationModeSyncBaselineRevision = sendModeChoiceRevision
        persistComposerSendMode(.standard, for: activeComposerDraftScope)
        suppressSubmittedCollaborationMode(submittedMode, for: activeComposerDraftScope)
    }

    func synchronizeComposerTextBeforeDraftScopeChange() {
        guard let snapshot = composerTextSubmitBridge.snapshotForSubmit() else {
            return
        }
        if snapshot.isComposing {
            // resize/切会话时即使仍在输入法候选态，也保留当前可见文本；恢复拼音比静默丢失整个草稿更安全。
            isComposerTextComposing = true
        }
        if composerState.draft != snapshot.text {
            composerState.draft = snapshot.text
        }
        if isComposerTextComposing && !snapshot.isComposing {
            isComposerTextComposing = false
        }
    }

    @MainActor
    func restoreSubmittedDraft(_ submitted: SubmittedComposerDraft, originalScope: ComposerDraftScopeKey) {
        let restoreScope = submittedDraftRestoreScope(originalScope: originalScope)
        // 页面可能已经销毁，不能仅依赖 @State 的 onChange 保存失败草稿；同时保留
        // 用户重入后编辑的新草稿，避免旧页面的迟到回调覆盖它。
        guard sessionStore.composerDraft(for: restoreScope).isEmpty else { return }
        if restoreScope == activeComposerDraftScope {
            guard composerState.canRestore(submitted) else {
                return
            }
            composerState.restore(submitted)
        }
        sessionStore.saveComposerDraft(ComposerDraftSnapshot(submitted: submitted), for: restoreScope)
    }

    func submittedDraftRestoreScope(originalScope: ComposerDraftScopeKey) -> ComposerDraftScopeKey {
        // 新建会话提交时会先进入 local:<project>:<client_message_id> 乐观会话；
        // 如果创建失败，草稿应回到这个用户正在看的失败会话，而不是藏回项目入口。
        if case .newSession(let projectID) = originalScope,
           projectID == sessionStore.selectedProjectID,
           case .session(let sessionID) = activeComposerDraftScope,
           sessionID.hasPrefix("local:") || sessionStore.selectedSession?.source == "local" {
            return activeComposerDraftScope
        }
        return originalScope
    }

    var canChooseRunningFollowUpDelivery: Bool {
        guard let session = sessionStore.selectedSession else {
            return false
        }
        return session.isRunning &&
            composerState.sendMode == .standard &&
            sessionStore.canControlSession(session) &&
            sessionStore.supportsTurnSteer(runtimeProvider: composerRuntimeProvider)
    }

    var canUseGuidedFollowUp: Bool {
        guard let session = sessionStore.selectedSession else { return false }
        return canChooseRunningFollowUpDelivery
            && session.activeTurnID != nil
            && !composerState.permissionSelectionRequiresNewTurn
            && !sessionStore.hasPendingPermissionTurnBoundaryForSelectedSession
    }

    var runningTurnDeliveryContext: RunningTurnDeliveryContext {
        RunningTurnDeliveryContext(
            turnID: sessionStore.selectedSession?.activeTurnID,
            canGuide: canUseGuidedFollowUp
        )
    }

    var runningTurnDeliveryForSubmit: RunningTurnDelivery {
        composerState.runningTurnDelivery(
            canUseGuidedFollowUp: canUseGuidedFollowUp,
            guidedFollowUpEnabled: guidedFollowUpEnabled
        )
    }

    var canSubmitDraft: Bool {
        if composerState.isGoalModeSelected {
            return canSubmitGoalDraft
        }
        return sessionStore.canSendInSelectedSession
            && hasComposerContentForSubmit
            && !sessionStore.isLoading
            && !sessionStore.fileUploadStore.hasBlockingJob(for: activeComposerDraftScope)
            && !isPreparingComposerImages
    }

    var canSubmitGoalDraft: Bool {
        sessionStore.canSendInSelectedSession
            && hasNonWhitespaceComposerTextForSubmit
            && !sessionStore.isLoading
            && !sessionStore.isUpdatingThreadGoal
            && !sessionStore.fileUploadStore.hasBlockingJob(for: activeComposerDraftScope)
            && !isPreparingComposerImages
    }

    var hasNonWhitespaceComposerTextForSubmit: Bool {
        composerState.hasNonWhitespaceDraft
            || (isComposerTextComposing && composerTextSubmitBridge.hasNonWhitespaceTextForSubmit())
    }

    var hasComposerContentForSubmit: Bool {
        hasNonWhitespaceComposerTextForSubmit || !composerState.attachments.isEmpty
    }

    var composerTier: ComposerLayoutTier {
        ComposerLayoutTier.resolve(
            width: availableWidth,
            previousBase: composerLayoutBaseTier,
            dynamicTypeSize: dynamicTypeSize,
            fallsBackToNarrow: horizontalSizeClass == .compact
        )
    }

    var usesCompactComposerMetrics: Bool {
        composerTier != .wide
    }


    @ViewBuilder
    var queuedTurnTray: some View {
        let turns = sessionStore.selectedComposerTrayQueuedTurns
        if !turns.isEmpty || sessionStore.queuedTurnStorageErrorMessage != nil {
            let tokens = themeStore.tokens(for: colorScheme)
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "tray.full")
                        .foregroundStyle(tokens.accent)
                    Text(L10n.plural("ui.items_to_send_count", count: turns.count))
                        .font(themeStore.uiFont(.caption, weight: .semibold))
                        .foregroundStyle(tokens.primaryText)
                    Text(L10n.text("ui.save_on_this_device"))
                        .font(themeStore.uiFont(.caption2, weight: .medium))
                        .foregroundStyle(tokens.tertiaryText)
                    Spacer(minLength: 4)
                    if turns.count > 1 {
                        Button(L10n.text("ui.manage")) {
                            showsQueuedTurnManager = true
                        }
                        .buttonStyle(.borderless)
                        .font(themeStore.uiFont(.caption, weight: .semibold))
                    }
                }

                ForEach(Array(turns.prefix(queuedTurnPreviewLimit))) { turn in
                    queuedTurnRow(turn, tokens: tokens)
                }

                if let message = sessionStore.queuedTurnStorageErrorMessage {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(themeStore.uiFont(.caption2, weight: .medium))
                        .foregroundStyle(tokens.warning)
                        .lineLimit(2)
                }
            }
            .padding(10)
            // 待发送内容悬浮在正文上方，与当前输入卡保持同一套表面材质（iPhone 与 iPad 都是透明玻璃）。
            // 圆角略小于主输入框，保留二级浮层层级，不与主要输入操作争夺注意力。
            .modifier(
                ComposerCardSurfaceModifier(
                    shape: shape,
                    tokens: tokens,
                    colorScheme: colorScheme,
                    reduceTransparency: reduceTransparency,
                    increasedContrast: colorSchemeContrast == .increased,
                    usesFloatingGlass: composerUsesFloatingGlassSurface,
                    voiceAccentBorderColor: nil,
                    solidBorderColor: tokens.border.opacity(0.58),
                    borderWidth: 0.75,
                    presentsInGlassContainer: composerChromeUnderlay.groupsLiquidGlass
                )
            )
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .contain)
        }
    }

    var queuedTurnPreviewLimit: Int {
        usesCompactComposerMetrics ? 2 : 3
    }

    func queuedTurnRow(_ turn: QueuedTurnEntry, tokens: ThemeTokens) -> some View {
        HStack(spacing: 9) {
            Image(systemName: turn.displayIcon)
                .font(themeStore.uiFont(.caption, weight: .semibold))
                .foregroundStyle(turn.displayTint(tokens: tokens))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(turn.previewText.isEmpty ? L10n.text("ui.accessories_only") : turn.previewText)
                    .font(themeStore.uiFont(.caption, weight: .medium))
                    .foregroundStyle(tokens.primaryText)
                    .lineLimit(1)
                Text(turn.displayStatusText)
                    .font(themeStore.uiFont(.caption2, weight: .medium))
                    .foregroundStyle(turn.displayTint(tokens: tokens))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if canUseGuidedFollowUp && sessionStore.selectedQueuedTurns.permitsManualSteer(turn) {
                QueuedTurnSteerButton {
                    _ = sessionStore.guideQueuedTurnNow(clientMessageID: turn.id)
                }
            }
            Menu {
                Button {
                    editingQueuedTurn = QueuedTurnEditorDraft(turn: turn)
                } label: {
                    Label(L10n.text("ui.edit"), systemImage: "pencil")
                }
                .disabled(turn.dispatchState == .dispatching)

                if turn.dispatchState == .needsConfirmation {
                    Button {
                        _ = sessionStore.retryQueuedTurn(clientMessageID: turn.id)
                    } label: {
                        Label(L10n.text("ui.confirm_and_try_again"), systemImage: "arrow.clockwise")
                    }
                }

                Divider()
                Button(role: .destructive) {
                    _ = sessionStore.deleteQueuedTurn(clientMessageID: turn.id)
                } label: {
                    Label(L10n.text("ui.delete"), systemImage: "trash")
                }
                .disabled(turn.dispatchState == .dispatching)
            } label: {
                Image(systemName: "ellipsis")
                    .font(themeStore.uiFont(.caption, weight: .semibold))
                    .foregroundStyle(tokens.secondaryText)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L10n.text("ui.message_operation_to_be_sent"))
        }
        .padding(.leading, 2)
    }


    var selectedComposerUsageNotice: CodexUsageDisplaySummary? {
        guard sessionStore.selectedQuotaNotice == nil,
              let usage = sessionStore.selectedCodexUsageDisplay,
              !usage.isExhausted,
              usage.isNearLimit
        else {
            return nil
        }
        return usage
    }

    var selectedVisibleThreadGoal: ThreadGoal? {
        // Goal 是 thread 级状态，不是单个 turn 的瞬时提示。即使已经完成也保留状态条，
        // 直到用户明确清除目标或切换 thread，避免一次回复结束后 UI 无故消失。
        sessionStore.selectedThreadGoal
    }

    // 输入框上方只保留瞬时语音状态。当前回复的停止操作已经收敛到发送按钮原位，
    // 不再额外悬浮一组 Ctrl-C / 停止会话控件。
    @ViewBuilder
    var composerStatusRow: some View {
        if isVoiceActive {
            HStack(spacing: 10) {
                voiceWaveformContent
                    .layoutPriority(1)
                Spacer(minLength: 0)
            }
        }
    }

    var isVoiceActive: Bool {
        voiceInput.isRecording || voiceInput.isPreparing || isVoicePressActive || isVoiceTranscribing
    }

    var showsTurnStopButton: Bool {
        guard let session = sessionStore.selectedSession else {
            return false
        }
        // 显示状态只跟 active turn 绑定。短暂断线时保持“停止”外观但禁用，
        // 避免错误切回发送按钮，让用户误以为当前回复已经结束。
        return session.isRunning &&
            session.activeTurnID != nil &&
            sessionStore.canControlSession(session)
    }

    var primaryComposerAction: ComposerPrimaryAction {
        // 已有草稿时选图，避免发送键短暂变成可点的停止键。停止仍由独立的状态栏入口提供。
        if isPreparingComposerImages, hasComposerContentForSubmit, showsRunningControlTray {
            return .submit
        }
        return ComposerPrimaryAction.resolve(
            canSubmitDraft: canSubmitDraft,
            canStopCurrentReply: showsTurnStopButton
        )
    }

    var canInterruptSelectedSession: Bool {
        guard showsTurnStopButton else {
            return false
        }
        return sessionStore.webSocketStatus == .connected && !sessionStore.isStoppingSelectedTurn
    }

    func syncGoalStatusBarExpansion(from previousGoal: ThreadGoal?, to goal: ThreadGoal?) {
        guard let goal else {
            isGoalStatusExpanded = false
            return
        }
        if previousGoal?.threadID != goal.threadID {
            isGoalStatusExpanded = false
        }
    }

    func nextPrimaryGoalStatus(for status: ThreadGoalStatus) -> ThreadGoalStatus {
        switch status {
        case .active:
            return .paused
        case .paused, .blocked, .usageLimited, .budgetLimited, .complete:
            return .active
        }
    }

    func composerInputRow(tokens: ThemeTokens) -> some View {
        Group {
            if usesIntegratedPhoneComposer {
                phoneComposerCardBox(tokens: tokens)
            } else {
                composerCardBox(tokens: tokens)
            }
        }
        // 补全候选浮在输入卡上方，不改变卡片高度，聊天列表不会被挤动（#765）。
        .overlay(alignment: .top) { composerAutocompleteOverlay }
        .layoutPriority(1)
        .animation(
            composerMotionAnimation,
            value: usesCollapsedIPadComposer
        )
    }

    func expandedPhoneComposerContent(tokens: ThemeTokens, singleLine: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: ConversationMetrics.composerSpacing) {
            composerTextArea(tokens: tokens, singleLine: singleLine)
            voiceReviewNotice
        }
        // 展开时让编辑正文与上方状态对齐。单行态的两侧已由按钮留白。
        .padding(.horizontal, singleLine ? 2 : PhoneComposerPresentation.expandedTextInset)
    }

    func composerCard(tokens: ThemeTokens) -> some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        return VStack(alignment: .leading, spacing: composerCardSpacing) {
            // 收起只替换输入行，状态和材质留在原来的层级，两个展开操作各自响应。
            composerStatusHeaderBox()
            if usesCollapsedIPadComposer {
                collapsedIPadComposerCardBox(tokens: tokens)
            } else {
                expandedComposerFields(tokens: tokens)
            }
        }
        .padding(.horizontal, usesNarrowComposerLayout ? 8 : composerCardPadding)
        .padding(.vertical, ConversationMetrics.composerSpacing)
        .frame(maxWidth: .infinity)
        .modifier(composerCardSurfaceModifier(shape: shape, tokens: tokens))
        .tint(tokens.accent)
    }

    /// 分屏跨过窄档阈值时只调整周边控件。编辑器、选区与输入法上下文不换树。
    func expandedComposerFields(tokens: ThemeTokens) -> some View {
        ExpandedComposerLayout {
            VStack(alignment: .leading, spacing: composerCardSpacing) {
                composerTextArea(tokens: tokens)
                    .padding(.horizontal, usesNarrowComposerLayout ? 10 : 8)
                voiceReviewNotice
            }
            HStack(spacing: 0) { collapseComposerButton }
            compactLeadingControlsBox(showsModelTitle: compactToolbarShowsModelTitle, includesAddContent: true)
            HStack(spacing: 0) {
                if !usesNarrowComposerLayout { contextControlsBox() }
            }
            primaryComposerToolbar
        }
    }

    /// iPhone 与 iPad 的输入卡共用这一层表面。玻璃是否落地由 `ComposerCardResolvedSurface`
    /// 决定。宽档玻璃卡放进 `GlassEffectContainer`，正文直接滑到卡片后面，不再隔一层底板。
    func composerCardSurfaceModifier<CardShape: InsettableShape>(
        shape: CardShape,
        tokens: ThemeTokens,
        ignoresVoiceAccentBorder: Bool = false
    ) -> ComposerCardSurfaceModifier<CardShape> {
        ComposerCardSurfaceModifier(
            shape: shape,
            tokens: tokens,
            colorScheme: colorScheme,
            reduceTransparency: reduceTransparency,
            increasedContrast: colorSchemeContrast == .increased,
            usesFloatingGlass: composerUsesFloatingGlassSurface,
            voiceAccentBorderColor: ignoresVoiceAccentBorder ? nil : composerActiveVoiceBorderColor(tokens),
            solidBorderColor: composerCardBorderColor(tokens),
            borderWidth: composerCardBorderWidth,
            presentsInGlassContainer: composerChromeUnderlay.groupsLiquidGlass
        )
    }

    /// 与会话页底衬共用同一判定。宽档（`phoneConversationKeyboardVisible == nil`）
    /// 在玻璃模式下把卡片放进玻璃容器，并要求列表不要再铺底板。
    var composerChromeUnderlay: ConversationComposerChromeUnderlay {
        ConversationComposerChromeUnderlay.resolve(
            usesFloatingGlass: composerUsesFloatingGlassSurface,
            interfaceStyle: themeStore.interfaceStyle,
            reduceTransparency: reduceTransparency,
            increasedContrast: colorSchemeContrast == .increased,
            usesPhoneIntegratedChrome: phoneKeyboardVisible != nil
        )
    }

    func composerTextArea(tokens: ThemeTokens, singleLine: Bool = false) -> some View {
        // 只约束显示高度，继续按原上限测量正文。键盘收起时不需要再等一次输入事件。
        let editorHeight = singleLine ? singleLinePhoneEditorHeight
            : min(composerTextHeight, max(composerMinHeight, padEditorLimit ?? .infinity))
        // 多行时仍用第一行的高度，避免文本随编辑器增高而下移。
        let firstLineHeight = usesIntegratedPhoneComposer ? singleLinePhoneEditorHeight : ConversationMetrics.hitTarget
        let topInset = usesNarrowComposerLayout && !usesIntegratedPhoneComposer
            ? 8 : max(0, (firstLineHeight - composerUIFont.lineHeight) / 2)
        return ZStack(alignment: .topLeading) {
            ComposerTextView(
                text: composerDraftBinding,
                submitBridge: composerTextSubmitBridge,
                font: composerUIFont,
                textColor: UIColor(tokens.conversationPrimaryText),
                tintColor: UIColor(tokens.accent),
                externalTextRevision: composerTextExternalRevision,
                contentRevision: composerState.contentRevision,
                focusRequestID: $composerTextFocusRequestID,
                minHeight: composerMinHeight,
                maxHeight: composerMaxHeight,
                textContainerInset: UIEdgeInsets(top: topInset, left: 0, bottom: 0, right: 0),
                onSubmit: { submitDraft() },
                onContentHeightChange: { height in
                    if abs(measuredComposerTextHeight - height) > 0.5 {
                        measuredComposerTextHeight = height
                    }
                },
                onCompositionStateChange: { isComposing in
                    if !isComposing {
                        composerLayoutHandoff?.onCompositionEnded?()
                    }
                    if isComposerTextComposing != isComposing {
                        isComposerTextComposing = isComposing
                    }
                },
                onVoiceShortcutPressChanged: { pressed in
                    if pressed {
                        beginHoldToTalk()
                    } else {
                        endHoldToTalk()
                    }
                },
                skillAutocompleteActive: !autocompleteSuggestions.isEmpty,
                onSkillQueryChange: { query in
                    if query != activeSkillQuery {
                        activeSkillQuery = query
                        selectedSkillSuggestionIndex = 0
                    }
                },
                onSkillAutocompleteMove: { offset in
                    moveAutocompleteSelection(by: offset)
                },
                onSkillAutocompleteCommit: {
                    commitAutocompleteSelection()
                },
                onSkillAutocompleteDismiss: {
                    activeSkillQuery = nil
                },
                onPasteImages: composerPasteImagesHandler,
                onEditingStateChange: { editing in
                    if phoneKeyboardVisible == nil { onPadEditingChange?(editing) }
                    if phoneKeyboardVisible != nil {
                        isComposerTextEditing = editing
                    } else if editing {
                        // 窄窗自动展开后重新编辑，放宽窗口时不能再沿用先前的收起状态。
                        if isComposerCollapsed {
                            isComposerCollapsed = false
                            composerTextSubmitBridge.collapsedSelection = nil
                        }
                    } else {
                        // 点收起会立即停用编辑器，不能依赖下一轮才送达的组词结束回调。
                        composerLayoutHandoff?.onCompositionEnded?()
                    }
                }
            )
            .frame(height: editorHeight)
            .preference(
                key: PadComposerHeights.self,
                value: .init(editor: onPadEditingChange == nil ? 0 : editorHeight)
            )

            if composerState.draft.isEmpty && !isComposerTextComposing {
                // 占位文案和 TextKit 使用相同的上边距，保持首行基线。
                ComposerPromptLabel(
                    prompt: resolvedComposerPlaceholderText,
                    allowsShortPrompt: singleLine && showsCollapsedPermissionWarning
                )
                    .font(themeStore.uiFont(size: composerInputSize))
                    .foregroundStyle(tokens.conversationTertiaryText)
                    .lineLimit(singleLine ? 1 : nil)
                    .truncationMode(.tail)
                    .padding(.top, topInset)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var composerDraftBinding: Binding<String> {
        Binding(
            get: { composerState.draft },
            set: { newValue in
                guard newValue != composerState.draft else {
                    return
                }
                composerState.draft = newValue
                composerTextSubmitBridge.latestInputRevision = composerState.contentRevision
                clearVoiceTransientStatus()
            }
        )
    }

    func composerCardBorderColor(_ tokens: ThemeTokens) -> Color {
        if voiceInput.isRecording {
            // 录音时只给输入框一圈很淡的主题色描边作为氛围提示，真正“正在录音”的强调交给
            // 上方那条带波形的胶囊；不再让整个输入框被强描边抢走注意力。
            return tokens.voiceRecording.opacity(colorSchemeContrast == .increased ? 0.78 : 0.4)
        }
        if voiceInput.isPreparing || isVoicePressActive {
            return tokens.accent.opacity(colorSchemeContrast == .increased ? 0.9 : 0.55)
        }
        if isVoiceTranscribing {
            return tokens.accent.opacity(colorSchemeContrast == .increased ? 0.82 : 0.5)
        }
        if colorSchemeContrast == .increased {
            // 增强对比度时使用明确实线边界；默认外观仍保持“结构可感知、不过度描边”。
            return tokens.primaryText.opacity(colorScheme == .light ? 0.5 : 0.68)
        }
        // 浅色使用中性黑低透明描边，既得到清晰轮廓，也不会把暖灰边缘误读成第三种表面色。
        if colorScheme == .light {
            return Color.black.opacity(usesNarrowComposerLayout ? 0.09 : 0.06)
        }
        return tokens.border.opacity(0.58)
    }

    var composerPlaceholderText: String {
        if composerState.isGoalModeSelected {
            return sessionStore.selectedThreadGoal == nil ? L10n.text("ui.describe_the_target_task") : L10n.text("ui.request_subsequent_changes_to_goals")
        }
        if composerTurnSettingsPolicy.allowsTurnSettingsEditing && composerState.isPlanModeSelected {
            return L10n.text("ui.describe_the_issues_to_plan_for_first")
        }
        if canChooseRunningFollowUpDelivery {
            return guidedFollowUpEnabled && canUseGuidedFollowUp ? L10n.text("ui.lead_current_reply") : L10n.text("ui.add_next_round_of_instructions")
        }
        if sessionStore.selectedThreadGoal != nil {
            return L10n.text("ui.request_subsequent_changes")
        }
        return L10n.text("ui.enter_tasks_or_follow_up_instructions")
    }

    var composerCardBorderWidth: CGFloat {
        // 录音时不再加粗描边，靠颜色而非粗细提示，避免“大红框”观感；准备阶段仍略加粗。
        if voiceInput.isPreparing || isVoicePressActive {
            return 1.5
        }
        if voiceInput.isRecording {
            return 1.25
        }
        if colorSchemeContrast == .increased {
            return 1.25
        }
        return colorScheme == .light && !usesNarrowComposerLayout ? 1 : 0.75
    }

    /// 发送、语音等主要动作固定在末端。模型和上下文由 ExpandedComposerLayout 独立测量。
    var primaryComposerToolbar: some View {
        HStack(spacing: 8) {
            compactToolControlsBox()
            submitControlBox()
        }
    }

    var compactToolbarShowsModelTitle: Bool {
        ConversationLayout.composerShowsModelTitle(tier: composerTier, availableWidth: availableWidth)
    }

    var compactToolbarShowsInlineDeliveryControl: Bool {
        ConversationLayout.composerShowsInlineDeliveryControl(
            tier: composerTier,
            canChooseDelivery: canChooseRunningFollowUpDelivery
        )
    }

    var foldsRunningFollowUpDeliveryIntoOptions: Bool {
        canChooseRunningFollowUpDelivery
            && usesCompactComposerMetrics
            && !compactToolbarShowsInlineDeliveryControl
    }

    var expandedPhoneToolbar: some View {
        CompactComposerToolbarShell(
            leadingControls: compactLeadingControlsBox(showsModelTitle: true, includesAddContent: false),
            permissionControl: narrowPermissionControlBox(),
            submitControl: phoneTrailingActionBox(),
            stacksPermission: showsInlineNarrowPermissionControl && dynamicTypeSize.isAccessibilitySize
        )
    }

    var showsComposerOptions: Bool {
        composerTurnSettingsPolicy == .unavailable
            || developerModeEnabled
            || RuntimeFeatureSupport.supportsPlanning(for: composerRuntimeProvider)
            || supportsGoalMode
            || (usesNarrowComposerLayout && !showsInlineNarrowPermissionControl)
            || foldsRunningFollowUpDeliveryIntoOptions
    }

    var composerOptionsMenu: some View {
        // 「选项」只管这条消息怎么跑：计划 / 目标，窄档再收进权限、投递方式和上下文（#835）。
        // 模型固定在主工具栏；Skill 在中、宽档平铺，窄档进「+」。
        Menu {
            if composerTurnSettingsPolicy == .unavailable {
                Section {
                    if RuntimeFeatureSupport.supportsPlanning(for: composerRuntimeProvider) {
                        Button(action: {}) {
                            Label(L10n.text("ui.planning_mode"), systemImage: "list.clipboard")
                        }
                        .disabled(true)
                    }

                    Text(ComposerTurnSettingsPolicy.unavailableMenuNotice)
                }
            }

            if composerTurnSettingsPolicy.allowsTurnSettingsEditing {
                if developerModeEnabled {
                    Button {
                        showsAdvancedOptionsSheet = true
                    } label: {
                        Label(L10n.text("ui.advanced_options"), systemImage: "slider.horizontal.3")
                    }
                    .accessibilityIdentifier("composer.advancedOptions")
                    Divider()
                }
                if RuntimeFeatureSupport.supportsPlanning(for: composerRuntimeProvider) {
                    Button {
                        setSendMode(composerState.isPlanModeSelected ? .standard : .plan)
                    } label: {
                        Label(composerState.isPlanModeSelected ? L10n.text("ui.turn_off_planning_mode") : L10n.text("ui.planning_mode"), systemImage: composerState.isPlanModeSelected ? "checkmark" : "list.clipboard")
                    }
                    .accessibilityIdentifier("composer.mode.plan")
                }
            }

            if supportsGoalMode {
                Button {
                    setSendMode(composerState.isGoalModeSelected ? .standard : .goal)
                } label: {
                    Label(composerState.isGoalModeSelected ? L10n.text("ui.close_target_task") : L10n.text("ui.target_task"), systemImage: composerState.isGoalModeSelected ? "checkmark" : "target")
                }
                .accessibilityIdentifier("composer.mode.goal")
            }

            // 窄档没有上下文行，权限按「怎么跑」的语义收进这里（#835 D3）；
            // iPhone 标准宽度展开栏已直接外露权限胶囊，不再重复放进二级菜单。
            if usesNarrowComposerLayout,
               composerTurnSettingsPolicy.allowsTurnSettingsEditing,
               !showsInlineNarrowPermissionControl {
                Divider()
                makePermissionMenu(presentsAsSubmenu: true)
            }
            if foldsRunningFollowUpDeliveryIntoOptions {
                Divider()
                followUpDeliveryMenuItems
            }
            contextWindowOptionsMenuFallbackBox()
        } label: {
            let selected = (composerTurnSettingsPolicy.allowsTurnSettingsEditing && composerState.isPlanModeSelected)
                || composerState.isGoalModeSelected
            let tokens = themeStore.tokens(for: colorScheme)
            Image(systemName: selected ? (composerState.isGoalModeSelected ? "target" : "list.clipboard") : "ellipsis")
                .font(themeStore.uiFont(size: 17, weight: .semibold))
                .foregroundStyle(selected ? tokens.accent : tokens.conversationSecondaryText)
                .composerCircle()
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .menuOrder(usesNarrowComposerLayout && !showsInlineNarrowPermissionControl ? .fixed : .automatic)
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.session_options"))
        .accessibilityValue(composerOptionsAccessibilityValue)
        .accessibilityHint(L10n.text("ui.composer_options_hint"))
        .accessibilityIdentifier("composer.options")
    }

    var composerOptionsAccessibilityValue: String {
        var values: [String] = []
        if composerTurnSettingsPolicy.allowsTurnSettingsEditing && composerState.isPlanModeSelected {
            values.append(L10n.text("ui.planning_mode"))
        } else if composerState.isGoalModeSelected {
            values.append(L10n.text("ui.target_task"))
        } else {
            values.append(L10n.text("ui.normal"))
        }
        if foldsRunningFollowUpDeliveryIntoOptions {
            values.append(
                guidedFollowUpEnabled && canUseGuidedFollowUp
                    ? L10n.text("ui.lead_current_reply")
                    : L10n.text("ui.queue_for_next_round")
            )
        }
        return values.joined(separator: " · ")
    }

    func voiceMicControl(standaloneDiameter: CGFloat? = nil) -> some View {
        VoiceMicButton(
            isPreparing: voiceInput.isPreparing || (isVoicePressActive && !voiceInput.isRecording),
            isRecording: voiceInput.isRecording,
            isTranscribing: isVoiceTranscribing,
            usesRealtimeTranscription: selectedVoiceInputProvider == .apple,
            onTap: {
                toggleVoiceInput()
            },
            usesPhoneStyle: usesIntegratedPhoneComposer,
            standaloneDiameter: standaloneDiameter
        )
        .layoutPriority(0)
        .accessibilityIdentifier("composer.voice")
    }

    var voiceKeyboardShortcutButton: some View {
        Button {
            toggleVoiceInputFromKeyboard()
        } label: {
            EmptyView()
        }
        .keyboardShortcut("d", modifiers: [.command, .shift])
        .buttonStyle(.plain)
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityLabel(voiceInput.isRecording || isVoicePressActive || isVoiceTranscribing ? L10n.text("ui.end_voice_input") : L10n.text("ui.start_voice_input"))
        .accessibilityHidden(true)
    }

    var composerKeyboardShortcutButtons: some View {
        ZStack {
            hiddenKeyboardShortcut(L10n.text("ui.open_command_palette"), key: "k", modifiers: [.command]) {
                showsAddContentPanel = true
            }
            hiddenKeyboardShortcut(L10n.text("ui.open_the_references_panel"), key: "k", modifiers: [.command, .shift]) {
                showsAddContentPanel = true
            }
            if supportsGoalMode {
                hiddenKeyboardShortcut(L10n.text("ui.switch_target_mission_mode"), key: "g", modifiers: [.command, .shift]) {
                    setSendMode(composerState.isGoalModeSelected ? .standard : .goal)
                }
            }
            if composerTurnSettingsPolicy.allowsTurnSettingsEditing,
               RuntimeFeatureSupport.supportsPlanning(for: composerRuntimeProvider) {
                hiddenKeyboardShortcut(L10n.text("ui.switch_planning_mode"), key: "p", modifiers: [.command, .shift]) {
                    setSendMode(composerState.isPlanModeSelected ? .standard : .plan)
                }
            }
        }
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    func hiddenKeyboardShortcut(
        _ title: String,
        key: Character,
        modifiers: EventModifiers,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            EmptyView()
        }
        .keyboardShortcut(KeyEquivalent(key), modifiers: modifiers)
        .buttonStyle(.plain)
        .frame(width: 0, height: 0)
        .accessibilityLabel(title)
        .accessibilityHidden(true)
    }

    var skillPickerButton: some View {
        let selectedCount = composerState.selectedSkillCount(requiresExactName: composerRuntimeProvider == "claude")
        return Button {
            showsSkillPicker.toggle()
        } label: {
            let tokens = themeStore.tokens(for: colorScheme)
            HStack(spacing: 4) {
                Image(systemName: "wand.and.stars")
                Text(verbatim: "Skill")
            }
            .font(themeStore.uiFont(size: modelLabelSize, weight: .medium))
            .foregroundStyle(selectedCount == 0 ? tokens.conversationPrimaryText : tokens.accent)
            .composerCapsule()
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.select_skill"))
        .accessibilityValue(selectedCount == 0 ? L10n.text("ui.not_selected") : L10n.plural("ui.skills_selected_count", count: selectedCount))
        .accessibilityIdentifier("composer.skill")
        .help(L10n.text("ui.select_skill_or_type_in_the_input_box"))
        .popover(isPresented: $showsSkillPicker, arrowEdge: .bottom) {
            let request = composerSkillRequest
            let manualTarget = manualSkillInputTarget
            let catalog = composerClaudeSkillCatalog
            let skills = enabledSkillShortcuts
            SkillPickerPanel(
                skills: skills,
                selectedPaths: selectedSkillPaths(in: skills),
                errorMessage: catalog == nil ? sessionStore.capabilityErrorMessage : catalog?.errorMessage,
                isRefreshing: catalog == nil ? sessionStore.isRefreshingCapabilities : catalog?.requestID != nil,
                onToggle: { skill in
                    guard canSelectCatalogSkill(skill, from: request) else { return }
                    toggleSkillAttachment(skill)
                },
                onRefresh: {
                    guard let request else { return }
                    Task { await refreshComposerSkillCatalog(request, forceReload: true) }
                },
                onManualAdd: {
                    showsSkillPicker = false
                    DispatchQueue.main.async {
                        presentManualSkillInput(for: manualTarget)
                    }
                },
                onDone: {
                    showsSkillPicker = false
                }
            )
            .environmentObject(themeStore)
            .presentationCompactAdaptation(.sheet)
        }
    }

    var enabledSkillShortcuts: [SkillCapability] {
        guard RuntimeFeatureSupport.supportsSkills(for: composerRuntimeProvider) else {
            return []
        }
        return sessionStore.conversationSkills(for: composerSkillRequest)
            .filter(\.enabled)
            .sorted { lhs, rhs in
                lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    var installedPluginShortcuts: [CodexPluginCapability] {
        guard RuntimeFeatureSupport.supportsSkills(for: composerRuntimeProvider) else {
            return []
        }
        return (sessionStore.capabilityList?.plugins ?? [])
            .sorted { lhs, rhs in
                if lhs.enabled != rhs.enabled {
                    return lhs.enabled && !rhs.enabled
                }
                return lhs.presentationName.localizedStandardCompare(rhs.presentationName) == .orderedAscending
            }
    }

    func selectedSkillPaths(in skills: [SkillCapability]) -> Set<String> {
        composerState.selectedSkillPaths(in: skills, requiresExactName: composerRuntimeProvider == "claude")
    }

    func addSkillAttachment(_ skill: SkillCapability, closesPanel: Bool = true) {
        guard composerState.skillAttachmentIndex(for: skill, requiresExactName: composerRuntimeProvider == "claude") == nil else {
            if closesPanel {
                showsAddContentPanel = false
            }
            return
        }
        composerState.addAttachment(.skill(name: skill.name, path: skill.path))
        clearVoiceTransientStatus()
        if closesPanel {
            showsAddContentPanel = false
        }
        UISelectionFeedbackGenerator().selectionChanged()
    }

    func toggleSkillAttachment(_ skill: SkillCapability) {
        if let index = composerState.skillAttachmentIndex(for: skill, requiresExactName: composerRuntimeProvider == "claude") {
            composerState.removeAttachment(at: index)
            UISelectionFeedbackGenerator().selectionChanged()
        } else {
            addSkillAttachment(skill, closesPanel: false)
        }
    }

    func setSendMode(_ mode: ComposerSendMode) {
        guard mode == .standard
            || RuntimeFeatureSupport.supportsPlanning(for: composerRuntimeProvider)
        else {
            return
        }
        guard mode != .goal || supportsGoalMode else {
            return
        }
        guard mode != .plan || composerTurnSettingsPolicy.allowsTurnSettingsEditing else {
            return
        }
        if composerState.sendMode != mode {
            sendModeChoiceRevision &+= 1
        }
        composerState.setSendMode(mode)
        let scope = activeComposerDraftScope == .none ? currentComposerDraftScope : activeComposerDraftScope
        persistComposerSendMode(mode, for: scope)
    }

    @ViewBuilder
    var followUpDeliveryMenuItems: some View {
        if canChooseRunningFollowUpDelivery {
            let isGuidedAvailable = canUseGuidedFollowUp
            let isGuidedSelected = guidedFollowUpEnabled && isGuidedAvailable
            Section(L10n.text("ui.send_method")) {
                Button {
                    selectFollowUpDelivery(guided: false)
                } label: {
                    Label(followUpDeliveryMenuTitle(.queued, isGuidedAvailable: isGuidedAvailable), systemImage: isGuidedSelected ? "clock" : "checkmark")
                }
                Button {
                    selectFollowUpDelivery(guided: true)
                } label: {
                    Label(followUpDeliveryMenuTitle(.guided, isGuidedAvailable: isGuidedAvailable), systemImage: isGuidedSelected ? "checkmark" : "text.bubble")
                }
                .disabled(!isGuidedAvailable)
            }
        }
    }

    @ViewBuilder
    var followUpDeliveryMenu: some View {
        if canChooseRunningFollowUpDelivery {
            let tokens = themeStore.tokens(for: colorScheme)
            let isGuidedAvailable = canUseGuidedFollowUp
            let isGuidedSelected = guidedFollowUpEnabled && isGuidedAvailable
            Menu {
                followUpDeliveryMenuItems
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isGuidedSelected ? "text.bubble.fill" : "clock")
                        .font(themeStore.uiFont(size: 16, weight: .bold))
                    if !usesCompactComposerMetrics {
                        Text(isGuidedSelected ? L10n.text("ui.guide") : L10n.text("ui.queue"))
                            .font(themeStore.uiFont(size: modelLabelSize, weight: .medium))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(isGuidedSelected ? tokens.accent : tokens.primaryText)
                .composerCapsule()
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .help(isGuidedSelected ? L10n.text("ui.immediately_change_the_reply_currently_being_generated") : L10n.text("ui.save_it_in_this_device_first_and_automatically"))
            .accessibilityLabel(L10n.text("ui.append_mode_on_the_fly"))
            .accessibilityValue(isGuidedSelected ? L10n.text("ui.lead_current_reply") : L10n.text("ui.queue_for_next_round"))
            .accessibilityHint(L10n.text("ui.tap_to_toggle_queuing_or_directing_current_replies"))
            .accessibilityIdentifier("composer.followUpDelivery")
        }
    }

    func selectFollowUpDelivery(guided: Bool) {
        guard !guided || canUseGuidedFollowUp else {
            return
        }
        guard guidedFollowUpEnabled != guided else {
            return
        }
        guidedFollowUpEnabled = guided
        followUpDeliveryChoiceRevision &+= 1
        sessionStore.composerDeliverySelectionCache.save(
            guided ? .guided : .queued, for: activeComposerDraftScope,
            context: runningTurnDeliveryContext, default: defaultRunningTurnDelivery
        )
        UISelectionFeedbackGenerator().selectionChanged()
    }

    @ViewBuilder
    var voiceReviewNotice: some View {
        if composerState.voiceDraftNeedsReview && !isVoiceActive {
            let draftText = composerState.draft.trimmingCharacters(in: .whitespacesAndNewlines)
            HStack(spacing: 7) {
                Image(systemName: "checkmark.shield")
                Text(L10n.text("ui.voice_draft_to_be_confirmed"))
                    .lineLimit(1)
            }
            .font(usesIntegratedPhoneComposer
                ? themeStore.uiFont(size: ConversationMetrics.metadataSize, weight: .medium)
                : themeStore.uiFont(.caption, weight: .medium))
            .foregroundStyle(themeStore.tokens(for: colorScheme).accent)
            .padding(.horizontal, 9)
            .frame(minHeight: usesIntegratedPhoneComposer ? ConversationMetrics.pillHeight : 28)
            .background(themeStore.tokens(for: colorScheme).accent.opacity(0.10), in: Capsule())
            .frame(maxWidth: .infinity, alignment: .leading)
            // 与对话面板保持一致：转写草稿也可长按整条复制，或进入可自由选择的文本表面
            // 挑选片段复制，而不必手动在输入框里精确拖选。
            .contextMenu {
                if !draftText.isEmpty {
                    Button {
                        UIPasteboard.general.string = draftText
                    } label: {
                        Label(L10n.text("ui.copy"), systemImage: "doc.on.doc")
                    }
                    Button {
                        isSelectingVoiceDraftText = true
                    } label: {
                        Label(L10n.text("ui.select_text"), systemImage: "text.cursor")
                    }
                }
            }
            .sheet(isPresented: $isSelectingVoiceDraftText) {
                MessageTextSelectionSheet(text: draftText)
                    .environmentObject(themeStore)
            }
        }
    }

    var permissionMenu: some View {
        makePermissionMenu(presentsAsSubmenu: false)
    }

    func makePermissionMenu(presentsAsSubmenu: Bool, iconOnly: Bool = false) -> ComposerPermissionMenu {
        ComposerPermissionMenu(
            runtimeProvider: composerRuntimeProvider,
            permissionModes: availablePermissionModes,
            permissionProfiles: availablePermissionProfiles,
            selectedMode: composerState.permissionMode,
            selectedProfileID: selectedPermissionProfileID,
            activeProfileID: activePermissionProfile?.id,
            preservesThreadPermissionSettings: composerState.turnOptions.preservesThreadPermissionSettings,
            permissionAccessibilityValue: permissionTitle,
            tint: permissionTint,
            activePermissionTint: activePermissionTint,
            reduceMotion: reduceMotion,
            wrapsTitle: dynamicTypeSize.isAccessibilitySize,
            iconOnly: iconOnly,
            presentsAsSubmenu: presentsAsSubmenu,
            onSelectMode: { setPermissionMode($0) },
            onSelectProfile: { setPermissionProfile($0) }
        )
    }

    // 录音/准备/转写的实时状态，作为状态行中段的胶囊。波形单独订阅 levelMeter，
    // 不会带动整条 ComposerView 重绘。紧凑布局（iPhone/窄分屏）下只留波形、隐去文案，避免一行挤不下。
    @ViewBuilder
    var voiceWaveformContent: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        if isVoiceTranscribing {
            voiceActivityCapsule(tint: tokens.accent) {
                ProgressView()
                    .controlSize(.small)
                    .tint(tokens.accent)
                if !usesCompactComposerMetrics {
                    Text(selectedVoiceInputProvider == .apple ? L10n.text("ui.finalizing_apple_voice_input") : L10n.text("ui.model_transcribing"))
                        .lineLimit(1)
                }
            }
        } else if voiceInput.isRecording {
            voiceActivityCapsule(tint: tokens.voiceRecording, emphasized: true) {
                VoiceWaveformView(meter: voiceInput.levelMeter, isActive: true, colors: tokens.voiceWaveformGradient)
                    .frame(width: usesCompactComposerMetrics ? 124 : 190, height: usesCompactComposerMetrics ? 32 : 34)
                if !usesCompactComposerMetrics {
                    Text(selectedVoiceInputProvider == .apple ? L10n.text("ui.listening_and_transcribing_in_real_time") : L10n.text("ui.listening_now_let_go_and_transcribe"))
                        .lineLimit(1)
                }
            }
        } else if voiceInput.isPreparing || isVoicePressActive {
            voiceActivityCapsule(tint: tokens.accent) {
                ProgressView()
                    .controlSize(.small)
                    .tint(tokens.accent)
                if !usesCompactComposerMetrics {
                    Text(L10n.text("ui.preparing_572335f8"))
                        .lineLimit(1)
                }
            }
        }
    }

    func voiceActivityCapsule<Content: View>(
        tint: Color,
        emphasized: Bool = false,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let shape = Capsule(style: .continuous)

        return HStack(spacing: 8) {
            content()
        }
        .font(themeStore.uiFont(.caption, weight: .medium))
        .foregroundStyle(tint)
        .padding(.horizontal, 12)
        .frame(height: emphasized ? 40 : 36)
        .background {
            // 语音状态悬浮在正文之上：先用输入框同款材质模糊底层文字，
            // 再轻覆状态色，既保留录音反馈，也避免半透明胶囊出现叠字。
            composerFloatingControlBackground(tokens: tokens)
                .overlay {
                    shape.fill(tint.opacity(emphasized ? 0.10 : 0.07))
                }
        }
        .fixedSize(horizontal: true, vertical: false)
        .transition(.scale(scale: 0.9).combined(with: .opacity))
    }

}

/// 将短提示的适配布局限制在独立视图里，不增加输入卡的泛型嵌套。
private struct ComposerPromptLabel: View {
    let prompt: String
    let allowsShortPrompt: Bool

    var body: some View {
        if allowsShortPrompt {
            ViewThatFits(in: .horizontal) {
                Text(prompt).fixedSize()
                Text(L10n.text("ui.composer_short_prompt"))
            }
            .accessibilityLabel(prompt)
        } else {
            Text(prompt)
        }
    }
}
