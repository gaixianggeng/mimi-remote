import StoreKit
import SwiftUI
import UIKit

enum ForegroundResumeLifecycleAction: Equatable {
    case ignore
    case cancel
    case start

    static func resolve(scenePhase: ScenePhase, resumeInFlight: Bool) -> Self {
        switch scenePhase {
        case .background:
            return .cancel
        case .active:
            return resumeInFlight ? .ignore : .start
        case .inactive:
            // 控制中心、系统弹窗等短暂 inactive 不代表进入后台，不能打断正在恢复的隧道。
            return .ignore
        @unknown default:
            return .ignore
        }
    }

    @MainActor
    static func restoreForegroundCredentials(
        appStore: AppStore,
        scope: ForegroundCredentialRestoreScope,
        reconcileNotifications: @MainActor () async -> Void
    ) async throws {
        await reconcileNotifications()
        guard !Task.isCancelled, scope.isCurrent(appStore) else {
            throw CancellationError()
        }
        try await appStore.restoreCredentialsForForeground(
            expectedLifecycleGeneration: scope.credentialLifecycleGeneration
        )
    }

    @MainActor
    static func settleCredentialRestoreFailure(
        _ error: Error,
        appStore: AppStore,
        sessionStore: SessionStore,
        scope: ForegroundCredentialRestoreScope
    ) async -> ForegroundResumeOutcome {
        let disposition = scope.failureDisposition(error, for: appStore)
        guard disposition != .cancelled else { return .cancelled }
        if disposition == .failed {
            appStore.connectionStatus = .failed(error.localizedDescription)
            appStore.lastError = error.localizedDescription
        } else if appStore.connectionStatus.isConnected {
            appStore.connectionStatus = .idle
        }
        // 用户取消凭据读取时先恢复本地操作，下次可以重试或换电脑；通知继续等待凭据。
        await sessionStore.resumeFromForeground(resumesRemoteWork: disposition == .failed)
        return scope.isCurrent(appStore) ? .credentialsUnavailable : .cancelled
    }
}

/// 根页面在「首次连接引导」与「完整工作台（含底部 Tab 栏）」之间的切换策略。
///
/// 1. 首次启动、从未连接过电脑且本地无已保存档案时，直接显示「连接电脑」引导页作为根页面（无上一层，不硬加返回键）。
/// 2. 一旦用户进入过工作台，即使之后忘记当前电脑或删空最后一台电脑，仍留在工作台与底部 Tab 栏中，
///    避免在「设备」Tab 忘记电脑后被踢出 TabView、既没有返回键又切不到其他 Tab。
/// 3. 本地已有已保存电脑档案（例如当前档案凭据缺失待切换/重连）时，同样进入工作台并在「设备」Tab 承接恢复。
/// 4. 首次连接页正在通过全屏扫码 Cover 展示完成反馈时，等扫码页正常收起后再切换进工作台，
///    避免在活跃 `.fullScreenCover` 尚未关闭时直接替换宿主视图。
struct RootWorkbenchPresentation: Equatable {
    private(set) var hasEnteredWorkbench = false

    func showsWorkbench(
        canEnterWorkbench: Bool,
        hasSavedProfiles: Bool,
        isInitialSetupScannerPresented: Bool
    ) -> Bool {
        if hasEnteredWorkbench {
            return true
        }
        guard canEnterWorkbench || hasSavedProfiles else {
            return false
        }
        return !isInitialSetupScannerPresented
    }

    mutating func enterWorkbench() {
        hasEnteredWorkbench = true
    }

    mutating func synchronize(
        canEnterWorkbench: Bool,
        hasSavedProfiles: Bool,
        isInitialSetupScannerPresented: Bool
    ) {
        if showsWorkbench(
            canEnterWorkbench: canEnterWorkbench,
            hasSavedProfiles: hasSavedProfiles,
            isInitialSetupScannerPresented: isInitialSetupScannerPresented
        ) {
            hasEnteredWorkbench = true
        }
    }
}

struct RootView: View {
    @Binding var coldLaunch: ColdLaunch
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var workspaceAppearanceStore: WorkspaceAppearanceStore
    @EnvironmentObject private var notificationResponseAdapter: SessionNotificationResponseAdapter
    @EnvironmentObject private var lockScreenApprovalStore: LockScreenApprovalStore
    @EnvironmentObject private var liveActivityCoordinator: LiveActivityCoordinator
    @EnvironmentObject private var hostStatusStore: HostStatusStore
    @EnvironmentObject private var tailcatExperimentController: TailcatExperimentController
    @EnvironmentObject private var managedConnectionEntitlementStore: ManagedConnectionEntitlementStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.requestReview) private var requestReview
    @State private var showingLogInspector = false
    @SceneStorage("root.lastSessionSnapshot") private var lastSessionSnapshot = ""
    @SceneStorage("root.workbenchRoute.v1") private var workbenchRouteStorage = WorkbenchRestorationRoute.defaultStorageValue
    @SceneStorage("root.hostRestoration.v2") private var hostRestorationStorage = ""
    @State private var notificationRouteAlertMessage: String?
    @State private var retryNotificationOpen: LockScreenApprovalDelivery?
    @State private var bootstrapPhase = NotificationRoutingGate.BootstrapPhase.preparingConnection
    @State private var workbenchRouteRevision: UInt64 = 0
    @State private var deferredStartupSelectionRevision: UInt64?
    @State private var activeRestorationProfileID: String?
    /// 严格表示“后台之后还欠一次 Tailcat 健康恢复”；它不再是通知闸门的条件，
    /// 只保证下一次进入前台仍会重试恢复。
    @State private var needsTailcatRecoveryAfterBackground = false
    @State private var foregroundResumeTask: Task<Void, Never>?
    @State private var foregroundResume = ForegroundResumeTracker()
    @State private var unlockDuringRecovery = false
    /// 恢复失败的提示每条通知只弹一次；用户反复切前后台不该被同一条通知反复打断。
    @State private var lastResumeFailureIntent: UUID?
    @State private var workbenchPresentation = RootWorkbenchPresentation()
    @StateObject private var initialSetupQRScannerPresentation = ConnectionQRCodeScannerPresentation()
    @StateObject private var connectionAutoRecovery = SessionConnectionAutoRecovery()

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let hasSavedProfiles = !appStore.connectionProfiles.isEmpty
        // 任务排队后闸门可能已经打开。旧的关门任务不能借用新状态再发一次请求。
        let approvalTask = lockScreenApprovalRoutingTaskID
        let routeTask = notificationRouteTaskID
        // 观察真实 Cover 生命周期（直至 onDismiss 完成）而非 intent != nil，
        // 避免 dismiss() 刚发起动画时就拆毁首次连接宿主视图。
        let isInitialSetupScannerPresented = initialSetupQRScannerPresentation.isCoverPresented
        let showsWorkbench = workbenchPresentation.showsWorkbench(
            canEnterWorkbench: appStore.canEnterWorkbench,
            hasSavedProfiles: hasSavedProfiles,
            isInitialSetupScannerPresented: isInitialSetupScannerPresented
        )

        Group {
            if showsWorkbench {
                appShell
            } else if appStore.needsStartupCredentialRecovery && !isInitialSetupScannerPresented &&
                        (foregroundResume.isInFlight || foregroundResume.lastOutcome == nil) {
                // 旧单机凭据还没读完，先不要提示首次配对。
                ProgressView(L10n.text("ui.connecting"))
            } else {
                SettingsView(
                    isInitialSetup: true,
                    qrScannerPresentation: initialSetupQRScannerPresentation
                )
                    .environment(\.themeSystemColorScheme, colorScheme)
                    .environment(\.enterWorkbenchFromInitialSetup) {
                        workbenchPresentation.enterWorkbench()
                    }
            }
        }
        .modifier(ColdLaunchOverlay(launch: $coldLaunch, stage: coldLaunchStage))
        .onAppear {
            workbenchPresentation.synchronize(
                canEnterWorkbench: appStore.canEnterWorkbench,
                hasSavedProfiles: hasSavedProfiles,
                isInitialSetupScannerPresented: isInitialSetupScannerPresented
            )
        }
        .onChange(of: showsWorkbench) { _, isVisible in
            if isVisible {
                workbenchPresentation.synchronize(
                    canEnterWorkbench: appStore.canEnterWorkbench,
                    hasSavedProfiles: hasSavedProfiles,
                    isInitialSetupScannerPresented: isInitialSetupScannerPresented
                )
            }
        }
        .task(id: appStore.activeHostScope) {
            migrateLegacyWorkspaceAppearance()
        }
        .onAppear {
            // 评分邀请只调用系统评分框（#842）；多窗口时由最后出现的窗口装入，系统决定显示在哪个场景。
            sessionStore.appReviewPrompt?.requestReview = { requestReview() }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            // StoreKit 当前权益是冷启动与回到前台时的本地事实入口。
            // 只有发现 Apple 已验证的交易后，Store 才会把两份签名 JWS 发给权益服务。
            await managedConnectionEntitlementStore.refreshEntitlement()
            await managedConnectionEntitlementStore.refreshProducts()
            sessionStore.reconcileMimiRelay(managedConnectionEntitlementStore, retry: true)
        }
        .task {
            // 从 App 启动开始监听未完成和后续交易；任务随 RootView 生命周期取消。
            await managedConnectionEntitlementStore.observeTransactionUpdates()
        }
        .task {
            await managedConnectionEntitlementStore.observeStorefrontUpdates()
        }
        .task(id: managedConnectionEntitlementStore.currentGrant?.tokenExpiresAt) {
            // App 长时间停留前台时，也要在短期 Token 到期前主动续期。
            await managedConnectionEntitlementStore.maintainCurrentGrant()
        }
        .onChange(of: appStore.connectionProfiles) { _, _ in
            // 删除重复 endpoint 后，旧数据可能刚刚变成可唯一归属；此时立即重试，
            // 不要求用户先进入工作区页面才能恢复原来的图标偏好。
            migrateLegacyWorkspaceAppearance()
        }
        .modifier(MimiRelayConnectionLifecycle())
        .modifier(SessionConnectionAutoRecoveryLifecycle(coordinator: connectionAutoRecovery))
        .task {
            AppDiagnostics.record(stage: .lifecycle, result: .started, reason: .startup)
            AppDiagnostics.maintain()
            restoreActiveHostNavigationIfNeeded()
            let startupRouteRevision = workbenchRouteRevision
            // 冷启动时场景可能已经激活而 onChange 不再触发；先把当前前台状态登记进闸门镜像。
            foregroundResume.observeScene(active: scenePhase == .active)
            defer { bootstrapPhase = .completed }
#if !targetEnvironment(macCatalyst)
            guard !appStore.hasNoConfiguredHost else { return }
#endif
            // 已有配对但启动时钥匙串不可用。沿用前台恢复流程，避免用空凭据探测，
            // 同时保留上次会话，等原电脑的列表可用后再恢复选择。
            if needsStartupRecovery {
                deferredStartupSelectionRevision = startupRouteRevision
                resumeAfterUnlockIfNeeded()
                return
            }
            // 预热窗口必须早于 Tailcat 选路和第一次 preflight：冷启动的首个探测在隧道
            // 建好之前几乎必然失败，而那只是过程，不能让首屏先渲染成运行时不可用。
            // bootstrap 和它内部的退避重试各自再持有一份，窗口一直开到这条启动链路走完。
            let warmUpToken = sessionStore.beginConnectionWarmUp()
            defer { sessionStore.endConnectionWarmUp(warmUpToken) }
#if targetEnvironment(macCatalyst)
            if appStore.hasNoConfiguredHost {
                // Catalyst 允许在未配对时自动发现本机同机 agentd；未发现时立即止步，不触发会话拉取。
                await appStore.preflightConnection()
                guard !appStore.hasNoConfiguredHost else { return }
            }
#endif
            // 已知离线时由网络恢复事件启动 Tailcat；本地转发就绪后才发业务请求。
            if tailcatExperimentController.isEnabled, sessionStore.isNetworkUnavailable {
                deferredStartupSelectionRevision = startupRouteRevision
                return
            }
            let startupHost = appStore.activeHostScope
            let startupPathGeneration = sessionStore.networkPathGeneration
            var tailcatReady = await tailcatExperimentController.prepareRoute(appStore: appStore, forStartup: true)
            if !tailcatReady, sessionStore.needsTailcatRouteForNetworkRecovery,
               startupHost == appStore.activeHostScope, startupPathGeneration != sessionStore.networkPathGeneration,
               sessionStore.networkReachabilityStatus == .satisfied, !Task.isCancelled {
                // 联网事件与冷启动可能共用一次失败的准备。新路径可用时补一次。
                tailcatReady = await tailcatExperimentController.prepareRoute(appStore: appStore, forStartup: true)
            }
            guard !tailcatExperimentController.isEnabled || tailcatReady else {
                deferredStartupSelectionRevision = startupRouteRevision
                return
            }
#if targetEnvironment(macCatalyst)
            // Catalyst 先完成本机选路，再创建首批 REST/WebSocket client；否则并行 bootstrap
            // 可能已经拿 Tailscale 地址建好 runtime，导致本次启动无法真正切到 loopback。
            await appStore.preflightConnection()
            await bootstrapAndRestoreSelection()
#else
            async let verified = appStore.preflightConnection()
            await bootstrapAndRestoreSelection()
            bootstrapPhase = .completed
            _ = await verified
#endif
        }
        .task(id: deferredStartupSelectionIsReady) {
            guard deferredStartupSelectionIsReady, let revision = deferredStartupSelectionRevision else { return }
            defer {
                if !Task.isCancelled { deferredStartupSelectionRevision = nil }
            }
            await restoreStartupSelection(
                requestedRoute: workbenchRoute,
                requestedRouteRevision: revision,
                requestedSnapshot: decodedSessionRestoreSnapshot
            )
        }
        .task(id: approvalTask) {
            guard !Task.isCancelled, approvalTask == lockScreenApprovalRoutingTaskID,
                  let delivery = approvalTask.pending else { return }
            let reference = NotificationRouteDiagnostics.shortReference(delivery.notification.actionID)
            if let reason = approvalTask.closedReason {
                NotificationRouteDiagnostics.record(
                    stage: NotificationRouteDiagnostics.Stage.gate,
                    outcome: "closed",
                    reason: reason.rawValue,
                    correlation: reference
                )
                return
            }
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.gate,
                outcome: "open",
                correlation: reference
            )
            // 闸门关闭（切后台、开始新一轮恢复）会改变 task id 并取消这里；只有还没开始
            // 导航的 handler 才以 retryLater 保留通知，下一次闸门打开再处理。已经切向目标
            // 会话的必须消费，否则同一次点击会被重放（见 processPending）。
            await notificationResponseAdapter.approvalInbox.processPending { delivery in
                await handleLockScreenApproval(delivery)
            }
        }
        .task(id: routeTask) {
            // 导航权在系统回调入队时产生；等待闸门不会把旧点击刷新成新点击。
            guard !Task.isCancelled, routeTask == notificationRouteTaskID, routeTask.closedReason == nil,
                  let route = routeTask.route, let intent = routeTask.intent else { return }
            await handleNotificationRoute(route, navigationIntent: intent, reference: nil)
            if notificationDeliveryOutcome(intent) == .handled,
               notificationResponseAdapter.pendingRouteIntent == intent {
                notificationResponseAdapter.consume(route)
            }
        }
        .task(id: lockScreenApprovalLifecycleTaskID) {
            guard scenePhase == .active else { return }
            // 冷启动不要求用户先打开设置页；失败只保留为可重试状态，
            // 下一次前台恢复仍会再次尝试。
            await refreshLockScreenApprovalLifecycle()
        }
        .task(id: sessionListPollingTaskID) {
            guard scenePhase == .active, !appStore.hasNoConfiguredHost else { return }
            await sessionStore.monitorDesktopTurns()
        }
        .task(id: sessionListPollingTaskID) {
            guard scenePhase == .active, !appStore.hasNoConfiguredHost else {
                return
            }
            await sessionStore.pollSelectedProjectSessionsWhileVisible()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            if needsStartupRecovery && foregroundResume.isInFlight {
                unlockDuringRecovery = true
                return
            }
            resumeAfterUnlockIfNeeded()
        }
        .onChange(of: scenePhase) { _, phase in
            // 先登记前台状态再决定是否恢复：闸门读的是这份镜像，保证“场景已激活”和
            // “恢复进行中”在同一次回调里一起生效，中间没有可被提前放行的帧。
            foregroundResume.observeScene(active: phase == .active)
            switch ForegroundResumeLifecycleAction.resolve(
                scenePhase: phase,
                resumeInFlight: foregroundResume.isInFlight
            ) {
            case .ignore:
                return
            case .cancel:
                coldLaunch.dismiss()
                sessionStore.notificationNavigation.reading = nil
                unlockDuringRecovery = false
                sessionStore.cancelMimiRelay()
                foregroundResumeTask?.cancel()
                foregroundResumeTask = nil
                if let generation = foregroundResume.inFlightGeneration {
                    // 后台同步结束旧代次；否则快速回前台会误把已取消任务当成仍在恢复而漏启动。
                    _ = foregroundResume.finish(
                        generation: generation,
                        outcome: .cancelled,
                        profileID: appStore.activeConnectionProfileID
                    )
                }
                needsTailcatRecoveryAfterBackground = true
                persistActiveHostRestoration()
                hostStatusStore.cancel()
                sessionStore.suspendForBackground()
                appStore.suspendCredentialsForBackground()
                return
            case .start:
                break
            }
            AppDiagnostics.record(stage: .lifecycle, result: .received, reason: .foreground)
            AppDiagnosticsSettingsController.shared.refreshForForeground()
            if needsStartupRecovery {
                resumeAfterUnlockIfNeeded()
            } else {
                beginForegroundRecovery()
            }
        }
        .onChange(of: sessionStore.selectedSession) { _, session in
            persistSessionRestoreSnapshotIfNeeded(session)
        }
        .onChange(of: appStore.activeConnectionProfileID) { _, profileID in
            coldLaunch.dismiss()
            unlockDuringRecovery = false
            foregroundResumeTask?.cancel()
            foregroundResumeTask = nil
            if let generation = foregroundResume.inFlightGeneration {
                _ = foregroundResume.finish(
                    generation: generation,
                    outcome: .cancelled,
                    profileID: profileID
                )
            }
            switchRestorationNamespace(to: profileID)
        }
        .onChange(of: sessionStore.isConnectionSwitchInProgress) { _, isSwitching in
            if isSwitching {
                hostStatusStore.cancel()
            }
        }
        .onChange(of: appStore.hasNoConfiguredHost) { _, hasNoHost in
            guard hasNoHost else { return }
            foregroundResumeTask?.cancel()
            foregroundResumeTask = nil
            hostStatusStore.cancel()
            sessionStore.cancelMimiRelay()
        }
        .environment(\.desktopStatusRows, sessionStore.desktopStatusRows)
        .environment(\.deviceConnectionPhase, deviceConnectionPhase)
        .environment(\.sessionConnectionAutoRecovery, connectionAutoRecovery)
        .environment(\.hasActiveMimiEntitlement, managedConnectionEntitlementStore.hasActiveEntitlement)
        .environment(\.themeSystemColorScheme, colorScheme)
        .preferredColorScheme(themeStore.preferredColorScheme)
        .tint(tokens.accent)
        .background {
            ThemeScreenContextReader { isPad, screenSize in
                themeStore.applyDeviceDefaultFontScale(isPad: isPad, screenSize: screenSize)
            }
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        .background(tokens.background.ignoresSafeArea())
        .alert(L10n.text("ui.can_t_open_notifications"), isPresented: notificationRouteAlertBinding) {
            if let delivery = retryNotificationOpen, delivery.decision == nil,
               sessionStore.notificationNavigation.isCurrent(delivery.navigationIntent) {
                Button(L10n.text("ui.push_retry_open")) {
                    retryOpening(delivery)
                }
            }
            Button(L10n.text("ui.got_it"), role: .cancel) {}
        } message: {
            Text(notificationRouteAlertMessage ?? L10n.text("ui.please_try_again_later"))
        }
    }

    private func retryOpening(_ delivery: LockScreenApprovalDelivery) {
        guard notificationResponseAdapter.approvalInbox.retryOpen(delivery) else { return }
        lastResumeFailureIntent = nil
        if !foregroundResume.isInFlight { beginForegroundRecovery() }
    }

    private var coldLaunchStage: ColdLaunch.Stage? {
        guard coldLaunch.deadline != nil else { return nil }
        return coldLaunch.stage(
            app: appStore, sessions: sessionStore, route: workbenchRoute,
            bootstrapped: hasCompletedInitialBootstrap,
            hasExternalDestination: notificationResponseAdapter.pendingRoute != nil
                || notificationResponseAdapter.foregroundNotice != nil
                || notificationResponseAdapter.approvalInbox.pending != nil
                || initialSetupQRScannerPresentation.isCoverPresented
        )
    }

    private func migrateLegacyWorkspaceAppearance() {
        workspaceAppearanceStore.migrateLegacyValueIfNeeded(
            profileID: appStore.activeHostScope.profileID,
            endpoint: appStore.endpoint,
            profiles: appStore.connectionProfiles
        )
    }

    private var needsStartupRecovery: Bool {
        appStore.needsStartupCredentialRecovery ||
            (appStore.isConfigured && tailcatExperimentController.hasDeferredStartupRoute)
    }

    private func resumeAfterUnlockIfNeeded() {
        guard scenePhase == .active, UIApplication.shared.isProtectedDataAvailable,
              needsStartupRecovery, !foregroundResume.isInFlight else { return }
        beginForegroundRecovery()
    }

    private func beginForegroundRecovery() {
        let shouldRecoverTailcat = needsTailcatRecoveryAfterBackground || needsStartupRecovery
        let generation = foregroundResume.begin()
        let credentialScope = ForegroundCredentialRestoreScope(appStore)
        foregroundResumeTask = Task {
            var outcome = ForegroundResumeOutcome.cancelled
            // 无论怎么结束都要清掉进行中标记，否则通知闸门永远不开；
            // 但被更新任务顶掉的旧任务不能清掉新任务的标记，代次在 tracker 里把关。
            let profileID = appStore.activeConnectionProfileID
            defer {
                if foregroundResume.finish(
                    generation: generation,
                    outcome: outcome,
                    profileID: profileID
                ) {
                    foregroundResumeTask = nil
                    if unlockDuringRecovery {
                        unlockDuringRecovery = false
                        resumeAfterUnlockIfNeeded()
                    }
                }
            }
            outcome = await performForegroundResume(
                recoverTailcat: shouldRecoverTailcat,
                credentialScope: credentialScope
            )
        }
    }

    private var notificationRouteAlertBinding: Binding<Bool> {
        Binding(
            get: { notificationRouteAlertMessage != nil },
            set: { isPresented in
                if !isPresented {
                    notificationRouteAlertMessage = nil
                    retryNotificationOpen = nil
                }
            }
        )
    }

    private var notificationRouteTaskID: NotificationRouteTaskID {
        NotificationRouteTaskID(
            route: notificationResponseAdapter.pendingRoute,
            intent: notificationResponseAdapter.pendingRouteIntent,
            closedReason: sessionOpenGate.closedReason
        )
    }

    private var hasCompletedInitialBootstrap: Bool { bootstrapPhase == .completed }

    private var sessionOpenGate: NotificationRoutingGate {
        foregroundResume.routingGate(bootstrap: bootstrapPhase, opensSession: true)
    }

    private var lockScreenApprovalGate: NotificationRoutingGate {
        foregroundResume.routingGate(
            bootstrap: bootstrapPhase,
            opensSession: notificationResponseAdapter.approvalInbox.pending?.opensSession == true
        )
    }

    /// 闸门原因也进 task id：从“恢复中”变成“放行”必须重新触发任务，
    /// 而只有闸门状态变化、没有待处理通知时任务立即返回，不产生副作用。
    private var lockScreenApprovalRoutingTaskID: LockScreenApprovalRoutingTaskID {
        LockScreenApprovalRoutingTaskID(
            closedReason: lockScreenApprovalGate.closedReason,
            pending: notificationResponseAdapter.approvalInbox.pending,
            tailcatRouteMissing: sessionStore.needsTailcatRouteForNetworkRecovery
        )
    }

    private var deviceConnectionPhase: DeviceConnectionPhase {
        if needsTailcatRecoveryAfterBackground && (sessionStore.isAppInBackground || foregroundResume.isInFlight) {
            return .restoringRoute
        }
        return hasCompletedInitialBootstrap ? .settled : .startup
    }

    private var deferredStartupSelectionIsReady: Bool {
        deferredStartupSelectionRevision == workbenchRouteRevision
            && notificationLoadingIntent == nil
            && workbenchRoute.detailSessionID != nil && scenePhase == .active && !sessionStore.isLoading
            && sessionStore.loadedWorkspaceCatalogScope == appStore.activeHostScope
    }

    private func bootstrapAndRestoreSelection() async {
        let requestedRoute = workbenchRoute
        let requestedRouteRevision = workbenchRouteRevision
        let requestedSnapshot = decodedSessionRestoreSnapshot
        // 通知直读能自行补齐缺少的项目元数据，不需要等普通首屏或上次会话的历史。
        let scope = appStore.activeHostScope
        bootstrapPhase = .refreshingSessions
        if lockScreenApprovalGate.isReady {
            await notificationResponseAdapter.approvalInbox.prioritizeResultLookup()
        }
        guard !Task.isCancelled, appStore.activeHostScope == scope else { return }
        await sessionStore.bootstrap()
        await restoreStartupSelection(
            requestedRoute: requestedRoute,
            requestedRouteRevision: requestedRouteRevision,
            requestedSnapshot: requestedSnapshot
        )
    }

    private func restoreStartupSelection(
        requestedRoute: WorkbenchRestorationRoute,
        requestedRouteRevision: UInt64,
        requestedSnapshot: SessionRestoreSnapshot?
    ) async {
        func canRestore() -> Bool {
            guard !Task.isCancelled, workbenchRoute == requestedRoute,
                  workbenchRouteRevision == requestedRouteRevision,
                  sessionStore.lastSelectionCommit?.reason != .notification else { return false }
            // 通知打开失败或被取消时才补恢复；成功后不能再拿旧快照选一次。
            if notificationLoadingIntent != nil {
                deferredStartupSelectionRevision = requestedRouteRevision
                return false
            }
            return true
        }
        guard requestedRoute.detailSessionID != nil, canRestore() else { return }
        guard let requestedSnapshot else {
            // endpoint 或快照失效时安全回到列表，但不能覆盖 bootstrap 期间产生的新导航。
            setWorkbenchRoute(.sessions)
            return
        }

        let restoreLease = sessionStore.currentSelectionLease()
        let restoredSession = await sessionStore.resolveSessionForRestore(requestedSnapshot)
        guard canRestore(), sessionStore.isSelectionLeaseCurrent(restoreLease) else { return }
        guard let restoredSession else {
            setWorkbenchRoute(.sessions)
            return
        }
        _ = await sessionStore.selectSession(
            restoredSession,
            reason: .restoration,
            ifCurrent: restoreLease
        )
    }

    /// 前台恢复链路本体。每一步失败都要返回明确结论，而不是提前 return 让调用方猜。
    private func performForegroundResume(
        recoverTailcat: Bool,
        credentialScope: ForegroundCredentialRestoreScope
    ) async -> ForegroundResumeOutcome {
        sessionStore.noteForegroundResumeStarting()
        do {
            try await ForegroundResumeLifecycleAction.restoreForegroundCredentials(
                appStore: appStore,
                scope: credentialScope
            ) {
                // 已有点击时由前台维护任务稍后对账，不占用恢复凭据前的首个窗口。
                if notificationResponseAdapter.pendingSessionOpenIntent == nil {
                    await lockScreenApprovalStore.reconcileDeliveredNotifications()
                }
            }
        } catch {
            return await ForegroundResumeLifecycleAction.settleCredentialRestoreFailure(
                error, appStore: appStore, sessionStore: sessionStore, scope: credentialScope
            )
        }
        guard !Task.isCancelled, credentialScope.isCurrent(appStore) else { return .cancelled }
        if appStore.hasNoConfiguredHost {
            await sessionStore.resumeFromForeground()
            return .completed
        }
        return await restoreForegroundConnection(recoverTailcat: recoverTailcat)
    }

    private func restoreForegroundConnection(recoverTailcat: Bool) async -> ForegroundResumeOutcome {
        let warmUp = recoverTailcat ? sessionStore.beginConnectionWarmUp() : SessionStore.invalidConnectionWarmUpToken
        defer { sessionStore.endConnectionWarmUp(warmUp) }
        if recoverTailcat {
            let scope = appStore.activeHostScope
            let credentials = appStore.credentialLifecycleGeneration
            let pathGeneration = sessionStore.networkPathGeneration
            if sessionStore.needsTailcatRouteForNetworkRecovery, sessionStore.isNetworkUnavailable {
                await sessionStore.resumeFromForeground(failedTailcatPathGeneration: pathGeneration)
                return .tailcatUnavailable
            }
            let tailcatReady = await tailcatExperimentController
                .recoverRouteFromForeground(appStore: appStore)
            guard !Task.isCancelled else { return .cancelled }
            guard tailcatReady else {
                if appStore.activeHostScope == scope, appStore.credentialLifecycleGeneration == credentials,
                   appStore.connectionTermination == nil,
                   sessionStore.connectionTermination == nil, !sessionStore.isNetworkUnavailable {
                    let message: String?
                    switch tailcatExperimentController.state {
                    case .failed(let failure): message = failure
                    case .unavailable, .needsAddress: message = tailcatExperimentController.state.connectionMethodSummary
                    default: message = nil
                    }
                    if let message {
                        appStore.connectionStatus = .failed(message)
                        appStore.lastError = message
                    }
                }
                // 网络恢复事件会重建代理，下一次回前台也会检查线路。
                await sessionStore.resumeFromForeground(failedTailcatPathGeneration: pathGeneration)
                return .tailcatUnavailable
            }
            needsTailcatRecoveryAfterBackground = false
        }
        guard !Task.isCancelled else { return .cancelled }
        let preparesRuntime = recoverTailcat && sessionStore.canPrepareTailcatForegroundRuntime
        let generation = foregroundResume.generation
        let connectionReady = {
            foregroundResume.connectionReady(generation: generation)
            if lockScreenApprovalGate.isReady {
                await notificationResponseAdapter.approvalInbox.prioritizeResultLookup()
            }
        }
        if recoverTailcat, !appStore.connectionStatus.isConnected, !sessionStore.isNetworkUnavailable,
           sessionStore.connectionTermination == nil, !appStore.requiresRePairing {
            // 列表恢复与验证并行；用户停在设备页时也能用新的网关结果结束等待。
            async let verified = appStore.preflightConnection()
            await sessionStore.resumeFromForeground(onConnectionReady: connectionReady)
            _ = await verified
        } else {
            await sessionStore.resumeFromForeground(
                preparesForegroundRuntime: preparesRuntime, onConnectionReady: connectionReady
            )
        }
        return .completed
    }

    private var sessionListPollingTaskID: SessionListPollingTaskID {
        SessionListPollingTaskID(
            isSceneActive: scenePhase == .active,
            hasNoConfiguredHost: appStore.hasNoConfiguredHost,
            selectedProjectID: scenePhase == .active && !appStore.hasNoConfiguredHost
                ? sessionStore.selectedProjectID
                : nil
        )
    }

    private var lockScreenApprovalLifecycleTaskID: String {
        [
            scenePhase == .active ? "active" : "inactive",
            appStore.hasNoConfiguredHost ? "no-host" : "host",
            appStore.activeConnectionProfileID ?? "",
            String(lockScreenApprovalStore.tokenRevision),
            foregroundResume.isInFlight ? "resuming" : "settled",
            appStore.hasPendingKeychainRecovery ? "locked" : "ready",
            appStore.connectionProfiles.map(\.id).joined(separator: ","),
			lockScreenApprovalStore.notificationsEnabled ? "on" : "off",
			hasCompletedInitialBootstrap ? "ready" : "bootstrapping",
			String(appStore.connectionStatusRevision),
        ].joined(separator: "|")
    }

    private func refreshLockScreenApprovalLifecycle() async {
        guard scenePhase == .active, hasCompletedInitialBootstrap, !foregroundResume.isInFlight,
              !appStore.hasPendingKeychainRecovery else { return }
        // 首屏完成或恢复失败界面稳定后才允许维护。切机和退后台会取消当前任务。
        await Task.yield()
        guard !Task.isCancelled else { return }
        await lockScreenApprovalStore.maintainSources(appStore: appStore)
        guard !Task.isCancelled else { return }
        let activeID = appStore.activeConnectionProfileID
        let activeClient = try? appStore.client()
        // 实时活动可能仍绑定在另一台已维护来源上；传入当前连接，由协调器按实际绑定来源补检与补登记。
        liveActivityCoordinator.synchronize(client: activeClient, profileID: activeID)
        guard let id = activeID, let client = activeClient else { return }
        let installation = appStore.connectionProfiles.first { $0.id == id }?.installationID
        await lockScreenApprovalStore.reconcileDeliveredNotifications(
            client: client, sourceProfileTag: installation.map(NotificationSessionTag.profileTag)
        )
    }

    /// 锁屏动作只做两件事：把决策交给自己的 agentd，或者打开 App 看详情。
    /// 结果未知时如实展示未知——把超时当成已允许是这条链路上最危险的错误。
    private func handleLockScreenApproval(
        _ delivery: LockScreenApprovalDelivery
    ) async -> NotificationDeliveryOutcome {
        guard let decision = delivery.decision else {
            if delivery.notification.event == .resolved {
                await lockScreenApprovalStore.handleResolved(delivery.notification)
                return .handled
            }
            return await openLockScreenApprovalDetails(delivery)
        }
        let reference = NotificationRouteDiagnostics.shortReference(delivery.notification.actionID)
        await foregroundResumeTask?.value
        guard !Task.isCancelled else { return .retryLater }
        guard let source = try? await LockScreenApprovalRouting.sourceClient(
            for: delivery.notification,
            appStore: appStore,
            sessionStore: sessionStore,
            recoverRouteFromBackground: false
        ) else {
            guard !Task.isCancelled else { return .retryLater }
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.sourceClient,
                outcome: "failed",
                reason: "unavailable",
                correlation: reference
            )
            notificationRouteAlertMessage = L10n.text("ui.push_approval_result_unknown")
            return .handled
        }
        await lockScreenApprovalStore.submitDecision(
            decision,
            for: delivery.notification,
            client: source.client,
            notificationRequestIdentifier: delivery.requestIdentifier
        )
        if let message = lockScreenApprovalStore.lastDecisionMessage {
            notificationRouteAlertMessage = message
        }
        return .handled
    }

    /// 使用入队时的导航权；恢复失败可重试，但不能越过后来的通知或用户导航。
    private func openLockScreenApprovalDetails(
        _ delivery: LockScreenApprovalDelivery
    ) async -> NotificationDeliveryOutcome {
        let notification = delivery.notification
        let reference = NotificationRouteDiagnostics.shortReference(notification.actionID)
        guard let sourceID = LockScreenApprovalRouting.localProfileID(
            for: notification, profiles: appStore.connectionProfiles
        ), (try? validateSource(notification, id: sourceID)) == true else {
            notificationRouteAlertMessage = L10n.text("ui.push_approval_device_not_allowed")
            return .handled
        }
        // v2 的连续订阅编号只能在来源电脑上验证，不能凭本机旧快照跳过定位。
        let localSession = lockScreenApprovalStore.isMultiSource(sourceID) ? nil :
            localNotificationSession(for: notification, reference: reference)
        let intent = delivery.navigationIntent
        guard sessionStore.notificationNavigation.isCurrent(intent) else { return .handled }
        // 恢复失败只对发生失败的那台 Mac 生效；用户切到别的 Mac 后不再用旧结论拦通知。
        if sourceID == appStore.activeConnectionProfileID,
           let resumeOutcome = foregroundResume.outcome(forActiveProfileID: appStore.activeConnectionProfileID),
           resumeOutcome.blocksNotificationRouting,
           resumeOutcome != .tailcatUnavailable || sessionStore.needsTailcatRouteForNetworkRecovery {
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.sessionOpen,
                outcome: "deferred",
                reason: resumeOutcome.diagnosticReason,
                correlation: reference
            )
            if lastResumeFailureIntent != intent {
                lastResumeFailureIntent = intent
                retryNotificationOpen = delivery
                notificationRouteAlertMessage = L10n.text("ui.push_route_connection_not_restored")
            }
            return .retryLater
        }
        lastResumeFailureIntent = nil
        guard !Task.isCancelled else { return .retryLater }
        if let localSession {
            let route = SessionNotificationRoute.current(
                profileID: appStore.notificationRoutingProfileID,
                projectID: localSession.projectID,
                sessionID: localSession.id,
                runtimeProvider: localSession.runtimeProvider
            )
            await handleNotificationRoute(route, navigationIntent: intent, reference: reference)
            return notificationDeliveryOutcome(intent)
        }
        return await openLockScreenApprovalDetailsFromServer(
            delivery,
            reference: reference
        )
    }

    /// 已提交的历史加载可以继续；只有尚未提交且仍属于当前点击的取消才需要重试。
    private func notificationDeliveryOutcome(_ intent: UUID) -> NotificationDeliveryOutcome {
        if Task.isCancelled,
           sessionStore.notificationNavigation.isCurrent(intent),
           !sessionStore.notificationNavigation.hasCommitted(intent) {
            return .retryLater
        }
        return .handled
    }

    /// 同一台 Mac 且本地缓存能按会话标签唯一命中时，不必等网络定位。
    /// 命中与否由 SessionStore 自己记 local_resolve；这里只补“不是这台 Mac”这一条它看不到的原因。
    private func localNotificationSession(
        for notification: LockScreenApprovalNotification,
        reference: String?
    ) -> AgentSession? {
        guard LockScreenApprovalRouting.isLocalRouteEligible(
            notification,
            activeProfileID: appStore.activeConnectionProfileID,
            profiles: appStore.connectionProfiles
        ) else {
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.localResolve,
                outcome: "miss",
                reason: "other_mac",
                correlation: reference
            )
            return nil
        }
        return sessionStore.localNotificationSession(matching: notification)
    }

    private func openLockScreenApprovalDetailsFromServer(
        _ delivery: LockScreenApprovalDelivery,
        reference: String?
    ) async -> NotificationDeliveryOutcome {
        let notification = delivery.notification
        let intent = delivery.navigationIntent
        let initialProfileID = appStore.activeConnectionProfileID
        do {
            let source = try await resolveSourceClient(for: notification, intent: intent, reference: reference)
            guard sessionStore.notificationNavigation.isCurrent(intent) else { return .handled }
            try Task.checkCancellation()
            let destination = try await locateNotificationRoute(
                notification, id: source.profileID, client: source.client, reference: reference
            )
            let authorizedAt = Date()
            guard sessionStore.notificationNavigation.isCurrent(intent) else { return .handled }
            try Task.checkCancellation()
            guard try validateSource(notification, id: source.profileID) else {
                throw LockScreenApprovalRoutingError.sourceProfileUnavailable
            }
            if appStore.activeConnectionProfileID != source.profileID {
                _ = try await sessionStore.switchConnectionProfile(id: source.profileID, notificationIntent: intent)
            }
            // 自身切换和暖恢复不影响导航权；等待中用户返回或更新通知都会撤销它。
            guard sessionStore.notificationNavigation.isCurrent(intent) else { return .handled }
            try Task.checkCancellation()
            guard appStore.activeConnectionProfileID == source.profileID,
                  try validateSource(notification, id: source.profileID) else {
                throw LockScreenApprovalRoutingError.sourceProfileUnavailable
            }
            notificationResponseAdapter.approvalInbox.finishLookup(intent)
            if initialProfileID != source.profileID {
                // Tailcat 可能在定位前就完成了切机。新主机的列表独立补齐，不占用通知直读。
                let scope = appStore.activeHostScope
                Task { @MainActor in
                    guard appStore.activeHostScope == scope, !sessionStore.isAppInBackground else { return }
                    await sessionStore.bootstrap()
                }
            }
            // project_resolve 的命中规则由 SessionStore 记录；解析不到不再当成“来源档案不可用”，
            // 会话本身可能还在，只是本地没有可归属的工作区。
            guard let projectID = sessionStore.notificationProjectID(
                threadID: destination.threadID,
                cwd: destination.cwd,
                scopeID: destination.scopeID,
                projectID: destination.projectID
            ) else {
                notificationRouteAlertMessage = L10n.text("ui.the_session_corresponding_to_the_notification_is_temporarily")
                return .handled
            }
            // 审批已到终态也照样打开会话：用户想看的是结果，而不是一句“已过期”。
            let route = SessionNotificationRoute.current(
                profileID: appStore.notificationRoutingProfileID,
                projectID: projectID,
                sessionID: destination.threadID,
                runtimeProvider: destination.runtime
            )
            if appStore.authenticatedCredentialFingerprint == connectionCredentialFingerprint(source.client.token) {
                sessionStore.beginNotificationReading(delivery, destination: destination, authorizedAt: authorizedAt)
            }
            await handleNotificationRoute(route, navigationIntent: intent, reference: reference)
            return notificationDeliveryOutcome(intent)
        } catch {
            guard sessionStore.notificationNavigation.isCurrent(intent) else { return .handled }
            // 真取消（切后台、新通知顶替）静默保留；合成的 CancellationError（凭据代次
            // 或活动档案变了）任务并未被取消，必须如实提示，否则用户点了没反应。
            guard !Task.isCancelled else { return .retryLater }
            switch error {
            case is URLError, is CancellationError, LockScreenApprovalRoutingError.sourceCredentialUnavailable:
                retryNotificationOpen = delivery
            case AgentAPIError.server(let status, _) where status >= 500:
                retryNotificationOpen = delivery
            default:
                break
            }
            notificationRouteAlertMessage = LockScreenApprovalRouting.detailsErrorMessage(
                error,
                for: notification
            )
            return .handled
        }
    }

    private func resolveSourceClient(
        for notification: LockScreenApprovalNotification,
        intent: UUID,
        reference: String?
    ) async throws -> (profileID: String, client: AgentAPIClient) {
        let startedAt = Date()
        do {
            let source = try await LockScreenApprovalRouting.sourceClient(
                for: notification,
                appStore: appStore,
                sessionStore: sessionStore,
                recoverRouteFromBackground: false,
                navigationIntent: intent
            )
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.sourceClient,
                outcome: "ok",
                correlation: reference,
                elapsedMilliseconds: NotificationRouteDiagnostics.elapsedMilliseconds(since: startedAt)
            )
            return source
        } catch {
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.sourceClient,
                outcome: "failed",
                reason: Self.diagnosticReason(for: error),
                correlation: reference,
                elapsedMilliseconds: NotificationRouteDiagnostics.elapsedMilliseconds(since: startedAt)
            )
            throw error
        }
    }

    private func validateSource(_ notification: LockScreenApprovalNotification, id: String) throws -> Bool {
        guard id == LockScreenApprovalRouting.localProfileID(
            for: notification, profiles: appStore.connectionProfiles
        ) else { return false }
        _ = try lockScreenApprovalStore.ticketForRoute(notification, id: id)
        return true
    }

    private func locateNotificationRoute(
        _ notification: LockScreenApprovalNotification,
        id: String,
        client: AgentAPIClient,
        reference: String?
    ) async throws -> PushActionRouteResponse {
        let startedAt = Date()
        do {
            let destination = try await client.pushActionRoute(
                actionID: notification.actionID,
                deviceID: notification.deviceID,
                ticket: try await lockScreenApprovalStore.verifiedRouteTicket(notification, id: id, client: client),
                includeResult: notification.event == .completed && lockScreenApprovalStore.isMultiSource(id)
            )
            guard destination.matches(notification, requireAuthorization: lockScreenApprovalStore.isMultiSource(id)) else {
                throw AgentAPIError.server(status: 403, message: "")
            }
            // 旧版 agentd 不返回 kind/state；只有拿到时才把它们记进原因。
            let detail = [destination.kind, destination.state].compactMap { $0 }.joined(separator: "/")
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.routeLookup,
                outcome: "200",
                reason: detail.isEmpty ? nil : detail,
                correlation: reference,
                elapsedMilliseconds: NotificationRouteDiagnostics.elapsedMilliseconds(since: startedAt)
            )
            return destination
        } catch {
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.routeLookup,
                outcome: "failed",
                reason: Self.diagnosticReason(for: error),
                correlation: reference,
                elapsedMilliseconds: NotificationRouteDiagnostics.elapsedMilliseconds(since: startedAt)
            )
            throw error
        }
    }

    @discardableResult
    private func handleNotificationRoute(
        _ route: SessionNotificationRoute,
        navigationIntent: UUID,
        reference: String?
    ) async -> SessionNotificationOpenOutcome {
        let startedAt = Date()
        let outcome = await sessionStore.openSessionFromNotification(route, navigationIntent: navigationIntent)
        guard sessionStore.notificationNavigation.isCurrent(navigationIntent) else { return .superseded }
        sessionStore.finishNotificationReading(navigationIntent, outcome: outcome)
        let elapsed = NotificationRouteDiagnostics.elapsedMilliseconds(since: startedAt)
        switch outcome {
        case .opened:
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.sessionOpen,
                outcome: "opened",
                correlation: reference,
                elapsedMilliseconds: elapsed
            )
        case .superseded:
            // 唯一允许保持安静的结果：用户在等待期间已经明确去了别处。
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.sessionOpen,
                outcome: "superseded",
                correlation: reference,
                elapsedMilliseconds: elapsed
            )
        case .requiresProfileSwitch(let displayName):
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.sessionOpen,
                outcome: "requires_profile_switch",
                correlation: reference,
                elapsedMilliseconds: elapsed
            )
            if let displayName {
                notificationRouteAlertMessage = L10n.format("ui.this_notification_comes_from_value_please_switch_to", displayName)
            } else {
                notificationRouteAlertMessage = L10n.text("ui.this_notification_comes_from_another_mac_please_switch")
            }
        case .unavailable(let message):
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.sessionOpen,
                outcome: "unavailable",
                correlation: reference,
                elapsedMilliseconds: elapsed
            )
            if activeReading?.phase == .retry { return outcome }
            if let delivery = notificationResponseAdapter.approvalInbox.pending,
               delivery.navigationIntent == navigationIntent, delivery.decision == nil {
                retryNotificationOpen = delivery
            }
            notificationRouteAlertMessage = message
        }
        return outcome
    }

    /// 诊断只要错误类别：HTTP 状态码、取消、URLError 代码或错误类型名，不带描述文本。
    private static func diagnosticReason(for error: Error) -> String {
        if let apiError = error as? AgentAPIError {
            switch apiError {
            case .server(let status, _):
                return "http_\(status)"
            case .credentialsInvalid(let status, _):
                return "credentials_invalid_\(status)"
            case .invalidEndpoint:
                return "invalid_endpoint"
            case .insecurePublicHTTPEndpoint:
                return "insecure_endpoint"
            case .invalidResponse:
                return "invalid_response"
            case .decoding:
                return "decoding"
            }
        }
        if let routingError = error as? LockScreenApprovalRoutingError {
            switch routingError {
            case .sourceProfileUnavailable:
                return "source_profile_unavailable"
            case .sourceCredentialUnavailable:
                return "source_credential_unavailable"
            }
        }
        if isCancellationError(error) {
            return Task.isCancelled ? "cancelled" : "synthetic_cancellation"
        }
        if let urlError = error as? URLError {
            return "url_error_\(urlError.code.rawValue)"
        }
        return String(describing: type(of: error))
    }

    private var decodedSessionRestoreSnapshot: SessionRestoreSnapshot? {
        workbenchRoute.restoreSnapshot(
            from: lastSessionSnapshot,
            currentProfileID: appStore.activeConnectionProfileID,
            currentEndpoint: appStore.endpoint
        )
    }

    private var workbenchRoute: WorkbenchRestorationRoute {
        WorkbenchRestorationRoute(storageValue: workbenchRouteStorage)
    }

    private var workbenchRouteBinding: Binding<WorkbenchRestorationRoute> {
        Binding(
            get: { workbenchRoute },
            set: { setWorkbenchRoute($0) }
        )
    }

    private func setWorkbenchRoute(_ route: WorkbenchRestorationRoute) {
        guard workbenchRoute != route else { return }
        workbenchRouteRevision &+= 1
        workbenchRouteStorage = route.storageValue
        if route.detailSessionID == nil {
            // 用户已经真实离开详情页；旧快照继续存在会让下次冷启动再次进入会话。
            lastSessionSnapshot = ""
        } else {
            // 通知和工作区入口可能先完成 selectSession、再切详情路由；这里补齐另一种事件顺序。
            persistSessionRestoreSnapshotIfNeeded(sessionStore.selectedSession, route: route)
        }
        persistActiveHostRestoration()
    }

    private func persistSessionRestoreSnapshotIfNeeded(
        _ session: AgentSession?,
        route: WorkbenchRestorationRoute? = nil
    ) {
        let route = route ?? workbenchRoute
        guard let session,
              route.detailSessionID == session.id else { return }
        let snapshot = SessionRestoreSnapshot(
            profileID: appStore.notificationRoutingProfileID,
            endpoint: appStore.endpoint,
            session: session
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            lastSessionSnapshot = data.base64EncodedString()
            persistActiveHostRestoration()
        }
    }

    private func restoreActiveHostNavigationIfNeeded() {
        guard activeRestorationProfileID == nil else { return }
        let profileID = appStore.notificationRoutingProfileID
        activeRestorationProfileID = profileID
        guard let record = hostRestorationEnvelope.records[profileID] else {
            return
        }
        workbenchRouteRevision &+= 1
        workbenchRouteStorage = record.routeStorage
        lastSessionSnapshot = record.sessionSnapshot
    }

    private func switchRestorationNamespace(to rawProfileID: String?) {
        let nextProfileID = rawProfileID ?? appStore.notificationRoutingProfileID
        if let currentProfileID = activeRestorationProfileID {
            persistRestorationRecord(for: currentProfileID)
        }
        activeRestorationProfileID = nextProfileID
        let record = hostRestorationEnvelope.records[nextProfileID]
        workbenchRouteRevision &+= 1
        workbenchRouteStorage = record?.routeStorage ?? WorkbenchRestorationRoute.defaultStorageValue
        lastSessionSnapshot = record?.sessionSnapshot ?? ""
    }

    private func persistActiveHostRestoration() {
        guard let profileID = activeRestorationProfileID else { return }
        persistRestorationRecord(for: profileID)
    }

    private func persistRestorationRecord(for profileID: String) {
        var envelope = hostRestorationEnvelope
        envelope.records[profileID] = HostRestorationRecord(
            routeStorage: workbenchRouteStorage,
            sessionSnapshot: lastSessionSnapshot,
            updatedAt: Date()
        )
        // SceneStorage 只保留最近 8 台的轻量导航，不保存历史正文或媒体。
        if envelope.records.count > 8 {
            let retainedIDs = envelope.records
                .sorted { $0.value.updatedAt > $1.value.updatedAt }
                .prefix(8)
                .map(\.key)
            envelope.records = envelope.records.filter { retainedIDs.contains($0.key) }
        }
        if let data = try? JSONEncoder().encode(envelope) {
            hostRestorationStorage = data.base64EncodedString()
        }
    }

    private var hostRestorationEnvelope: HostRestorationEnvelope {
        guard let data = Data(base64Encoded: hostRestorationStorage),
              let decoded = try? JSONDecoder().decode(HostRestorationEnvelope.self, from: data) else {
            return HostRestorationEnvelope(records: [:])
        }
        return decoded
    }

    private var notificationOffer: TaskNotificationOffer? {
        guard scenePhase == .active,
              lockScreenApprovalStore.notificationsEnabled,
              lockScreenApprovalStore.status == .permissionRequired,
              let id = appStore.activeConnectionProfileID,
              lockScreenApprovalStore.hostSupportsPush(for: id),
              lockScreenApprovalStore.hasConsented(for: id)
        else { return nil }
        return TaskNotificationOffer {
            Task {
                await lockScreenApprovalStore.requestPermissionIfNeeded()
                guard appStore.activeConnectionProfileID == id else { return }
                await lockScreenApprovalStore.maintainSources(appStore: appStore, force: true)
                guard lockScreenApprovalStore.notificationsEnabled else { return }
                if case .active = lockScreenApprovalStore.status {
                    sessionStore.setStatusMessage(L10n.text("ui.push_enabled_feedback"))
                } else if case .notificationsDenied = lockScreenApprovalStore.status {
                    sessionStore.setStatusMessage(L10n.text("ui.push_denied_feedback"))
                } else if scenePhase == .active {
                    sessionStore.setStatusMessage(L10n.text("ui.push_setup_incomplete"))
                }
            }
        }
    }

    private var activeReading: NotificationReading? {
        guard let reading = sessionStore.notificationNavigation.reading,
              reading.scope == appStore.activeHostScope, !appStore.requiresRePairing,
              sessionStore.connectionTermination == nil, appStore.connectionTermination == nil,
              lockScreenApprovalStore.notificationsEnabled,
              lockScreenApprovalStore.notificationProfileIDs.contains(reading.scope.profileID) else { return nil }
        return reading
    }

    private var notificationLoadingIntent: UUID? {
        if let reading = activeReading, reading.reply != nil { return reading.delivery.navigationIntent }
        guard let intent = notificationResponseAdapter.pendingSessionOpenIntent,
              intent != lastResumeFailureIntent else { return nil }
        // 没有预览时沿用原先的工作台进度提示。
        if sessionStore.notificationNavigation.hasCommitted(intent),
           workbenchRoute.detailSessionID == sessionStore.selectedSessionID, activeReading == nil { return nil }
        return intent
    }

    private var notificationDetail: NotificationDetailPresentation? {
        guard let intent = notificationLoadingIntent else { return nil }
        let reading = activeReading
        let delivery = reading?.delivery ?? notificationResponseAdapter.approvalInbox.pending
        return NotificationDetailPresentation(
            intent: intent,
            reading: scenePhase == .active ? reading : nil,
            reference: NotificationRouteDiagnostics.shortReference(delivery?.notification.actionID),
            close: {
                guard sessionStore.notificationNavigation.isCurrent(intent) else { return }
                sessionStore.notificationNavigation.reading = nil
                notificationResponseAdapter.cancelSessionOpen(intent)
            },
            retry: { if let delivery { retryOpening(delivery) } }
        )
    }

    private var appShell: some View {
        UnifiedWorkbenchShell(
            showingInspector: $showingLogInspector,
            restorationRoute: workbenchRouteBinding,
            notificationDetail: notificationDetail
        )
        .environment(\.taskNotificationOffer, notificationOffer)
        // 操作反馈和回复提醒都落在当前页导航栏与会话页状态卡片之下（#738）。
        .inAppNoticePlacementScope()
        .onChange(of: activeReading?.id) { _, id in
            if id == nil { sessionStore.notificationNavigation.reading = nil }
        }
    }
}

private struct HostRestorationEnvelope: Codable {
    var records: [String: HostRestorationRecord]
}

private struct HostRestorationRecord: Codable {
    let routeStorage: String
    let sessionSnapshot: String
    let updatedAt: Date
}

private struct NotificationRouteTaskID: Equatable {
    let route: SessionNotificationRoute?
    let intent: UUID?
    let closedReason: NotificationRoutingGate.ClosedReason?
}

private struct LockScreenApprovalRoutingTaskID: Equatable {
    let closedReason: NotificationRoutingGate.ClosedReason?
    let pending: LockScreenApprovalDelivery?
    let tailcatRouteMissing: Bool
}

private struct SessionListPollingTaskID: Equatable {
    let isSceneActive: Bool
    let hasNoConfiguredHost: Bool
    let selectedProjectID: String?
}

/// SwiftUI 的容器宽度会随 Split View 改变；通过实际 Window Scene 读取物理屏幕，
/// 才能让 iPad mini 的默认字号稳定，并避免大屏 iPad 窄窗口被误判。
private struct ThemeScreenContextReader: UIViewRepresentable {
    let onResolve: @MainActor (_ isPad: Bool, _ screenSize: CGSize) -> Void

    func makeUIView(context: Context) -> ThemeScreenContextView {
        ThemeScreenContextView(onResolve: onResolve)
    }

    func updateUIView(_ uiView: ThemeScreenContextView, context: Context) {
        uiView.onResolve = onResolve
    }
}

private final class ThemeScreenContextView: UIView {
    var onResolve: @MainActor (_ isPad: Bool, _ screenSize: CGSize) -> Void

    init(onResolve: @escaping @MainActor (_ isPad: Bool, _ screenSize: CGSize) -> Void) {
        self.onResolve = onResolve
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let screen = window?.windowScene?.screen else {
            return
        }
#if targetEnvironment(macCatalyst)
        let isPad = false
#else
        let isPad = traitCollection.userInterfaceIdiom == .pad
#endif
        onResolve(isPad, screen.bounds.size)
    }
}

/// 将中转协调的观察点限制在小视图中，避免根工作台的泛型链继续增长。
private struct MimiRelayConnectionLifecycle: ViewModifier {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var tailcatExperimentController: TailcatExperimentController
    @EnvironmentObject private var managedConnectionEntitlementStore: ManagedConnectionEntitlementStore

    func body(content: Content) -> some View {
        content
        .onChange(of: appStore.connectionStatus) { _, _ in
            sessionStore.reconcileMimiRelay(managedConnectionEntitlementStore)
        }
        .onChange(of: tailcatExperimentController.relayChoiceRevision) { _, _ in
            sessionStore.reconcileMimiRelay(managedConnectionEntitlementStore)
        }
        .onChange(of: managedConnectionEntitlementStore.status) { _, _ in
            sessionStore.reconcileMimiRelay(managedConnectionEntitlementStore)
        }
        .onChange(of: sessionStore.inFlightConnectionChangeGeneration) { _, operation in
            if operation == nil { sessionStore.reconcileMimiRelay(managedConnectionEntitlementStore) }
        }
        .onChange(of: tailcatExperimentController.state) { _, _ in
            sessionStore.reconcileMimiRelay(managedConnectionEntitlementStore)
        }
        .onChange(of: appStore.activeConnectionProfileID) { _, _ in
            // reconcileMimiRelay 内部已按 mimiRelay.profileID != profile.id 取消旧电脑任务；
            // 这里不能无条件 cancelMimiRelay()，否则前面其他 onChange 刚为新电脑启动的启用会被立即打断并触发自回滚（#1200）。
            sessionStore.reconcileMimiRelay(managedConnectionEntitlementStore)
        }
    }
}
