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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.defaultMinListRowHeight) private var defaultMinListRowHeight
    @Environment(\.phoneConversationKeyboardVisible) private var phoneKeyboardVisible
    @Environment(\.phoneConversationDetailIsActive) private var isPhoneDetailActive
    @Environment(\.locale) private var locale
    @Environment(\.workbenchHeaderEmbedsDraftTargetMenu) private var headerEmbedsDraftTargetMenu
    @ScaledMetric(relativeTo: .caption) private var separatorSize: CGFloat = 12
    @Environment(\.calendar) private var calendar
    let layout: ConversationLayout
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
    @State private var scrollController = ConversationTimelineScrollController()
    @State private var frozenRowContextBox = ConversationTimelineFrozenRowContextBox()
    @State private var timestampFormattingGeneration = 0
    @State private var presentedTurnFiles: TurnFilesSheetContext?
    @State private var turnFilePreviewURL: URL?
    @State private var previewingTurnFilePath: String?
    @State private var turnFilePreviewError: String?
    @Environment(\.conversationDetailedTranscript) private var detailedTranscript

    private var showsDetailedTranscript: Bool { detailedTranscript.wrappedValue }

    private let messageTailFollowThreshold: CGFloat = 120
    private static let timelineTailSentinelID = "__conversation_timeline_safe_tail__"
    private static let timelineLiveStatusRowID = "__conversation_timeline_live_status__"
    static let stabilizingCoverAccessibilityIdentifier = "conversation.timeline.stabilizing-cover"

    init(
        layout: ConversationLayout,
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
        let rowIDs = timelineSnapshot.rowIDs
        let indexedItems = rowIDs.indices.lazy.map { (index: $0, id: rowIDs[$0]) }
        let timestampSeparators = timelineSnapshot.timestampSeparators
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
            if repeatsObservation {
                tailStatus = nil
            } else {
                tailStatus = liveStatus.map { .live($0) }
                    ?? (shouldShowInlineHistoryLoading ? .historyLoading : nil)
            }
            rowContext = ConversationTimelineFrozenRowContext(
                provider: timelineProvider,
                activeUserDeliveryMessageID: activeUserDeliveryMessageID,
                crossSessionOriginMessageID: crossSessionOriginMessageID,
                skills: sessionStore.capabilityList?.skills ?? [],
                isHistoryLoading: isHistoryLoading,
                canLoadEarlierHistory: sessionStore.canLoadEarlierHistory(sessionID: displayedSessionID)
            )
            frozenRowContextBox.lastActive = rowContext
        } else {
            activeTurn = nil
            rowContext = frozenRowContextBox.lastActive
            tailStatus = nil
            incomingIdentity = .suspended
        }
        let rowInput = ConversationTimelineRowInput(
            list: timelineListIdentity,
            revision: timelineSnapshot.revision,
            layout: layout,
            context: rowContext,
            minHeight: defaultMinListRowHeight,
            separatorSize: separatorSize,
            themeVersion: themeStore.themeVersion,
            colorScheme: colorScheme
        )
        return ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                // 用 List 替代 ScrollView + LazyVStack：行高是真实测量值、
                // 有 cell 复用，scrollTo 对尚未实例化的行也可靠。这样既消除首屏/切换会话
                // “空白要手滑一下”的竞态，右侧滚动条也不再因 LazyVStack 高度估算而长度/位置乱跳。
                List {
                    Section {
                        if timelineItems.isEmpty {
                            let isLocalDraftEmpty = explicitSessionID == nil
                                && sessionStore.selectedSession?.isLocalDraft == true
                            timelineEmptyState(isHistoryLoading: rowContext.isHistoryLoading)
                                .padding(.top, isLocalDraftEmpty ? 32 : 80)
                                .frame(maxWidth: .infinity)
                                .listRowSeparator(.hidden)
                                .listRowInsets(layout.messageRowInsets)
                                .listRowBackground(Color.clear)
                        } else {
                            if rowContext.canLoadEarlierHistory {
                                loadEarlierRow
                                    .frame(minHeight: systemMinimumRowContentHeight(insets: layout.messageRowInsets))
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(layout.messageRowInsets)
                                    .listRowBackground(Color.clear)
                            }
                            // 用已发布快照的 ID 做列表标识与滚动目标，正文更新由快照版本驱动。
                            ForEach(indexedItems, id: \.id) { index, id in
                                let timestamp = timestampSeparators[id]
                                let insets = layout.timelineRowInsets(
                                    at: index, in: timelineItems, hasTimestamp: timestamp != nil
                                )
                                ConversationTimelineRowContent(item: timelineItems[index], input: rowInput) {
                                    timelineListRow(
                                        timelineItems[index],
                                        at: index,
                                        in: timelineItems,
                                        insets: insets,
                                        provider: rowContext.provider,
                                        activeUserDeliveryMessageID: rowContext.activeUserDeliveryMessageID,
                                        crossSessionOriginMessageID: rowContext.crossSessionOriginMessageID,
                                        skills: rowContext.skills,
                                        timestampSeparator: timestamp,
                                        repeatsTimestamp: ConversationTimestampSeparatorPolicy.repeatsCaption(
                                            at: index, in: timelineItems, hasSeparator: timestamp != nil, calendar: calendar
                                        ),
                                        tokens: tokens
                                    )
                                }
                                .listRowSeparator(.hidden)
                                .listRowInsets(insets)
                                .listRowBackground(Color.clear)
                            }
                            // 首发失败会保留气泡。把阻断原因和重连操作放在底部，宽屏同时保留改目标的入口。
                            if let draft = localDraft,
                               Self.showsDraftGuidanceAfterMessages(
                                blocker: sessionStore.sendBlocker(for: draft),
                                headerEmbedsTargetMenu: headerEmbedsDraftTargetMenu
                               ) {
                                draftGuidance(draft, hasMessages: true)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(layout.messageRowInsets)
                                    .listRowBackground(Color.clear)
                            }
                            if let tailStatus {
                                // 独立于 timelineItems 的尾部行：不参与条目 ID、历史锚点与分组投影，
                                // 贴底跟随仍以下方哨兵为准，出现/消失只表现为内容高度变化。
                                // 本轮所有步骤都在它上方，「进行中」只有这一个落点（#537）；
                                // 历史加载也落在同一行，状态切换只换文字，不增减行（#782）。
                                ConversationLiveStatusRow(content: tailStatus, layout: layout)
                                    .frame(minHeight: systemMinimumRowContentHeight(insets: layout.messageRowInsets))
                                    .id(Self.timelineLiveStatusRowID)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(layout.messageRowInsets)
                                    .listRowBackground(Color.clear)
                            }
                        }
                    }

                    Section {
                        // 尾部哨兵独占固定 Section，始终是 row 0。消息增删只影响前一个
                        // Section，scrollTo 不会把新快照行号用于旧 UICollectionView 快照。
                        Color.clear
                            .frame(height: 1)
                            .background {
                                ConversationTimelineScrollViewLocator { scrollView in
                                    scrollController.bind(
                                        scrollView: scrollView,
                                        epoch: timelineListIdentity.presentationGeneration
                                    )
                                }
                                .frame(width: 0, height: 0)
                            }
                            .onScrollVisibilityChange(threshold: 0.5) { isVisible in
                                scrollController.tailVisibilityChanged(
                                    isVisible,
                                    epoch: timelineListIdentity.presentationGeneration
                                )
                            }
                            // 哨兵行一直由系统最小行高撑开，它也是正文与输入区之间的底部留白。
                            .frame(minHeight: systemMinimumRowContentHeight(insets: EdgeInsets()))
                            // ID 必须标记可见性包装后的整行，否则 ScrollViewReader 可能只找到
                            // 尚未进入 List 快照的内部 Color，首屏 scrollTo 会一直无效。
                            .id(Self.timelineTailSentinelID)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
                .listStyle(.plain)
                // 过程步骤按自身高度紧凑排列；其余行各自用系统原值兜底（见
                // systemMinimumRowContentHeight）。
                .environment(\.defaultMinListRowHeight, 0)
                // 支持该语义的系统会在 List 首次提交前计算底部 offset；其余系统由下方
                // 的稳定遮罩兜住首次布局，不能让尚未贴底的正文成为可读画面。
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                // 每个会话使用独立的 List 身份，避免复用上一个会话的 contentOffset；
                // 空占位变成正文时也重建一次，让未缓存会话重新应用初始底部锚点。
                .id(timelineListIdentity)
                .allowsHitTesting(isTimelineReadable)
                .accessibilityHidden(!isTimelineReadable)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(
                    phoneKeyboardVisible == nil && sessionStore.selectedWriterConflictLease != nil
                        ? .immediately : .interactively
                )
                .background(tokens.conversationCanvasBackground)
                // 顶部正文进入导航层、底部正文经过 Composer 时都使用系统柔和虚化；
                // 不再在任一边缘切出一整块与页面不同的实色底板。
                .workbenchSoftConversationScrollEdges(
                    allowsTopUnderlap: allowsTopUnderlap,
                    deepensTopEdge: deepensTopScrollEdge,
                    hidesBottomEdge: hidesBottomScrollEdge
                )
                // 是否贴近底部用滚动几何实时判断，只在贴底时跟随流式输出，
                // 用户上翻历史时不会被尾部更新甩回底部。
                .onScrollGeometryChange(for: ConversationTimelineScrollMetrics.self) { geometry in
                    scrollMetrics(for: geometry)
                } action: { _, metrics in
                    scrollController.geometryChanged(
                        metrics,
                        epoch: timelineListIdentity.presentationGeneration
                    ) {
                        // Rapid replacement can skip the matching onChange callback. Current List
                        // geometry has the correct epoch and can restore the missing connection.
                        connectScrollCommands(proxy: proxy, epoch: timelineListIdentity.presentationGeneration)
                    }
                }
                .onScrollPhaseChange { _, phase in
                    guard isPhoneDetailActive else { return }
                    scrollController.phaseChanged(phase, epoch: timelineListIdentity.presentationGeneration)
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
                    // List 必须先进入视图层级才能获得真实高度并执行 scrollTo。用真实画布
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
            .onChange(of: timelineListIdentity, initial: true) { _, identity in
                connectScrollCommands(proxy: proxy, epoch: identity.presentationGeneration)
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
            .environment(\.conversationMediaLayoutWillChange, scrollController.mediaLayoutWillChange)
            .environment(\.conversationDeferredMedia, scrollController.mediaReadyDuringScroll)
            .environment(\.conversationBindAnchorView, anchorViewBinder())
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
        repeatsTimestamp: Bool,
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
        .environment(\.conversationRepeatedTimestamp, repeatsTimestamp)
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
                )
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
            ConversationProcessGroupRow(
                group: group, layout: layout,
                showsDetailedTranscript: showsDetailedTranscript,
                toggle: { toggleProcess(group) }
            )
            .equatable()
        case .fileChanges(let changes):
            let workspacePath = sessionStore.selectedProject?.path ?? sessionStore.selectedSession?.dir
            let summary = turnFileChangesSummary(
                for: changes,
                at: index,
                in: timelineItems,
                provider: provider,
                workspacePath: workspacePath
            )
            TurnFilesCapsuleBar(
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
                }
            )
        }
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
                    Label(L10n.text("ui.load_older_messages"), systemImage: "clock.arrow.circlepath")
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

    private func scrollMetrics(for geometry: ScrollGeometry) -> ConversationTimelineScrollMetrics {
        // 距底部多远用滚动几何直接算，不依赖某个具体行是否还被实例化。
        let distanceFromBottom = geometry.contentSize.height - geometry.visibleRect.maxY
        let minimumOffsetY = -geometry.contentInsets.top
        let maximumOffsetY = max(
            minimumOffsetY,
            geometry.contentSize.height - geometry.containerSize.height + geometry.contentInsets.bottom
        )
        return ConversationTimelineScrollMetrics(
            isNearBottom: distanceFromBottom <= messageTailFollowThreshold,
            contentOffsetY: geometry.contentOffset.y,
            contentHeight: geometry.contentSize.height,
            minimumOffsetY: minimumOffsetY,
            maximumOffsetY: maximumOffsetY
        )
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
        guard scrollController.prepare(
            snapshot, canvas: UIColor(themeStore.tokens(for: colorScheme).conversationCanvasBackground)
        ) else { return }
        if presentedSnapshot.scope != snapshot.scope {
            expandedActivityIDs.removeAll()
            expandedProcessMessageIDs.removeAll()
            collapsedProcessMessageIDs.removeAll()
            pendingFileActivityID = nil
        }
        if !snapshot.rows.isEmpty, presentedSnapshot.rows.isEmpty || presentedSnapshot.scope != snapshot.scope {
            HostSwitchSignpost.event("first_text_visible")
        }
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

    private func connectScrollCommands(proxy: ScrollViewProxy, epoch: Int) {
        let reduceMotion = accessibilityReduceMotion
        let controller = scrollController
        // 长列表首次定位不能依赖尾行已经实例化；proxy 接线与原生视口发现独立。
        controller.connect(epoch: epoch) { [weak controller] command in
            // 所有滚动副作用只从控制器到达此处，不反向观察 contentOffset 产生新命令。
            if case .tail = command.target,
               controller?.viewport.scrollToTail(animated: command.animated && !reduceMotion) == true {
                return
            }
            let apply = {
                switch command.target {
                case .tail:
                    proxy.scrollTo(Self.timelineTailSentinelID, anchor: .bottom)
                case let .offset(offset):
                    guard let scrollView = controller?.viewport.scrollView else { return }
                    scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: offset), animated: false)
                case let .item(id):
                    proxy.scrollTo(id, anchor: .bottom)
                case let .anchorItem(id):
                    proxy.scrollTo(id, anchor: .top)
                }
            }
            if command.animated && !reduceMotion {
                withAnimation(.easeOut(duration: 0.18), apply)
            } else {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction, apply)
            }
        }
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

private struct ConversationTimelineRowInput: Equatable {
    let list: ConversationTimelineListIdentity
    let revision: Int
    let layout: ConversationLayout
    let context: ConversationTimelineFrozenRowContext
    let minHeight: CGFloat
    let separatorSize: CGFloat
    let themeVersion: Int
    let colorScheme: ColorScheme
}

private struct ConversationTimelineRowContent<Row: View>: View {
    let item: ConversationTimelineItem
    let input: ConversationTimelineRowInput
    let makeRow: () -> Row

    var body: some View {
        // 只有普通消息的输入完全来自已发布快照和行上下文。进度、问答和操作卡
        // 还读取实时权限、展开状态等，不能以快照未变化为由跳过更新。
        if case .message(let message) = item, message.activityPayload == nil {
            MessageContent(id: message.id, input: input, makeRow: makeRow).equatable()
        } else {
            makeRow()
        }
    }

    private struct MessageContent: View, Equatable {
        let id: UUID
        let input: ConversationTimelineRowInput
        let makeRow: () -> Row

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.input == rhs.input
        }

        var body: some View { makeRow() }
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
    var isHistoryLoading = false
    var canLoadEarlierHistory = false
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

private struct ConversationTimelineScrollViewLocator: UIViewRepresentable {
    let onResolve: (UIScrollView) -> Void

    func makeUIView(context: Context) -> LocatorView {
        let view = LocatorView()
        view.onResolve = onResolve
        return view
    }

    func updateUIView(_ uiView: LocatorView, context: Context) {
        uiView.onResolve = onResolve
        uiView.resolveIfNeeded()
    }

    final class LocatorView: UIView, UIGestureRecognizerDelegate {
        var onResolve: ((UIScrollView) -> Void)?
        private weak var resolvedScrollView: UIScrollView?
        private weak var installedDismissTapGesture: UITapGestureRecognizer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            resolveIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            resolveIfNeeded()
        }

        func resolveIfNeeded() {
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let scrollView = view as? UIScrollView {
                    guard scrollView !== resolvedScrollView else {
                        return
                    }
                    resolvedScrollView = scrollView
                    installDismissTapGestureIfNeeded(on: scrollView)
                    onResolve?(scrollView)
                    return
                }
                ancestor = view.superview
            }
        }

        private func installDismissTapGestureIfNeeded(on scrollView: UIScrollView) {
            if let existing = installedDismissTapGesture, existing.view === scrollView {
                return
            }
            let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleBackgroundTap))
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            scrollView.addGestureRecognizer(recognizer)
            installedDismissTapGesture = recognizer
        }

        @objc private func handleBackgroundTap() {
            KeyboardDismissal.dismiss()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            var current: UIView? = touch.view
            while let view = current, view !== resolvedScrollView {
                if let textField = view as? UITextField, textField.isEnabled {
                    return false
                }
                if let textView = view as? UITextView, textView.isEditable {
                    return false
                }
                if let control = view as? UIControl, control.isEnabled {
                    return false
                }
                current = view.superview
            }
            return true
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

enum KeyboardDismissal {
    static func dismiss() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
