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
            bottomContentMargin: scrollBreathingMargin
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
        bottomContentMargin: CGFloat
    ) -> some View {
        NavigationStack(path: compactSingleCanvasPathBinding(layout: layout)) {
            compactSingleCanvasRoot(
                layout: layout,
                tokens: tokens,
                bottomContentMargin: bottomContentMargin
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
        bottomContentMargin: CGFloat
    ) -> some View {
        // 方案 B：彻底 1 层顶部——移除顶部「我的 / 设备」顶栏，单行项目条紧贴状态栏下方；
        // 「我的 / 搜索 / 新建 +」统一收到底部三段浮栏并经 `.safeAreaInset(edge: .bottom)` 天然避让键盘。
        workspaces(
            layout: layout,
            bottomContentMargin: bottomContentMargin,
            compactCanvasMode: compactCanvasModeBinding(layout: layout),
            hasCrossProjectAttention: compactHasCrossProjectAttention,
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
                mode: navigationState.compactCanvasMode,
                tokens: tokens,
                bridge: singleCanvasBridge,
                fallbackWorkspaceID: { rememberedWorkspaceID },
                onOpenMe: { open(.me, layout: layout) },
                onOpenDevicesForReconnect: { openConnectionSettings(layout: layout) },
                onCreateDraftSession: { beginCompactDraftSessionFromDock() }
            )
        }
        .background(tokens.workbenchCanvasBackground.ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
    }

    func beginCompactDraftSessionFromDock() {
        let mode = navigationState.compactCanvasMode
        let preferredProjectID: String?
        let preferredRuntimeProvider: String?
        if mode == .workspace {
            preferredProjectID = WorkspaceBrowseSelectionState.resolvedWorkspaceID(
                current: singleCanvasBridge.activeWorkspaceID,
                retainedCurrent: nil,
                remembered: rememberedWorkspaceID,
                activeProjectID: sessionStore.selectedProjectID,
                projectIDs: sessionStore.sidebarProjects.map(\.id)
            )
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

    var compactHasCrossProjectAttention: Bool {
        let currentWorkspaceID = WorkspaceBrowseSelectionState.resolvedWorkspaceID(
            current: rememberedWorkspaceID,
            retainedCurrent: nil,
            remembered: rememberedWorkspaceID,
            activeProjectID: sessionStore.selectedProjectID,
            projectIDs: sessionStore.sidebarProjects.map(\.id)
        )
        return CompactCrossProjectAttentionPolicy.hasCrossProjectAttention(
            mode: navigationState.compactCanvasMode,
            hasNoConfiguredHost: appStore.hasNoConfiguredHost,
            currentWorkspaceID: currentWorkspaceID,
            sessions: sessionStore.sessions,
            isListable: sessionStore.isListableSession(_:),
            now: sessionStore.sessionListNow(),
            members: appStore.memberIndex.groups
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
                guard mode != navigationState.compactCanvasMode else { return }
                applyInteractiveNavigation(
                    .open(mode.rootDestination, source: nil),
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
            SettingsView(
                isInitialSetup: false,
                showsDoneButton: true,
                showsDeviceEntry: true,
                navigation: settingsNavigation,
                qrScannerPresentation: settingsQRCodeScanner
            )
            .hostSwitchToastsInSettingsSheet(
                showsHostSwitchNotice: hostSwitchNoticeVisibility(inSettingsSheet: true),
                presentedHostSwitchNoticeID: presentedHostSwitchNoticeIDBinding
            )
        case .devices:
            WorkbenchDevicesSheetView(
                navigation: settingsNavigation,
                qrScannerPresentation: settingsQRCodeScanner
            )
            .hostSwitchToastsInSettingsSheet(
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
    struct PendingRelaySetupTrigger: Equatable {
        let profileID: String?
        let isScannerCoverPresented: Bool
    }

    struct PendingManagedRouteTrigger: Equatable {
        let route: ManagedConnectionEntitlementStore.PendingRoute?
        let isScannerCoverPresented: Bool
    }

    var pendingRelaySetupTaskID: PendingRelaySetupTrigger {
        PendingRelaySetupTrigger(
            profileID: sessionStore.mimiRelaySetupProfileID,
            isScannerCoverPresented: settingsQRCodeScanner.isCoverPresented
        )
    }

    var pendingManagedConnectionRouteTaskID: PendingManagedRouteTrigger {
        PendingManagedRouteTrigger(
            route: managedConnectionEntitlementStore.pendingRoute,
            isScannerCoverPresented: settingsQRCodeScanner.isCoverPresented
        )
    }

    /// 兑换链接可能在首次连接时打开，那时工作台还不存在；工作台出现后再把用户带到下一步（#949）。
    func applyPendingManagedConnectionRoute(layout: WorkbenchLayout) {
        guard !settingsQRCodeScanner.isCoverPresented,
              let route = managedConnectionEntitlementStore.consumePendingRoute() else { return }
        // 兑换链接只对内置连接算选择了 Mimi；Tailscale、局域网保留原线路。
        if route == .connectComputer, let profile = sessionStore.appStore.activeConnectionProfile,
           profile.connectionRoute.usesTailcat {
            sessionStore.tailcatExperimentController?.selectRelayService(.mimi, profileID: profile.id)
            sessionStore.reconcileMimiRelay(managedConnectionEntitlementStore, retry: true)
        }
        openConnectionSettings(layout: layout)
        if layout.usesCompactNavigation {
            settingsNavigation.mePath = [.connection, .managedConnection]
        } else {
            settingsNavigation.devicePath = [.managedConnection]
        }
    }

    func applyPendingRelaySetup(layout: WorkbenchLayout) {
        guard !settingsQRCodeScanner.isCoverPresented,
              let profileID = sessionStore.mimiRelaySetupProfileID else { return }
        sessionStore.mimiRelaySetupProfileID = nil
        guard profileID == sessionStore.appStore.activeConnectionProfileID else { return }
        openConnectionSettings(layout: layout)
        if layout.usesCompactNavigation {
            settingsNavigation.mePath = [.connection, .managedConnection]
        } else {
            settingsNavigation.devicePath = [.managedConnection]
        }
    }
}
