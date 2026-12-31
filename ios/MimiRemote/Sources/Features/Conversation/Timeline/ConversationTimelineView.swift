import QuickLook
import SwiftUI
import UIKit

struct ConversationTimelineView: View {
#if DEBUG
    static var testingRowObserver: ((String, ConversationTimelineScrollController) -> Void)?
#endif
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var conversationStore: ConversationStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var accessibilityReduceTransparency
    @Environment(\.accessibilityVoiceOverEnabled) private var accessibilityVoiceOverEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.defaultMinListRowHeight) private var defaultMinListRowHeight
    @Environment(\.phoneConversationKeyboardVisible) private var phoneKeyboardVisible
    @Environment(\.phoneConversationDetailIsActive) private var isPhoneDetailActive
    @Environment(\.timelineLayoutHandoff) private var timelineLayoutHandoff
    @Environment(\.workbenchHasCompactTabBar) private var usesCompactNavigation
    @Environment(\.locale) private var locale
    @Environment(\.workbenchHeaderEmbedsDraftTargetMenu) private var headerEmbedsDraftTargetMenu
    @Environment(\.openSubagentSession) private var openSubagentSession
    @Environment(\.presentConversationImageGallery) private var presentConversationImageGallery
    @Environment(\.conversationHTMLContext) private var conversationHTMLContext
    @Environment(\.conversationA2UIContext) private var conversationA2UIContext
    @Environment(\.conversationOpenDevices) private var conversationOpenDevices
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.copyTechnicalDetail) private var copyTechnicalDetail
    @Environment(\.themeInterfaceStyle) private var themeInterfaceStyle
    @Environment(\.themePreset) private var themePreset
    @Environment(\.themeSystemColorScheme) private var themeSystemColorScheme
    @ScaledMetric(relativeTo: .caption) private var separatorSize: CGFloat = 12
    @Environment(\.calendar) private var calendar
    let layout: ConversationLayout
    let padComposerKeyboard: PadComposerKeyboard?
    let explicitSessionID: SessionID?
    let allowsTopUnderlap: Bool
    let deepensTopScrollEdge: Bool
    let hidesBottomScrollEdge: Bool
    let localDraftRuntimeCheckState: LocalDraftRuntimeCheckState
    let onOpenDraftWorkspace: (() -> Void)?
    let onRetryDraftRuntimeCheck: (() -> Void)?
    let onReconnectDraftHost: (() async -> Void)?
    @State private var expandedActivityIDs: Set<String> = []
    @State private var expandedProcessMessageIDs: Set<UUID> = []
    @State private var collapsedProcessMessageIDs: Set<UUID> = []
    @State private var pendingFileActivityID: String?
    @State private var timelineItemCache = ConversationTimelineItemCache()
    @State private var presentedSnapshot = ConversationTimelineSnapshot.empty
    @State private var presentedCanLoadEarlierHistory = false
    @State private var scrollController = ConversationTimelineScrollController()
    @State private var frozenRowContextBox = ConversationTimelineFrozenRowContextBox()
    @State private var timestampFormattingGeneration = 0
    @State private var presentedTurnFiles: TurnFilesSheetContext?
    @State private var turnFilePreviewURL: URL?
    @State private var previewingTurnFilePath: String?
    @State private var turnFilePreviewError: String?
    @State private var topEdgeSample = ConversationTimelineTopEdgeSample()
    @Environment(\.conversationDetailedTranscript) private var detailedTranscript

    private var showsDetailedTranscript: Bool { detailedTranscript.wrappedValue }

    private static let timelineEmptyStateRowID = "__conversation_timeline_empty_state__"
    private static let timelineLoadEarlierRowID = "__conversation_timeline_load_earlier__"
    private static let timelineDraftGuidanceRowID = "__conversation_timeline_draft_guidance__"
    private static let timelineLiveStatusRowID = "__conversation_timeline_live_status__"
    static let stabilizingCoverAccessibilityIdentifier = "conversation.timeline.stabilizing-cover"

    init(
        layout: ConversationLayout,
        padComposerKeyboard: PadComposerKeyboard? = nil,
        sessionID: SessionID? = nil,
        allowsTopUnderlap: Bool = false,
        deepensTopScrollEdge: Bool = false,
        hidesBottomScrollEdge: Bool = false,
        localDraftRuntimeCheckState: LocalDraftRuntimeCheckState = .idle,
        onOpenDraftWorkspace: (() -> Void)? = nil,
        onRetryDraftRuntimeCheck: (() -> Void)? = nil,
        onReconnectDraftHost: (() async -> Void)? = nil
    ) {
        self.layout = layout
        self.padComposerKeyboard = padComposerKeyboard
        explicitSessionID = sessionID
        self.allowsTopUnderlap = allowsTopUnderlap
        self.deepensTopScrollEdge = deepensTopScrollEdge
        self.hidesBottomScrollEdge = hidesBottomScrollEdge
        self.localDraftRuntimeCheckState = localDraftRuntimeCheckState
        self.onOpenDraftWorkspace = onOpenDraftWorkspace
        self.onRetryDraftRuntimeCheck = onRetryDraftRuntimeCheck
        self.onReconnectDraftHost = onReconnectDraftHost
    }

    private var displayedSessionID: SessionID? {
        explicitSessionID ?? sessionStore.selectedSessionID
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let isDetailActive = isPhoneDetailActive
        let currentSource = conversationStore.timelineSource(for: displayedSessionID ?? "__none__")
        let frame = isDetailActive ? sessionStore.timelineFrame(for: displayedSessionID, source: currentSource) : nil
        let source = frame?.source ?? currentSource
        let scope = source.scope
        let displayedSession = frame?.session
        let timelineProvider = ConversationTimelineProvider(
            runtimeProvider: displayedSession?.runtimeProvider ?? displayedSession?.source
        )
        let skillScope = displayedSession.flatMap(timelineSkillScope)
        let skillRequest = sessionStore.conversationSkillRequest(for: skillScope, displayedSessionID: displayedSessionID)
        // body 只读来源与已发布列表；投影、时间分隔、旧位置捕获和发布在同一个 onChange 中完成。
        // 处于后台非活跃 Tab 时冻结已发布快照与行输入，避免后台流式持续触发 Markdown 解析与 TextKit 排版。
        let timelineSnapshot = ConversationTimelineForegroundGate.displayedSnapshot(
            presented: presentedSnapshot,
            currentScope: scope,
            isActive: isDetailActive
        )
        let renderedScope = ConversationTimelineForegroundGate.renderedScope(
            presented: presentedSnapshot,
            currentScope: scope,
            isActive: isDetailActive
        )
        let timelineItems = timelineSnapshot.rows
        let timelineListIdentity = ConversationTimelineListIdentity(
            scope: renderedScope,
            hasTimelineContent: !timelineItems.isEmpty,
            presentationGeneration: scrollController.epoch
        )
        let isTimelineReadable = timelineItems.isEmpty || scrollController.isReadable
        let activeTurn: ConversationTimelineActiveTurn?
        let rowContext: ConversationTimelineFrozenRowContext
        let tailStatus: ConversationLiveStatusRow.Content?
        let incomingIdentity: ConversationTimelineSnapshotIdentity
        if isDetailActive {
            let desktopQueue = sessionStore.selectedWriterConflictLease.flatMap { lease in
                lease.sessionID == displayedSessionID ? sessionStore.desktopQueues[lease] : nil
            }
            let activeUserDeliveryMessageID = desktopQueue?.statusBubbleID(in: source.messages)
                ?? Self.activeUserDeliveryMessageID(in: source.messages)
            let crossSessionOriginMessageID = Self.crossSessionOriginMessageID(
                session: displayedSession,
                messages: source.messages
            )
            let isHistoryLoading = sessionStore.isShowingHistoryLoading(sessionID: displayedSessionID)
            let liveStatus = frame?.status
            activeTurn = liveStatus.map { _ in ConversationTimelineActiveTurn(id: displayedSession?.activeTurnID) }
            let effectiveTimestampLocale = ConversationTimestampSeparatorPolicy.effectiveLocale(
                appLocale: locale
            )
            let canLoadEarlierHistoryNow = sessionStore.canLoadEarlierHistory(sessionID: displayedSessionID)
            incomingIdentity = ConversationTimelineForegroundGate.snapshotIdentity(
                isActive: true,
                input: ConversationTimelinePresentationInput(
                    scope: scope,
                    revision: source.revision,
                    progress: sessionStore.contextStore.turnProgress.layout(for: scope),
                    provider: timelineProvider,
                    showsDetailedTranscript: showsDetailedTranscript,
                    expandedProcessMessageIDs: expandedProcessMessageIDs,
                    collapsedProcessMessageIDs: collapsedProcessMessageIDs,
                    activeTurn: activeTurn,
                    canLoadEarlierHistory: canLoadEarlierHistoryNow,
                    timestampFormattingGeneration: timestampFormattingGeneration,
                    localeIdentifier: effectiveTimestampLocale.identifier,
                    hourCycle: effectiveTimestampLocale.hourCycle,
                    calendarIdentifier: calendar.identifier,
                    timeZoneIdentifier: calendar.timeZone.identifier
                )
            )
            let isLoadingEarlierHistory = sessionStore.isLoadingEarlierHistory(sessionID: displayedSessionID)
            let shouldShowInlineHistoryLoading = Self.shouldShowInlineHistoryLoading(
                timelineItemsAreEmpty: timelineItems.isEmpty,
                isHistoryLoading: isHistoryLoading,
                isLoadingEarlierHistory: isLoadingEarlierHistory,
                hasHistorySavingsNotice: explicitSessionID == nil && sessionStore.selectedHistorySavingsNotice != nil,
                liveStatusReadiness: liveStatus?.readiness
            )
            // 主会话的输入区已说明发送方式或只读原因，阅读侧栏仍需保留尾部状态。
            let repeatsObservation = liveStatus?.readiness == .observing
                && explicitSessionID == nil
                && (sessionStore.selectedWriterConflictLease != nil || sessionStore.selectedSessionControlNotice != nil)
            let syncInComposer = explicitSessionID == nil && phoneKeyboardVisible != nil
                && liveStatus?.readiness == .observingComputerRunning
                && sessionStore.showsDesktopSyncInComposer
            if repeatsObservation || syncInComposer {
                tailStatus = nil
            } else {
                tailStatus = liveStatus.map { .live($0) }
                    ?? (shouldShowInlineHistoryLoading ? .historyLoading : nil)
            }
            rowContext = ConversationTimelineFrozenRowContext(
                provider: timelineProvider,
                activeUserDeliveryMessageID: activeUserDeliveryMessageID,
                crossSessionOriginMessageID: crossSessionOriginMessageID,
                skills: sessionStore.conversationSkills(for: skillRequest),
                skillScope: skillScope,
                skillSessionID: displayedSessionID,
                isHistoryLoading: isHistoryLoading,
                // 与 presentedSnapshot 在 publishTimelineSource 中同拍提交，避免前插消息发布前
                // 先一步删除顶部“加载更早消息”行导致原首条消息在建锚前上移。
                canLoadEarlierHistory: presentedSnapshot.scope == scope
                    ? presentedCanLoadEarlierHistory
                    : canLoadEarlierHistoryNow
            )
            frozenRowContextBox.lastActive = rowContext
        } else {
            activeTurn = nil
            rowContext = frozenRowContext(for: renderedScope)
            tailStatus = nil
            incomingIdentity = .suspended
        }
        let automaticPreviewMessageID: String? = (explicitSessionID == nil && isDetailActive && isTimelineReadable)
            ? ConversationPreviewTarget.latestReply(in: timelineItems)
            : nil
        let readTarget = visibleReadTarget(latest: automaticPreviewMessageID, rows: timelineItems, revision: source.revision)
        let environmentBridge = makeEnvironmentBridge(automaticPreviewMessageID: automaticPreviewMessageID)
        let environmentToken = makeEnvironmentToken(
            rowContext: rowContext,
            automaticPreviewMessageID: automaticPreviewMessageID
        )
        let collectionRows = buildCollectionRows(
            snapshot: timelineSnapshot,
            rowContext: rowContext,
            tailStatus: tailStatus,
            tokens: tokens
        )
        let keyboardDismissMode: UIScrollView.KeyboardDismissMode =
            (phoneKeyboardVisible == nil && sessionStore.selectedWriterConflictLease != nil)
            ? .onDrag : .interactive
        let handoff = notificationHandoff(in: timelineSnapshot)

        return ZStack(alignment: .bottom) {
            // 使用确定性 1D 布局的 UICollectionView 承载消息行：持久化每行实测高度、
            // 静态单行估高不被超长消息污染，前插与上滑自测量在同一布局事务里原子补偿 contentOffset。
            GeometryReader { proxy in
                ConversationTimelineCollectionView(
                    listResetKey: timelineListIdentity.hashValue,
                    epoch: timelineListIdentity.presentationGeneration,
                    rows: collectionRows,
                    tailSentinelHeight: ConversationMetrics.timelineTailSentinelHeight,
                    contentInsets: UIEdgeInsets(
                        top: allowsTopUnderlap ? proxy.safeAreaInsets.top : 0,
                        left: 0,
                        bottom: proxy.safeAreaInsets.bottom,
                        right: 0
                    ),
                    visibleBottomInWindow: padComposerKeyboard?.dockedTop == nil ? nil : proxy.frame(in: .global).maxY,
                    environment: environmentBridge,
                    environmentToken: environmentToken,
                    canvasColor: UIColor(tokens.conversationCanvasBackground),
                    allowsTopUnderlap: allowsTopUnderlap,
                    deepensTopScrollEdge: deepensTopScrollEdge,
                    hidesBottomScrollEdge: hidesBottomScrollEdge,
                    keyboardDismissMode: keyboardDismissMode,
                    accessibilityReduceMotion: accessibilityReduceMotion,
                    isDetailActive: isDetailActive,
                    scrollController: scrollController,
                    onReachedHistoryStart: { [sessionID = displayedSessionID] in
                        guard let sessionID, rowContext.canLoadEarlierHistory,
                              !sessionStore.earlierHistoryFailures.contains(sessionID),
                              !sessionStore.isLoadingEarlierHistory(sessionID: sessionID) else { return }
                        Task { @MainActor in
                            guard sessionID == displayedSessionID else { return }
                            await loadEarlierHistory(sessionID: sessionID)
                        }
                    },
                    onTopEdgeSampleChanged: { sample in
                        if topEdgeSample != sample {
                            topEdgeSample = sample
                        }
                    }
                )
                .ignoresSafeArea(.container, edges: allowsTopUnderlap ? [.top, .bottom] : [.bottom])
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                // The collection extends underneath the composer. Its parent
                // already proposes just the space above it.
                floor(proxy.size.height)
            } action: { height in
                conversationHTMLContext?.previews.timelineHeight = max(0, height)
            }
            .allowsHitTesting(isTimelineReadable)
            .accessibilityHidden(!isTimelineReadable)
            .background(tokens.conversationCanvasBackground)
            .overlay(alignment: .top) {
                if #available(iOS 26.0, *), allowsTopUnderlap, deepensTopScrollEdge {
                    WorkbenchTopScrollEdgeBoost(
                        intensity: topEdgeSample.intensity,
                        topInset: topEdgeSample.topInset
                    )
                }
            }

            if shouldShowReturnToTailButton(timelineItems: timelineItems) {
                let isCompactPhone = phoneKeyboardVisible != nil
                ConversationReturnToTailButton(
                    tokens: tokens,
                    accessibilityLabel: returnToTailAccessibilityLabel,
                    isCompactPhone: isCompactPhone
                ) {
                    scrollController.returnToTail()
                }
                // 放在输入区正上方的视觉中轴，不与用户气泡或右侧滚动条争抢空间。
                .padding(.bottom, isCompactPhone ? 6 : 10)
            }

            if !isTimelineReadable {
                // 列表必须先进入视图层级才能获得真实高度并定位到底部。用真实画布
                // 只覆盖首次尾部布局窗口，不等待后台网络补齐。
                ConversationTimelineStabilizingCover(
                    backgroundColor: UIColor(tokens.conversationCanvasBackground)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background {
            ConversationTimelineInteraction(
                controller: scrollController,
                store: sessionStore,
                input: incomingIdentity,
                isPhone: phoneKeyboardVisible != nil
            ) {
                publishTimelineSource(source, provider: timelineProvider, activeTurn: activeTurn)
            }
        }
        .task(id: skillRequest) {
            guard let skillRequest, skillRequest.scope.runtimeProvider == "claude" else { return }
            await sessionStore.refreshClaudeSkills(skillRequest)
        }
        .task(id: handoff) {
            guard let handoff, !Task.isCancelled,
                  handoff == notificationHandoff(in: presentedSnapshot),
                  let reading = sessionStore.notificationNavigation.reading else { return }
            if scrollController.resumeNotificationReading(rowID: handoff.rowID, offset: reading.scrollOffset) {
                sessionStore.notificationNavigation.reading = nil
            }
        }
        .background {
            // 行更新时目标会短暂为空。只让实际可见的回复持有计时任务，避免空目标替换掉新行的确认。
            if let readTarget {
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .task(id: readTarget) {
                        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                        await sessionStore.acknowledgeVisibleResult(readTarget) {
                            !Task.isCancelled && !scrollController.isInteracting && scrollController.mode == .followingTail
                                && scrollController.visibleTailRows.contains(readTarget.messageID)
                        }
                    }
            }
        }
        .onAppear {
            guard ConversationTimelineForegroundGate.shouldPublishSnapshot(isActive: isPhoneDetailActive) else {
                return
            }
            publishTimelineSource(source, provider: timelineProvider, activeTurn: activeTurn)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            timestampFormattingGeneration &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
            timestampFormattingGeneration &+= 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            timestampFormattingGeneration &+= 1
        }
        .onDisappear {
            scrollController.invalidate()
        }
        .sheet(item: $presentedTurnFiles) { context in
            TurnFilesSheet(context: context) { changes in
                showFileChanges(changes)
            }
        }
        .quickLookPreview($turnFilePreviewURL)
    }

    // 只收回已失效的技能元数据，保留非活跃时间线的行快照和滚动位置。
    private func frozenRowContext(for renderedScope: ScopedSessionID) -> ConversationTimelineFrozenRowContext {
        var context = frozenRowContextBox.lastActive
        guard !context.skills.isEmpty else { return context }
        let sessionID = renderedScope.sessionID
        let scope = sessionStore.sessionsByID[sessionID].flatMap(timelineSkillScope)
        var currentClaudeSkills: [SkillCapability]?
        if scope?.runtimeProvider == "claude" {
            let request = sessionStore.conversationSkillRequest(for: scope, displayedSessionID: sessionID)
            currentClaudeSkills = sessionStore.conversationSkills(for: request)
        }
        context.skills = context.resolvedSkills(
            for: scope, sessionID: sessionID, currentClaudeSkills: currentClaudeSkills
        )
        return context
    }

    private func timelineSkillScope(for session: AgentSession) -> ConversationSkillScope? {
        sessionStore.conversationSkillScope(
            for: session, runtimeProvider: session.runtimeProvider ?? session.source,
            fallbackCWD: explicitSessionID == nil && session.id == sessionStore.selectedSessionID
                ? sessionStore.selectedCommandActionPath : nil
        )
    }

    @ViewBuilder
    private func timelineListRow(
        _ item: ConversationTimelineItem,
        at index: Int,
        in timelineItems: [ConversationTimelineItem],
        insets: EdgeInsets,
        provider: ConversationTimelineProvider,
        activeUserDeliveryMessageID: UUID?,
        crossSessionOriginMessageID: UUID?,
        skills: [SkillCapability],
        timestampSeparator: String?,
        timestampPlacement: ConversationTimestampPlacement,
        tokens: ThemeTokens
    ) -> some View {
#if DEBUG
        let _ = Self.testingRowObserver?(item.id, scrollController)
#endif
        Group {
            if let timestampSeparator {
                VStack(spacing: ConversationMetrics.turnSpacing / 2) {
                    Text(timestampSeparator)
                        .font(themeStore.uiFont(size: separatorSize, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(tokens.conversationTertiaryText)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("conversation.timeline.timestampSeparator")
                    timelineRow(
                        item,
                        at: index,
                        in: timelineItems,
                        provider: provider,
                        activeUserDeliveryMessageID: activeUserDeliveryMessageID,
                        crossSessionOriginMessageID: crossSessionOriginMessageID,
                        skills: skills
                    )
                }
            } else {
                timelineRow(
                    item,
                    at: index,
                    in: timelineItems,
                    provider: provider,
                    activeUserDeliveryMessageID: activeUserDeliveryMessageID,
                    crossSessionOriginMessageID: crossSessionOriginMessageID,
                    skills: skills
                )
            }
        }
        .environment(\.conversationTimestampPlacement, timestampPlacement)
        .modifier(ConversationHistoryAnchorGeometryModifier(
            // List 只实例化视口附近的少量 cell。持续量这些真实行，才能在派生行 ID
            // 重建时仍按 raw message UUID 选中锚点。
            isEnabled: !outerAnchorMessageIDs(for: item).isEmpty,
            messageIDs: outerAnchorMessageIDs(for: item),
            action: anchorFrameRecorder(),
            bindView: anchorViewBinder()
        ))
        .frame(minHeight: item.isActivityStep ? 0 : systemMinimumRowContentHeight(insets: insets))
    }

    /// List 的系统最小行高包含行 inset，随系统版本和字号变化；这里读的是 List 外层的原值。
    private func systemMinimumRowContentHeight(insets: EdgeInsets) -> CGFloat {
        max(0, defaultMinListRowHeight - insets.top - insets.bottom)
    }

    private func outerAnchorMessageIDs(for item: ConversationTimelineItem) -> [UUID] {
        item.anchorMessageIDs
    }

    @ViewBuilder
    private func timelineRow(
        _ item: ConversationTimelineItem,
        at index: Int,
        in timelineItems: [ConversationTimelineItem],
        provider: ConversationTimelineProvider,
        activeUserDeliveryMessageID: UUID?,
        crossSessionOriginMessageID: UUID?,
        skills: [SkillCapability]
    ) -> some View {
        switch item {
        case .progress(let turnID):
            if let scope = presentedSnapshot.scope,
               let slot = sessionStore.contextStore.turnProgress.slot(for: scope, turn: turnID) {
                ConversationTurnProgressCard(
                    slot: slot,
                    canNavigate: sessionStore.appStore.activeHostScope.profileID == scope.profileID
                        && (sessionStore.selectedSessionID == scope.sessionID
                            || (sessionStore.relatedSessionSocketID == scope.sessionID && sessionStore.relatedSessionSocket != nil)),
                    turnID: turnID
                )
                .modifier(ConversationProgressScrollState(controller: scrollController))
                .id(TurnProgressCardIdentity(scope: scope, turn: turnID))
            }
        case .message(let message) where message.activityPayload?.asyncQuestion != nil:
            ConversationAsyncQuestionCard(message: message, layout: layout, sessionID: displayedSessionID)
        case .message(let message) where message.activityPayload?.needsDesktopWorktreeNotice == true:
            ConversationDesktopWorktreeNotice(message: message, layout: layout)
        case .message(let message) where message.activityPayload?.turnHint != nil:
            if let hint = message.activityPayload?.turnHint {
                let presentation = SessionRuntimePresentation(
                    runtimeProvider: sessionStore.selectedSession?.runtimeProvider ?? "claude",
                    source: sessionStore.selectedSession?.source ?? "claude"
                )
                ConversationTurnHintCard(
                    hint: hint,
                    layout: layout,
                    canAct: canActOnTurnHint(message),
                    runtimePresentation: presentation,
                    onAction: { action in
                        startTurnHintAction(action, from: message)
                    }
                )
            }
        case .message(let message), .processMessage(let message):
            MessageRow(
                message: message,
                themeVersion: themeStore.themeVersion,
                layout: layout,
                showsActiveDeliveryStatus: message.id == activeUserDeliveryMessageID,
                showsCrossSessionOrigin: message.id == crossSessionOriginMessageID,
                skills: skills,
                retry: { message in
                    Task { await sessionStore.retryFailedUserMessage(message) }
                },
                stop: {
                    sessionStore.interruptSelectedTurn()
                },
                previewFile: { path in
                    try await sessionStore.previewFile(path: path)
                },
                htmlProvider: provider,
                suppressesDocumentFileReferences: isAssistantDocumentFollowedByFileChanges(
                    at: index,
                    in: timelineItems
                ),
                allowsSkillNameFallback: provider != .claude
            )
                .equatable()
                .padding(.leading, item.isProcessStep ? 12 : 0)
        case .activity(let message):
            let itemID = ConversationTimelineItem.activityID(for: message)
            ConversationActivityRow(
                message: message,
                layout: layout,
                provider: provider,
                showsDetailedTranscript: showsDetailedTranscript,
                isExpanded: showsDetailedTranscript || expandedActivityIDs.contains(itemID),
                toggle: {
                    toggleActivityDetails(itemID: itemID)
                }
            )
                .equatable()
                .padding(.leading, 12)
        case .processGroup(let group):
            let paired = ConversationTimelineItem.pairedChanges(after: index, in: timelineItems)
            let process = ConversationProcessGroupRow(
                group: group, layout: layout,
                showsDetailedTranscript: showsDetailedTranscript,
                toggle: { toggleProcess(group) },
                inline: paired != nil
            )
            if let changes = paired {
                fileActions(changes, at: index + 1, in: timelineItems, provider: provider, process: process)
            } else {
                process.equatable()
            }
        case .fileChanges(let changes):
            fileActions(changes, at: index, in: timelineItems, provider: provider)
        }
    }

    private func fileActions(
        _ changes: ConversationFileChanges,
        at index: Int,
        in timelineItems: [ConversationTimelineItem],
        provider: ConversationTimelineProvider,
        process: ConversationProcessGroupRow? = nil
    ) -> some View {
        let workspacePath = sessionStore.selectedProject?.path ?? sessionStore.selectedSession?.dir
        let summary = turnFileChangesSummary(
            for: changes,
            at: index,
            in: timelineItems,
            provider: provider,
            workspacePath: workspacePath
        )
        return TurnFilesCapsuleBar(
            summary: summary,
            maxWidth: layout.assistantBubbleMaxWidth,
            previewingPath: previewingTurnFilePath,
            previewError: turnFilePreviewError,
            onOpenChangesSheet: {
                if summary.modifiedFiles.isEmpty && summary.referencedFiles.isEmpty {
                    showFileChanges(changes)
                } else {
                    presentedTurnFiles = TurnFilesSheetContext(summary: summary, workspacePath: workspacePath)
                }
            },
            onPreviewReference: { reference in
                Task { await previewTurnFileReference(reference) }
            },
            process: process
        )
    }

    private func isAssistantDocumentFollowedByFileChanges(
        at index: Int,
        in timelineItems: [ConversationTimelineItem]
    ) -> Bool {
        guard index + 1 < timelineItems.count,
              case .fileChanges = timelineItems[index + 1],
              case .message(let message) = timelineItems[index] else {
            return false
        }
        return message.role == .assistant
            && message.kind == .message
            && message.activityPayload == nil
            && message.sendStatus != .sending
    }

    private func turnFileChangesSummary(
        for changes: ConversationFileChanges,
        at index: Int,
        in timelineItems: [ConversationTimelineItem],
        provider: ConversationTimelineProvider,
        workspacePath: String?
    ) -> TurnFileChangesSummary {
        let neededIDs = Set(changes.messageIDs)
        var matchedMessages: [UUID: ConversationMessage] = [:]
        var cursor = index - 1
        while cursor >= 0 && matchedMessages.count < neededIDs.count {
            switch timelineItems[cursor] {
            case .processGroup(let group):
                for msg in group.messages where neededIDs.contains(msg.id) {
                    matchedMessages[msg.id] = msg
                }
            case .activity(let msg), .processMessage(let msg):
                if neededIDs.contains(msg.id) {
                    matchedMessages[msg.id] = msg
                }
            case .message(let msg):
                if msg.role == .user {
                    cursor = -1
                    continue
                }
                if neededIDs.contains(msg.id) {
                    matchedMessages[msg.id] = msg
                }
            case .fileChanges, .progress:
                break
            }
            cursor -= 1
        }

        var documentReferences: [ConversationFileReference] = []
        if index > 0,
           case .message(let previous) = timelineItems[index - 1],
           previous.role == .assistant,
           previous.kind == .message,
           previous.activityPayload == nil,
           previous.sendStatus != .sending {
            let displayContent = ConversationMarkdownPresentation.displayContent(from: previous.content)
            let plan = MessageRenderPlanCache.shared.plan(for: previous, rendering: displayContent)
            let allRefs = ConversationFileReferencePresentation.references(in: previous.content, renderedBlocks: plan.blocks)
            let htmlEnabled = previous.sendStatus == .confirmed && provider != .deepseek
                && (displayContent.contains("<mimi-visualization ")
                    || displayContent.range(of: ".html", options: .caseInsensitive) != nil)
            let htmlPaths: Set<String> = htmlEnabled
                ? HTMLArtifactPresentation(
                    blocks: plan.blocks,
                    references: allRefs,
                    codexItem: provider == .codex
                        ? HTMLArtifact.Item(turnID: previous.turnID, itemID: previous.itemID)
                        : nil,
                    workspace: workspacePath,
                    acceptsEmbeds: provider == .agy
                ).paths
                : []
            documentReferences = allRefs.filter {
                !ConversationFileReferenceDetector.isImagePath($0.path) && !htmlPaths.contains($0.path)
            }
        }

        return TurnFileChangesSummary.build(
            for: changes,
            messagesByID: matchedMessages,
            references: documentReferences,
            workspacePath: workspacePath
        )
    }

    @MainActor
    private func previewTurnFileReference(_ reference: ConversationFileReference) async {
        guard previewingTurnFilePath == nil else { return }
        previewingTurnFilePath = reference.path
        turnFilePreviewError = nil
        defer {
            if previewingTurnFilePath == reference.path {
                previewingTurnFilePath = nil
            }
        }
        do {
            turnFilePreviewURL = try await sessionStore.previewFile(path: reference.path)
        } catch {
            turnFilePreviewError = FilePreviewErrorPresentation.message(for: error)
        }
    }

    private func canActOnTurnHint(_ message: ConversationMessage) -> Bool {
        guard displayedSessionID == sessionStore.selectedSessionID else { return false }
        return sessionStore.captureTurnHintActionTarget(for: message) != nil
    }

    /// target 在这个同步回调里捕获，不能移进 Task；否则页面切换可能先于目标绑定。
    private func startTurnHintAction(
        _ action: ConversationTurnHint.UserAction,
        from message: ConversationMessage
    ) -> Task<Bool, Never>? {
        guard displayedSessionID == sessionStore.selectedSessionID,
              let target = sessionStore.captureTurnHintActionTarget(for: message) else {
            return nil
        }
        return Task { @MainActor in
            await sessionStore.sendTurnHintAction(action, target: target)
        }
    }

    private func toggleActivityDetails(itemID: String) {
        guard !showsDetailedTranscript else { return }
        let expanding = !expandedActivityIDs.contains(itemID)
        if expanding {
            // 用户进入单项详情后保留所属过程，避免完成事件打断正在阅读的内容。
            for case .processGroup(let group) in presentedSnapshot.rows
                where group.messages.contains(where: { ConversationTimelineItem.activityID(for: $0) == itemID }) {
                expandedProcessMessageIDs.formUnion(group.messages.map(\.id))
                collapsedProcessMessageIDs.subtract(group.messages.map(\.id))
            }
        }
        scrollController.expansionChanged(itemID, isExpanded: expanding, isAnimated: false)
        if expanding { expandedActivityIDs.insert(itemID) } else { expandedActivityIDs.remove(itemID) }
    }

    private func toggleProcess(_ group: ConversationProcessGroup) {
        guard !showsDetailedTranscript else { return }
        if group.isExpanded {
            expandedProcessMessageIDs.subtract(group.messages.map(\.id))
            collapsedProcessMessageIDs.formUnion(group.messages.map(\.id))
        } else if let anchor = group.messages.first?.id {
            expandedProcessMessageIDs.insert(anchor)
            collapsedProcessMessageIDs.subtract(group.messages.map(\.id))
        }
    }

    private func showFileChanges(_ changes: ConversationFileChanges) {
        let previousExpanded = expandedProcessMessageIDs
        let previousCollapsed = collapsedProcessMessageIDs
        expandedProcessMessageIDs.formUnion(changes.messageIDs)
        for case .processGroup(let group) in presentedSnapshot.rows
            where group.messages.contains(where: { changes.messageIDs.contains($0.id) }) {
            collapsedProcessMessageIDs.subtract(group.messages.map(\.id))
        }
        let allChangesVisible = changes.messageIDs.allSatisfy {
            presentedSnapshot.rowIDs.contains("activity:\($0.uuidString)")
        }
        let presentationChanged = previousExpanded != expandedProcessMessageIDs
            || previousCollapsed != collapsedProcessMessageIDs
        if allChangesVisible, !presentationChanged {
            scrollController.revealItem(changes.firstActivityID)
        } else {
            // 保留过程本身也会发布快照，定位必须在那之后执行，不能被 prepare 取消。
            pendingFileActivityID = changes.firstActivityID
        }
    }

    private static func activeUserDeliveryMessageID(in messages: [ConversationMessage]) -> UUID? {
        // 只把“最新一条还没看到 assistant 回复的用户输入”标成活跃发送态；
        // assistant 气泡一出现，等待文案就收起，避免旧消息长期挂着“等待回复”。
        for message in messages.reversed() {
            if message.role == .assistant && message.kind == .message {
                return nil
            }
            if message.role == .user,
               message.kind == .message,
               message.userDelivery != .desktopQueued,
               message.sendStatus == .sending || message.sendStatus == .sent || message.sendStatus == .failed {
                return message.id
            }
        }
        return nil
    }

    private static func crossSessionOriginMessageID(
        session: AgentSession?,
        messages: [ConversationMessage]
    ) -> UUID? {
        guard let initialUserMessage = messages.first(where: {
            $0.role == .user && $0.kind == .message
        }),
        ConversationOriginPresentation.isCreatedFromAnotherConversation(
            session: session,
            initialUserContent: initialUserMessage.content
        ) else {
            return nil
        }
        return initialUserMessage.id
    }

    /// `liveStatusReadiness` 为 nil 表示尾部没有实时状态行。
    static func shouldShowInlineHistoryLoading(
        timelineItemsAreEmpty: Bool,
        isHistoryLoading: Bool,
        isLoadingEarlierHistory: Bool,
        hasHistorySavingsNotice: Bool,
        liveStatusReadiness: ConversationReadiness?
    ) -> Bool {
        !timelineItemsAreEmpty
            && isHistoryLoading
            && !isLoadingEarlierHistory
            && !hasHistorySavingsNotice
            // 实时状态行已占据尾部：恢复历史时它显示「正在恢复会话…」，已连接后的后台刷新
            // 不另起第二行，也不换掉时长、阶段或连接告警（#537、#782）。
            && liveStatusReadiness == nil
    }

    private var loadEarlierRow: some View {
        HStack {
            Spacer()
            Button {
                let sessionID = displayedSessionID
                Task { @MainActor in
                    await loadEarlierHistory(sessionID: sessionID)
                }
            } label: {
                if sessionStore.isLoadingEarlierHistory(sessionID: displayedSessionID) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(workbenchSecondaryText)
                } else {
                    if let id = displayedSessionID, sessionStore.earlierHistoryFailures.contains(id) {
                        Label(L10n.text("ui.retry_earlier_history"), systemImage: "arrow.clockwise")
                    } else {
                        Label(L10n.text("ui.load_older_messages"), systemImage: "clock.arrow.circlepath")
                    }
                }
            }
            .font(themeStore.uiFont(.caption, weight: .medium))
            .buttonStyle(.borderless)
            .foregroundStyle(workbenchSecondaryText)
            .disabled(
                sessionStore.isLoadingEarlierHistory(sessionID: displayedSessionID)
            )
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(statusChipBackground, in: Capsule())
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func visibleReadTarget(latest: String?, rows: [ConversationTimelineItem], revision: UInt64) -> VisibleSessionResult? {
        // 通知预览会禁用下层工作台。时间线此时要排版和定位，但用户还看不到列表里的最新回复。
        guard let latest, isEnabled, scenePhase == .active, !scrollController.visibleTailRows.isEmpty,
              !scrollController.isInteracting, scrollController.mode == .followingTail, !historyFailureIsShownInStatusStrip,
              let id = displayedSessionID, id == sessionStore.selectedSessionID,
              !sessionStore.isCachedPreviewSession(id),
              let session = sessionStore.sessionsByID[id], sessionStore.isHistorySessionUnread(session),
              !sessionStore.isShowingHistoryLoading(sessionID: id) else { return nil }
        let lease = sessionStore.currentSelectionLease()
        let connection = session.codexStateConnection
        var local: VisibleSessionResult.Local?
        if session.codexReceipt == nil {
            guard connection != nil || sessionStore.deferredNotificationRead?.lease == lease,
                  let completion = sessionStore.historyReadStateBySessionID[id]?.latestCompletion else { return nil }
            local = .init(completion: completion, revision: revision, replyID: latest)
        }
        for case let .message(message) in rows.reversed()
            where (message.stableID ?? message.id.uuidString) == latest {
            let rowID = ConversationTimelineItem.message(message).id
            guard let turn = message.turnID, !turn.isEmpty,
                  scrollController.visibleTailRows.contains(rowID) else { return nil }
            return VisibleSessionResult(
                lease: lease, connectionID: connection, receipt: session.codexReceipt,
                local: local, turnID: turn, messageID: rowID
            )
        }
        return nil
    }

    private func shouldShowReturnToTailButton(timelineItems: [ConversationTimelineItem]) -> Bool {
        !timelineItems.isEmpty && scrollController.canReturnToTail
    }

    private var returnToTailAccessibilityLabel: String {
        scrollController.hasUnseenTail ? L10n.text("ui.return_to_the_bottom_to_view_new_messages") : L10n.text("ui.back_to_latest_news")
    }

    /// 当前会话的历史加载失败已由顶部状态条展示（只看详情页本身的会话，不看分栏里的其他会话）。
    private var historyFailureIsShownInStatusStrip: Bool {
        guard explicitSessionID == nil, let notice = sessionStore.selectedHistorySavingsNotice else {
            return false
        }
        return notice.kind == .summaryFailed || notice.kind == .fullFailed
    }

    private var emptyState: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        return VStack(spacing: 18) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(themeStore.uiFont(size: 32, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tokens.accentText)
                .accessibilityHidden(true)

            VStack(spacing: 10) {
                Text(L10n.text("ui.start_this_conversation"))
                    .font(themeStore.uiFont(size: 22, weight: .semibold))
                    .foregroundStyle(workbenchPrimaryText)
                    .accessibilityAddTraits(.isHeader)
                Text(L10n.text("ui.enter_your_tasks_below_and_mimi_remote_retains"))
                    .font(themeStore.uiFont(size: 16))
                    .lineSpacing(4)
                    .foregroundStyle(tokens.conversationSecondaryText)
                    .frame(maxWidth: 320)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            if let directoryPath = emptyStateDirectoryPath {
                HStack(spacing: 7) {
                    Image(systemName: "folder")
                    Text(directoryPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(themeStore.uiFont(size: ConversationMetrics.metadataSize))
                .foregroundStyle(tokens.conversationSecondaryText)
                .padding(.vertical, 4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L10n.format("ui.directory_value", directoryPath))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 28)
        .frame(maxWidth: layout.emptyStateMaxWidth)
        .frame(maxWidth: .infinity)
    }

    private var emptyStateDirectoryPath: String? {
        let candidates = [
            displayedSessionID.flatMap { sessionStore.sessionsByID[$0]?.dir },
            sessionStore.selectedProject?.path
        ]
        for candidate in candidates {
            let path = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !path.isEmpty {
                return path
            }
        }
        return nil
    }

    private var localDraft: AgentSession? {
        guard explicitSessionID == nil, let draft = sessionStore.selectedSession, draft.isLocalDraft else { return nil }
        return draft
    }

    static func showsDraftGuidanceAfterMessages(
        blocker: ConversationSendBlocker?,
        headerEmbedsTargetMenu: Bool
    ) -> Bool {
        blocker != nil || !headerEmbedsTargetMenu
    }

    private func draftGuidance(_ draft: AgentSession, hasMessages: Bool) -> some View {
        LocalDraftGuidanceView(
            draft: draft,
            hasMessages: hasMessages,
            layout: layout,
            runtimeCheckState: localDraftRuntimeCheckState,
            onOpenWorkspace: { onOpenDraftWorkspace?() },
            onRetryRuntimeCheck: { onRetryDraftRuntimeCheck?() },
            onReconnectHost: { await onReconnectDraftHost?() }
        )
    }

    @ViewBuilder
    private func timelineEmptyState(isHistoryLoading: Bool) -> some View {
        if let draft = localDraft {
            draftGuidance(draft, hasMessages: false)
        } else if isHistoryLoading {
            // 详情首屏只保留静态说明；列表页的加载圆环继续由 SessionListView 展示。
            // 状态仍留在时间线行里，避免历史到达时改变滚动锚点或贴底逻辑。
            Text(L10n.text("ui.loading_session_records"))
                .font(themeStore.uiFont(.subheadline))
                .foregroundStyle(workbenchSecondaryText)
                .accessibilityIdentifier("conversation.historyLoading")
                .allowsHitTesting(false)
        } else if historyFailureIsShownInStatusStrip {
            // 顶部状态条已经写明原因并带重试；这里只说结论，不重复原因，也不显示新会话占位（#718）。
            Text(L10n.text("ui.session_record_loading_failed"))
                .font(themeStore.uiFont(.subheadline))
                .foregroundStyle(workbenchSecondaryText)
                .accessibilityIdentifier("conversation.historyLoadFailed")
        } else if let error = sessionStore.visibleConversationError?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty {
            ContentUnavailableView {
                Label(L10n.text("ui.session_record_loading_failed"), systemImage: "exclamationmark.triangle")
            } description: {
                // 只展示翻译后的结论；原始错误在顶部错误条的「显示详情」里（#508）。
                Text(sessionStore.errorPresentation?.message ?? UserFacingError(rawMessage: error).message)
            } actions: {
                Button(L10n.text("ui.try_again")) {
                    Task { await sessionStore.refreshCurrentContext() }
                }
                .buttonStyle(.bordered)
            }
        } else {
            emptyState
        }
    }

    private var statusChipBackground: Color {
        themeStore.tokens(for: colorScheme).elevatedSurface
    }

    private var workbenchPrimaryText: Color {
        themeStore.tokens(for: colorScheme).primaryText
    }

    private var workbenchSecondaryText: Color {
        themeStore.tokens(for: colorScheme).secondaryText
    }

    private struct NotificationHandoff: Equatable {
        let readingID: UUID
        let rowID: String
    }

    private func notificationHandoff(in snapshot: ConversationTimelineSnapshot) -> NotificationHandoff? {
        guard explicitSessionID == nil, isPhoneDetailActive, scenePhase == .active,
              let reading = sessionStore.notificationNavigation.reading, let id = reading.positioningID,
              sessionStore.notificationNavigation.hasCommitted(reading.delivery.navigationIntent),
              reading.scope == sessionStore.appStore.activeHostScope,
              let session = sessionStore.selectedSession, session.id == reading.threadID || session.resumeID == reading.threadID,
              snapshot.scope == conversationStore.scopedSessionID(for: session.id),
              scrollController.isReadable, !scrollController.isInteracting else { return nil }
        for case .message(let message) in snapshot.rows where reading.matchesReply(message) {
            return NotificationHandoff(readingID: id, rowID: ConversationTimelineItem.message(message).id)
        }
        return nil
    }

    private func publishTimelineSource(
        _ source: ConversationTimelineSourceSnapshot,
        provider: ConversationTimelineProvider,
        activeTurn: ConversationTimelineActiveTurn?
    ) {
        guard ConversationTimelineForegroundGate.shouldPublishSnapshot(isActive: isPhoneDetailActive) else {
            return
        }
        HostSwitchSignpost.begin(
            "conversation_timeline_projection",
            metadata: "messages=\(source.messages.count) revision=\(source.revision) interacting=\(scrollController.isInteracting)"
        )
        let effectiveTimestampLocale = ConversationTimestampSeparatorPolicy.effectiveLocale(
            appLocale: locale
        )
        let snapshot = timelineItemCache.snapshot(
            from: source,
            progress: sessionStore.contextStore.turnProgress.layout(for: source.scope),
            provider: provider,
            showsDetailedTranscript: showsDetailedTranscript,
            expandedProcessMessageIDs: presentedSnapshot.scope == source.scope ? expandedProcessMessageIDs : [],
            collapsedProcessMessageIDs: presentedSnapshot.scope == source.scope ? collapsedProcessMessageIDs : [],
            activeTurn: activeTurn,
            suspendingUpdates: scrollController.isInteracting,
            calendar: calendar,
            locale: effectiveTimestampLocale
        )
        let reusedPresentedSnapshot = snapshot.scope == presentedSnapshot.scope
            && snapshot.revision == presentedSnapshot.revision
        let measuredProjectionMode: ConversationTimelineProjectionMode = reusedPresentedSnapshot
            ? .reused
            : snapshot.projectionMode
        let measuredMessageCount = reusedPresentedSnapshot ? 0 : snapshot.projectedMessageCount
        HostSwitchSignpost.end(
            "conversation_timeline_projection",
            metadata: "mode=\(measuredProjectionMode) projected=\(measuredMessageCount) rows=\(snapshot.rows.count)"
        )
        let nextCanLoadEarlier = sessionStore.canLoadEarlierHistory(sessionID: displayedSessionID)
        guard scrollController.prepare(
            snapshot, canvas: UIColor(themeStore.tokens(for: colorScheme).conversationCanvasBackground)
        ) else {
            if !scrollController.isInteracting, presentedCanLoadEarlierHistory != nextCanLoadEarlier {
                presentedCanLoadEarlierHistory = nextCanLoadEarlier
            }
            return
        }
        if explicitSessionID == nil, isPhoneDetailActive, !snapshot.rows.isEmpty {
            timelineLayoutHandoff?.attach(
                scrollController, snapshot: snapshot, lease: sessionStore.currentSelectionLease(),
                versions: source.versions, compact: usesCompactNavigation
            )
        }
        if presentedSnapshot.scope != snapshot.scope {
            expandedActivityIDs.removeAll()
            expandedProcessMessageIDs.removeAll()
            collapsedProcessMessageIDs.removeAll()
            pendingFileActivityID = nil
        }
        if !snapshot.rows.isEmpty, presentedSnapshot.rows.isEmpty || presentedSnapshot.scope != snapshot.scope {
            HostSwitchSignpost.event("first_text_visible")
        }
        presentedCanLoadEarlierHistory = nextCanLoadEarlier
        presentedSnapshot = snapshot
        ConversationScrollDiagnostics.shared.record(
            "projection",
            "revision=\(snapshot.revision) rows=\(snapshot.rows.count) changes=\(snapshot.changes.rawValue) mode=\(snapshot.projectionMode) projected=\(snapshot.projectedMessageCount)"
        )
        scrollController.snapshotWasPublished()
        if let target = pendingFileActivityID, snapshot.rowIDs.contains(target) {
            pendingFileActivityID = nil
            scrollController.revealItem(target)
        }
    }

    private func makeEnvironmentBridge(
        automaticPreviewMessageID: String?
    ) -> ConversationTimelineEnvironmentBridge {
        ConversationTimelineEnvironmentBridge(
            sessionStore: sessionStore,
            conversationStore: conversationStore,
            themeStore: themeStore,
            colorScheme: colorScheme,
            dynamicTypeSize: dynamicTypeSize,
            locale: locale,
            calendar: calendar,
            layoutDirection: layoutDirection,
            scenePhase: scenePhase,
            openURL: openURL,
            defaultMinListRowHeight: defaultMinListRowHeight,
            conversationDetailedTranscript: detailedTranscript,
            phoneConversationDetailIsActive: isPhoneDetailActive,
            phoneConversationKeyboardVisible: phoneKeyboardVisible,
            openSubagentSession: openSubagentSession,
            presentConversationImageGallery: presentConversationImageGallery,
            conversationHTMLContext: conversationHTMLContext,
            conversationA2UIContext: conversationA2UIContext,
            automaticPreviewMessageID: automaticPreviewMessageID,
            conversationOpenDevices: conversationOpenDevices,
            horizontalSizeClass: horizontalSizeClass,
            verticalSizeClass: verticalSizeClass,
            workbenchHeaderEmbedsDraftTargetMenu: headerEmbedsDraftTargetMenu,
            copyTechnicalDetail: copyTechnicalDetail,
            themeInterfaceStyle: themeInterfaceStyle,
            themePreset: themePreset,
            themeSystemColorScheme: themeSystemColorScheme,
            mediaLayoutWillChange: scrollController.mediaLayoutWillChange,
            deferredMedia: scrollController.mediaReadyDuringScroll,
            bindAnchorView: anchorViewBinder()
        )
    }

    private func makeEnvironmentToken(
        rowContext: ConversationTimelineFrozenRowContext,
        automaticPreviewMessageID: String?
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(layout.horizontalInset)
        hasher.combine(layout.assistantBubbleMaxWidth)
        hasher.combine(layout.userBubbleMaxWidth)
        hasher.combine(layout.messageSideSpacer)
        hasher.combine(layout.assistantSideSpacer)
        hasher.combine(layout.emptyStateMaxWidth)
        hasher.combine(defaultMinListRowHeight)
        hasher.combine(separatorSize)
        hasher.combine(themeStore.themeVersion)
        hasher.combine(colorScheme)
        hasher.combine(dynamicTypeSize)
        hasher.combine(locale.identifier)
        hasher.combine(calendar.identifier)
        hasher.combine(calendar.timeZone.identifier)
        hasher.combine(layoutDirection)
        hasher.combine(scenePhase)
        hasher.combine(accessibilityReduceMotion)
        hasher.combine(accessibilityReduceTransparency)
        hasher.combine(accessibilityVoiceOverEnabled)
        hasher.combine(showsDetailedTranscript)
        hasher.combine(isPhoneDetailActive)
        hasher.combine(phoneKeyboardVisible)
        hasher.combine(headerEmbedsDraftTargetMenu)
        hasher.combine(horizontalSizeClass)
        hasher.combine(verticalSizeClass)
        if let htmlContext = conversationHTMLContext {
            let htmlScope = htmlContext.scope
            hasher.combine(String(describing: htmlScope.selection))
            hasher.combine(htmlScope.provider)
            hasher.combine(htmlScope.workspace)
            hasher.combine(htmlScope.socketGeneration)
            hasher.combine(htmlScope.credentialGeneration)
            hasher.combine(htmlScope.allowsVisualization)
            hasher.combine(htmlScope.available)
            hasher.combine(ObjectIdentifier(htmlContext.previews))
        }
        if let a2uiContext = conversationA2UIContext {
            let a2uiScope = a2uiContext.scope
            hasher.combine(String(describing: a2uiScope.selection))
            hasher.combine(a2uiScope.provider)
            hasher.combine(a2uiScope.socketGeneration)
            hasher.combine(a2uiScope.credentialGeneration)
            hasher.combine(a2uiScope.allowsA2UI)
            hasher.combine(a2uiScope.available)
            hasher.combine(ObjectIdentifier(a2uiContext.controller))
            if let sessionID = a2uiContext.scope.selection.sessionID {
                let matching = a2uiContext.descriptorsByItem
                    .filter { $0.key.sessionID == sessionID }
                    .sorted { ($0.key.turnID, $0.key.itemID) < ($1.key.turnID, $1.key.itemID) }
                hasher.combine(matching.count)
                for (key, descriptors) in matching {
                    hasher.combine(key)
                    hasher.combine(descriptors)
                }
            }
        }
        hasher.combine(automaticPreviewMessageID)
        hasher.combine(themeInterfaceStyle)
        hasher.combine(themePreset)
        hasher.combine(themeSystemColorScheme)
        hasher.combine(rowContext.provider)
        hasher.combine(rowContext.skillScope)
        hasher.combine(rowContext.skillSessionID)
        hasher.combine(rowContext.skills)
        return hasher.finalize()
    }

    private func buildCollectionRows(
        snapshot: ConversationTimelineSnapshot,
        rowContext: ConversationTimelineFrozenRowContext,
        tailStatus: ConversationLiveStatusRow.Content?,
        tokens: ThemeTokens
    ) -> [ConversationTimelineCollectionRow] {
        let timelineItems = snapshot.rows
        let failures = displayedSessionID.flatMap { sessionStore.historyItemFailures[$0] } ?? [:]
        if timelineItems.isEmpty && failures.isEmpty && !rowContext.canLoadEarlierHistory {
            let isLocalDraftEmpty = explicitSessionID == nil
                && sessionStore.selectedSession?.isLocalDraft == true
            var hasher = Hasher()
            hasher.combine(rowContext.isHistoryLoading)
            hasher.combine(isLocalDraftEmpty)
            hasher.combine(historyFailureIsShownInStatusStrip)
            hasher.combine(sessionStore.visibleConversationError)
            hasher.combine(emptyStateDirectoryPath)
            hasher.combine(localDraft?.id)
            hasher.combine(localDraft.flatMap { sessionStore.sendBlocker(for: $0) }.map { String(describing: $0) })
            hasher.combine(String(describing: localDraftRuntimeCheckState))
            let insets = layout.messageRowInsets
            let descriptor = ConversationTimelineLayoutItem(
                id: Self.timelineEmptyStateRowID,
                contentHash: hasher.finalize(),
                estimatedHeight: 240,
                minimumHeight: defaultMinListRowHeight,
                anchorMessageIDs: []
            )
            return [
                ConversationTimelineCollectionRow(descriptor: descriptor, insets: insets) {
                    AnyView(
                        timelineEmptyState(isHistoryLoading: rowContext.isHistoryLoading)
                            .padding(.top, isLocalDraftEmpty ? 32 : 80)
                            .frame(maxWidth: .infinity)
                    )
                }
            ]
        }

        var rows: [ConversationTimelineCollectionRow] = []
        rows.reserveCapacity(timelineItems.count + 3)

        if rowContext.canLoadEarlierHistory {
            let isLoadingEarlier = sessionStore.isLoadingEarlierHistory(sessionID: displayedSessionID)
            let insets = layout.messageRowInsets
            var hasher = Hasher()
            hasher.combine(isLoadingEarlier)
            hasher.combine(displayedSessionID.map { sessionStore.earlierHistoryFailures.contains($0) })
            let descriptor = ConversationTimelineLayoutItem(
                id: Self.timelineLoadEarlierRowID,
                contentHash: hasher.finalize(),
                estimatedHeight: max(defaultMinListRowHeight, 44),
                minimumHeight: defaultMinListRowHeight,
                anchorMessageIDs: []
            )
            rows.append(
                ConversationTimelineCollectionRow(descriptor: descriptor, insets: insets) {
                    AnyView(
                        loadEarlierRow
                            .frame(minHeight: systemMinimumRowContentHeight(insets: insets))
                    )
                }
            )
        }

        // 每个缺页只在所属轮显示一次。只有隐藏过程、没有可见消息的轮也必须能重试。
        var missing = Set(failures.keys)
        func appendRetry(_ turn: TurnID) {
            guard let id = displayedSessionID, let failure = failures[turn], missing.remove(turn) != nil else { return }
            let key = failure.oversized ? "ui.retry_oversized_turn" : "ui.retry_turn_details"
            let descriptor = ConversationTimelineLayoutItem(
                id: "history-retry:" + turn, contentHash: key.hashValue, estimatedHeight: 44,
                minimumHeight: 44, anchorMessageIDs: []
            )
            rows.append(ConversationTimelineCollectionRow(descriptor: descriptor, insets: layout.messageRowInsets) {
                AnyView(HistoryTurnRetryButton(
                    title: L10n.text(key), color: UIColor(workbenchSecondaryText),
                    pointSize: themeStore.scaledFontSize(12)
                ) {
                    sessionStore.retryHistoryItem(sessionID: id, turnID: turn)
                }.frame(minHeight: 44))
            })
        }
        let lastReplyIndex = ConversationTimestampSeparatorPolicy.lastReplyIndex(in: timelineItems)
        for index in timelineItems.indices {
            let item = timelineItems[index]
            if !missing.isEmpty, let turn = item.turnID { appendRetry(turn) }
            if case .fileChanges = item,
               ConversationTimelineItem.pairedChanges(after: index - 1, in: timelineItems) != nil {
                continue
            }
            // 这里仍按原快照下标遍历，重试行与合并行只影响输出数组的下标。
            let rowID = snapshot.rowIDs[index]
            let timestamp = snapshot.timestampSeparators[rowID]
            let insets = layout.timelineRowInsets(
                at: index, in: timelineItems, hasTimestamp: timestamp != nil
            )
            let timestampPlacement = ConversationTimestampSeparatorPolicy.placement(
                at: index, in: timelineItems, lastReplyIndex: lastReplyIndex,
                hasSeparator: timestamp != nil, calendar: calendar
            )
            let minRowHeight = item.isActivityStep ? 0 : defaultMinListRowHeight
            let contentHash = rowContentHash(
                item: item,
                at: index,
                in: timelineItems,
                timestamp: timestamp,
                timestampPlacement: timestampPlacement,
                insets: insets,
                rowContext: rowContext,
                snapshotRevision: snapshot.revision
            )
            let estimated = Self.estimatedRowHeight(
                for: item,
                hasTimestamp: timestamp != nil,
                insets: insets,
                minimumHeight: minRowHeight
            )
            let descriptor = ConversationTimelineLayoutItem(
                id: rowID,
                contentHash: contentHash,
                estimatedHeight: estimated,
                minimumHeight: minRowHeight,
                anchorMessageIDs: outerAnchorMessageIDs(for: item)
            )
            rows.append(
                ConversationTimelineCollectionRow(descriptor: descriptor, insets: insets) {
                    AnyView(
                        timelineListRow(
                            item,
                            at: index,
                            in: timelineItems,
                            insets: insets,
                            provider: rowContext.provider,
                            activeUserDeliveryMessageID: rowContext.activeUserDeliveryMessageID,
                            crossSessionOriginMessageID: rowContext.crossSessionOriginMessageID,
                            skills: rowContext.skills,
                            timestampSeparator: timestamp,
                            timestampPlacement: timestampPlacement,
                            tokens: tokens
                        )
                    )
                }
            )
        }

        for turn in missing.sorted() { appendRetry(turn) }

        if let draft = localDraft,
           Self.showsDraftGuidanceAfterMessages(
            blocker: sessionStore.sendBlocker(for: draft),
            headerEmbedsTargetMenu: headerEmbedsDraftTargetMenu
           ) {
            let blocker = sessionStore.sendBlocker(for: draft)
            var hasher = Hasher()
            hasher.combine(draft.id)
            hasher.combine(blocker.map { String(describing: $0) })
            hasher.combine(String(describing: localDraftRuntimeCheckState))
            let insets = layout.messageRowInsets
            let descriptor = ConversationTimelineLayoutItem(
                id: Self.timelineDraftGuidanceRowID,
                contentHash: hasher.finalize(),
                estimatedHeight: 140,
                minimumHeight: defaultMinListRowHeight,
                anchorMessageIDs: []
            )
            rows.append(
                ConversationTimelineCollectionRow(descriptor: descriptor, insets: insets) {
                    AnyView(draftGuidance(draft, hasMessages: true))
                }
            )
        }

        if let tailStatus {
            let insets = layout.messageRowInsets
            let descriptor = ConversationTimelineLayoutItem(
                id: Self.timelineLiveStatusRowID,
                contentHash: liveStatusContentHash(tailStatus),
                estimatedHeight: max(defaultMinListRowHeight, 44),
                minimumHeight: defaultMinListRowHeight,
                anchorMessageIDs: []
            )
            rows.append(
                ConversationTimelineCollectionRow(descriptor: descriptor, insets: insets) {
                    AnyView(
                        ConversationLiveStatusRow(content: tailStatus, layout: layout)
                            .frame(minHeight: systemMinimumRowContentHeight(insets: insets))
                    )
                }
            )
        }

        return rows
    }

    private func rowContentHash(
        item: ConversationTimelineItem,
        at index: Int,
        in timelineItems: [ConversationTimelineItem],
        timestamp: String?,
        timestampPlacement: ConversationTimestampPlacement,
        insets: EdgeInsets,
        rowContext: ConversationTimelineFrozenRowContext,
        snapshotRevision: Int
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(timestamp)
        hasher.combine(timestampPlacement)
        hasher.combine(insets.top)
        hasher.combine(insets.leading)
        hasher.combine(insets.bottom)
        hasher.combine(insets.trailing)
        switch item {
        case .message(let message), .processMessage(let message):
            hasher.combine(item.isProcessStep)
            hasher.combine(message.id)
            hasher.combine(message.role)
            hasher.combine(message.kind)
            hasher.combine(message.sendStatus)
            hasher.combine(message.clientMessageID)
            hasher.combine(message.revision)
            hasher.combine(message.userDelivery)
            hasher.combine(message.createdAt)
            hasher.combine(message.updatedAt)
            hasher.combine(message.isTimestampFallback)
            hasher.combine(message.renderFingerprint)
            hasher.combine(message.id == rowContext.activeUserDeliveryMessageID)
            hasher.combine(message.id == rowContext.crossSessionOriginMessageID)
            hasher.combine(isAssistantDocumentFollowedByFileChanges(at: index, in: timelineItems))
            hasher.combine(message.turnPayload != nil)
            if let payload = message.turnPayload {
                hasher.combine(payload.input.count)
            }
            if let activity = message.activityPayload {
                // 问答/回合提示/桌面 worktree 卡片读取实时权限与交互状态，随快照更新。
                hasher.combine(snapshotRevision)
                hasher.combine(activity)
            }
        case .activity(let message):
            let itemID = ConversationTimelineItem.activityID(for: message)
            hasher.combine(message.id)
            hasher.combine(message.revision)
            hasher.combine(message.renderFingerprint)
            hasher.combine(message.sendStatus)
            hasher.combine(expandedActivityIDs.contains(itemID))
            hasher.combine(message.activityPayload)
        case .processGroup(let group):
            hasher.combine(group.id)
            hasher.combine(group.lifecycle)
            hasher.combine(group.isExpanded)
            hasher.combine(group.failedCount)
            hasher.combine(group.messages.count)
            hasher.combine(group.messages.last?.id)
            if let changes = ConversationTimelineItem.pairedChanges(after: index, in: timelineItems) {
                hashFileActions(changes, at: index + 1, in: timelineItems, into: &hasher)
            }
        case .fileChanges(let changes):
            hashFileActions(changes, at: index, in: timelineItems, into: &hasher)
        case .progress(let turnID):
            hasher.combine(turnID)
            if let scope = presentedSnapshot.scope,
               let slot = sessionStore.contextStore.turnProgress.slot(for: scope, turn: turnID) {
                hasher.combine(ObjectIdentifier(slot))
                let canNavigate = sessionStore.appStore.activeHostScope.profileID == scope.profileID
                    && (sessionStore.selectedSessionID == scope.sessionID
                        || (sessionStore.relatedSessionSocketID == scope.sessionID && sessionStore.relatedSessionSocket != nil))
                hasher.combine(canNavigate)
            }
        }
        return hasher.finalize()
    }

    private func hashFileActions(
        _ changes: ConversationFileChanges,
        at index: Int,
        in timelineItems: [ConversationTimelineItem],
        into hasher: inout Hasher
    ) {
        hasher.combine(changes.id)
        hasher.combine(changes.messageIDs)
        hasher.combine(previewingTurnFilePath)
        hasher.combine(turnFilePreviewError)
        hasher.combine(sessionStore.selectedProject?.path ?? sessionStore.selectedSession?.dir)
        if index > 0,
           case .message(let previous) = timelineItems[index - 1],
           previous.role == .assistant,
           previous.kind == .message,
           previous.activityPayload == nil {
            hasher.combine(previous.id)
            hasher.combine(previous.revision)
            hasher.combine(previous.sendStatus)
            hasher.combine(previous.renderFingerprint)
        }
        let neededIDs = Set(changes.messageIDs)
        var matched = 0
        var cursor = index - 1
        while cursor >= 0 && matched < neededIDs.count {
            switch timelineItems[cursor] {
            case .processGroup(let group):
                for msg in group.messages where neededIDs.contains(msg.id) {
                    hasher.combine(msg.id)
                    hasher.combine(msg.revision)
                    hasher.combine(msg.activityPayload)
                    matched += 1
                }
            case .activity(let msg), .processMessage(let msg):
                if neededIDs.contains(msg.id) {
                    hasher.combine(msg.id)
                    hasher.combine(msg.revision)
                    hasher.combine(msg.activityPayload)
                    matched += 1
                }
            case .message(let msg):
                if msg.role == .user {
                    cursor = -1
                    continue
                }
                if neededIDs.contains(msg.id) {
                    hasher.combine(msg.id)
                    hasher.combine(msg.revision)
                    hasher.combine(msg.activityPayload)
                    matched += 1
                }
            case .fileChanges, .progress:
                break
            }
            cursor -= 1
        }
    }

    private func liveStatusContentHash(_ content: ConversationLiveStatusRow.Content) -> Int {
        var hasher = Hasher()
        switch content {
        case .historyLoading:
            hasher.combine(0)
        case .live(let status):
            hasher.combine(1)
            hasher.combine(status.phase.title)
            hasher.combine(status.startedAt)
            hasher.combine(status.lastActivityAt)
            hasher.combine(status.outputTokens)
            hasher.combine(String(describing: status.readiness))
            hasher.combine(status.resumingSince)
            hasher.combine(status.resumingFeedback.map { String(describing: $0) })
        }
        return hasher.finalize()
    }

    /// 静态单行估高：只依赖当前行自身元信息，绝不受其他超长行影响。
    static func estimatedRowHeight(
        for item: ConversationTimelineItem,
        hasTimestamp: Bool,
        insets: EdgeInsets,
        minimumHeight: CGFloat
    ) -> CGFloat {
        let base: CGFloat
        switch item {
        case .activity:
            base = 30
        case .processGroup:
            base = 40
        case .fileChanges:
            base = 40
        case .progress:
            base = 76
        case .message(let message), .processMessage(let message):
            let text = message.timelineTextMetrics
            var estimate = CGFloat(text.approxLines) * 22 + 32
            if text.hasImageMarker {
                estimate += 220
            }
            if let payload = message.turnPayload {
                let imageCount = payload.input.count {
                    if case .image = $0 { return true }
                    if case .localImage = $0 { return true }
                    return false
                }
                estimate += CGFloat(min(imageCount, 4)) * 160
            }
            base = estimate
        }
        let timestampExtra: CGFloat = hasTimestamp ? 28 : 0
        return max(minimumHeight, base + timestampExtra + insets.top + insets.bottom)
    }

    @MainActor
    private func loadEarlierHistory(sessionID: SessionID?) async {
        scrollController.beginLoadingEarlierHistory()
        if let sessionID {
            await sessionStore.loadEarlierHistory(sessionID: sessionID)
        }
    }

    private func anchorFrameRecorder() -> ([UUID], CGRect) -> Void {
        let controller = scrollController
        let epoch = controller.epoch
        return { [weak controller] ids, frame in
            controller?.recordAnchorFrame(ids, frame, epoch: epoch)
        }
    }

    private func anchorViewBinder() -> ([UUID], UIView) -> Void {
        let controller = scrollController
        let epoch = controller.epoch
        return { [weak controller] ids, view in
            guard let controller, controller.epoch == epoch else { return }
            controller.anchorViewDidLayout(ids, view: view, epoch: epoch)
        }
    }

}

private struct ConversationTimelineListIdentity: Hashable {
    let scope: ScopedSessionID
    let hasTimelineContent: Bool
    let presentationGeneration: Int
}

struct ConversationTimelinePresentationInput: Equatable {
    let scope: ScopedSessionID
    let revision: UInt64
    var progress: TurnProgressLayout = .init()
    let provider: ConversationTimelineProvider
    let showsDetailedTranscript: Bool
    let expandedProcessMessageIDs: Set<UUID>
    let collapsedProcessMessageIDs: Set<UUID>
    let activeTurn: ConversationTimelineActiveTurn?
    var canLoadEarlierHistory: Bool = false
    let timestampFormattingGeneration: Int
    let localeIdentifier: String
    let hourCycle: Locale.HourCycle
    let calendarIdentifier: Calendar.Identifier
    let timeZoneIdentifier: String
}

enum ConversationTimelineSnapshotIdentity: Equatable {
    case suspended
    case active(ConversationTimelinePresentationInput)
}

/// 仅进度卡需要等待停稳再改变行高。避免让所有已显示的缩略图随手势反复挂载。
private struct ConversationProgressScrollState: ViewModifier {
    let controller: ConversationTimelineScrollController

    func body(content: Content) -> some View {
        content.environment(\.conversationTimelineIsScrolling, controller.isInteracting)
    }
}

/// 独立观察手势，不把每次减速、停止写入整张 List 的环境。
struct ConversationTimelineInteraction: View {
    let controller: ConversationTimelineScrollController
    let store: SessionStore
    let input: ConversationTimelineSnapshotIdentity
    let isPhone: Bool
    let publish: () -> Void

    @State private var owner = UUID()
    @State private var pendingUpdate = false

    var body: some View {
        let scrolling = input != .suspended && controller.isInteracting
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: isPhone && scrolling, initial: true) { _, active in
                store.setConversationScrollActive(active, owner: owner)
            }
            .onChange(of: input, initial: true) { _, _ in publishIfActive() }
            .onChange(of: scrolling) { _, active in
                if !active && pendingUpdate { publishIfActive() }
            }
            .onDisappear {
                store.setConversationScrollActive(false, owner: owner)
            }
    }

    private func publishIfActive() {
        guard input != .suspended else {
            pendingUpdate = false
            controller.endInteractionForHiddenTimeline()
            return
        }
        // 与缓存层在同一时刻读取手势状态。换会话仍能发布首屏，同会话的变化停稳后重放。
        pendingUpdate = controller.isInteracting
        publish()
    }
}

struct ConversationTimelineFrozenRowContext: Equatable {
    var provider: ConversationTimelineProvider = .codex
    var activeUserDeliveryMessageID: UUID? = nil
    var crossSessionOriginMessageID: UUID? = nil
    var skills: [SkillCapability] = []
    var skillScope: ConversationSkillScope? = nil
    var skillSessionID: SessionID? = nil
    var isHistoryLoading = false
    var canLoadEarlierHistory = false

    func resolvedSkills(
        for scope: ConversationSkillScope?,
        sessionID: SessionID,
        currentClaudeSkills: [SkillCapability]? = nil
    ) -> [SkillCapability] {
        guard let scope, skillScope == scope, skillSessionID == sessionID else { return [] }
        if let currentClaudeSkills, currentClaudeSkills != skills { return [] }
        return skills
    }
}

private final class ConversationTimelineFrozenRowContextBox {
    var lastActive = ConversationTimelineFrozenRowContext()
}

/// 控制后台非活跃 Tab 下的时间线快照冻结与切回前台即时同步 flush。
enum ConversationTimelineForegroundGate {
    static func snapshotIdentity(
        isActive: Bool,
        input: @autoclosure () -> ConversationTimelinePresentationInput
    ) -> ConversationTimelineSnapshotIdentity {
        guard isActive else { return .suspended }
        return .active(input())
    }

    static func shouldPublishSnapshot(isActive: Bool) -> Bool {
        isActive
    }

    static func displayedSnapshot(
        presented: ConversationTimelineSnapshot,
        currentScope: ScopedSessionID,
        isActive: Bool
    ) -> ConversationTimelineSnapshot {
        guard isActive else { return presented }
        return presented.scope == currentScope ? presented : .empty
    }

    static func renderedScope(
        presented: ConversationTimelineSnapshot,
        currentScope: ScopedSessionID,
        isActive: Bool
    ) -> ScopedSessionID {
        guard !isActive else { return currentScope }
        return presented.scope ?? currentScope
    }
}

struct ConversationHistoryAnchorGeometryModifier: ViewModifier {
    @Environment(\.conversationBindAnchorView) private var environmentAnchorBinder
    let isEnabled: Bool
    let messageIDs: [UUID]
    let action: ([UUID], CGRect) -> Void
    var bindView: (([UUID], UIView) -> Void)?
    @State private var geometryState = GeometryState()

    // 这些值只供锚点回调读取，不参与绘制。不能把逐帧变化的全局坐标设为
    // 可观察状态，否则滚动每一帧都会重新计算整行及其 Markdown / 过程摘要。
    private final class GeometryState {
        var latestFrame = CGRect.null
        var isVisible = false
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.onGeometryChange(for: CGRect.self) { geometry in
                geometry.frame(in: .global)
            } action: { frame in
                geometryState.latestFrame = frame
                if geometryState.isVisible {
                    action(messageIDs, frame)
                }
            }
            .onScrollVisibilityChange(threshold: 0.01) { visible in
                geometryState.isVisible = visible
                if visible, !geometryState.latestFrame.isNull {
                    action(messageIDs, geometryState.latestFrame)
                } else if !visible {
                    action(messageIDs, .null)
                }
            }
            .onDisappear {
                action(messageIDs, .null)
            }
            .background {
                ConversationHistoryAnchorView { view in
                    (bindView ?? environmentAnchorBinder)(messageIDs, view)
                }
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

private struct ConversationTimelineStabilizingCover: UIViewRepresentable {
    let backgroundColor: UIColor

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = backgroundColor
        view.accessibilityIdentifier = ConversationTimelineView.stabilizingCoverAccessibilityIdentifier
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        uiView.backgroundColor = backgroundColor
    }
}

enum ConversationReturnToTailButtonMetrics: Equatable {
    struct Spec: Equatable {
        let visualDiameter: CGFloat
        let hitDiameter: CGFloat
        let symbolName: String
        let symbolSize: CGFloat
        let symbolWeight: Font.Weight
    }

    static func resolve(isCompactPhone: Bool) -> Spec {
        if isCompactPhone {
            // iPhone 输入框上方空间紧凑，视觉收精为 36pt 轻盈圆盘，仍保持 44pt 触控热区。
            return Spec(
                visualDiameter: 36,
                hitDiameter: 44,
                symbolName: "chevron.down",
                symbolSize: 14,
                symbolWeight: .semibold
            )
        }
        return Spec(
            visualDiameter: 48,
            hitDiameter: 48,
            symbolName: "arrow.down",
            symbolSize: 17,
            symbolWeight: .medium
        )
    }
}

/// 回到底部按钮和滚动实现放在同一文件，避免为单个私有控件扩张工程文件清单。
private struct ConversationReturnToTailButton: View {
    let tokens: ThemeTokens
    let accessibilityLabel: String
    var isCompactPhone = false
    let action: () -> Void

    private var metrics: ConversationReturnToTailButtonMetrics.Spec {
        ConversationReturnToTailButtonMetrics.resolve(isCompactPhone: isCompactPhone)
    }

    var body: some View {
        Button(action: action) {
            buttonLabel
                .frame(width: metrics.hitDiameter, height: metrics.hitDiameter)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier("conversation.returnToTail")
    }

    private var buttonLabel: some View {
        baseLabel
            // 与顶栏玻璃按钮、底部透明输入框、工作区胶囊共用同一套透明玻璃材质，
            // iOS 26+ 原生交互式 Liquid Glass，旧系统与辅助功能由修饰符统一回退描边与阴影。
            .workbenchGlassSurface(
                shape: Circle(),
                tokens: tokens,
                interactive: true,
                showsClassicBorder: true
            )
    }

    private var baseLabel: some View {
        Image(systemName: metrics.symbolName)
            .font(.system(size: metrics.symbolSize, weight: metrics.symbolWeight))
            .foregroundStyle(tokens.primaryText)
            .frame(width: metrics.visualDiameter, height: metrics.visualDiameter)
    }
}

/// 复用时间线单元格时，按钮的标题、辅助功能和操作必须指向同一轮。
private struct HistoryTurnRetryButton: UIViewRepresentable {
    let title: String
    let color: UIColor
    let pointSize: CGFloat
    let retry: () -> Void

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.isAccessibilityElement = true
        button.accessibilityTraits = .button
        button.accessibilityIdentifier = "conversation.history.retryTurn"
        button.contentHorizontalAlignment = .leading
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        let font = UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: .systemFont(ofSize: pointSize, weight: .medium), compatibleWith: button.traitCollection
        )
        var style = UIButton.Configuration.plain()
        style.title = title
        style.titleLineBreakMode = .byWordWrapping
        style.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var result = attributes
            result.font = font
            return result
        }
        style.image = UIImage(systemName: "arrow.clockwise", withConfiguration: UIImage.SymbolConfiguration(font: font))
        style.imagePadding = 8
        style.contentInsets = .zero
        style.baseForegroundColor = color
        button.configuration = style
        button.accessibilityLabel = title
        // 同一标识的 action 会被替换，避免 cell 重用后同时重试多个轮次。
        button.addAction(UIAction(identifier: .init("retryTurn")) { _ in retry() }, for: .primaryActionTriggered)
    }
}

enum KeyboardDismissal {
    static func dismiss() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
