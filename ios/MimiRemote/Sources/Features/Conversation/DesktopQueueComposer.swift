import SwiftUI

extension DesktopQueueState {
    // 电脑可能还在回复上一轮。用本次提交的标识定位气泡，不能用最后一条回复推断是否已出队。
    func statusBubbleID(in messages: [ConversationMessage]) -> UUID? {
        guard let pendingID, interruptedTurnID == nil, !queueWaitTimedOut else { return nil }
        return messages.last {
            $0.role == .user && $0.clientMessageID == pendingID && $0.userDelivery == .desktopQueued
                && ($0.sendStatus == .sending || $0.sendStatus == .sent || $0.sendStatus == .uncertain)
        }?.id
    }
}

struct DesktopQueueContainer: View {
    @EnvironmentObject private var store: SessionStore
    let lease: HostSessionLease
    let present: (DesktopConversationSheet.Action) -> Void

    private struct ProgressCheck: Hashable {
        let turn: TurnID?
        let interruption: Bool
        let pending: ClientMessageID?
        let timedOut: Bool
        let online: Bool
    }

    var body: some View {
        let eligibleLease = store.desktopQueueLease
        let state = store.desktopQueues[lease]
        Group {
            if store.connectionTermination != nil || store.appStore.requiresRePairing {
                notice(L10n.text("ui.need_to_re_pair"), canRetry: false)
            } else if store.isNetworkUnavailable && state?.available != true {
                notice(L10n.text("ui.error_offline"), canRetry: false)
            } else if store.isRetryingSelectedWriterConflict || (eligibleLease == lease && state == nil) {
                ProgressView(L10n.text("ui.connecting"))
                    .controlSize(.small)
                    .frame(minHeight: ConversationMetrics.hitTarget)
            } else if eligibleLease == lease || store.isNetworkUnavailable, let state, state.available {
                DesktopQueueComposer(
                    state: state,
                    offline: store.isNetworkUnavailable,
                    running: store.selectedSession?.isRunning == true,
                    modelOptions: store.appServerModelOptions,
                    onEdit: { store.updateDesktopText($0, for: lease) },
                    onSend: { Task { await store.sendDesktopText(for: lease) } },
                    onCheck: {
                        Task {
                            if let id = state.pendingID {
                                await store.checkDesktopQueue(for: lease, id: id)
                            } else {
                                store.refreshDesktopQueueHistory(for: lease)
                            }
                            await store.refreshDesktopSettings(for: lease)
                            await store.refreshDesktopQueueInterruption(for: lease, userInitiated: true)
                        }
                    },
                    recovery: recoveryAction(for: state),
                    hasRecovery: store.desktopRecovery?.hasRemaining == true,
                    present: present
                )
                .task(id: ProgressCheck(
                    turn: state.latestTurnID, interruption: state.checkInterruption,
                    pending: state.delivery == .queued ? state.pendingID : nil,
                    timedOut: state.queueWaitTimedOut, online: eligibleLease == lease
                )) {
                    guard eligibleLease == lease else { return }
                    await store.refreshDesktopQueueInterruption(for: lease)
                }
                .task(id: ProgressCheck(
                    turn: state.latestTurnID, interruption: false, pending: nil,
                    timedOut: false, online: eligibleLease == lease
                )) {
                    guard eligibleLease == lease else { return }
                    await store.refreshDesktopSettings(for: lease)
                }
                .task(id: state.isSending || eligibleLease != lease ? nil : state.pendingID) {
                    guard eligibleLease == lease, !state.isSending, let id = state.pendingID else { return }
                    await store.watchDesktopQueue(for: lease, id: id)
                }
                .task(id: state.delivery == .queued && eligibleLease == lease ? state.pendingID : nil) {
                    guard eligibleLease == lease, state.delivery == .queued, let id = state.pendingID else { return }
                    await store.waitForDesktopQueueDeadline(for: lease, id: id)
                }
            } else {
                notice(state?.delivery == .unsupported
                    ? L10n.text("ui.desktop_queue_unsupported")
                    : L10n.text("ui.codex_active_writer_conflict"), canRetry: state?.pendingID == nil)
            }
        }
        .task(id: eligibleLease) {
            if eligibleLease == lease { await store.prepareDesktopQueue(for: lease) }
        }
    }

    private func notice(_ message: String, canRetry: Bool) -> some View {
        InlineNoticeCard(tone: .warning, title: message, hasActions: canRetry) {
            Button(L10n.text("ui.retry"), action: retry)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel(L10n.text("ui.retry_writer_access"))
                .accessibilityIdentifier("desktopQueue.retry")
        }
    }

    private func retry() {
        Task {
            guard store.selectedWriterConflictLease == lease else { return }
            await store.retrySelectedSessionWriterAccess()
        }
    }

    private func recoveryAction(for state: DesktopQueueState) -> (title: String, action: () -> Void)? {
        if state.cannotEnqueue && state.pendingID == nil { return (L10n.text("ui.retry"), retry) }
        guard let id = state.pendingID else { return nil }
        if state.delivery == .unconfirmed {
            return (L10n.text("ui.desktop_queue_dismiss"), {
                store.dismissUnconfirmedDesktopText(for: lease, id: id)
            })
        }
        if state.delivery == .queued, state.queueWaitTimedOut {
            return (L10n.text("ui.desktop_queue_unlock_stalled"), {
                store.dismissStalledDesktopText(for: lease, id: id)
            })
        }
        return nil
    }
}

struct DesktopQueueComposer: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.phoneConversationKeyboardVisible) private var phoneKeyboardVisible
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var focused: Bool
    @State private var reviewingQueue = false
    @State private var collapsed = false
    @State private var keyboardInset: CGFloat = 0
    private var typography = ConversationTypography()

    let state: DesktopQueueState
    let offline: Bool
    let running: Bool
    let modelOptions: [CodexAppServerModelOption]
    let onEdit: (String) -> Void
    let onSend: () -> Void
    let onCheck: () -> Void
    let recovery: (title: String, action: () -> Void)?
    let hasRecovery: Bool
    let present: (DesktopConversationSheet.Action) -> Void

    init(
        state: DesktopQueueState,
        offline: Bool = false,
        running: Bool = true,
        modelOptions: [CodexAppServerModelOption] = [],
        onEdit: @escaping (String) -> Void,
        onSend: @escaping () -> Void,
        onCheck: @escaping () -> Void,
        recovery: (title: String, action: () -> Void)? = nil,
        hasRecovery: Bool = false,
        present: @escaping (DesktopConversationSheet.Action) -> Void
    ) {
        self.state = state
        self.offline = offline
        self.running = running
        self.modelOptions = modelOptions
        self.onEdit = onEdit
        self.onSend = onSend
        self.onCheck = onCheck
        self.recovery = recovery
        self.hasRecovery = hasRecovery
        self.present = present
    }

    private var status: String {
        switch state.delivery {
        case .queued:
            state.queueWaitTimedOut
                ? L10n.text("ui.desktop_queue_stalled")
                : L10n.text("ui.desktop_queue_pending")
        case .started: L10n.text("ui.desktop_queue_started")
        case .unconfirmed: L10n.text("ui.desktop_queue_uncertain")
        case .rejected: L10n.text("ui.desktop_queue_rejected")
        case .unsupported: L10n.text("ui.desktop_queue_unsupported")
        case nil: state.isSending ? L10n.text("ui.desktop_queue_sending") : L10n.text("ui.desktop_queue_hint")
        }
    }

    private var isInFlight: Bool {
        state.isSending || (state.delivery == .queued && !state.queueWaitTimedOut)
    }

    private var isWarningStatus: Bool {
        switch state.delivery {
        case .queued: state.queueWaitTimedOut
        case .unconfirmed, .rejected, .unsupported: true
        case .started, nil: false
        }
    }

    private var statusIconName: String {
        switch state.delivery {
        case .started: "checkmark.circle"
        case .queued where state.queueWaitTimedOut, .unconfirmed, .rejected, .unsupported:
            "exclamationmark.triangle"
        case .queued: "clock"
        case nil: state.isSending ? "paperplane" : "arrow.left.arrow.right.circle"
        }
    }

    private func statusIconTint(tokens: ThemeTokens) -> Color {
        if isWarningStatus { return tokens.warning }
        if state.delivery == .started { return tokens.success }
        if isInFlight { return tokens.accent }
        return tokens.conversationSecondaryText
    }

    private var stateMotion: Animation {
        MimiMotion.stateTransition.animation(reduceMotion: reduceMotion)
    }

    private var usesPhoneChrome: Bool {
        phoneKeyboardVisible != nil
    }

    private var chromeUnderlay: ConversationComposerChromeUnderlay {
        ConversationComposerChromeUnderlay.resolve(
            usesFloatingGlass: true,
            interfaceStyle: themeStore.interfaceStyle,
            reduceTransparency: reduceTransparency,
            increasedContrast: colorSchemeContrast == .increased,
            usesPhoneIntegratedChrome: usesPhoneChrome
        )
    }

    private func cardBorderColor(_ tokens: ThemeTokens) -> Color {
        if colorSchemeContrast == .increased {
            return tokens.primaryText.opacity(colorScheme == .light ? 0.5 : 0.68)
        }
        if colorScheme == .light {
            return Color.black.opacity(0.06)
        }
        return tokens.border.opacity(0.58)
    }

    private var cardBorderWidth: CGFloat {
        if colorSchemeContrast == .increased { return 1.25 }
        return colorScheme == .light && !usesPhoneChrome ? 1 : 0.75
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

        VStack(alignment: .leading, spacing: ConversationMetrics.composerSpacing) {
            ownerRow(tokens: tokens)
            if !state.receipts.isEmpty {
                receiptRow(tokens: tokens)
            }
            if !offline {
                if state.interruptedTurnID != nil {
                    pausedRow(tokens: tokens)
                }
                if state.submissionUnsupported && state.delivery != .unsupported {
                    Text(L10n.text("ui.desktop_queue_unsupported"))
                        .font(.footnote)
                        .padding(.horizontal, 10)
                } else if state.rejectedDraft && state.pendingID != nil {
                    Text(L10n.text("ui.desktop_queue_rejected"))
                        .font(.footnote)
                        .foregroundStyle(tokens.warning)
                        .padding(.horizontal, 10)
                        .accessibilityIdentifier(isWarningStatus ? "desktopQueue.rejectedDraft" : "desktopQueue.status")
                }
                if state.delivery != nil && (state.pendingID == nil || isWarningStatus) {
                    embeddedStatusRow(tokens: tokens)
                }
                if let recovery {
                    recoveryRow(title: recovery.title, action: recovery.action, tokens: tokens)
                        .transition(.opacity)
                }
            }
            if collapsed {
                collapsedInput(tokens: tokens)
            } else {
                inputRow(tokens: tokens)
                HStack(spacing: 4) {
                    DesktopQueueSettingsBar(
                        settings: state.settings, modelOptions: modelOptions, tokens: tokens,
                        showStopHint: running && !offline && state.interruptedTurnID == nil
                    )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !usesPhoneChrome {
                        sendButton(tokens: tokens)
                    }
                }
            }
        }
        .padding(.horizontal, usesPhoneChrome ? 8 : 10)
        .padding(.vertical, ConversationMetrics.composerSpacing)
        .frame(maxWidth: .infinity)
        .modifier(
            ComposerCardSurfaceModifier(
                shape: shape,
                tokens: tokens,
                colorScheme: colorScheme,
                reduceTransparency: reduceTransparency,
                increasedContrast: colorSchemeContrast == .increased,
                usesFloatingGlass: true,
                voiceAccentBorderColor: nil,
                solidBorderColor: cardBorderColor(tokens),
                borderWidth: cardBorderWidth,
                // 折叠后只剩一个按钮。iPad 横屏下分组玻璃会让它的辅助功能坐标偏离实际位置。
                presentsInGlassContainer: !collapsed && chromeUnderlay.groupsLiquidGlass
            )
        )
        .tint(tokens.accent)
        .animation(stateMotion, value: recovery != nil)
        .background {
            if !usesPhoneChrome {
                DesktopKeyboardReader(inset: $keyboardInset)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.bottom, focused && !usesPhoneChrome && !collapsed ? keyboardInset : 0)
        .sheet(isPresented: $reviewingQueue) {
            receiptList
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { focused = false }
        }
    }

    private func embeddedStatusRow(tokens: ThemeTokens) -> some View {
        let placement = ComposerStatusTrayPlacement.embedded
        return HStack(spacing: 5) {
            Image(systemName: statusIconName)
                .font(themeStore.uiFont(size: 13, weight: .medium))
                .foregroundStyle(statusIconTint(tokens: tokens))
                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion && isInFlight)
                .accessibilityHidden(true)
            Text(status)
                .font(themeStore.uiFont(size: ConversationMetrics.metadataSize))
                .foregroundStyle(isWarningStatus ? tokens.conversationPrimaryText : tokens.conversationSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
                .animation(stateMotion, value: status)
                .accessibilityIdentifier("desktopQueue.status")
        }
        .padding(.leading, placement.collapsedLeadingPadding)
        .frame(maxWidth: .infinity, minHeight: placement.visualHeight, alignment: .leading)
    }

    private func recoveryRow(
        title: String,
        action: @escaping () -> Void,
        tokens: ThemeTokens
    ) -> some View {
        let increasedContrast = colorSchemeContrast == .increased
        return HStack(spacing: 0) {
            Button(action: action) {
                Text(title)
                    .font(themeStore.uiFont(size: ConversationMetrics.metadataSize, weight: .medium))
                    .foregroundStyle(tokens.accentText)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 36)
                    .background(
                        Capsule()
                            .fill(ComposerEmbeddedPillPalette.fill(
                                tokens: tokens,
                                reduceTransparency: reduceTransparency,
                                increasedContrast: increasedContrast
                            ))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                ComposerEmbeddedPillPalette.border(
                                    tokens: tokens,
                                    reduceTransparency: reduceTransparency,
                                    increasedContrast: increasedContrast
                                ),
                                lineWidth: 0.75
                            )
                    )
                    .frame(minHeight: ConversationMetrics.hitTarget)
                    .contentShape(Capsule())
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .accessibilityIdentifier("desktopQueue.recover")
            Spacer(minLength: 0)
        }
        .padding(.leading, 10)
    }

    private func ownerRow(tokens: ThemeTokens) -> some View {
        HStack(spacing: 6) {
            Label(
                offline ? L10n.text("ui.desktop_offline") : L10n.text("ui.desktop_controller"),
                systemImage: offline ? "wifi.slash" : "laptopcomputer"
            )
            .foregroundStyle(offline ? tokens.warning : tokens.conversationPrimaryText)
            .accessibilityIdentifier("desktopQueue.owner")
            Spacer(minLength: 0)
            if !offline {
                Menu {
                    if running {
                        Text(L10n.text("ui.desktop_controls_detail"))
                    }
                    Button(L10n.text("ui.desktop_fork_title"), systemImage: "arrow.triangle.branch") {
                        dismissInput()
                        present(.fork)
                    }
                    if hasRecovery {
                        Button(L10n.text("ui.desktop_recovery_reopen"), systemImage: "checklist") {
                            dismissInput()
                            present(.recovery)
                        }
                        .accessibilityIdentifier("desktopQueue.recovery")
                    }
                    Section {
                        Button(L10n.text("ui.desktop_quit_preview"), systemImage: "power") {
                            dismissInput()
                            present(.handoff)
                        }
                        .accessibilityIdentifier("desktopQueue.handoff")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(L10n.text("ui.desktop_options"))
                        Image(systemName: "chevron.down").imageScale(.small)
                    }
                    .frame(minHeight: ConversationMetrics.hitTarget)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("desktopQueue.more")
                .disabled(state.isSending)
                Button {
                    dismissInput()
                    present(.fork)
                } label: {
                    Label(L10n.text("ui.desktop_branch"), systemImage: "arrow.triangle.branch")
                        .frame(minWidth: 44, minHeight: ConversationMetrics.hitTarget)
                        .padding(.horizontal, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
                .accessibilityLabel(L10n.text("ui.desktop_fork_title"))
                .accessibilityIdentifier("desktopQueue.fork")
                .disabled(state.isSending)
            }
        }
        .font(themeStore.uiFont(.footnote, weight: .semibold))
        .padding(.leading, 10)
        .frame(minHeight: ConversationMetrics.hitTarget)
    }

    private func pausedRow(tokens: ThemeTokens) -> some View {
        HStack(spacing: 8) {
            Label(L10n.text("ui.desktop_queue_paused"), systemImage: "pause.circle")
                .font(.footnote)
                .foregroundStyle(tokens.conversationPrimaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("desktopQueue.paused")
            Spacer(minLength: 0)
            if state.pendingID == nil { checkButton }
        }
        .padding(.leading, 10)
    }

    private var checkButton: some View {
        Button(action: onCheck) {
            Group {
                if state.isChecking {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .frame(width: ConversationMetrics.hitTarget, height: ConversationMetrics.hitTarget)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.text("ui.desktop_queue_check"))
        .accessibilityIdentifier("desktopQueue.check")
        .disabled(state.isChecking || offline || state.isSending)
    }

    private func receiptRow(tokens: ThemeTokens) -> some View {
        HStack(spacing: 0) {
            Button {
                dismissInput()
                reviewingQueue = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: state.isSending ? "paperplane" : "text.append")
                    Text(receiptCount)
                        .fontWeight(.medium)
                        .fixedSize()
                    Text(state.receipts.last?.text ?? "")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").imageScale(.small)
                }
                .font(.footnote)
                .padding(.leading, 10)
                .padding(.trailing, offline ? 12 : 0)
                .frame(minHeight: ConversationMetrics.hitTarget)
                .foregroundStyle(tokens.conversationPrimaryText)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(receiptCount) · \(state.pendingText)")
            .accessibilityIdentifier("desktopQueue.pending")
            if state.isSending {
                ProgressView().controlSize(.small)
                    .frame(width: ConversationMetrics.hitTarget)
            } else if !offline {
                checkButton
            }
        }
        .background(tokens.conversationSecondaryText.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }

    private var receiptCount: String {
        if state.isSending { return L10n.text("ui.desktop_queue_sending") }
        if state.delivery == .unconfirmed || offline {
            return L10n.format("ui.desktop_waiting_receipts", state.receipts.count)
        }
        return L10n.format("ui.desktop_receipts_count", state.receipts.count)
    }

    private func receiptStatus(for receipt: DesktopQueueState.Receipt) -> String {
        if offline { return L10n.text("ui.desktop_offline") }
        if receipt.id == state.pendingID { return status }
        if let deadline = receipt.deadline, deadline <= .now {
            return L10n.text("ui.desktop_queue_stalled")
        }
        return L10n.text("ui.desktop_queue_pending")
    }

    private var receiptList: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(state.receipts) { receipt in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(receipt.text).textSelection(.enabled)
                            Text(receiptStatus(for: receipt))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text(L10n.text("ui.desktop_receipts_detail"))
                }
            }
            .navigationTitle(L10n.text("ui.desktop_receipts"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("ui.done")) { reviewingQueue = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func inputRow(tokens: ThemeTokens) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(
                "",
                text: Binding(get: { state.text }, set: onEdit),
                prompt: Text(offline || state.interruptedTurnID != nil || state.delivery == .unconfirmed
                    ? L10n.text("ui.desktop_text_review") : L10n.text("ui.desktop_queue_placeholder"))
                    .foregroundStyle(tokens.conversationTertiaryText),
                axis: .vertical
            )
            .font(themeStore.uiFont(size: typography.bodySize))
            .foregroundStyle(tokens.conversationPrimaryText)
            .focused($focused)
            .lineLimit(1...5)
            .padding(.leading, 10)
            .frame(minHeight: ConversationMetrics.hitTarget, alignment: .center)
            .disabled(state.isSending)
            .accessibilityIdentifier("desktopQueue.input")
            if usesPhoneChrome {
                sendButton(tokens: tokens)
            } else {
                Button {
                    dismissInput()
                    collapsed = true
                } label: {
                    disclosure(expanded: true, tokens: tokens)
                }
                .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
                .accessibilityLabel(L10n.text("ui.collapse_input_box"))
                .accessibilityIdentifier("desktopQueue.collapse")
            }
        }
    }

    private func dismissInput() {
        // 先让当前输入法提交组字，再移除编辑器，保留最后一段草稿。
        if focused { KeyboardDismissal.dismiss() }
        focused = false
    }

    private func disclosure(expanded: Bool, tokens: ThemeTokens) -> some View {
        Image(systemName: expanded ? "chevron.compact.down" : "chevron.compact.up")
            .font(themeStore.uiFont(size: 20, weight: .medium))
            .foregroundStyle(tokens.conversationSecondaryText)
            .frame(width: ConversationMetrics.hitTarget, height: ConversationMetrics.hitTarget)
            .contentShape(Rectangle())
    }

    private func collapsedInput(tokens: ThemeTokens) -> some View {
        Button {
            collapsed = false
            focused = true
        } label: {
            HStack(spacing: 8) {
                Text(state.text.isEmpty ? L10n.text("ui.desktop_queue_placeholder") : state.text)
                    .font(themeStore.uiFont(size: typography.bodySize))
                    .foregroundStyle(state.text.isEmpty ? tokens.conversationTertiaryText : tokens.conversationPrimaryText)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 10)
                disclosure(expanded: false, tokens: tokens)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.expand_input_box"))
        .accessibilityValue(state.text)
        .accessibilityIdentifier("desktopQueue.expand")
    }

    private func sendButton(tokens: ThemeTokens) -> some View {
        let enabled = state.canSend && !offline
        let title = running || state.pendingID != nil
            ? L10n.text("ui.desktop_queue_send") : L10n.text("ui.desktop_send_idle")
        let foreground = enabled ? tokens.primaryActionForeground : tokens.composerInactiveActionForeground
        let fill = enabled ? tokens.primaryAction : tokens.composerInactiveActionSurface

        return Button {
            dismissInput()
            MimiHaptics.fire(.commit)
            withAnimation(stateMotion) {
                onSend()
            }
        } label: {
            Text(title)
                .font(themeStore.uiFont(.footnote, weight: .semibold))
                .lineLimit(2)
                .foregroundStyle(foreground)
                .padding(.horizontal, 14)
                .frame(minHeight: ConversationMetrics.hitTarget)
                .background(Capsule().fill(fill).padding(.vertical, 3))
                .contentShape(Capsule())
                .layoutPriority(1)
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .keyboardShortcut(.return, modifiers: .command)
        .animation(stateMotion, value: enabled)
        .accessibilityLabel(title)
        .accessibilityIdentifier("desktopQueue.send")
        .disabled(!enabled)
    }
}

/// 电脑持有写入权。只读标签沿用普通输入栏排版，不挂载菜单或修改下一轮设置。
private struct DesktopQueueSettingsBar: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.phoneConversationKeyboardVisible) private var phoneKeyboardVisible
    @ScaledMetric(relativeTo: .footnote) private var metadataSize: CGFloat = 13
    let settings: DesktopQueueSettings?
    let modelOptions: [CodexAppServerModelOption]
    let tokens: ThemeTokens
    let showStopHint: Bool

    private static let computerIcon = "laptopcomputer"

    private var modelTitle: String {
        guard let model = settings?.model else { return L10n.text("ui.desktop_queue_model_unknown") }
        let option = modelOptions.first {
            $0.model == model && CodexAppServerSessionRuntime.normalizedRuntimeProvider($0.runtimeProvider) == "codex"
        }
        let name = option.map { ModelReasoningGridCatalog.shortTitle(for: $0, kind: .codex) } ?? model
        guard let effort = settings?.reasoningEffort else { return name }
        return "\(name) · \(ModelReasoningGridCatalog.effortTitle(effort))"
    }

    private var accessTitle: String {
        settings?.access?.title ?? L10n.text("ui.desktop_queue_access_unknown")
    }

    var body: some View {
        if settings?.model != nil || settings?.access != nil {
            if phoneKeyboardVisible != nil {
                phoneSettings
            } else {
                padSettings
            }
        } else {
            computerLabel(showStopHint ? L10n.text("ui.desktop_controls_detail") : L10n.text("ui.desktop_queue_hint"))
        }
    }

    private var phoneSettings: some View {
        let model = Label(modelTitle, systemImage: Self.computerIcon)
            .accessibilityLabel(modelAccessibilityLabel)
            .accessibilityIdentifier("desktopQueue.model")
        let permission = Label(accessTitle, systemImage: accessIcon)
            .foregroundStyle(accessColor)
            .accessibilityIdentifier("desktopQueue.access")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                model
                Spacer(minLength: 12)
                permission
            }
            VStack(alignment: .leading, spacing: 6) {
                model
                permission
            }
        }
        .font(themeStore.uiFont(size: metadataSize, weight: .medium))
        .foregroundStyle(tokens.conversationSecondaryText)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private var padSettings: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                modelLabel(compact: false)
                permissionLabel
                Spacer(minLength: 12)
                computerLabel(showStopHint ? L10n.text("ui.desktop_controls_detail") : L10n.text("ui.desktop_queue_on_computer"))
            }
            HStack(spacing: 0) {
                modelLabel(compact: true)
                permissionLabel
            }
            // 小屏或很长的模型名按内容换行，发送按钮始终留在屏幕内。
            VStack(alignment: .leading, spacing: 4) {
                Label(modelTitle, systemImage: Self.computerIcon)
                    .accessibilityLabel(modelAccessibilityLabel)
                    .accessibilityIdentifier("desktopQueue.model")
                Label(accessTitle, systemImage: accessIcon)
                    .foregroundStyle(accessColor)
                    .accessibilityIdentifier("desktopQueue.access")
            }
            .font(themeStore.uiFont(size: ConversationMetrics.metadataSize, weight: .medium))
            .foregroundStyle(tokens.conversationSecondaryText)
            .padding(.horizontal, 8)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var modelAccessibilityLabel: String {
        settings?.model == nil ? modelTitle : L10n.format("ui.desktop_queue_last_model", modelTitle)
    }

    private func modelLabel(compact: Bool) -> some View {
        ComposerToolbarControlLabel(
            title: modelTitle, systemImage: compact ? Self.computerIcon : nil, trailingSystemImage: nil, isSelected: false,
            tint: tokens.conversationSecondaryText, titleMaxWidth: nil, accessibilityLabel: modelAccessibilityLabel
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(modelAccessibilityLabel)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("desktopQueue.model")
    }

    private var accessIcon: String {
        switch settings?.access {
        case .fullAccess, .sandboxDisabled: ComposerPermissionMode.fullAccess.systemImage
        case .readOnly: ComposerPermissionMode.readOnly.systemImage
        default: ComposerPermissionMode.requestApproval.systemImage
        }
    }

    private var accessColor: Color {
        settings?.access == .fullAccess || settings?.access == .sandboxDisabled
            ? .red : tokens.conversationSecondaryText
    }

    private var permissionLabel: some View {
        ComposerToolbarControlLabel(
            title: accessTitle, systemImage: accessIcon, trailingSystemImage: nil, isSelected: false,
            tint: accessColor, titleMaxWidth: nil, accessibilityLabel: accessTitle
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessTitle)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("desktopQueue.access")
    }

    private func computerLabel(_ text: String) -> some View {
        Label(text, systemImage: Self.computerIcon)
            .font(themeStore.uiFont(size: ConversationMetrics.metadataSize))
            .foregroundStyle(tokens.conversationSecondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .accessibilityIdentifier("desktopQueue.computer")
    }
}

private extension DesktopQueueSettings.Access {
    var title: String {
        switch self {
        case .fullAccess: L10n.text("ui.full_access")
        case .readOnly: L10n.text("ui.read_only")
        case .workspaceWrite: L10n.text("ui.desktop_queue_workspace_access")
        case .sandboxDisabled: L10n.text("ui.desktop_queue_sandbox_disabled")
        case .managed: L10n.text("ui.desktop_queue_managed_access")
        }
    }
}

/// 在所属窗口的坐标系内计算底部遮挡。浮动键盘和已收起的键盘不会推高会话。
private struct DesktopKeyboardReader: UIViewRepresentable {
    @Binding var inset: CGFloat

    func makeUIView(context: Context) -> Reader { Reader() }

    func updateUIView(_ view: Reader, context: Context) {
        view.onChange = { inset = $0 }
    }

    final class Reader: UIView {
        var onChange: ((CGFloat) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard window != nil else { return }
            for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification,
                         UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification] {
                center.addObserver(self, selector: #selector(keyboardChanged), name: name, object: nil)
            }
        }

        @objc private func keyboardChanged(_ notification: Notification) {
            guard let window, let screen = window.windowScene?.screen else { return }
            if let source = notification.object as? UIScreen, source !== screen { return }
            guard notification.name != UIResponder.keyboardWillHideNotification,
                  notification.name != UIResponder.keyboardDidHideNotification,
                  let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else {
                onChange?(0)
                return
            }
            let endFrame = window.convert(frame, from: screen.coordinateSpace)
            let height = DesktopKeyboardInset.height(
                window: window.bounds, bottomSafeArea: window.safeAreaInsets.bottom, keyboard: endFrame
            )
            onChange?(height)
        }
    }
}

enum DesktopKeyboardInset {
    static func height(window: CGRect, bottomSafeArea: CGFloat, keyboard: CGRect) -> CGFloat {
        let overlap = window.intersection(keyboard)
        guard !overlap.isNull, overlap.maxY >= window.maxY - 1, overlap.width >= window.width - 1 else { return 0 }
        return max(0, overlap.height - bottomSafeArea)
    }
}
