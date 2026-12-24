import SwiftUI

/// 只控制冷启动的视觉过渡。计时从 App 创建开始，不改变连接预热、退避或通知路由。
struct ColdLaunch {
    enum Stage: Equatable {
        case connecting, workspaces, sessions, restoring

        var title: String {
            switch self {
            case .connecting: L10n.text("ui.connecting_to_your_mac")
            case .workspaces: L10n.text("ui.loading_workspace")
            case .sessions: L10n.text("ui.loading_sessions")
            case .restoring: L10n.text("ui.live_status_restoring_history")
            }
        }
    }

    private(set) var deadline: ContinuousClock.Instant?
    private(set) var allowsFadeOut = true

    init(start: ContinuousClock.Instant = .now) {
        #if !targetEnvironment(macCatalyst)
        deadline = start + .seconds(2)
        #endif
    }

    mutating func dismiss(animated: Bool = false) {
        allowsFadeOut = animated
        deadline = nil
    }

    @MainActor
    func stage(
        app: AppStore, sessions: SessionStore, route: WorkbenchRestorationRoute,
        bootstrapped: Bool, hasExternalDestination: Bool, now: ContinuousClock.Instant = .now
    ) -> Stage? {
        guard let deadline, now < deadline, !hasExternalDestination,
              app.isConfigured, app.connectionTermination == nil,
              !sessions.isNetworkUnavailable, sessions.connectionTermination == nil,
              !sessions.isConnectionSwitchInProgress, sessions.operationFeedback == nil else { return nil }

        // 首帧先于 beginConnectionWarmUp。隧道建立中探测失败仍会重试，先保持过渡。
        if case .failed = app.connectionStatus, !sessions.isEstablishingConnection { return nil }
        guard sessions.selectedSessionID == nil else { return nil }
        // 预热结束后出现可读错误时立即让出页面，保留原有错误提示与重试入口。
        let hasError = !(sessions.userFacingErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if hasError, !sessions.isEstablishingConnection { return nil }

        // 工作区目录通常比会话首屏先到。空目录可以立即操作；有常用目录时，会话页在
        // settledInitialSessionLibraryProfileIDs 落定前会展示整页圆环加载，因此不能因
        // bootstrap 返回或首个工作区写入 sessions 而提前退场。
        let catalogReady = sessions.loadedWorkspaceCatalogScope == app.activeHostScope
        let hasRecents = !sessions.recentWorkspaces.isEmpty
        let awaitsInitialLibrary = hasRecents
            && !sessions.settledInitialSessionLibraryProfileIDs.contains(app.activeHostScope.profileID)

        switch route {
        case .workspaces:
            if bootstrapped || !sessions.sessions.isEmpty || catalogReady || hasRecents || !sessions.sidebarProjects.isEmpty {
                return nil
            }
        case .sessions:
            if awaitsInitialLibrary {
                return app.connectionStatus.isConnected ? .sessions : .connecting
            }
            if bootstrapped || !sessions.sessions.isEmpty || catalogReady {
                return nil
            }
        case .session:
            // 恢复上次会话期间，首个工作区先写入 sessions 时目标会话尚未选中，继续由开屏衔接。
            if bootstrapped || (catalogReady && !hasRecents) {
                return nil
            }
        }

        guard app.connectionStatus.isConnected else { return .connecting }
        switch route {
        case .sessions: return .sessions
        case .workspaces: return .workspaces
        case .session: return .restoring
        }
    }
}

struct ColdLaunchOverlay: ViewModifier {
    @Binding var launch: ColdLaunch
    let stage: ColdLaunch.Stage?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        let visible = launch.deadline != nil && stage != nil && scenePhase != .background
        // 工作台始终挂载，过渡期间不让触摸和读屏落到被遮挡的控件上。
        content
            .allowsHitTesting(!visible)
            .accessibilityHidden(visible)
            .overlay {
                ZStack {
                    if visible, let stage, let deadline = launch.deadline {
                        ColdLaunchScreen(stage: stage)
                            .transition(.opacity)
                            .task {
                                do {
                                    try await Task.sleep(until: deadline, clock: .continuous)
                                    launch.dismiss(animated: true)
                                } catch { /* 提前进入工作台时随视图取消。 */ }
                            }
                    }
                }
                .allowsHitTesting(visible)
                .animation(reduceMotion || !launch.allowsFadeOut ? nil : .easeOut(duration: 0.15), value: visible)
            }
            .onChange(of: visible, initial: true) { _, showing in
                // 包括首帧直接显示配对页的情况。之后网络恢复、换机都不重播。
                if !showing, launch.deadline != nil { launch.dismiss(animated: true) }
            }
    }
}

struct ColdLaunchScreen: View {
    let stage: ColdLaunch.Stage
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        GeometryReader { proxy in
            let width = min(196, proxy.size.width * 0.46, proxy.size.height * 0.39)
            VStack(spacing: 26) {
                ConnectionLoop(launchWidth: width)
                Text(stage.title)
                    .font(.subheadline)
                    .foregroundStyle(Color.primary.opacity(contrast == .increased ? 1 : 0.6))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color("LaunchBackground").ignoresSafeArea())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("app.coldLaunch")
    }
}
