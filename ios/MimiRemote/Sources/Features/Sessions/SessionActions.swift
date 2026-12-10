import Combine
import SwiftUI
import UIKit

/// 会话行动作的值类型状态快照：由页面层从 `SessionStore` 一次性采集并传给行修饰符，
/// 避免每条会话行各自通过 `@EnvironmentObject` 订阅整个 `SessionStore` 并挂载独立 `.sheet`。
struct SessionRowActionState: Equatable {
    let session: AgentSession
    let isPinned: Bool
    let isArchived: Bool
    let isUnread: Bool
    let isArchiveMutationPending: Bool
    let canChangeReadState: Bool
    let isProtocolReadOnly: Bool
    let isObserving: Bool
    let supportsCodexThreadManagement: Bool
    let isDuplicating: Bool
    let isCreatingWorktree: Bool
    let reminder: SessionReminder?
    let claudeComputerHandoff: ClaudeComputerHandoffDetails?

    init(
        session: AgentSession,
        isPinned: Bool = false,
        isArchived: Bool = false,
        isUnread: Bool = false,
        isArchiveMutationPending: Bool = false,
        canChangeReadState: Bool = false,
        isProtocolReadOnly: Bool = false,
        isObserving: Bool = false,
        supportsCodexThreadManagement: Bool = false,
        isDuplicating: Bool = false,
        isCreatingWorktree: Bool = false,
        reminder: SessionReminder? = nil,
        claudeComputerHandoff: ClaudeComputerHandoffDetails? = nil
    ) {
        self.session = session
        self.isPinned = isPinned
        self.isArchived = isArchived
        self.isUnread = isUnread
        self.isArchiveMutationPending = isArchiveMutationPending
        self.canChangeReadState = canChangeReadState
        self.isProtocolReadOnly = isProtocolReadOnly
        self.isObserving = isObserving
        self.supportsCodexThreadManagement = supportsCodexThreadManagement
        self.isDuplicating = isDuplicating
        self.isCreatingWorktree = isCreatingWorktree
        self.reminder = reminder
        self.claudeComputerHandoff = claudeComputerHandoff
    }

    @MainActor
    init(session: AgentSession, sessionStore: SessionStore) {
        self.init(
            session: session,
            isPinned: sessionStore.isSessionPinned(session.id),
            isArchived: sessionStore.isSessionArchived(session.id),
            isUnread: sessionStore.isHistorySessionUnread(session),
            isArchiveMutationPending: sessionStore.isSessionArchiveMutationPending(session.id),
            canChangeReadState: sessionStore.canChangeHistoryReadState(session),
            isProtocolReadOnly: sessionStore.isProtocolReadOnlySession(session),
            isObserving: sessionStore.isSessionObserving(session),
            supportsCodexThreadManagement: sessionStore.supportsCodexThreadManagement(session),
            isDuplicating: sessionStore.duplicatingSessionIDs.contains(session.id),
            isCreatingWorktree: sessionStore.isCreatingWorktree,
            reminder: sessionStore.sessionReminder(for: session.id),
            claudeComputerHandoff: sessionStore.claudeComputerHandoffDetails(for: session)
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
        isUnread ? L10n.text("ui.mark_as_read") : L10n.text("ui.mark_as_unread")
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
    case takeOver(AgentSession)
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
        case let .takeOver(session):
            sessionStore.takeOverSession(session)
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

        if isUnread {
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
            if state.isObserving {
                Button {
                    onAction(.takeOver(session))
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

                Button {
                    onAction(.duplicate(session))
                } label: {
                    Label(L10n.text("ui.duplicate_session"), systemImage: "doc.on.doc")
                }
                .disabled(!state.canDuplicate)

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

/// 行级轻量动作修饰符：仅消费页面传入的值类型快照与共享回调，
/// 彻底移除每行的 `@EnvironmentObject sessionStore` 订阅与独立 `.sheet`。
struct SessionRowSharedActionsModifier: ViewModifier {
    let state: SessionRowActionState
    let hostScope: HostScope
    let onAction: (SessionRowAction) -> Void

    func body(content: Content) -> some View {
        content
            .contextMenu {
                SessionActionMenuBody(state: state, hostScope: hostScope, onAction: onAction)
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
    let onAction: (SessionRowAction) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if horizontalSizeClass == .compact {
            content
                // LTR 下从左向右滑动揭示 leading；显式禁止 full swipe，避免误提交状态。
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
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
                // LTR 下从右向左滑动揭示 trailing；永久删除、停止和取消不进入滑动入口。
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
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
        } else {
            content
        }
    }
}

private struct SessionRowSwipeActionsModifier: ViewModifier {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    let session: AgentSession

    func body(content: Content) -> some View {
        let state = SessionRowActionState(session: session, sessionStore: sessionStore)
        let tokens = themeStore.tokens(for: colorScheme)

        content.modifier(
            SessionRowSharedSwipeActionsModifier(state: state, tokens: tokens) { action in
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
        onAction: @escaping (SessionRowAction) -> Void
    ) -> some View {
        modifier(SessionRowSharedSwipeActionsModifier(state: state, tokens: tokens, onAction: onAction))
    }

    func sessionRowSwipeActions(_ session: AgentSession) -> some View {
        modifier(SessionRowSwipeActionsModifier(session: session))
    }
}
