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

extension SessionStore {
    /// 只在手机真正显示队列编辑器时合并同步提示。提交中、只读侧栏和恢复页保留时间线提示。
    var showsDesktopSyncInComposer: Bool {
        guard let lease = desktopQueueLease, let state = desktopQueues[lease],
              state.available, state.pendingID == nil, state.delivery == nil,
              !awaitingDesktopRecovery(lease.sessionID), let session = selectedSession else { return false }
        return conversationReadiness(for: session) == .observingComputerRunning
    }
}

struct DesktopQueueContainer: View {
    @Environment(\.phoneConversationKeyboardVisible) private var keyboardVisible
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
                    computerName: store.appStore.activeConnectionProfile?.displayName,
                    showsSync: keyboardVisible != nil && store.showsDesktopSyncInComposer && !store.isNetworkUnavailable,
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .footnote) private var destinationSize: CGFloat = 13
    @FocusState private var focused: Bool
    @ScaledMetric(relativeTo: .body) private var phoneInputSize: CGFloat = 17
    @State private var showsComputerDetails = false
    @State private var reviewingQueue = false
    @State private var collapsed = false
    @State private var keyboardInset: CGFloat = 0
    private var typography = ConversationTypography()

    let state: DesktopQueueState
    let computerName: String?
    let showsSync: Bool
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
        computerName: String? = nil,
        showsSync: Bool = false,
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
        self.computerName = computerName
        self.showsSync = showsSync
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

    private var computerTitle: String {
        let name = computerName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? L10n.text("ui.current_mac") : name
    }

    private var destination: String {
        L10n.format("ui.desktop_queue_destination", computerTitle)
    }

    private var computerDetails: String {
        if offline { return L10n.text("ui.desktop_offline") }
        var lines = [
            L10n.text("ui.desktop_controller"), L10n.text("ui.desktop_queue_placeholder"),
            L10n.text("ui.desktop_queue_hint")
        ]
        if showsSync { lines.append(L10n.text("ui.desktop_queue_sync_progress")) }
        if running && state.interruptedTurnID == nil { lines.append(L10n.text("ui.desktop_controls_detail")) }
        return lines.joined(separator: "\n")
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

    private var showsInlineDestination: Bool {
        !offline && !collapsed && !showsSync && !dynamicTypeSize.isAccessibilitySize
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
        VStack(spacing: 2) {
            if usesPhoneChrome {
                phoneHeader(tokens: tokens)
            }
            inputCard(tokens: tokens)
        }
        .padding(.horizontal, usesPhoneChrome ? 4 : 0)
        .tint(tokens.accent)
        .animation(stateMotion, value: recovery != nil)
        .background {
            if !usesPhoneChrome {
                ConversationKeyboardReader { inset, _ in
                    if keyboardInset != inset { keyboardInset = inset }
                }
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

    private func inputCard(tokens: ThemeTokens) -> some View {
        let shape = RoundedRectangle(cornerRadius: usesPhoneChrome ? 24 : 26, style: .continuous)

        return VStack(alignment: .leading, spacing: usesPhoneChrome ? 0 : ConversationMetrics.composerSpacing) {
            if !usesPhoneChrome {
                padHeader(tokens: tokens)
            }
            if !state.receipts.isEmpty {
                receiptRow(tokens: tokens)
                    .padding(.vertical, usesPhoneChrome ? 5 : 0)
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
                settingsAndSend(tokens: tokens)
            }
        }
        .padding(.leading, usesPhoneChrome ? 14 : 10)
        .padding(.trailing, 10)
        .padding(.vertical, usesPhoneChrome ? (dynamicTypeSize.isAccessibilitySize ? 10 : 3) : 6)
        .fixedSize(horizontal: false, vertical: usesPhoneChrome)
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
                explicitResolvedSurface: usesPhoneChrome ? .solidCard : nil,
                // 折叠后只剩一个按钮。iPad 横屏下分组玻璃会让它的辅助功能坐标偏离实际位置。
                presentsInGlassContainer: !collapsed && chromeUnderlay.groupsLiquidGlass
            )
        )
    }

    private func settingsAndSend(tokens: ThemeTokens) -> some View {
        let layout = usesPhoneChrome && dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 4))
            : AnyLayout(HStackLayout(spacing: usesPhoneChrome ? 6 : 4))
        return layout {
            DesktopQueueSettingsBar(
                destination: destination,
                settings: state.settings,
                modelOptions: modelOptions,
                tokens: tokens,
                usesPhoneChrome: usesPhoneChrome,
                showStopHint: running && !offline && state.interruptedTurnID == nil
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            sendButton(tokens: tokens)
                .layoutPriority(1)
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
        HStack(spacing: 0) {
            Button(action: action) {
                Text(title)
                    .font(themeStore.uiFont(size: ConversationMetrics.metadataSize, weight: .medium))
                    .foregroundStyle(tokens.accentText)
                    .fixedSize(horizontal: false, vertical: true)
                    .composerCapsule()
                    .frame(minHeight: ConversationMetrics.hitTarget)
                    .contentShape(Capsule())
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .accessibilityIdentifier("desktopQueue.recover")
            Spacer(minLength: 0)
        }
        .padding(.leading, 10)
    }

    private func phoneHeader(tokens: ThemeTokens) -> some View {
        let processing = running && state.interruptedTurnID == nil && !offline
        let activity = processing ? L10n.text("ui.processing") : L10n.text("ui.desktop_in_control")
        let status = offline ? L10n.text("ui.desktop_offline") : activity
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            Button { showsComputerDetails = true } label: {
                let nameLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                    : AnyLayout(HStackLayout(spacing: 5))
                nameLayout {
                    HStack(spacing: 5) {
                        Image(systemName: offline ? "wifi.slash" : "laptopcomputer")
                            .font(themeStore.uiFont(size: 16))
                        Text(computerTitle)
                            .font(themeStore.uiFont(size: destinationSize + 1, weight: .semibold))
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                            .truncationMode(.middle)
                    }
                    HStack(spacing: 5) {
                        if processing { ProgressView().controlSize(.mini) }
                        Text(status)
                            .foregroundStyle(offline ? tokens.warning : tokens.conversationSecondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .layoutPriority(1)
                }
                .frame(minWidth: 44, minHeight: ConversationMetrics.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .accessibilityLabel("\(computerTitle) · \(status)")
            .accessibilityIdentifier("desktopQueue.computer")
            .frame(maxWidth: .infinity, alignment: .leading)
            .alert(computerTitle, isPresented: $showsComputerDetails) {
                Button(L10n.text("ui.done"), role: .cancel) {}
            } message: {
                Text(verbatim: computerDetails)
            }
            if !offline {
                HStack(spacing: 12) {
                    desktopActions
                }
                .font(themeStore.uiFont(size: destinationSize, weight: .medium))
                .layoutPriority(1)
            }
        }
        .font(themeStore.uiFont(size: destinationSize))
        .foregroundStyle(tokens.conversationPrimaryText)
        .padding(.leading, 7)
        .padding(.trailing, 4)
    }

    private func padHeader(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ownerRow(tokens: tokens)
            if !offline && !collapsed && !showsInlineDestination {
                destinationRow(tokens: tokens)
            }
        }
    }

    private func ownerRow(tokens: ThemeTokens) -> some View {
        HStack(spacing: 6) {
            Label(
                offline ? L10n.text("ui.desktop_offline") : L10n.text("ui.desktop_controller"),
                systemImage: offline ? "wifi.slash" : "laptopcomputer"
            )
            .foregroundStyle(offline ? tokens.warning : tokens.conversationPrimaryText)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("desktopQueue.owner")
            if showsInlineDestination {
                Text(verbatim: "·")
                    .foregroundStyle(tokens.conversationTertiaryText)
                    .accessibilityHidden(true)
                destinationTarget(tokens: tokens)
            }
            Spacer(minLength: 0)
            if !offline {
                desktopActions
            }
        }
        .font(themeStore.uiFont(.footnote, weight: .semibold))
        .padding(.leading, 10)
        .frame(minHeight: ConversationMetrics.hitTarget)
    }

    @ViewBuilder
    private var desktopActions: some View {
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
                Text(usesPhoneChrome ? L10n.text("ui.desktop_take_back") : L10n.text("ui.desktop_options"))
                Image(systemName: "chevron.down").imageScale(.small)
            }
            .frame(minWidth: 44, minHeight: ConversationMetrics.hitTarget)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.text("ui.desktop_options"))
        .accessibilityIdentifier("desktopQueue.more")
        .disabled(state.isSending)
        Button {
            dismissInput()
            present(.fork)
        } label: {
            Label(L10n.text("ui.desktop_branch"), systemImage: "arrow.triangle.branch")
                .frame(minWidth: 44, minHeight: ConversationMetrics.hitTarget)
                .padding(.horizontal, usesPhoneChrome ? 0 : 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(L10n.text("ui.desktop_fork_title"))
        .accessibilityIdentifier("desktopQueue.fork")
        .disabled(state.isSending)
    }

    private func destinationTarget(tokens: ThemeTokens) -> some View {
        HStack(spacing: 4) {
            Text(destination)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verbatim: "· \(L10n.text("ui.desktop_queue_text_only"))")
                .layoutPriority(1)
        }
        .font(themeStore.uiFont(size: destinationSize, weight: .medium))
        .foregroundStyle(tokens.conversationSecondaryText)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopQueue.computer")
    }

    private func destinationRow(tokens: ThemeTokens) -> some View {
        let target = destinationTarget(tokens: tokens)
        let sync = HStack(spacing: 5) {
            ProgressView().controlSize(.mini)
            Text(L10n.text("ui.desktop_queue_sync_progress"))
                .font(themeStore.uiFont(size: destinationSize))
        }
        return ViewThatFits(in: .horizontal) {
            HStack {
                target.fixedSize()
                if showsSync {
                    Spacer(minLength: 8)
                    sync.fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                target
                if showsSync { sync }
            }
        }
        .font(themeStore.uiFont(size: destinationSize, weight: .medium))
        .foregroundStyle(tokens.conversationSecondaryText)
        .padding(.horizontal, 10)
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

    private var messagePrompt: String {
        if offline || state.interruptedTurnID != nil || state.delivery == .unconfirmed {
            return L10n.text("ui.desktop_text_review")
        }
        return usesPhoneChrome ? L10n.text("ui.desktop_phone_prompt") : L10n.text("ui.desktop_queue_message_prompt")
    }

    private func inputRow(tokens: ThemeTokens) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(
                "",
                text: Binding(get: { state.text }, set: onEdit),
                prompt: Text(messagePrompt)
                    .foregroundStyle(tokens.conversationTertiaryText),
                axis: .vertical
            )
            .font(themeStore.uiFont(size: usesPhoneChrome ? phoneInputSize : typography.bodySize))
            .foregroundStyle(tokens.conversationPrimaryText)
            .focused($focused)
            .lineLimit(1...(dynamicTypeSize.isAccessibilitySize ? 2 : 5))
            .fixedSize(horizontal: false, vertical: usesPhoneChrome)
            .padding(.leading, usesPhoneChrome ? 2 : 10)
            .frame(minHeight: ConversationMetrics.hitTarget, alignment: .center)
            .disabled(state.isSending)
            .accessibilityIdentifier("desktopQueue.input")
            if !usesPhoneChrome {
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
                Text(state.text.isEmpty ? L10n.text("ui.desktop_queue_message_prompt") : state.text)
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
                .font(usesPhoneChrome
                    ? themeStore.uiFont(size: destinationSize, weight: .semibold)
                    : themeStore.uiFont(.footnote, weight: .semibold))
                .lineLimit(2)
                .foregroundStyle(foreground)
                .padding(.horizontal, usesPhoneChrome ? (dynamicTypeSize.isAccessibilitySize ? 18 : 11) : 14)
                .padding(.vertical, usesPhoneChrome && dynamicTypeSize.isAccessibilitySize ? 12 : 0)
                .frame(minHeight: ConversationMetrics.hitTarget)
                .background(Capsule().fill(fill).padding(.vertical, usesPhoneChrome ? 5 : 3))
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

/// 电脑持有写入权。手机和 iPad 只显示电脑端的设置，不进入本机选择器。
private struct DesktopQueueSettingsBar: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsDetails = false
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .footnote) private var labelSize: CGFloat = 13
    let destination: String
    let settings: DesktopQueueSettings?
    let modelOptions: [CodexAppServerModelOption]
    let tokens: ThemeTokens
    let usesPhoneChrome: Bool
    let showStopHint: Bool

    private var modelTitle: String {
        guard let model = settings?.model else { return L10n.text("ui.desktop_queue_model_unknown") }
        let option = modelOptions.first {
            $0.model == model && CodexAppServerSessionRuntime.normalizedRuntimeProvider($0.runtimeProvider) == "codex"
        }
        return option.map { ModelReasoningGridCatalog.shortTitle(for: $0, kind: .codex) } ?? model
    }

    private var effort: String? {
        guard settings?.model != nil, let effort = settings?.reasoningEffort else { return nil }
        return ModelReasoningGridCatalog.effortTitle(effort)
    }

    private var modelAndEffort: String {
        effort.map { "\(modelTitle) · \($0)" } ?? modelTitle
    }

    private var modelAccessibilityLabel: String {
        guard settings?.model != nil else { return modelTitle }
        return L10n.format("ui.desktop_queue_last_model", modelAndEffort)
    }

    private var accessTitle: String {
        settings?.access?.title ?? L10n.text("ui.desktop_queue_access_unknown")
    }

    private var shortAccessTitle: String {
        // 电脑端只有沙箱关闭且审批策略为 never 才会回报 fullAccess。
        switch settings?.access {
        case .fullAccess: ComposerPermissionMode.fullAccess.shortTitle(for: "codex")
        case .readOnly: ComposerPermissionMode.readOnly.shortTitle(for: "codex")
        default: accessTitle
        }
    }

    private var accessDescription: String {
        guard usesPhoneChrome, settings?.access == .fullAccess else { return accessTitle }
        return "\(accessTitle) · \(L10n.text("ui.composer_turbo_option"))"
    }

    private var risk: Bool {
        settings?.access == .fullAccess || settings?.access == .sandboxDisabled
    }

    private var accessIcon: String {
        if risk { return ComposerPermissionMode.fullAccess.systemImage }
        if settings?.access == .readOnly { return ComposerPermissionMode.readOnly.systemImage }
        return settings?.access == nil ? "questionmark.circle" : "lock"
    }

    private var detailsMessage: String {
        var lines = [modelAccessibilityLabel, accessDescription, "", L10n.text("ui.desktop_queue_hint")]
        if usesPhoneChrome { lines.append(L10n.text("ui.desktop_settings_read_only")) }
        if showStopHint {
            lines.append(L10n.text("ui.desktop_controls_detail"))
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        if settings?.model != nil || settings?.access != nil {
            controls
        } else {
            Text(showStopHint ? L10n.text("ui.desktop_controls_detail") : L10n.text("ui.desktop_queue_hint"))
                .font(themeStore.uiFont(.footnote))
                .foregroundStyle(tokens.conversationSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
        }
    }

    private var modelButton: some View {
        Button { showsDetails = true } label: {
            if usesPhoneChrome {
                Text(verbatim: modelAndEffort)
                    .tracking(-0.15)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 44, minHeight: ConversationMetrics.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
            } else {
                ComposerModelCapsule(title: modelTitle, effort: effort)
            }
        }
        .accessibilityLabel(modelAccessibilityLabel)
        .accessibilityHint(L10n.text("ui.desktop_queue_on_computer"))
        .accessibilityIdentifier("desktopQueue.model")
    }

    private var permissionButton: some View {
        Button { showsDetails = true } label: {
            if usesPhoneChrome {
                HStack(spacing: 3) {
                    Image(systemName: accessIcon)
                        .foregroundStyle(risk ? Color(rgb: colorScheme == .dark ? 0xFFAA98 : 0xB73418) : tokens.conversationSecondaryText)
                    Text(shortAccessTitle)
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "info.circle")
                }
                .frame(minWidth: 44, minHeight: ConversationMetrics.hitTarget)
                .contentShape(Rectangle())
            } else {
                ComposerPermissionCapsule(title: shortAccessTitle, systemImage: accessIcon, risk: risk, wrapsTitle: true)
            }
        }
        .layoutPriority(1)
        .accessibilityLabel(accessDescription)
        .accessibilityHint(L10n.text("ui.desktop_queue_on_computer"))
        .accessibilityIdentifier("desktopQueue.access")
    }

    private var stopHintLabel: some View {
        Label(L10n.text("ui.desktop_controls_detail"), systemImage: "laptopcomputer")
            .font(themeStore.uiFont(size: ConversationMetrics.metadataSize))
            .foregroundStyle(tokens.conversationSecondaryText)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 8)
    }

    @ViewBuilder
    private var phoneControls: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                modelButton
                permissionButton
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 9) {
                    modelButton
                    permissionButton
                }
                .fixedSize()
                HStack(spacing: 5) {
                    modelButton
                    permissionButton
                }
                .font(themeStore.uiFont(size: labelSize - 1, weight: .medium))
            }
        }
    }

    private var controls: some View {
        Group {
            if usesPhoneChrome {
                phoneControls
                    .font(themeStore.uiFont(size: labelSize, weight: .medium))
                    .foregroundStyle(tokens.conversationSecondaryText)
            } else if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    modelButton
                    permissionButton
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        modelButton
                        permissionButton
                        Spacer(minLength: 12)
                        if showStopHint { stopHintLabel }
                    }
                    HStack(spacing: 6) {
                        modelButton
                        permissionButton
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        modelButton
                        permissionButton
                    }
                }
            }
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .alert(destination, isPresented: $showsDetails) {
            Button(L10n.text("ui.done"), role: .cancel) {}
        } message: {
            Text(verbatim: detailsMessage)
        }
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
struct ConversationKeyboardReader: UIViewRepresentable {
    let onChange: (_ inset: CGFloat, _ dockedTop: CGFloat?) -> Void

    func makeUIView(context: Context) -> Reader { Reader() }

    func updateUIView(_ view: Reader, context: Context) {
        view.onChange = onChange
    }

    final class Reader: UIView {
        var onChange: ((CGFloat, CGFloat?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            center.addObserver(self, selector: #selector(keyboardChanged), name: UIWindow.didResignKeyNotification, object: window)
            for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification,
                         UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
                         UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification] {
                center.addObserver(self, selector: #selector(keyboardChanged), name: name, object: nil)
            }
        }

        @objc private func keyboardChanged(_ notification: Notification) {
            guard let window, let screen = window.windowScene?.screen else { return }
            if let source = notification.object as? UIScreen, source !== screen { return }
            guard notification.name != UIWindow.didResignKeyNotification,
                  notification.name != UIResponder.keyboardWillHideNotification,
                  notification.name != UIResponder.keyboardDidHideNotification,
                  let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else {
                onChange?(0, nil)
                return
            }
            let endFrame = window.convert(frame, from: screen.coordinateSpace)
            let isShow = notification.name == UIResponder.keyboardWillShowNotification
                || notification.name == UIResponder.keyboardDidShowNotification
            // 正常键盘由帧变化处理，额外的显示通知只补 iPad 上丢失的高度。
            if isShow && (window.traitCollection.userInterfaceIdiom != .pad || endFrame.height != 0) { return }
            let height = DesktopKeyboardInset.height(
                window: window.bounds, bottomSafeArea: window.safeAreaInsets.bottom, keyboard: endFrame,
                isActiveWindow: window.isKeyWindow && window.windowScene?.activationState == .foregroundActive,
                isLocal: notification.userInfo?[UIResponder.keyboardIsLocalUserInfoKey] as? Bool ?? true,
                isPadKeyboardShow: isShow
            )
            onChange?(height, height > 0 ? max(window.bounds.minY, endFrame.minY) : nil)
        }
    }
}

enum DesktopKeyboardInset {
    static func height(
        window: CGRect, bottomSafeArea: CGFloat, keyboard: CGRect,
        isActiveWindow: Bool = true, isLocal: Bool = true, isPadKeyboardShow: Bool = false
    ) -> CGFloat {
        guard isActiveWindow, isLocal, !window.isEmpty else { return 0 }
        // iPad 竖屏详情浮层转为横屏右栏时，系统会恢复键盘，但显示通知可能只有
        // 正确的顶边和宽度。仅在明确显示、双边吻合当前窗口时补齐到底部的距离。
        if isPadKeyboardShow, keyboard.height == 0, keyboard.minY > window.minY,
           abs(keyboard.minX - window.minX) <= 1, abs(keyboard.maxX - window.maxX) <= 1 {
            return max(0, window.maxY - keyboard.minY - bottomSafeArea)
        }
        guard !keyboard.isEmpty else { return 0 }
        let overlap = window.intersection(keyboard)
        guard !overlap.isNull, overlap.maxY >= window.maxY - 1, overlap.width >= window.width - 1 else { return 0 }
        return max(0, overlap.height - bottomSafeArea)
    }
}
