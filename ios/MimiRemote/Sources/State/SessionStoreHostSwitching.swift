import Foundation

/// 外部配对链接在首次配对页上的进度；失败只保留原始描述，文案由页面统一友好化。
enum PairingLinkAttempt: Equatable {
    case idle
    case connecting
    case failed(String)
}

/// 外部链接等待前台时可以被接替，已经获准准备连接的链接保留展示所有权。
struct PairingLinkAttemptOwnership {
    struct Feedback {
        let connectionStatus: ConnectionStatus
        let connectionError: String?
        let route: ConnectionProfileRoute?
        let onboardingError: MappedPairingError?
        let reportedFailure: String?
    }

    let id = UUID()
    let previousFeedback: Feedback
    let activeProfileID: String?
    let profiles: [ConnectionProfile]
    let navigationRevision: UInt64

    @MainActor
    func isCurrent(in store: SessionStore) -> Bool {
        store.activePairingLinkAttempt?.id == id
            && store.notificationNavigation.navigationRevision == navigationRevision
            && store.appStore.activeConnectionProfileID == activeProfileID
            && store.appStore.matchesProfilesIgnoringHostPlatform(profiles)
    }
}

/// 换电脑请求之间的取代关系（#801）。一台电脑握手慢时，用户可以改选或取消，
/// 不必等它的预热时限耗尽；显式配对、改地址等其它连接变更仍然互斥。
struct ConnectionSwitchSupersession {
    /// 最新一次换电脑选择；排队中的旧选择被唤醒后发现自己不是最新就放弃。
    var latestRequestID: UUID?
    /// 在途的换电脑可被改选；外部配对由后续导航撤销。
    var inFlightIsSwitch = false
    /// 仅通知发起的切机受通知导航归属约束。保留意图直到回滚和隧道清理完成。
    var notificationIntent: UUID?
    /// 等在途变更回收的请求，变更结束时统一唤醒。
    var idleWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
}

struct HostSwitchNotice: Equatable {
    let id = UUID()
    let targetProfileID: String
    let targetName: String
    let targetRoute: ConnectionProfileRoute?
    let thisTimeMethod: HostSwitchConnectionMethod
    let previous: HostSwitchPreviousHost?
    let didSwitch: Bool
}

/// 一键接入的请求与二次确认共用同一份主机快照。切走再切回也会改变 scope 代次，
/// 旧确认不能重新获得授权；client 固定为最初的电脑，不能在确认时重新取当前电脑。
@MainActor
struct ManagedConnectionUpgradeContext {
    let id = UUID()
    let profile: ConnectionProfile
    private let hostScope: HostScope
    private let credentialFingerprint: String
    private let client: AgentAPIClient

    init(appStore: AppStore, client: AgentAPIClient) throws {
        guard let profile = appStore.activeConnectionProfile,
              let fingerprint = appStore.authenticatedCredentialFingerprint else {
            throw CancellationError()
        }
        self.profile = profile
        hostScope = appStore.activeHostScope
        credentialFingerprint = fingerprint
        self.client = client
    }

    func isCurrent(in appStore: AppStore) -> Bool {
        appStore.activeHostScope == hostScope &&
            appStore.activeConnectionProfile?.revision == profile.revision &&
            appStore.authenticatedCredentialFingerprint == credentialFingerprint
    }

    func requestPairingLink(
        confirmResetSelfHosted: Bool,
        appStore: AppStore
    ) async throws -> ManagedPairingLinkResponse {
        try checkCurrent(in: appStore)
        do {
            let response = try await client.managedPairingLink(confirmResetSelfHosted: confirmResetSelfHosted)
            try checkCurrent(in: appStore)
            return response
        } catch {
            // 迟到的 409 也必须失效，否则它会在另一台电脑上重新弹出危险操作确认。
            try checkCurrent(in: appStore)
            throw error
        }
    }

    func checkCurrent(in appStore: AppStore) throws {
        try Task.checkCancellation()
        guard isCurrent(in: appStore) else { throw CancellationError() }
    }

    func rollbackRelayActivation(requestID: UUID, appStore: AppStore) async {
        // 配对准备可能重建本地代理端口；只在原主机快照仍有效时使用刷新后的 endpoint。
        let endpoint = isCurrent(in: appStore) ? appStore.connectionEndpoint : client.endpoint
        let cleanupClient = AgentAPIClient(endpoint: endpoint, token: client.token)
        // 清理不随用户取消启用而取消；旧版电脑没有回滚接口时仍保留原来的失败处理。
        await Task { @MainActor in try? await cleanupClient.rollbackManagedRelay(requestID: requestID) }.value
    }

    func requestRelayActivation(
        requestID: UUID, appStore: AppStore, onRequestStart: @escaping @MainActor () -> Void
    ) async throws -> ManagedPairingLinkResponse {
        try checkCurrent(in: appStore)
        let result = try await client.activateManagedRelay(requestID: requestID) {
            try checkCurrent(in: appStore)
            onRequestStart()
        }
        try checkCurrent(in: appStore)
        return result
    }
}

// 多 Mac 连接变更、Profile 清理和暖快照恢复共享同一事务边界。
extension SessionStore {
    var isConnectionSwitchInProgress: Bool {
        connectionSwitchTargetProfileID != nil
    }

    /// 新增电脑、重新配对和更改线路也会独占代理，但没有切换目标。
    var isConnectionChangeInProgress: Bool {
        isConnectionSwitchInProgress || inFlightConnectionChangeGeneration != nil
    }

    func resetConnectionForSettingsChange(clearData: Bool = false) {
        invalidatePreparedConnectionChange()
        if let attemptID = activePairingLinkAttempt?.id {
            activePairingLinkAttempt = nil
            connectionSwitchSupersession.idleWaiters.removeValue(forKey: attemptID)?.resume()
            if pairingLinkAttempt == .connecting {
                pairingLinkAttempt = .idle
            }
        }
        hostSwitchNotice = nil
        lastReportedPairingLinkFailure = nil
        lastPairingLinkRoute = nil
        lastPairingOnboardingError = nil
        connectionTermination = nil
        appLifecycleSuspendedSessionID = nil
        networkSuspendedSessionID = nil
        clearResumingTurnWait()
        historyConfirmedInProgressTurnIDBySessionID.removeAll()
        disconnectWebSocket()
        activeWriterConflictLeases.removeAll()
        writerConflictRetryLease = nil
        desktopQueueVerifiedHostScopes.removeAll()
        let queues = desktopQueues
        desktopRecovery = nil
        desktopHandoffInFlight = nil
        desktopProgressCheckIDs.removeAll()
        desktopQueues.removeAll()
        if !clearData {
            restoreDesktopQueues(queues, from: appStore.activeHostScope)
        }
        if clearData {
            desktopOrigins.removeAll()
            stopNativeHarnessHostEvents()
            stopNativeHarnessDirectory()
            cancelMimiRelay()
            if !appStore.isConfigured {
                removeSessionIndexDiskCache(profileID: appStore.activeHostScope.profileID)
            }
            if !appStore.isConfigured, let profileID = currentQueuedTurnProfileID {
                removeSessionIndexDiskCache(profileID: profileID)
                do {
                    try queuedTurnStore.remove(profileID: profileID)
                    queuedTurnStorageErrorMessage = nil
                } catch {
                    reportQueuedTurnStorageError(error, fallback: L10n.text("ui.queue_cleanup_failed"))
                }
            }
            clearConnectionData()
        }
        setErrorMessage(nil)
        setStatusMessage(nil)
        // setStatusMessage(nil) 只收起信息提示；失败提示的重试闭包捕获的是旧主机上的会话，
        // 换连接后再点「重试」会把旧 thread ID 发给当前主机，所以连接边界上一并收起。
        dismissOperationFeedback()
    }

    @discardableResult
    func retryManagedConnection() async -> Bool {
        guard mimiRelay.task == nil, inFlightConnectionChangeGeneration == nil,
              !appStore.requiresRePairing, connectionTermination != .credentialsInvalid,
              let tailcatExperimentController else { return false }
        resetConnectionForSettingsChange()
        // 手动切换与自动启用、自动回退共用连接事务，防止并发替换底层线路。
        guard let generation = try? beginPreparedConnectionChange() else { return false }
        let scope = appStore.activeHostScope
        defer { finishPreparedConnectionChange(generation) }
        guard await tailcatExperimentController.retryManagedConnection(appStore: appStore) else {
            return false
        }
        guard appStore.activeHostScope == scope, !Task.isCancelled else { return false }
        return await refreshAfterConnectionCommit(maxWait: 10)
    }

    @discardableResult
    func useSavedConnectionRouteOnce(_ route: ConnectionProfileRoute) async -> Bool {
        guard mimiRelay.task == nil, inFlightConnectionChangeGeneration == nil,
              !appStore.requiresRePairing, connectionTermination != .credentialsInvalid,
              let tailcatExperimentController else { return false }
        resetConnectionForSettingsChange()
        // 手动切换与自动启用、自动回退共用连接事务，防止并发替换底层线路。
        guard let generation = try? beginPreparedConnectionChange() else { return false }
        let scope = appStore.activeHostScope
        defer { finishPreparedConnectionChange(generation) }
        guard await tailcatExperimentController.useSavedRouteOnce(route, appStore: appStore) else {
            return false
        }
        guard appStore.activeHostScope == scope, !Task.isCancelled else { return false }
        return await refreshAfterConnectionCommit(maxWait: 10)
    }

    @discardableResult
    func applyConnectionSettings(
        endpoint: String,
        token: String
    ) async throws -> Bool {
        try await performPreparedConnectionChange {
            try await self.appStore.prepareConnectionSettings(
                endpoint: endpoint,
                token: token,
                selection: self.appStore.inAppPairingSelection()
            )
        }
    }

    @discardableResult
    func addConnectionProfile(
        endpoint: String,
        token: String,
        displayName: String
    ) async throws -> Bool {
        try await performPreparedConnectionChange {
            try await self.appStore.prepareNewConnectionProfile(
                endpoint: endpoint,
                token: token,
                displayName: displayName
            )
        }
    }

    @discardableResult
    func switchConnectionProfile(
        id: String,
        notificationIntent: UUID? = nil,
        onAttempt: ((HostSwitchPreviousHost?) -> Void)? = nil
    ) async throws -> Bool {
        try Task.checkCancellation()
        if let notificationIntent {
            guard notificationNavigation.isCurrent(notificationIntent) else { throw CancellationError() }
        } else {
            notificationNavigation.userNavigated()
        }
        HostSwitchSignpost.event("host_switch_tap")
        try await supersedeInFlightConnectionSwitch(notificationIntent: notificationIntent)
        var pendingTargetName: String?
        var pendingTargetRoute: ConnectionProfileRoute?
        var pendingPreviousHost: HostSwitchPreviousHost?
        if let onAttempt {
            let previousHost = previousHostConnection()
            onAttempt(previousHost)
            if id != appStore.activeConnectionProfileID,
               let target = appStore.connectionProfiles.first(where: { $0.id == id }) {
                pendingTargetName = target.displayName
                pendingTargetRoute = target.routeForHostSwitch
                pendingPreviousHost = previousHost
            }
        }
        // 快速入口只执行 version + config 和一次可复用 initialize。候选在提交前失败时，
        // 当前 Mac 的档案和页面仍有效。Tailcat 候选的旧代理由 controller 尝试恢复。
        var committedRoute: PreparedConnectionRoute?
        var committedActiveEndpoint: String?
        let didSwitch = try await performPreparedConnectionChange(
            switchTargetProfileID: id,
            notificationIntent: notificationIntent,
            isNavigationCurrent: { notificationIntent.map(self.notificationNavigation.isCurrent) ?? true }
        ) {
            let prepared: PreparedConnectionSettings
            if let controller = self.tailcatExperimentController {
                prepared = try await controller.prepareConnectionProfileSwitch(
                    id: id,
                    appStore: self.appStore
                )
            } else {
                prepared = try await self.appStore.prepareConnectionProfileSwitch(id: id)
            }
            committedRoute = prepared.route
            committedActiveEndpoint = prepared.activeEndpoint
            return prepared
        }
        if didSwitch, let pendingTargetName {
            let committedMethod: HostSwitchConnectionMethod
            if appStore.isUsingLocalConnection {
                committedMethod = .local
            } else if let committedRoute {
                committedMethod = HostSwitchConnectionMethod(
                    preparedRoute: committedRoute,
                    activeEndpoint: committedActiveEndpoint
                )
            } else {
                committedMethod = .unknown
            }
            hostSwitchNotice = HostSwitchNotice(
                targetProfileID: id,
                targetName: appStore.activeConnectionProfile?.displayName ?? pendingTargetName,
                targetRoute: pendingTargetRoute,
                thisTimeMethod: committedMethod,
                previous: pendingPreviousHost,
                didSwitch: true
            )
        }
        return didSwitch
    }

    /// 只有核实上一台电脑仍是当前档案且 WebSocket 处于 connected 时，才允许界面写「仍在使用」。
    /// Tailcat 候选准备会先关旧代理；如果上一台也走 Tailcat，旧连接可能已中断，不打包票。
    func isPreviousHostStillConnected(
        previous: HostSwitchPreviousHost?,
        attemptedTargetRoute: ConnectionProfileRoute?
    ) -> Bool {
        guard let previous,
              appStore.activeConnectionProfileID == previous.profileID,
              webSocketStatus == .connected else {
            return false
        }
        if let connectedScope = connectedHostScope, connectedScope.profileID != previous.profileID {
            return false
        }
        if attemptedTargetRoute?.usesTailcat == true,
           previous.method == .mimiRelay || previous.method == .builtIn {
            return false
        }
        return true
    }

    private func previousHostConnection() -> HostSwitchPreviousHost? {
        guard let profile = appStore.activeConnectionProfile else { return nil }
        let method: HostSwitchConnectionMethod
        if appStore.isUsingLocalConnection {
            method = .local
        } else if case .usingTemporaryRoute(let temporary) = tailcatExperimentController?.state {
            method = HostSwitchConnectionMethod(route: temporary)
        } else if appStore.isTailcatExperimentModeEnabled {
            method = profile.connectionRoute.isManaged ? .mimiRelay : .builtIn
        } else {
            let endpoint = appStore.connectionEndpoint
            // 已保存的直连档案仍可能以 .configured 路由访问本机回环地址。
            if HostSwitchConnectionMethod.isDirectLoopbackEndpoint(endpoint) {
                method = .local
            } else {
                method = HostSwitchConnectionMethod(route: ConnectionProfileRoute.fromEndpoint(endpoint))
            }
        }
        return HostSwitchPreviousHost(
            profileID: profile.id,
            displayName: profile.displayName,
            method: method
        )
    }

    /// 改选会撤销旧切机。用户导航已撤销的外链也可能仍在释放隧道或回滚凭据，
    /// 当前请求应等它退出，不能抢占提交槽，也不能因为这段清理丢掉用户的点击。
    private func supersedeInFlightConnectionSwitch(notificationIntent: UUID?) async throws {
        let requestID = UUID()
        if let previous = connectionSwitchSupersession.latestRequestID {
            connectionSwitchSupersession.idleWaiters.removeValue(forKey: previous)?.resume()
        }
        connectionSwitchSupersession.latestRequestID = requestID
        while let generation = inFlightConnectionChangeGeneration {
            if connectionSwitchSupersession.inFlightIsSwitch {
                invalidatePreparedConnectionChange()
            } else if generation != externalPairingPreparationGeneration || generation == connectionChangeGeneration {
                throw ConnectionProfileError.operationInProgress
            }
            await waitForConnectionChange(generation, waiterID: requestID) {
                self.connectionSwitchSupersession.latestRequestID == requestID
            }
            guard connectionSwitchSupersession.latestRequestID == requestID, !Task.isCancelled,
                  notificationIntent.map(notificationNavigation.isCurrent) ?? true else {
                throw CancellationError()
            }
        }
    }

    /// 菜单里的「取消切换」：撤销在途和排队中的换电脑，留在当前电脑。
    func cancelConnectionSwitch() {
        if let requestID = connectionSwitchSupersession.latestRequestID {
            connectionSwitchSupersession.idleWaiters.removeValue(forKey: requestID)?.resume()
        }
        connectionSwitchSupersession.latestRequestID = nil
        guard inFlightConnectionChangeGeneration != nil,
              connectionSwitchSupersession.inFlightIsSwitch else { return }
        invalidatePreparedConnectionChange()
    }

    func deleteConnectionProfile(id: String) async throws {
        try await removePairedSource(id) {
            try await appStore.deleteConnectionProfile(id: id)
            try? tailcatExperimentController?.deleteProfileRoute(profileID: id)
            purgeConnectionProfileData(profileID: id)
            // 删除重复 endpoint 的非当前 Profile 后，旧版数据可能刚刚变为唯一可归属。
            reloadRecentWorkspaces()
        }
    }

    /// 当前 Mac 与非当前 Mac 共用同一条清理路径。先完成 Keychain 提交，再退役连接和清理
    /// Profile namespace，确保 Keychain 失败时旧页面、Runtime 与本地数据都保持原样。
    func clearCurrentConnectionProfile() async throws {
        let scope = appStore.activeHostScope
        try await removePairedSource(scope.profileID) {
            // 读取撤销凭据期间可能已经切机，不能删除刚刚切入的电脑。
            guard appStore.activeHostScope == scope else { throw CancellationError() }
            try await appStore.clearPairing()
            // 撤票可能耗时数秒。先完成本地清理，避免回包后重置新工作台。
            try? tailcatExperimentController?.deleteProfileRoute(profileID: scope.profileID)
            resetConnectionForSettingsChange(clearData: true)
            purgeConnectionProfileData(profileID: scope.profileID)
        }
    }

    private func removePairedSource(_ id: String, commit: () async throws -> Void) async throws {
        // 删除和配对都要跨 Keychain await 修改档案，必须共用提交槽。远端撤票不占用该槽。
        let generation = try beginPreparedConnectionChange()
        let store = pushRegistrationStore
        var client: AgentAPIClient?
        do {
            defer { finishPreparedConnectionChange(generation) }
            if let store {
                store.prepareForRemoval(id)
                client = try? await LockScreenApprovalRouting.maintenanceClient(profileID: id, appStore: appStore)
            }
            guard generation == connectionChangeGeneration, !Task.isCancelled else { throw CancellationError() }
            try await commit()
        } catch {
            store?.cancelRemoval(id)
            throw error
        }
        await store?.forgetSource(id, client: client)
    }

    private func purgeConnectionProfileData(profileID: String) {
        forgetInitialSessionLibrary(profileID: profileID)
        pushRegistrationStore?.resultCache.remove(profileID: profileID)
        // Profile 已删除后不再保留事务锁；token 同时失效，迟到请求不会重新写回已清理的偏好。
        discardSessionArchiveMutationState(profileID: profileID)
        removeSessionIndexDiskCache(profileID: profileID)
        conversationStore.remove(profileID: profileID)
        logStore.remove(profileID: profileID)
        contextStore.remove(profileID: profileID)
        terminalStreamStore.removeAll(profileID: profileID)
        recentWorkspaceStore.remove(profileID: profileID)
        sessionListPreferenceStore.remove(profileID: profileID)
        sessionHistoryReadStateStore.remove(profileID: profileID)
        sessionControlStateStore.remove(profileID: profileID)
        sessionReminderStore.remove(profileID: profileID)
        sessionReminderScheduler.cancel(profileID: profileID)
        workspaceAppearanceStore.remove(profileID: profileID)
        do {
            try queuedTurnStore.remove(profileID: profileID)
            queuedTurnStorageErrorMessage = nil
        } catch {
            // 档案凭据已经按 AppStore 的事务边界删除；本地队列清理失败不回滚凭据，
            // 只显式提示残留，避免界面误以为 Mac 连接仍然存在。
            reportQueuedTurnStorageError(error, fallback: L10n.text("ui.queue_cleanup_failed"))
        }
    }

    func notifyForegroundResumed() {
        let waiters = foregroundResumeWaiters.values
        foregroundResumeWaiters.removeAll()
        for continuation in waiters {
            continuation.resume()
        }
    }

    /// 外部配对链接（如系统相机扫二维码切回 App）到达时，前台恢复任务可能尚未跑完
    /// `resumeFromForeground()`；等待其落地再发起连接变更，避免被后台门禁直接取消。
    func waitForForegroundResumeIfNeeded(
        timeoutNanoseconds: UInt64 = 5_000_000_000
    ) async {
        guard isAppInBackground else { return }
        let waiterID = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            self?.foregroundResumeWaiters.removeValue(forKey: waiterID)?.resume()
        }
        defer { timeoutTask.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard isAppInBackground, !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                foregroundResumeWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.foregroundResumeWaiters.removeValue(forKey: waiterID)?.resume()
            }
        }
    }

    /// 系统相机扫码或其它 App 打开的配对链接。配对仍在 App 层执行，停在哪一页都能连上；
    /// 但首次配对页按 #557 只显示本页操作的反馈、不读全局 `lastError`，所以还没有任何电脑时
    /// 要把进度和失败原因经 `pairingLinkAttempt` 交给它，否则失败时页面毫无变化（#728）。
    /// 只存了其它电脑、没有当前电脑时同理：设备页没有当前电脑卡片，全局错误也无处显示（#959）。
    func openPairingLink(
        _ url: URL,
        foregroundWaitTimeoutNanoseconds: UInt64 = 5_000_000_000
    ) async {
        if let generation = externalPairingPreparationGeneration,
           generation == inFlightConnectionChangeGeneration,
           generation == connectionChangeGeneration {
            return
        }
        // 用户打开新的配对链接时撤销旧通知导航，不能等到配对完成才清掉此后点击的新通知。
        if (try? AppStore.pairingTicket(from: url)) != nil || (try? AppStore.pairingCredentials(from: url)) != nil {
            notificationNavigation.userNavigated()
        }
        let reportsToFirstConnectionPage = appStore.activeConnectionProfile == nil
        let previousAttempt = activePairingLinkAttempt
        let previousFeedback = previousAttempt?.previousFeedback ?? pairingLinkFeedback()
        let attempt = PairingLinkAttemptOwnership(
            previousFeedback: previousFeedback, activeProfileID: appStore.activeConnectionProfileID,
            profiles: appStore.connectionProfiles, navigationRevision: notificationNavigation.navigationRevision
        )
        activePairingLinkAttempt = attempt
        if let previousAttempt {
            connectionSwitchSupersession.idleWaiters.removeValue(forKey: previousAttempt.id)?.resume()
        }
        lastReportedPairingLinkFailure = nil
        lastPairingLinkRoute = ConnectionProfileRoute.fromPairingURL(url)
        lastPairingOnboardingError = nil
        if reportsToFirstConnectionPage {
            pairingLinkAttempt = .connecting
        }
        await waitForForegroundResumeIfNeeded(timeoutNanoseconds: foregroundWaitTimeoutNanoseconds)
        guard activePairingLinkAttempt?.id == attempt.id else { return }
        do {
            try await waitForRetiredPairingPreparation(waiterID: attempt.id) {
                attempt.isCurrent(in: self)
            }
            let wasConfigured = appStore.isConfigured
            _ = try await applyPairingURL(url, pairingLinkAttempt: attempt)
            guard activePairingLinkAttempt?.id == attempt.id else { return }
            activePairingLinkAttempt = nil
            lastPairingLinkRoute = nil
            lastPairingOnboardingError = nil
            if RelayServiceChoice.fromPairingURL(url) == .mimi {
                mimiRelaySetupProfileID = appStore.activeConnectionProfileID
            }
            if reportsToFirstConnectionPage {
                pairingLinkAttempt = .idle
            }
            // 首次 URL 配对要覆盖 Tailscale / gateway 冷启动窗口；已有档案修复只做短等待。
            _ = await refreshAfterConnectionCommit(maxWait: wasConfigured ? 10 : 45)
        } catch {
            guard activePairingLinkAttempt?.id == attempt.id else { return }
            activePairingLinkAttempt = nil
            let pairingError = error as? PairingOnboardingAPIError
            let feedbackIsCurrent = previousFeedback.connectionStatus == appStore.connectionStatus
                && previousFeedback.connectionError == appStore.lastError
            let staleRollback = (error as? HostCredentialRecoveryRequired) == .rollbackFailed && !feedbackIsCurrent
            if staleRollback || (pairingError == nil && !isCredentialInvalidatingError(error)
                && CodexAppServerConnection.isExplicitCancellation(error)) {
                let feedback = feedbackIsCurrent ? previousFeedback : nil
                lastReportedPairingLinkFailure = feedback?.reportedFailure
                lastPairingLinkRoute = feedback?.route
                lastPairingOnboardingError = feedback?.onboardingError
                if reportsToFirstConnectionPage {
                    pairingLinkAttempt = feedback?.reportedFailure.map(PairingLinkAttempt.failed) ?? .idle
                }
                return
            }

            lastPairingOnboardingError = pairingError?.mapped
            let message = pairingError?.userFacingMessage ?? error.localizedDescription
            // 候选失败只报告本次操作错误，不能改写当前电脑的连接结论或打断它仍在进行的预检。
            if appStore.activeConnectionProfile == nil {
                appStore.connectionStatus = .failed(message)
            }
            appStore.lastError = message
            if reportsToFirstConnectionPage {
                lastReportedPairingLinkFailure = message
                pairingLinkAttempt = .failed(message)
            }
        }
    }

    func waitForRetiredPairingPreparation(
        waiterID: UUID = UUID(), isCurrent: () -> Bool
    ) async throws {
        // 旧通知可能已经开始切机。只等待已撤销的通知或外链清理，显式操作仍然互斥。
        if let generation = inFlightConnectionChangeGeneration {
            let retiredLink = generation == externalPairingPreparationGeneration
                && generation != connectionChangeGeneration
            let retiredNotification = connectionSwitchSupersession.notificationIntent.map {
                !notificationNavigation.isCurrent($0)
            } ?? false
            if retiredNotification, generation == connectionChangeGeneration {
                invalidatePreparedConnectionChange()
            }
            if retiredLink || retiredNotification {
                await waitForConnectionChange(generation, waiterID: waiterID, isCurrent: isCurrent)
            }
        }
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
    }

    private func waitForConnectionChange(
        _ generation: Int, waiterID: UUID, isCurrent: () -> Bool
    ) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled, isCurrent(),
                      inFlightConnectionChangeGeneration == generation else {
                    continuation.resume()
                    return
                }
                connectionSwitchSupersession.idleWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.connectionSwitchSupersession.idleWaiters.removeValue(forKey: waiterID)?.resume()
            }
        }
    }

    private func pairingLinkFeedback() -> PairingLinkAttemptOwnership.Feedback {
        PairingLinkAttemptOwnership.Feedback(
            connectionStatus: appStore.connectionStatus,
            connectionError: appStore.lastError,
            route: lastPairingLinkRoute,
            onboardingError: lastPairingOnboardingError,
            // 首次配对页会消费失败事件。只重放已发布且仍有效的外部配对错误。
            reportedFailure: lastReportedPairingLinkFailure == appStore.lastError ? lastReportedPairingLinkFailure : nil
        )
    }

    @discardableResult
    func applyPairingURL(_ url: URL, pairingLinkAttempt: PairingLinkAttemptOwnership? = nil) async throws -> Bool {
        let changed = try await performPreparedConnectionChange(
            isNavigationCurrent: { pairingLinkAttempt?.isCurrent(in: self) ?? true },
            pairingLinkAttemptID: pairingLinkAttempt?.id
        ) {
            let link = try TailcatPairingLink.parse(url)
            let selection: ConnectionProfileSelection = pairingLinkAttempt == nil
                ? self.appStore.inAppPairingSelection(for: link)
                : .externalPairing(expectedInstallationID: link?.managedMacInstallationID)
            if link != nil {
                guard let controller = self.tailcatExperimentController else {
                    throw PairingLinkError.unsupportedURL
                }
                return try await controller.preparePairingURL(url, appStore: self.appStore, selection: selection)
            }
            return try await self.appStore.preparePairingURL(url, selection: selection)
        }
        if (try? TailcatPairingLink.parse(url)) != nil, let profileID = appStore.activeConnectionProfileID {
            // 旧二维码没有选择信息时清掉旧偏好，不能把新免费配对重新升级为 Mimi。
            tailcatExperimentController?.selectRelayService(RelayServiceChoice.fromPairingURL(url), profileID: profileID)
        }
        return changed
    }

    @discardableResult
    func applyManagedPairingURL(
        _ url: URL,
        upgrading context: ManagedConnectionUpgradeContext? = nil
    ) async throws -> Bool {
        try context?.checkCurrent(in: appStore)
        return try await performPreparedConnectionChange(
            isNavigationCurrent: { context?.isCurrent(in: self.appStore) ?? true }
        ) {
            try context?.checkCurrent(in: self.appStore)
            guard let controller = self.tailcatExperimentController,
                  let link = try TailcatPairingLink.parse(url) else {
                throw ManagedConnectionDeviceStoreError.managedQRCodeRequired
            }
            return try await controller.preparePairingURL(
                url,
                appStore: self.appStore,
                selection: context.map { .specified(.existingProfile(id: $0.profile.id)) }
                    ?? self.appStore.inAppPairingSelection(for: link),
                requiresManagedAuthorization: true,
                preservingEndpoint: context?.profile.endpoint
            )
        }
    }

    @discardableResult
    func addConnectionProfile(pairingURL url: URL, displayName: String) async throws -> Bool {
        let changed = try await performPreparedConnectionChange {
            if let controller = self.tailcatExperimentController,
               try TailcatPairingLink.parse(url) != nil {
                return try await controller.preparePairingURL(
                    url,
                    appStore: self.appStore,
                    selection: .specified(.newProfile(
                        id: UUID().uuidString,
                        displayName: displayName
                    ))
                )
            }
            return try await self.appStore.prepareNewPairingURL(url, displayName: displayName)
        }
        if (try? TailcatPairingLink.parse(url)) != nil, let profileID = appStore.activeConnectionProfileID {
            // 旧二维码没有选择信息时清掉旧偏好，不能把新免费配对重新升级为 Mimi。
            tailcatExperimentController?.selectRelayService(RelayServiceChoice.fromPairingURL(url), profileID: profileID)
        }
        return changed
    }

    @discardableResult
    func addManagedConnectionProfile(pairingURL url: URL, displayName: String) async throws -> Bool {
        try await performPreparedConnectionChange {
            guard let controller = self.tailcatExperimentController,
                  try TailcatPairingLink.parse(url) != nil else {
                throw ManagedConnectionDeviceStoreError.managedQRCodeRequired
            }
            return try await controller.preparePairingURL(
                url,
                appStore: self.appStore,
                selection: .specified(.newProfile(id: UUID().uuidString, displayName: displayName)),
                requiresManagedAuthorization: true
            )
        }
    }

    /// 串行化所有“验证新凭据后提交”的入口。该方法保持 internal 是为了让 XCTest 能用
    /// 可控 prepare 闭包确定性复现取消/并发，不把测试钩子带进线上分支。
    @discardableResult
    func performPreparedConnectionChange(
        switchTargetProfileID: String? = nil,
        notificationIntent: UUID? = nil,
        isNavigationCurrent: @escaping () -> Bool = { true },
        pairingLinkAttemptID: UUID? = nil,
        _ prepare: @escaping () async throws -> PreparedConnectionSettings
    ) async throws -> Bool {
        if let pairingLinkAttemptID, activePairingLinkAttempt?.id != pairingLinkAttemptID {
            throw CancellationError()
        }
        let operationGeneration = try beginPreparedConnectionChange(isSwitch: switchTargetProfileID != nil)
        if pairingLinkAttemptID != nil {
            externalPairingPreparationGeneration = operationGeneration
        }
        if let switchTargetProfileID {
            connectionSwitchSupersession.notificationIntent = notificationIntent
            connectionSwitchTargetGeneration = operationGeneration
            setConnectionSwitchTargetProfileID(switchTargetProfileID)
        }
        let previousSessionTermination = connectionTermination
        let previousAppTermination = appStore.connectionTermination
        var preparedCandidate: PreparedConnectionSettings?
        defer { finishPreparedConnectionChange(operationGeneration) }

        do {
            let prepareTask = Task { @MainActor in
                try await prepare()
            }
            preparedConnectionTask = prepareTask
            let prepared = try await withTaskCancellationHandler {
                try await prepareTask.value
            } onCancel: {
                prepareTask.cancel()
            }
            preparedCandidate = prepared
            try Task.checkCancellation()
            guard operationGeneration == connectionChangeGeneration,
                  inFlightConnectionChangeGeneration == operationGeneration,
                  !isAppInBackground, isNavigationCurrent() else {
                throw CancellationError()
            }
            try await tailcatExperimentController?.stagePreparedRouteIfNeeded(prepared, appStore: appStore)
            // stage 和提交里的凭据写入都会 await，取消或改选可能正落在这期间；只撤销已结束的
            // prepare 任务拦不住，提交门前必须再核对代次（#801）。
            let isOperationCurrent = {
                self.connectionChangeGeneration == operationGeneration && isNavigationCurrent()
            }
            guard isOperationCurrent() else { throw CancellationError() }
            let committed = try await commitPreparedConnection(prepared, isStillCurrent: isOperationCurrent)
            await tailcatExperimentController?.commitPreparedRouteIfNeeded(prepared, appStore: appStore)
            preparedCandidate = nil
            // 换到已有电脑不算配对；扫码、粘贴链接和新增电脑当天都不邀请评分（#842）。
            if switchTargetProfileID == nil { appReviewPrompt?.recordPairingCompleted() }
            return committed
        } catch {
            if let preparedCandidate {
                await preparedCandidate.hostContext?.discard()
            }
            try await tailcatExperimentController?.discardPreparedRouteIfNeeded(
                preparedCandidate,
                appStore: appStore
            )
            let terminationChanged = connectionTermination != previousSessionTermination
                || appStore.connectionTermination != previousAppTermination
            // 验证候选不会发布原机的连接状态。失败时保留原机预检的最新结论，
            // 即使回写相同的 .testing 也会增加版本号，阻止取消中的预检恢复状态。
            // 回滚失败需要重新配对，不能被普通取消吞掉。外链仍由调用方按操作标识判断归属。
            if case HostCredentialRecoveryRequired.rollbackFailed = error { throw error }
            // 失效代次不能再上报；仍有效的外部配对由调用方区分取消与明确失败。
            // 其它连接操作沿用现有退出行为（#801）。
            if operationGeneration != connectionChangeGeneration
                || (pairingLinkAttemptID != nil && (!isNavigationCurrent() || terminationChanged))
                || (pairingLinkAttemptID == nil && (Task.isCancelled || error is CancellationError)) {
                throw CancellationError()
            }
            throw error
        }
    }

    func beginPreparedConnectionChange(isSwitch: Bool = false) throws -> Int {
        guard !isAppInBackground else {
            throw CancellationError()
        }
        guard inFlightConnectionChangeGeneration == nil else {
            throw ConnectionProfileError.operationInProgress
        }
        if !isSwitch, hostSwitchNotice != nil { hostSwitchNotice = nil }
        connectionChangeGeneration += 1
        inFlightConnectionChangeGeneration = connectionChangeGeneration
        connectionSwitchSupersession.inFlightIsSwitch = isSwitch
        return connectionChangeGeneration
    }

    func finishPreparedConnectionChange(_ generation: Int) {
        guard inFlightConnectionChangeGeneration == generation else { return }
        preparedConnectionTask = nil
        if connectionSwitchTargetGeneration == generation {
            connectionSwitchTargetGeneration = nil
            setConnectionSwitchTargetProfileID(nil)
        }
        inFlightConnectionChangeGeneration = nil
        externalPairingPreparationGeneration = nil
        connectionSwitchSupersession.inFlightIsSwitch = false
        connectionSwitchSupersession.notificationIntent = nil
        let waiters = connectionSwitchSupersession.idleWaiters.values
        connectionSwitchSupersession.idleWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func invalidatePreparedConnectionChange() {
        // 不提前释放占用：旧 prepare 可能仍在网络回调中。等它返回并在提交门前发现代次失效，
        // 才允许下一项操作开始，避免两个 validateConnection 同时改写 AppStore 状态。
        connectionChangeGeneration += 1
        preparedConnectionTask?.cancel()
    }

    func commitPreparedConnection(
        _ prepared: PreparedConnectionSettings,
        isStillCurrent: () -> Bool = { true }
    ) async throws -> Bool {
        // 必须先原子提交 Keychain/endpoint，再退役旧连接。若 Keychain 写入失败，
        // 旧 WebSocket、runtime bundle、connectionGeneration 和当前会话数据都保持不变。
        let previousHostScope = appStore.activeHostScope
        let previousProfileID = previousHostScope.profileID
        let previousProfiles = appStore.connectionProfiles
        let previousIndexGeneration = activeSessionIndexInvalidationGeneration
        let previousIndexUnavailable = appStore.requiresRePairing || connectionTermination == .credentialsInvalid
            || appStore.ephemeralLocalProfileID == previousProfileID
        let didChange = try await appStore.commitConnectionSettings(prepared, isStillCurrent: isStillCurrent)
        // Keychain 写入期间，旧主机仍可能移除工作区或撤销单个会话。
        // 列表要在提交后、断开旧连接前读取，并继续归到原来的档案。
        let previousWarmSnapshot = makeHostWarmSnapshot(for: previousHostScope)
        if didChange {
            for sessionID in Array(queuedRunningTurnsBySessionID.keys) {
                markDispatchingQueuedTurnsNeedsConfirmation(
                    sessionID: sessionID,
                    message: L10n.text("ui.unconfirmed_send_after_mac_switch")
                )
            }
        }
        connectionTermination = nil
        if activePairingLinkAttempt == nil {
            lastReportedPairingLinkFailure = nil
            lastPairingLinkRoute = nil
            lastPairingOnboardingError = nil
        }
        appLifecycleSuspendedSessionID = nil
        networkSuspendedSessionID = nil
        clearResumingTurnWait()
        historyConfirmedInProgressTurnIDBySessionID.removeAll()
        // 必须在三个 Store 仍指向旧 Profile 时退役旧 socket；disconnect 会把旧主机中
        // 未确认的本地发送标记为失败，不能误写到新主机的同名 session。
        let previousQueues = desktopQueues
        disconnectWebSocket()
        if didChange {
            let activeProfileID = appStore.activeHostScope.profileID
            // activeHostState 已原子提交后再切换所有高频 Store namespace。
            // 延迟 delta/flush 自己捕获旧 ScopedSessionID，因此迟到结果不会写入新 Mac。
            if previousProfileID != activeProfileID {
                trimListContexts(keeping: Set(previousWarmSnapshot.sessions.map(\.id)))
            }
            conversationStore.activate(profileID: activeProfileID)
            logStore.activate(profileID: activeProfileID)
            contextStore.activate(profileID: activeProfileID, installationID: appStore.activeHostScope.installationID)
            terminalStreamStore.removeAll(profileID: previousProfileID)
            let activeHostScope = appStore.activeHostScope
            let replacedInstallationForSameProfile = activeHostScope.profileID == previousHostScope.profileID
                && activeHostScope.installationID != previousHostScope.installationID
            // 等待新电脑写入 Keychain 时，旧电脑可能已经撤销了索引。提交成功会清除终态，
            // 因此也要核对等待前的代次，避免把已清理的会话重新存为暖快照。
            let mustDiscardPreviousIndex = previousIndexUnavailable
                || previousIndexGeneration != activeSessionIndexInvalidationGeneration
            if !replacedInstallationForSameProfile && !mustDiscardPreviousIndex {
                flushPendingSessionIndexDiskCachePersist(for: previousHostScope)
            }
            // 暖快照已过滤尚未确认的预览。保留其他目录的联机会话、当前选择和翻页位置。
            // 纯预览主机切回时仍走磁盘回放，以恢复只读标记和上次确认时间。
            let onlyPreviews = !cachedPreviewSessionIDs.isEmpty && previousWarmSnapshot.sessions.isEmpty
            if replacedInstallationForSameProfile || mustDiscardPreviousIndex || onlyPreviews {
                hostWarmSnapshotCache.remove(profileID: previousProfileID)
            } else {
                Task {
                    await hostWarmSnapshotCache.store(previousWarmSnapshot)
                }
            }
            clearConnectionData()
            // 从 B 切到此前未绑定安装的 A 时，首次绑定 A 也会改变其安装身份。
            let previousTargetInstallation = previousProfiles.first { $0.id == activeProfileID }.map {
                $0.installationID ?? AppStore.unboundInstallationID(profileID: $0.id)
            }
            if replacedInstallationForSameProfile
                || previousTargetInstallation.map({ $0 != activeHostScope.installationID }) == true {
                removeSessionIndexDiskCache(profileID: activeProfileID)
                forgetInitialSessionLibrary(profileID: activeProfileID)
            }
            if activeHostScope.profileID != previousHostScope.profileID
                || activeHostScope.installationID != previousHostScope.installationID {
                // 提交到清空旧数据之间，旧主机的会话可能已被补进新档案的路由表；换档案时清掉，
                // 再由暖快照和新主机列表补齐（#784）。
                appStore.runtimeRoutesForActiveHost().removeAll()
            }
            if let warmSnapshot = hostWarmSnapshotCache.snapshot(for: appStore.activeHostScope.profileID) {
                applyHostWarmSnapshot(warmSnapshot)
                HostSwitchSignpost.event("warm_snapshot_visible")
            } else {
                hydrateSessionIndexFromDiskCacheIfNeeded()
            }
            reloadQueuedTurns()
        } else if appStore.activeHostScope != previousHostScope {
            // 相同设置重新提交也会发布新的 Host 代次。
            prepareCodexSyncScope()
            let restored = sessionsWithoutDesktopRunEvidence(sessions)
            if restored != sessions { sessions = restored }
            resetThreadGoalOperations()
            if appServerModelRefreshLease?.hostScope == previousHostScope {
                appServerModelRefreshLease = nil
            }
        }
        if didChange || appStore.activeHostScope != previousHostScope {
            desktopRecovery = nil
            desktopOrigins.removeAll()
            desktopHandoffInFlight = nil
            writerConflictRetryLease = nil
            desktopQueueVerifiedHostScopes.removeAll()
            desktopProgressCheckIDs.removeAll()
            desktopQueues.removeAll()
            restoreDesktopQueues(previousQueues, from: previousHostScope)
        }
        setErrorMessage(nil)
        setStatusMessage(nil)
        // 同上：旧主机的失败提示（及其重试闭包）不能带到新主机。
        dismissOperationFeedback()
        return didChange
    }

    private func makeHostWarmSnapshot(for host: HostScope) -> HostWarmSnapshot {
        let excluded = cachedPreviewSessionIDs.union(deferredGlobalRevocations(for: host))
        var firstPageSessions = excluded.isEmpty
            ? Array(sessions.prefix(Self.initialSessionPageLimit))
            : Array(sessions.lazy.filter { !excluded.contains($0.id) }.prefix(Self.initialSessionPageLimit))
        let selection = selectedSessionID.flatMap { excluded.contains($0) ? nil : $0 }
        if let selectedSessionID = selection,
           !firstPageSessions.contains(where: { $0.id == selectedSessionID }),
           let selectedSession = sessionsByID[selectedSessionID] {
            if firstPageSessions.count == Self.initialSessionPageLimit {
                firstPageSessions.removeLast()
            }
            firstPageSessions.append(selectedSession)
        }
        let blockingTaskCount = pendingApprovalDecisionIDsBySessionID.values.reduce(pendingSubagentDecisions.count) { $0 + $1.count }
            + pendingUserInputResponseIDsBySessionID.values.reduce(0) { $0 + $1.count }
        var offlineAliases = Set<SessionID>()
        let globalOnly = firstPageSessions.compactMap { session -> SessionID? in
            guard let workspace = workspacesByID[session.projectID] else {
                return controlledGlobalSessionIDs.contains(session.id) ? session.id : nil
            }
            switch sessionIndexDirectoryEvidence(for: session, in: workspace, host: host) {
            case .local:
                return nil
            case .directory:
                if session.dir != workspace.path { offlineAliases.insert(session.id) }
                return nil
            case .warmAlias:
                offlineAliases.insert(session.id)
                return controlledGlobalSessionIDs.contains(session.id) ? session.id : nil
            case .missing:
                return session.id
            }
        }
        return HostWarmSnapshot(
            profileID: host.profileID,
            projects: Array(projects.prefix(50)),
            recentWorkspaces: Array(recentWorkspaces.prefix(50)),
            sidebarProjects: Array(sidebarProjects.prefix(50)),
            sessions: firstPageSessions,
            globalOnlySessionIDs: Set(globalOnly),
            offlineAliasSessionIDs: offlineAliases,
            selectedProjectID: selectedProjectID,
            selectedSessionID: selection,
            selectedProjectCursor: selectedProjectID.flatMap { sessionPageCursorByProjectID[$0] },
            selectedProjectHasMore: selectedProjectID.flatMap { sessionHasMoreByProjectID[$0] } ?? false,
            blockingTaskCount: blockingTaskCount,
            capturedAt: Date()
        )
    }

    // 旧代次的探测不能续期。保留回执和占用，等待新连接复核运行状态。
    private func sessionsWithoutDesktopRunEvidence(_ rows: [AgentSession]) -> [AgentSession] {
        var restored = rows
        for index in restored.indices {
            if case .running = restored[index].desktopTurn { restored[index].desktopTurn = .unknown }
        }
        return restored
    }

    private func applyHostWarmSnapshot(_ snapshot: HostWarmSnapshot) {
        guard snapshot.profileID == appStore.activeHostScope.profileID else {
            return
        }
        setProjectsIfChanged(snapshot.projects)
        setRecentWorkspacesIfChanged(snapshot.recentWorkspaces)
        setSidebarProjectsIfChanged(snapshot.sidebarProjects)
        if !snapshot.globalOnlySessionIDs.isEmpty {
            controlledGlobalSessionIDs = snapshot.globalOnlySessionIDs
        }
        let restored = sessionsWithoutDesktopRunEvidence(snapshot.sessions)
        // The outgoing list was cleared before applying this warm snapshot.
        // Rebuild only missing summaries, preserving richer live context.
        ingestSessionContexts(restored.filter { contextStore.context(for: $0.id) == nil })
        sessions = restored
        hydrateSessionIndexFromDiskCacheIfNeeded(warmSnapshot: snapshot)
        if let projectID = snapshot.selectedProjectID {
            sessionPageCursorByProjectID[projectID] = snapshot.selectedProjectCursor
            sessionHasMoreByProjectID[projectID] = snapshot.selectedProjectHasMore
        }
        let selectedSessionID = snapshot.selectedSessionID.flatMap { sessionsByID[$0] == nil ? nil : $0 }
        _ = commitSelection(
            projectID: snapshot.selectedProjectID,
            sessionID: selectedSessionID,
            reason: .restoration
        )
    }
}
