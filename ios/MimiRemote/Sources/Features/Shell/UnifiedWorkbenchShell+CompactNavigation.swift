import SwiftUI
import UIKit

/// 紧凑导航的页面组装独立于侧栏与会话状态处理。
extension UnifiedWorkbenchShell {
    func compactLayout(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        bottomSafeAreaInset: CGFloat
    ) -> some View {
        let isIOS26OrLater: Bool
        if #available(iOS 26.0, *) {
            isIOS26OrLater = true
        } else {
            isIOS26OrLater = false
        }
        let hasSystemBottomTabBar = WorkbenchPageLayout.hasBottomTabBar(
            isPhone: layout.isPhone,
            isHorizontallyCompact: horizontalSizeClass == .compact,
            isIOS26OrLater: isIOS26OrLater
        )
        let usesTabletBottomTabBar = UIDevice.current.userInterfaceIdiom == .pad && !hasSystemBottomTabBar
        // iPad 独立底栏用 safeAreaInset 留位，列表和浮动操作已拿到缩短后的内容区域。
        let bottomChromeClearance = hasSystemBottomTabBar
            ? WorkbenchPageLayout.compactBottomChromeClearance(
                bottomSafeAreaInset: bottomSafeAreaInset
            )
            : max(bottomSafeAreaInset, WorkbenchPageLayout.regularPadding)
        let showsTabletHostSwitcher = !layout.isPhone && isBrowsingCompactRootList

        return compactNavigationRoot(
            layout: layout,
            tokens: tokens,
            bottomContentMargin: bottomChromeClearance,
            hasSystemBottomTabBar: hasSystemBottomTabBar,
            usesTabletBottomTabBar: usesTabletBottomTabBar
        )
        // 浮层归 Shell 所有，但"正文是不是已经在表达进行中"只有根页面知道：
        // 预热窗口和目录加载都算，所以不能在这里用 store 重新推一遍。
        .overlayPreferenceValue(
            WorkbenchRootConnectionProgressKey.self,
            alignment: .topLeading
        ) { rootShowsConnectionProgress in
            if showsTabletHostSwitcher {
                compactTabletHostSwitcher(
                    layout: layout,
                    tokens: tokens,
                    rootShowsConnectionProgress: rootShowsConnectionProgress
                )
                .padding(.leading, 10)
                .offset(y: WorkbenchChromeIconMetrics.compactHostSwitcherCenterOffset)
            }
        }
        // 原生 Tab 保留系统交互；iOS 18–25 的 Tab 栏材质必须挂在 TabView 内部的根视图上才生效
        // （见 compactTabRoot / settingsPage），避免工作区嵌套横向分页时系统把 Tab 栏保持透明（#1108）。
        .environment(\.workbenchBottomChromeClearance, bottomChromeClearance)
        .environment(\.workbenchHasCompactTabBar, true)
        .environment(\.workbenchHasBottomTabBar, hasSystemBottomTabBar)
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
        hasSystemBottomTabBar: Bool,
        usesTabletBottomTabBar: Bool
    ) -> some View {
        let usesIndependentStacks = WorkbenchPageLayout.usesIndependentCompactNavigationStacks(
            hasBottomTabBar: hasSystemBottomTabBar
        )
        if usesIndependentStacks || navigationState.compactSelectedTab.isGlobalSettings {
            // 设置页已有独立的类型化路径，选中设置时不再套工作台栈，
            // 避免两个 NavigationStack 同时管理标题、安全区和返回转场。
            compactTabs(
                layout: layout,
                tokens: tokens,
                bottomContentMargin: bottomContentMargin,
                usesIndependentStacks: usesIndependentStacks,
                usesTabletBottomTabBar: usesTabletBottomTabBar
            )
        } else {
            // iPad 的会话详情从外层栈推入，转场时覆盖整个标签容器。
            NavigationStack(
                path: compactPathBinding(
                    for: navigationState.compactSelectedTab,
                    layout: layout
                )
            ) {
                compactTabs(
                    layout: layout,
                    tokens: tokens,
                    bottomContentMargin: bottomContentMargin,
                    usesIndependentStacks: false,
                    usesTabletBottomTabBar: usesTabletBottomTabBar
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
    }

    func compactTabs(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        bottomContentMargin: CGFloat,
        usesIndependentStacks: Bool,
        usesTabletBottomTabBar: Bool
    ) -> some View {
        let selection = compactTabBinding(layout: layout)
        return TabView(selection: selection) {
            compactTabRoot(
                for: .sessions,
                usesIndependentStack: usesIndependentStacks,
                layout: layout,
                tokens: tokens
            ) {
                sessionList(layout: layout, bottomContentMargin: bottomContentMargin)
            }
            .hidesSystemWorkbenchTabBar(usesTabletBottomTabBar)
            .tabItem { compactTabItem(.sessions) }
            .tag(CompactWorkbenchTab.sessions)

            compactTabRoot(
                for: .workspaces,
                usesIndependentStack: usesIndependentStacks,
                layout: layout,
                tokens: tokens
            ) {
                workspaces(layout: layout, bottomContentMargin: bottomContentMargin)
            }
            .hidesSystemWorkbenchTabBar(usesTabletBottomTabBar)
            .tabItem { compactTabItem(.workspaces) }
            .tag(CompactWorkbenchTab.workspaces)

            settingsPage(tab: .devices, layout: layout)
                .compactTabBarChrome(tokens: tokens, reduceTransparency: reduceTransparency)
                .hidesSystemWorkbenchTabBar(usesTabletBottomTabBar)
                .tabItem { compactTabItem(.devices) }
                .tag(CompactWorkbenchTab.devices)

            settingsPage(tab: .me, layout: layout)
                .compactTabBarChrome(tokens: tokens, reduceTransparency: reduceTransparency)
                .hidesSystemWorkbenchTabBar(usesTabletBottomTabBar)
                .tabItem { compactTabItem(.me) }
                .tag(CompactWorkbenchTab.me)
        }
        // 旧版 iPadOS 在窗口进入 compact size class 后会恢复系统底栏，重建控制器以重置隐藏状态。
        .id(usesTabletBottomTabBar)
        // 系统顶栏隐藏后仍为设备切换菜单留出一行，避免盖住搜索和工作区胶囊。
        .safeAreaPadding(
            .top,
            usesTabletBottomTabBar && isBrowsingCompactRootList
                ? WorkbenchChromeIconMetrics.minimumHitTarget
                : 0
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if usesTabletBottomTabBar && isOnCompactTabRoot {
                CompactTabletTabBar(selection: selection, tint: tokens.accent)
                    .frame(maxWidth: 380)
                    .frame(height: WorkbenchPageLayout.compactTabBarVisualHeight)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
        }
        .phoneTabBarMinimization(
            enabled: layout.usesPhoneIntegratedBottomChrome,
            isBrowsingList: isBrowsingCompactRootList
        )
    }

    private var isBrowsingCompactRootList: Bool {
        switch navigationState.compactSelectedTab {
        case .sessions: return navigationState.compactSessionPath.isEmpty
        case .workspaces: return navigationState.compactWorkspacePath.isEmpty
        case .devices, .me: return false
        }
    }

    private var isOnCompactTabRoot: Bool {
        switch navigationState.compactSelectedTab {
        case .sessions, .workspaces: return isBrowsingCompactRootList
        case .devices: return settingsNavigation.devicePath.isEmpty
        case .me: return settingsNavigation.mePath.isEmpty
        }
    }

    func compactTabItem(_ tab: CompactWorkbenchTab) -> some View {
        Label { Text(tab.title) } icon: { tab.navigationIcon.navigationImage() }
            .accessibilityIdentifier(tab.accessibilityIdentifier)
    }

    func compactTabRoot<Content: View>(
        for tab: CompactWorkbenchTab,
        usesIndependentStack: Bool,
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Group {
            if usesIndependentStack {
                NavigationStack(path: compactPathBinding(for: tab, layout: layout)) {
                    content()
                        .compactTabBarChrome(tokens: tokens, reduceTransparency: reduceTransparency)
                        .navigationDestination(for: AppDestination.self) { destination in
                            compactDestination(
                                destination,
                                layout: layout,
                                tokens: tokens,
                                shouldHideTabBar: !layout.usesPhoneIntegratedBottomChrome
                            )
                        }
                }
            } else {
                content()
                    .compactTabBarChrome(tokens: tokens, reduceTransparency: reduceTransparency)
            }
        }
        // 没选中的 Tab 仍然留在内存里继续汇报。浮层只跟着当前这一页走，
        // 否则另一页的加载态会替看得见的这页把徽标按下去。
        .transformPreference(WorkbenchRootConnectionProgressKey.self) { showsProgress in
            if navigationState.compactSelectedTab != tab {
                showsProgress = false
            }
        }
    }

    /// TabView 上的自由浮层。命中区域保持 44pt，但磨砂圆按顶栏那档画成 40pt——
    /// 它和导航栏里的「···」「+」在同一条视线上，直径不一致会立刻被看出来。
    func compactTabletHostSwitcher(
        layout: WorkbenchLayout,
        tokens: ThemeTokens,
        rootShowsConnectionProgress: Bool
    ) -> some View {
        HostSwitcherMenu(
            presentation: .toolbar,
            // 当前根页面自己在讲"正在连接/正在加载"时让位，顶栏不再叠第二枚转圈；
            // 判据由页面报上来，与它自己那枚设备入口用的是同一个值。
            suppressesProgressBadge: rootShowsConnectionProgress,
            manageConnections: { openConnectionSettings(layout: layout) }
        )
        .simultaneousGesture(
            TapGesture().onEnded {
                // 设备入口移到 Shell 后仍需保持会话页原有的收键盘行为。
                dismissSessionSearchKeyboard()
            }
        )
        .frame(
            width: WorkbenchChromeIconMetrics.minimumHitTarget,
            height: WorkbenchChromeIconMetrics.minimumHitTarget
        )
        .contentShape(Circle())
        .workbenchToolbarChromeCircle(tokens: tokens)
    }

    func dismissSessionSearchKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

}

/// 独立 UIKit Tab 栏负责底部布局与选中反馈，页面和路由仍由 SwiftUI TabView 驱动。
struct CompactTabletTabBar: UIViewRepresentable {
    @Binding var selection: CompactWorkbenchTab
    let tint: Color

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeUIView(context: Context) -> UITabBar {
        let bar = UITabBar()
        bar.accessibilityIdentifier = "compactTabletTabBar"
        // 让底栏采用图标在上、标题在下的系统排版；页面仍保留 iPad 的实际 size class。
        bar.traitOverrides.horizontalSizeClass = .compact
        bar.itemPositioning = .fill
        bar.items = CompactWorkbenchTab.allCases.enumerated().map { index, tab in
            let image = UIImage(named: tab.navigationIcon.assetName)?.withRenderingMode(.alwaysTemplate)
            let item = UITabBarItem(title: tab.title, image: image, tag: index)
            item.accessibilityIdentifier = tab.accessibilityIdentifier
            return item
        }
        bar.delegate = context.coordinator
        return bar
    }

    func updateUIView(_ bar: UITabBar, context: Context) {
        context.coordinator.selection = $selection
        bar.tintColor = UIColor(tint)
        for (item, tab) in zip(bar.items ?? [], CompactWorkbenchTab.allCases) {
            if item.title != tab.title {
                item.title = tab.title
            }
            if tab == selection && bar.selectedItem !== item {
                bar.selectedItem = item
            }
        }
    }

    final class Coordinator: NSObject, UITabBarDelegate {
        var selection: Binding<CompactWorkbenchTab>

        init(selection: Binding<CompactWorkbenchTab>) {
            self.selection = selection
        }

        func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
            selection.wrappedValue = CompactWorkbenchTab.allCases[item.tag]
        }
    }
}

/// iPad 的顶部 Tab 栏由 UIKit 控制器管理，外层 NavigationStack 上的 SwiftUI toolbar 偏好
/// 无法隐藏它。只在用独立底栏的页面内找到对应控制器。
private struct CompactTabletTopBarHider: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.hideTopBar()
    }

    final class Controller: UIViewController {
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            hideTopBar()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            hideTopBar()
        }

        func hideTopBar() {
            guard let tabs = tabBarController, !tabs.isTabBarHidden else { return }
            tabs.setTabBarHidden(true, animated: false)
        }
    }
}

private extension View {
    func hidesSystemWorkbenchTabBar(_ hidesTabBar: Bool) -> some View {
        background {
            if hidesTabBar {
                CompactTabletTopBarHider()
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    func phoneTabBarMinimization(enabled: Bool, isBrowsingList: Bool) -> some View {
        if #available(iOS 26.0, *), enabled {
            tabBarMinimizeBehavior(isBrowsingList ? .onScrollDown : .never)
        } else {
            self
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

    /// 标识挂载在 TabView 里的会话详情是否正处于活跃 Tab 前景，用于在后台 Tab 阻断副作用。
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
                // 以软键盘实际占用的区域为准。外接键盘给输入框焦点时仍可切 Tab；后台 Tab 不响应键盘通知。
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
            content.toolbar(shouldHideTabBar ? .hidden : .automatic, for: .tabBar)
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
        settingsNavigation.devicePath = [.managedConnection]
    }

    func applyPendingRelaySetup(layout: WorkbenchLayout) {
        guard !settingsQRCodeScanner.isCoverPresented,
              let profileID = sessionStore.mimiRelaySetupProfileID else { return }
        sessionStore.mimiRelaySetupProfileID = nil
        guard profileID == sessionStore.appStore.activeConnectionProfileID else { return }
        openConnectionSettings(layout: layout)
        settingsNavigation.devicePath = [.managedConnection]
    }
}
