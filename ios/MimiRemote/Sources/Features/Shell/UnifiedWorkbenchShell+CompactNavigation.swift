import SwiftUI
import UIKit

/// 紧凑单画布导航、底部三段浮栏与顶层 Sheet 组装，独立于宽屏侧栏与会话状态处理。
extension UnifiedWorkbenchShell {
    func compactLayout(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        bottomSafeAreaInset: CGFloat
    ) -> some View {
        // 底部三段浮栏通过 `.safeAreaInset(edge: .bottom)` 挂载，滚动容器已避让浮栏高度；
        // `workbenchBottomChromeClearance` 暴露含浮栏的完整底边距，显式 `bottomContentMargin` 只保留常规呼吸间距。
        let bottomChromeClearance = CompactBottomDockMetrics.bottomChromeClearance(
            bottomSafeAreaInset: bottomSafeAreaInset
        )
        let scrollBreathingMargin = WorkbenchPageLayout.regularPadding

        return compactNavigationRoot(
            layout: layout,
            tokens: tokens,
            bottomContentMargin: scrollBreathingMargin,
            bottomSafeAreaInset: bottomSafeAreaInset
        )
        .environment(
            \.workspaceSessionFabInsets,
            WorkspaceSessionFabMetrics.overlayInsets(tabletTabBarDrop: nil)
        )
        .environment(\.workbenchBottomChromeClearance, bottomChromeClearance)
        .environment(\.workbenchHasCompactTabBar, true)
        .environment(\.workbenchHasBottomTabBar, false)
        .environment(\.compactSingleCanvasBridge, singleCanvasBridge)
        .themedWorkbenchNavigationChrome(
            tokens: tokens,
            colorScheme: themeStore.resolvedColorScheme(for: colorScheme)
        )
    }

    @ViewBuilder
    func compactNavigationRoot(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        bottomContentMargin: CGFloat,
        bottomSafeAreaInset: CGFloat
    ) -> some View {
        NavigationStack(path: compactSingleCanvasPathBinding(layout: layout)) {
            compactSingleCanvasRoot(
                layout: layout,
                tokens: tokens,
                bottomContentMargin: bottomContentMargin,
                bottomSafeAreaInset: bottomSafeAreaInset
            )
            .navigationDestination(for: AppDestination.self) { destination in
                compactDestination(
                    destination,
                    layout: layout,
                    tokens: tokens,
                    shouldHideTabBar: false
                )
            }
        }
    }

    func compactSingleCanvasRoot(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        bottomContentMargin: CGFloat,
        bottomSafeAreaInset: CGFloat
    ) -> some View {
        // 方案 B：彻底 1 层顶部——移除顶部「我的 / 设备」顶栏，单行项目条紧贴状态栏下方；
        // 「我的 / 搜索 / 新建 +」统一收到底部三段浮栏并经 `.safeAreaInset(edge: .bottom)` 天然避让键盘。
        workspaces(
            layout: layout,
            bottomContentMargin: bottomContentMargin,
            compactCanvasMode: compactCanvasModeBinding(layout: layout),
            compactAllSessionsOverlay: {
                AnyView(
                    sessionList(
                        layout: layout,
                        bottomContentMargin: bottomContentMargin
                    )
                )
            }
        )
        .environment(\.compactWorkspaceWidth, layout.containerWidth)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            CompactBottomDockBar(
                tokens: tokens,
                bridge: singleCanvasBridge,
                bottomSafeAreaInset: bottomSafeAreaInset,
                onOpenMe: { open(.me, layout: layout) },
                onOpenDevicesForReconnect: { openConnectionSettings(layout: layout) },
                onCreateDraftSession: { beginCompactDraftSessionFromDock(layout: layout) }
            )
        }
        .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
    }

    func beginCompactDraftSessionFromDock(layout: WorkbenchLayout) {
        guard isCompactCanvasActive, navigationState.compactSingleCanvasPath.isEmpty else { return }
        let mode = singleCanvasBridge.activeCanvasMode
        // 用户可以在滚动停稳前点击「＋」，先把实际页作为新会话的返回目标。
        if let event = navigationState.compactCanvasCommit(for: mode) {
            applyNavigation(event, layout: layout)
        }
        let preferredProjectID: String?
        let preferredRuntimeProvider: String?
        if mode == .workspace {
            // 目录可能刚失效，交由草稿入口校验显式 ID，不能在这里替换成另一个项目。
            preferredProjectID = singleCanvasBridge.activeWorkspaceID ?? rememberedWorkspaceID
                ?? sessionStore.selectedProjectID ?? sessionStore.sidebarProjects.first?.id
            preferredRuntimeProvider = resolvedCompactWorkspaceRuntimeProvider
        } else {
            preferredProjectID = nil
            preferredRuntimeProvider = nil
        }
        _ = sessionStore.beginCompactDraftSession(
            preferredProjectID: preferredProjectID,
            preferredRuntimeProvider: preferredRuntimeProvider
        )
    }

    func compactSingleCanvasPathBinding(
        layout: WorkbenchLayout
    ) -> Binding<[AppDestination]> {
        Binding(
            get: {
                navigationState.compactSingleCanvasPath
            },
            set: { path in
                let expectedPath = navigationState.compactSingleCanvasPath
                guard path != expectedPath else { return }
                if case .subagent = expectedPath.last,
                   !path.contains(where: {
                       if case .subagent = $0 { return true }
                       return false
                   }) {
                    closeRelatedSubagent(keepInspectorVisible: false)
                }
                let activeTab = navigationState.compactCanvasMode.compactTab
                let lane: WorkbenchNavigationBindingScheduler.Lane = activeTab == .workspaces
                    ? .compactWorkspacesPath
                    : .compactSessionsPath
                applyInteractiveNavigation(
                    .compactPathChanged(tab: activeTab, path: path),
                    lane: lane,
                    layout: layout
                )
            }
        )
    }

    func compactCanvasModeBinding(layout: WorkbenchLayout) -> Binding<CompactCanvasMode> {
        Binding(
            get: { navigationState.compactCanvasMode },
            set: { mode in
                guard isCompactCanvasActive, let event = navigationState.compactCanvasCommit(for: mode) else { return }
                applyInteractiveNavigation(
                    event,
                    lane: .compactTab,
                    layout: layout
                )
            }
        )
    }

    @ViewBuilder
    func workbenchSheetContent(
        presentation: WorkbenchSheetPresentation,
        layout: WorkbenchLayout
    ) -> some View {
        switch presentation.destination {
        case .newSession:
            newSessionSheet(
                presentation: presentation,
                layout: layout
            )
        case .settings:
            SettingsView(
                isInitialSetup: false,
                opensConnectionForRepair: opensRepairInSettingsSheet
            )
            .hostSwitchToastsInSettingsSheet(
                showsHostSwitchNotice: hostSwitchNoticeVisibility(inSettingsSheet: true),
                presentedHostSwitchNoticeID: presentedHostSwitchNoticeIDBinding
            )
        case .me:
            CompactMeSheetContainer(
                navigation: settingsNavigation,
                qrScannerPresentation: settingsQRCodeScanner,
                showsHostSwitchNotice: hostSwitchNoticeVisibility(inSettingsSheet: true),
                presentedHostSwitchNoticeID: presentedHostSwitchNoticeIDBinding
            )
        }
    }
}

private struct PhoneConversationKeyboardVisibleKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

private struct PhoneConversationDetailIsActiveKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// nil 保留原有会话布局，只有 iPhone 的会话详情才提供键盘状态。
    var phoneConversationKeyboardVisible: Bool? {
        get { self[PhoneConversationKeyboardVisibleKey.self] }
        set { self[PhoneConversationKeyboardVisibleKey.self] = newValue }
    }

    /// 标识紧凑会话详情是否正处于可见前景，用于在非活跃态阻断副作用。
    var phoneConversationDetailIsActive: Bool {
        get { self[PhoneConversationDetailIsActiveKey.self] }
        set { self[PhoneConversationDetailIsActiveKey.self] = newValue }
    }
}

enum PhoneKeyboardVisibility {
    /// 以软键盘实际占用屏幕底部的高度为准，过滤外接硬件键盘的细长快捷栏（<= 64pt）。
    static func isSoftKeyboardOccupyingBottom(
        screenBounds: CGRect,
        keyboardEndFrame: CGRect
    ) -> Bool {
        let overlap = screenBounds.intersection(keyboardEndFrame)
        return !overlap.isNull && overlap.height > 64
    }

    @MainActor
    static func resolvedScreenBounds(from notification: Notification) -> CGRect? {
        if let screen = notification.object as? UIScreen {
            return screen.coordinateSpace.bounds
        }
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = windowScenes.first { $0.activationState == .foregroundActive } ?? windowScenes.first
        return activeScene?.screen.coordinateSpace.bounds
    }
}

struct SessionBottomTabBarModifier: ViewModifier {
    let usesPhoneIntegratedBottomChrome: Bool
    let shouldHideTabBar: Bool
    let isActiveDetail: Bool

    @State private var isKeyboardVisible = false

    func body(content: Content) -> some View {
        if usesPhoneIntegratedBottomChrome {
            content
                .environment(\.phoneConversationKeyboardVisible, isActiveDetail && isKeyboardVisible)
                .environment(\.phoneConversationDetailIsActive, isActiveDetail)
                .toolbar(shouldHideTabBar || (isActiveDetail && isKeyboardVisible) ? .hidden : .automatic, for: .tabBar)
                // 以软键盘实际占用的区域为准，后台或非活跃详情不响应键盘通知。
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
                    guard isActiveDetail,
                          let screenBounds = PhoneKeyboardVisibility.resolvedScreenBounds(from: note),
                          let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
                    isKeyboardVisible = PhoneKeyboardVisibility.isSoftKeyboardOccupyingBottom(
                        screenBounds: screenBounds,
                        keyboardEndFrame: frame
                    )
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                    isKeyboardVisible = false
                }
                .onChange(of: isActiveDetail) { _, active in
                    if !active {
                        isKeyboardVisible = false
                    }
                }
                .onDisappear { isKeyboardVisible = false }
        } else {
            content
                .environment(\.phoneConversationDetailIsActive, isActiveDetail)
                .toolbar(shouldHideTabBar ? .hidden : .automatic, for: .tabBar)
        }
    }
}

extension UnifiedWorkbenchShell {
    /// 独立设置和新建会话各自拥有导航栈，不能承接工作台的中转页。
    enum PendingDeviceRouteHost: Equatable {
        case blocked
        case compact
        case wide

        static func resolve(
            usesCompactNavigation: Bool,
            sheet: WorkbenchSheetDestination?,
            lastPresentedSheet: WorkbenchSheetDestination?,
            settingsModalIsPresented: Bool
        ) -> Self {
            guard !settingsModalIsPresented else { return .blocked }
            if let sheet {
                return sheet == .me && usesCompactNavigation ? .compact : .blocked
            }
            guard lastPresentedSheet == nil else { return .blocked }
            return usesCompactNavigation ? .compact : .wide
        }

        @MainActor
        func consumeManagedRoute(
            from store: ManagedConnectionEntitlementStore
        ) -> ManagedConnectionEntitlementStore.PendingRoute? {
            guard self != .blocked, store.pendingRoute != nil else { return nil }
            return store.consumePendingRoute()
        }

        @MainActor
        func consumeRelaySetup(from store: SessionStore) -> Bool {
            guard self != .blocked, let profileID = store.mimiRelaySetupProfileID else { return false }
            store.mimiRelaySetupProfileID = nil
            return profileID == store.appStore.activeConnectionProfileID
        }
    }

    struct PendingRelaySetupTrigger: Equatable {
        let profileID: String?
        let host: PendingDeviceRouteHost
    }

    struct PendingManagedRouteTrigger: Equatable {
        let route: ManagedConnectionEntitlementStore.PendingRoute?
        let host: PendingDeviceRouteHost
    }

    var pendingRelaySetupTaskID: PendingRelaySetupTrigger {
        PendingRelaySetupTrigger(
            profileID: sessionStore.mimiRelaySetupProfileID,
            host: pendingDeviceRouteHost
        )
    }

    var pendingManagedConnectionRouteTaskID: PendingManagedRouteTrigger {
        PendingManagedRouteTrigger(
            route: managedConnectionEntitlementStore.pendingRoute,
            host: pendingDeviceRouteHost
        )
    }

    /// 兑换链接可能在首次连接时打开，那时工作台还不存在；工作台出现后再把用户带到下一步（#949）。
    func applyPendingManagedConnectionRoute(layout: WorkbenchLayout) {
        guard !Task.isCancelled, layout.usesCompactNavigation == isCompactCanvasActive,
              let route = pendingDeviceRouteHost.consumeManagedRoute(from: managedConnectionEntitlementStore)
        else { return }
        // 兑换链接只对内置连接算选择了 Mimi；Tailscale、局域网保留原线路。
        if route == .connectComputer, let profile = sessionStore.appStore.activeConnectionProfile,
           profile.connectionRoute.usesTailcat {
            sessionStore.tailcatExperimentController?.selectRelayService(.mimi, profileID: profile.id)
            sessionStore.reconcileMimiRelay(managedConnectionEntitlementStore, retry: true)
        }
        openManagedDeviceSettings(layout: layout)
    }

    func applyPendingRelaySetup(layout: WorkbenchLayout) {
        guard !Task.isCancelled, layout.usesCompactNavigation == isCompactCanvasActive,
              pendingDeviceRouteHost.consumeRelaySetup(from: sessionStore) else { return }
        openManagedDeviceSettings(layout: layout)
    }

    private func openManagedDeviceSettings(layout: WorkbenchLayout) {
        openConnectionSettings(layout: layout)
        if layout.usesCompactNavigation {
            settingsNavigation.mePath = [.connection, .managedConnection]
        } else {
            settingsNavigation.devicePath = [.managedConnection]
        }
    }
}
