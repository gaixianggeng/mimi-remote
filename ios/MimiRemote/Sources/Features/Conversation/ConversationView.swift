import SwiftUI
import UIKit

struct TaskNotificationOffer {
    let enable: @MainActor () -> Void
}

extension EnvironmentValues {
    @Entry var taskNotificationOffer: TaskNotificationOffer? = nil
    @Entry var padComposerKeyboard: PadComposerKeyboard? = nil
    @Entry var padComposerEditorLimit: CGFloat? = nil
}

enum ConversationKeyboardAvoidance {
    case system, padComposer, desktopQueue

    static func resolve(isPad: Bool, usesPhoneChrome: Bool, hasDesktopQueue: Bool) -> Self {
        if usesPhoneChrome { return .system }
        if hasDesktopQueue { return .desktopQueue }
        return isPad ? .padComposer : .system
    }

    func handlesKeyboard(editing: Bool) -> Bool {
        self == .desktopQueue || (self == .padComposer && editing)
    }
}

@MainActor
@Observable
final class PadComposerKeyboard {
    private(set) var owner: UUID?
    private(set) var dockedTop: CGFloat?

    func setEditing(_ editing: Bool, for id: UUID) {
        guard editing != (owner == id) else { return }
        owner = editing ? id : nil
    }

    func updateDockedTop(_ top: CGFloat?) {
        guard dockedTop != top else { return }
        dockedTop = top
    }

    func visibleHeight(from top: CGFloat) -> CGFloat? {
        guard owner != nil, let dockedTop, dockedTop > top else { return nil }
        return dockedTop - top
    }

    func padding(detailBottom: CGFloat) -> CGFloat {
        guard let dockedTop else { return 0 }
        // 旋转后导航栈的底边可能越出窗口。沿详情的实际底边避让到键盘顶边，
        // 不能假定详情始终贴着底部安全区，再固定加一次键盘高度。
        return max(0, detailBottom - dockedTop)
    }
}

// 跨过 860pt 时两棵导航树都会重建。窗口监听必须早于编辑器挂载，并在换树期间继续接收键盘帧。
// 外层只监听窗口，不干预搜索框和其他页面的系统键盘避让。
struct PadComposerKeyboardScope: ViewModifier {
    @State private var keyboard = PadComposerKeyboard()

    func body(content: Content) -> some View {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad && !ProcessInfo.processInfo.isMacCatalystApp
        content
            .environment(\.padComposerKeyboard, isPad ? keyboard : nil)
            .background {
                if isPad {
                    ConversationKeyboardReader { _, top in
                        keyboard.updateDockedTop(top)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }
}

// 同一轮布局内测量底栏和编辑区，差值包含额度、工具行、间距和可选的额外操作。
// 不能把上轮的文本高度从本轮底栏里减掉，否则会在换行时反复撑开和收缩。
struct PadComposerHeights: PreferenceKey, Equatable {
    var bar: CGFloat = 0
    var editor: CGFloat = 0

    static let defaultValue = Self()

    static func reduce(value: inout Self, nextValue: () -> Self) {
        let next = nextValue()
        value.bar = max(value.bar, next.bar)
        value.editor = max(value.editor, next.editor)
    }
}

// 在底栏内读取键盘位置，交互拖动时不反复计算整棵会话树。
private struct PadComposerKeyboardPadding: ViewModifier {
    @Environment(\.padComposerKeyboard) private var keyboard
    @State private var controlsHeight: CGFloat = 0
    let timelineTop: CGFloat
    let detailBottom: CGFloat?

    func body(content: Content) -> some View {
        let padding = detailBottom.flatMap { keyboard?.padding(detailBottom: $0) }
        let editorLimit = detailBottom.flatMap { _ in
            keyboard?.visibleHeight(from: timelineTop).map { available in
                // 通常给两行消息和时间留出空间。mini 横屏显示额度行时，两区平分剩余高度，
                // 让第三行草稿仍能完整显示，继续输入才在编辑器内滚动。
                let remaining = max(0, available - controlsHeight)
                let readingHeight = min(remaining / 2, 2 * ConversationMetrics.hitTarget + 12)
                return remaining - readingHeight
            }
        }
        content
            .environment(\.padComposerEditorLimit, editorLimit)
            .background {
                if keyboard != nil {
                    GeometryReader { proxy in
                        Color.clear.preference(key: PadComposerHeights.self, value: .init(bar: proxy.size.height))
                    }
                }
            }
            .onPreferenceChange(PadComposerHeights.self) { heights in
                guard heights.editor > 0, heights.bar >= heights.editor else { return }
                let controls = heights.bar - heights.editor
                if abs(controlsHeight - controls) > 0.5 {
                    controlsHeight = controls
                }
            }
            .padding(.bottom, padding ?? 0)
    }
}

struct ConversationView: View {
    @Environment(\.taskNotificationOffer) private var taskNotificationOffer
    @State private var desktopSheet: DesktopConversationSheet?
    @State private var notificationOfferSession: SessionID?
    @AppStorage("messageNotifications.offerShown.v1") private var notificationOfferShown = false
    @AppStorage(WorkspaceSessionRuntimeChoice.enabledRuntimesPreferenceKey)
    private var enabledRuntimesRawValue = WorkspaceSessionRuntimeChoice.defaultEnabledRuntimesRawValue
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    // 紧凑导航的 Shell 根部统一注入该值，push 出来的会话详情同样继承；宽屏侧栏布局为 false。
    @Environment(\.workbenchHasCompactTabBar) private var usesCompactNavigation
    @Environment(\.phoneConversationKeyboardVisible) private var phoneKeyboardVisible
    @Environment(\.phoneConversationDetailIsActive) private var isPhoneDetailActive
    // 不同 iPadOS 侧栏形态下，detail 的 size 提案和 leading safe area 组合并不一致：
    // 有的版本给整窗宽度并把侧栏记在 safe area，有的已经缩小 size 却仍报告 inset，
    // 纯提案算术会把横屏详情列的宽度重复扣除侧栏而误入紧凑分支。
    // 内容真实排版宽度才是唯一可信来源，提案算术只用于测量到达前的首帧。
    @State private var measuredContentWidth: CGFloat?
    @State private var measuredTopStatusHeight: CGFloat = 0
    @Environment(\.padComposerKeyboard) private var padKeyboard
    @State private var padEditorID = UUID()
    @State private var imageGalleryPresentation: ScopedImageGalleryPresentation?
    @State private var htmlPreviews = ConversationHTMLPreviews()
    @StateObject private var a2uiController = A2UIConversationController()
    @StateObject private var openWorkspacePresenter = OpenWorkspaceSheetPresenter()
    @State private var draftRuntimeRetryCount = 0
    @State private var draftRuntimeCheck: (request: NewSessionRuntimeCheckRequest, result: SessionStore.RuntimeAvailabilityCheck)?
    @State private var hostConnectionSnapshot: LocalDraftHostConnectionSnapshot?
    private let initialGoalStatusExpanded: Bool

    init(initialGoalStatusExpanded: Bool = false) {
        self.initialGoalStatusExpanded = initialGoalStatusExpanded
    }

    var body: some View {
        let _ = hostConnectionSnapshot
        let tokens = themeStore.tokens(for: colorScheme)
        let keyboard = ConversationKeyboardAvoidance.resolve(
            isPad: padKeyboard != nil,
            usesPhoneChrome: phoneKeyboardVisible != nil,
            hasDesktopQueue: sessionStore.selectedWriterConflictLease != nil
        )
        let isPadComposerEditing = keyboard == .padComposer && padKeyboard?.owner == padEditorID
        let draftCheckRequest = draftRuntimeCheckTaskID
        let draftRuntimeState = resolvedLocalDraftRuntimeCheckState(for: draftCheckRequest)
        let model = ConversationScreenModel(
            selectedSession: sessionStore.selectedSession,
            selectedProject: sessionStore.selectedProject,
            foregroundActivity: sessionStore.selectedForegroundActivity,
            runtimeActivitySnapshot: sessionStore.selectedRuntimeActivitySnapshot,
            historySavingsNotice: sessionStore.selectedHistorySavingsNotice,
            quotaNotice: sessionStore.selectedQuotaNotice,
            webSocketStatus: sessionStore.webSocketStatus,
            errorMessage: sessionStore.visibleConversationError,
            errorPresentation: sessionStore.errorPresentation
        )

        GeometryReader { proxy in
            let layout = measuredContentWidth.map { width in
                ConversationLayout(
                    containerWidth: width,
                    horizontalSizeClass: horizontalSizeClass
                )
            } ?? ConversationLayout(
                containerWidth: proxy.size.width,
                horizontalSizeClass: horizontalSizeClass,
                safeAreaInsets: proxy.safeAreaInsets
            )
            let composerWidth = min(layout.composerAvailableWidth, layout.composerMaxWidth)
            let composerBottomPadding = phoneKeyboardVisible.map { visible in
                PhoneComposerPresentation.dockBottomPadding(
                    bottomSafeAreaInset: proxy.safeAreaInsets.bottom,
                    isKeyboardVisible: visible
                )
            } ?? layout.composerBottomPadding
            let hasTopStatusStrip = hasStatusNotice(model) || notificationOfferSession != nil
            // 将详情容器扣除顶部状态条后的实测可用高度传给输入区，由输入区再扣除自身实测高度计算审批卡限高。
            let phoneAvailableDetailHeight: CGFloat? = phoneKeyboardVisible == nil
                ? nil
                : max(0, proxy.size.height - (hasTopStatusStrip ? measuredTopStatusHeight : 0))

            VStack(spacing: 0) {
                topStatusStrip(model: model, layout: layout)
                    .onGeometryChange(for: CGFloat.self) { geometry in
                        geometry.size.height
                    } action: { height in
                        if abs(measuredTopStatusHeight - height) > 0.5 {
                            measuredTopStatusHeight = height
                        }
                    }
                    // 状态提示只占用自己的布局高度，不能改变导航栏与时间线的材质模式；
                    // List 扩展进顶部安全区后也始终让提示保持在正文之上。
                    .zIndex(1)
                ConversationTimelineView(
                    layout: layout,
                    padComposerKeyboard: isPadComposerEditing ? padKeyboard : nil,
                    // 顶部 underlap 只由辅助功能偏好决定；WebSocket 错误、额度提示等
                    // 瞬态业务状态不得切换 List 的 safe-area 几何，否则材质会消失并跳动。
                    allowsTopUnderlap: Self.shouldAllowTopUnderlap(
                        reduceTransparency: reduceTransparency
                    ),
                    // 系统 soft edge 太弱，正文滚到标题后方仍能逐字辨读，紧凑导航再叠一层加深。
                    // 宽屏侧栏布局不叠：详情列顶部被提亮后会比相邻侧栏亮一档，界线压在分栏缝上。
                    // 手机标题和两侧操作共享现有渐隐曲线。贴顶时强度为零，文字滑入时再加深。
                    deepensTopScrollEdge: usesCompactNavigation,
                    hidesBottomScrollEdge: composerChromeUnderlay.hidesBottomScrollEdge,
                    localDraftRuntimeCheckState: draftRuntimeState,
                    onOpenDraftWorkspace: {
                        presentOpenWorkspaceForCurrentDraft()
                    },
                    onRetryDraftRuntimeCheck: {
                        draftRuntimeRetryCount += 1
                    },
                    onReconnectDraftHost: {
                        await sessionStore.reconnectHostForCurrentDraft()
                    }
                )
                .environment(\.presentConversationImageGallery) { presentation in
                    imageGalleryPresentation = ScopedImageGalleryPresentation(selection: presentation, hostScope: sessionStore.appStore.activeHostScope)
                }
                .environment(\.conversationHTMLContext, ConversationHTMLContext(
                    scope: sessionStore.htmlPreviewScope,
                    previews: htmlPreviews
                ))
                .environment(\.conversationA2UIContext, ConversationA2UIContext(
                    scope: sessionStore.a2uiConversationScope,
                    descriptorsByItem: sessionStore.a2uiDescriptorsByItem,
                    controller: a2uiController
                ))
            }
            // 测量层必须先占满 NavigationStack 实际分配的详情列，再把结果回写给
            // ConversationLayout。若跟随 List / Composer 的 intrinsic width 收缩，
            // 固定宽度的 Composer 会把下一帧继续锁在最小 240pt，形成宽度反馈环。
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.width
            } action: { width in
                guard width > 0, measuredContentWidth != width else {
                    return
                }
                measuredContentWidth = width
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack {
                    Spacer(minLength: 0)
                    Group {
                        if let batch = sessionStore.selectedDesktopRecovery, let id = sessionStore.selectedSessionID,
                           sessionStore.awaitingDesktopRecovery(id) {
                            recoveryButton(batch).controlSize(.large)
                        } else if let lease = sessionStore.selectedWriterConflictLease {
                            DesktopQueueContainer(lease: lease) { action in
                                desktopSheet = DesktopConversationSheet(action: action, lease: lease)
                            }
                            .id(lease)
                        } else {
                            let composer = ComposerView(
                                availableWidth: composerWidth,
                                initialGoalStatusExpanded: initialGoalStatusExpanded,
                                onPadEditingChange: keyboard == .padComposer ? {
                                    padKeyboard?.setEditing($0, for: padEditorID)
                                } : nil
                            )
                            .environment(\.phoneConversationAvailableHeight, phoneAvailableDetailHeight)
                            if let batch = sessionStore.selectedDesktopRecovery {
                                VStack(spacing: 4) {
                                    recoveryButton(batch)
                                    composer
                                }
                            } else if let origin = sessionStore.selectedDesktopOrigin {
                                VStack(spacing: 4) {
                                    Button {
                                        let selection = sessionStore.currentSelectionLease()
                                        Task { await sessionStore.selectSession(origin, ifCurrent: selection) }
                                    } label: {
                                        Label(L10n.text("ui.desktop_return"), systemImage: "arrow.turn.up.left")
                                            .font(.footnote.weight(.medium))
                                            .frame(minHeight: ConversationMetrics.hitTarget)
                                            .contentShape(Rectangle())
                                    }
                                    .accessibilityIdentifier("desktopFork.return")
                                    composer
                                }
                            } else {
                                composer
                            }
                        }
                    }
                        // 确定宽度阻止固定尺寸的工具按钮反向撑大输入卡和上方目标栏。
                        .frame(width: composerWidth)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, layout.composerHorizontalInset)
                .padding(.top, layout.composerTopPadding)
                .padding(.bottom, composerBottomPadding)
                .background {
                    composerReadabilityBackdrop(
                        tokens: tokens,
                        bottomSafeAreaInset: proxy.safeAreaInsets.bottom
                    )
                }
                .inAppNoticeComposerAnchor(isActive: phoneKeyboardVisible != nil && isPhoneDetailActive)
                .modifier(PadComposerKeyboardPadding(
                    timelineTop: proxy.frame(in: .global).minY + (hasTopStatusStrip ? measuredTopStatusHeight : 0),
                    detailBottom: isPadComposerEditing ? proxy.frame(in: .global).maxY : nil
                ))
            }
            .background(tokens.conversationCanvasBackground.ignoresSafeArea())
            .background {
                LocalDraftAppStoreObserver(appStore: sessionStore.appStore) { snapshot in
                    hostConnectionSnapshot = snapshot
                }
            }
            .sheet(item: $desktopSheet) { sheet in
                DesktopContinuationSheet(presentation: sheet)
                    .environmentObject(sessionStore)
            }
            .task(id: draftCheckRequest) {
                await checkDraftRuntimeAvailability(draftCheckRequest)
            }
            .task(id: sessionStore.idleWriterObservation) {
                guard let observation = sessionStore.idleWriterObservation else { return }
                await sessionStore.observeIdleWriter(observation)
            }
            .task(id: eligibleNotificationOffer(model)) {
                notificationOfferSession = nil
                guard let id = eligibleNotificationOffer(model), !notificationOfferShown else { return }
                // 跳过瞬间完成的任务，避免首发草稿替换和短暂切换会话时闪现。
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard !Task.isCancelled, !notificationOfferShown else { return }
                notificationOfferShown = true
                notificationOfferSession = id
                guard !UIAccessibility.isVoiceOverRunning else { return }
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                dismissNotificationOffer()
            }
            .task(id: isPhoneDetailActive ? sessionStore.selectedSession?.id : nil) {
                guard isPhoneDetailActive else { return }
                await sessionStore.warmSelectedClaudeAuthentication()
            }
            .onChange(of: sessionStore.htmlPreviewScope) { _, _ in htmlPreviews.reset() }
            .onChange(of: sessionStore.a2uiConversationScope) { _, next in a2uiController.reset(for: next) }
            .onChange(of: sessionStore.a2uiRevocationVersion) { _, _ in
                a2uiController.pruneUnauthorized(using: sessionStore)
            }
            .onReceive(sessionStore.a2uiGrantRefreshes) { refresh in
                a2uiController.recoverUnauthorizedCards(
                    from: refresh,
                    in: sessionStore.a2uiConversationScope,
                    sessionStore: sessionStore
                )
            }
            .onChange(of: sessionStore.lastRevokedA2UITurn) { _, event in
                if let event {
                    a2uiController.revokeTurn(sessionID: event.sessionID, turnID: event.turnID)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                htmlPreviews.releaseThumbnails()
                a2uiController.releaseMemory()
            }
            .fullScreenCover(item: $htmlPreviews.presented) { request in
                if let player = htmlPreviews.player, player.request.id == request.id {
                    HTMLPreviewView(player: player, request: request, previews: htmlPreviews)
                        // Catalyst can host the cover in a separate presentation environment.
                        .environmentObject(sessionStore)
                        .environmentObject(themeStore)
                }
            }
            .fullScreenCover(item: $imageGalleryPresentation) { presentation in
                ConversationImageGalleryViewer(presentation: presentation, sessionStore: sessionStore) {
                    imageGalleryPresentation = nil
                }
                .presentationBackground(.clear)
            }
            .sheet(item: $openWorkspacePresenter.presentation) { presentation in
                OpenWorkspaceSheet(model: presentation.model, draftSessionID: presentation.draftSessionID)
                    .environmentObject(sessionStore)
                    .environmentObject(themeStore)
            }
        }
        // iPad 旋转后系统可能沿用旧窗口高度。输入区独占避让时，时间线与回到底部按钮共用它的底边。
        .ignoresSafeArea(.keyboard, edges: keyboard.handlesKeyboard(editing: isPadComposerEditing) ? .bottom : [])
    }

    private func recoveryButton(_ batch: DesktopRecoveryBatch) -> some View {
        Button(L10n.text("ui.desktop_recovery_reopen"), systemImage: "checklist") {
            desktopSheet = DesktopConversationSheet(action: .recovery, lease: batch.source)
        }
        .font(.subheadline.weight(.medium))
        .buttonStyle(.bordered)
        .tint(themeStore.tokens(for: colorScheme).accentText)
        .accessibilityIdentifier("desktopRecovery.reopen")
    }

    private var draftRuntimeCheckTaskID: NewSessionRuntimeCheckRequest? {
        guard sessionStore.selectedSession?.isLocalDraft == true else { return nil }
        return NewSessionRuntimeCheckRequest(
            sessionStore: sessionStore,
            retryCount: draftRuntimeRetryCount,
            requiresOpenedWorkspace: false,
            requiresConnectedHost: true
        )
    }

    private func resolvedLocalDraftRuntimeCheckState(
        for request: NewSessionRuntimeCheckRequest?
    ) -> LocalDraftRuntimeCheckState {
        LocalDraftRuntimeCheckState.resolve(
            request: request,
            completedCheck: draftRuntimeCheck,
            sessionStore: sessionStore,
            enabledRuntimesRawValue: enabledRuntimesRawValue
        )
    }

    private func checkDraftRuntimeAvailability(_ request: NewSessionRuntimeCheckRequest?) async {
        guard let request else {
            draftRuntimeCheck = nil
            return
        }
        guard !Task.isCancelled, request == draftRuntimeCheckTaskID else { return }
        draftRuntimeCheck = nil
        guard request.canCheck else { return }
        let result = await sessionStore.checkRuntimeAvailability(
            expectedHostScope: request.hostScope,
            now: Date()
        )
        guard !Task.isCancelled, request == draftRuntimeCheckTaskID else { return }
        switch result {
        case .cancelledOrStale, .failed, .checked:
            draftRuntimeCheck = (request, result)
        }
    }

    private func presentOpenWorkspaceForCurrentDraft() {
        guard let draft = sessionStore.selectedSession, draft.isLocalDraft,
              !sessionStore.isAwaitingSessionCreation(draft) else { return }
        openWorkspacePresenter.present(draftSessionID: draft.id)
    }

    /// 顶部滚动边缘是设备无关的材质语义：iPhone、iPad 竖屏和 iPad 横屏共用同一条
    /// 规则，只有 Reduce Transparency 会退回实色。按 idiom 分叉会让 iPad 横屏永远
    /// 拿不到顶部过渡，正文直接贴着标题滚过去。
    static func shouldAllowTopUnderlap(reduceTransparency: Bool) -> Bool {
        !reduceTransparency
    }

    /// 半透明底衬只给仍铺底板的路径用（手机集成底栏、实色卡）。它最深也只有 10–12%。
    /// 没有 soft edge 的 iOS 18–25 会让正文以近乎全对比度从实色卡下沿滚过去，所以旧系统必须退回实色。
    /// 宽档玻璃卡不走这里：底板和全宽 soft edge 会把正文挡在卡片外面，玻璃只能采到一片灰。
    static func usesTranslucentComposerBackdrop(
        reduceTransparency: Bool,
        hasSoftScrollEdge: Bool
    ) -> Bool {
        !reduceTransparency && hasSoftScrollEdge
    }

    private var composerChromeUnderlay: ConversationComposerChromeUnderlay {
        ConversationComposerChromeUnderlay.resolve(
            usesFloatingGlass: true,
            interfaceStyle: themeStore.interfaceStyle,
            reduceTransparency: reduceTransparency,
            increasedContrast: colorSchemeContrast == .increased,
            usesPhoneIntegratedChrome: phoneKeyboardVisible != nil
        )
    }

    static var systemProvidesSoftScrollEdge: Bool {
        if #available(iOS 26.0, *) {
            return true
        }
        return false
    }

    private func dismissNotificationOffer() {
        notificationOfferSession = nil
    }

    private var suppressesRedundantDraftErrorBanner: Bool {
        guard sessionStore.selectedSession?.isLocalDraft == true else { return false }
        guard let message = sessionStore.errorPresentation?.message else { return false }
        switch sessionStore.selectedSendBlocker {
        case .noConfiguredHost:
            return message == L10n.text("ui.no_host_sessions_description")
        case .hostDisconnected(let reason):
            return message == (reason ?? L10n.text("ui.connection_failed"))
        default:
            return false
        }
    }

    private func hasStatusNotice(_ model: ConversationScreenModel) -> Bool {
        let hasErrorBanner = model.errorPresentation != nil && !suppressesRedundantDraftErrorBanner
        return hasErrorBanner || model.historySavingsNotice != nil || model.quotaNotice != nil
    }

    private func eligibleNotificationOffer(_ model: ConversationScreenModel) -> SessionID? {
        guard isPhoneDetailActive, taskNotificationOffer != nil, !hasStatusNotice(model),
              let session = sessionStore.selectedSession, session.activityState.isRunning else { return nil }
        return session.id
    }

    @ViewBuilder
    private func topStatusStrip(model: ConversationScreenModel, layout: ConversationLayout) -> some View {
        if hasStatusNotice(model) || notificationOfferSession != nil {
            statusStripContainer(model: model)
                // 卡片里有「加载完整内容」「重新连接」等按钮，一次性提示落在它下方（#738）。
                .inAppNoticeProtectedRegion()
                .padding(.horizontal, layout.horizontalInset)
                .padding(.top, 10)
                .padding(.bottom, 6)
        }
    }

    private func statusStripContainer(model: ConversationScreenModel) -> some View {
        VStack(spacing: 8) {
            if let id = notificationOfferSession, id == eligibleNotificationOffer(model),
               let taskNotificationOffer {
                InlineNoticeCard(
                    tone: .neutral, systemImage: "bell",
                    title: L10n.text("ui.push_offer_title"),
                    subtitle: L10n.text("ui.push_offer_body"),
                    onClose: dismissNotificationOffer,
                    closeAccessibilityIdentifier: "conversation.notificationOffer.close"
                ) {
                    Button(L10n.text("ui.push_enable_system")) {
                        dismissNotificationOffer()
                        taskNotificationOffer.enable()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .accessibilityIdentifier("conversation.notificationOffer")
            }
            if let notice = model.historySavingsNotice {
                historySavingsBanner(notice)
            }
            if let notice = model.quotaNotice {
                quotaLimitBanner(notice)
            }
            if let presentation = model.errorPresentation, !suppressesRedundantDraftErrorBanner {
                // 原先的红色「错误：…」胶囊会把 HTTP / WebSocket 原文直接铺出来，也没有关闭或重试入口。
                ErrorPresentationBanner(
                    presentation: presentation,
                    isReconnecting: sessionStore.isRefreshingSelectedSession,
                    onReconnect: {
                        Task { await sessionStore.retryAfterErrorPresentation() }
                    },
                    onDismiss: { sessionStore.dismissErrorMessage() }
                )
            }
        }
    }

    // 缩略历史、额度、错误三张卡片与轻提示同一套版式（`InlineNoticeCard`，#738），
    // 但留在内容流里常驻：它们表示当前状态或等用户操作，不会自己消失。
    private func historySavingsBanner(_ notice: HistorySavingsNotice) -> some View {
        let tone: InlineNoticeTone
        let systemImage: String?
        switch notice.kind {
        case .loadingFull, .loadingSummary:
            tone = .progress
            systemImage = nil
        case .fullFailed, .summaryFailed:
            tone = .failure
            systemImage = nil
        case .summaryLoaded:
            tone = .neutral
            systemImage = "doc.text.magnifyingglass"
        }
        let canDismiss = notice.kind == .summaryLoaded || notice.kind == .summaryFailed
        return InlineNoticeCard(
            tone: tone,
            systemImage: systemImage,
            title: notice.message,
            // 进行中由图标的进度指示表达，不再放一枚禁用的「加载中」按钮。
            hasActions: notice.kind != .loadingSummary,
            onClose: canDismiss ? { sessionStore.dismissSelectedHistorySavingsNotice() } : nil,
            closeAccessibilityIdentifier: "conversation.historyNotice.close"
        ) {
            historySavingsBannerActions(notice)
        }
        .accessibilityIdentifier("conversation.historyNotice")
    }

    private func quotaLimitBanner(_ notice: CodexQuotaNotice) -> some View {
        InlineNoticeCard(
            tone: .warning,
            systemImage: "speedometer",
            title: notice.title,
            subtitle: notice.message,
            onClose: notice.canDismiss ? { sessionStore.dismissErrorMessage() } : nil,
            closeAccessibilityIdentifier: "conversation.quotaNotice.close"
        ) {
            Button {
                Task {
                    await sessionStore.refreshSelectedUsage()
                }
            } label: {
                Label(L10n.text("ui.refresh_status"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(themeStore.tokens(for: colorScheme).primaryActionForeground)
            .controlSize(.small)
            .disabled(sessionStore.isRefreshingSelectedSession || sessionStore.isLoading)
        }
        .accessibilityIdentifier("conversation.quotaNotice")
    }

    @ViewBuilder
    private func historySavingsBannerActions(_ notice: HistorySavingsNotice) -> some View {
        switch notice.kind {
        case .loadingFull:
            Button {
                Task {
                    await sessionStore.loadSummaryHistoryForSelectedSession()
                }
            } label: {
                Label(L10n.text("ui.view_abbreviated_version_only"), systemImage: "text.justify")
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(themeStore.tokens(for: colorScheme).primaryActionForeground)
            .controlSize(.small)
            .disabled(sessionStore.isRefreshingSelectedSession)

        case .fullFailed:
            Button {
                Task {
                    await sessionStore.loadFullHistoryForSelectedSession()
                }
            } label: {
                Label(L10n.text("ui.retry_full_history"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(themeStore.tokens(for: colorScheme).primaryActionForeground)
            .controlSize(.small)
            .disabled(sessionStore.isRefreshingSelectedSession)

            Button {
                Task {
                    await sessionStore.loadSummaryHistoryForSelectedSession()
                }
            } label: {
                Label(L10n.text("ui.view_abbreviated_version_only"), systemImage: "text.justify")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(sessionStore.isRefreshingSelectedSession)

        case .loadingSummary:
            EmptyView()

        case .summaryLoaded:
            Button {
                Task {
                    await sessionStore.loadFullHistoryForSelectedSession()
                }
            } label: {
                Label(L10n.text("ui.load_full_history"), systemImage: "arrow.down.circle")
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(themeStore.tokens(for: colorScheme).primaryActionForeground)
            .controlSize(.small)
            .disabled(sessionStore.isRefreshingSelectedSession)

        case .summaryFailed:
            Button {
                Task {
                    await sessionStore.loadSummaryHistoryForSelectedSession()
                }
            } label: {
                Label(L10n.text("ui.try_again_abbreviated_version"), systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(themeStore.tokens(for: colorScheme).primaryActionForeground)
            .controlSize(.small)
            .disabled(sessionStore.isRefreshingSelectedSession)
        }
    }

    /// 键盘未弹起且绘制底衬时，把底衬延伸到容器底部安全区（不跨越键盘），让轻透渐变平滑衔接到屏底。
    static func shouldExtendComposerBackdropIntoBottomSafeArea(
        paintsBackingPlate: Bool,
        phoneKeyboardVisible: Bool?
    ) -> Bool {
        paintsBackingPlate && phoneKeyboardVisible != true
    }

    /// 底部阅读底衬的轻透渐变色标（位置，画布色不透明度）。
    /// 在输入栏中段保持更通透的透底观感，进入下方安全区空隙后温和衰减但不到 100% 实色，
    /// 让滚动经过底栏及下方空隙的正文保持柔和可见，不再被实色完全挡住。
    static let translucentComposerBackdropStops: [(location: CGFloat, opacity: Double)] = [
        (0.00, 0.00),
        (0.22, 0.14),
        (0.48, 0.42),
        (0.72, 0.66),
        (0.90, 0.78),
        (1.00, 0.82),
    ]

    private func composerReadabilityBackdrop(
        tokens: ThemeTokens,
        bottomSafeAreaInset: CGFloat
    ) -> some View {
        let underlay = composerChromeUnderlay
        let usesTranslucentBackdrop = underlay.paintsBackingPlate && Self.usesTranslucentComposerBackdrop(
            reduceTransparency: reduceTransparency,
            hasSoftScrollEdge: Self.systemProvidesSoftScrollEdge
        )
        let extendsIntoBottomSafeArea = Self.shouldExtendComposerBackdropIntoBottomSafeArea(
            paintsBackingPlate: underlay.paintsBackingPlate,
            phoneKeyboardVisible: phoneKeyboardVisible
        )
        let safeAreaFillHeight = extendsIntoBottomSafeArea ? max(0, bottomSafeAreaInset) : 0
        return Group {
            if !underlay.paintsBackingPlate {
                // 宽档玻璃卡自己折射正文。这里再铺画布或渐变，玻璃采到的就是这块底板，
                // 看起来和实色输入卡一样，气泡会被齐边切断。
                Color.clear
            } else if !usesTranslucentBackdrop {
                // 降低透明度，以及没有 soft scroll edge 的旧系统，都使用确定性实色。
                tokens.conversationCanvasBackground
            } else if phoneKeyboardVisible != nil {
                // 只保留一条轻透连续衰减，横跨输入栏与下方安全区空隙。
                // 字形虚化继续交给系统 soft scroll edge 与 Composer 自身的玻璃，避免叠加实色遮挡。
                let canvas = tokens.conversationCanvasBackground
                LinearGradient(
                    stops: Self.translucentComposerBackdropStops.map { stop in
                        .init(
                            color: stop.opacity == 0 ? .clear : canvas.opacity(stop.opacity),
                            location: stop.location
                        )
                    },
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                // 宽档实色卡保留原有的渐变和安全区遮挡。
                let canvas = tokens.conversationCanvasBackground
                VStack(spacing: 0) {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: canvas.opacity(0.17), location: 0.23),
                            .init(color: canvas.opacity(0.66), location: 0.50),
                            .init(color: canvas.opacity(0.94), location: 0.82),
                            .init(color: canvas, location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    if safeAreaFillHeight > 0 {
                        canvas.frame(height: safeAreaFillHeight)
                    }
                }
            }
        }
        .ignoresSafeArea(
            .container,
            edges: extendsIntoBottomSafeArea ? .bottom : []
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 输入卡与正文的叠放。手机集成底栏保持现状；宽档玻璃卡必须让正文滑到卡片下面，
/// 由卡片自己虚化。再叠全宽 soft edge 或画布底板时，卡片只能采到一片均匀的灰，
/// 和实色 `#323232` 输入卡无法区分。顶栏胶囊和浮动 Tab 栏已经按这个规则处理。
struct ConversationComposerChromeUnderlay: Equatable {
    var hidesBottomScrollEdge: Bool
    var paintsBackingPlate: Bool
    var groupsLiquidGlass: Bool

    static func resolve(
        surface: ComposerCardResolvedSurface,
        usesPhoneIntegratedChrome: Bool
    ) -> Self {
        guard !usesPhoneIntegratedChrome, surface != .solidCard else {
            return Self(
                hidesBottomScrollEdge: false,
                paintsBackingPlate: true,
                groupsLiquidGlass: false
            )
        }
        return Self(
            hidesBottomScrollEdge: true,
            paintsBackingPlate: false,
            groupsLiquidGlass: surface == .liquidGlass
        )
    }

    static func resolve(
        usesFloatingGlass: Bool,
        interfaceStyle: ThemeInterfaceStyle,
        reduceTransparency: Bool,
        increasedContrast: Bool,
        usesPhoneIntegratedChrome: Bool,
        supportsLiquidGlass: Bool = WorkbenchGlassChromeStyle.supportsSystemLiquidGlass
    ) -> Self {
        resolve(
            surface: ComposerCardResolvedSurface.resolve(
                usesFloatingGlass: usesFloatingGlass,
                interfaceStyle: interfaceStyle,
                reduceTransparency: reduceTransparency,
                increasedContrast: increasedContrast,
                supportsLiquidGlass: supportsLiquidGlass
            ),
            usesPhoneIntegratedChrome: usesPhoneIntegratedChrome
        )
    }
}
