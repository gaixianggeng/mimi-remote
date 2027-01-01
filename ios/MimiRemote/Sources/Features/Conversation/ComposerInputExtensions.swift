import AVFoundation
import PhotosUI
import SwiftUI

// 权限选择、能力降级和队列边界属于输入状态协作，不让 ComposerView 主体继续增长。
extension ComposerView {
    func applyDefaultPermissionMode() {
        let stored = ComposerPermissionMode.stored(defaultPermissionModeID)
        composerState.applyPermissionMode(stored)
        sessionStore.saveComposerPermissionSelection(
            composerState.permissionSelectionSnapshot(),
            for: activeComposerDraftScope
        )
    }

    func applyDefaultPermissionModeForActiveScope() {
        // 设置页的“默认权限”只面向新会话。已有 Thread 在用户未点击当前输入区的
        // 权限按钮时必须继续沿用服务端设置，不能因全局偏好变化而被静默覆盖。
        switch activeComposerDraftScope {
        case .newSession:
            applyDefaultPermissionMode()
        case .session(let sessionID) where sessionID.hasPrefix("local:"):
            applyDefaultPermissionMode()
        case .none, .session:
            break
        }
    }

    var defaultRunningTurnDelivery: RunningTurnDelivery {
        RunningTurnDelivery.stored(defaultRunningTurnDeliveryID)
    }

    /// 回到设置里的「默认发送方式」。`canGuide` 只在 onChange 里传，
    /// 因为那一刻新的可用性还没写回视图，直接读计算属性会拿到旧值。
    func resetFollowUpDeliveryToDefault(canGuide: Bool? = nil) {
        sessionStore.composerDeliverySelectionCache.clear()
        guidedFollowUpEnabled = RunningTurnDelivery.restoredSelection(
            default: defaultRunningTurnDelivery,
            canUseGuidedFollowUp: canGuide ?? canUseGuidedFollowUp
        ) == .guided
    }

    func restoreFollowUpDeliveryForReappearance() {
        let cachedSelection = sessionStore.composerDeliverySelectionCache.selectionForActivation(
            of: activeComposerDraftScope, context: runningTurnDeliveryContext, default: defaultRunningTurnDelivery
        )
        let selection = cachedSelection ?? RunningTurnDelivery.restoredSelection(
            default: defaultRunningTurnDelivery, canUseGuidedFollowUp: canUseGuidedFollowUp
        )
        guidedFollowUpEnabled = selection == .guided && canUseGuidedFollowUp
    }

    func synchronizeFollowUpDeliveryForSelectionChange(previousID: SessionID?, nextID: SessionID?) {
        if let previousID, let nextID,
           isOptimisticSessionHandoff(from: .session(previousID), to: .session(nextID)) {
            return
        }
        resetFollowUpDeliveryToDefault()
    }

    func synchronizeCompletedComposerDeliveryReset(_ event: ComposerDeliveryResetEvent?) {
        guard let event,
              sessionStore.activeComposerInstanceID == composerInstanceID,
              activeComposerDraftScope == event.scope,
              currentComposerDraftScope == event.scope else { return }
        restoreFollowUpDeliveryForReappearance()
    }

    var transientSelectionCheckpoint: ComposerTransientSelectionCheckpoint {
        ComposerTransientSelectionCheckpoint(
            instanceID: composerInstanceID,
            scopeRevision: composerScopeRevision,
            deliveryRevision: followUpDeliveryChoiceRevision,
            cachedDeliveryRevision: sessionStore.composerDeliverySelectionCache.revision,
            sendModeRevision: sendModeChoiceRevision,
            cachedSendModeRevision: sessionStore.composerSendModeCache.revision
        )
    }

    func restoreTransientSelectionsAfterSubmit(_ checkpoint: ComposerTransientSelectionCheckpoint) {
        // 同一会话恢复会推进 selectionGeneration，但没有切换输入区；只检查实际
        // scope 的生命周期。切到别处再回来时，revision 能挡住旧完成回调。
        let restoration = checkpoint.restoration(
            activeInstanceID: sessionStore.activeComposerInstanceID,
            activeScope: activeComposerDraftScope,
            selectedScope: currentComposerDraftScope,
            scopeRevision: composerScopeRevision,
            deliveryRevision: followUpDeliveryChoiceRevision,
            sendModeRevision: sendModeChoiceRevision
        )
        if restoration.delivery {
            resetFollowUpDeliveryToDefault()
        } else if let resolvedScope = sessionStore.composerDeliverySelectionCache.clearIfUnchanged(
            revision: checkpoint.cachedDeliveryRevision
        ) {
            sessionStore.latestCompletedComposerDeliveryReset = ComposerDeliveryResetEvent(
                scope: resolvedScope,
                revision: sessionStore.composerDeliverySelectionCache.revision
            )
        }
        if restoration.sendMode {
            resetComposerSendModeAfterSubmit(submittedMode: checkpoint.submittedCollaborationMode)
        } else if let resolvedScope = sessionStore.composerSendModeCache.clearSubmittedModeIfUnchanged(
            revision: checkpoint.cachedSendModeRevision
        ) {
            suppressSubmittedCollaborationMode(checkpoint.submittedCollaborationMode, for: resolvedScope)
            // 新输入区可能已重建；通知它从共享缓存读取复位后的模式。
            sessionStore.latestCompletedComposerModeReset = ComposerModeResetEvent(
                scope: resolvedScope,
                revision: sessionStore.composerSendModeCache.revision
            )
        }
    }

    func followUpDeliveryMenuTitle(_ delivery: RunningTurnDelivery, isGuidedAvailable: Bool) -> String {
        delivery.menuTitle(
            isDefault: delivery == defaultRunningTurnDelivery,
            isGuidedAvailable: isGuidedAvailable
        )
    }

    func setPermissionMode(_ mode: ComposerPermissionMode) {
        defaultPermissionModeID = mode.rawValue
        composerState.applyPermissionMode(
            mode,
            sessionIsRunning: sessionStore.selectedSessionRequiresFreshPermissionTurn
        )
        sessionStore.saveComposerPermissionSelection(
            composerState.permissionSelectionSnapshot(),
            for: activeComposerDraftScope
        )
        sessionStore.updateSelectedThreadPermissionsForNextTurn(composerState.turnOptions)
    }

    func setPermissionProfile(_ profile: CodexAppServerPermissionProfileSummary) {
        if let builtInMode = ComposerPermissionMode(builtInPermissionProfileID: profile.id) {
            setPermissionMode(builtInMode)
            return
        }
        composerState.updatePermissionSelection(
            sessionIsRunning: sessionStore.selectedSessionRequiresFreshPermissionTurn
        ) { options in
            options.preservesThreadPermissionSettings = false
            options.permissionProfileID = profile.id
            options.approvalPolicy = .forPermissionProfileID(profile.id)
            options.approvalsReviewer = "user"
            options.networkAccess = false
        }
        sessionStore.saveComposerPermissionSelection(
            composerState.permissionSelectionSnapshot(),
            for: activeComposerDraftScope
        )
        sessionStore.updateSelectedThreadPermissionsForNextTurn(composerState.turnOptions)
    }

    var permissionProfileCWD: String? {
        let path = sessionStore.selectedSession?.dir ?? sessionStore.selectedProject?.path
        return path?.trimmingCharacters(in: .whitespacesAndNewlines).appServerNilIfEmpty
    }

    var availablePermissionProfiles: [CodexAppServerPermissionProfileSummary] {
        guard composerRuntimeProvider == "codex",
              sessionStore.permissionProfilesCWD == permissionProfileCWD
        else {
            return []
        }
        // 三个内建档案与上方用户权限模式完全重复，只把真正的自定义档案放进高级入口。
        return sessionStore.appServerPermissionProfiles.filter {
            ComposerPermissionMode(builtInPermissionProfileID: $0.id) == nil
        }
    }

    var selectedPermissionProfileID: String? {
        composerState.turnOptions.permissionProfileID?
            .trimmingCharacters(in: .whitespacesAndNewlines).appServerNilIfEmpty
    }

    var activePermissionProfile: CodexAppServerActivePermissionProfile? {
        guard let sessionID = sessionStore.selectedSessionID else {
            return nil
        }
        return sessionStore.activePermissionProfileBySessionID[sessionID]
    }

    func clampPermissionProfileToAvailableOptions() {
        guard let explicitProfileID = composerState.turnOptions.permissionProfileID?
            .trimmingCharacters(in: .whitespacesAndNewlines).appServerNilIfEmpty else { return }
        if let builtInMode = ComposerPermissionMode(builtInPermissionProfileID: explicitProfileID) {
            composerState.applyPermissionMode(
                builtInMode,
                sessionIsRunning: sessionStore.selectedSessionRequiresFreshPermissionTurn
            )
            sessionStore.saveComposerPermissionSelection(
                composerState.permissionSelectionSnapshot(),
                for: activeComposerDraftScope
            )
            return
        }
        guard availablePermissionProfiles.contains(where: { $0.id == explicitProfileID }) else {
            composerState.resetUnavailablePermissionProfile(
                sessionIsRunning: sessionStore.selectedSessionRequiresFreshPermissionTurn
            )
            sessionStore.saveComposerPermissionSelection(
                composerState.permissionSelectionSnapshot(),
                for: activeComposerDraftScope
            )
            return
        }
    }

    var availablePermissionModes: [ComposerPermissionMode] {
        RuntimeFeatureSupport.permissionModes(for: composerRuntimeProvider)
    }

    var composerRuntimeProvider: String {
        selectedSessionRuntimeProviderForModelMenu
            ?? normalizedRuntimeProvider(composerState.turnOptions.runtimeProvider)
    }
}
import UIKit

enum ComposerTextLayoutPolicy {
    static func minimumHeight(isPhone: Bool, fontLineHeight: CGFloat) -> CGFloat {
        // 平板空输入与收起按钮同高。大字号按真实行高留白，多行草稿跟随 TextKit 增高。
        let singleLine: CGFloat = isPhone ? 36 : ConversationMetrics.hitTarget
        return max(singleLine, ceil(fontLineHeight) + 8)
    }

    static func maximumHeight(
        isPhone: Bool,
        usesCompactMetrics: Bool,
        fontLineHeight: CGFloat
    ) -> CGFloat {
        guard isPhone else {
            return usesCompactMetrics ? 220 : 300
        }
        let minimum = minimumHeight(isPhone: true, fontLineHeight: fontLineHeight)
        // 标准字号约五行后转为内部滚动；辅助功能字号最多增至 180pt，
        // 避免输入区吞掉整块会话阅读空间。
        return max(minimum, min(180, ceil(fontLineHeight * 5.2)))
    }
}

struct ComposerToolbarControlLabel: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    let title: String?
    let systemImage: String?
    let trailingSystemImage: String?
    let isSelected: Bool
    let tint: Color?
    let titleMaxWidth: CGFloat?
    let accessibilityLabel: String
    var usesPhoneStyle = false
    var usesCondensedTitle = false
    var fallbackTitle: String?

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let cornerRadius: CGFloat = title == nil ? 22 : (usesPhoneStyle ? 20 : 12)
        let surfaceInset: CGFloat = usesPhoneStyle ? 2 : 4
        let restingForeground = restingForeground(tokens: tokens)
        let foreground = isSelected ? tokens.primaryActionForeground : (tint ?? restingForeground)

        HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(
                        // 工具栏图标所有档位统一 17pt（#835 规则 3.6）。
                        themeStore.uiFont(size: 17, weight: .medium)
                    )
            }
            if let title, let fallbackTitle {
                // 让箭头始终贴着文字。短名被选中时，多余宽度留在按钮外侧。
                ViewThatFits(in: .horizontal) {
                    labelWithIndicator(title).fixedSize()
                    labelWithIndicator(fallbackTitle)
                }
                .frame(maxWidth: titleMaxWidth.map { $0 + 20 }, alignment: .leading)
            } else {
                if let title {
                    Text(title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: titleMaxWidth, alignment: .leading)
                }
                indicator
            }
        }
        .font(
            usesPhoneStyle && !usesCondensedTitle
                ? themeStore.uiFont(.body, weight: .medium)
                : themeStore.uiFont(size: usesPhoneStyle ? 15 : ConversationMetrics.metadataSize, weight: .medium)
        )
        .foregroundStyle(foreground)
        .frame(height: 44)
        .padding(
            .horizontal,
            title == nil ? 0 : (usesPhoneStyle ? (usesCondensedTitle ? 12 : 14) : 8)
        )
        .frame(minWidth: 44)
        .background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(isSelected ? tokens.accent : Color.clear)
                .padding(surfaceInset)
        }
        .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(accessibilityLabel)
    }

    private func labelWithIndicator(_ text: String) -> some View {
        HStack(spacing: 6) {
            Text(text).lineLimit(1)
            indicator
        }
    }

    @ViewBuilder
    private var indicator: some View {
        if let trailingSystemImage {
            Image(systemName: trailingSystemImage)
                .font(themeStore.uiFont(size: 12, weight: .semibold))
                .accessibilityHidden(true)
        }
    }

    /// 品牌紫只表达选中/运行状态；普通输入控件保持中性，降低底部工具区的视觉噪声。
    ///
    /// 键帽底色去掉之后，iPhone 上唯一的纯文字控件（模型标签）如果继续用正文墨色，
    /// 就会和右侧实心发送键抢同一档视觉重量——一行里两个"最重"的东西。
    /// 模型名表达的是"当前用什么"这一上下文，不是与发送并列的动作，压到次级灰；
    /// 图标按钮本身是动作，保持正文墨色。
    private func restingForeground(tokens: ThemeTokens) -> Color {
        guard usesPhoneStyle else { return title == nil ? tokens.primaryText : tokens.conversationSecondaryText }
        return usesCondensedTitle ? tokens.conversationSecondaryText : tokens.conversationPrimaryText
    }
}

/// 紧凑工具栏只持有已经擦除的子控件，避免父 View 的泛型类型继续聚合多个
/// Menu/Popover。真正的复杂子树由 ComposerView 的独立非内联方法逐个构建。
struct CompactComposerToolbarShell: View {
    let leadingControls: AnyView
    let permissionControl: AnyView
    let submitControl: AnyView
    let stacksPermission: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if stacksPermission {
                permissionControl
            }
            HStack(spacing: 0) {
                leadingControls
                if !stacksPermission {
                    // 圆钮的可见边缘缩进 4pt，两个胶囊之间直接留 8pt。
                    permissionControl
                        .padding(.leading, 8)
                        .layoutPriority(1)
                }
                Spacer(minLength: 4)
                submitControl
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// 左侧控件保持固定类型，但视觉上各自成面；每个复杂控件先在独立栈帧里擦除，
/// 再传入这里组合，防止真机在收集泛型元数据时触发 __chkstk_darwin。
struct CompactComposerLeadingControlsShell: View {
    let addControl: AnyView
    let modelControl: AnyView
    let deliveryControl: AnyView?

    var body: some View {
        // 窄屏只允许模型名让位，两端的操作保持完整命中区。
        HStack(spacing: 4) {
            addControl
            modelControl
            if let deliveryControl {
                // 短模型与投递菜单共用一行时，把可压缩空间留给模型，避免「排队」只显示半截。
                deliveryControl.fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

enum PhoneComposerTrailingAction: Equatable {
    case voice
    case send
    case stop
}

enum PhoneTurnPresentation: Equatable {
    case stop
    case connecting
    case statusRow

    static func resolve(status: WebSocketStatus, readiness: ConversationReadiness?) -> Self {
        switch status {
        case .connected: return .stop
        case .connecting: return .connecting
        // 恢复会话收到回执后还需补历史，此时尚未开始订阅。真正的断线、重连和失败保留状态栏。
        case .disconnected where readiness == .sending: return .connecting
        default: return .statusRow
        }
    }
}

enum PhoneComposerPresentation {
    static let glassActionDiameter: CGFloat = 38
    static let bottomPadding: CGFloat = 8
    static let keyboardBottomPadding: CGFloat = 6
    static let minimumBottomScreenMargin: CGFloat = 38
    static let safeAreaThreshold: CGFloat = 64
    static let expandedTextInset: CGFloat = 12

    static var verticalInset: CGFloat {
        (ConversationMetrics.collapsedComposerHeight - ConversationMetrics.hitTarget) / 2
    }

    static func collapsedHeight(lineHeight: CGFloat) -> CGFloat {
        max(ConversationMetrics.hitTarget, ceil(lineHeight) + 12) + 2 * verticalInset
    }

    static func standaloneButtonInset(collapsedHeight: CGFloat) -> CGFloat {
        collapsedHeight + CompactBottomDockMetrics.interItemSpacing
    }

    /// 会话详情输入栏承接长正文阅读并频繁衔接键盘，与会话列表的悬浮底栏解耦：
    /// - 无键盘态不向下借用底部安全区，在常规 34pt 安全区机型上保留 4pt 正留白（距物理屏底 38pt），
    ///   让滚动正文在安全区内逐渐淡出；
    /// - 键盘弹出态保持紧凑 6pt 底距；无底部安全区、iPad 紧凑分屏或较大底部遮挡（> 64pt）时保持 8pt 正间距。
    static func dockBottomPadding(
        bottomSafeAreaInset: CGFloat,
        isKeyboardVisible: Bool
    ) -> CGFloat {
        guard !isKeyboardVisible else { return keyboardBottomPadding }
        guard bottomSafeAreaInset > 0, bottomSafeAreaInset <= safeAreaThreshold else {
            return bottomPadding
        }
        let targetPadding = minimumBottomScreenMargin - bottomSafeAreaInset
        return max(0, min(bottomPadding, targetPadding))
    }

    static func showsSingleLine(
        keyboardVisible: Bool?, isEditing: Bool, isComposing: Bool, draft: ComposerState,
        requiresAttention: Bool = false
    ) -> Bool {
        // 等系统移开软键盘，也等 TextKit 完成失焦和输入法提交，再收起空输入框。
        !requiresAttention && keyboardVisible == false && !isEditing && !isComposing
            && draft.draft.isEmpty && draft.attachments.isEmpty && !draft.voiceDraftNeedsReview
    }

    /// 仅在需要用户立即处理的只读原因、接管入口、电脑端等待确认或目标异常时撑开单行输入卡；
    /// 单纯正在电脑端运行（无接管入口且无等待确认/报错）及非阻断额度接近上限提示改在展开输入时通过状态托盘展示，
    /// 避免桌面端运行或额度偏高时让空闲会话一直呈展开态。
    static func needsAttention(
        hasSessionControlNotice: Bool,
        hasOwnershipNotice: Bool,
        hasWarningGoal: Bool,
        hasGoalError: Bool
    ) -> Bool {
        hasSessionControlNotice || hasOwnershipNotice || hasWarningGoal || hasGoalError
    }

    /// 电脑端持有提示是否需要主动撑开单行输入卡：
    /// 仅当存在可点击的接管入口、电脑端正在等待用户确认/输入或上次接管失败时才强制展开；
    /// 单纯正在电脑端运行保持单行，点击输入展开后仍可查看状态托盘。
    static func ownershipNoticeRequiresAttention(_ notice: SessionOwnershipNotice?) -> Bool {
        guard let notice else { return false }
        return notice.canTakeOver
            || notice.isTakingOver
            || notice.owner.waitingReason != nil
            || notice.failureMessage != nil
    }

    /// iPhone 右侧主按钮：运行中可停止优先显示停止，有可发送内容时平滑切换为发送箭头，空态为语音。
    static func trailingAction(
        canSubmitDraft: Bool,
        isStopPrimaryAction: Bool,
        isVoiceActive: Bool = false,
        preparingImages: Bool = false
    ) -> PhoneComposerTrailingAction {
        // 实时转写会在录音结束前产生可发送的草稿。保留结束录音按钮直到转写完成。
        if isVoiceActive { return .voice }
        if isStopPrimaryAction {
            return .stop
        }
        return canSubmitDraft || preparingImages ? .send : .voice
    }

    /// iPhone 常规输入态在占位符里带出当前工作区名，减少多工作区并行时的发错风险。
    static func contextualPlaceholder(
        defaultPlaceholder: String,
        targetName: String?,
        usesContextualPrompt: Bool
    ) -> String {
        guard usesContextualPrompt,
              let trimmed = targetName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return defaultPlaceholder
        }
        return L10n.format("ui.ask_context_value", trimmed)
    }
}

// ComposerView 的输入、语音和附件动作集中在这里；状态仍由主 View 持有，避免新增镜像 ViewModel。
extension ComposerView {
    var resolvedComposerPlaceholderText: String {
        let isDefaultInputMode = !composerState.isGoalModeSelected
            && !(composerTurnSettingsPolicy.allowsTurnSettingsEditing && composerState.isPlanModeSelected)
            && !canChooseRunningFollowUpDelivery
            && sessionStore.selectedThreadGoal == nil
        let sessionProject = sessionStore.selectedSession?.project.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetName = (sessionProject?.isEmpty == false ? sessionProject : nil)
            ?? sessionStore.selectedProject?.name
        return PhoneComposerPresentation.contextualPlaceholder(
            defaultPlaceholder: composerPlaceholderText,
            targetName: targetName ?? "Mimi Remote",
            usesContextualPrompt: phoneKeyboardVisible != nil && isDefaultInputMode
        )
    }
    func handlePhoneDetailActiveChange(_ isActive: Bool) {
        if isActive {
            sessionStore.activeComposerInstanceID = composerInstanceID
            restoreUnobservedQuote()
            return
        }
        if sessionStore.activeComposerInstanceID == composerInstanceID {
            sessionStore.activeComposerInstanceID = nil
        }
        isComposerTextEditing = false
        synchronizeComposerTextBeforeDraftScopeChange()
        sessionStore.saveObservedComposerDraft(composerState.draftSnapshot(), for: activeComposerDraftScope)
    }

    var collapsedPhoneCardHeight: CGFloat {
        PhoneComposerPresentation.collapsedHeight(lineHeight: composerUIFont.lineHeight)
    }

    var singleLinePhoneEditorHeight: CGFloat {
        collapsedPhoneCardHeight - 2 * PhoneComposerPresentation.verticalInset
    }

    var phoneTurnPresentation: PhoneTurnPresentation {
        let status = sessionStore.webSocketStatus
        let readiness = status == .disconnected
            ? sessionStore.selectedSession.map { sessionStore.conversationReadiness(for: $0) }
            : nil
        return PhoneTurnPresentation.resolve(status: status, readiness: readiness)
    }

    var phoneTrailingAction: PhoneComposerTrailingAction {
        PhoneComposerPresentation.trailingAction(
            canSubmitDraft: canSubmitDraft,
            isStopPrimaryAction: primaryComposerAction == .stopCurrentReply,
            isVoiceActive: isVoiceActive,
            preparingImages: isPreparingComposerImages
        )
    }

    func phoneTrailingActionControl(standalone: Bool) -> some View {
        let action = phoneTrailingAction
        let transition = AnyTransition.scale(scale: 0.85).combined(with: .opacity)
        return ZStack {
            switch action {
            case .voice:
                microphoneControlBox(standalone: standalone)
                    .transition(transition)
            case .stop where standalone:
                stopCurrentReplyButton(diameter: usesPhoneGlassDock ? PhoneComposerPresentation.glassActionDiameter : collapsedPhoneCardHeight)
                    .transition(transition)
            case .send where usesPhoneGlassDock:
                submitDraftButton(showLabels: false)
                    .transition(transition)
            case .send, .stop:
                submitControlBox()
                    .transition(transition)
            }
        }
        // 玻璃本身已经在回弹。旧图标应当立即消失，避免深浅相反的图标交叠。
        .animation(reduceMotion || usesPhoneGlassDock ? nil : composerMotionAnimation, value: action)
    }

    func integratedPhoneComposerCard(tokens: ThemeTokens) -> some View {
        let singleLine = PhoneComposerPresentation.showsSingleLine(
            keyboardVisible: phoneKeyboardVisible,
            isEditing: isComposerTextEditing,
            isComposing: isComposerTextComposing,
            draft: composerState,
            requiresAttention: phoneComposerNeedsAttention
        )
        return phoneCardContents(tokens: tokens, singleLine: singleLine)
            .tint(tokens.accent)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                if height > 0, abs(measuredPhoneComposerCardHeight - height) > 0.5 {
                    measuredPhoneComposerCardHeight = height
                }
            }
    }

    @ViewBuilder
    private func phoneCardContents(tokens: ThemeTokens, singleLine: Bool) -> some View {
        if usesPhoneGlassDock {
            glassPhoneComposerBox(tokens: tokens, idle: singleLine)
        } else {
            classicPhoneCard(tokens: tokens, singleLine: singleLine)
        }
    }

    private func classicPhoneCard(tokens: ThemeTokens, singleLine: Bool) -> some View {
        let shape = RoundedRectangle(
            cornerRadius: singleLine ? collapsedPhoneCardHeight / 2 : 26,
            style: .continuous
        )
        let buttonInset = singleLine
            ? PhoneComposerPresentation.standaloneButtonInset(collapsedHeight: collapsedPhoneCardHeight)
            : 0

        let card = VStack(alignment: .leading, spacing: 4) {
            if !singleLine {
                // 没有任务状态时不占行。模型与加号并排，编辑器始终位于同一个 HStack。
                composerStatusHeaderBox()
                    .transition(.opacity)
            }
            HStack(alignment: .top, spacing: 2) {
                // 编辑器始终留在同一位置，展开时只改变外壳和旁边的控件。
                integratedPhoneEditorBox(tokens: tokens, singleLine: singleLine)
                if singleLine {
                    if showsCollapsedPermissionWarning {
                        narrowPermissionControlBox(iconOnly: true)
                            .layoutPriority(1)
                    }
                } else {
                    // 将次要入口放到编辑行，模型和权限共用下排的横向空间。
                    phoneEditorAccessoriesBox()
                        .transition(.opacity)
                }
            }
            if !singleLine {
                expandedPhoneToolbarBox()
                    .transition(.opacity)
            }
        }
        .padding(.leading, singleLine ? 14 : 4)
        .padding(.trailing, singleLine ? (showsCollapsedPermissionWarning ? 6 : 14) : 4)
        .padding(.vertical, singleLine ? PhoneComposerPresentation.verticalInset : 4)
        .frame(maxWidth: .infinity, minHeight: singleLine ? ConversationMetrics.collapsedComposerHeight : nil)
        .modifier(composerCardSurfaceModifier(shape: shape, tokens: tokens))

        return ZStack(alignment: .bottomLeading) {
            card
                .padding(.horizontal, buttonInset)
                .overlay(alignment: .trailing) {
                    if singleLine {
                        phoneTrailingActionBox(standalone: true)
                    }
                }
            // 两种形态共用「+」的弹出面板锚点，面板里的搜索键盘不会把它移除。
            // 单行态独立悬浮在输入胶囊左侧，展开态收进底排工具栏左端，保持编辑器与底栏完整宽度。
            addContentControlBox(standalone: singleLine)
                .padding(.leading, singleLine ? 0 : 4)
                .padding(.bottom, singleLine ? 0 : 4)
        }
        .animation(reduceMotion ? nil : composerMotionAnimation, value: singleLine)
    }

    @ViewBuilder
    var addContentButton: some View {
        addContentButton(standalone: false)
    }

    @ViewBuilder
    func addContentButton(standalone: Bool) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let anchorSize = standalone ? collapsedPhoneCardHeight : ConversationMetrics.hitTarget
        // 保持整个按钮的命中区域，只把手机弹窗的定位框收窄到按钮顶部中点。
        let anchor: PopoverAttachmentAnchor = usesIntegratedPhoneComposer
            ? .rect(.rect(CGRect(x: (anchorSize - 1) / 2, y: -6, width: 1, height: 1)))
            : .rect(.bounds)
        ZStack {
            Button {
                showsAddContentPanel.toggle()
            } label: {
                if standalone {
                    Image(systemName: "plus")
                        .font(themeStore.uiFont(size: 19, weight: .medium))
                        .foregroundStyle(tokens.conversationPrimaryText)
                        .frame(width: anchorSize, height: anchorSize)
                        .background {
                            if !usesPhoneGlassDock {
                                Color.clear.modifier(composerCardSurfaceModifier(
                                    shape: Circle(), tokens: tokens, ignoresVoiceAccentBorder: true
                                ))
                            }
                        }
                        .contentShape(Circle())
                } else {
                    Image(systemName: "plus")
                        .font(themeStore.uiFont(size: 18, weight: .medium))
                        .foregroundStyle(tokens.conversationPrimaryText)
                        .composerCircle()
                        .frame(width: 44, height: 44)
                        // 让整个 44pt 标签都响应点按，包含中心的图标区域。
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .accessibilityLabel(L10n.text("ui.add_content"))
            .accessibilityIdentifier("composer.addContent")
            .help(L10n.text("ui.add_an_image_plugin_skill_or_shortcut_phrase"))
            .disabled(isRequestingCameraAuthorization)
        }
        // Popover 必须挂在不会参与按压缩放的固定锚点上；否则系统可能在 spring
        // 回弹途中读取 source rect，让箭头与“+”入口出现瞬时偏移。
        .frame(width: anchorSize, height: anchorSize)
        #if DEBUG
        .modifier(ComposerAddContentEntryTriggerRegistration(action: { showsAddContentPanel.toggle() }))
        #endif
        .popover(
            isPresented: $showsAddContentPanel,
            attachmentAnchor: anchor,
            arrowEdge: .bottom
        ) {
            let request = composerSkillRequest
            let manualTarget = manualSkillInputTarget
            let skills = enabledSkillShortcuts
            AddContentPanel(
                skillShortcuts: skills,
                pluginShortcuts: installedPluginShortcuts,
                capabilityErrorMessage: sessionStore.capabilityErrorMessage,
                isRefreshingCapabilities: sessionStore.isRefreshingCapabilities,
                showsPermissionSettings: false,  // 「+」只管加内容；窄档权限进「选项」（#835 D3）
                permissionModes: availablePermissionModes,
                selectedPermissionMode: composerState.permissionMode,
                showsAttachmentActions: RuntimeFeatureSupport.supportsAttachments(
                    for: composerRuntimeProvider
                ),
                showsSkillActions: RuntimeFeatureSupport.supportsSkills(
                    for: composerRuntimeProvider
                ),
                showsCameraAction: showsCameraAttachmentAction,
                showsInteractivePromptShortcut: sessionStore.appStore.allowsA2UIArtifact
                    && RuntimeFeatureSupport.appServerRuntimeProviders.contains(composerRuntimeProvider),
                usesFloatingGlass: composerUsesFloatingGlassSurface,
                selectedSkillPaths: selectedSkillPaths(in: skills),
                onPickFile: {
                    presentFileImporter()
                },
                onCapturePhoto: {
                    presentCameraAttachmentPicker()
                },
                onPickPhotos: {
                    presentPhotoLibraryPicker()
                },
                onToggleSkill: { skill in
                    guard canSelectCatalogSkill(skill, from: request) else { return }
                    toggleSkillAttachment(skill)
                },
                onManualAddSkill: {
                    showsAddContentPanel = false
                    presentManualSkillInput(for: manualTarget)
                },
                onPluginShortcut: { plugin in
                    composerState.insertPluginMention(plugin.presentationName)
                    clearVoiceTransientStatus()
                    showsAddContentPanel = false
                    UISelectionFeedbackGenerator().selectionChanged()
                },
                onRefreshCapabilities: {
                    Task { await sessionStore.refreshCapabilities(forceReload: true) }
                },
                onPermissionMode: { mode in
                    setPermissionMode(mode)
                },
                onShortcut: { shortcut in
                    composerState.insertShortcut(shortcut)
                    clearVoiceTransientStatus()
                    showsAddContentPanel = false
                },
                skillCatalog: composerClaudeSkillCatalog,
                onRefreshSkills: {
                    guard let request else { return }
                    Task { await refreshComposerSkillCatalog(request, forceReload: true) }
                }
            )
            .background {
                if usesIntegratedPhoneComposer {
                    AddContentPopoverMargins()
                        .allowsHitTesting(false)
                }
            }
            .environmentObject(themeStore)
            .environment(\.themeInterfaceStyle, themeStore.interfaceStyle)
            .onDisappear {
                consumePendingAddContentAction()
            }
            .presentationCompactAdaptation(
                horizontal: dynamicTypeSize.isAccessibilitySize ? .sheet : .popover,
                vertical: .sheet
            )
        }
    }

    var showsCameraAttachmentAction: Bool {
#if targetEnvironment(macCatalyst)
        false
#else
        true
#endif
    }

    // 悬浮控件底衬：与全局悬浮 chrome 同源，采用透明玻璃胶囊材质，
    // 保证语音状态与底部输入面板、顶栏悬浮控件属于同一套视觉语言。
    @ViewBuilder
    func composerFloatingControlBackground(tokens: ThemeTokens) -> some View {
        WorkbenchChromeMaterial(shape: Capsule(style: .continuous), tokens: tokens)
    }

    var composerContextControlsRow: some View {
        // 先用真实内容宽度参与工具栏排版。只有独占一行也放不下时才滚动，
        // 正常手势不经过 UIScrollView 的 delaysContentTouches（gh-408）。
        ViewThatFits(in: .horizontal) {
            composerContextControls.fixedSize()
            ScrollView(.horizontal) {
                composerContextControls
            }
            .scrollIndicators(.hidden)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func composerDisclosure(expanded: Bool) -> some View {
        Image(systemName: expanded ? "chevron.compact.down" : "chevron.compact.up")
            .font(themeStore.uiFont(size: 20, weight: .medium))
            .foregroundStyle(themeStore.tokens(for: colorScheme).conversationSecondaryText)
            .frame(width: ConversationMetrics.hitTarget, height: ConversationMetrics.hitTarget)
            .contentShape(Rectangle())
            .accessibilityHidden(true)
    }

    @ViewBuilder
    var collapseComposerButton: some View {
        if canCollapseIPadComposer {
            Button(action: collapseIPadComposer) {
                composerDisclosure(expanded: true)
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .accessibilityLabel(L10n.text("ui.collapse_input_box"))
            .accessibilityIdentifier("composer.collapse")
        }
    }

    private var composerContextControls: some View {
        HStack(spacing: 8) {
            if RuntimeFeatureSupport.supportsSkills(for: composerRuntimeProvider) {
                skillPickerButton
            }
            if composerTurnSettingsPolicy.allowsTurnSettingsEditing {
                permissionMenu
            }
        }
    }

    /// 整行均可展开。使用与展开态相同的正文起点、箭头尺寸和颜色。
    func collapsedIPadComposerCard(tokens: ThemeTokens) -> some View {
        Button(action: expandIPadComposer) {
            HStack(spacing: ConversationMetrics.composerSpacing) {
                Text(collapsedComposerText)
                    .font(themeStore.uiFont(size: typography.bodySize))
                    .foregroundStyle(composerState.draft.isEmpty ? tokens.conversationTertiaryText : tokens.conversationPrimaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 8)
                composerDisclosure(expanded: false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.expand_input_box"))
        .accessibilityValue(collapsedComposerText)
        .accessibilityIdentifier("composer.expand")
    }

    var selectedVoiceInputProvider: VoiceInputProvider {
        VoiceInputProvider.resolved(rawValue: voiceInputProviderRawValue)
    }

    var usesNarrowComposerLayout: Bool {
        composerTier == .narrow
    }

    var usesIntegratedPhoneComposer: Bool {
        phoneKeyboardVisible != nil && usesNarrowComposerLayout
    }

    var isIPadComposer: Bool {
#if targetEnvironment(macCatalyst)
        false
#else
        UIDevice.current.userInterfaceIdiom == .pad
#endif
    }

    /// iPad 可保留附件并收起；正在录音、转写、等待语音确认或 Skill 自动完成时，
    /// 必须继续展示完整编辑器，避免移除 UITextView 破坏进行中的输入上下文。
    var canCollapseIPadComposer: Bool {
        isIPadComposer && !usesNarrowComposerLayout &&
            !composerState.voiceDraftNeedsReview &&
            !isVoicePressActive &&
            !voiceInput.isPreparing &&
            !voiceInput.isRecording &&
            !isVoiceTranscribing &&
            activeSkillQuery == nil
    }

    var usesCollapsedIPadComposer: Bool {
        (isComposerCollapsed || isExternalQuestionFieldEditing) && canCollapseIPadComposer
    }

    var collapsedComposerText: String {
        let text = composerState.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? composerPlaceholderText : text
    }

    func expandIPadComposer() {
        guard isIPadComposer else { return }
        let selection = composerTextSubmitBridge.consumeCollapsedSelection(contentRevision: composerState.contentRevision)
        expandComposer(restoring: selection)
    }

    func expandComposer(restoring selection: ComposerLayoutSelection? = nil) {
        if isExternalQuestionFieldEditing {
            isExternalQuestionFieldEditing = false
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        isComposerCollapsed = false
        // 焦点请求只服务于这一次“点开输入框”；UITextView 消费后会清空 token，
        // 后续因附件或语音状态重建完整输入框时不会再次误弹键盘。
        let requestID = UUID()
        composerTextFocusRequestID = requestID
        if let selection {
            composerTextSubmitBridge.pendingLayoutSelection = .init(
                requestID: requestID, revision: composerTextExternalRevision,
                selection: selection, store: sessionStore
            )
        }
    }

    func collapseIPadComposer() {
        guard canCollapseIPadComposer else { return }
        collapseComposer()
    }

    func collapseComposer() {
        // 先记住同一篇已确认的草稿位置。仅在主动点开预览且正文没有变动时交还选区。
        composerTextSubmitBridge.rememberSelectionBeforeCollapse(
            lease: sessionStore.currentSelectionLease(), contentRevision: composerState.contentRevision
        )
        // 先让输入法提交 marked text，再把最终文本同步回草稿；折叠只改变展示，不丢编辑状态。
        composerTextSubmitBridge.resignFirstResponder()
        synchronizeComposerTextBeforeDraftScopeChange()
        composerTextSubmitBridge.prepareForRemoval(text: composerState.draft)
        activeSkillQuery = nil
        isComposerCollapsed = true
    }

    func resetPhoneComposerAfterSubmit() {
        guard usesNarrowComposerLayout else { return }
        // 先同步清空 UIKit 文本，避免结束编辑的回调写回旧草稿。玻璃输入栏保留原有焦点。
        composerTextExternalRevision += 1
        composerTextSubmitBridge.resetTextAfterSubmit(to: composerState.draft, keepingFocus: usesPhoneGlassDock)
        measuredComposerTextHeight = 0
        activeSkillQuery = nil
        if usesPhoneGlassDock {
            pulsePhoneGlass(.submit)
        } else if phoneKeyboardVisible != nil {
            isComposerTextEditing = false
        }
    }

    @ViewBuilder
    var voiceErrorMessage: some View {
        if let errorMessage = voiceInput.errorMessage {
            ComposerVoiceErrorRow(
                message: errorMessage,
                isTranscribing: isVoiceTranscribing,
                retry: retryableVoiceTranscription == nil ? nil : { retryVoiceTranscription() },
                useCodex: selectedVoiceInputProvider == .apple ? {
                    voiceInputProviderRawValue = VoiceInputProvider.codex.rawValue
                    clearVoiceTransientStatus()
                } : nil,
                dismiss: { clearVoiceTransientStatus() }
            )
        }
    }

    @ViewBuilder
    var voiceNoticeMessage: some View {
        if let noticeMessage = voiceInput.noticeMessage {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle")
                Text(noticeMessage)
                    .lineLimit(2)
            }
            .font(themeStore.uiFont(.caption))
            .foregroundStyle(themeStore.tokens(for: colorScheme).accent)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    var pendingApprovalAction: some View {
        if let session = sessionStore.selectedSession {
            let approvalMaximumHeight = phoneConversationAvailableHeight.map { availableHeight in
                PhoneApprovalCardLayout.maximumCardHeight(
                    availableDetailHeight: availableHeight,
                    measuredComposerHeight: measuredPhoneComposerCardHeight > 0
                        ? measuredPhoneComposerCardHeight
                        : collapsedPhoneCardHeight,
                    keyboardVisible: phoneKeyboardVisible == true
                )
            }
            let mainApproval = session.pendingApproval.flatMap { approval -> ApprovalSummary? in
                let owner = approval.owningSessionID ?? session.id
                return owner == session.id ? approval : nil
            }
            // Keep the observer mounted, but do not add an empty stack to the
            // composer: even a zero-height row reserves inter-item spacing.
            if !sessionStore.isSelectedSessionObserving, let approval = mainApproval {
                PendingApprovalActionCard(
                    approval: approval,
                    runtimePresentation: SessionRuntimePresentation(session: session),
                    isSendingDecision: sessionStore.isApprovalDecisionPending(approval),
                    onDecision: { decision in
                        sessionStore.decideApproval(approval, decision: decision)
                    }
                )
                .environment(\.phoneApprovalMaximumHeight, approvalMaximumHeight)
                .accessibilityIdentifier("approval.mainSessionCard")
            }
            SubagentApprovalCards(parent: session.id, contextStore: sessionStore.contextStore)
                .environment(\.phoneApprovalMaximumHeight, approvalMaximumHeight)
        }
    }

    @ViewBuilder
    var pendingUserInputAction: some View {
        if !sessionStore.isSelectedSessionObserving,
           let session = sessionStore.selectedSession,
           let request = session.pendingUserInput {
            let runtimePresentation = SessionRuntimePresentation(session: session)
            if let member = request.sourceMemberID {
                MemberQuestionAttribution(parent: session.id, member: member)
                    .environmentObject(sessionStore.contextStore)
            }
            if usesNarrowComposerLayout {
                PendingUserInputResumeButton(
                    request: request,
                    runtimePresentation: runtimePresentation,
                    isSubmitting: sessionStore.isUserInputResponsePending(request),
                    action: { presentPendingUserInputSheet(request) }
                )
            } else {
                PendingUserInputActionCard(
                    request: request,
                    runtimePresentation: runtimePresentation,
                    isSubmitting: sessionStore.isUserInputResponsePending(request),
                    draft: pendingUserInputDraftBinding(for: request),
                    onCancel: { sessionStore.respondToUserInput(request, answers: nil) },
                    onSubmit: { answers in
                        sessionStore.respondToUserInput(request, answers: answers)
                    }
                )
                .id(PendingUserInputPresentation.id(for: request))
            }
        }
    }

    var pendingUserInputSelectionIdentity: PendingUserInputSelectionIdentity {
        let requestPresentationID = sessionStore.selectedSession?.pendingUserInput.map {
            PendingUserInputPresentation.id(for: $0)
        }
        return PendingUserInputSelectionIdentity(
            sessionID: sessionStore.selectedSessionID,
            requestPresentationID: requestPresentationID
        )
    }

    func pendingUserInputDraftBinding(for request: AgentUserInputRequest) -> Binding<PendingUserInputDraft> {
        let id = PendingUserInputPresentation.id(for: request)
        return Binding(
            get: { pendingUserInputFormState.activePresentationID == id ? pendingUserInputFormState.draft : .init() },
            set: { draft in
                guard pendingUserInputFormState.activePresentationID == id,
                      sessionStore.selectedSession?.pendingUserInput == request else { return }
                pendingUserInputFormState.draft = draft
                persistPendingUserInputFormState()
            }
        )
    }

    func restorePendingUserInputFormStateFromCache() {
        pendingUserInputFormState = sessionStore.pendingUserInputFormStateCache
    }

    func persistPendingUserInputFormState() {
        sessionStore.pendingUserInputFormStateCache = pendingUserInputFormState
    }

    func synchronizePendingUserInputPresentation(
        previous: PendingUserInputSelectionIdentity?,
        current: PendingUserInputSelectionIdentity
    ) {
        if pendingUserInputFormState.resetIfSessionChanged(
            from: previous?.sessionID,
            to: current.sessionID
        ) {
            // 会话切换意味着表单语境已经变化，旧选择不能带入另一条 thread。
            persistPendingUserInputFormState()
            presentedPendingUserInput = nil
        }

        guard !sessionStore.isSelectedSessionObserving,
              let request = sessionStore.selectedSession?.pendingUserInput
        else {
            // 乐观提交会暂时移除请求。保留 draft 和 identity，异步失败恢复同一请求时
            // 可以自动重开并继续填写；真正的新请求会在下面按新 identity 重置。
            presentedPendingUserInput = nil
            return
        }

        guard let session = sessionStore.selectedSession else {
            return
        }
        let presentation = PendingUserInputPresentation(
            request: request,
            runtimePresentation: SessionRuntimePresentation(session: session)
        )
        guard presentation.id == current.requestPresentationID else {
            return
        }
        presentedPendingUserInput = pendingUserInputFormState.synchronize(
            presentation, narrow: usesNarrowComposerLayout, presented: presentedPendingUserInput
        )
        persistPendingUserInputFormState()
    }

    func presentPendingUserInputSheet(_ request: AgentUserInputRequest) {
        guard let session = sessionStore.selectedSession, session.pendingUserInput == request,
              !sessionStore.isSelectedSessionObserving else {
            return
        }
        let presentation = PendingUserInputPresentation(
            request: request,
            runtimePresentation: SessionRuntimePresentation(session: session)
        )
        pendingUserInputFormState.activate(presentation.id)
        persistPendingUserInputFormState()
        presentedPendingUserInput = presentation
    }

    @ViewBuilder
    func sendButton(showLabels: Bool) -> some View {
        Group {
            if primaryComposerAction == .stopCurrentReply {
                stopCurrentReplyButton()
                    .transition(.scale(scale: 0.88).combined(with: .opacity))
            } else {
                submitDraftButton(showLabels: showLabels)
                    .transition(.scale(scale: 0.88).combined(with: .opacity))
            }
        }
        .animation(composerMotionAnimation, value: primaryComposerAction)
    }

    func submitDraftButton(showLabels: Bool) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let isGoalMode = composerState.isGoalModeSelected
        let isPlanMode = composerTurnSettingsPolicy.allowsTurnSettingsEditing
            && composerState.isPlanModeSelected
        let isGuidedFollowUp = !isGoalMode && !isPlanMode && canUseGuidedFollowUp && guidedFollowUpEnabled
        let title: String
        if composerState.voiceDraftNeedsReview {
            title = isGoalMode ? L10n.text("ui.confirm_target") : isPlanMode ? L10n.text("ui.confirm_plan") : isGuidedFollowUp ? L10n.text("ui.confirm_boot") : L10n.text("ui.confirm_sending")
        } else {
            title = isGoalMode ? L10n.text("ui.send_target") : isPlanMode ? L10n.text("ui.generate_plan") : isGuidedFollowUp ? L10n.text("ui.guide") : L10n.text("ui.send")
        }
        let usesPhonePrimaryStyle = !showLabels  // 所有档位统一实心圆 ↑ / ■（#835 D5）
        let standardSendSymbol = usesPhonePrimaryStyle ? "arrow.up" : "paperplane.fill"
        let symbol = composerState.voiceDraftNeedsReview ? "checkmark.circle.fill" : (isGoalMode ? "target" : isPlanMode ? "list.clipboard" : isGuidedFollowUp ? "text.bubble.fill" : standardSendSymbol)
        let enabled = canSubmitDraft
        let cornerRadius: CGFloat = showLabels ? 12 : 22
        let foreground: Color = enabled
            ? tokens.primaryActionForeground
            : (usesPhonePrimaryStyle ? tokens.composerInactiveActionForeground : tokens.tertiaryText)
        let fill: Color = enabled
            ? tokens.primaryAction
            : (usesPhonePrimaryStyle ? tokens.composerInactiveActionSurface : .clear)

        // 自绘成与“按住说话”同高同圆角的实心主按钮，让语音/发送成为右侧一组协调的主操作，
        // 而不是一个系统 prominent 小按钮配一个自定义大胶囊那种割裂感。
        return Button {
            submitDraft()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(
                        themeStore.uiFont(
                            size: usesPhonePrimaryStyle ? 17 : 16,
                            weight: usesPhonePrimaryStyle ? .semibold : .bold
                        )
                    )
                if showLabels {
                    Text(title)
                        .font(themeStore.uiFont(.callout, weight: .semibold))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(foreground)
            .frame(height: usesPhoneGlassDock ? collapsedPhoneCardHeight : 44)
            .padding(.horizontal, showLabels ? 18 : 0)
            .frame(minWidth: usesPhoneGlassDock ? collapsedPhoneCardHeight : 44)
            .background {
                if usesPhoneGlassDock {
                    let diameter = PhoneComposerPresentation.glassActionDiameter
                    Circle().fill(fill).frame(width: diameter, height: diameter)
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(fill)
                        .padding(4)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(ComposerSubmitButtonStyle(
            reduceMotion: reduceMotion,
            pulse: animatesPhoneGlass ? phoneComposerPulse : nil
        ))
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!enabled)
        .accessibilityLabel(isGoalMode ? L10n.text("ui.send_target_task") : (composerState.voiceDraftNeedsReview ? L10n.text("ui.confirm_sending_voice_draft") : L10n.text("ui.send")))
        .accessibilityIdentifier("composer.send")
    }

    func stopCurrentReplyButton(diameter: CGFloat = 36) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let enabled = canInterruptSelectedSession
        let connecting = usesPhoneGlassDock && phoneTurnPresentation == .connecting
        let hitSize = usesPhoneGlassDock ? collapsedPhoneCardHeight : ConversationMetrics.hitTarget
        let stopping = sessionStore.isStoppingSelectedTurn

        return Button {
            sessionStore.interruptSelectedTurn()
        } label: {
            ZStack {
                Circle()
                    .fill(tokens.primaryText)
                    .frame(width: diameter, height: diameter)
                if stopping {
                    ProgressView()
                        .controlSize(.small)
                        .tint(tokens.inputBackground)
                } else if connecting {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(tokens.inputBackground)
                } else {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(tokens.inputBackground)
                        .frame(width: 11, height: 11)
                }
            }
            .frame(minWidth: hitSize, minHeight: hitSize)
            .contentShape(Circle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .disabled(!enabled)
        .opacity(enabled || stopping ? 1 : 0.52)
        .accessibilityLabel(stopping ? L10n.text("ui.stopping_current_reply")
            : L10n.text(connecting ? "ui.connecting" : "ui.stop_current_reply"))
        .accessibilityHint(stopping || connecting ? "" : L10n.text("ui.stop_current_reply_hint"))
        .accessibilityIdentifier("composer.stopCurrentReply")
    }

    var permissionTitle: String {
        let baseTitle: String
        switch ComposerPermissionMenuLabel.resolve(
            preservesThreadSettings: composerState.turnOptions.preservesThreadPermissionSettings,
            selectedMode: composerState.permissionMode,
            selectedProfileID: selectedPermissionProfileID,
            activeProfileID: activePermissionProfile?.id
        ) {
        case .inherited:
            baseTitle = L10n.text("ui.follow_the_current_thread_permissions")
        case .sessionProfile(let id):
            baseTitle = L10n.format("ui.session_permission_settings_value", permissionDisplayName(for: id))
        case .nextMode(let mode):
            baseTitle = L10n.format("ui.next_turn_permission_value", mode.title)
        case .nextProfile(let id):
            baseTitle = L10n.format("ui.next_turn_permission_value", permissionDisplayName(for: id))
        }
        if !composerState.turnOptions.preservesThreadPermissionSettings,
           let activeProfileID = activePermissionProfile?.id {
            let activeSummary = L10n.format(
                "ui.session_permission_settings_value",
                permissionDisplayName(for: activeProfileID)
            )
            return "\(activeSummary) · \(baseTitle)"
        }
        return baseTitle
    }

    var permissionTint: Color {
        if composerState.turnOptions.preservesThreadPermissionSettings {
            guard let activeProfileID = activePermissionProfile?.id else {
                return themeStore.tokens(for: colorScheme).conversationSecondaryText
            }
            guard let mode = ComposerPermissionMode(builtInPermissionProfileID: activeProfileID) else {
                return themeStore.tokens(for: colorScheme).accent
            }
            return permissionTint(for: mode)
        }
        return selectedPermissionProfileID == nil
            ? permissionTint(for: composerState.permissionMode)
            : themeStore.tokens(for: colorScheme).accent
    }

    func permissionTint(for mode: ComposerPermissionMode) -> Color {
        switch mode {
        case .requestApproval:
            return themeStore.tokens(for: colorScheme).accent
        case .acceptEdits:
            return themeStore.tokens(for: colorScheme).accent
        case .readOnly:
            return .secondary
        case .autoApprove:
            return themeStore.tokens(for: colorScheme).success
        case .fullAccess:
            // 宽档卡片在 GlassEffectContainer 里。系统 `.red` 在离屏快照会收成黑色，
            // 实机仍是红。这里用旧基线已经录到的 sRGB。iPhone 集成底栏继续用系统红。
            if phoneKeyboardVisible != nil {
                return .red
            }
            return Color(.sRGB, red: 1, green: 66.0 / 255.0, blue: 69.0 / 255.0, opacity: 1)
        }
    }

    private func permissionDisplayName(for profileID: String) -> String {
        ComposerPermissionMode(builtInPermissionProfileID: profileID)?.title ?? profileID
    }

    var composerMinHeight: CGFloat {
        let minimum = ComposerTextLayoutPolicy.minimumHeight(
            isPhone: usesNarrowComposerLayout,
            fontLineHeight: composerUIFont.lineHeight
        )
        return usesIntegratedPhoneComposer ? max(ConversationMetrics.hitTarget, minimum) : minimum
    }

    var composerMaxHeight: CGFloat {
        ComposerTextLayoutPolicy.maximumHeight(
            isPhone: usesNarrowComposerLayout,
            usesCompactMetrics: usesCompactComposerMetrics,
            fontLineHeight: composerUIFont.lineHeight
        )
    }

    var composerTextHeight: CGFloat {
        if usesCollapsedComposerTextHeight {
            return composerMinHeight
        }
        let measured = measuredComposerTextHeight > 0 ? measuredComposerTextHeight : composerMinHeight
        return min(max(measured, composerMinHeight), composerMaxHeight)
    }

    var usesCollapsedComposerTextHeight: Bool {
        // 清空草稿时忽略 UIKit 上一次测得的长文本高度，立即回到稳定的起始画布。
        composerState.isEmpty && !composerState.voiceDraftNeedsReview
    }

    var composerCardPadding: CGFloat {
        usesCompactComposerMetrics ? 12 : 14
    }

    var composerCardSpacing: CGFloat {
        ConversationMetrics.composerSpacing
    }

    var composerInputSize: CGFloat {
        typography.composerSize(phone: usesIntegratedPhoneComposer)
    }

    var composerUIFont: UIFont {
        let size = themeStore.scaledFontSize(composerInputSize)
        let base = UIFont.systemFont(ofSize: size)
        let design: UIFontDescriptor.SystemDesign
        switch themeStore.uiFontPreset {
        case .system:
            return base
        case .rounded:
            design = .rounded
        case .serif:
            design = .serif
        }
        guard let descriptor = base.fontDescriptor.withDesign(design) else {
            return base
        }
        return UIFont(descriptor: descriptor, size: size)
    }

    func beginHoldToTalk() {
        guard !isVoicePressActive &&
            !voiceInput.isPreparing &&
            !voiceInput.isRecording &&
            !isVoiceTranscribing &&
            voiceTranscriptionTask == nil
        else {
            return
        }
        clearVoiceTransientStatus()
        isVoicePressActive = true
        composerState.beginVoiceInput()
        let context = VoiceTranscriptionContext(sessionID: sessionStore.selectedSessionID)
        activeVoiceTranscriptionContext = context
        if selectedVoiceInputProvider == .apple, #available(iOS 26.0, *) {
            voiceInput.startAppleTranscription(
                locale: .autoupdatingCurrent,
                onTranscript: { transcript in
                    guard isVoiceTranscriptionContextCurrent(context) else { return }
                    composerState.applyRealtimeVoiceTranscript(transcript)
                },
                onFinish: {
                    isVoicePressActive = false
                    isVoiceTranscribing = false
                    if activeVoiceTranscriptionContext == context {
                        activeVoiceTranscriptionContext = nil
                    }
                    composerState.endVoiceInput()
                }
            )
            return
        }
        voiceInput.start { recording in
            isVoicePressActive = false
            guard let recording else {
                if activeVoiceTranscriptionContext == context {
                    activeVoiceTranscriptionContext = nil
                }
                composerState.endVoiceInput()
                return
            }
            guard isVoiceTranscriptionContextCurrent(context) else {
                try? FileManager.default.removeItem(at: recording.fileURL)
                composerState.endVoiceInput()
                return
            }
            voiceTranscriptionTask = Task {
                await transcribeVoiceRecording(recording, context: context)
            }
        }
    }

    func endHoldToTalk() {
        guard isVoicePressActive || voiceInput.isPreparing || voiceInput.isRecording else {
            return
        }
        let releasedBeforeRecording = voiceInput.isPreparing && !voiceInput.isRecording
        isVoicePressActive = false
        if releasedBeforeRecording {
            // 点按模式下第二次点按发生在权限/录音准备期间，按取消处理，避免空录音进入转写。
            voiceInput.cancel()
            activeVoiceTranscriptionContext = nil
            composerState.endVoiceInput()
            return
        }
        if selectedVoiceInputProvider == .apple, #available(iOS 26.0, *) {
            // Apple 在录音过程中已持续写入草稿；停止后只等待最后一个稳定结果。
            isVoiceTranscribing = true
        }
        voiceInput.stop()
    }

    func toggleVoiceInput() {
        switch VoiceInputToggleAction.resolve(
            isPressActive: isVoicePressActive,
            isPreparing: voiceInput.isPreparing,
            isRecording: voiceInput.isRecording,
            isTranscribing: isVoiceTranscribing
        ) {
        case .start:
            beginHoldToTalk()
        case .end:
            endHoldToTalk()
        case .ignore:
            break
        }
    }

    func toggleVoiceInputFromKeyboard() {
        toggleVoiceInput()
    }

    @MainActor
    func clearVoiceTransientStatus() {
        retryableVoiceTranscription = nil
        voiceInput.setErrorMessage(nil)
        voiceInput.setNoticeMessage(nil)
    }

    @MainActor
    func cancelVoiceInteraction(clearStatus: Bool) {
        // 切会话、离开页面或发送草稿时取消当前录音/转写；旧请求即使晚返回，也不能写入新会话的输入框。
        voiceTranscriptionTask?.cancel()
        voiceTranscriptionTask = nil
        activeVoiceTranscriptionContext = nil
        if isVoicePressActive || voiceInput.isPreparing || voiceInput.isRecording || isVoiceTranscribing {
            voiceInput.cancel()
        }
        isVoicePressActive = false
        isVoiceTranscribing = false
        composerState.endVoiceInput()
        if clearStatus {
            clearVoiceTransientStatus()
        }
    }

    func isVoiceTranscriptionContextCurrent(_ context: VoiceTranscriptionContext) -> Bool {
        activeVoiceTranscriptionContext == context && sessionStore.selectedSessionID == context.sessionID
    }

    @MainActor
    func autoDismissVoiceErrorIfNeeded(_ message: String?) async {
        guard let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let delay = voiceErrorAutoDismissDelaySeconds(for: message)
        try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
        guard !Task.isCancelled,
              voiceInput.errorMessage == message,
              !isVoiceTranscribing else {
            return
        }
        clearVoiceTransientStatus()
    }

    func voiceErrorAutoDismissDelaySeconds(for message: String) -> UInt64 {
        if let retryAfter = Self.retryAfterSeconds(from: message) {
            // 429/临时不可用会给出 retry-after；提示至少保留到可重试窗口之后，
            // 但也设上限，避免底部红条永久占位。
            return UInt64(min(max(retryAfter + 5, 12), 45))
        }
        return 12
    }

    @MainActor
    func transcribeVoiceRecording(
        _ recording: VoiceRecordingResult,
        context: VoiceTranscriptionContext
    ) async {
        guard isVoiceTranscriptionContextCurrent(context) else {
            try? FileManager.default.removeItem(at: recording.fileURL)
            return
        }
        isVoiceTranscribing = true
        retryableVoiceTranscription = nil
        voiceInput.setErrorMessage(nil)
        var retryCandidate: RetryableVoiceTranscription?
        defer {
            if isVoiceTranscriptionContextCurrent(context) {
                isVoiceTranscribing = false
                activeVoiceTranscriptionContext = nil
                voiceTranscriptionTask = nil
                composerState.endVoiceInput()
            }
            try? FileManager.default.removeItem(at: recording.fileURL)
        }
        do {
            async let dataTask = Self.voiceRecordingData(recording.fileURL)
            async let durationTask = Self.safeVoiceRecordingDuration(recording.fileURL)
            let data = try await dataTask
            let assetDuration = await durationTask
            try Task.checkCancellation()
            guard isVoiceTranscriptionContextCurrent(context) else {
                return
            }
            let usableDuration = max(recording.recordedDuration, assetDuration)
            if data.count < 1_024 || usableDuration < Self.minimumUsableVoiceDuration {
                voiceInput.setErrorMessage(shortVoiceRecordingMessage(recording: recording, usableDuration: usableDuration))
                return
            }
            retryCandidate = RetryableVoiceTranscription(
                filename: recording.fileURL.lastPathComponent,
                contentType: "audio/mp4",
                audioData: data,
                recordedDuration: usableDuration,
                pressDuration: recording.pressDuration,
                sessionID: context.sessionID
            )
            let response = try await sessionStore.transcribeVoice(
                filename: recording.fileURL.lastPathComponent,
                contentType: "audio/mp4",
                audioData: data,
                language: VoiceTranscriptionDefaults.languageCode
            )
            try Task.checkCancellation()
            guard isVoiceTranscriptionContextCurrent(context) else {
                return
            }
            composerState.applyVoiceTranscript(response.text)
            retryableVoiceTranscription = nil
        } catch is CancellationError {
            retryableVoiceTranscription = nil
        } catch {
            voiceInput.setErrorMessage(userFacingVoiceTranscriptionError(error, recording: recording))
            if let retryCandidate, Self.isRetryableVoiceTranscriptionError(error) {
                // 临时上游错误时保留这次录音的内存副本，用户点一次即可重发；
                // 成功、录音过短、权限错误等场景不保留，避免错误按钮误导用户。
                retryableVoiceTranscription = retryCandidate
            } else {
                retryableVoiceTranscription = nil
            }
        }
    }

    func retryVoiceTranscription() {
        guard let retryableVoiceTranscription, !isVoiceTranscribing, voiceTranscriptionTask == nil else {
            return
        }
        guard retryableVoiceTranscription.sessionID == sessionStore.selectedSessionID else {
            self.retryableVoiceTranscription = nil
            voiceInput.setErrorMessage(L10n.text("ui.the_session_has_been_switched_please_record_again"))
            return
        }
        let context = VoiceTranscriptionContext(sessionID: retryableVoiceTranscription.sessionID)
        activeVoiceTranscriptionContext = context
        voiceTranscriptionTask = Task {
            await transcribeCachedVoiceRecording(retryableVoiceTranscription, context: context)
        }
    }

    @MainActor
    func transcribeCachedVoiceRecording(_ cached: RetryableVoiceTranscription, context: VoiceTranscriptionContext) async {
        guard isVoiceTranscriptionContextCurrent(context) else {
            return
        }
        isVoiceTranscribing = true
        composerState.beginVoiceInput()
        voiceInput.setErrorMessage(nil)
        defer {
            if isVoiceTranscriptionContextCurrent(context) {
                isVoiceTranscribing = false
                activeVoiceTranscriptionContext = nil
                voiceTranscriptionTask = nil
                composerState.endVoiceInput()
            }
        }
        do {
            let response = try await sessionStore.transcribeVoice(
                filename: cached.filename,
                contentType: cached.contentType,
                audioData: cached.audioData,
                language: VoiceTranscriptionDefaults.languageCode
            )
            try Task.checkCancellation()
            guard isVoiceTranscriptionContextCurrent(context) else {
                return
            }
            composerState.applyVoiceTranscript(response.text)
            if retryableVoiceTranscription?.id == cached.id {
                retryableVoiceTranscription = nil
            }
            voiceInput.setNoticeMessage(L10n.text("ui.the_voice_has_been_re_transcribed_please_confirm"))
        } catch is CancellationError {
            if retryableVoiceTranscription?.id == cached.id {
                retryableVoiceTranscription = nil
            }
        } catch {
            voiceInput.setErrorMessage(userFacingVoiceTranscriptionError(error))
            if Self.isRetryableVoiceTranscriptionError(error) {
                retryableVoiceTranscription = cached
            } else if retryableVoiceTranscription?.id == cached.id {
                retryableVoiceTranscription = nil
            }
        }
    }

    nonisolated static func voiceRecordingData(_ url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try Data(contentsOf: url)
        }.value
    }

    nonisolated static func safeVoiceRecordingDuration(_ url: URL) async -> TimeInterval {
        (try? await voiceRecordingDuration(url)) ?? 0
    }

    func shortVoiceRecordingMessage(recording: VoiceRecordingResult, usableDuration: TimeInterval) -> String {
        // 区分“用户真的很快松手”和“按住了但录音器实际采样很短”，避免把启动延迟误报成没按够 1 秒。
        if recording.pressDuration >= 0.9 && usableDuration < Self.minimumUsableVoiceDuration {
            return L10n.text("ui.the_microphone_starts_slowly_the_sound_just_recorded")
        }
        return L10n.text("ui.the_press_is_a_bit_short_please_hold")
    }

    nonisolated static func voiceRecordingDuration(_ url: URL) async throws -> TimeInterval {
        let asset = AVURLAsset(url: url)
        let seconds = CMTimeGetSeconds(try await asset.load(.duration))
        return seconds.isFinite && seconds > 0 ? seconds : 0
    }

    func userFacingVoiceTranscriptionError(_ error: Error, recording: VoiceRecordingResult? = nil) -> String {
        var message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {
            return L10n.text("ui.voice_transcription_failed_please_try_again_later")
        }
        if message.contains("没有识别到语音内容") || message.contains("按住说话至少 1 秒") {
            if let recording, recording.pressDuration >= 0.9 {
                return L10n.text("ui.no_clear_voice_is_recognized_please_move_closer")
            }
            return L10n.text("ui.no_clear_voice_was_recognized_please_hold_down")
        }
        if Self.isTemporaryUnavailableVoiceErrorMessage(message) {
            if let seconds = Self.retryAfterSeconds(from: message) {
                return L10n.plural("ui.speech_retry_seconds_count", count: seconds)
            }
            return L10n.text("ui.speech_transcription_is_currently_unavailable_please_try_again_9e0e4eee")
        }
        if Self.isTimeoutVoiceErrorMessage(message) {
            return L10n.text("ui.the_speech_transcription_request_timed_out_please_try")
        }
        if let urlError = error as? URLError {
            let failure = UserFacingError(urlError)
            switch failure.category {
            case .offline:
                // 转写需要用户主动重试，沿用提示恢复网络后再试的文案。
                message = L10n.text("ui.connection_diagnosis_no_network")
            case .hostUnreachable, .connectionLost:
                message = failure.message
            default:
                break
            }
        } else if case AgentAPIError.server(_, let serverMessage) = error,
                  let readable = Self.readableVoiceTranscriptionServerMessage(serverMessage) {
            message = readable
        } else {
            // 协议包装、HTTP 状态和解码细节只留给诊断；输入框复用统一的错误分类文案。
            message = UserFacingError(error).message
        }
        return L10n.format("ui.speech_transcription_failed", message)
    }

    nonisolated static func readableVoiceTranscriptionServerMessage(_ rawMessage: String) -> String? {
        let message = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if message == "Codex 在 Mimi 中已关闭，语音转写不可用" {
            return L10n.text("ui.voice_transcription_codex_disabled")
        }
        if message.hasPrefix("未找到 Codex 登录态，") {
            return L10n.text("ui.voice_transcription_codex_login_missing")
        }
        // 电脑端的登录指引是中文，按已知原因提供当前语言的操作提示，避免把普通上游错误也当作登录失败。
        if message.hasPrefix("Codex 登录态已过期，") || message.hasPrefix("Codex 登录态已失效，")
            || message.hasPrefix("Codex 登录态缺少 access_token，") || message.hasPrefix("当前 Codex 不是 ChatGPT 登录模式，") {
            return L10n.text("ui.voice_transcription_codex_sign_in")
        }
        return nil
    }

    nonisolated static func isRetryableVoiceTranscriptionError(_ error: Error) -> Bool {
        if let apiError = error as? AgentAPIError,
           case AgentAPIError.server(let status, let message) = apiError {
            if isNonRetryableVoiceErrorMessage(message) {
                return false
            }
            if status == 408 || status == 429 {
                return true
            }
            if status == 500 || status == 502 || status == 503 || status == 504 {
                return true
            }
            return isTemporaryUnavailableVoiceErrorMessage(message) || isTimeoutVoiceErrorMessage(message)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet, .dnsLookupFailed:
                return true
            default:
                break
            }
        }
        let message = error.localizedDescription
        if isNonRetryableVoiceErrorMessage(message) {
            return false
        }
        return isTemporaryUnavailableVoiceErrorMessage(message) || isTimeoutVoiceErrorMessage(message)
    }

    nonisolated static func isNonRetryableVoiceErrorMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("codex login")
            || message.contains("登录态已失效")
            || message.contains("麦克风权限")
            || message.contains("没有识别到语音内容")
            || message.contains("按住说话至少")
    }

    nonisolated static func isTemporaryUnavailableVoiceErrorMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("http 429")
            || lower.contains("429")
            || lower.contains("temporarily unavailable")
            || lower.contains("retry_after")
            || lower.contains("rate limit")
            || lower.contains("try again")
            || message.contains("暂不可用")
            || message.contains("稍后重试")
    }

    nonisolated static func isTimeoutVoiceErrorMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("timed out")
            || lower.contains("timeout")
            || message.contains("超时")
    }

    nonisolated static func retryAfterSeconds(from message: String) -> Int? {
        let patterns = [
            #""retry_after_seconds"\s*:\s*(\d+)"#,
            #"请\s*(\d+)\s*秒后重试"#
        ]
        let range = NSRange(message.startIndex..<message.endIndex, in: message)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else {
                continue
            }
            guard let match = regex.firstMatch(in: message, range: range),
                  let secondsRange = Range(match.range(at: 1), in: message),
                  let seconds = Int(message[secondsRange]) else {
                continue
            }
            return seconds
        }
        return nil
    }

    func presentPhotoLibraryPicker() {
        let targetScope = activeComposerDraftScope
        guard !sessionStore.photoPreparations.isPreparing(targetScope) else {
            showsAddContentPanel = false
            sessionStore.photoPreparations.showWaitHint(for: targetScope)
            return
        }
        guard targetScope != .none else {
            attachmentErrorMessage = L10n.text("ui.select_a_workspace_before_adding_files")
            showsAddContentPanel = false
            return
        }
        let availableCount = remainingImageAttachmentCapacity(for: targetScope)
        guard availableCount > 0 else {
            attachmentErrorMessage = L10n.format("ui.at_most_images_can_be_added_to_each", Self.maximumImageAttachmentCount)
            showsAddContentPanel = false
            return
        }

        pendingAddContentAction = .photos(
            targetScope: targetScope,
            selectionLimit: availableCount,
            host: sessionStore.appStore.activeHostScope
        )
        showsAddContentPanel = false
    }

    func presentCameraAttachmentPicker() {
        let targetScope = activeComposerDraftScope
        guard !sessionStore.photoPreparations.isPreparing(targetScope) else {
            showsAddContentPanel = false
            sessionStore.photoPreparations.showWaitHint(for: targetScope)
            return
        }
        guard targetScope != .none else {
            attachmentErrorMessage = L10n.text("ui.select_a_workspace_before_adding_files")
            showsAddContentPanel = false
            return
        }
        guard remainingImageAttachmentCapacity(for: targetScope) > 0 else {
            attachmentErrorMessage = L10n.format("ui.at_most_images_can_be_added_to_each", Self.maximumImageAttachmentCount)
            showsAddContentPanel = false
            return
        }

        pendingAddContentAction = .camera(targetScope: targetScope, host: sessionStore.appStore.activeHostScope)
        showsAddContentPanel = false
    }

    func presentFileImporter() {
        let targetScope = activeComposerDraftScope
        guard targetScope != .none else {
            attachmentErrorMessage = L10n.text("ui.select_a_workspace_before_adding_files")
            showsAddContentPanel = false
            return
        }
        guard !hasFileAttachment(for: targetScope),
              sessionStore.fileUploadStore.jobs(for: targetScope).isEmpty
        else {
            attachmentErrorMessage = L10n.text("ui.only_one_file_can_be_added_to_each_message")
            showsAddContentPanel = false
            return
        }
        pendingAddContentAction = .files(targetScope: targetScope)
        showsAddContentPanel = false
    }
}

/// Observe the parent directory directly. A child need not have a loaded page.
struct SubagentApprovalCards: View {
    let parent: SessionID
    var child: SessionID? = nil
    @ObservedObject var contextStore: SessionContextStore
    @EnvironmentObject private var sessionStore: SessionStore

    @State private var selectedTicketID: UUID?

    private struct Entry: Identifiable {
        let ticket: SubagentApproval
        let member: SessionContextSubagent
        let name: String
        var id: UUID { ticket.id }
    }

    private var entries: [Entry] {
        let members = contextStore.context(for: parent)?.subagents ?? []
        var result: [Entry] = []
        let names = contextStore.memberNames(parent: parent)
        for member in members where member.parentThreadID == parent && (child == nil || member.id == child) {
            for ticket in member.liveApprovals ?? [] {
                result.append(Entry(ticket: ticket, member: member, name: names[member.id] ?? member.displayName))
            }
        }
        return result.sorted { $0.ticket.order < $1.ticket.order }
    }

    var body: some View {
        if let session = sessionStore.selectedSession, session.id == parent {
            let options = entries
            let queue = sessionStore.appStore.memberIndex.slot(for: session)?.value.queue
            let source = child == nil ? queue ?? MemberQueueSummary() : MemberQueueSummary()
            let visible = source.visibleTicket(in: options.map(\.id), selected: selectedTicketID)
            if let current = options.first(where: { $0.id == visible }) {
                VStack(alignment: .leading, spacing: 4) {
                    if options.count > 1 {
                        Menu {
                            ForEach(options) { entry in
                                Button {
                                    selectedTicketID = entry.id
                                } label: {
                                    let label = "\(entry.name) · \(entry.ticket.approval.title)"
                                    if entry.id == current.id {
                                        Label(label, systemImage: "checkmark")
                                    } else {
                                        Text(label)
                                    }
                                }
                            }
                        } label: {
                            Label("\(L10n.text("ui.pending_approval")) \(options.count)", systemImage: "chevron.up.chevron.down")
                                .frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("approval.subagentQueue")
                    }
                    let ticket = current.ticket
                    PendingApprovalActionCard(
                        approval: ticket.approval.attributed(
                            owningSessionID: ticket.approval.owningSessionID, parentSessionID: parent,
                            nickname: current.name, role: current.member.role
                        ),
                        runtimePresentation: SessionRuntimePresentation(session: session),
                        isSendingDecision: sessionStore.isSubagentApprovalPending(ticket),
                        onDecision: { sessionStore.decideSubagentApproval(ticket, decision: $0) }
                    )
                    .id(current.id)
                    .disabled(!sessionStore.canSubmitSubagentApproval(parent: parent))
                    .accessibilityIdentifier(child == nil
                        ? "approval.subagentCard." + current.member.id
                        : "approval.relatedSubagentCard." + current.member.id)
                }
            }
            if child == nil, let queue, queue.hasRequests {
                MemberRequestLocation(parent: parent, queue: queue, contextStore: contextStore)
            }
        }
    }
}
