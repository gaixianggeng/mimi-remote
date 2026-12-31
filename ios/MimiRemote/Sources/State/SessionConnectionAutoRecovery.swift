import Foundation
import SwiftUI

enum SessionConnectionRecoveryMode: Equatable, Sendable {
    case manual
    case automatic
}

/// 前台有界自动恢复的纯输入快照。把全部状态判定折叠为值类型，方便单元测试覆盖每条边界条件。
struct SessionConnectionAutoRecoveryInput: Equatable {
    let isSceneActive: Bool
    let isConfigured: Bool
    let hasNoConfiguredHost: Bool
    let isCredentialMemorySuspended: Bool
    let isAppInBackground: Bool
    let isNetworkUnavailable: Bool
    let connectionStatus: ConnectionStatus
    let isMissingTailcatEndpoint: Bool
    let isEstablishingConnection: Bool
    let isConnectionChangeInProgress: Bool
    let hasConnectionTermination: Bool
    let requiresRePairing: Bool
    let isPolicyRejected: Bool
    let isAuthenticationRejected: Bool
    let hostScope: HostScope

    var isEffectivelyConnected: Bool {
        connectionStatus.isConnected && !isMissingTailcatEndpoint
    }

    /// 当前是否处于可由前台自动恢复处理的失败态（含 Tailcat 代理端口丢失但状态未翻新的场景）。
    var isRecoverableFailure: Bool {
        guard !isEffectivelyConnected else { return false }
        if case .failed = connectionStatus {
            return true
        }
        if isMissingTailcatEndpoint, connectionStatus != .testing {
            return true
        }
        return false
    }

    var hasBlockingCondition: Bool {
        !isSceneActive
            || !isConfigured
            || hasNoConfiguredHost
            || isCredentialMemorySuspended
            || isAppInBackground
            || isNetworkUnavailable
            || isEstablishingConnection
            || isConnectionChangeInProgress
            || hasConnectionTermination
            || requiresRePairing
            || isPolicyRejected
            || isAuthenticationRejected
    }

    var canScheduleAutoRecovery: Bool {
        !hasBlockingCondition && isRecoverableFailure
    }

    /// 自动恢复发出的 preflight 会短暂将 `connectionStatus` 置为 `.testing`；只要未触发真实中止条件，
    /// 就不能把自身正在执行的尝试取消掉。
    var canContinueInFlightAttempt: Bool {
        !hasBlockingCondition && !isEffectivelyConnected
    }

    @MainActor
    static func classifyNonRecoverableFailure(
        connectionStatus: ConnectionStatus,
        lastError: String?,
        appTermination: ConnectionTerminationStatus?,
        sessionTermination: ConnectionTerminationStatus?,
        requiresRePairing: Bool,
        sessionErrorCategory: UserFacingErrorCategory?,
        latestTailcatFailure: TailcatConnectionFailure?
    ) -> (isAuthentication: Bool, isPolicy: Bool) {
        var rawMessages: [String] = []
        if case .failed(let statusMessage) = connectionStatus, !statusMessage.isEmpty {
            rawMessages.append(statusMessage)
        }
        if let lastError, !lastError.isEmpty {
            rawMessages.append(lastError)
        }

        let isAuthentication = appTermination == .credentialsInvalid
            || sessionTermination == .credentialsInvalid
            || requiresRePairing
            || sessionErrorCategory == .authenticationExpired
            || latestTailcatFailure?.resolvedCause == .authentication
            || rawMessages.contains(where: isAuthenticationFailureMessage)

        let isPolicy = sessionErrorCategory == .policyRejected
            || latestTailcatFailure?.resolvedCause == .policy
            || rawMessages.contains(where: isPolicyOrIdentityFailureMessage)

        return (isAuthentication: isAuthentication, isPolicy: isPolicy)
    }

    @MainActor
    private static func isAuthenticationFailureMessage(_ raw: String) -> Bool {
        if InitialConnectionErrorClassifier.isCredentialRejection(raw) {
            return true
        }
        // 连接测试可能只留下已本地化的终止文案，外层传输错误不一定保留 HTTP 状态码。
        if [AppLanguage.english, .simplifiedChinese].contains(where: { language in
            raw.contains(L10n.text("ui.the_access_code_has_expired_and_automatic_retries", language: language))
        }) { return true }
        let hasHTTP403 = raw.range(of: #"(^|\D)403(\D|$)"#, options: .regularExpression) != nil
        guard hasHTTP403 else { return false }
        if AgentAPIError.hasCredentialRejectionEvidence(message: raw, authenticationChallenge: nil) {
            return true
        }
        return raw.range(of: #"\bforbidden\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    @MainActor
    private static func isPolicyOrIdentityFailureMessage(_ raw: String) -> Bool {
        if UserFacingError.isConnectionPolicyRejection(raw)
            || SessionStore.isDeterministicGatewayPolicyFailure(raw)
            || isProtocolIncompatibilityMessage(raw) {
            return true
        }
        if raw == ConnectionProfileError.installationIdentityRequired.errorDescription {
            return true
        }
        // 安装身份不匹配是确定性错误（同一地址变成了另一台电脑），自动重试无法自愈。
        let mismatchSample = ConnectionProfileError.installationIdentityMismatch(profileName: "__HOST__")
            .errorDescription ?? ""
        if let range = mismatchSample.range(of: "__HOST__") {
            let prefix = String(mismatchSample[..<range.lowerBound])
            let suffix = String(mismatchSample[range.upperBound...])
            if !prefix.isEmpty, raw.hasPrefix(prefix), raw.hasSuffix(suffix) {
                return true
            }
        }
        return false
    }

    @MainActor
    private static func isProtocolIncompatibilityMessage(_ raw: String) -> Bool {
        if raw.range(of: #"\bhttp\s*426\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        let templateKeys = [
            "ui.agentd_protocol_metadata_invalid_values",
            "ui.agentd_protocol_server_too_old_values",
            "ui.agentd_protocol_client_too_old_values",
            "ui.agentd_websocket_protocol_incompatible_values",
        ]
        return templateKeys.contains { key in
            [AppLanguage.english, .simplifiedChinese].contains { language in
                let template = L10n.text(key, language: language)
                guard let placeholder = template.range(of: "%@") else {
                    return raw == template
                }
                let prefix = String(template[..<placeholder.lowerBound])
                return !prefix.isEmpty && raw.contains(prefix)
            }
        }
    }

    @MainActor
    static func make(
        isSceneActive: Bool,
        appStore: AppStore,
        sessionStore: SessionStore,
        tailcatController: TailcatExperimentController?
    ) -> Self {
        let latestTailcatFailure = tailcatController?.activeFailure(for: appStore.activeConnectionProfileID)
        let classified = classifyNonRecoverableFailure(
            connectionStatus: appStore.connectionStatus,
            lastError: appStore.lastError,
            appTermination: appStore.connectionTermination,
            sessionTermination: sessionStore.connectionTermination,
            requiresRePairing: appStore.requiresRePairing,
            sessionErrorCategory: sessionStore.errorPresentation?.category,
            latestTailcatFailure: latestTailcatFailure
        )
        return SessionConnectionAutoRecoveryInput(
            isSceneActive: isSceneActive,
            isConfigured: appStore.isConfigured,
            hasNoConfiguredHost: appStore.hasNoConfiguredHost,
            isCredentialMemorySuspended: appStore.isCredentialMemorySuspended,
            isAppInBackground: sessionStore.isAppInBackground,
            isNetworkUnavailable: sessionStore.isNetworkUnavailable,
            connectionStatus: appStore.connectionStatus,
            isMissingTailcatEndpoint: sessionStore.isMissingTailcatEndpoint,
            isEstablishingConnection: sessionStore.isEstablishingConnection,
            isConnectionChangeInProgress: sessionStore.isConnectionChangeInProgress,
            hasConnectionTermination: appStore.connectionTermination != nil || sessionStore.connectionTermination != nil,
            requiresRePairing: appStore.requiresRePairing,
            isPolicyRejected: classified.isPolicy,
            isAuthenticationRejected: classified.isAuthentication,
            hostScope: appStore.activeHostScope
        )
    }
}

/// 统一协调主界面手动重试与前台有界退避自动恢复。
///
/// - 手动重试：开启 `beginConnectionWarmUp()` 给出明确重连过渡、合并重复点击、优先恢复 Tailcat 隧道、
///   强制预检并刷新会话库与当前宽屏目录，同时重置本轮自动恢复退避预算。
/// - 自动恢复：前台可恢复失败态下按 5s → 15s → 30s → 60s 静默尝试最多 4 次；不进入整页预热态，
///   在退后台、切主机、离线、手动重试、已连接或鉴权/策略终态时立即取消。
@MainActor
final class SessionConnectionAutoRecovery: ObservableObject {
    nonisolated static let defaultBackoffDelays: [Duration] = [
        .seconds(5),
        .seconds(15),
        .seconds(30),
        .seconds(60),
    ]

    private let backoffDelays: [Duration]
    private let sleep: (Duration) async throws -> Void

    @Published private(set) var isManualRetryInFlight = false
    /// 仅在自动恢复成功时递增，用于通知活跃宽屏会话页按需补刷目录分页。
    @Published private(set) var lastAutoRecoverySuccessRevision: UInt64 = 0

    private(set) var completedAttemptsInEpisode = 0
    private(set) var hasExhaustedEpisode = false
    private enum AttemptPhase { case idle, checking, refreshing }
    private var attemptPhase: AttemptPhase = .idle
    var isAttemptInFlight: Bool { attemptPhase != .idle }

    private var episodeHostScope: HostScope?
    private var scheduleGeneration: UInt64 = 0
    private var scheduledTask: Task<Void, Never>?
    private var manualRetryTask: (
        scope: ConnectionProbeScope, changeGeneration: Int, task: Task<Bool, Never>,
        releaseWarmUp: (@MainActor () -> Void)?
    )?

    var isScheduled: Bool {
        scheduledTask != nil
    }

    init(
        backoffDelays: [Duration] = SessionConnectionAutoRecovery.defaultBackoffDelays,
        sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.backoffDelays = backoffDelays
        self.sleep = sleep
    }

    deinit {
        scheduledTask?.cancel()
        manualRetryTask?.task.cancel()
    }

    /// 取消当前等待/在途自动恢复，但不重置当前失败周期已消耗的次数（用于退后台、离线、终态等场景）。
    func cancelScheduledTask() {
        scheduleGeneration &+= 1
        scheduledTask?.cancel()
        scheduledTask = nil
        attemptPhase = .idle
    }

    /// 重置当前失败周期的退避计数并取消旧任务（用于手动重试、回到前台、网络恢复或恢复已连接）。
    func resetEpisode() {
        cancelScheduledTask()
        completedAttemptsInEpisode = 0
        hasExhaustedEpisode = false
        episodeHostScope = nil
    }

    func reconcile(
        input: SessionConnectionAutoRecoveryInput,
        currentInput: @escaping @MainActor () -> SessionConnectionAutoRecoveryInput,
        attemptRecovery: @escaping @MainActor () async -> Bool
    ) {
        if let episodeHostScope, episodeHostScope != input.hostScope {
            resetEpisode()
        }
        if let manualRetryTask, manualRetryTask.scope.host != input.hostScope || input.isConnectionChangeInProgress
            || input.isAppInBackground || input.isCredentialMemorySuspended {
            manualRetryTask.task.cancel()
            // 旧传输可能不响应取消。仅归还本次预热，不阻塞下一轮前台恢复。
            manualRetryTask.releaseWarmUp?()
            self.manualRetryTask = nil
            isManualRetryInFlight = false
        }

        if input.isEffectivelyConnected {
            // 本轮预检先发布已连接，目录和会话刷新随后完成。仅放行该段收尾；
            // 外部先连上、主机切换或进入不可重试状态时仍取消当前任务。
            if attemptPhase == .refreshing, episodeHostScope == input.hostScope,
               !input.hasBlockingCondition { return }
            resetEpisode()
            return
        }

        if isManualRetryInFlight {
            cancelScheduledTask()
            return
        }

        if isAttemptInFlight,
           episodeHostScope == input.hostScope,
           input.canContinueInFlightAttempt {
            return
        }

        guard input.canScheduleAutoRecovery else {
            cancelScheduledTask()
            return
        }

        if scheduledTask != nil, episodeHostScope == input.hostScope {
            return
        }
        if hasExhaustedEpisode, episodeHostScope == input.hostScope {
            return
        }
        guard !backoffDelays.isEmpty else {
            hasExhaustedEpisode = true
            episodeHostScope = input.hostScope
            return
        }

        scheduleGeneration &+= 1
        let generation = scheduleGeneration
        let scope = input.hostScope
        episodeHostScope = scope

        scheduledTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.scheduleGeneration == generation {
                    self.scheduledTask = nil
                    self.attemptPhase = .idle
                }
            }

            while self.completedAttemptsInEpisode < self.backoffDelays.count {
                guard !Task.isCancelled, self.scheduleGeneration == generation else { return }
                let delay = self.backoffDelays[self.completedAttemptsInEpisode]
                do {
                    try await self.sleep(delay)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.scheduleGeneration == generation else { return }

                let liveInput = currentInput()
                guard liveInput.hostScope == scope,
                      liveInput.canScheduleAutoRecovery,
                      !self.isManualRetryInFlight else {
                    return
                }

                self.completedAttemptsInEpisode += 1
                self.attemptPhase = .checking
                let succeeded = await attemptRecovery()
                // 旧任务可能不响应取消，不能在换代后清掉新主机的进行中状态。
                guard !Task.isCancelled, self.scheduleGeneration == generation else { return }
                self.attemptPhase = .idle
                if succeeded {
                    self.completedAttemptsInEpisode = 0
                    self.hasExhaustedEpisode = false
                    self.episodeHostScope = nil
                    self.lastAutoRecoverySuccessRevision &+= 1
                    return
                }

                let postInput = currentInput()
                guard postInput.hostScope == scope,
                      postInput.canScheduleAutoRecovery,
                      !self.isManualRetryInFlight else {
                    return
                }
            }

            if !Task.isCancelled, self.scheduleGeneration == generation {
                self.hasExhaustedEpisode = true
            }
        }
    }

    /// 手动重试还会等待旧探测退出，必须在第一次挂起前记住原来的选择和错误。
    struct RecoveryRequest {
        let selection: SessionSelectionLease
        let hostErrorRevision: UInt64?

        @MainActor
        init(_ store: SessionStore) {
            selection = store.currentSelectionLease()
            guard let message = store.errorMessage, store.errorMessageOrigin != .writerConflict,
                  store.errorPresentation?.category != .policyRejected else {
                hostErrorRevision = nil
                return
            }
            // 早期连接路径也会以默认来源写入本地化的超时说明。
            if store.errorMessageOrigin == .connectionProbe || store.appStore.lastError == message
                || store.appStore.connectionStatus == .failed(message) {
                hostErrorRevision = store.errorMessageRevision
            } else if selection.sessionID == nil, case .failed(let reason) = store.appStore.connectionStatus,
                      UserFacingError.category(forRawMessage: reason) == .timedOut,
                      UserFacingError.category(forRawMessage: message) == .timedOut {
                hostErrorRevision = store.errorMessageRevision
            } else {
                hostErrorRevision = nil
            }
        }
    }

    @discardableResult
    func performManualRetry(
        appStore: AppStore,
        sessionStore: SessionStore,
        tailcatController: TailcatExperimentController?,
        refreshActiveWorkspace: (@MainActor () async -> Void)? = nil
    ) async -> Bool {
        guard !appStore.hasNoConfiguredHost,
              appStore.isConfigured,
              !appStore.isCredentialMemorySuspended,
              appStore.connectionTermination == nil,
              sessionStore.connectionTermination == nil,
              !appStore.requiresRePairing else {
            return false
        }

        let scope = ConnectionProbeScope(appStore)
        guard !sessionStore.isConnectionChangeInProgress, !Task.isCancelled else { return false }
        let changeGeneration = sessionStore.connectionChangeGeneration
        let draining = isAttemptInFlight && episodeHostScope == scope.host ? scheduledTask : nil
        resetEpisode()

        if let existing = manualRetryTask {
            if existing.changeGeneration == changeGeneration, existing.scope.canVerifyAfterRouteChange(appStore) {
                return await existing.task.value
            }
            existing.task.cancel()
            existing.releaseWarmUp?()
            manualRetryTask = nil
        }

        let request = RecoveryRequest(sessionStore)
        let errorRevisionAtTap = sessionStore.errorMessageRevision
        isManualRetryInFlight = true
        let task = Task<Bool, Never> { @MainActor in
            // 取消不是同步释放。旧自动预检未退出前，同一主机的强制预检会被拒绝。
            await draining?.value
            guard !Task.isCancelled, scope.canVerifyAfterRouteChange(appStore),
                  sessionStore.connectionChangeGeneration == changeGeneration,
                  !sessionStore.isConnectionChangeInProgress else { return false }
            // 自动预检会暂时把原机错误换成 .testing。取消后只重新识别点击时的同一条错误。
            let canRecheck = draining != nil && request.hostErrorRevision == nil
                && errorRevisionAtTap == sessionStore.errorMessageRevision
                && sessionStore.isSelectionLeaseCurrent(request.selection)
            return await Self.performUnifiedRecovery(
                mode: .manual,
                appStore: appStore,
                sessionStore: sessionStore,
                tailcatController: tailcatController,
                request: canRecheck ? RecoveryRequest(sessionStore) : request,
                onManualWarmUp: { [weak self] token in
                    self?.manualRetryTask?.releaseWarmUp = { sessionStore.endConnectionWarmUp(token) }
                },
                refreshActiveWorkspace: refreshActiveWorkspace
            )
        }
        manualRetryTask = (scope: scope, changeGeneration: changeGeneration, task: task, releaseWarmUp: nil)
        let result = await task.value
        if manualRetryTask?.task == task {
            manualRetryTask = nil
            isManualRetryInFlight = false
        }
        return result
    }

    @discardableResult
    static func performUnifiedRecovery(
        mode: SessionConnectionRecoveryMode,
        automaticCoordinator: SessionConnectionAutoRecovery? = nil,
        appStore: AppStore,
        sessionStore: SessionStore,
        tailcatController: TailcatExperimentController?,
        request: RecoveryRequest? = nil,
        onManualWarmUp: @MainActor (Int) -> Void = { _ in },
        refreshActiveWorkspace: (@MainActor () async -> Void)? = nil
    ) async -> Bool {
        guard !Task.isCancelled,
              !sessionStore.isAppInBackground,
              !sessionStore.isConnectionChangeInProgress,
              !appStore.hasNoConfiguredHost,
              appStore.isConfigured,
              !appStore.isCredentialMemorySuspended,
              appStore.connectionTermination == nil,
              sessionStore.connectionTermination == nil,
              !appStore.requiresRePairing else {
            return false
        }

        if mode == .automatic {
            guard !sessionStore.isNetworkUnavailable else { return false }
            let classified = SessionConnectionAutoRecoveryInput.classifyNonRecoverableFailure(
                connectionStatus: appStore.connectionStatus,
                lastError: appStore.lastError,
                appTermination: appStore.connectionTermination,
                sessionTermination: sessionStore.connectionTermination,
                requiresRePairing: appStore.requiresRePairing,
                sessionErrorCategory: sessionStore.errorPresentation?.category,
                latestTailcatFailure: tailcatController?.activeFailure(for: appStore.activeConnectionProfileID)
            )
            guard !classified.isAuthentication, !classified.isPolicy else {
                return false
            }
        }

        let probe = ConnectionProbeScope(appStore)
        let scope = probe.host
        let changeGeneration = sessionStore.connectionChangeGeneration
        let request = request ?? RecoveryRequest(sessionStore)
        let selection = request.selection
        let pathGeneration = sessionStore.networkPathGeneration

        func isStillValid() -> Bool {
            !Task.isCancelled
                && probe.canVerifyAfterRouteChange(appStore)
                && !appStore.hasNoConfiguredHost
                && sessionStore.connectionTermination == nil
                && !appStore.requiresRePairing
                && sessionStore.connectionChangeGeneration == changeGeneration
                && !sessionStore.isConnectionChangeInProgress
                && !sessionStore.isAppInBackground
                // 终态通知可能早于目录返回，SwiftUI 的 onChange 还没来得及取消本轮。
                && (mode == .manual || (!sessionStore.isNetworkUnavailable
                    && sessionStore.errorPresentation?.category != .policyRejected
                    && sessionStore.errorPresentation?.category != .authenticationExpired))
        }

        let warmUpToken = mode == .manual
            ? sessionStore.beginConnectionWarmUp()
            : SessionStore.invalidConnectionWarmUpToken
        if warmUpToken != SessionStore.invalidConnectionWarmUpToken {
            onManualWarmUp(warmUpToken)
        }
        defer {
            if warmUpToken != SessionStore.invalidConnectionWarmUpToken {
                sessionStore.endConnectionWarmUp(warmUpToken)
            }
        }

        if let tailcatController, tailcatController.isEnabled {
            if sessionStore.isNetworkUnavailable, appStore.tailcatExperimentEndpoint == nil {
                return false
            }
            let routeReady: Bool
            switch tailcatController.state {
            case .connected, .usingTemporaryRoute:
                routeReady = await tailcatController.recoverRouteFromForeground(appStore: appStore)
            default:
                routeReady = await tailcatController.prepareRoute(appStore: appStore)
            }
            guard isStillValid() else { return false }
            guard routeReady else {
                if !sessionStore.isNetworkUnavailable {
                    let message: String?
                    switch tailcatController.state {
                    case .failed(let failure):
                        message = failure
                    case .unavailable, .needsAddress:
                        message = tailcatController.state.connectionMethodSummary
                    default:
                        message = nil
                    }
                    if let message {
                        appStore.connectionStatus = .failed(message)
                        appStore.lastError = message
                    }
                }
                return false
            }
        }

        // 本轮允许先重建隧道。开始预检后，旧任务不能继续使用随后换代的线路。
        let preflightRoute = ConnectionProbeScope(appStore)
        func canUsePreflightRoute() -> Bool {
            isStillValid() && preflightRoute.canVerify(appStore)
                && (!appStore.isTailcatExperimentModeEnabled || appStore.hasVerifiedActiveTailcatRoute)
        }
        let preflightSucceeded = await appStore.preflightConnection(force: true)
        guard canUsePreflightRoute() else { return false }
        let isConnected = preflightSucceeded
            || (appStore.connectionStatus.isConnected && !sessionStore.isMissingTailcatEndpoint)
        guard isConnected else { return false }
        if mode == .automatic, preflightSucceeded, automaticCoordinator?.attemptPhase == .checking {
            automaticCoordinator?.attemptPhase = .refreshing
        }

        // 主机预检只能确认本次重试前的连接失败已经恢复，不能替会话确认新错误已解决。
        if request.hostErrorRevision == sessionStore.errorMessageRevision,
           sessionStore.isSelectionLeaseCurrent(selection) {
            sessionStore.setErrorMessage(nil)
        }

        let hasVisibleSessions = !sessionStore.sessions.isEmpty
        let needsWorkspaceCatalog = sessionStore.loadedWorkspaceCatalogScope != scope

        if needsWorkspaceCatalog {
            // 静默恢复已有会话时只补目录，避免整页进入加载态。
            if mode == .automatic, hasVisibleSessions {
                if (try? await sessionStore.refreshWorkspaceCatalog()) != nil, canUsePreflightRoute() {
                    sessionStore.loadedWorkspaceCatalogScope = scope
                }
            } else {
                _ = await sessionStore.refreshAll(
                    autoAttach: selection.projectID == nil, recoverySelection: selection, preserveSessionErrors: true
                )
            }
            guard canUsePreflightRoute() else { return false }
        }

        await sessionStore.resumeSuspendedSessionAfterPreflight(
            selection: selection, pathGeneration: pathGeneration, isCurrent: canUsePreflightRoute
        )
        guard canUsePreflightRoute() else { return false }
        if let refreshActiveWorkspace {
            await refreshActiveWorkspace()
            guard canUsePreflightRoute() else { return false }
        }
        if mode == .automatic || !needsWorkspaceCatalog,
           let projectID = selection.projectID, sessionStore.isSelectionLeaseCurrent(selection) {
            await sessionStore.refreshSessions(
                forProjectID: projectID, showLoading: false, clearErrorOnSuccess: false,
                activatesProject: false, foregroundLease: selection
            )
            guard canUsePreflightRoute() else { return false }
        }
        await sessionStore.refreshSessionLibraryIndex(authoritative: mode == .manual)

        return canUsePreflightRoute()
            && appStore.connectionStatus.isConnected
            && !sessionStore.isMissingTailcatEndpoint
    }
}

private struct SessionConnectionAutoRecoveryKey: EnvironmentKey {
    static let defaultValue: SessionConnectionAutoRecovery? = nil
}

private struct HasActiveMimiEntitlementKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var sessionConnectionAutoRecovery: SessionConnectionAutoRecovery? {
        get { self[SessionConnectionAutoRecoveryKey.self] }
        set { self[SessionConnectionAutoRecoveryKey.self] = newValue }
    }

    var hasActiveMimiEntitlement: Bool {
        get { self[HasActiveMimiEntitlementKey.self] }
        set { self[HasActiveMimiEntitlementKey.self] = newValue }
    }
}

/// 将前台自动恢复的观察点隔离在小修饰器中，避免根工作台视图的泛型链继续增长。
struct SessionConnectionAutoRecoveryLifecycle: ViewModifier {
    @ObservedObject var coordinator: SessionConnectionAutoRecovery
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var tailcatExperimentController: TailcatExperimentController
    @Environment(\.scenePhase) private var scenePhase
    @State private var wasBackgrounded = false

    func body(content: Content) -> some View {
        let input = currentInput()
        return content
            .onAppear {
                reconcile(input)
            }
            .onChange(of: scenePhase) { previous, phase in
                if phase == .background {
                    wasBackgrounded = true
                    coordinator.cancelScheduledTask()
                } else if phase == .active, previous == .background || wasBackgrounded {
                    wasBackgrounded = false
                    coordinator.resetEpisode()
                }
                reconcile(currentInput())
            }
            .onChange(of: sessionStore.isNetworkUnavailable) { wasOffline, isOffline in
                if wasOffline && !isOffline {
                    coordinator.resetEpisode()
                }
                reconcile(currentInput())
            }
            .onChange(of: sessionStore.networkPathGeneration) { _, _ in
                if !sessionStore.isNetworkUnavailable {
                    coordinator.resetEpisode()
                }
                reconcile(currentInput())
            }
            .onChange(of: input) { _, nextInput in
                reconcile(nextInput)
            }
            .onChange(of: appStore.connectionStatusRevision) { _, _ in
                reconcile(currentInput())
            }
            .onChange(of: coordinator.isManualRetryInFlight) { _, _ in
                reconcile(currentInput())
            }
    }

    private func currentInput() -> SessionConnectionAutoRecoveryInput {
        SessionConnectionAutoRecoveryInput.make(
            isSceneActive: scenePhase == .active,
            appStore: appStore,
            sessionStore: sessionStore,
            tailcatController: tailcatExperimentController
        )
    }

    private func reconcile(_ input: SessionConnectionAutoRecoveryInput) {
        coordinator.reconcile(
            input: input,
            currentInput: { currentInput() },
            attemptRecovery: {
                await SessionConnectionAutoRecovery.performUnifiedRecovery(
                    mode: .automatic,
                    automaticCoordinator: coordinator,
                    appStore: appStore,
                    sessionStore: sessionStore,
                    tailcatController: tailcatExperimentController
                )
            }
        )
    }
}
