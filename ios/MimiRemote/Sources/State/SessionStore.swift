import Combine
import Foundation
import Network
import UserNotifications

struct MissingRunningSessionState: Equatable {
    let projectID: String
    var consecutiveRefreshMisses: Int
}

struct FileUploadCompletionEvent: Equatable {
    let id = UUID()
    let attachment: UploadedFileAttachment
    let targetScope: ComposerDraftScopeKey
}

struct SessionArchivePreferenceState: Equatable {
    let isPinned: Bool
    let isArchived: Bool
}

struct SessionArchiveMutation: Equatable {
    let token: UInt64
    let hostScope: HostScope
    let before: SessionArchivePreferenceState
    let target: SessionArchivePreferenceState
}

struct AppServerModelRefreshLease: Equatable {
    let id = UUID()
    let hostScope: HostScope
}

struct TurnCompletionReconciliationJob {
    let generation: UInt64
    let expectedTurnID: TurnID
    let task: Task<Void, Never>
}

/// `applyEventReducerOutput` 内部的会话工作副本。
///
/// 一个 runtime event 可能同时更新 status、active turn、审批卡和列表预览。
/// 这些更新必须按既有分组顺序彼此可见，但不能让每一步都触发整套索引/排序。
/// 这里只复制会话数组；lookup 仍由 Store 增量维护，避免 batch 与 Store 同时持有
/// Dictionary 导致每个 staged mutation 都触发整表 CoW。
final class EventReducerSessionMutationBatch {
    var sessions: [AgentSession]
    var confirmedPreviewIDs: Set<SessionID> = []

    init(sessions: [AgentSession]) {
        self.sessions = sessions
    }

    func replace(at index: Int, with session: AgentSession) -> Bool {
        guard sessions.indices.contains(index), sessions[index] != session else {
            return false
        }
        sessions[index] = session
        return true
    }

    func insert(_ session: AgentSession) {
        // 与 SessionStore.upsert 保持一致：新会话放在数组头部。
        sessions.insert(session, at: 0)
    }
}

@MainActor
final class SessionStore: ObservableObject {
    @Published var projects: [AgentProject] = [] {
        didSet {
            rebuildProjectIndex()
        }
    }
    @Published var recentWorkspaces: [AgentWorkspace] = [] {
        didSet {
            rebuildWorkspaceIndex()
        }
    }
    @Published var sidebarProjects: [AgentProject] = [] {
        didSet {
            rebuildProjectSessionListSnapshots()
        }
    }
    // 某个工作区的目录被删除、或 Mac 端 scan_roots 改动后掉出 allowlist 时记入这里：
    // 侧栏单独标记该行不可用，避免把“某个 recent 失效”冒泡成整页的全局错误。
    @Published var unavailableWorkspaceIDs: Set<String> = []
    @Published var sessions: [AgentSession] = [] {
        didSet {
            rebuildSessionIndexes()
            reconcilePendingTurnInterrupts()
            synchronizeCarStatusSnapshot()
        }
    }
    @Published var remoteSessionSearchResults: [AgentSession] = [] {
        didSet {
            rebuildProjectSessionListSnapshots()
            synchronizeCarStatusSnapshot()
        }
    }
    @Published var sessionSearchNextCursor: String?
    @Published var sessionSearchHasMore = false
    /// #451：当前主机 Claude channel 是否声明 thread/takeover，按主机缓存；nil 表示尚未探测。
    @Published var claudeTakeoverSupport: ClaudeTakeoverSupport?
    @Published var claudeTakeoverInFlightSessionID: SessionID?
    /// 接管被 bridge 明确拒绝（不可重试）后，对同一持有方不再提供按钮，避免反复结束重启的进程。
    @Published var claudeTakeoverFailures: [SessionID: ClaudeTakeoverFailureNotice] = [:]
    // 首屏搜索覆盖 300ms 防抖和实际请求；与分页 loading 分离，避免“继续搜索”误占空态。
    @Published var isSearchingRemoteSessionResults = false
    @Published var isLoadingMoreSessionSearchResults = false
    @Published var remoteSessionSearchNotice: String?
    @Published var pinnedSessionIDs: Set<SessionID> = []
    @Published var archivedSessionIDs: Set<SessionID> = []
    /// UI 只通过 `isSessionArchiveMutationPending` 查询当前 Profile；这里保留完整作用域，
    /// 避免两台 Mac 上碰巧相同的 Session ID 互相禁用操作。
    @Published private(set) var pendingSessionArchiveMutationKeys: Set<ScopedSessionID> = []
    @Published private(set) var unreadHistorySessionIDs: Set<SessionID> = []
    /// 真实观察到 running → terminal 的本地时间，独立于已读水位，供侧边栏展示短时完成结果。
    @Published private(set) var historyCompletionObservedAtBySessionID: [SessionID: Date] = [:]
    @Published var sessionWorkspaceIDs: Set<String>? = nil
    @Published var sessionRemindersByID: [SessionID: SessionReminder] = [:]
    @Published var selectedProjectID: String?
    // 与回执的本机请求时间同一时钟。预留导航意图不会结束当前停留。
    var sessionVisitStartedAt = DispatchTime.now().uptimeNanoseconds
    @Published var selectedSessionID: String? {
        didSet {
            if selectedSessionID != oldValue {
                sessionVisitStartedAt = DispatchTime.now().uptimeNanoseconds
                if appLifecycleSuspendedSessionID == oldValue { appLifecycleSuspendedSessionID = nil }
                if networkSuspendedSessionID == oldValue { networkSuspendedSessionID = nil }
                if let oldValue { clearResumingTurnWait(for: oldValue) }
                if let oldValue, sessionsByID[oldValue]?.isUnavailableSessionPreview == true {
                    sessions.removeAll { $0.id == oldValue }
                }
                invalidateNativePromptSuggestion()
            }
        }
    }
    /// 路由只监听明确的导航提交，不再把后台数据更新等同于“打开会话”。
    @Published var lastSelectionCommit: SessionSelectionCommit?
    @Published var sessionSearchQuery = "" {
        didSet {
            guard oldValue != sessionSearchQuery else {
                return
            }
            rebuildProjectSessionListSnapshots()
            scheduleRemoteSessionSearch()
        }
    }
    @Published var expandedProjectIDs: Set<String> = []
    @Published var showingAllSessionProjectIDs: Set<String> = []
    @Published var isLoading = false
    var connectionFirstLoadLoadingID: UUID?
    // 加载完成只属于当前主机代次，切换主机后不能沿用旧目录的空态判断。
    @Published var loadedWorkspaceCatalogScope: HostScope?
    @Published var webSocketStatus: WebSocketStatus = .disconnected {
        didSet {
            if webSocketStatus != .connected { invalidateNativePromptSuggestion() }
        }
    }
    @Published var connectionTermination: ConnectionTerminationStatus? {
        didSet {
            guard oldValue != connectionTermination else { return }
            synchronizeCarStatusSnapshot()
        }
    }
    @Published var networkReachabilityStatus: NetworkReachabilityStatus = .unknown {
        didSet {
            guard oldValue != networkReachabilityStatus else { return }
            synchronizeCarStatusSnapshot()
        }
    }
    /// 最近一次真正收到当前 Host API 成功响应的时间。仅有 iPad 网络路径并不能证明
    /// 目标 Mac、Tailscale 或 agentd 可达，因此 Widget 的在线判断必须同时依赖这份证据。
    var carStatusLastSuccessfulHostObservationAt: Date?
    @Published var statusMessage: String?
    /// `statusMessage` 的可见呈现，见 `SessionStoreOperationFeedback.swift`（#508）。
    @Published var operationFeedback: OperationFeedback?
    @Published var errorMessage: String?
    /// 记录每次有效错误写入，即使文案和分类完全相同也要让旧请求失去清除权。
    var errorMessageRevision: UInt64 = 0
    /// `errorMessage` 的用户文案与技术详情；界面只读这一份，原始描述留给逻辑判断与诊断。
    @Published var errorPresentation: UserFacingError?
    /// `errorMessage` 当前这条的来源，由 `setErrorMessage` 维护。预热窗口只压探测失败，
    /// 用户主动操作的失败任何时候都要照常展示。
    @Published var errorMessageOrigin: SessionErrorOrigin = .userAction
    @Published var isRefreshingSelectedSession = false
    @Published var threadGoalOperationSessions: [UUID: SessionID] = [:]
    // nil 对应尚未选择会话的目标草稿。
    @Published var threadGoalErrorsBySessionID: [SessionID?: String] = [:]
    @Published var appServerModelOptions: [CodexAppServerModelOption] = []
    @Published var appServerPermissionProfiles: [CodexAppServerPermissionProfileSummary] = []
    @Published var activePermissionProfileBySessionID: [SessionID: CodexAppServerActivePermissionProfile] = [:]
    @Published private(set) var activeCollaborationModeBySessionID: [
        SessionID: CodexAppServerTurnOptions.CollaborationMode
    ] = [:]
    @Published var isRefreshingPermissionProfiles = false
    /// 能力探测完成前先给已有会话提供 Codex 展示兜底。创建入口另核对实际观测。
    @Published var availableRuntimeProviders: Set<String> = ["codex"]
    @Published var runtimeAvailabilityUpdateCount: UInt64 = 0
    var runtimeCapabilityProbeHistory = RuntimeCapabilityProbeHistory()
    var nativeHarnessAvailabilityObservation: (hostScope: HostScope, observedAt: Date)?
    var interruptedNativeHarnessProbeScope: HostScope?
    var nativeHarnessRecovery: (id: UUID, task: Task<Void, Never>)?
    @Published var runtimeChannelDiagnosticsByProvider: [String: RuntimeChannelDiagnostic] = [:]
    var isCodexRuntimeChannelAvailable: Bool { availableRuntimeProviders.contains("codex") }
    var isClaudeRuntimeChannelAvailable: Bool { availableRuntimeProviders.contains("claude") }
    var isAgyRuntimeChannelAvailable: Bool { availableRuntimeProviders.contains("agy") }

    /// 解析当前工作区应呈现的不可用通道诊断（B14/B11/B13）：优先返回选中 Runtime 的诊断；
    /// 若主机所有通道均不可用，则展示已配置但异常的通道（如版本过旧或未登录的 Antigravity）。
    func workspaceRuntimeNotice(for selectedRuntime: WorkspaceSessionRuntimeChoice) -> RuntimeChannelDiagnostic? {
        if let direct = runtimeChannelDiagnosticsByProvider[selectedRuntime.runtimeProvider] {
            return direct
        }
        if availableRuntimeProviders.isEmpty {
            return runtimeChannelDiagnosticsByProvider["agy"]
                ?? runtimeChannelDiagnosticsByProvider.values.first
        }
        return nil
    }
    /// 通道声明了 thread/goal/* 的 Runtime，与可用性一起刷新；目标入口只对这些 Runtime 展示（#791）。
    @Published var threadGoalRuntimeProviders: Set<String> = ["codex"]
    /// 通道声明支持沿用已有会话权限（preserve_thread_permissions）的 Runtime（#1177）。
    @Published var preserveThreadPermissionRuntimeProviders: Set<String> = ["codex", "agy"]
    /// 通道声明了 turn/steer 的 Runtime，与可用性一起刷新；引导入口只对这些 Runtime 开放（#1172）。
    @Published var turnSteerRuntimeProviders: Set<String> = ["codex", "claude"]
    @Published var agyDuplicateAvailable = false
    @Published var accountRateLimitsByRuntime: [String: RateLimitSummary] = [:]
    /// 账号维度的累计用量。与活动历史分开保存：服务端可以给出 lifetime 却不给日粒度历史。
    @Published var accountTokenUsage: AccountTokenUsageSnapshot?
    @Published var accountTokenActivity: AccountTokenActivityState = .idle
    /// 只表示活动请求本身在飞。不能把配额刷新并进来，否则配额一刷新就会把
    /// 活动的失败态和空态一起伪装成“正在加载”。
    @Published var isRefreshingAccountTokenActivity = false
    // 使用量刷新跨设置页、个人页和侧栏共享，由 Store 按 runtime 去重。
    // 视图只观察自己的 provider，避免 Claude loading 禁用其他按钮，也避免
    // 页面关闭后由未结构化 Task 回写已销毁的局部 @State。
    @Published var refreshingUsageRuntimeProviders: Set<String> = []
    @Published var appServerModelRefreshLease: AppServerModelRefreshLease?
    var isRefreshingAppServerModels: Bool { appServerModelRefreshLease?.hostScope == appStore.activeHostScope }
    @Published var capabilityList: CapabilityListResponse?
    @Published var isRefreshingCapabilities = false
    @Published var capabilityErrorMessage: String?
    var capabilityListOrigin: CapabilityListOrigin?
    var capabilityRefreshRequest: CapabilityRefreshRequest?
    @Published var claudeSkillCatalogs: [ConversationSkillCatalogKey: ConversationSkillCatalog] = [:]
    /// Claude 会话 `/` 菜单的命令目录，按主机、工作区与执行边界分开缓存（#765）。
    @Published var claudeSlashCommandCatalogs: [ClaudeSlashCommandCatalogKey: ClaudeSlashCommandCatalogState] = [:]
    @Published var isCreatingWorktree = false
    @Published var duplicatingSessionIDs: Set<SessionID> = []
    @Published var worktreeBranchesByPath: [String: WorktreeBranchListResponse] = [:]
    @Published var worktreeBranchErrorByPath: [String: String] = [:]
    @Published var isRefreshingWorktreeBranches = false
    @Published var managedWorktrees: [WorktreeListItem] = []
    @Published var isRefreshingWorktrees = false
    @Published var isDeletingWorktree = false
    @Published var isPruningWorktrees = false
    @Published var worktreeErrorMessage: String?
    @Published var commandActionsByPath: [String: [AgentCommandAction]] = [:]
    @Published var commandActionErrorByPath: [String: String] = [:]
    @Published var commandActionResultByPath: [String: CommandActionRunResponse] = [:]
    @Published var commandActionHistoryByPath: [String: [CommandActionRunResponse]] = [:]
    @Published var isRefreshingCommandActions = false
    @Published var queuedCommandActionIDsByPath: [String: [String]] = [:]
    @Published var runningCommandActionPath: String?
    @Published var runningCommandActionID: String?
    @Published var pendingSubagentDecisions: [UUID: SessionID] = [:]
    @Published var pendingApprovalDecisionIDsBySessionID: [SessionID: Set<String>] = [:]
    @Published var pendingUserInputResponseIDsBySessionID: [SessionID: Set<String>] = [:]
    var pendingUserInputRequestsBySessionID: [SessionID: [String: AgentUserInputRequest]] = [:]
    @Published var foregroundActivityBySessionID: [SessionID: SessionForegroundActivity] = [:]
    @Published var runtimeActivityBySessionID: [SessionID: RuntimeActivitySnapshot] = [:]
    @Published var turnOutputTokensBySessionID: [SessionID: TurnOutputTokenCounter] = [:]
    @Published var contextWindowUsageBySessionID: [SessionID: ContextWindowUsage] = [:]
    @Published var dismissedContextWindowNoticeSessionIDs: Set<SessionID> = []
    @Published var sessionControlStateByID: [SessionID: SessionControlState] = [:]
    @Published var desktopRecovery: DesktopRecoveryBatch?
    @Published var desktopHandoffInFlight: HostSessionLease?
    @Published var desktopQueues: [HostSessionLease: DesktopQueueState] = [:]
    @Published var desktopOrigins: [HostSessionLease: SessionID] = [:]
    var desktopProgressCheckIDs: [HostSessionLease: UUID] = [:]
    /// 仅在用户主动触发 writer 重试（`retrySelectedSessionWriterAccess`）期间非空，
    /// 避免被动打开或后台状态变化把已可用的电脑队列输入框盖成「正在连接…」。
    @Published var writerConflictRetryLease: HostSessionLease?
    /// 记录当前 HostScope 已验证支持桌面队列的宿主能力，减少同一台 Mac 上打开其他锁定会话时的重复探测。
    var desktopQueueVerifiedHostScopes: Set<HostScope> = []
    /// 仅记录 App Server 明确返回的单 writer 冲突。不能从 thread/list 的 idle/notLoaded
    /// 推断写权限，否则只读打开历史也会被误判为可写或被另一端占用。
    @Published var activeWriterConflictLeases: Set<HostSessionLease> = []
    @Published var queuedRunningTurnsBySessionID: [SessionID: [QueuedTurnEntry]] = [:]
    /// 同一 Session 可连续提交多次权限变更；必须按提交顺序逐条等待精确 turn/started。
    @Published var pendingPermissionTurnBoundariesBySessionID: [SessionID: [PendingPermissionTurnBoundary]] = [:]
    /// 明确拒绝的消息离开队列后，仍持久化重试所需的 fresh-turn 权限快照。
    @Published var permissionTurnRetryRequirementsByClientMessageID: [ClientMessageID: PendingPermissionTurnBoundary] = [:]
    /// 用于让当前 Composer 收到“哪个已提交快照真正开始”的通知；非当前会话仍先更新 cache。
    @Published var latestSatisfiedPermissionTurnBoundary: PendingPermissionTurnBoundary?
    @Published var queuedTurnStorageErrorMessage: String?
    /// 只驱动主机选择器和写操作禁用态，不承载探活结果，避免状态圆点刷新整棵工作台。
    @Published private(set) var connectionSwitchTargetProfileID: String?
    @Published var hostSwitchNotice: HostSwitchNotice?
    /// 外部配对链接在首次配对页上的进度，只由 `openPairingLink` 发布、首次配对页消费（#728）。
    @Published var pairingLinkAttempt: PairingLinkAttempt = .idle
    var lastPairingLinkRoute: ConnectionProfileRoute?
    var lastPairingOnboardingError: MappedPairingError?
    var lastReportedPairingLinkFailure: String?
    var activePairingLinkAttempt: PairingLinkAttemptOwnership? {
        didSet { appStore.deferHostMetadataDuringPairing(activePairingLinkAttempt != nil) }
    }
    var externalPairingPreparationGeneration: Int?
    @Published private(set) var latestFileUploadCompletion: FileUploadCompletionEvent?
    /// 首次连接这台电脑的预热窗口。冷启动的隧道建立、agentd 网关上游就绪都允许失败重试，
    /// 窗口内的失败是过程而不是结论，界面必须给出连接过渡而不是错误态。
    /// 只由 `SessionStoreConnectionWarmUp` 的 begin/end 维护，别处不要直接写。
    @Published var isConnectionWarmUpActive = false
    var liveConnectionWarmUpTokens: Set<Int> = []
    var nextConnectionWarmUpToken = 0
    /// 磁盘缓存冷启动回放中的会话 ID 集合；联机列表返回后按工作区×运行时逐一清除。
    @Published private(set) var cachedPreviewSessionIDs: Set<SessionID> = []
    private(set) var cachedPreviewRevision: UInt64 = 0
    /// 当前展示的本地磁盘会话索引快照捕获时间。
    @Published private(set) var cachedSessionIndexCapturedAt: Date?
    var cachedSessionIndexProfileID: String?
    var sessionIndexPreviewOrigin = UUID()
    var sessionIndexConfirmedAtByID: [SessionID: Date] = [:]
    // 只记录本轮磁盘预览失效的 ID。离开详情后旧订阅仍会排空，不能靠当前可见行判断。
    var invalidatedSessionPreviewIDs: Set<SessionID> = []
    var previewRecoverySearchReads: [SessionID: SessionListRead] = [:]
    var queuedPreviewRecoveryIDs: Set<SessionID> = []
    // 仅供暖快照重用磁盘行已确认的目录别名，不能作为目录查询结果或新的路由授权。
    var sessionIndexWarmAliases: [SessionID: (scope: WorkspaceDirectorySessionScopeKey, dir: String)] = [:]
    var sessionIndexNextCursorByScope: [WorkspaceDirectorySessionScopeKey: String] = [:]
    var hasObservedLiveSessionIndexForActiveScope = false
    var activeSessionIndexInvalidationGeneration: UInt64 = 0
    var sessionIndexDiskCachePersistTask: Task<Void, Never>?
    var appStoreConnectionTerminationCancellable: AnyCancellable?

    func setCachedPreviewSessionIDs(_ value: Set<SessionID>) {
        guard cachedPreviewSessionIDs != value else {
            return
        }
        cachedPreviewSessionIDs = value
        cachedPreviewRevision &+= 1
    }

    func setCachedSessionIndexCapturedAt(_ value: Date?) {
        guard cachedSessionIndexCapturedAt != value else {
            return
        }
        cachedSessionIndexCapturedAt = value
    }

    func setConnectionSwitchTargetProfileID(_ profileID: String?) {
        guard connectionSwitchTargetProfileID != profileID else {
            return
        }
        connectionSwitchTargetProfileID = profileID
    }

    func setUnreadHistorySessionIDs(_ value: Set<SessionID>) {
        guard unreadHistorySessionIDs != value else {
            return
        }
        unreadHistorySessionIDs = value
    }

    func setHistoryCompletionObservedAtBySessionID(_ value: [SessionID: Date]) {
        guard historyCompletionObservedAtBySessionID != value else {
            return
        }
        historyCompletionObservedAtBySessionID = value
    }

    func insertPendingSessionArchiveMutationKey(_ key: ScopedSessionID) {
        pendingSessionArchiveMutationKeys.insert(key)
    }

    func removePendingSessionArchiveMutationKey(_ key: ScopedSessionID) {
        pendingSessionArchiveMutationKeys.remove(key)
    }

    weak var pushRegistrationStore: LockScreenApprovalStore?
    let appStore: AppStore
    let workspaceGitStore: WorkspaceGitStore
    let tailcatExperimentController: TailcatExperimentController?
    @Published var isActivatingMimiRelay = false
    @Published var isSwitchingToFreeRelay = false
    @Published var mimiRelayNotice: String?
    @Published var mimiRelaySetupProfileID: String?
    var mimiRelay = MimiRelayRuntime()
    let conversationStore: ConversationStore
    let logStore: LogStore
    let contextStore: SessionContextStore
    /// 派生会话分组的展开状态；单独发布，切换时不触发整个 SessionStore 重算。
    let sessionHierarchyExpansion = SessionHierarchyExpansionStore()
    let eventReducer: EventReducer
    let recentWorkspaceStore: RecentWorkspaceStore
    let workspaceAppearanceStore: WorkspaceAppearanceStore
    let sessionListPreferenceStore: SessionListPreferenceStore
    let sessionHistoryReadStateStore: SessionHistoryReadStateStore
    let sessionControlStateStore: SessionControlStateStore
    let sessionReminderStore: SessionReminderStore
    let sessionReminderScheduler: any SessionReminderScheduling
    let sessionReminderNow: () -> Date
    let carStatusSnapshotCoordinator: CarStatusSnapshotCoordinator
    let runtimeCompletionNotificationsEnabled: Bool
    let historySavingsNoticeStore: HistorySavingsNoticeStore
    let queuedTurnStore: any QueuedTurnPersisting
    let terminalStreamStore = TerminalStreamStore()
    let hostWarmSnapshotCache = HostWarmSnapshotCache()
    let sessionIndexDiskCache: SessionIndexDiskCache
    let sessionIndexDiskCacheDebounceNanoseconds: UInt64
    let sessionIndexDiskCacheSleep: (UInt64) async throws -> Void
    // 文件上传任务跨 ComposerView 重建持续存在，避免旋转、Split View 或切会话时丢失进度。
    let fileUploadStore: FileUploadStore
    let photoPreparations = ComposerPhotoPreparations()
    // 草稿跟随 SessionStore 生命周期，避免窗口 resize 或详情页重建时随 ComposerView 的 @State 一起丢失。
    // 不使用 @Published，防止每次键入都触发整个工作台刷新。
    var composerDraftCache = ComposerDraftCache()
    // 模型与推理强度按会话保留，但只存在当前连接的内存生命周期内。
    // 与内容草稿分开后，空输入或发送成功也不会误删模型偏好。
    var composerModelSelectionCache = ComposerModelSelectionCache()
    // 权限选择按会话保留；未显式选择的既有 Thread 使用“沿用服务端当前设置”。
    var composerPermissionSelectionCache = ComposerPermissionSelectionCache()
    // 外部追加草稿后通知 Composer。用订阅而不是 @Published：被遮住的输入框也能收到，且不刷新整个工作台。
    let composerDraftAppends = PassthroughSubject<ComposerDraftAppendEvent, Never>()
    let composerQuotePreflights = PassthroughSubject<ComposerQuotePreflight, Never>()
    var unobservedQuote: HostSessionLease?
    let memberQuestionPresentations = PassthroughSubject<String, Never>()
    @Published var nativePromptSuggestionState = NativePromptSuggestionState()
    /// 服务端通过当前授权连接下发的无密级 A2UI 描述符（仅内存，切换主机/断线即清空）。
    @Published var a2uiDescriptorsByItem: [A2UIArtifactItemKey: [A2UIArtifactDescriptor]] = [:]
    var a2uiDescriptorOrderByRuntime: [String: [A2UIArtifactItemKey]] = [:]
    @Published var a2uiRevocationVersion: UInt64 = 0
    @Published var lastRevokedA2UITurn: A2UIRevokedTurnEvent?
    var a2uiGrantRefreshVersion: UInt64 = 0
    let a2uiGrantRefreshes = PassthroughSubject<A2UIGrantRefreshEvent, Never>()

    func storeCompletedFileUpload(_ attachment: UploadedFileAttachment, for scope: ComposerDraftScopeKey) {
        guard scope != .none else {
            return
        }
        var snapshot = composerDraftCache.snapshot(for: scope)
        guard !snapshot.attachments.contains(where: { $0.id == "uploadedFile:\(attachment.uploadID)" }) else {
            return
        }
        snapshot.attachments.append(.uploadedFile(attachment))
        composerDraftCache.save(snapshot, for: scope)
        latestFileUploadCompletion = FileUploadCompletionEvent(
            attachment: attachment,
            targetScope: scope
        )
    }

    func clearFileUploadsForConnectionChange() {
        fileUploadStore.cancelAll()
        photoPreparations.cancelAll()
        latestFileUploadCompletion = nil
        clearAllA2UIArtifacts()
    }

    // Goal / Plan 选择同样需要跨横竖屏 View 重建，但不应持久化到下次启动。
    // 保持非 @Published，ComposerView 自己维持当前可见状态，避免放大刷新范围。
    var composerSendModeCache = ComposerSendModeCache()
    var composerDeliverySelectionCache = ComposerDeliverySelectionCache()
    // 旧 ComposerView 的异步提交不能在页面重建后改写新输入区的临时选择。
    var activeComposerInstanceID: UUID?
    @Published var latestCompletedComposerModeReset: ComposerModeResetEvent?
    @Published var latestCompletedComposerDeliveryReset: ComposerDeliveryResetEvent?
    // 补充信息可能包含 isSecret 答案，只在 SessionStore 生命周期内暂存，绝不落盘。
    // 这样既能跨横竖屏导致的 ComposerView 重建恢复，又不会扩大敏感数据存储范围。
    var pendingUserInputFormStateCache = PendingUserInputFormState()
    let clientFactory: () throws -> any SessionStoreAPIClient
    let usesInjectedSessionClients: Bool
    var fileImageCopies = FileImageCopyIndex()
    let workspaceHostClientFactory: () throws -> any WorkspaceHostAPIClient
    let webSocketFactory: () -> any SessionWebSocketClient
    let sessionWebSocketFactory: ((AgentSession) -> any SessionWebSocketClient)?
    let webSocketReconnectDelayNanoseconds: (Int) -> UInt64
    let webSocketReconnectSleep: (UInt64) async throws -> Void
    let networkPathStatusSource: any NetworkPathStatusSource
    let networkPathChangeDebounceNanoseconds: UInt64
    let networkPathChangeSleep: (UInt64) async throws -> Void
    let sessionListNow: () -> Date
    let sessionListSleep: (UInt64) async -> Void
    let sessionSearchDebounceNanoseconds: UInt64
    let sessionSearchSleep: (UInt64) async throws -> Void
    var webSocket: (any SessionWebSocketClient)?
    var connectedSessionID: String?
    var connectedHostScope: HostScope?
    // Socket 退役后仍保留故障所属会话，防止把另一会话的连接结果用于当前页面。
    var webSocketStatusLease: HostSessionLease?
    /// 硬性拒绝只暂停对应电脑与会话的自动连接，用户重试仍可重新验证。
    var rejectedSessionConnectionLeases: Set<HostSessionLease> = []
    var connectedCredentialFingerprint: String?
    // iPad 同时保留父会话与一个子会话阅读区；子会话使用独立只读订阅，
    // 不复用 selectedSession 的前台 socket，避免切换右栏时断开父会话。
    var relatedSessionSocket: (any SessionWebSocketClient)?
    var relatedSessionSocketID: SessionID?
    var relatedSessionSocketGeneration = 0
    let notificationNavigation = NotificationNavigationOwnership()
    // 预览撤掉后仍可能停在旧回复。只有本次选择实际看到末尾，才恢复本机的选中即读。
    var deferredNotificationRead: (lease: SessionSelectionLease, replyID: MessageID?)?
    var sessionCreationLoadingLease: SessionSelectionLease?
    // 首发从模型准备开始占用草稿。切页会释放页面 loading，草稿锁则一直保留到请求结束。
    @Published var submittingLocalDrafts: Set<HostSessionLease> = []
    // 行内按钮和长按菜单共用。模型准备期间消息仍是失败态，按原气泡隔离并发点击。
    var retryingUserMessageIDs: Set<UUID> = []
    var selectionGeneration: UInt64 = 0 {
        didSet {
            clearSessionCreationLoading()
            preparedRecoverySocket = nil
        }
    }
    @Published var asyncQuestionSubmissions: Set<AsyncQuestionSubmissionKey> = []
    var idleHistoryAlignmentTask: Task<Void, Never>?
    var idleHistoryAlignmentPending = false
    @Published var pendingCodexTakeover: (selection: SessionSelectionLease, turnID: TurnID?)?
    var webSocketConnectionGeneration = 0 {
        didSet {
            pendingCodexTakeover = nil
            idleHistoryAlignmentTask?.cancel()
            idleHistoryAlignmentTask = nil
            idleHistoryAlignmentPending = false
            preparedRecoverySocket = nil
            if openingTimeline != nil { openingTimeline = nil }
        }
    }
    /// 单调递增的重连租约。attempt 会在 reset 后从 1 重新开始，不能单独作为异步任务身份。
    var webSocketReconnectGeneration: UInt64 = 0
    var webSocketReconnectTask: Task<Void, Never>?
    var webSocketReconnectAttemptBySessionID: [SessionID: Int] = [:]
    var lastAppliedNetworkPathSequence: UInt64 = 0
    var lastNetworkPathSignature: NetworkPathSignature?
    var networkPathGeneration = 0
    /// 前台/网络恢复各自推进一次代次；同一代次对当前会话只做一次强制历史对账。
    var recoveryHistoryGeneration: UInt64 = 0 {
        didSet { preparedRecoverySocket = nil }
    }
    var preparedRecoverySocket: (sessionID: SessionID, socket: any HistoryRecoverySocket)?
    var reconciledRecoveryGenerationBySessionID: [SessionID: UInt64] = [:]
    var recoveryHistorySucceededBySessionID: [SessionID: Bool] = [:]
    @Published var networkSuspendedSessionID: SessionID?
    var networkRecoveryTask: Task<Void, Never>?
    @Published var appLifecycleSuspendedSessionID: SessionID?
    @Published var isAppInBackground = false
    /// 系统相机外链唤起时可能早于 `resumeFromForeground()` 抵达；按 ID 挂起直到前台恢复完成。
    var foregroundResumeWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    // 评分邀请（#842）只在 App 进程里装配；测试和预览中的 Store 保持 nil，不产生任何请求。
    var appReviewPrompt: AppReviewPromptCoordinator?
    // 旧 agentd 不接受 Codex 无 cwd thread/list 时，本 Host 生命周期只探测一次；
    // 这只缓存 Codex 的能力，不得关闭 Claude / Harness 各自的全局目录。
    var controlledGlobalDiscoveryUnavailable = false
    // 记录当前 Host 经 agentd 受控全局发现授权过的 Thread。精确 cwd 的工作区刷新
    // 不会返回外部 Worktree，必须保留这些 ID；完整全局遍历确认消失后再收缩集合。
    // 这组 ID 也参与根侧栏的派生会话补充投影；授权集合变化必须通知 SwiftUI，
    // 否则全局页只更新既有 Session 时，外部 Worktree 会等到下一次刷新才出现。
    @Published var controlledGlobalSessionIDs: Set<SessionID> = [] {
        didSet {
            guard oldValue != controlledGlobalSessionIDs else { return }
            // 项目预览是缓存快照；即使 Session 本身早已由精确 cwd 加载，
            // 新确认的受控全局身份也必须立即更新派生会话补充行。
            rebuildProjectSessionListSnapshots()
        }
    }
    /// 记录按工作区真实目录查询到的会话 ID。默认列表只用这份证据接纳全局发现结果。
    @Published var workspaceDirectorySessionIDsByKey: [WorkspaceDirectorySessionScopeKey: Set<SessionID>] = [:] {
        didSet {
            if workspaceDirectorySessionIDsByKey.isEmpty && !sessionLibraryDirectoryResets.isEmpty {
                sessionLibraryDirectoryResets = [:]
            }
        }
    }
    /// 全库或前台刷新用权威首屏覆盖目录时更换。弱索引补充与分页器自身的请求不重启目录任务。
    @Published var sessionLibraryDirectoryResets: [WorkspaceDirectorySessionScopeKey: DirectoryPageReset] = [:]
    /// 本设备在某个工作区里创建成功的会话 ID。目录页用 `replacing` 整页覆盖时必须并回它们：
    /// 创建时可能有一页更早发出的首屏还在路上，它落地时会把刚登记的新会话冲掉。
    var workspaceCreatedSessionIDsByKey: [WorkspaceDirectorySessionScopeKey: Set<SessionID>] = [:]
    /// 原生目录协调器。只在通道可用后按需创建；它负责时序（代次、single-flight、
    /// 失败保留旧页、前台 5 秒兜底），**不**持有会话集合——目录事实仍由
    /// `session/list` 对账后经既有归并写进 `sessions`。
    var nativeHarnessDirectory: HarnessSessionDirectory?
    var isNativeHarnessDirectoryListVisible = false
    var isNativeHarnessDirectoryForeground = false
    var connectionChangeGeneration = 0
    @Published var inFlightConnectionChangeGeneration: Int?
    var connectionSwitchTargetGeneration: Int?
    var connectionSwitchSupersession = ConnectionSwitchSupersession()
    var preparedConnectionTask: Task<PreparedConnectionSettings, Error>?
    var lastSeenEventSeqBySessionID: [SessionID: EventSequence] = [:]
    var historySnapshotSeqBySessionID: [SessionID: EventSequence] = [:]
    var historyReplayBoundaryBySessionID: [SessionID: HistoryReplayBoundary] = [:]
    struct PendingTurnInterrupt {
        let turnID: TurnID
        let timeout: Task<Void, Never>
    }
    @Published var pendingTurnInterrupts: [HostSessionLease: PendingTurnInterrupt] = [:]
    var interruptConfirmationTimeout: Duration = .seconds(20)
    var runtimeEventFlushTasks: [HostSessionLease: ScheduledRuntimeEventFlush] = [:]
    var resumingTurnSelection: SessionSelectionLease?
    /// 记录每个会话当前一次恢复/重开等待的起始时间，供尾部状态行在超过防闪宽限期后如实切换提示。
    @Published var resumingTurnStartedAtBySessionID: [SessionID: Date] = [:]
    /// 记录最近一次完整历史首屏明确观察到仍为 `.inProgress` 的最新 turn ID，避免重复点读。
    var historyConfirmedInProgressTurnIDBySessionID: [SessionID: TurnID] = [:]
    @Published var openingTimeline: ConversationTimelineFrame?
    // flush 跨 await 时 MainActor 可以重入；单独记录真正持有消费权的 lease，避免后续批次并发落地。
    var runtimeEventDrainingLeases: Set<HostSessionLease> = []
    var foregroundActivityClearTasks: [SessionID: Task<Void, Never>] = [:]
#if DEBUG
    var didApplyDebugWorkbenchUISeed = false
#endif
    var deliveredRuntimeNotificationIDs: Set<String> = []
    var locallyCompletedSessionIDs: Set<SessionID> = []
    /// 本地完成的凭据：只让落后的 running 快照让路，不挡住电脑端随后开始的新一轮（#805）。
    var locallyCompletedSessionMarks: [SessionID: SessionLocalCompletionMark] = [:]
    var locallyCompletedGoalThreadIDs: Set<SessionID> = []
    #if DEBUG
    var historyReadSyncCountForTesting = 0
    #endif
    let desktopStatusRows = DesktopStatusRows()
    var codexSessionSync = CodexSessionSync()
    var historyReadStateBySessionID: [SessionID: SessionHistoryReadState] = [:]
    var sessionArchiveMutationToken: UInt64 = 0
    var sessionArchiveMutationsByKey: [ScopedSessionID: SessionArchiveMutation] = [:]
    var listProjectionBySessionID: [SessionID: SessionListProjection] = [:]
    var piIndexObservedAtBySessionID: [SessionID: Date] = [:]
    var recentActivityProjectionBySessionID: [SessionID: SessionRecentActivityProjection] = [:]
    // 队列订阅不依赖当前页面；用户切到其他会话后，原 thread 仍能在完成时继续 FIFO 派发。
    var queuedSessionSockets: [SessionID: any SessionWebSocketClient] = [:]
    var pendingGuidanceBySessionID: [SessionID: [PendingGuidanceSubmission]] = [:]
    var queuedSessionSocketGenerationByID: [SessionID: Int] = [:]
    var queuedSessionCredentialFingerprintByID: [SessionID: String] = [:]
    var queuedSessionReadyIDs: Set<SessionID> = []
    // 仅追踪实际由后台连接接手的派发。用户切回同名会话后，前台可能已经在发另一条。
    var queuedBackgroundDispatchBySessionID: [SessionID: ClientMessageID] = [:]
    var queuedSessionReconnectTasks: [SessionID: Task<Void, Never>] = [:]
    var queuedSessionReconnectAttemptBySessionID: [SessionID: Int] = [:]
    var queuedTurnStartedIDBySessionID: [SessionID: TurnID] = [:]
    var queuedTurnAwaitingStartSessionIDs: Set<SessionID> = []
    // shared queue 的 started 事件可能早于 queue/add 回调。按 client ID 保留 RPC 门闩，
    // 避免 Runtime 的同 session 单提交保护仍占用时提前派发下一项。
    var queuedServerSubmissionAwaitingOutcomeBySessionID: [SessionID: ClientMessageID] = [:]
    var queuedServerSubmissionStartedBeforeOutcomeClientMessageIDs: Set<ClientMessageID> = []
    var queuedTurnBlockedCompletionIDBySessionID: [SessionID: TurnID] = [:]
    var queuedGuidanceDispatchClientMessageIDs: Set<ClientMessageID> = []
    var turnCompletionReconciliationGeneration: UInt64 = 0
    var turnCompletionReconciliationJobsBySessionID: [SessionID: TurnCompletionReconciliationJob] = [:]
    var queuedTurnActiveTurnProbesBySessionID: [SessionID: QueuedTurnActiveTurnProbe] = [:]
    /// 一次历史读取可补齐多个 turn；缺口只有在正文落地后才移除。
    var missingAssistantReplyBackfillJobsBySessionID: [SessionID: MissingAssistantReplyBackfillJob] = [:]
    /// 旁观态电脑端会话的增量同步协调状态（节流、15s 滑窗预算、退避与单飞任务）。
    var externalLiveSyncState = ExternalSessionLiveSyncRuntimeState()
    // 最终回答通常紧跟 turn/completed。仅在通知缺失时按有限退避读取最新完整 Turn，
    // 避免健康 WebSocket 下等待 60 秒列表轮询仍无法释放本地队列。
    var turnCompletionReconciliationDelaysNanoseconds: [UInt64] = [
        2_000_000_000,
        4_000_000_000,
        8_000_000_000,
        16_000_000_000,
        30_000_000_000,
    ]
    var currentQueuedTurnProfileID: String?
    var pendingQueueHistoryChecks = QueuedHistoryChecks()
    var unpersistedQueueReceipts: [SessionID: QueuedDeliveryEvidence] = [:]
    // A failed read leaves no trustworthy snapshot to edit. Keep it separate
    // from transient save errors, which roll back and are safe to retry.
    private var queuedTurnRestoreFailure: QueuedTurnRestoreFailure?
    private struct InterruptedAtLimit {
        let originalError: String?
        let notice: String
    }
    private var interruptedAtQueueLimit: [ClientMessageID: InterruptedAtLimit] = [:]
    var queuedCommandActionRuns: [QueuedCommandActionRun] = []
    var projectsByID: [String: AgentProject] = [:]
    var workspacesByID: [String: AgentWorkspace] = [:]
    // 工作区页维护独立的本地浏览选择；保留当前 Profile 内的旧→新 ID，
    // 让卡片列表去重时能原位切换到幸存卡片，而不是跳到全局会话所在工作区。
    var workspaceIdentityReplacementByOldID: [String: String] = [:]
    var sidebarProjectsByID: [String: AgentProject] = [:]
    var sessionsByID: [SessionID: AgentSession] = [:]
    var sessionIndexByID: [SessionID: Int] = [:]
    // 只在 applyEventReducerOutput 的同步作用域存在；不能跨 event 或 await。
    // lookup 在每个 staged mutation 后同步，保证 storage-protection helper 读取到最新状态。
    var eventReducerSessionMutationBatch: EventReducerSessionMutationBatch?
    // @Published 在实际写入 sessions 前同步通知。通知回调若重入 reducer，不能直接从旧
    // canonical sessions 开新批次，否则外层赋值会覆盖内层结果；先排队，待提交完成后顺序处理。
    var isPublishingEventReducerSessions = false
    var deferredEventReducerOutputs: [EventReducerOutput] = []
    var isDrainingDeferredEventReducerOutputs = false
    var sortedAllSessions: [AgentSession] = []
    var sortedSessionsByProjectID: [String: [AgentSession]] = [:]
    @Published var sessionVisibleLimitByProjectID: [String: Int] = [:]
    var sessionListSnapshotsByProjectID: [String: ProjectSessionListSnapshot] = [:]
    var sessionPageCursorByProjectID: [String: String] = [:]
    var sessionHasMoreByProjectID: [String: Bool] = [:]
    /// 工作区详情独立于侧栏展开状态记录已经加载过旧页的项目，供下拉刷新保留分页窗口。
    var sessionProjectsWithAdditionalPages: Set<String> = []
    var sessionPageRequestTokenByProjectID: [String: Int] = [:]
    var sessionPageLoadingTokenByProjectID: [String: Int] = [:]
    var sessionFirstPageLoadingConsistencyByProjectID: [String: SessionListConsistency] = [:]
    var sessionFirstPageWaiterCountByProjectID: [String: Int] = [:]
    var sessionListForegroundGeneration: UInt64 = 0
    var preparedSessionListGeneration: SessionListGeneration?
    var sessionListFirstPageInFlightByKey: [SessionListFirstPageRequestKey: SessionListFirstPageInFlight] = [:]
    let workspaceRuntimePageRequests = WorkspaceRuntimePageRequests()
    var sessionListFirstPageCacheByKey: [SessionListFirstPageRequestKey: SessionListFirstPageCacheEntry] = [:]
    var sessionListRequestLineageByWorkspaceKey: [WorkspaceSessionFirstPageKey: UUID] = [:]
    // 只弱持有在途和待提交的请求，不为历史会话长期保存撤销记录。
    let pendingSessionListReads = NSHashTable<SessionListRead>(options: [.weakMemory, .objectPointerPersonality])
    @Published var workspaceSessionFirstPageCompletionByKey: [WorkspaceSessionFirstPageKey: WorkspaceSessionFirstPageCompletion] = [:]
    /// 仅观测：各工作区首屏 cursor 链最近一次已提交成功结果累计推进的远端页数；
    /// 独立于 `@Published` completion 存储，使业务等价结果也能更新观测页数而不触发额外发布。
    var observedWorkspaceSessionFirstPageAdvancedPagesByKey: [WorkspaceSessionFirstPageKey: Int] = [:]
    var sessionListCooldownUntilByBudgetKey: [SessionListBudgetKey: Date] = [:]
    var sessionListRecovery: (
        id: UUID, projectID: String, runtime: String, message: String,
        scope: ConnectionProbeScope, task: Task<Void, Never>
    )?
    var sessionListReconciliationTasksByProjectID: [String: Task<Void, Never>] = [:]
    var missingRunningSessionStateByID: [SessionID: MissingRunningSessionState] = [:]
    var missingRunningSessionReconciliationTasksByID: [SessionID: Task<Void, Never>] = [:]
    @Published var libraryPullWaiters: [UUID: SessionLibraryPull] = [:]
    @Published var timedOutLibraryPull: SessionLibraryPull?
    var libraryPullBudget: Duration = .seconds(5)
    var libraryUpgradeBudget: Duration = .milliseconds(1500)
    // 允许两个完整的列表请求超时后跳过慢渠道，仍为其余通道留出处理时间。
    var libraryTraversalBudget: Duration = .seconds(150)
    var sessionLibrarySuccessAt: [String: Date] = [:]
    var sessionLibraryRetryAt: [String: Date] = [:]
    var lastSessionLibraryIndexRefreshAt: Date? {
        didSet {
            if lastSessionLibraryIndexRefreshAt == nil {
                timedOutLibraryPull = nil
                sessionLibrarySuccessAt.removeAll()
                sessionLibraryRetryAt.removeAll()
            }
        }
    }
    var sessionLibraryPendingRuntimes: Set<String> = []
    /// 本进程内已完成目录首轮或超时放行的电脑；断连后保留，暖切回不再等待。
    @Published var settledInitialSessionLibraryProfileIDs: Set<String> = []
    var initialSessionLibraryGateTimeoutScheduledProfileIDs: Set<String> = []
    let initialSessionLibraryGateTimeout: TimeInterval = 3
    /// 后台全库索引刷新是否正在执行，供缓存预览状态条展示“正在同步”。
    @Published private(set) var isRefreshingSessionLibraryIndex = false
    var sessionLibraryIndexRefreshJob: SessionLibraryIndexRefreshJob? {
        didSet {
            oldValue?.watchdog.cancel()
            oldValue?.firstPage.fire()
            oldValue?.finished.fire()
            if let job = sessionLibraryIndexRefreshJob {
                sessionLibraryPendingRuntimes = job.onlyRuntime.map { [$0] } ?? Set(RuntimeFeatureSupport.runtimeProviders)
            } else if !sessionLibraryPendingRuntimes.isEmpty {
                sessionLibraryPendingRuntimes = []
            }
            let isRefreshing = sessionLibraryIndexRefreshJob != nil
            if isRefreshingSessionLibraryIndex != isRefreshing {
                isRefreshingSessionLibraryIndex = isRefreshing
            }
        }
    }
    /// 浏览工作区与已打开会话的项目不同；后台补齐只按当前 Host 的浏览来源排序。
    var sessionLibraryPriorityScope: WorkspaceDirectorySessionScopeKey?
    /// 工作区横向分页是否处于活跃拖动/减速期（非 `@Published`，避免滚动起停触发全量广播）。
    var isWorkspaceHorizontalScrollActive = false
    /// 每个手机详情页独立登记，旧页退出不能提前结束新页的滚动。与工作区横滑共用延迟队列。
    var scrollingConversationOwners: Set<UUID> = []
    /// 紧凑「全部」与各项目页可能同时存活。拖动起停无需通知整棵视图树。
    var scrollingSessionListOwners: Set<UUID> = []
    /// 滚动期间暂缓落库的会话库目录与全局发现批次（停稳后按序提交，切 Host 时丢弃）。
    var deferredSessionLibraryCommits: [DeferredSessionLibraryCommit] = []
    var sessionSearchTask: Task<Void, Never>?
    var sessionSearchLoadMoreTask: Task<Void, Never>?
    var sessionSearchGeneration = 0
    var sessionSearchLoadingCursor: String?
    var remoteSessionSearchSnippetByID: [SessionID: String] = [:]
    var historyGapBoundaries: [SessionID: [HistoryGap]] = [:]
    var historyFirstPageMarkers: [SessionID: HistoryWindowMarkers] = [:]
    var economyHistorySessions: Set<SessionID> = []
    @Published var historyItemFailures: [SessionID: [TurnID: HistoryItemFailure]] = [:]
    @Published var earlierHistoryFailures: Set<SessionID> = []
    var historyPreviousCursorBySessionID: [SessionID: String] = [:]
    var historyHasMoreBeforeBySessionID: [SessionID: Bool] = [:]
    var historySeenPreviousCursorsBySessionID: [SessionID: Set<String>] = [:]
    /// 已经加载过旧页的会话必须保留当前深层 cursor 和完整消息窗口。
    var historySessionsWithAdditionalPages: Set<SessionID> = []
    var historyPageRequestTokenBySessionID: [SessionID: Int] = [:]
    var historyFirstPageInFlightByKey: [HistoryFirstPageRequestKey: HistoryFirstPageInFlight] = [:]
    var historyFirstPageCacheByKey: [HistoryFirstPageRequestKey: HistoryFirstPageCacheEntry] = [:]
    var historyLoadJobsBySessionID: [SessionID: HistoryLoadJob] = [:] {
        didSet {
            guard let selectedSessionID else { return }
            let hadJob = oldValue[selectedSessionID] != nil
            let hasJob = historyLoadJobsBySessionID[selectedSessionID] != nil
            if hadJob != hasJob, resumingTurnStartedAtBySessionID[selectedSessionID] != nil {
                objectWillChange.send()
            }
        }
    }
    var historyLoadJobTokenBySessionID: [SessionID: Int] = [:]
    var historyLoadedSignatureBySessionID: [SessionID: HistoryLoadSignature] = [:]
    var historyReadEvidenceBySessionID: [SessionID: (latestTurn: HistoryTurnState?, replyID: MessageID?)] = [:]
    var historyLoadedQualityBySessionID: [SessionID: HistoryLoadQuality] = [:]
    var historyItemEnrichmentBySessionID: [SessionID: HistoryItemEnrichmentState] = [:]
    /// 运行中的 full 历史可能暂时携带大量过程输出。命中网关单包上限后先显示 summary，
    /// 等对应 Turn 完成再补拉 canonical full，避免把临时膨胀误判成永久大历史。
    var deferredFullHistorySessionIDs: Set<SessionID> = []
    /// 常规刷新（顶栏、菜单「刷新当前会话」与用量刷新）期间的会话（#738）。这期间不出「正在加载完整历史」
    /// 「正在切换缩略历史」这类过渡卡片，成功也不弹提示；失败和最终的缩略状态照常显示。
    /// 「重新连接」「重试」等恢复动作不进这里，见 `refreshCurrentContext(origin:)`。
    var quietHistoryRefreshSessionIDs: Set<SessionID> = []
    var freshEmptyHistorySignatureBySessionID: [SessionID: HistoryLoadSignature] = [:]
    var initialHistoryLoadingSessionIDs: Set<SessionID> = []
    @Published var visibleHistoryLoadingSessionIDs: Set<SessionID> = []
    @Published var historySavingsNoticesBySessionID: [SessionID: HistorySavingsNotice] = [:]
    @Published var dismissedHistorySavingsNoticeEndpoints: Set<String> = []
    var appServerModelOptionsLastRefresh: Date?
    // 只缓存目标目录的读取状态；模型数据仍统一存于 appServerModelOptions。
    var turnModelRefreshByRuntime: [String: (hostScope: HostScope, date: Date)] = [:]
    // 聚合刷新没带回、沿用上一份目录的 Runtime；定向补拉确认前不算已有目录（#778）。
    var retainedModelCatalogProviders: Set<String> = []
    var turnModelTasksByRuntime: [String: (hostScope: HostScope, id: UUID, refreshDate: Date?, task: Task<[CodexAppServerModelOption], Error>)] = [:]
    var permissionProfilesCWD: String?
    var permissionProfilesRefreshRequestedCWD: String?
    var permissionProfilesRefreshGeneration = 0
    var accountTokenUsageRefreshHostScope: HostScope?
    @Published var loadingEarlierHistorySessionIDs: Set<SessionID> = []

    let foregroundOutputIdleClearDelay: UInt64 = 8_000_000_000
    let runtimeEventFlushDelayNanoseconds: UInt64 = 80_000_000
    // WebSocket 只实时覆盖已 resume/start 的 thread；列表里其它运行会话仍依赖轮询兜底。
    // 15s/30s 把可见状态陈旧窗口压下来，同时避免把全局历史发现变成高频请求。
    let sessionListConnectedPollingDelayNanoseconds: UInt64 = 15_000_000_000
    let sessionListDisconnectedPollingDelayNanoseconds: UInt64 = 8_000_000_000
    let sessionListFirstPageCacheTTL: TimeInterval = 2
    let sessionLibraryIndexPollingInterval: TimeInterval = 30
    let sessionListReconciliationDelayNanoseconds: UInt64 = 1_500_000_000
    let economyHistoryPageLimit = 60
    let fullHistoryPageLimit = 20
    // full 首屏被 gateway cap 阻断且已知量级时，从首屏 turn 数向下逐级缩页重试完整历史，
    // 再回退缩略。顶端 10 必须与 CodexAppServerSessionRuntime.fullHistoryTurnPageLadderTop 一致。
    let fullHistoryTurnPageLadder = [10, 5, 2, 1]
    let historyFirstPageCacheTTL: TimeInterval = 4
    let historyPolicyRetryFallbackNanoseconds: UInt64 = 15_000_000_000
    let historyPolicyRetryMaxNanoseconds: UInt64 = 20_000_000_000
    /// full 首页遇到 gateway 繁忙（预算/同请求占用）时原地退避的次数上限。
    let historyPolicyBusyRetryLimit = 2
    static let optimisticSessionSource = "local"
    /// 项目侧栏只承担快速切换职责；每个项目固定展示最近 5 条，完整历史在工作区页分页查看。
    static let sessionPreviewLimit = 5
    static let sessionExpansionStep = 5
    /// 根侧栏在普通最近 8 条之外，最多稳定补入 3 条 Codex 派生只读会话。
    static let derivedReadOnlyHistorySupplementLimit = 3
    // Tailscale 在弱网下可能经 Peer Relay 或 DERP 转发 thread/list 的较大响应。
    // 首屏先拿较小窗口，避免为了预览历史会话而卡住整个工作台。
    static let initialSessionPageLimit = 20
    static let expandedSessionPageLimit = 20
    /// presentation 补页保持顺序且有界：最小批量避免 child 密集时退化成逐条 RPC，页数上限防止异常 cursor 请求风暴。
    static let minimumSessionPresentationFillPageLimit = 5
    static let maximumSessionPresentationFillPageCount = 12
    /// 顶层会话常被 sub-agent child 稀释：首包仍保持 20 条小窗口，确认欠填后才按已观察到的
    /// root/raw 密度估算补页。3/2 是对密度波动的安全余量，避免估得过紧又多走一次远程 RTT。
    static let sessionPresentationFillEstimateSafetyNumerator = 3
    static let sessionPresentationFillEstimateSafetyDenominator = 2
    /// agentd Gateway 的 thread/list 协议硬上限是 50；客户端必须在发请求前守住同一边界。
    static let maximumSessionPresentationFillRawPageLimit = 50
    /// 单批达到页数上限时从已提交 cursor 续跑；每 4 批主动让出执行权并短暂退避，避免高密度历史长期独占链路。
    static let sessionPresentationFillBatchCountPerBurst = 4
    static let sessionPresentationFillBurstBackoffNanoseconds: UInt64 = 250_000_000
    static let missingRunningSessionReadThreshold = 2
    static let maximumUnverifiedRunningSessionMisses = 3
    static let commandActionHistoryLimit = 10
    static let queuedTurnLimitPerSession = 20
    static let workspaceGitSummaryTTL = WorkspaceGitStore.workspaceGitSummaryTTL
    static let workspaceGitSummaryConcurrencyLimit = WorkspaceGitStore.workspaceGitSummaryConcurrencyLimit

    init(
        appStore: AppStore,
        conversationStore: ConversationStore,
        logStore: LogStore,
        contextStore: SessionContextStore? = nil,
        recentWorkspaceStore: RecentWorkspaceStore? = nil,
        workspaceAppearanceStore: WorkspaceAppearanceStore? = nil,
        sessionListPreferenceStore: SessionListPreferenceStore? = nil,
        sessionHistoryReadStateStore: SessionHistoryReadStateStore? = nil,
        sessionControlStateStore: SessionControlStateStore? = nil,
        sessionReminderStore: SessionReminderStore? = nil,
        carStatusSnapshotCoordinator: CarStatusSnapshotCoordinator? = nil,
        historySavingsNoticeStore: HistorySavingsNoticeStore? = nil,
        queuedTurnStore: (any QueuedTurnPersisting)? = nil,
        sessionReminderScheduler: (any SessionReminderScheduling)? = nil,
        sessionReminderNow: @escaping () -> Date = Date.init,
        runtimeCompletionNotificationsEnabled: Bool = false,
        fileUploadStore: FileUploadStore? = nil,
        tailcatExperimentController: TailcatExperimentController? = nil,
        clientFactory: (() throws -> any SessionStoreAPIClient)? = nil,
        workspaceHostClientFactory: (() throws -> any WorkspaceHostAPIClient)? = nil,
        workspaceGitClientFactory: (() throws -> any WorkspaceGitAPIClient)? = nil,
        webSocketFactory: (() -> any SessionWebSocketClient)? = nil,
        sessionWebSocketFactory: ((AgentSession) -> any SessionWebSocketClient)? = nil,
        webSocketReconnectDelayNanoseconds: ((Int) -> UInt64)? = nil,
        webSocketReconnectRandom: @escaping () -> Double = { Double.random(in: 0...1) },
        webSocketReconnectSleep: @escaping (UInt64) async throws -> Void = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        },
        networkPathStatusSource: (any NetworkPathStatusSource)? = nil,
        networkPathChangeDebounceNanoseconds: UInt64 = 400_000_000,
        networkPathChangeSleep: @escaping (UInt64) async throws -> Void = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        },
        sessionListNow: @escaping () -> Date = Date.init,
        sessionListSleep: @escaping (UInt64) async -> Void = { nanoseconds in
            try? await Task.sleep(nanoseconds: nanoseconds)
        },
        sessionSearchDebounceNanoseconds: UInt64 = 300_000_000,
        sessionSearchSleep: @escaping (UInt64) async throws -> Void = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        },
        sessionIndexDiskCache: SessionIndexDiskCache? = nil,
        sessionIndexDiskCacheDebounceNanoseconds: UInt64 = 1_500_000_000,
        sessionIndexDiskCacheSleep: @escaping (UInt64) async throws -> Void = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        }
    ) {
        self.appStore = appStore
        self.workspaceGitStore = Self.makeWorkspaceGitStore(
            appStore: appStore,
            workspaceGitClientFactory: workspaceGitClientFactory,
            legacyClientFactory: clientFactory
        )
        self.tailcatExperimentController = tailcatExperimentController
        self.conversationStore = conversationStore
        self.logStore = logStore
        self.fileUploadStore = fileUploadStore ?? FileUploadStore()
        self.contextStore = contextStore ?? SessionContextStore()
        let initialProfileID = appStore.activeHostScope.profileID
        // 三个高频内存 Store 共用全局预算，但所有读写必须先绑定当前 Profile namespace。
        // 初始化阶段完成绑定，避免首批 bootstrap 数据落入空字符串兼容命名空间。
        conversationStore.activate(profileID: initialProfileID)
        logStore.activate(profileID: initialProfileID)
        self.contextStore.activate(profileID: initialProfileID, installationID: appStore.activeHostScope.installationID)
        conversationStore.turnProgress = self.contextStore.turnProgress
        self.eventReducer = EventReducer()
        if let recentWorkspaceStore {
            self.recentWorkspaceStore = recentWorkspaceStore
        } else if clientFactory != nil {
            let defaults = UserDefaults(suiteName: "SessionStore.RecentWorkspaces.\(UUID().uuidString)") ?? .standard
            self.recentWorkspaceStore = RecentWorkspaceStore(defaults: defaults)
        } else {
            self.recentWorkspaceStore = RecentWorkspaceStore()
        }
        if let workspaceAppearanceStore {
            self.workspaceAppearanceStore = workspaceAppearanceStore
        } else if clientFactory != nil {
            let defaults = UserDefaults(
                suiteName: "SessionStore.WorkspaceAppearance.\(UUID().uuidString)"
            ) ?? .standard
            self.workspaceAppearanceStore = WorkspaceAppearanceStore(defaults: defaults)
        } else {
            self.workspaceAppearanceStore = WorkspaceAppearanceStore()
        }
        if let sessionListPreferenceStore {
            self.sessionListPreferenceStore = sessionListPreferenceStore
        } else if clientFactory != nil {
            let defaults = UserDefaults(suiteName: "SessionStore.SessionListPreferences.\(UUID().uuidString)") ?? .standard
            self.sessionListPreferenceStore = SessionListPreferenceStore(defaults: defaults)
        } else {
            self.sessionListPreferenceStore = SessionListPreferenceStore()
        }
        if let sessionHistoryReadStateStore {
            self.sessionHistoryReadStateStore = sessionHistoryReadStateStore
        } else if clientFactory != nil {
            let defaults = UserDefaults(suiteName: "SessionStore.HistoryReadStates.\(UUID().uuidString)") ?? .standard
            self.sessionHistoryReadStateStore = SessionHistoryReadStateStore(defaults: defaults)
        } else {
            self.sessionHistoryReadStateStore = SessionHistoryReadStateStore()
        }
        if let sessionControlStateStore {
            self.sessionControlStateStore = sessionControlStateStore
        } else if clientFactory != nil {
            let defaults = UserDefaults(suiteName: "SessionStore.SessionControlStates.\(UUID().uuidString)") ?? .standard
            self.sessionControlStateStore = SessionControlStateStore(defaults: defaults)
        } else {
            self.sessionControlStateStore = SessionControlStateStore()
        }
        if let sessionReminderStore {
            self.sessionReminderStore = sessionReminderStore
        } else if clientFactory != nil {
            let defaults = UserDefaults(suiteName: "SessionStore.SessionReminders.\(UUID().uuidString)") ?? .standard
            self.sessionReminderStore = SessionReminderStore(defaults: defaults)
        } else {
            self.sessionReminderStore = SessionReminderStore()
        }
        if let historySavingsNoticeStore {
            self.historySavingsNoticeStore = historySavingsNoticeStore
        } else if clientFactory != nil {
            let defaults = UserDefaults(suiteName: "SessionStore.HistorySavingsNotice.\(UUID().uuidString)") ?? .standard
            self.historySavingsNoticeStore = HistorySavingsNoticeStore(defaults: defaults)
        } else {
            self.historySavingsNoticeStore = HistorySavingsNoticeStore()
        }
        if let queuedTurnStore {
            self.queuedTurnStore = queuedTurnStore
        } else if clientFactory != nil {
            self.queuedTurnStore = FileQueuedTurnStore(
                directoryURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("SessionStore.QueuedTurns.\(UUID().uuidString)", isDirectory: true)
            )
        } else {
            self.queuedTurnStore = FileQueuedTurnStore()
        }
        if let sessionIndexDiskCache {
            self.sessionIndexDiskCache = sessionIndexDiskCache
        } else if clientFactory != nil
            || ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            self.sessionIndexDiskCache = SessionIndexDiskCache(
                directoryURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("SessionStore.SessionIndexCache.\(UUID().uuidString)", isDirectory: true)
            )
        } else {
            self.sessionIndexDiskCache = SessionIndexDiskCache()
        }
        self.sessionIndexDiskCacheDebounceNanoseconds = sessionIndexDiskCacheDebounceNanoseconds
        self.sessionIndexDiskCacheSleep = sessionIndexDiskCacheSleep
        if let sessionReminderScheduler {
            self.sessionReminderScheduler = sessionReminderScheduler
        } else if clientFactory != nil {
            self.sessionReminderScheduler = NoopSessionReminderScheduler()
        } else {
            self.sessionReminderScheduler = UserNotificationSessionReminderScheduler()
        }
        self.sessionReminderNow = sessionReminderNow
        if let carStatusSnapshotCoordinator {
            self.carStatusSnapshotCoordinator = carStatusSnapshotCoordinator
        } else if clientFactory != nil {
            let namespace = UUID().uuidString
            self.carStatusSnapshotCoordinator = CarStatusSnapshotCoordinator(
                selectionDefaults: UserDefaults(
                    suiteName: "SessionStore.CarStatus.Selection.\(namespace)"
                ) ?? .standard,
                sharedDefaults: UserDefaults(
                    suiteName: "SessionStore.CarStatus.Shared.\(namespace)"
                ),
                reloadTimelines: {}
            )
        } else {
            self.carStatusSnapshotCoordinator = CarStatusSnapshotCoordinator()
        }
        // 审批和补充信息始终允许提醒；完成/失败属于高频日常事件，首版默认关闭。
        self.runtimeCompletionNotificationsEnabled = runtimeCompletionNotificationsEnabled
        self.usesInjectedSessionClients = clientFactory != nil || webSocketFactory != nil
        self.clientFactory = clientFactory ?? { try appStore.makeSessionStoreAPIClient() }
        if let workspaceHostClientFactory {
            self.workspaceHostClientFactory = workspaceHostClientFactory
        } else if let clientFactory {
            // 旧测试注入仍走同一个替身；生产不通过会话路由构造主机数据客户端。
            self.workspaceHostClientFactory = { SessionClientWorkspaceHostAdapter(client: try clientFactory()) }
        } else {
            self.workspaceHostClientFactory = { try appStore.client() }
        }
        self.webSocketFactory = webSocketFactory ?? { appStore.makeSessionWebSocketClient() }
        if let sessionWebSocketFactory {
            self.sessionWebSocketFactory = sessionWebSocketFactory
        } else if webSocketFactory == nil {
            self.sessionWebSocketFactory = { appStore.makeSessionWebSocketClient(for: $0) }
        } else {
            self.sessionWebSocketFactory = nil
        }
        if let webSocketReconnectDelayNanoseconds {
            self.webSocketReconnectDelayNanoseconds = webSocketReconnectDelayNanoseconds
        } else {
            self.webSocketReconnectDelayNanoseconds = { attempt in
                Self.defaultWebSocketReconnectDelayNanoseconds(
                    attempt: attempt,
                    randomUnit: webSocketReconnectRandom()
                )
            }
        }
        self.webSocketReconnectSleep = webSocketReconnectSleep
        if let networkPathStatusSource {
            self.networkPathStatusSource = networkPathStatusSource
        } else if clientFactory == nil {
            self.networkPathStatusSource = NWNetworkPathStatusSource()
        } else {
            self.networkPathStatusSource = StaticNetworkPathStatusSource(.satisfied)
        }
        self.networkPathChangeDebounceNanoseconds = networkPathChangeDebounceNanoseconds
        self.networkPathChangeSleep = networkPathChangeSleep
        self.sessionListNow = sessionListNow
        self.sessionListSleep = sessionListSleep
        self.sessionSearchDebounceNanoseconds = sessionSearchDebounceNanoseconds
        self.sessionSearchSleep = sessionSearchSleep
        self.dismissedHistorySavingsNoticeEndpoints = self.historySavingsNoticeStore.loadDismissedEndpoints()
        reloadSessionListPreferences()
        reloadHistoryReadStates()
        reloadSessionControlStates()
        reloadSessionReminders()
        reloadQueuedTurns()
        self.contextStore.retainsHistoryScope = { [weak self] key, includingTranscript in
            self?.retainsHistoryScope(key, includingTranscript: includingTranscript) ?? true
        }
        installSessionIndexObserver()
        installSessionIndexCredentialInvalidationObserver()
        hydrateSessionIndexFromDiskCacheIfNeeded()
        notificationNavigation.onNavigation = { [weak self] in
            // 通知可能在切机前就需要用原连接定位会话，点击时先让旧外链停止准备。
            guard let self, let generation = self.externalPairingPreparationGeneration,
                  generation == self.inFlightConnectionChangeGeneration,
                  generation == self.connectionChangeGeneration else { return }
            self.invalidatePreparedConnectionChange()
        }
        self.networkReachabilityStatus = self.networkPathStatusSource.currentStatus
        self.lastNetworkPathSignature = self.networkPathStatusSource.currentPathSignature
        self.networkPathStatusSource.onStatusChange = { [weak self] update in
            Task { @MainActor in
                self?.applyNetworkReachabilityStatus(update)
            }
        }
        self.networkPathStatusSource.start()
    }

    deinit {
        networkRecoveryTask?.cancel()
        webSocketReconnectTask?.cancel()
        sessionSearchTask?.cancel()
        sessionSearchLoadMoreTask?.cancel()
        sessionIndexDiskCachePersistTask?.cancel()
        appStoreConnectionTerminationCancellable?.cancel()
        missingRunningSessionReconciliationTasksByID.values.forEach { $0.cancel() }
        queuedSessionReconnectTasks.values.forEach { $0.cancel() }
        turnCompletionReconciliationJobsBySessionID.values.forEach { $0.task.cancel() }
        queuedTurnActiveTurnProbesBySessionID.values.forEach { $0.task.cancel() }
        missingAssistantReplyBackfillJobsBySessionID.values.forEach { $0.task?.cancel() }
        networkPathStatusSource.stop()
    }

    static func defaultWebSocketReconnectDelayNanoseconds(
        attempt: Int,
        randomUnit: Double,
        maximumNanoseconds: UInt64 = 30_000_000_000
    ) -> UInt64 {
        let boundedExponent = max(0, min(attempt - 1, 5))
        let baseSeconds = min(30.0, Double(1 << boundedExponent))
        let normalizedRandom = min(1, max(0, randomUnit))
        // ±20% jitter 避免多台移动设备在同一秒同时打向 Mac；最终值仍受硬上限约束。
        let jitteredNanoseconds = baseSeconds * (0.8 + normalizedRandom * 0.4) * 1_000_000_000
        return min(maximumNanoseconds, UInt64(jitteredNanoseconds.rounded()))
    }

    var isNetworkUnavailable: Bool {
        networkReachabilityStatus == .unsatisfied
    }

    func sessionSearchSnippet(for sessionID: SessionID) -> String? {
        guard isSessionSearchActive else {
            return nil
        }
        return remoteSessionSearchSnippetByID[sessionID].map {
            HTMLArtifactPresentation.readableText(ConversationMarkdownPresentation.displayContent(from: $0))
        }
    }

    func loadMoreSessionSearchResults() async {
        let searchTerm = sessionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !searchTerm.isEmpty,
              sessionSearchHasMore,
              let requestedCursor = sessionSearchNextCursor,
              !requestedCursor.isEmpty,
              !isLoadingMoreSessionSearchResults,
              sessionSearchLoadingCursor == nil,
              !isNetworkUnavailable,
              connectionTermination == nil
        else {
            return
        }

        let generation = sessionSearchGeneration
        let connectionGeneration = appStore.connectionGeneration
        isLoadingMoreSessionSearchResults = true
        sessionSearchLoadingCursor = requestedCursor

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                // 旧分页任务只能收尾自己的 loading；新查询即使复用了同一 cursor，也由 generation 隔离。
                if self.sessionSearchGeneration == generation,
                   self.sessionSearchLoadingCursor == requestedCursor {
                    self.sessionSearchLoadingCursor = nil
                    self.isLoadingMoreSessionSearchResults = false
                    self.sessionSearchLoadMoreTask = nil
                }
            }

            guard !Task.isCancelled,
                  self.sessionSearchGeneration == generation,
                  self.appStore.connectionGeneration == connectionGeneration,
                  self.sessionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == searchTerm,
                  self.sessionSearchNextCursor == requestedCursor
            else {
                return
            }

            do {
                let client = try self.clientFactory()
                let read = self.beginWorkspaceTrackingRead()
                let page = try await client.searchSessions(query: searchTerm, cursor: requestedCursor, limit: 50)
                guard !Task.isCancelled,
                      self.sessionSearchGeneration == generation,
                      self.appStore.connectionGeneration == connectionGeneration,
                      self.sessionSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == searchTerm,
                      self.sessionSearchNextCursor == requestedCursor
                else {
                    return
                }
                self.applyRemoteSessionSearchPage(page, replacing: false, requestedCursor: requestedCursor, read: read)
            } catch {
                // 翻页失败只结束本次 loading，保留既有结果和 cursor，用户可显式重试。
                // 搜索增强不应改写全局连接、鉴权或错误状态。
            }
        }
        sessionSearchLoadMoreTask = task
        await task.value
    }

    func saveComposerModelSelection(
        _ snapshot: ComposerModelSelectionSnapshot,
        for scope: ComposerDraftScopeKey
    ) {
        composerModelSelectionCache.save(snapshot, for: scope)
    }

    func composerModelSelection(
        for scope: ComposerDraftScopeKey
    ) -> ComposerModelSelectionSnapshot? {
        composerModelSelectionCache.snapshot(for: scope)
    }

    func removeComposerModelSelection(for scope: ComposerDraftScopeKey) {
        composerModelSelectionCache.remove(scope: scope)
    }

    func pendingPermissionTurnBoundary(for sessionID: SessionID) -> PendingPermissionTurnBoundary? {
        pendingPermissionTurnBoundariesBySessionID[sessionID]?.first
    }

    func latestPendingPermissionTurnBoundary(for sessionID: SessionID) -> PendingPermissionTurnBoundary? {
        pendingPermissionTurnBoundariesBySessionID[sessionID]?.last
    }

    func pendingPermissionTurnBoundaryLocation(
        clientMessageID: ClientMessageID
    ) -> (sessionID: SessionID, index: Int, boundary: PendingPermissionTurnBoundary)? {
        for (sessionID, boundaries) in pendingPermissionTurnBoundariesBySessionID {
            if let index = boundaries.firstIndex(where: { $0.clientMessageID == clientMessageID }) {
                return (sessionID, index, boundaries[index])
            }
        }
        return nil
    }

    var hasPendingPermissionTurnBoundaryForSelectedSession: Bool {
        guard let selectedSessionID else { return false }
        return pendingPermissionTurnBoundariesBySessionID[selectedSessionID]?.isEmpty == false
            || queuedTurnRestoreFailure?.pendingPermissionSessionIDs?.contains(selectedSessionID) == true
    }

    var selectedSessionRequiresFreshPermissionTurn: Bool {
        guard let selectedSession else { return false }
        return selectedSession.isRunning
            || queuedRunningTurnsBySessionID[selectedSession.id]?.isEmpty == false
            || pendingPermissionTurnBoundariesBySessionID[selectedSession.id]?.isEmpty == false
            || queuedTurnAwaitingStartSessionIDs.contains(selectedSession.id)
    }

    @discardableResult
    func satisfyPendingPermissionTurnBoundary(
        sessionID: SessionID, clientMessageID: ClientMessageID?
    ) -> Bool {
        guard let clientMessageID,
              let pending = matchingPermissionBoundary(sessionID: sessionID, startedIDs: [clientMessageID]),
              mutateAndPersistQueuedTurns({ consumePermissionBoundary(pending) }) else { return false }
        didSatisfyPermissionBoundary(pending)
        return true
    }

    func matchingPermissionBoundary(
        sessionID: SessionID, startedIDs: Set<ClientMessageID>
    ) -> PendingPermissionTurnBoundary? {
        guard let pending = pendingPermissionTurnBoundariesBySessionID[sessionID]?.first,
              pending.sessionID == sessionID,
              startedIDs.contains(pending.clientMessageID),
              queuedRunningTurnsBySessionID[sessionID]?.contains(where: {
                  $0.id == pending.clientMessageID && $0.retryState == .edited
              }) != true
        else { return nil }
        return pending
    }

    // Called inside the same transaction as queue removal. Identical
    // adjacent permissions are all covered by this authoritative start.
    func consumePermissionBoundary(_ pending: PendingPermissionTurnBoundary) {
        let sessionID = pending.sessionID
        var boundaries = pendingPermissionTurnBoundariesBySessionID[sessionID] ?? []
        guard boundaries.first == pending else { return }
        let covered = boundaries.prefix { $0.permissionSelection == pending.permissionSelection }
        let ids = Set(covered.map(\.clientMessageID))
        boundaries.removeFirst(covered.count)
        if var queue = queuedRunningTurnsBySessionID[sessionID] {
            for index in queue.indices where ids.contains(queue[index].id) {
                queue[index].requiresFreshTurn = nil
            }
            queuedRunningTurnsBySessionID[sessionID] = queue
        }
        pendingPermissionTurnBoundariesBySessionID[sessionID] = boundaries.isEmpty ? nil : boundaries
    }

    func didSatisfyPermissionBoundary(_ pending: PendingPermissionTurnBoundary) {
        let sessionID = pending.sessionID
        guard pendingPermissionTurnBoundariesBySessionID[sessionID]?.isEmpty != false else { return }
        let scope = ComposerDraftScopeKey.session(sessionID)
        if let cached = composerPermissionSelectionCache.snapshot(for: scope),
           cached == pending.permissionSelection {
            var satisfied = cached
            satisfied.requiresNewTurn = false
            composerPermissionSelectionCache.save(satisfied, for: scope)
        }
        latestSatisfiedPermissionTurnBoundary = pending
    }

    static func permissionStartClientMessageIDs(in historyMessages: [CodexHistoryMessage]) -> Set<ClientMessageID> {
        Set(historyMessages.compactMap { message -> ClientMessageID? in
            guard message.role == "user", let clientMessageID = message.clientMessageID,
                  let turnID = message.turnID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !turnID.isEmpty
            else {
                return nil
            }
            return clientMessageID
        })
    }

    /// 仅删除已明确不会再 started 的边界；结果不确定的派发必须保留。
    @discardableResult
    func removePendingPermissionTurnBoundary(
        sessionID: SessionID,
        clientMessageID: ClientMessageID
    ) -> PendingPermissionTurnBoundary? {
        guard var boundaries = pendingPermissionTurnBoundariesBySessionID[sessionID],
              let index = boundaries.firstIndex(where: { $0.clientMessageID == clientMessageID })
        else {
            return nil
        }
        let removed = boundaries.remove(at: index)
        if boundaries.isEmpty {
            pendingPermissionTurnBoundariesBySessionID.removeValue(forKey: sessionID)
        } else {
            pendingPermissionTurnBoundariesBySessionID[sessionID] = boundaries
        }
        return removed
    }

    func preservePermissionTurnRetryRequirementAfterRejection(
        sessionID: SessionID,
        clientMessageID: ClientMessageID
    ) {
        guard pendingPermissionTurnBoundariesBySessionID[sessionID]?.contains(where: {
            $0.clientMessageID == clientMessageID
        }) == true else { return }
        _ = mutateAndPersistQueuedTurns {
            guard let boundary = removePendingPermissionTurnBoundary(
                sessionID: sessionID,
                clientMessageID: clientMessageID
            ) else {
                return
            }
            permissionTurnRetryRequirementsByClientMessageID[clientMessageID] = boundary
        }
    }

    func migratePendingPermissionTurnBoundary(
        clientMessageID: ClientMessageID,
        to sessionID: SessionID
    ) {
        guard let location = pendingPermissionTurnBoundaryLocation(clientMessageID: clientMessageID),
              location.sessionID != sessionID else {
            return
        }
        _ = mutateAndPersistQueuedTurns {
            _ = removePendingPermissionTurnBoundary(
                sessionID: location.sessionID,
                clientMessageID: clientMessageID
            )
            pendingPermissionTurnBoundariesBySessionID[sessionID, default: []].append(
                PendingPermissionTurnBoundary(
                    sessionID: sessionID,
                    clientMessageID: clientMessageID,
                    permissionSelection: location.boundary.permissionSelection
                )
            )
        }
    }

    func composerSendModeForScopeActivation(
        previousScope: ComposerDraftScopeKey,
        nextScope: ComposerDraftScopeKey,
        currentMode: ComposerSendMode,
        isOptimisticSessionHandoff: Bool
    ) -> ComposerSendMode {
        composerSendModeCache.modeForScopeActivation(
            previousScope: previousScope,
            nextScope: nextScope,
            currentMode: currentMode,
            isOptimisticSessionHandoff: isOptimisticSessionHandoff
        )
    }

    func saveComposerSendMode(_ mode: ComposerSendMode, for scope: ComposerDraftScopeKey) {
        composerSendModeCache.save(mode, for: scope)
    }

    func activeCollaborationMode(
        for sessionID: SessionID
    ) -> CodexAppServerTurnOptions.CollaborationMode? {
        activeCollaborationModeBySessionID[sessionID]
    }

    func setActiveCollaborationMode(
        _ mode: CodexAppServerTurnOptions.CollaborationMode,
        for sessionID: SessionID
    ) {
        guard activeCollaborationModeBySessionID[sessionID] != mode else { return }
        activeCollaborationModeBySessionID[sessionID] = mode
    }

    func clearActiveCollaborationModes() {
        guard !activeCollaborationModeBySessionID.isEmpty else { return }
        activeCollaborationModeBySessionID = [:]
    }

    var selectedQueuedTurns: [QueuedTurnEntry] {
        guard let selectedSessionID else {
            return []
        }
        return queuedRunningTurnsBySessionID[selectedSessionID] ?? []
    }

    var selectedComposerTrayQueuedTurns: [QueuedTurnEntry] {
        guard let selectedSessionID else {
            return []
        }
        let queue = selectedQueuedTurns
        guard queue.contains(where: { $0.dispatchState == .dispatching }) else { return queue }
        // Only user messages count as local echoes. The conversation index is
        // already scoped to the active host and excludes assistant/tool rows.
        return queue.filter {
            $0.dispatchState != .dispatching
                || !conversationStore.containsUserMessage(clientMessageID: $0.clientMessageID, sessionID: selectedSessionID)
        }
    }

    func queuedTurns(sessionID: SessionID) -> [QueuedTurnEntry] {
        queuedRunningTurnsBySessionID[sessionID] ?? []
    }

    @discardableResult
    func guideQueuedTurnNow(clientMessageID: ClientMessageID) -> Bool {
        guard let location = queuedTurnLocation(clientMessageID: clientMessageID),
              location.sessionID == selectedSessionID,
              let session = selectedSession,
              let queue = queuedRunningTurnsBySessionID[location.sessionID],
              queue.indices.contains(location.index)
        else {
            setErrorMessage(L10n.text("ui.there_are_currently_no_active_rounds_to_boot"))
            return false
        }
        guard supportsTurnSteer(runtimeProvider: session.runtimeProvider) else {
            setErrorMessage(L10n.text("ui.the_current_running_channel_does_not_support_steer"))
            return false
        }
        let item = queue[location.index]
        guard queue.permitsManualSteer(item),
              !isCheckingQueuedDelivery(item),
              unpersistedQueueReceipts[location.sessionID]?.contains(clientMessageID) != true,
              pendingPermissionTurnBoundariesBySessionID[location.sessionID]?.isEmpty != false,
              !hasActiveWriterConflict(sessionID: location.sessionID),
              let activeTurnID = session.activeTurnID,
              let socket = readyWebSocket(for: session)
        else {
            setErrorMessage(L10n.text("ui.there_are_currently_no_active_rounds_to_boot"))
            return false
        }
        guard mutateAndPersistQueuedTurns({
            guard var queue = queuedRunningTurnsBySessionID[location.sessionID],
                  queue.indices.contains(location.index) else { return }
            queue[location.index].dispatchState = .dispatching
            queue[location.index].lastAttemptAt = Date()
            queue[location.index].lastError = nil
            queuedRunningTurnsBySessionID[location.sessionID] = queue
        }) else {
            return false
        }
        queuedGuidanceDispatchClientMessageIDs.insert(clientMessageID)
        guard socket.sendGuidance(
            item.payload,
            clientMessageID: item.clientMessageID,
            expectedTurnID: activeTurnID
        ) else {
            queuedGuidanceDispatchClientMessageIDs.remove(clientMessageID)
            markQueuedTurnWaitingAfterDefiniteFailure(
                clientMessageID: clientMessageID,
                message: L10n.text("ui.the_connection_is_not_ready_yet_the_message")
            )
            return false
        }
        conversationStore.appendLocalUser(
            item.previewText,
            sessionID: session.id,
            clientMessageID: item.clientMessageID,
            sendStatus: .sending,
            turnPayload: item.payload,
            userDelivery: .guided
        )
        conversationStore.bindTurnID(
            activeTurnID,
            clientMessageID: item.clientMessageID,
            sessionID: session.id
        )
        setForegroundActivity(.waitingForAssistant, sessionID: session.id)
        return true
    }

    @discardableResult
    func moveSelectedQueuedTurns(fromOffsets: IndexSet, toOffset: Int) -> Bool {
        guard let selectedSessionID,
              var queue = queuedRunningTurnsBySessionID[selectedSessionID],
              queue.allSatisfy({ $0.dispatchState == .waiting })
        else {
            return false
        }
        let boundaryIDs = Set(
            (pendingPermissionTurnBoundariesBySessionID[selectedSessionID] ?? []).map(\.clientMessageID)
        )
        guard boundaryIDs.isSubset(of: Set(queue.map(\.clientMessageID))) else {
            // 已离开队列的 uncertain 边界没有可见拖动位置，不能让等待项跨过它。
            return false
        }
        if let range = fromOffsets.rangeView.first, range.count == fromOffsets.count,
           range.lowerBound <= toOffset, toOffset <= range.upperBound {
            return true
        }
        let moving = fromOffsets.sorted().compactMap { queue.indices.contains($0) ? queue[$0] : nil }
        for index in fromOffsets.sorted(by: >) where queue.indices.contains(index) {
            queue.remove(at: index)
        }
        let removedBeforeDestination = fromOffsets.filter { $0 < toOffset }.count
        let destination = min(max(0, toOffset - removedBeforeDestination), queue.count)
        queue.insert(contentsOf: moving, at: destination)
        return mutateAndPersistQueuedTurns {
            queuedRunningTurnsBySessionID[selectedSessionID] = queue
            guard let boundaries = pendingPermissionTurnBoundariesBySessionID[selectedSessionID] else {
                return
            }
            let boundaryByID = Dictionary(uniqueKeysWithValues: boundaries.map { ($0.clientMessageID, $0) })
            pendingPermissionTurnBoundariesBySessionID[selectedSessionID] = queue.compactMap {
                boundaryByID[$0.clientMessageID]
            }
        }
    }

    // A restore failure leaves the in-memory queue empty. Recheck before an
    // idle resume can overtake an older message or its permission boundary.
    func prepareQueuedSubmission(
        for session: AgentSession?, delivery: RunningTurnDelivery,
        permissionSelection: ComposerPermissionSelectionSnapshot? = nil
    ) -> Bool {
        guard let session, !session.isLocalDraft,
              delivery == .queued || session.isRunning else { return true }
        if delivery == .guided, permissionSelection?.requiresNewTurn == true { return false }
        if queuedTurnRestoreFailure != nil {
            guard currentQueuedTurnProfileID == appStore.notificationRoutingProfileID else { return false }
            reloadQueuedTurns()
        }
        if delivery == .guided {
            return pendingPermissionTurnBoundariesBySessionID[session.id]?.isEmpty != false
                && queuedTurnRestoreFailure?.blocksGuidance(session.id) != true
        }
        guard let failure = queuedTurnRestoreFailure else { return true }
        // A running turn always needs a writable queue, including a queued goal.
        return !session.isRunning && !failure.blocksResume(session.id)
    }

    func hasQueuedTurnBarrier(_ id: SessionID) -> Bool {
        queuedRunningTurnsBySessionID[id]?.isEmpty == false
            || pendingPermissionTurnBoundariesBySessionID[id]?.isEmpty == false
            || queuedTurnAwaitingStartSessionIDs.contains(id)
    }

    func retryQueuedTurnRestoreIfNeeded() {
        guard queuedTurnRestoreFailure != nil,
              currentQueuedTurnProfileID == appStore.notificationRoutingProfileID else { return }
        reloadQueuedTurns()
    }

    func reloadQueuedTurns() {
        let profileID = appStore.notificationRoutingProfileID
        if currentQueuedTurnProfileID != profileID {
            pendingQueueHistoryChecks = QueuedHistoryChecks()
            unpersistedQueueReceipts.removeAll()
        }
        currentQueuedTurnProfileID = profileID
        queuedBackgroundDispatchBySessionID.removeAll()
        queuedServerSubmissionAwaitingOutcomeBySessionID.removeAll()
        queuedServerSubmissionStartedBeforeOutcomeClientMessageIDs.removeAll()
        interruptedAtQueueLimit.removeAll()
        var repair: QueuedTurnProfileSnapshot?
        do {
            var snapshot = try queuedTurnStore.load(profileID: profileID)
            guard snapshot.profileID == profileID else { throw QueuedTurnStoreError.invalidProfile }
            try snapshot.validateRouting()
            // 没有 server receipt 的 dispatching 项在 RPC 确认前中断，必须阻止盲目重放。
            // 已持久化 submissionID 的项已确认入队，重启后保持 dispatching 并等 items 对账。
            var interrupted: [ClientMessageID: InterruptedAtLimit] = [:]
            lazy var notice = L10n.text("ui.the_last_sending_was_interrupted_before_confirmation_checking")
            for sessionID in snapshot.queuesBySessionID.keys {
                guard var queue = snapshot.queuesBySessionID[sessionID] else { continue }
                for index in queue.indices
                where queue[index].dispatchState == .dispatching
                    && queue[index].serverSubmissionID == nil {
                    interrupted[queue[index].id] = InterruptedAtLimit(originalError: queue[index].lastError, notice: notice)
                    queue[index].dispatchState = .needsConfirmation
                    queue[index].lastError = notice
                }
                snapshot.queuesBySessionID[sessionID] = queue
            }
            var sizeWarning: QueuedTurnStoreError?
            if !interrupted.isEmpty {
                repair = snapshot
                do {
                    try queuedTurnStore.save(snapshot)
                } catch QueuedTurnStoreError.storageTooLarge(let limit) {
                    // The original v1 file was valid. Its unreceipted dispatches
                    // still require confirmation on every restart. Show that
                    // state so a user can shrink the queue. Any edit or dispatch
                    // must pass the ordinary atomic save before it takes effect.
                    interruptedAtQueueLimit = interrupted
                    sizeWarning = .storageTooLarge(maximumBytes: limit)
                }
            }
            queuedTurnRestoreFailure = nil
            queuedRunningTurnsBySessionID = snapshot.queuesBySessionID.filter { !$0.value.isEmpty }
            pendingPermissionTurnBoundariesBySessionID = snapshot.pendingPermissionTurnBoundariesBySessionID
            permissionTurnRetryRequirementsByClientMessageID = snapshot.permissionTurnRetryRequirementsByClientMessageID
            queuedTurnStorageErrorMessage = sizeWarning?.localizedDescription
        } catch {
            // Empty in-memory state must never overwrite an unreadable file.
            queuedTurnRestoreFailure = QueuedTurnRestoreFailure(error: error, repair: repair)
            queuedRunningTurnsBySessionID = [:]
            pendingPermissionTurnBoundariesBySessionID = [:]
            permissionTurnRetryRequirementsByClientMessageID = [:]
            reportQueuedTurnStorageError(error, fallback: L10n.text("ui.queue_restore_failed"))
        }
    }

    // 上次写入失败、恢复未完成或存在待保存的回执时，原样编辑也要重试正常保存路径。
    var canSkipUnchangedQueueSave: Bool {
        queuedTurnRestoreFailure == nil && queuedTurnStorageErrorMessage == nil
            && interruptedAtQueueLimit.isEmpty && unpersistedQueueReceipts.isEmpty
    }

    func persistQueuedTurns() throws {
        if let queuedTurnRestoreFailure { throw queuedTurnRestoreFailure.error }
        let profileID = currentQueuedTurnProfileID ?? appStore.notificationRoutingProfileID
        let snapshot = QueuedTurnProfileSnapshot(
            profileID: profileID,
            queuesBySessionID: queuedRunningTurnsBySessionID.filter { !$0.value.isEmpty },
            pendingPermissionTurnBoundariesBySessionID: pendingPermissionTurnBoundariesBySessionID,
            permissionTurnRetryRequirementsByClientMessageID: permissionTurnRetryRequirementsByClientMessageID
        )
        do {
            try queuedTurnStore.save(snapshot)
            interruptedAtQueueLimit.removeAll()
        } catch QueuedTurnStoreError.storageTooLarge(let limit) where !interruptedAtQueueLimit.isEmpty {
            // Several recovery notices can exceed the space freed by one removal.
            // Preserve only untouched interruptions in their original v1 form.
            // A dispatch without a receipt is always ambiguous at load time.
            var compact = snapshot
            var remaining: [ClientMessageID: InterruptedAtLimit] = [:]
            for (id, entries) in snapshot.queuesBySessionID {
                var queue = entries
                for index in entries.indices {
                    let entry = entries[index]
                    guard let original = interruptedAtQueueLimit[entry.id], entry.dispatchState == .needsConfirmation,
                          entry.serverSubmissionID == nil, entry.lastError == original.notice else { continue }
                    queue[index].dispatchState = .dispatching
                    queue[index].lastError = original.originalError
                    remaining[entry.id] = original
                }
                compact.queuesBySessionID[id] = queue
            }
            guard !remaining.isEmpty else { throw QueuedTurnStoreError.storageTooLarge(maximumBytes: limit) }
            try queuedTurnStore.save(compact)
            interruptedAtQueueLimit = remaining
            queuedTurnStorageErrorMessage = QueuedTurnStoreError.storageTooLarge(maximumBytes: limit).localizedDescription
        }
    }

    // A lost connection and a failed send have the same persistence rule.
    // The original dispatch is safe to keep only when no receipt was saved.
    func markInterruptedQueuedDispatches(
        sessionID: SessionID, clientMessageID: ClientMessageID? = nil, message: String
    ) {
        guard var queue = queuedRunningTurnsBySessionID[sessionID] else { return }
        var interrupted: [ClientMessageID: InterruptedAtLimit] = [:]
        var changed = false
        for index in queue.indices where queue[index].dispatchState == .dispatching {
            let item = queue[index]
            if let clientMessageID {
                guard item.id == clientMessageID else { continue }
            } else if item.serverSubmissionID != nil {
                continue
            }
            if item.serverSubmissionID == nil {
                interrupted[item.id] = InterruptedAtLimit(originalError: item.lastError, notice: message)
            }
            queue[index].dispatchState = .needsConfirmation
            queue[index].lastError = message
            changed = true
        }
        guard changed else { return }
        _ = mutateAndPersistQueuedTurns(interruptions: interrupted) {
            queuedRunningTurnsBySessionID[sessionID] = queue
        }
    }

    @discardableResult
    func mutateAndPersistQueuedTurns(_ mutation: () -> Void) -> Bool {
        mutateAndPersistQueuedTurns(interruptions: [:], mutation)
    }

    private func mutateAndPersistQueuedTurns(
        interruptions: [ClientMessageID: InterruptedAtLimit], _ mutation: () -> Void
    ) -> Bool {
        if let queuedTurnRestoreFailure {
            reportQueuedTurnStorageError(queuedTurnRestoreFailure.error, fallback: L10n.text("ui.queue_restore_failed"))
            return false
        }
        let previous = queuedRunningTurnsBySessionID
        let previousPermissionBoundaries = pendingPermissionTurnBoundariesBySessionID
        let previousRetryRequirements = permissionTurnRetryRequirementsByClientMessageID
        let previousStartedIDs = queuedTurnStartedIDBySessionID
        let previousRunning = pendingQueueHistoryChecks.runningTurnBySessionID
        mutation()
        do {
            try persistQueuedTurns()
            // A deletion, edit or successful recovery can retire a pending receipt.
            for id in Array(unpersistedQueueReceipts.keys) {
                let retained = Set((queuedRunningTurnsBySessionID[id] ?? []).lazy
                    .filter { $0.retryState != .edited }.map(\.id))
                let permissions = Set((pendingPermissionTurnBoundariesBySessionID[id] ?? []).map(\.clientMessageID))
                unpersistedQueueReceipts[id]?.retain(retained, permissions: permissions)
                if unpersistedQueueReceipts[id]?.isEmpty == true { unpersistedQueueReceipts[id] = nil }
            }
            if interruptedAtQueueLimit.isEmpty { queuedTurnStorageErrorMessage = nil }
            return true
        } catch QueuedTurnStoreError.storageTooLarge(let limit) where !interruptions.isEmpty {
            // Only the notice and confirmation flag changed. The unmodified
            // file reconstructs that same barrier on the next launch.
            interruptedAtQueueLimit.merge(interruptions) { _, latest in latest }
            queuedTurnStorageErrorMessage = QueuedTurnStoreError.storageTooLarge(maximumBytes: limit).localizedDescription
            return true
        } catch {
            queuedRunningTurnsBySessionID = previous
            pendingPermissionTurnBoundariesBySessionID = previousPermissionBoundaries
            permissionTurnRetryRequirementsByClientMessageID = previousRetryRequirements
            queuedTurnStartedIDBySessionID = previousStartedIDs
            pendingQueueHistoryChecks.runningTurnBySessionID = previousRunning
            let reason = (error as? CocoaError)?.code == .fileWriteOutOfSpace
                ? L10n.text("ui.queue_free_space_before_retry")
                : L10n.text("ui.please_try_again_later")
            reportQueuedTurnStorageError(error, fallback: L10n.format("ui.failed_to_save_local_queue_value", reason))
            return false
        }
    }

    func reportQueuedTurnStorageError(_ error: Error, fallback: String) {
        // 队列自身的版本和容量提示可直接展示，文件系统错误可能含文件名，只放在详情里。
        let message = (error as? QueuedTurnStoreError)?.localizedDescription ?? fallback
        queuedTurnStorageErrorMessage = message
        setErrorMessage(message, presentation: UserFacingError(
            category: .unknown, message: message, technicalDetail: error.localizedDescription
        ))
    }

    func queuedTurnLocation(
        clientMessageID: ClientMessageID
    ) -> (sessionID: SessionID, index: Int)? {
        for (sessionID, queue) in queuedRunningTurnsBySessionID {
            if let index = queue.firstIndex(where: { $0.clientMessageID == clientMessageID }) {
                return (sessionID, index)
            }
        }
        return nil
    }

    func setQueuedTurns(_ queue: [QueuedTurnEntry], sessionID: SessionID) {
        if queue.isEmpty {
            queuedRunningTurnsBySessionID.removeValue(forKey: sessionID)
            queuedTurnStartedIDBySessionID.removeValue(forKey: sessionID)
            pendingQueueHistoryChecks.runningTurnBySessionID[sessionID] = nil
        } else {
            queuedRunningTurnsBySessionID[sessionID] = queue
        }
    }

    static func safePreviewFilename(_ rawName: String) -> String {
        let fallback = "preview"
        let lastComponent = (rawName as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lastComponent.isEmpty else {
            return fallback
        }
        let blocked = CharacterSet(charactersIn: "/\\:\u{0}")
        let cleaned = lastComponent
            .components(separatedBy: blocked)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }

    var selectedProject: AgentProject? {
        guard let selectedProjectID else {
            return nil
        }
        return sidebarProjectsByID[selectedProjectID] ?? projectsByID[selectedProjectID]
    }

    var selectedSession: AgentSession? {
        guard let selectedSessionID else {
            return nil
        }
        return sessionsByID[selectedSessionID]
    }

    var selectedThreadGoal: ThreadGoal? {
        guard let session = selectedSession else {
            return nil
        }
        return Self.matchingThreadGoal(for: session, context: contextStore.context(for: session.id))
    }

    var selectedForegroundActivity: SessionForegroundActivity? {
        if isRefreshingSelectedSession {
            return .refreshing
        }
        guard let selectedSessionID else {
            return nil
        }
        guard selectedSession?.isRunning == true else {
            return nil
        }
        return foregroundActivityBySessionID[selectedSessionID]
    }

    var selectedRuntimeActivitySnapshot: RuntimeActivitySnapshot? {
        guard let selectedSessionID else {
            return nil
        }
        guard selectedSession?.isRunning == true else {
            return nil
        }
        return runtimeActivityBySessionID[selectedSessionID]
    }

    func foregroundActivity(for sessionID: SessionID) -> SessionForegroundActivity? {
        guard sessionsByID[sessionID]?.isRunning == true else {
            return nil
        }
        return foregroundActivityBySessionID[sessionID]
    }

    func runtimeActivitySnapshot(for sessionID: SessionID) -> RuntimeActivitySnapshot? {
        guard sessionsByID[sessionID]?.isRunning == true else {
            return nil
        }
        return runtimeActivityBySessionID[sessionID]
    }

    var selectedGitStatusPath: String? {
        if let session = selectedSession, !session.dir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return session.dir
        }
        return selectedProject?.path
    }

    var selectedCommandActionPath: String? {
        selectedGitStatusPath
    }

    var selectedCommandActions: [AgentCommandAction] {
        guard let path = selectedCommandActionPath else {
            return []
        }
        return commandActionsByPath[path] ?? []
    }

    var selectedCommandActionErrorMessage: String? {
        guard let path = selectedCommandActionPath else {
            return nil
        }
        return commandActionErrorByPath[path]
    }

    var selectedCommandActionResult: CommandActionRunResponse? {
        guard let path = selectedCommandActionPath else {
            return nil
        }
        return commandActionResultByPath[path]
    }

    var selectedCommandActionHistory: [CommandActionRunResponse] {
        guard let path = selectedCommandActionPath else {
            return []
        }
        return commandActionHistoryByPath[path] ?? []
    }

    var selectedQueuedCommandActionIDs: [String] {
        guard let path = selectedCommandActionPath else {
            return []
        }
        return queuedCommandActionIDsByPath[path] ?? []
    }

    var isRunningCommandAction: Bool {
        runningCommandActionID != nil
    }

    var selectedGitStatus: GitStatusResponse? {
        gitStatus(for: selectedGitStatusPath)
    }

    var selectedGitStatusErrorMessage: String? {
        gitStatusError(for: selectedGitStatusPath)
    }

    var selectedGitActionErrorMessage: String? {
        gitActionError(for: selectedGitStatusPath)
    }

    var selectedPullRequestURL: String? {
        pullRequestURL(for: selectedGitStatusPath)
    }

    var selectedPullRequestStatus: GitPullRequestStatusResponse? {
        pullRequestStatus(for: selectedGitStatusPath)
    }

    var selectedPullRequestStatusErrorMessage: String? {
        pullRequestStatusError(for: selectedGitStatusPath)
    }

    func gitStatus(for path: String?) -> GitStatusResponse? {
        workspaceGitStore.gitStatus(for: path)
    }

    func gitStatusError(for path: String?) -> String? {
        workspaceGitStore.gitStatusError(for: path)
    }

    func gitActionError(for path: String?) -> String? {
        workspaceGitStore.gitActionError(for: path)
    }

    func gitQuickPublishResult(for path: String?) -> GitQuickPublishResponse? {
        workspaceGitStore.gitQuickPublishResult(for: path)
    }

    func gitTestFlightStatus(for path: String?) -> GitTestFlightStatusResponse? {
        workspaceGitStore.gitTestFlightStatus(for: path)
    }

    func gitTestFlightError(for path: String?) -> String? {
        workspaceGitStore.gitTestFlightError(for: path)
    }

    func pullRequestURL(for path: String?) -> String? {
        workspaceGitStore.pullRequestURL(for: path)
    }

    func pullRequestStatus(for path: String?) -> GitPullRequestStatusResponse? {
        workspaceGitStore.pullRequestStatus(for: path)
    }

    func pullRequestStatusError(for path: String?) -> String? {
        workspaceGitStore.pullRequestStatusError(for: path)
    }
}
