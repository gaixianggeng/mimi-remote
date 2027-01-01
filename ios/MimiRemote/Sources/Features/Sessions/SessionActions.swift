import Combine
import SwiftUI
import UIKit

/// 会话行动作的值类型状态快照：由页面层从 `SessionStore` 一次性采集并传给行修饰符，
/// 避免每条会话行各自通过 `@EnvironmentObject` 订阅整个 `SessionStore` 并挂载独立 `.sheet`。
struct SessionRowActionState: Equatable {
    let session: AgentSession
    let isCachedPreview: Bool
    let isPinned: Bool
    let isArchived: Bool
    let isUnread: Bool
    let isArchiveMutationPending: Bool
    let canChangeReadState: Bool
    let isProtocolReadOnly: Bool
    let isObserving: Bool
    let canTakeOver: Bool
    let supportsCodexThreadManagement: Bool
    let supportsDuplicate: Bool
    let isDuplicating: Bool
    let isCreatingWorktree: Bool
    let reminder: SessionReminder?
    let claudeComputerHandoff: ClaudeComputerHandoffDetails?

    init(
        session: AgentSession,
        isCachedPreview: Bool = false,
        isPinned: Bool = false,
        isArchived: Bool = false,
        isUnread: Bool = false,
        isArchiveMutationPending: Bool = false,
        canChangeReadState: Bool = false,
        isProtocolReadOnly: Bool = false,
        isObserving: Bool = false,
        allowsTakeOver: Bool = true,
        supportsCodexThreadManagement: Bool = false,
        supportsDuplicate: Bool = false,
        isDuplicating: Bool = false,
        isCreatingWorktree: Bool = false,
        reminder: SessionReminder? = nil,
        claudeComputerHandoff: ClaudeComputerHandoffDetails? = nil
    ) {
        self.session = session
        self.isCachedPreview = isCachedPreview
        self.isPinned = isPinned
        self.isArchived = isArchived
        self.isUnread = isUnread
        self.isArchiveMutationPending = isArchiveMutationPending
        self.canChangeReadState = canChangeReadState
        self.isProtocolReadOnly = isProtocolReadOnly
        self.isObserving = isObserving
        self.canTakeOver = isObserving && !isProtocolReadOnly && allowsTakeOver
        self.supportsCodexThreadManagement = supportsCodexThreadManagement
        self.supportsDuplicate = supportsDuplicate || supportsCodexThreadManagement
        self.isDuplicating = isDuplicating
        self.isCreatingWorktree = isCreatingWorktree
        self.reminder = reminder
        self.claudeComputerHandoff = claudeComputerHandoff
    }

    @MainActor
    init(session: AgentSession, sessionStore: SessionStore) {
        self.init(
            session: session,
            isCachedPreview: sessionStore.isCachedPreviewSession(session.id),
            isPinned: sessionStore.isSessionPinned(session.id),
            isArchived: sessionStore.isSessionArchived(session.id),
            isUnread: sessionStore.isHistorySessionUnread(session),
            isArchiveMutationPending: sessionStore.isSessionArchiveMutationPending(session.id),
            canChangeReadState: sessionStore.canChangeHistoryReadState(session),
            isProtocolReadOnly: sessionStore.isProtocolReadOnlySession(session),
            isObserving: sessionStore.isSessionObserving(session),
            allowsTakeOver: sessionStore.offersSessionTakeover(session),
            supportsCodexThreadManagement: sessionStore.supportsCodexThreadManagement(session),
            supportsDuplicate: sessionStore.supportsSessionDuplicate(session),
            isDuplicating: sessionStore.duplicatingSessionIDs.contains(session.id),
            isCreatingWorktree: sessionStore.isCreatingWorktree,
            reminder: sessionStore.sessionReminder(for: session.id),
            claudeComputerHandoff: sessionStore.claudeComputerHandoffDetails(for: session)
        )
    }

    func displayStatus(foregroundActivity: SessionForegroundActivity? = nil) -> AgentSessionDisplayStatus {
        SessionListPresentation.rowStatus(
            for: session, isCachedPreview: isCachedPreview, foregroundActivity: foregroundActivity
        )
    }

    var supportsArchive: Bool {
        RuntimeFeatureSupport.supportsArchive(
            for: CodexAppServerSessionRuntime.normalizedRuntimeProvider(
                session.runtimeProvider ?? session.source
            )
        )
    }

    var canChangePinState: Bool {
        !isArchived && !isArchiveMutationPending
    }

    var canChangeArchiveState: Bool {
        supportsArchive && !isProtocolReadOnly && !isArchiveMutationPending
    }

    var fullDirectoryPath: String {
        session.dir.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var pinTitle: String {
        isPinned ? L10n.text("ui.unpin") : L10n.text("ui.pin_to_top")
    }

    var pinSystemImage: String {
        isPinned ? "pin.slash.fill" : "pin.fill"
    }

    var readTitle: String {
        if session.codexReceipt == nil, SessionRuntimePresentation.listPresentation(for: session)?.kind == .codex {
            return isUnread ? L10n.text("ui.mark_as_read_local") : L10n.text("ui.mark_as_unread_local")
        }
        return isUnread ? L10n.text("ui.mark_as_read") : L10n.text("ui.mark_as_unread")
    }

    var readSystemImage: String {
        isUnread ? "envelope.open.fill" : "envelope.badge.fill"
    }

    var archiveTitle: String {
        isArchived ? L10n.text("ui.unarchive") : L10n.text("ui.archive")
    }

    var archiveSystemImage: String {
        isArchived ? "archivebox.fill" : "archivebox"
    }

    var canDuplicate: Bool {
        !session.isRunning && !isDuplicating
    }

    var canCompactContext: Bool {
        !session.isRunning
    }

    var canStartReview: Bool {
        !session.isRunning
    }

    var canHandoffToWorktree: Bool {
        !session.isRunning && !isCreatingWorktree
    }

    /// 与 `.accessibilityActions` 一一对应的描述符，供单测直接核验 VoiceOver 动作、禁用态和目标会话归属。
    var accessibilityActions: [SessionRowAccessibilityAction] {
        var items: [SessionRowAccessibilityAction] = [
            SessionRowAccessibilityAction(
                title: pinTitle,
                isDisabled: !canChangePinState,
                action: .togglePinned(session)
            )
        ]
        if canChangeReadState {
            items.append(
                SessionRowAccessibilityAction(
                    title: readTitle,
                    isDisabled: false,
                    action: .toggleReadState(session)
                )
            )
        }
        if supportsArchive {
            items.append(
                SessionRowAccessibilityAction(
                    title: archiveTitle,
                    isDisabled: !canChangeArchiveState,
                    action: .toggleArchived(session)
                )
            )
        }
        return items
    }
}

struct SessionRowAccessibilityAction: Equatable {
    let title: String
    let isDisabled: Bool
    let action: SessionRowAction
}

/// 会话行上下文菜单、滑动动作与 VoiceOver 自定义动作的统一意图枚举，由页面层共享执行器消费。
enum SessionRowAction: Equatable {
    case copyPath(String)
    case copySessionID(SessionID)
    case copyClaudeTerminalRecoveryCommand(ClaudeComputerHandoffDetails, isRunning: Bool)
    case copyClaudeSlashResumeCommand(ClaudeComputerHandoffDetails, isRunning: Bool)
    case togglePinned(AgentSession)
    case toggleReadState(AgentSession)
    case toggleArchived(AgentSession)
    case takeOver(AgentSession, hostScope: HostScope)
    case presentSheet(SessionActionPresentation)
    case duplicate(AgentSession)
    case compactContext(AgentSession)
    case handoffToWorktree(AgentSession)
    case scheduleReminder(AgentSession, after: TimeInterval)
    case clearReminder(AgentSession)
}

/// 页面层共享动作执行器：执行变更类动作时从 `SessionStore` 读取最新状态，
/// 防止菜单打开后状态发生变化或异步归档被重复触发。
@MainActor
enum SessionRowActionDispatcher {
    static func perform(
        _ action: SessionRowAction,
        in sessionStore: SessionStore,
        present: (SessionActionPresentation) -> Void
    ) {
        switch action {
        case let .copyPath(path):
            UIPasteboard.general.string = path
        case let .copySessionID(sessionID):
            UIPasteboard.general.string = sessionID
        case let .copyClaudeTerminalRecoveryCommand(handoff, isRunning):
            sessionStore.copyClaudeTerminalRecoveryCommand(handoff, isRunning: isRunning)
        case let .copyClaudeSlashResumeCommand(handoff, isRunning):
            sessionStore.copyClaudeSlashResumeCommand(handoff, isRunning: isRunning)
        case let .togglePinned(session):
            SessionRowActionController(sessionStore: sessionStore, session: session).togglePinned()
        case let .toggleReadState(session):
            SessionRowActionController(sessionStore: sessionStore, session: session).toggleReadState()
        case let .toggleArchived(session):
            SessionRowActionController(sessionStore: sessionStore, session: session).toggleArchived()
        case let .takeOver(session, scope):
            guard sessionStore.isSessionActionHostCurrent(scope),
                  let current = sessionStore.sessionsByID[session.id], current.isRunning,
                  session.activeTurnID == nil || current.activeTurnID == session.activeTurnID,
                  !sessionStore.isProtocolReadOnlySession(current) else { return }
            if sessionStore.selectedSessionID != session.id, sessionStore.supportsCodexThreadManagement(current) {
                guard sessionStore.canRequestCodexTakeover(current) else { return }
                let selection = sessionStore.currentSelectionLease()
                Task {
                    guard await sessionStore.selectSession(current, ifCurrent: selection),
                          sessionStore.isSessionActionHostCurrent(selection.hostScope),
                          sessionStore.selectedSessionID == current.id else { return }
                    sessionStore.takeOverSession(current)
                }
            } else {
                sessionStore.takeOverSession(current)
            }
        case let .presentSheet(destination):
            guard sessionStore.isSessionActionHostCurrent(destination.hostScope) else { return }
            present(destination)
        case let .duplicate(session):
            Task { await sessionStore.duplicateSessionInCurrentWorkspace(session) }
        case let .compactContext(session):
            Task { await sessionStore.compactSessionContext(session) }
        case let .handoffToWorktree(session):
            Task { await sessionStore.handoffSessionToWorktree(session) }
        case let .scheduleReminder(session, interval):
            Task { await sessionStore.scheduleSessionReminder(session, after: interval) }
        case let .clearReminder(session):
            sessionStore.clearSessionReminder(session)
        }
    }
}

/// 会话行的快捷动作统一从这里读取当前状态并提交，避免菜单、滑动和 VoiceOver
/// 分别维护 toggle 逻辑，尤其防止异步归档因重复 Task 回到旧状态。
@MainActor
private struct SessionRowActionController {
    let sessionStore: SessionStore
    let session: AgentSession

    var isPinned: Bool {
        sessionStore.isSessionPinned(session.id)
    }

    var isArchived: Bool {
        sessionStore.isSessionArchived(session.id)
    }

    var isUnread: Bool {
        sessionStore.isHistorySessionUnread(session)
    }

    var canChangePinState: Bool {
        !isArchived && !sessionStore.isSessionArchiveMutationPending(session.id)
    }

    var canChangeReadState: Bool {
        sessionStore.canChangeHistoryReadState(session)
    }

    var canChangeArchiveState: Bool {
        supportsArchive
            && !sessionStore.isProtocolReadOnlySession(session)
            && !sessionStore.isSessionArchiveMutationPending(session.id)
    }

    var supportsArchive: Bool {
        RuntimeFeatureSupport.supportsArchive(
            for: CodexAppServerSessionRuntime.normalizedRuntimeProvider(
                session.runtimeProvider ?? session.source
            )
        )
    }

    func togglePinned() {
        guard canChangePinState else { return }
        sessionStore.toggleSessionPinned(session)
        MimiHaptics.fire(.commit)
    }

    func toggleReadState() {
        guard canChangeReadState else { return }

        if let seen = session.codexReceipt {
            Task { await sessionStore.submitReceipt(session, read: seen.unread, visibleTurn: nil) }
        } else if isUnread {
            sessionStore.markHistorySessionRead(session.id)
        } else {
            sessionStore.markHistorySessionUnread(session.id)
        }
        MimiHaptics.fire(.commit)
    }

    func toggleArchived() {
        // 归档是远端异步写入：先锁定一次目标态，并在 pending 时拒绝再创建 Task。
        // 状态层也会按 session ID 串行化，覆盖菜单与滑动动作紧邻触发的边界情况。
        guard canChangeArchiveState else { return }
        let archived = !isArchived
        MimiHaptics.fire(.commit)
        Task {
            await sessionStore.setSessionArchivedRemote(session, archived: archived)
        }
    }
}

/// 会话管理 Sheet 使用单一枚举路由，避免重命名和 Review 各自维护布尔状态。
enum SessionActionPresentation: Identifiable, Equatable {
    case rename(AgentSession, hostScope: HostScope)
    case review(AgentSession, hostScope: HostScope)

    enum ID: Hashable {
        case rename(HostSessionLease)
        case review(HostSessionLease)
    }

    var id: ID {
        switch self {
        case .rename(let session, let hostScope):
            return .rename(HostSessionLease(hostScope: hostScope, sessionID: session.id))
        case .review(let session, let hostScope):
            return .review(HostSessionLease(hostScope: hostScope, sessionID: session.id))
        }
    }

    var hostScope: HostScope {
        switch self {
        case .rename(_, let hostScope), .review(_, let hostScope):
            return hostScope
        }
    }
}

/// 页面级共享 Sheet 路由持有者（引用类型）：
/// 避免在 `SessionListView` / `WorkspaceDetailView` 顶层值结构内联存储含 `AgentSession` 的 `@State`，
/// 守住壳层导航目标的 SwiftUI 元数据与主线程栈预算（`WorkbenchShellMetadataBudgetTests`）。
@MainActor
final class SessionActionSheetPresenter: ObservableObject {
    @Published var presentation: SessionActionPresentation?
}

/// 纯值类型驱动的会话菜单内容，不持有 `@EnvironmentObject sessionStore` 或独立 `.sheet`。
struct SessionActionMenuBody: View {
    let state: SessionRowActionState
    let hostScope: HostScope
    let onAction: (SessionRowAction) -> Void

    var body: some View {
        let session = state.session
        let fullDirectoryPath = state.fullDirectoryPath

        Group {
            Button {
                onAction(.copyPath(fullDirectoryPath))
            } label: {
                Label(L10n.text("ui.copy_path"), systemImage: "folder")
            }
            .disabled(fullDirectoryPath.isEmpty)
            .accessibilityValue(fullDirectoryPath)

            Button {
                onAction(.copySessionID(session.id))
            } label: {
                Label(L10n.text("ui.copy_session_id"), systemImage: "number")
            }
            .accessibilityValue(session.id)

            if let handoff = state.claudeComputerHandoff {
                claudeComputerHandoffMenu(handoff, isRunning: session.isRunning)
            }

            Divider()

            Button {
                onAction(.togglePinned(session))
            } label: {
                Label(
                    state.pinTitle,
                    systemImage: state.pinSystemImage
                )
            }
            .disabled(!state.canChangePinState)

            // 条件动作留在子菜单，保持顶层条数稳定，降低按记忆位置点击时误触归档的风险。
            Menu {
                managementActions(session: session)
            } label: {
                Label(L10n.text("ui.more_actions"), systemImage: "ellipsis")
            }
            .menuOrder(.fixed)

            if state.supportsArchive {
                Divider()

                Button(role: state.isArchived ? nil : .destructive) {
                    onAction(.toggleArchived(session))
                } label: {
                    Label(state.archiveTitle, systemImage: state.archiveSystemImage)
                }
                .disabled(!state.canChangeArchiveState)
            }
        }
    }

    @ViewBuilder
    private func claudeComputerHandoffMenu(
        _ handoff: ClaudeComputerHandoffDetails,
        isRunning: Bool
    ) -> some View {
        Menu {
            Button {
                onAction(.copyClaudeTerminalRecoveryCommand(handoff, isRunning: isRunning))
            } label: {
                Label(L10n.text("ui.copy_claude_recovery_command"), systemImage: "terminal")
            }
            .accessibilityValue(handoff.terminalCommand)
            .accessibilityIdentifier("sessionActions.claudeHandoff.copyTerminalCommand")

            Button {
                onAction(.copyClaudeSlashResumeCommand(handoff, isRunning: isRunning))
            } label: {
                Label(L10n.text("ui.copy_claude_slash_resume_command"), systemImage: "doc.on.doc")
            }
            .accessibilityValue(handoff.slashResumeCommand)
            .accessibilityIdentifier("sessionActions.claudeHandoff.copySlashResume")
        } label: {
            Label(L10n.text("ui.continue_on_computer"), systemImage: "desktopcomputer")
        }
        .menuOrder(.fixed)
        .accessibilityIdentifier("sessionActions.claudeHandoff")
    }

    @ViewBuilder
    private func managementActions(session: AgentSession) -> some View {
        Group {
            if state.canTakeOver {
                Button {
                    onAction(.takeOver(session, hostScope: hostScope))
                } label: {
                    Label(L10n.text("ui.take_over_to_ipad"), systemImage: "hand.raised.fill")
                }
            }

            if state.canChangeReadState {
                Button {
                    onAction(.toggleReadState(session))
                } label: {
                    Label(state.readTitle, systemImage: state.readSystemImage)
                }
            }

            if state.supportsCodexThreadManagement {
                Divider()

                Button {
                    onAction(.presentSheet(.rename(session, hostScope: hostScope)))
                } label: {
                    Label(L10n.text("ui.rename"), systemImage: "pencil")
                }
            }
            if state.supportsDuplicate {
                Button {
                    onAction(.duplicate(session))
                } label: {
                    Label(L10n.text("ui.duplicate_session"), systemImage: "doc.on.doc")
                }
                .disabled(!state.canDuplicate)
            }

            if state.supportsCodexThreadManagement {
                Button {
                    onAction(.compactContext(session))
                } label: {
                    Label(
                        L10n.text("ui.compression_context"),
                        systemImage: "arrow.down.right.and.arrow.up.left"
                    )
                }
                .disabled(!state.canCompactContext)

                Button {
                    onAction(.presentSheet(.review(session, hostScope: hostScope)))
                } label: {
                    Label(L10n.text("ui.start_code_review"), systemImage: "checklist.checked")
                }
                .disabled(!state.canStartReview)
            }

            Divider()

            Button {
                onAction(.handoffToWorktree(session))
            } label: {
                Label(
                    L10n.text("ui.go_to_the_new_git_worktree"),
                    systemImage: "arrow.triangle.branch"
                )
            }
            .disabled(!state.canHandoffToWorktree)

            Menu {
                Button {
                    onAction(.scheduleReminder(session, after: 30 * 60))
                } label: {
                    Label(L10n.text("ui.30_minutes_later"), systemImage: "timer")
                }
                Button {
                    onAction(.scheduleReminder(session, after: 2 * 60 * 60))
                } label: {
                    Label(L10n.text("ui.2_hours_later"), systemImage: "clock")
                }
                Button {
                    onAction(.scheduleReminder(session, after: 24 * 60 * 60))
                } label: {
                    Label(L10n.text("ui.tomorrow"), systemImage: "calendar")
                }
                if state.reminder != nil {
                    Button(role: .destructive) {
                        onAction(.clearReminder(session))
                    } label: {
                        Label(L10n.text("ui.clear_reminder"), systemImage: "bell.slash")
                    }
                }
            } label: {
                Label(
                    L10n.text("ui.reminder"),
                    systemImage: state.reminder == nil ? "bell" : "bell.fill"
                )
            }
        }
    }
}

/// 列表、项目侧栏和详情工具栏共用同一组会话动作。
///
/// 页面级的“刷新”和“显示详情”由各页面放在这组动作之前，避免刷新紧邻归档。
struct SessionActionMenuContent: View {
    @EnvironmentObject private var sessionStore: SessionStore

    let session: AgentSession
    let hostScope: HostScope
    @Binding var presentation: SessionActionPresentation?

    var body: some View {
        SessionActionMenuBody(
            state: SessionRowActionState(session: session, sessionStore: sessionStore),
            hostScope: hostScope
        ) { action in
            SessionRowActionDispatcher.perform(action, in: sessionStore) { destination in
                presentation = destination
            }
        }
    }
}

/// 两种详情布局共用刷新入口，禁用条件与刷新目标保持一致。
struct CurrentSessionRefreshMenuButton: View {
    @EnvironmentObject private var sessionStore: SessionStore

    var body: some View {
        Button {
            Task { await sessionStore.refreshCurrentContext(origin: .routine) }
        } label: {
            Label(L10n.text("ui.refresh_current_session"), systemImage: "arrow.clockwise")
        }
        .disabled(sessionStore.isRefreshingSelectedSession || sessionStore.isLoading)
    }
}

private struct SessionActionSheetsModifier: ViewModifier {
    @Binding var presentation: SessionActionPresentation?
    let appStore: AppStore

    func body(content: Content) -> some View {
        content.sheet(item: $presentation) { destination in
            Group {
                switch destination {
                case .rename(let session, let hostScope):
                    SessionRenameSheet(session: session, hostScope: hostScope)
                case .review(let session, let hostScope):
                    SessionReviewSheet(session: session, hostScope: hostScope)
                }
            }
            .onReceive(appStore.$activeHostState.map(\.scope).removeDuplicates()) { hostScope in
                if presentation?.id == destination.id, destination.hostScope != hostScope {
                    presentation = nil
                }
            }
        }
    }
}

/// 长按上下文菜单抬升预览卡的视觉规格。
///
/// 列表行本身使用透明底，系统默认抬升只能沿文字边缘投影；通过填满 `preview:` 边界的
/// 不透明高对比圆角卡片，让系统 `UIContextMenuInteraction` 自动投射完整立体的原生抬升阴影，
/// 不在 `preview:` 外层额外套 `.shadow`（避免预览窗内部留白或被圆角裁断）。
struct SessionRowContextMenuPreviewStyle: Equatable {
    static let cornerRadius: CGFloat = 16
    static let horizontalPadding: CGFloat = 16
    static let verticalPadding: CGFloat = 14
    static let minHeight: CGFloat = 56
    static let horizontalWindowInset: CGFloat = 32
    static let minPreviewWidth: CGFloat = 280
    static let maxPreviewWidth: CGFloat = 420
    static let fallbackPreviewWidth: CGFloat = 350

    let backgroundColor: Color
    let borderColor: Color
    let borderWidth: CGFloat
    let primaryTextColor: Color
    let secondaryTextColor: Color
    let tertiaryTextColor: Color
    let unreadAccentColor: Color
    let warningColor: Color
    let dangerColor: Color

    static func resolve(
        colorScheme: ColorScheme,
        preset: ThemePreset = .codex,
        colorSchemeContrast: ColorSchemeContrast = .standard
    ) -> Self {
        let tokens = ThemeStore.tokens(preset: preset, colorScheme: colorScheme)
        let isDark = colorScheme == .dark
        let isIncreasedContrast = colorSchemeContrast == .increased
        let backgroundColor: Color = isDark
            ? tokens.elevatedSurface
            : (preset == .codex ? Color.white : tokens.elevatedSurface)
        let borderColor: Color = isIncreasedContrast
            ? tokens.primaryText.opacity(isDark ? 0.36 : 0.28)
            : (isDark ? Color.white.opacity(0.14) : tokens.border)
        let dangerColor: Color = (preset == .codex && !isDark)
            ? Color(red: 0.72, green: 0.13, blue: 0.12)
            : .red

        return Self(
            backgroundColor: backgroundColor,
            borderColor: borderColor,
            borderWidth: isIncreasedContrast ? 1.5 : 1,
            primaryTextColor: tokens.primaryText,
            secondaryTextColor: tokens.secondaryText,
            tertiaryTextColor: tokens.tertiaryText,
            unreadAccentColor: tokens.sessionUnreadAccent,
            warningColor: tokens.warning,
            dangerColor: dangerColor
        )
    }

    static func resolvedPreviewWidth(windowWidth: CGFloat?) -> CGFloat {
        guard let windowWidth, windowWidth.isFinite, windowWidth > 0 else {
            return fallbackPreviewWidth
        }
        let targetWidth = windowWidth - horizontalWindowInset
        return min(max(targetWidth, minPreviewWidth), maxPreviewWidth)
    }

    @MainActor
    static func currentWindowPreviewWidth() -> CGFloat {
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = windowScenes.first { $0.activationState == .foregroundActive } ?? windowScenes.first
        let keyWindowWidth = activeScene?.windows.first(where: \.isKeyWindow)?.bounds.width
        let effectiveWidth = (keyWindowWidth ?? 0) > 0 ? keyWindowWidth : activeScene?.coordinateSpace.bounds.width
        return resolvedPreviewWidth(windowWidth: effectiveWidth)
    }
}

/// 长按上下文菜单触发时按需构建的抬升预览卡。
///
/// 不透传 `ViewModifier.Content`（在 `.contextMenu` 独立 `UIHostingController` 中会退化为 0 高度空视图），
/// 改为直接根据 `SessionRowActionState` 渲染真实的会话标题、运行时图标、未读/置顶标记与项目/状态信息，
/// 且仅在长按预览闭包内读取轻量值类型环境键，零列表滚动开销。
struct SessionRowContextMenuPreviewCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.themePreset) private var themePreset
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone

    let state: SessionRowActionState
    var previewWidth: CGFloat? = nil
    var currentDate: () -> Date = Date.init

    static func displayedTitle(for session: AgentSession) -> String {
        SessionListPresentation.titleDisplayText(for: session)
    }

    static func displayedSubtitle(for session: AgentSession) -> String? {
        let project = session.project.trimmingCharacters(in: .whitespacesAndNewlines)
        if !project.isEmpty {
            return project
        }
        let directory = SessionListPresentation.directoryDisplayText(for: session)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return directory.isEmpty ? nil : directory
    }

    var body: some View {
        let style = SessionRowContextMenuPreviewStyle.resolve(
            colorScheme: colorScheme,
            preset: themePreset,
            colorSchemeContrast: colorSchemeContrast
        )
        let shape = RoundedRectangle(cornerRadius: SessionRowContextMenuPreviewStyle.cornerRadius, style: .continuous)
        let title = Self.displayedTitle(for: state.session)
        let subtitle = Self.displayedSubtitle(for: state.session)
        let displayStatus = state.displayStatus()
        let showsStatus = shouldShowStatus(displayStatus)
        let timestamp = timestampText
        let cardWidth = previewWidth ?? SessionRowContextMenuPreviewStyle.currentWindowPreviewWidth()

        HStack(alignment: .top, spacing: 10) {
            leadingIcon(style: style)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if state.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(style.secondaryTextColor)
                            .accessibilityHidden(true)
                    }

                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(style.primaryTextColor)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)

                    Spacer(minLength: 8)

                    if showsStatus {
                        Text(displayStatus.title)
                            .font(.footnote.weight(displayStatus.tone == .danger || displayStatus.tone == .warning ? .semibold : .medium))
                            .foregroundStyle(statusColor(for: displayStatus, style: style))
                            .lineLimit(1)
                            .fixedSize()
                    } else if !timestamp.isEmpty {
                        Text(timestamp)
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(style.tertiaryTextColor)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }

                if let metadata = metadataLine(subtitle: subtitle, showsStatus: showsStatus, timestamp: timestamp) {
                    Text(metadata)
                        .font(.footnote)
                        .foregroundStyle(style.secondaryTextColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, SessionRowContextMenuPreviewStyle.horizontalPadding)
        .padding(.vertical, SessionRowContextMenuPreviewStyle.verticalPadding)
        .frame(
            minWidth: cardWidth,
            idealWidth: cardWidth,
            maxWidth: cardWidth,
            minHeight: SessionRowContextMenuPreviewStyle.minHeight,
            alignment: .leading
        )
        .fixedSize(horizontal: false, vertical: true)
        .background(style.backgroundColor, in: shape)
        .overlay {
            shape.strokeBorder(style.borderColor, lineWidth: style.borderWidth)
        }
        .clipShape(shape)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary(title: title, subtitle: subtitle))
    }

    private func leadingIcon(style: SessionRowContextMenuPreviewStyle) -> some View {
        VStack(spacing: 4) {
            if let mark = SessionRuntimePresentation.listPresentation(for: state.session)?.brandMark {
                RuntimeBrandMarkIcon(mark: mark, size: 16)
            } else {
                Image(systemName: "cpu")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(style.secondaryTextColor)
                    .accessibilityHidden(true)
            }

            if state.isUnread {
                Circle()
                    .fill(style.unreadAccentColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: SessionIndexRowDensity.compact.stateGutterWidth, alignment: .center)
    }

    private func shouldShowStatus(_ status: AgentSessionDisplayStatus) -> Bool {
        switch status.tone {
        case .warning, .danger, .active:
            return true
        case .complete:
            return false
        case .neutral:
            return status.staysVisibleInList || state.session.status != SessionStatus.history.rawValue
        }
    }

    private func statusColor(
        for status: AgentSessionDisplayStatus,
        style: SessionRowContextMenuPreviewStyle
    ) -> Color {
        switch status.tone {
        case .danger:
            return style.dangerColor
        case .warning:
            return style.warningColor
        case .active:
            return style.secondaryTextColor
        case .neutral where status.staysVisibleInList:
            return style.primaryTextColor
        case .complete, .neutral:
            return style.tertiaryTextColor
        }
    }

    private var timestampText: String {
        SessionListPresentation.timestampText(
            for: state.session.recencyAt ?? state.session.updatedAt ?? state.session.createdAt,
            now: currentDate(),
            calendar: resolvedCalendar,
            locale: locale,
            timeZone: timeZone
        )
    }

    private var resolvedCalendar: Calendar {
        var value = calendar
        value.timeZone = timeZone
        return value
    }

    private func metadataLine(subtitle: String?, showsStatus: Bool, timestamp: String) -> String? {
        var parts: [String] = []
        if let subtitle, !subtitle.isEmpty {
            parts.append(subtitle)
        }
        if state.isArchived {
            parts.append(L10n.text("ui.archived"))
        }
        if showsStatus, !timestamp.isEmpty {
            parts.append(timestamp)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func accessibilitySummary(title: String, subtitle: String?) -> String {
        if let subtitle, !subtitle.isEmpty {
            return "\(title), \(subtitle)"
        }
        return title
    }
}

/// 行级轻量动作修饰符：仅消费页面传入的值类型快照与共享回调，
/// 彻底移除每行的 `@EnvironmentObject sessionStore` 订阅与独立 `.sheet`。
struct SessionRowSharedActionsModifier: ViewModifier {
    let state: SessionRowActionState
    let hostScope: HostScope
    let onAction: (SessionRowAction) -> Void

    func body(content: Content) -> some View {
        content
            .contentShape(
                .contextMenuPreview,
                RoundedRectangle(cornerRadius: SessionRowContextMenuPreviewStyle.cornerRadius, style: .continuous)
            )
            .contextMenu {
                SessionActionMenuBody(state: state, hostScope: hostScope, onAction: onAction)
            } preview: {
                SessionRowContextMenuPreviewCard(state: state)
            }
            // 自定义动作与上下文菜单使用同一份快照与页面共享处理器；标签始终反映当前状态，
            // regular iPad 即使不启用 swipe 也保留完整的 VoiceOver 等价入口。
            .accessibilityActions {
                Button(state.pinTitle) {
                    onAction(.togglePinned(state.session))
                }
                .disabled(!state.canChangePinState)

                if state.canChangeReadState {
                    Button(state.readTitle) {
                        onAction(.toggleReadState(state.session))
                    }
                }

                if state.supportsArchive {
                    Button(state.archiveTitle) {
                        onAction(.toggleArchived(state.session))
                    }
                    .disabled(!state.canChangeArchiveState)
                }
            }
    }
}

/// 兼容旧调用方（侧栏等未上提共享 Sheet 的页面）的包装修饰符。
private struct SessionActionsContextMenuModifier: ViewModifier {
    @EnvironmentObject private var sessionStore: SessionStore
    @State private var presentation: SessionActionPresentation?
    let session: AgentSession
    let hostScope: HostScope

    func body(content: Content) -> some View {
        let state = SessionRowActionState(session: session, sessionStore: sessionStore)

        content
            .modifier(
                SessionRowSharedActionsModifier(state: state, hostScope: hostScope) { action in
                    SessionRowActionDispatcher.perform(action, in: sessionStore) { destination in
                        presentation = destination
                    }
                }
            )
            .sessionActionSheets(presentation: $presentation, appStore: sessionStore.appStore)
    }
}

/// 轻量滑动动作修饰符：消费页面层快照与主题 Token，避免每行订阅 `SessionStore` 与 `ThemeStore`。
struct SessionRowSharedSwipeActionsModifier: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let state: SessionRowActionState
    let tokens: ThemeTokens
    var allowsTrailingSwipeActions: Bool = true
    let onAction: (SessionRowAction) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if horizontalSizeClass == .compact {
            if allowsTrailingSwipeActions {
                content
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        leadingSwipeActions
                    }
                    // LTR 下从右向左滑动揭示 trailing；永久删除、停止和取消不进入滑动入口。
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        trailingSwipeActions
                    }
            } else {
                // 嵌入紧凑横向分页第 0 页时关闭 trailing 滑动，避免截胡右→左切往项目 1 的手势；
                // 归档操作仍完整保留在长按菜单与无障碍自定义动作中。
                content
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        leadingSwipeActions
                    }
            }
        } else {
            content
        }
    }

    @ViewBuilder
    private var leadingSwipeActions: some View {
        // LTR 下从左向右滑动揭示 leading；显式禁止 full swipe，避免误提交状态。
        Button {
            onAction(.togglePinned(state.session))
        } label: {
            Label(state.pinTitle, systemImage: state.pinSystemImage)
        }
        .tint(state.isPinned ? tokens.sessionUnpinActionTint : tokens.sessionPinActionTint)
        .disabled(!state.canChangePinState)

        if state.canChangeReadState {
            Button {
                onAction(.toggleReadState(state.session))
            } label: {
                Label(state.readTitle, systemImage: state.readSystemImage)
            }
            .tint(
                state.isUnread
                    ? tokens.sessionMarkReadActionTint
                    : tokens.sessionMarkUnreadActionTint
            )
        }
    }

    @ViewBuilder
    private var trailingSwipeActions: some View {
        if state.supportsArchive {
            Button(role: state.isArchived ? nil : .destructive) {
                onAction(.toggleArchived(state.session))
            } label: {
                Label(state.archiveTitle, systemImage: state.archiveSystemImage)
            }
            .tint(state.isArchived ? Color.blue : Color.red)
            .disabled(!state.canChangeArchiveState)
        }
    }
}

private struct SessionRowSwipeActionsModifier: ViewModifier {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    let session: AgentSession
    var allowsTrailingSwipeActions: Bool = true

    func body(content: Content) -> some View {
        let state = SessionRowActionState(session: session, sessionStore: sessionStore)
        let tokens = themeStore.tokens(for: colorScheme)

        content.modifier(
            SessionRowSharedSwipeActionsModifier(
                state: state,
                tokens: tokens,
                allowsTrailingSwipeActions: allowsTrailingSwipeActions
            ) { action in
                SessionRowActionDispatcher.perform(action, in: sessionStore) { _ in }
            }
        )
    }
}

extension View {
    func sessionActionSheets(
        presentation: Binding<SessionActionPresentation?>,
        appStore: AppStore
    ) -> some View {
        modifier(SessionActionSheetsModifier(presentation: presentation, appStore: appStore))
    }

    func sessionRowActions(
        state: SessionRowActionState,
        hostScope: HostScope,
        onAction: @escaping (SessionRowAction) -> Void
    ) -> some View {
        modifier(SessionRowSharedActionsModifier(state: state, hostScope: hostScope, onAction: onAction))
    }

    func sessionRowActions(_ session: AgentSession, hostScope: HostScope) -> some View {
        modifier(SessionActionsContextMenuModifier(session: session, hostScope: hostScope))
    }

    func sessionRowSwipeActions(
        state: SessionRowActionState,
        tokens: ThemeTokens,
        allowsTrailingSwipeActions: Bool = true,
        onAction: @escaping (SessionRowAction) -> Void
    ) -> some View {
        modifier(
            SessionRowSharedSwipeActionsModifier(
                state: state,
                tokens: tokens,
                allowsTrailingSwipeActions: allowsTrailingSwipeActions,
                onAction: onAction
            )
        )
    }

    func sessionRowSwipeActions(
        _ session: AgentSession,
        allowsTrailingSwipeActions: Bool = true
    ) -> some View {
        modifier(
            SessionRowSwipeActionsModifier(
                session: session,
                allowsTrailingSwipeActions: allowsTrailingSwipeActions
            )
        )
    }
}

private enum SessionReviewScope: String, CaseIterable, Identifiable {
    case uncommittedChanges
    case baseBranch
    case commit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .uncommittedChanges: return L10n.text("ui.changes_not_committed")
        case .baseBranch: return L10n.text("ui.relative_base_branch")
        case .commit: return L10n.text("ui.specify_submission")
        }
    }

    var systemImage: String {
        switch self {
        case .uncommittedChanges: return "pencil.and.list.clipboard"
        case .baseBranch: return "arrow.triangle.branch"
        case .commit: return "point.topleft.down.to.point.bottomright.curvepath"
        }
    }
}

struct SessionReviewSheet: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let session: AgentSession
    let hostScope: HostScope
    @State private var scope: SessionReviewScope = .uncommittedChanges
    @State private var baseBranch = ""
    @State private var commitSHA = ""
    @State private var isSubmitting = false
    @State private var submissionError: String?

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        NavigationStack {
            Form {
                Section(L10n.text("ui.review_goals")) {
                    Picker(L10n.text("ui.target_type"), selection: $scope) {
                        ForEach(SessionReviewScope.allCases) { option in
                            Label(option.title, systemImage: option.systemImage)
                                .tag(option)
                        }
                    }
                    .pickerStyle(.inline)
                }

                switch scope {
                case .uncommittedChanges:
                    Section {
                        Label(L10n.text("ui.review_all_uncommitted_changes_in_the_current_workspace"), systemImage: "info.circle")
                            .foregroundStyle(tokens.secondaryText)
                    }
                case .baseBranch:
                    Section {
                        TextField(L10n.text("ui.for_example_main"), text: $baseBranch)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .onSubmit(submit)
                            .accessibilityIdentifier("sessions.review.baseBranch")
                    } header: {
                        Text(L10n.text("ui.base_branch"))
                    } footer: {
                        Text(normalizedBaseBranch.isEmpty ? L10n.text("ui.please_enter_a_non_empty_branch_name") : L10n.format("ui.the_current_branch_will_be_reviewed_for_differences", normalizedBaseBranch))
                            .foregroundStyle(normalizedBaseBranch.isEmpty ? tokens.warning : tokens.tertiaryText)
                    }
                case .commit:
                    Section {
                        TextField(L10n.text("ui.commit_sha"), text: $commitSHA)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .onSubmit(submit)
                            .accessibilityIdentifier("sessions.review.commit")
                    } header: {
                        Text(L10n.text("ui.submit"))
                    } footer: {
                        Text(normalizedCommitSHA.isEmpty ? L10n.text("ui.please_enter_a_non_empty_commit_sha") : L10n.format("ui.only_submission_value_will_be_reviewed", normalizedCommitSHA))
                            .foregroundStyle(normalizedCommitSHA.isEmpty ? tokens.warning : tokens.tertiaryText)
                    }
                }

                Section {
                    Label(L10n.text("ui.review_is_always_executed_within_the_current_session"), systemImage: "lock.shield")
                        .foregroundStyle(tokens.tertiaryText)
                }

                if let submissionError {
                    Section {
                        Label(submissionError, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(tokens.warning)
                    }
                }
            }
            .font(themeStore.uiFont(.body))
            .scrollContentBackground(.hidden)
            .background(tokens.background)
            .navigationTitle(L10n.text("ui.start_code_review"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.cancel")) { dismiss() }
                        .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: submit) {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text(L10n.text("ui.start"))
                        }
                    }
                    .disabled(isSubmitting || session.isRunning || normalizedTarget == nil)
                    .accessibilityIdentifier("sessions.review.submit")
                }
            }
        }
        .tint(tokens.primaryAction)
        .interactiveDismissDisabled(isSubmitting)
        .presentationDetents([.medium, .large])
    }

    private var normalizedBaseBranch: String {
        baseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedCommitSHA: String {
        commitSHA.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedTarget: CodexAppServerReviewTarget? {
        switch scope {
        case .uncommittedChanges:
            return .uncommittedChanges
        case .baseBranch:
            guard !normalizedBaseBranch.isEmpty else { return nil }
            return .baseBranch(normalizedBaseBranch)
        case .commit:
            guard !normalizedCommitSHA.isEmpty else { return nil }
            return .commit(sha: normalizedCommitSHA)
        }
    }

    private func submit() {
        guard !isSubmitting, !session.isRunning, let target = normalizedTarget,
              sessionStore.isSessionActionHostCurrent(hostScope) else { return }
        isSubmitting = true
        submissionError = nil
        Task {
            let didStart = await sessionStore.startReview(session, target: target, hostScope: hostScope)
            guard sessionStore.isSessionActionHostCurrent(hostScope) else { return }
            isSubmitting = false
            if didStart {
                dismiss()
            } else {
                submissionError = sessionStore.statusMessage ?? L10n.text("ui.review_failed_to_start_please_try_again_later")
                // 失败原因已在弹窗内展示，收起顶部同一条提示，关掉弹窗后不再重复出现。
                sessionStore.dismissOperationFeedback()
            }
        }
    }
}

struct SessionRenameSheet: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @Environment(\.dismiss) private var dismiss

    let session: AgentSession
    let hostScope: HostScope
    @State private var name: String
    @State private var isSaving = false
    /// 最近一次保存失败的原因。就地展示并保留输入，「保存」即重试入口（#508）。
    @State private var failure: OperationFeedback?

    init(session: AgentSession, hostScope: HostScope) {
        self.session = session
        self.hostScope = hostScope
        _name = State(initialValue: session.title)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(L10n.text("ui.enter_name"), text: $name)
                        .textInputAutocapitalization(.sentences)
                        .submitLabel(.done)
                        .onSubmit(save)
                } header: {
                    Text(L10n.text("ui.session_name"))
                } footer: {
                    if let failure {
                        OperationFailureFootnote(feedback: failure)
                    }
                }
            }
            .onChange(of: name) { _, _ in
                failure = nil
            }
            .navigationTitle(L10n.text("ui.rename_session"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.cancel")) { dismiss() }
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? L10n.text("ui.saving_6644f061") : L10n.text("ui.save"), action: save)
                        .disabled(isSaving || normalizedName.isEmpty || normalizedName == session.title)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var normalizedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save() {
        let name = normalizedName
        guard !isSaving, !name.isEmpty, sessionStore.isSessionActionHostCurrent(hostScope) else { return }
        isSaving = true
        Task {
            let outcome = await sessionStore.renameSessionOutcome(session, name: name, hostScope: hostScope)
            guard sessionStore.isSessionActionHostCurrent(hostScope) else { return }
            isSaving = false
            switch outcome {
            case .renamed:
                dismiss()
            case .cancelled:
                break
            case .failed(let failure):
                // 弹窗挡住了顶部提示：原因改在输入框下方展示，并收起被遮住的那一条，避免关闭后重复弹出。
                self.failure = failure
                sessionStore.dismissOperationFeedback(id: failure.id)
                AccessibilityNotification.Announcement(failure.message).post()
            }
        }
    }
}
