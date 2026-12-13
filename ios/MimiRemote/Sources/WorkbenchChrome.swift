import SwiftUI

enum AppDestination: Hashable {
    case sessions
    case workspaces
    case devices
    case me
    case session(SessionID)
    case subagent(parentID: SessionID, childID: SessionID)
}

/// SwiftUI 的 TabView / NavigationStack 会在自身更新事务里规范化 selection 和 path。
/// 紧凑导航先同步提交控件直接绑定的视觉状态，再按控件合并外部副作用；这样既不让
/// Tab/返回手势落后一帧，也能继续丢弃恢复、网络选择等已经过期的写入。
@MainActor
final class WorkbenchNavigationBindingScheduler {
    enum Lane: Hashable {
        case splitSelection
        case compactTab
        case compactSessionsPath
        case compactWorkspacesPath
    }

    private var revisions: [Lane: UInt] = [:]

    func schedule(
        on lane: Lane,
        action: @escaping @MainActor () -> Void
    ) {
        let revision = revisions[lane, default: 0] &+ 1
        revisions[lane] = revision
        DispatchQueue.main.async { [weak self] in
            guard let self, self.revisions[lane] == revision else {
                return
            }
            self.revisions[lane] = nil
            action()
        }
    }

    /// Binding setter 里的视觉状态属于系统当前交互事务，必须立即提交；只有可能发布到
    /// 其他 Store/Binding 的副作用才延后。返回值把本次视觉快照带到延后阶段做过期检查。
    @discardableResult
    func commit<Value>(
        on lane: Lane,
        visualUpdate: () -> Value,
        deferredSideEffect: @escaping @MainActor (Value) -> Void
    ) -> Value {
        let value = visualUpdate()
        schedule(on: lane) {
            deferredSideEffect(value)
        }
        return value
    }
}

enum CompactWorkbenchTab: String, Hashable, CaseIterable {
    case sessions
    case workspaces
    case devices
    case me

    var isGlobalSettings: Bool { self == .me || self == .devices }

    var destination: AppDestination {
        switch self {
        case .sessions: .sessions
        case .workspaces: .workspaces
        case .devices: .devices
        case .me: .me
        }
    }

    var title: String {
        switch self {
        case .sessions: return L10n.text("ui.session")
        case .workspaces: return L10n.text("ui.workspace")
        case .devices: return L10n.text("ui.devices")
        case .me: return L10n.text("ui.me")
        }
    }

    /// UI 测试按此定位底部 Tab；标题会随语言变化，标识不会。
    var accessibilityIdentifier: String {
        switch self {
        case .sessions: return "compactTab.sessions"
        case .workspaces: return "compactTab.workspaces"
        case .devices: return "compactTab.devices"
        case .me: return "compactTab.me"
        }
    }

    var navigationIcon: WorkbenchNavigationIcon {
        switch self {
        case .sessions: return .sessions
        case .workspaces: return .workspaces
        case .devices: return .devices
        case .me: return .me
        }
    }
}

enum WorkbenchNavigationEffect: Equatable {
    case returnToSessionList
    case selectSession(SessionID)
}

/// 先在副本中计算导航状态和副作用，再一起提交给 SwiftUI。
struct WorkbenchNavigationCommit {
    let state: WorkbenchNavigationState
    let effect: WorkbenchNavigationEffect?
}

enum WorkbenchNavigationEvent: Equatable {
    case open(AppDestination, source: WorkbenchRootPage?)
    case synchronize(WorkbenchRestorationRoute, preferredCompactTab: CompactWorkbenchTab? = nil)
    case selectionCommitted(SessionSelectionCommit)
    case compactPathChanged(tab: CompactWorkbenchTab, path: [AppDestination])
    case compactTabChanged(CompactWorkbenchTab)
    case sessionSelectionFinished(SessionID)
}

/// 导航事件是谁发起的。旋转、分屏或窗口缩放改变布局时，Shell 会程序化重放当前 Tab 与
/// selection：它和用户点击产生同样的事件，却不代表用户放弃了刚点开的通知，因此必须区分
/// 出来，不能用它撤销通知导航权。
enum WorkbenchNavigationOrigin: Equatable {
    case user
    case layoutSynchronization
}

/// 工作台导航的纯状态机。所有入口先在副本上归并，再一次性写回 SwiftUI，避免多个
/// `onChange` 在同一帧互相改写 selection、route 和 NavigationStack path。
///
/// iPhone 底部导航常驻（`usesPhoneIntegratedBottomChrome`）下的「全局单活会话」MVP 状态不变量：
/// 1. `compactSelectedTab` 独立表示当前可见 Tab，不再隐式等同于会话 `route`；
/// 2. 任意时刻最多只有一个紧凑导航栈（`compactSessionPath` 或 `compactWorkspacePath`）持有会话详情，
///    且栈内容只能是 `[]`、`[.session(id)]` 或 `[.session(id), .subagent(id, childID)]`；
/// 3. 切往工作区根页、设备或我的时保留单一会话路由和原栈，但 `visibleSessionID` 必须为 `nil`；
/// 4. 从工作区打开另一会话时留在工作区栈，并在同一次 reduce 中原子清空会话 Tab 的旧详情；
/// 5. 通知和深链（`reason == .notification`）统一切到会话 Tab，清空工作区详情并替换会话栈顶；
/// 6. App 重启通过 `preferredCompactTab` 恢复上次 Tab，保留后台会话栈而不抢走当前 Tab。
struct WorkbenchNavigationState: Equatable {
    private(set) var route: WorkbenchRestorationRoute
    private(set) var selection: AppDestination?
    private(set) var compactSessionPath: [AppDestination]
    private(set) var compactWorkspacePath: [AppDestination]
    private(set) var compactSelectedTab: CompactWorkbenchTab
    private(set) var pendingSessionSelectionID: SessionID?

    init(route: WorkbenchRestorationRoute = .sessions) {
        self.route = route
        selection = Self.destination(for: route)
        compactSessionPath = []
        compactWorkspacePath = []
        pendingSessionSelectionID = nil

        switch route {
        case .sessions:
            compactSelectedTab = .sessions
        case .workspaces:
            compactSelectedTab = .workspaces
        case .session(let id, let source):
            let destination = AppDestination.session(id)
            switch source {
            case .sessions:
                compactSelectedTab = .sessions
                compactSessionPath = [destination]
            case .workspaces:
                compactSelectedTab = .workspaces
                compactWorkspacePath = [destination]
            }
        }
    }

    /// selectedSessionID 可能在“我的”或列表页继续保留，不能据此判断会话是否真的可见。
    func visibleSessionID(usesCompactNavigation: Bool) -> SessionID? {
        if usesCompactNavigation, compactSelectedTab.isGlobalSettings {
            return nil
        }
        if usesCompactNavigation {
            let path = compactSelectedTab == .workspaces ? compactWorkspacePath : compactSessionPath
            if case .subagent(_, let childID) = path.last {
                return childID
            }
        }
        guard case .session(let sessionID) = selection else {
            return nil
        }
        return sessionID
    }

    /// 判断紧凑导航栈内挂载的某条会话详情当前是否真正处于活跃 Tab 的可见前景。
    /// iPhone 切 Tab 后旧详情会留在后台 Tab 内存里，视图层据此停止定时刷新、键盘监听与后台写入。
    func isSessionDetailActiveOnScreen(
        sessionID: SessionID?,
        usesCompactNavigation: Bool
    ) -> Bool {
        guard let sessionID else { return false }
        return visibleSessionID(usesCompactNavigation: usesCompactNavigation) == sessionID
    }

    /// 路由先于 SessionStore 选择提交时，详情只能显示稳定底板，不能短暂复用上一个会话。
    func canPresentSessionDetail(selectedSessionID: SessionID?) -> Bool {
        guard let detailSessionID = route.detailSessionID else {
            return true
        }
        return selectedSessionID == detailSessionID
    }

    /// 宽屏详情不是一次 push，系统不会自动提供返回工作区的按钮；紧凑布局由外层
    /// `NavigationStack` 管理 path，保留系统返回即可，避免顶栏出现两个返回控件。
    func showsWorkspaceBackButton(usesCompactNavigation: Bool) -> Bool {
        guard !usesCompactNavigation, case .session = selection else {
            return false
        }
        return route.rootPage == .workspaces
    }

    @discardableResult
    mutating func reduce(
        _ event: WorkbenchNavigationEvent,
        usesCompactNavigation: Bool,
        selectedSessionID: SessionID?,
        usesPhoneIntegratedBottomChrome: Bool = false
    ) -> WorkbenchNavigationEffect? {
        let effect = apply(
            event,
            usesCompactNavigation: usesCompactNavigation,
            selectedSessionID: selectedSessionID,
            usesPhoneIntegratedBottomChrome: usesPhoneIntegratedBottomChrome
        )
        alignCompactPathsWithRoute()
        return effect
    }

    private mutating func apply(
        _ event: WorkbenchNavigationEvent,
        usesCompactNavigation: Bool,
        selectedSessionID: SessionID?,
        usesPhoneIntegratedBottomChrome: Bool
    ) -> WorkbenchNavigationEffect? {
        switch event {
        case .open(let destination, let requestedSource):
            return open(
                destination,
                requestedSource: requestedSource,
                usesCompactNavigation: usesCompactNavigation,
                selectedSessionID: selectedSessionID
            )

        case .synchronize(let restoredRoute, let preferredCompactTab):
            let preservedGlobalTab = globalSettingsTab(usesCompactNavigation: usesCompactNavigation)
            let preservedPendingSessionID = restoredRoute.detailSessionID == pendingSessionSelectionID
                ? pendingSessionSelectionID
                : nil
            route = restoredRoute
            selection = Self.destination(for: restoredRoute)
            pendingSessionSelectionID = preservedPendingSessionID
            guard usesCompactNavigation else {
                if let preservedGlobalTab {
                    selection = preservedGlobalTab.destination
                }
                return nil
            }
            restoreCompactPath(for: restoredRoute)
            if let preservedGlobalTab {
                compactSelectedTab = preservedGlobalTab
                selection = preservedGlobalTab.destination
            } else if usesPhoneIntegratedBottomChrome, let preferredCompactTab {
                restorePreferredCompactTabOnLaunch(preferredCompactTab)
            }
            return nil

        case .selectionCommitted(let commit):
            let preservedTab = tabCoveringSession(
                usesCompactNavigation: usesCompactNavigation,
                usesPhoneIntegratedBottomChrome: usesPhoneIntegratedBottomChrome
            )
            let currentSessionID = route.detailSessionID
            pendingSessionSelectionID = nil
            switch commit.reason {
            case .invalidation:
                guard route.detailSessionID != nil else { return nil }
                if let preservedTab, !preservedTab.isGlobalSettings {
                    applyRoot(Self.rootPage(for: preservedTab))
                    return nil
                }
                applyRoot(route.rootPage)
                restoreCoveringTab(preservedTab, usesCompactNavigation: usesCompactNavigation)

            case .identityReplacement(let previousID):
                guard route.detailSessionID == previousID,
                      let sessionID = commit.sessionID else { return nil }
                applySession(
                    sessionID,
                    source: route.rootPage,
                    usesCompactNavigation: usesCompactNavigation,
                    replacesCompactPath: true
                )
                restoreCoveringTab(preservedTab, usesCompactNavigation: usesCompactNavigation)

            case .restoration:
                // Root 只允许仍与启动快照一致的恢复提交；这里再约束一次，
                // 防止恢复结果把用户后来进入的列表或其他详情重新覆盖。
                guard let sessionID = commit.sessionID,
                      route.detailSessionID == sessionID else { return nil }
                applySession(
                    sessionID,
                    source: route.rootPage,
                    usesCompactNavigation: usesCompactNavigation,
                    replacesCompactPath: true
                )
                restoreCoveringTab(preservedTab, usesCompactNavigation: usesCompactNavigation)

            case .notification:
                guard let sessionID = commit.sessionID else { return nil }
                applySession(
                    sessionID,
                    source: .sessions,
                    usesCompactNavigation: usesCompactNavigation,
                    replacesCompactPath: true
                )

            case .userOpen:
                guard let sessionID = commit.sessionID else { return nil }
                let source = route.detailSessionID == sessionID
                    ? route.rootPage
                    : (usesCompactNavigation ? activeRootPage : route.rootPage)
                applySession(
                    sessionID,
                    source: source,
                    usesCompactNavigation: usesCompactNavigation,
                    replacesCompactPath: false
                )
                if usesPhoneIntegratedBottomChrome, sessionID == currentSessionID {
                    restoreCoveringTab(preservedTab, usesCompactNavigation: usesCompactNavigation)
                }
            }
            return nil

        case .compactPathChanged(let tab, let path):
            guard !tab.isGlobalSettings else { return nil }
            compactSelectedTab = tab
            switch tab {
            case .sessions:
                compactSessionPath = path
            case .workspaces:
                compactWorkspacePath = path
            case .me, .devices:
                break
            }

            let destination = path.last ?? Self.rootDestination(for: tab)
            selection = destination
            switch destination {
            case .sessions:
                route = .sessions
                pendingSessionSelectionID = nil
            case .workspaces:
                route = .workspaces
                pendingSessionSelectionID = nil
            case .me, .devices:
                break
            case .session(let sessionID):
                route = .session(id: sessionID, source: Self.rootPage(for: tab))
            case .subagent(let parentID, _):
                selection = .session(parentID)
                route = .session(id: parentID, source: Self.rootPage(for: tab))
            }
            return effectForUserNavigation(to: destination, selectedSessionID: selectedSessionID)

        case .compactTabChanged(let tab):
            let previousTab = compactSelectedTab
            compactSelectedTab = tab
            guard !tab.isGlobalSettings else {
                // “我的”和“设备”是全局入口，切入时保留当前路由及其所在 Tab 的历史栈。
                selection = tab.destination
                return nil
            }
            let path = tab == .sessions ? compactSessionPath : compactWorkspacePath
            // iPhone 再次点击当前已选中的 Tab 时回到该 Tab 的列表根页。
            if usesPhoneIntegratedBottomChrome, tab == previousTab, !path.isEmpty {
                applyRoot(Self.rootPage(for: tab))
                return effectForUserNavigation(
                    to: Self.rootDestination(for: tab),
                    selectedSessionID: selectedSessionID
                )
            }
            // iPhone 可直接从详情切去另一个根页。保留单一会话路由和选择，
            // selection 单独表示屏幕现在显示的根页，通知也据此判断会话是否可见。
            if usesPhoneIntegratedBottomChrome, path.isEmpty, route.detailSessionID != nil {
                selection = Self.rootDestination(for: tab)
                return nil
            }
            let destination = path.last ?? Self.rootDestination(for: tab)
            selection = destination
            switch destination {
            case .sessions:
                route = .sessions
                pendingSessionSelectionID = nil
            case .workspaces:
                route = .workspaces
                pendingSessionSelectionID = nil
            case .me, .devices:
                break
            case .session(let sessionID):
                route = .session(id: sessionID, source: Self.rootPage(for: tab))
            case .subagent(let parentID, _):
                selection = .session(parentID)
                route = .session(id: parentID, source: Self.rootPage(for: tab))
            }
            return effectForUserNavigation(to: destination, selectedSessionID: selectedSessionID)

        case .sessionSelectionFinished(let sessionID):
            if pendingSessionSelectionID == sessionID {
                pendingSessionSelectionID = nil
            }
            return nil
        }
    }

    /// 紧凑栈始终是路由的投影。iPhone 切 Tab 可以保留会话路由，但最多只有一路详情。
    /// 打开另一条会话时清空旧宿主的栈，避免返回后打开早已离开的旧会话（#787）。
    /// 宽屏打开会话或替换乐观 ID 时
    /// 不改写紧凑栈，路由所在 Tab 的栈顶可能落后于路由；改成路由会话，转回紧凑布局时无论
    /// Shell 是否重放路由（停在“我的”“设备”时不重放），都打开同一个详情。紧凑布局不挂载
    /// 于宽屏，这里的改写在宽屏期间不可见。
    private mutating func alignCompactPathsWithRoute() {
        guard case .session(let sessionID, let source) = route else {
            compactSessionPath = []
            compactWorkspacePath = []
            return
        }
        switch source {
        case .sessions:
            compactSessionPath = Self.path(compactSessionPath, endingAt: sessionID)
            compactWorkspacePath = []
        case .workspaces:
            compactWorkspacePath = Self.path(compactWorkspacePath, endingAt: sessionID)
            compactSessionPath = []
        }
    }

    private func tabCoveringSession(
        usesCompactNavigation: Bool,
        usesPhoneIntegratedBottomChrome: Bool
    ) -> CompactWorkbenchTab? {
        if let settings = globalSettingsTab(usesCompactNavigation: usesCompactNavigation) {
            return settings
        }
        guard usesPhoneIntegratedBottomChrome, case .session(_, let source) = route else { return nil }
        return compactSelectedTab == (source == .sessions ? .sessions : .workspaces)
            ? nil : compactSelectedTab
    }

    /// 后台会话的恢复、失效或 ID 替换可以更新隐藏路由，不能抢走当前 Tab。
    private mutating func restoreCoveringTab(
        _ tab: CompactWorkbenchTab?,
        usesCompactNavigation: Bool
    ) {
        guard let tab else { return }
        selection = tab.destination
        compactSelectedTab = tab
    }

    private mutating func open(
        _ destination: AppDestination,
        requestedSource: WorkbenchRootPage?,
        usesCompactNavigation: Bool,
        selectedSessionID: SessionID?
    ) -> WorkbenchNavigationEffect? {
        switch destination {
        case .sessions:
            applyRoot(.sessions)
        case .workspaces:
            applyRoot(.workspaces)
        case .me, .devices:
            selection = destination
            compactSelectedTab = destination == .devices ? .devices : .me
            return nil
        case .session(let sessionID):
            applySession(
                sessionID,
                source: requestedSource ?? (usesCompactNavigation ? activeRootPage : route.rootPage),
                usesCompactNavigation: usesCompactNavigation,
                replacesCompactPath: false
            )
        case .subagent(let parentID, let childID):
            applySubagent(
                parentID: parentID,
                childID: childID,
                source: requestedSource ?? (usesCompactNavigation ? activeRootPage : route.rootPage),
                usesCompactNavigation: usesCompactNavigation
            )
        }
        return effectForUserNavigation(to: destination, selectedSessionID: selectedSessionID)
    }

    private mutating func applyRoot(_ page: WorkbenchRootPage) {
        pendingSessionSelectionID = nil
        switch page {
        case .sessions:
            route = .sessions
            selection = .sessions
            // 宽屏期间也要同步隐藏的紧凑 Tab。否则旋转后首帧会先显示旧 Tab，
            // 再由布局回调纠正，导致 iPad 顶栏第一次落到单独一行。
            compactSelectedTab = .sessions
            compactSessionPath = []
        case .workspaces:
            route = .workspaces
            selection = .workspaces
            compactSelectedTab = .workspaces
            compactWorkspacePath = []
        }
    }

    private mutating func applySession(
        _ sessionID: SessionID,
        source: WorkbenchRootPage,
        usesCompactNavigation: Bool,
        replacesCompactPath: Bool
    ) {
        let destination = AppDestination.session(sessionID)
        route = .session(id: sessionID, source: source)
        selection = destination
        guard usesCompactNavigation else { return }

        switch source {
        case .sessions:
            compactSelectedTab = .sessions
            compactSessionPath = replacesCompactPath
                ? [destination]
                : Self.sessionPath(afterOpening: destination, currentPath: compactSessionPath)
        case .workspaces:
            compactSelectedTab = .workspaces
            compactWorkspacePath = replacesCompactPath
                ? [destination]
                : Self.sessionPath(afterOpening: destination, currentPath: compactWorkspacePath)
        }
    }

    private mutating func restoreCompactPath(for restoredRoute: WorkbenchRestorationRoute) {
        switch restoredRoute {
        case .sessions:
            compactSelectedTab = .sessions
            compactSessionPath = []
        case .workspaces:
            compactSelectedTab = .workspaces
            compactWorkspacePath = []
        case .session(let sessionID, let source):
            applySession(
                sessionID,
                source: source,
                usesCompactNavigation: true,
                replacesCompactPath: true
            )
        }
    }

    /// iPhone 冷启动恢复上次停留的 Tab。若原会话路由属于另一 Tab，保留其栈但不抢走当前可见页。
    private mutating func restorePreferredCompactTabOnLaunch(_ tab: CompactWorkbenchTab) {
        if tab.isGlobalSettings {
            compactSelectedTab = tab
            selection = tab.destination
            return
        }
        guard compactSelectedTab != tab else { return }
        if route.detailSessionID != nil {
            compactSelectedTab = tab
            selection = Self.rootDestination(for: tab)
        } else {
            applyRoot(Self.rootPage(for: tab))
        }
    }

    private mutating func applySubagent(
        parentID: SessionID,
        childID: SessionID,
        source: WorkbenchRootPage,
        usesCompactNavigation: Bool
    ) {
        let parentDestination = AppDestination.session(parentID)
        let childDestination = AppDestination.subagent(parentID: parentID, childID: childID)
        route = .session(id: parentID, source: source)
        selection = parentDestination
        guard usesCompactNavigation else { return }

        let path = [parentDestination, childDestination]
        switch source {
        case .sessions:
            compactSelectedTab = .sessions
            compactSessionPath = path
        case .workspaces:
            compactSelectedTab = .workspaces
            compactWorkspacePath = path
        }
    }

    private mutating func effectForUserNavigation(
        to destination: AppDestination,
        selectedSessionID: SessionID?
    ) -> WorkbenchNavigationEffect? {
        switch destination {
        case .sessions, .workspaces:
            // 返回列表本身就是显式用户意图；即使当前 ID 已为空也要推进选择代次，
            // 让仍在等待的恢复、通知和创建任务立即失效。
            return .returnToSessionList
        case .me, .devices:
            return nil
        case .session(let sessionID):
            guard selectedSessionID != sessionID,
                  pendingSessionSelectionID != sessionID else { return nil }
            // selectSession 包含网络恢复，可能跨帧；记录在途 ID，阻止同一个 UI 事件链重复启动。
            pendingSessionSelectionID = sessionID
            return .selectSession(sessionID)
        case .subagent(let parentID, _):
            guard selectedSessionID != parentID,
                  pendingSessionSelectionID != parentID else { return nil }
            pendingSessionSelectionID = parentID
            return .selectSession(parentID)
        }
    }

    private var activeRootPage: WorkbenchRootPage {
        switch compactSelectedTab {
        case .sessions:
            return .sessions
        case .workspaces:
            return .workspaces
        case .me, .devices:
            return route.rootPage
        }
    }

    private func globalSettingsTab(usesCompactNavigation: Bool) -> CompactWorkbenchTab? {
        if usesCompactNavigation {
            return compactSelectedTab.isGlobalSettings ? compactSelectedTab : nil
        }
        switch selection {
        case .me: return .me
        case .devices: return .devices
        default: return nil
        }
    }

    private static func destination(for route: WorkbenchRestorationRoute) -> AppDestination {
        switch route {
        case .sessions:
            return .sessions
        case .workspaces:
            return .workspaces
        case .session(let id, _):
            return .session(id)
        }
    }

    private static func rootDestination(for tab: CompactWorkbenchTab) -> AppDestination {
        tab == .workspaces ? .workspaces : .sessions
    }

    private static func rootPage(for tab: CompactWorkbenchTab) -> WorkbenchRootPage {
        tab == .workspaces ? .workspaces : .sessions
    }

    private static func sessionPath(
        afterOpening destination: AppDestination,
        currentPath: [AppDestination]
    ) -> [AppDestination] {
        guard currentPath.last != destination else { return currentPath }

        var updatedPath = currentPath
        if let currentDestination = updatedPath.last,
           Self.isSessionDetailDestination(currentDestination) {
            // local:* 占位切到真实 ID 时替换当前详情，不能再 push 一层。
            updatedPath[updatedPath.index(before: updatedPath.endIndex)] = destination
        } else {
            updatedPath.append(destination)
        }
        return updatedPath
    }

    /// 栈顶详情已属于该会话且满足单会话不变量时原样保留（子 Agent 页属于它的父会话），否则规范化为单一会话栈。
    private static func path(
        _ path: [AppDestination],
        endingAt sessionID: SessionID
    ) -> [AppDestination] {
        if path == [.session(sessionID)] {
            return path
        }
        if path.count == 2,
           path[0] == .session(sessionID),
           case .subagent(sessionID, _) = path[1] {
            return path
        }
        return [.session(sessionID)]
    }

    private static func isSessionDetailDestination(_ destination: AppDestination) -> Bool {
        switch destination {
        case .session, .subagent:
            return true
        case .sessions, .workspaces, .me, .devices:
            return false
        }
    }
}

// 工作台通用导航外观与布局组件集中在此，保持各页面结构稳定。
extension View {
    func themedWorkbenchNavigationChrome(tokens: ThemeTokens, colorScheme: ColorScheme) -> some View {
        // 会话工作台嵌在 NavigationSplitView 里，系统导航栏默认会透出平台背景。
        // 这里统一让导航栏和状态栏区域吃工作台画布色，避免滚动边缘露出另一种色温。
        //
        // 但底色只在滚动到边缘时才该出现：强制 `.visible` 会钉死一条不透明实色条和一道发丝线，
        // 同时把顶栏按钮压成贴在实色上的图标。这里改为把主题色交给 scroll edge effect，
        // 让系统自己决定何时显形。
        toolbarBackground(tokens.workbenchCanvasBackground, for: .navigationBar)
            .toolbarColorScheme(colorScheme, for: .navigationBar)
    }

    /// iOS 26 的 Tab Bar 已经是自带玻璃的浮动胶囊，本身就会模糊身后的内容。此时再强制一层
    /// 可见的 toolbar 背景，等于把旧版整条实心栏重新画回浮动栏后方：顶层列表底部会出现一条
    /// 横贯全宽的明度断层，详情页隐藏 Tab Bar 后它还会继续留在 Composer 后方。
    /// 26 起交给系统绘制，页面背景一路连续到安全区底部；
    /// iOS 18–25 的 Tab Bar 本来就是整条栏，仍用更厚的材质遮住其后的列表文字。
    @ViewBuilder
    func compactTabBarChrome(tokens: ThemeTokens, reduceTransparency: Bool) -> some View {
        if #available(iOS 26.0, *) {
            self
        } else {
            toolbarBackground(
                reduceTransparency
                    ? AnyShapeStyle(tokens.elevatedSurface)
                    : AnyShapeStyle(WorkbenchMaterial.surface),
                for: .tabBar
            )
            .toolbarBackground(.visible, for: .tabBar)
        }
    }
}

extension ConnectionStatus {
    var isConnected: Bool {
        if case .connected = self {
            return true
        }
        return false
    }
}

struct WorkbenchLayout: Equatable {
    struct ColumnWidth: Equatable {
        let min: CGFloat
        let ideal: CGFloat
        let max: CGFloat
    }

    let containerWidth: CGFloat
    let projectColumn: ColumnWidth
    let inspectorColumn: ColumnWidth
    let titleMaxWidth: CGFloat
    let usesCompactNavigation: Bool
    let prefersDetailOnly: Bool
    let usesAttachedInspector: Bool
    let usesFloatingSidebarSurface: Bool
    let prefersSessionTableDensity: Bool
    let isPhone: Bool

    var usesSheetInspectorNavigation: Bool {
        !usesCompactNavigation && !usesAttachedInspector
    }

    var usesCompactPhoneNavigationTypography: Bool {
        usesCompactNavigation && isPhone
    }

    var usesPhoneIntegratedBottomChrome: Bool {
        usesCompactNavigation && isPhone
    }

    init(
        containerWidth: CGFloat,
        horizontalSizeClass: UserInterfaceSizeClass?,
        isPad: Bool,
        isPhone: Bool = false,
        keepsCompactNavigation: Bool? = nil
    ) {
        self.containerWidth = containerWidth
        self.isPhone = isPhone
        let usesCompactMetrics = horizontalSizeClass == .compact || containerWidth < 760
        // 768pt 的旧款 iPad mini 竖屏仍是 regular size class，但双栏会自动退成 detail-only。
        // 这类宽度也必须使用真正的 push 导航，否则系统不会提供返回按钮和左缘返回手势。
        // 按可用宽度切换，不按横竖屏切换；大屏 iPad 竖屏仍有空间保留侧栏。
        let needsCompactNavigation = keepsCompactNavigation ?? (
            isPhone || horizontalSizeClass == .compact
                || containerWidth < WorkbenchSidebarSurfaceMetrics.minimumContainerWidth
        )
        let isTightPadWidth = containerWidth < 980

        if usesCompactMetrics {
            projectColumn = ColumnWidth(min: 220, ideal: 260, max: 300)
            // 手机端维护动作已经收进单一菜单，标题可以获得接近 Claude 的两行阅读宽度。
            titleMaxWidth = max(160, min(230, containerWidth - 160))
        } else if isTightPadWidth {
            projectColumn = ColumnWidth(min: 240, ideal: 280, max: 320)
            titleMaxWidth = 240
        } else {
            projectColumn = ColumnWidth(min: 280, ideal: 330, max: 380)
            titleMaxWidth = 340
        }

        inspectorColumn = containerWidth < 1280
            ? ColumnWidth(min: 280, ideal: 300, max: 320)
            : ColumnWidth(min: 300, ideal: 340, max: 380)

        // 三栏只在真正宽的横向空间里附着；窄窗口改用 sheet，保住会话阅读/输入区域。
        usesAttachedInspector = !needsCompactNavigation && horizontalSizeClass != .compact && containerWidth >= 1180
        usesCompactNavigation = needsCompactNavigation
        prefersDetailOnly = needsCompactNavigation
        // 只在 iPad 的真实双栏宽度启用浮动表面。设备类型与实际容器宽度共同判定，
        // 避免 iPhone 横屏、Stage Manager 紧凑窗口和 Mac Catalyst 被外观误伤。
        usesFloatingSidebarSurface = isPad && !needsCompactNavigation
        // 会话行只按可用宽度选密度，不按设备类型。阈值必须复用 SessionIndexRowDensity 持有的
        // 那一个：这里只是会话页测量到自身宽度之前的种子值，和工作区各写一个字面量时，
        // 同一台设备会先按一档渲染再翻成另一档。
        prefersSessionTableDensity = containerWidth >= SessionIndexRowDensity.tableWidthThreshold
    }
}

enum WorkbenchSidebarSurfaceMetrics {
    static let minimumContainerWidth: CGFloat = 860
    // 与原 NavigationSplitView 的 ideal width 保持一致，避免切换为浮层后顶部信息再次拥挤。
    static let overlayWidth: CGFloat = 300
    static let outerInset: CGFloat = 12
    static let cornerRadius: CGFloat = 18
    // 展开态只从面板右缘的窄条接管横向拖动；关闭态只捕获屏幕最左侧窄边缘。
    // 展开态窄条横跨面板外的 12pt 间隙和面板内 8pt 的行外边距，不压任何行内容，
    // 列表因此不必在右侧再预留一条空白，行左右内边距对称（#993）。
    static let openDragStripPanelOverlap: CGFloat = 8
    static let openDragStripWidth: CGFloat = outerInset + openDragStripPanelOverlap
    static let openDragStripVerticalInset: CGFloat = 72
    static let closedEdgeDragWidth: CGFloat = 22
    static let closedEdgeDragVerticalInset: CGFloat = 72
}

/// iPad 工作台的图标型操作统一使用同一套光学尺寸；系统工具栏或 ButtonStyle 负责材质与按压反馈。
enum WorkbenchChromeIconMetrics {
    static let symbolSize: CGFloat = 15
    static let symbolFrame: CGFloat = 18
    static let minimumHitTarget: CGFloat = 44
    /// 顶栏磨砂圆的视觉直径。取 40 而不是 44，是因为这正是系统给自己的工具栏圆
    /// 分配的尺寸——实测把 label 硬设成 44pt，系统会压回 40pt。
    static let toolbarCircleDiameter: CGFloat = 40
}

struct WorkbenchChromeIcon: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: WorkbenchChromeIconMetrics.symbolSize, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .frame(
                width: WorkbenchChromeIconMetrics.symbolFrame,
                height: WorkbenchChromeIconMetrics.symbolFrame
            )
    }
}

/// 全 App 唯一的材质档位。
///
/// 任何需要“看得出后面有东西在动、但读不出内容”的表面都用这一档。过去按控件重要性
/// 在 `.ultraThin` / `.thin` / `.regular` / `.ultraThick` 之间挑，结果是一屏能同时看到
/// 三四种模糊浓度——顶栏按钮、Composer、路径条各是一档，体感上互相打架。
///
/// 需要更强遮蔽的表面靠在材质上叠一层主题色 tint 解决，**不要换一档材质**：加 tint 是
/// 在同一层模糊结果上着色，换档位则是换一种质感。也不要给 Material 本身加 opacity，
/// 那会把已经合成的模糊重新混回清晰背景。
enum WorkbenchMaterial {
    /// 扁平磨砂：只有模糊和一层薄色，没有 Liquid Glass 的高光边缘与折射。
    static let surface: Material = .regularMaterial
}

/// 顶栏按钮、工作区项目胶囊、侧栏入口与悬浮按钮共用的统一玻璃材质。
/// iOS 26+ 使用原生 Liquid Glass；旧系统回退 `.ultraThinMaterial`；
/// Reduce Transparency / 增强对比度下退成等价实色，尺寸和圆角都不变。
struct WorkbenchChromeMaterial<ChromeShape: InsettableShape>: View {
    let shape: ChromeShape
    let tokens: ThemeTokens
    /// 0 是普通玻璃，1 是完整选中提亮；中间值服务手势驱动的连续状态过渡。
    var tintLevel: Double = 0
    var interactive: Bool = false

    var body: some View {
        Color.clear
            .workbenchGlassSurface(
                shape: shape,
                tokens: tokens,
                tintLevel: tintLevel,
                interactive: interactive
            )
    }
}

extension WorkbenchChromeMaterial {
    /// 玻璃与实色回退表面上的选中提亮。分段胶囊里的选中项只画这一层，不再叠第二层玻璃。
    static func selectionTint(
        tokens: ThemeTokens,
        reduceTransparency: Bool,
        level: Double = 1
    ) -> Color {
        tokens.primaryText.opacity(
            (reduceTransparency ? 0.14 : 0.10) * min(max(level, 0), 1)
        )
    }
}

/// 顶栏图标控件的统一入口。
///
/// 显式隐藏 `ToolbarItem` 自带的共享背景，改由统一玻璃材质 `workbenchToolbarChromeCircle`
/// 独立绘制圆形表面，避免相邻按钮被系统粘成一整条胶囊或叠加双层背景。
///
/// 需要在 `ToolbarItem` 上再挂 `matchedTransitionSource` 的调用方无法复用这个包装，
/// 请在自己的 `#available(iOS 26.0, *)` 分支里同时补上 `sharedBackgroundVisibility(.hidden)`。
@ToolbarContentBuilder
func workbenchChromeToolbarItem<Content: View>(
    placement: ToolbarItemPlacement,
    @ViewBuilder content: () -> Content
) -> some ToolbarContent {
    let chrome = content()
    if #available(iOS 26.0, *) {
        ToolbarItem(placement: placement) { chrome }
            .sharedBackgroundVisibility(.hidden)
    } else {
        ToolbarItem(placement: placement) { chrome }
    }
}

extension View {
    /// 顶栏（`ToolbarItem`）专用：玻璃圆**只作为背景绘制，不参与布局**。
    ///
    /// 不能在这里用 `workbenchChromeCircle`。给 ToolbarItem 的 label 硬设 44pt frame
    /// 会和导航栏的高度协商打架：系统会把它压回 40pt，而这次压缩会让详情列算错安全区。
    /// 背景不影响父视图尺寸，所以这里画多大都不会动导航栏度量；命中区域仍由系统提供。
    func workbenchToolbarChromeCircle(tokens: ThemeTokens) -> some View {
        background {
            WorkbenchChromeMaterial(shape: Circle(), tokens: tokens, interactive: true)
                .frame(
                    width: WorkbenchChromeIconMetrics.toolbarCircleDiameter,
                    height: WorkbenchChromeIconMetrics.toolbarCircleDiameter
                )
        }
    }

    /// 独立圆形图标按钮统一成 44pt 交互式透明玻璃圆。放进 `ToolbarItem` 时不要直接用这个，
    /// 走 `workbenchChromeToolbarItem` + `workbenchToolbarChromeCircle`。
    func workbenchChromeCircle(tokens: ThemeTokens) -> some View {
        frame(
            width: WorkbenchChromeIconMetrics.minimumHitTarget,
            height: WorkbenchChromeIconMetrics.minimumHitTarget
        )
        .contentShape(Circle())
        .workbenchGlassSurface(shape: Circle(), tokens: tokens, interactive: true)
    }

    /// 会话滚动边缘统一使用柔和渐隐：顶部正文进入导航控制层、底部正文经过 Composer
    /// 后方时都由系统提供渐进式虚化，不会像 `hard` 那样切出横贯全宽的边界线。
    /// iOS 26 之前没有该效果，保持原样。
    ///
    /// `deepensTopEdge` 在系统虚化之上再叠一层加深，只给没有侧栏的紧凑导航用：宽屏详情列
    /// 顶部一旦被这层玻璃提亮，就会比相邻侧栏亮一档，界线正好压在分栏缝上。
    @ViewBuilder
    func workbenchSoftConversationScrollEdges(
        allowsTopUnderlap: Bool,
        deepensTopEdge: Bool = false,
        hidesBottomEdge: Bool = false
    ) -> some View {
        if #available(iOS 26.0, *) {
            // List 本来就绘制到导航栏后方，安全区只决定“静止时第一行落在哪里”。
            // 这里不能再 ignoresSafeArea(.top)：那会把顶部内边距整个抹掉，静止状态的
            // 首行内容直接顶进导航控制层，加载态的 ProgressView 会和标题副标题叠字。
            // 需要的虚化由 scrollEdgeEffectStyle 在内容真正上滚重叠时提供。
            // 宽档玻璃输入卡自己虚化盖住的正文，底部不能再留全宽 soft edge，
            // 否则卡片采到的是雾带，看起来像实色底板。两条修饰必须链在同一个列表上。
            if allowsTopUnderlap {
                if deepensTopEdge {
                    if hidesBottomEdge {
                        scrollEdgeEffectStyle(.soft, for: .top)
                            .scrollEdgeEffectHidden(true, for: .bottom)
                            .modifier(WorkbenchTopScrollEdgeBoostModifier())
                    } else {
                        scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
                            .modifier(WorkbenchTopScrollEdgeBoostModifier())
                    }
                } else if hidesBottomEdge {
                    scrollEdgeEffectStyle(.soft, for: .top)
                        .scrollEdgeEffectHidden(true, for: .bottom)
                } else {
                    scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
                }
            } else if hidesBottomEdge {
                scrollEdgeEffectHidden(true, for: .bottom)
            } else {
                scrollEdgeEffectStyle(.soft, for: .bottom)
            }
        } else {
            self
        }
    }

    /// 浮动 Tab 栏自己就是一块玻璃，只该虚化它自己盖住的那一块。再叠一层 bottom
    /// scroll edge effect，铺出来的是一条横贯全宽的雾带：胶囊两侧和上方被糊住，
    /// 胶囊里反而因为静止时内容够不到而是一片实色——正好和「只有 Tab 区域是玻璃」相反。
    /// 这里显式关掉，让内容一路清晰地滑到胶囊旁边，只有经过胶囊时被它自己的玻璃虚化。
    @ViewBuilder
    func workbenchClearBottomScrollEdge() -> some View {
        if #available(iOS 26.0, *) {
            scrollEdgeEffectHidden(true, for: .bottom)
        } else {
            self
        }
    }
}

/// 把 iPad 浮动侧栏的纯视觉层级集中在 Chrome 层，业务 Shell 只负责提供内容和路由。
struct WorkbenchSidebarContainer<
    Content: View,
    FloatingHeader: View,
    ToolbarHeader: View
>: View {
    let tokens: ThemeTokens
    let usesFloatingSurface: Bool
    private let content: Content
    private let floatingHeader: FloatingHeader
    private let toolbarHeader: ToolbarHeader

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    init(
        tokens: ThemeTokens,
        usesFloatingSurface: Bool,
        @ViewBuilder content: () -> Content,
        @ViewBuilder floatingHeader: () -> FloatingHeader,
        @ViewBuilder toolbarHeader: () -> ToolbarHeader
    ) {
        self.tokens = tokens
        self.usesFloatingSurface = usesFloatingSurface
        self.content = content()
        self.floatingHeader = floatingHeader()
        self.toolbarHeader = toolbarHeader()
    }

    @ViewBuilder
    var body: some View {
        if usesFloatingSurface {
            // 顶部设备入口与列表上下排开，不能用 safeAreaInset 让列表滚进它后方：那块区域没有底色、
            // 也没有滚动边缘处理，滚到底后分组标题和行会与「当前电脑」、用量圆环叠字（#754）。
            // 列表视口从标题区下沿开始，静止时首行位置不变；上滚后由列表上沿的渐隐收边。
            VStack(spacing: 0) {
                floatingHeader
                content
                    .workbenchSidebarTopScrollEdgeFade(color: tokens.sidebarSurfaceBackground)
            }
            .background(floatingSurfaceBackground)
            .clipShape(sidebarShape)
            .overlay {
                // 普通对比度依靠内容表面与工作区底色表达层级，避免描边或模糊阴影制造第三层颜色。
                // Increased Contrast 仍保留明确边界，不能只依赖轻微色差。
                if colorSchemeContrast == .increased {
                    sidebarShape.stroke(tokens.border, lineWidth: 1)
                }
            }
            .padding(WorkbenchSidebarSurfaceMetrics.outerInset)
            // 浮层外围保持透明，直接透出同一块工作区背景；不能再绘制独立 sidebar column 底板。
            .toolbar(.hidden, for: .navigationBar)
        } else {
            content
                .background(tokens.sidebarBackground.ignoresSafeArea())
                .toolbar {
                    if #available(iOS 26.0, *) {
                        ToolbarItem(placement: .topBarLeading) {
                            toolbarHeader
                        }
                        // 品牌标题不是独立按钮；隐藏 iPadOS 26 自动添加的共享玻璃底板。
                        .sharedBackgroundVisibility(.hidden)
                    } else {
                        // iOS 18–25 没有系统共享玻璃底板，保留普通 ToolbarItem 即可。
                        ToolbarItem(placement: .topBarLeading) {
                            toolbarHeader
                        }
                    }
                }
        }
    }

    private var sidebarShape: RoundedRectangle {
        RoundedRectangle(
            cornerRadius: WorkbenchSidebarSurfaceMetrics.cornerRadius,
            style: .continuous
        )
    }

    private var floatingSurfaceBackground: some View {
        // 大型导航面与普通项目卡复用同一实色；局部控件一律走扁平磨砂，不引入第二种材质。
        Rectangle()
            .fill(tokens.sidebarSurfaceBackground)
    }
}

/// 真正浮层没有 NavigationSplitView 自动提供的“显示边栏”按钮，这里用磨砂圆与 SF Symbol 补回入口。
struct WorkbenchFloatingSidebarRevealButton: View {
    let tokens: ThemeTokens
    let action: () -> Void

    var body: some View {
        WorkbenchFloatingSidebarToggleButton(tokens: tokens, action: action)
            .accessibilityLabel(L10n.text("ui.show_sidebar"))
            .accessibilityIdentifier("sidebar.show")
    }
}

/// 浮动表面隐藏系统侧栏导航栏后，补回同等可达的 44pt 收起入口。
struct WorkbenchFloatingSidebarHeader<Brand: View>: View {
    let tokens: ThemeTokens
    let onCollapse: () -> Void
    private let brand: Brand

    init(
        tokens: ThemeTokens,
        onCollapse: @escaping () -> Void,
        @ViewBuilder brand: () -> Brand
    ) {
        self.tokens = tokens
        self.onCollapse = onCollapse
        self.brand = brand()
    }

    var body: some View {
        HStack(spacing: 4) {
            brand
                .avoidingWindowControls()
                .frame(maxWidth: .infinity, alignment: .leading)

            // 收起与展开共用同一个磨砂按钮，保证触摸、指针和按压反馈完全一致。
            WorkbenchFloatingSidebarToggleButton(tokens: tokens, action: onCollapse)
                .accessibilityLabel(L10n.text("ui.collapse_conversation_list"))
        }
        .padding(.leading, 10)
        .padding(.trailing, 8)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }
}

extension View {
    /// iPadOS 26 窗口模式下，窗口左上角有系统的红黄绿按钮。隐藏导航栏后自己画的顶部控件
    /// 不会被系统自动让开，浮动侧栏的设备入口曾被那组按钮整个压住（#562）。
    /// 这里按容器圆角区域横向让位；全屏、iPhone 与 iOS 26 之前的系统上位移为零。
    @ViewBuilder
    func avoidingWindowControls() -> some View {
        if #available(iOS 26.0, *) {
            containerCornerOffset(.leading, sizeToFit: true)
        } else {
            self
        }
    }
}

/// 结构切换与其它 chrome 共用同一档扁平磨砂，不走 Liquid Glass：侧栏浮层背景本身是
/// 实色，玻璃后面没有内容可折射，只会渲染成一枚发亮的高光圆，和旁边工作区胶囊的磨砂
/// 对不上。Reduce Transparency 由 `WorkbenchChromeMaterial` 内部退成等尺寸实色。
private struct WorkbenchFloatingSidebarToggleButton: View {
    let tokens: ThemeTokens
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            WorkbenchChromeIcon(systemName: "sidebar.left")
                .workbenchChromeCircle(tokens: tokens)
        }
        .buttonStyle(.plain)
        .foregroundStyle(tokens.primaryText)
        // 与触控、指针和 VoiceOver 共用同一个 action，不新增第二套 visibility 状态。
        .keyboardShortcut("s", modifiers: [.control, .command])
    }
}

extension View {
    /// 主操作是唯一允许脱离磨砂的 chrome：它靠实心主题色表达“这一屏的下一步”，
    /// 而不是靠材质厚度。全系统统一使用系统强调按钮，不再在 iOS 26 上换成
    /// `glassProminent`——那会让同一个按钮在新旧系统上分别是玻璃和实色两种质感。
    func workbenchProminentActionStyle() -> some View {
        buttonStyle(.borderedProminent)
    }
}

extension View {
    func sessionInspectorPresentation(
        isPresented: Binding<Bool>,
        layout: WorkbenchLayout,
        transitionContext: InspectorPresentationContext?,
        presentationNamespace: Namespace.ID,
        relatedSubagent: Binding<SessionContextSubagent?>,
        parentSessionID: Binding<SessionID?>,
        onOpenSubagent: @escaping (SessionContextSubagent) -> Void,
        onCloseRelatedSubagent: @escaping () -> Void,
        onRequestDismiss: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) -> some View {
        modifier(
            SessionInspectorPresentation(
                isPresented: isPresented,
                layout: layout,
                transitionContext: transitionContext,
                presentationNamespace: presentationNamespace,
                relatedSubagent: relatedSubagent,
                parentSessionID: parentSessionID,
                onOpenSubagent: onOpenSubagent,
                onCloseRelatedSubagent: onCloseRelatedSubagent,
                onRequestDismiss: onRequestDismiss,
                onDismiss: onDismiss
            )
        )
    }
}

struct SessionInspectorPresentation: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Binding var isPresented: Bool
    let layout: WorkbenchLayout
    let transitionContext: InspectorPresentationContext?
    let presentationNamespace: Namespace.ID
    @Binding var relatedSubagent: SessionContextSubagent?
    @Binding var parentSessionID: SessionID?
    let onOpenSubagent: (SessionContextSubagent) -> Void
    let onCloseRelatedSubagent: () -> Void
    let onRequestDismiss: () -> Void
    let onDismiss: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if layout.usesAttachedInspector {
            content.inspector(isPresented: $isPresented) {
                Group {
                    if let relatedSubagent, let parentSessionID {
                        RelatedSessionConversationView(
                            relation: relatedSubagent,
                            parentSessionID: parentSessionID,
                            showsCloseButton: true,
                            onClose: onCloseRelatedSubagent
                        )
                    } else {
                        SessionInspectorView()
                    }
                }
                .inspectorColumnWidth(
                    min: layout.inspectorColumn.min,
                    ideal: layout.inspectorColumn.ideal,
                    max: layout.inspectorColumn.max
                )
                .environment(
                    \.openSubagentSession,
                    OpenSubagentSessionAction(handler: onOpenSubagent)
                )
            }
        } else {
            content.sheet(isPresented: $isPresented, onDismiss: onDismiss) {
                transitionedInspectorSheet
            }
        }
    }

    @ViewBuilder
    private var transitionedInspectorSheet: some View {
        // Context 在打开前锁定；展示期间不重新读取布局或 Reduce Motion 来切换 View 结构。
        switch transitionContext?.transition ?? .systemSheet {
        case .systemSheet:
            inspectorSheet
        case .zoom(let sourceID):
            inspectorSheet.navigationTransition(
                .zoom(sourceID: sourceID, in: presentationNamespace)
            )
        }
    }

    private var inspectorSheet: some View {
        NavigationStack {
            SessionInspectorView()
                .environment(
                    \.openSubagentSession,
                    OpenSubagentSessionAction(handler: onOpenSubagent)
                )
                .navigationDestination(
                    isPresented: Binding(
                        get: {
                            layout.usesSheetInspectorNavigation
                                && relatedSubagent != nil
                                && parentSessionID != nil
                        },
                        set: { presented in
                            if !presented, layout.usesSheetInspectorNavigation {
                                onCloseRelatedSubagent()
                            }
                        }
                    )
                ) {
                    if let relatedSubagent, let parentSessionID {
                        RelatedSessionConversationView(
                            relation: relatedSubagent,
                            parentSessionID: parentSessionID,
                            showsCloseButton: false,
                            onClose: {}
                        )
                    }
                }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(L10n.text("ui.complete")) {
                    onRequestDismiss()
                    isPresented = false
                }
            }
        }
        .interactiveDismissDisabled(
            layout.usesSheetInspectorNavigation && relatedSubagent != nil
        )
        .presentationDetents(horizontalSizeClass == .compact ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// 子 Agent 始终保留父会话为主选择，并使用独立订阅读取真实 Thread。
/// iPad 将它放入附着检查器列；iPhone 由外层 NavigationStack 原生 push。
struct RelatedSessionConversationView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    let relation: SessionContextSubagent
    let parentSessionID: SessionID
    let showsCloseButton: Bool
    var shouldHideTabBar = false
    let onClose: () -> Void

    var body: some View {
        RelatedSessionContent(
            contextStore: sessionStore.contextStore, initial: relation, parentSessionID: parentSessionID,
            showsCloseButton: showsCloseButton, shouldHideTabBar: shouldHideTabBar, onClose: onClose
        )
        .id(relation.id)
    }
}

private struct RelatedSessionContent: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject var contextStore: SessionContextStore
    let initial: SessionContextSubagent
    let parentSessionID: SessionID
    let showsCloseButton: Bool
    let shouldHideTabBar: Bool
    let onClose: () -> Void

    private var relation: SessionContextSubagent {
        if let current = contextStore.context(for: parentSessionID)?.subagents.first(where: { $0.id == initial.id }) {
            return current
        }
        guard initial.harnessMember else { return initial }
        return SessionContextSubagent(id: "", status: "unavailable", canAcceptDirectInput: false)
    }

    @State private var attempt = 0
    @State private var isLoading = true
    @State private var didFailToLoad = false
    @State private var measuredContentWidth: CGFloat?

    private var showsMemberDetails: Bool {
        sessionStore.usesLocalMemberDetails(relation, parent: parentSessionID)
    }

    private var childSession: AgentSession? {
        guard !showsMemberDetails, !isLoading, !didFailToLoad else { return nil }
        return sessionStore.sessionsByID[relation.id]
    }

    private var title: String {
        let nickname = relation.nickname?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let nickname, !nickname.isEmpty {
            return nickname
        }
        let childTitle = childSession?.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let childTitle, !childTitle.isEmpty {
            return childTitle
        }
        return relation.displayName
    }

    private var isReadOnly: Bool {
        childSession?.allowsDirectInput != true || relation.canAcceptDirectInput != true
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        GeometryReader { proxy in
            let width = measuredContentWidth ?? proxy.size.width
            let layout = ConversationLayout(
                containerWidth: width,
                horizontalSizeClass: horizontalSizeClass,
                safeAreaInsets: proxy.safeAreaInsets
            )

            VStack(spacing: 0) {
                relatedHeader(tokens: tokens)
                Divider()
                    .overlay(tokens.border.opacity(0.72))

                ZStack {
                    if isLoading {
                        LoadingStateView(message: L10n.text("ui.loading"))
                    } else if didFailToLoad || sessionStore.selectedSessionID != parentSessionID {
                        ContentUnavailableView {
                            Label(L10n.text("ui.sub_agent"), systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(L10n.text("ui.sub_agent_unavailable"))
                        } actions: {
                            Button(L10n.text("ui.retry")) { attempt += 1 }
                        }
                    } else if showsMemberDetails {
                        SwarmMemberDetails(member: relation)
                    } else {
                        ConversationTimelineView(layout: layout, sessionID: relation.id)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.width
            } action: { newWidth in
                guard newWidth > 0, measuredContentWidth != newWidth else { return }
                measuredContentWidth = newWidth
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                relatedFooter(tokens: tokens)
            }
            .background(tokens.background.ignoresSafeArea())
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(shouldHideTabBar ? .hidden : .automatic, for: .tabBar)
        .accessibilityIdentifier("subagent.conversation.\(relation.id)")
        .task(id: "\(attempt)-\(showsMemberDetails)") {
            isLoading = true
            didFailToLoad = false
            if showsMemberDetails {
                isLoading = false
                return
            }
            let loaded = await sessionStore.prepareRelatedSession(
                relation,
                parentSessionID: parentSessionID
            )
            guard !Task.isCancelled else { return }
            didFailToLoad = loaded == nil
            isLoading = false
        }
        .onDisappear {
            sessionStore.stopRelatedSessionObservation(sessionID: relation.id)
        }
    }

    private func relatedHeader(tokens: ThemeTokens) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: statusSymbolName)
                        .foregroundStyle(statusColor(tokens: tokens))
                    Text(title)
                        .font(themeStore.uiFont(.subheadline, weight: .semibold))
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(2)
                }

                HStack(spacing: 6) {
                    if let role = relation.role, !role.isEmpty {
                        Text(role)
                    }
                    Text(statusText)
                    if isReadOnly {
                        Label(L10n.text("ui.read_only"), systemImage: "lock.fill")
                    }
                }
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.secondaryText)
                .lineLimit(2)

                Text(L10n.text("ui.sub_agent_managed_by_parent"))
                    .font(themeStore.uiFont(.caption2))
                    .foregroundStyle(tokens.tertiaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsCloseButton {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        // .frame 只排布局，命中区仍取自 label 真正绘制的字形；
                        // 这里没有任何按钮样式画背景，只能显式声明交互形状。
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L10n.text("ui.close"))
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, showsCloseButton ? 4 : 14)
        .padding(.vertical, 10)
    }

    private func relatedFooter(tokens: ThemeTokens) -> some View {
        VStack(spacing: 0) {
            if !isLoading && !didFailToLoad {
                SubagentApprovalCards(parent: parentSessionID, child: relation.id, contextStore: contextStore)
                    .padding(.horizontal, 12)
            }

            Label(
                isReadOnly
                    ? L10n.text("ui.sub_agent_managed_read_only")
                    : L10n.text("ui.sub_agent_managed_by_parent"),
                systemImage: isReadOnly ? "lock.fill" : "person.2.fill"
            )
            .font(themeStore.uiFont(.caption, weight: .medium))
            .foregroundStyle(tokens.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 12)
        }
        .background(WorkbenchMaterial.surface)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(tokens.border.opacity(0.72))
                .frame(height: 0.5)
        }
        .accessibilityElement(children: .contain)
    }

    private var productStatus: SubagentProductStatus {
        SubagentStatusPresentation.productStatus(for: relation, session: childSession)
    }

    private var statusText: String {
        productStatus.localizedText
    }

    private var statusSymbolName: String {
        productStatus.symbolName
    }

    private func statusColor(tokens: ThemeTokens) -> Color {
        productStatus.color(tokens: tokens)
    }
}

enum WorkbenchPageLayout {
    static let maxContentWidth: CGFloat = 820
    static let regularPadding: CGFloat = 24
    static let compactPadding: CGFloat = 20
    static let contentPanelCornerRadius: CGFloat = 22
    // iOS 26 的浮动 Tab Bar 没有公开可读取的实时高度。这里统一维护其视觉高度，
    // 再叠加设备 safe area 与 20pt 呼吸区，避免三个顶层页面各自猜一套底部留白。
    static let compactTabBarVisualHeight: CGFloat = 64

    static let compactTabBarBreathingRoom: CGFloat = 20
    static let compactTabBarMinimumSafeArea: CGFloat = 20
    static let defaultCompactBottomSafeAreaInset: CGFloat = 34

    /// 标签行最多借用 10pt 底部安全区。较大的底部遮挡（例如停靠键盘）仍完整避让。
    static func compactTabletTabBarDrop(bottomSafeAreaInset: CGFloat) -> CGFloat {
        guard bottomSafeAreaInset <= compactTabBarVisualHeight else { return 0 }
        return min(10, max(0, bottomSafeAreaInset - 10))
    }

    static var defaultCompactBottomChromeClearance: CGFloat {
        compactBottomChromeClearance(
            bottomSafeAreaInset: defaultCompactBottomSafeAreaInset
        )
    }
    static func compactBottomChromeClearance(bottomSafeAreaInset: CGFloat) -> CGFloat {
        compactTabBarVisualHeight
            + max(compactTabBarMinimumSafeArea, bottomSafeAreaInset)
            + compactTabBarBreathingRoom
    }

    // TabView 自带的标签栏位置。独立 iPad 底栏由工作台通过安全区留位。
    static func hasBottomTabBar(
        isPhone: Bool,
        isHorizontallyCompact: Bool,
        isIOS26OrLater: Bool
    ) -> Bool {
        isPhone || (isHorizontallyCompact && !isIOS26OrLater)
    }

    static func usesIndependentCompactNavigationStacks(hasBottomTabBar: Bool) -> Bool {
        // 底部 Tab 由每个 Tab 自己持有导航栈，根页 toolbar 才有明确宿主；顶部 Tab
        // 则共用外层栈，让详情覆盖整个 TabView，避免进入与返回时改变顶部布局基准。
        hasBottomTabBar
    }

}

/// 会话详情导航层的材质策略。紧凑与宽屏只在降级路径上不同，iOS 26 的正常透明度
/// 路径共用同一条渐变底衬 + soft scroll edge 语义，让 iPhone、iPad 竖屏和 iPad 横屏
/// 得到同等的顶部分离。
struct SessionNavigationMaterialModifier: ViewModifier {
    let usesCompactNavigation: Bool
    let tokens: ThemeTokens
    let colorScheme: ColorScheme
    let reduceTransparency: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            // 关闭透明度后不做任何采样：紧凑用输入层实色，宽屏继续贴合阅读画布。
            content
                .toolbarBackground(
                    usesCompactNavigation ? tokens.inputBackground : tokens.conversationCanvasBackground,
                    for: .navigationBar
                )
                .toolbarBackgroundVisibility(.visible, for: .navigationBar)
                .toolbarColorScheme(colorScheme, for: .navigationBar)
        } else if #available(iOS 26.0, *) {
            content
                // 导航栏底板必须保持隐藏。只要给 navigationBar 设了可见 background，系统就不再
                // 对顶部滚动边缘做渐进模糊：`.thinMaterial` / `.ultraThinMaterial` 会在下沿切出
                // 一条横贯全宽的灰带，即使换成画布色渐变，后方正文也只是被压淡而依然逐字清晰——
                // 「挡住但还看得见」正是最难看的一档。真正的虚化只能来自 soft scroll edge，
                // 所以这里让出底板；紧凑导航下的额外加深见 WorkbenchTopScrollEdgeBoost。
                .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
                .toolbarColorScheme(colorScheme, for: .navigationBar)
        } else if usesCompactNavigation {
            content
                // 旧系统没有 scroll edge blur，继续用一层完整 Material 保证可读性。
                .toolbarBackground(WorkbenchMaterial.surface, for: .navigationBar)
                .toolbarBackgroundVisibility(.visible, for: .navigationBar)
                .toolbarColorScheme(colorScheme, for: .navigationBar)
        } else {
            // 会话详情的宽屏导航边缘与正文共用同一画布，避免滚动到边缘时
            // 全局工作台暖底重新显形，把纸白阅读层切成两种色温。
            content
                .toolbarBackground(tokens.conversationCanvasBackground, for: .navigationBar)
                .toolbarColorScheme(colorScheme, for: .navigationBar)
        }
    }
}

@MainActor
enum SessionNavigationTitlePresentation {
    static func pendingSubtitle(session: AgentSession?) -> String {
        let project = session?.project.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return project.isEmpty ? L10n.text("ui.session") : project
    }

    static func showsWorkspaceIcon(layout: WorkbenchLayout, projectID: String?) -> Bool {
        guard PhoneSessionFloatingCapsuleMetrics.isEnabled(layout: layout),
              let projectID = projectID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !projectID.isEmpty else {
            return false
        }
        return true
    }

    static func subtitleFont(layout: WorkbenchLayout, themeStore: ThemeStore) -> Font {
        if layout.usesCompactPhoneNavigationTypography {
            // iPhone 与对话消息“发送 / 完成时间”复用同一 caption2 排版规格。
            return themeStore.uiFont(.caption2, weight: .medium)
        }
        // 紧凑 iPad 继续使用原有 subheadline；宽屏布局继续使用 caption2。
        return layout.usesCompactNavigation
            ? .subheadline.weight(.regular)
            : .caption2.weight(.medium)
    }
}

private struct WorkbenchBottomChromeClearanceKey: EnvironmentKey {
    static let defaultValue = WorkbenchPageLayout.defaultCompactBottomChromeClearance
}

private struct WorkbenchHasCompactTabBarKey: EnvironmentKey {
    static let defaultValue = false
}

/// TabView 自带的底栏会浮在内容上，页面需要为它避让。
/// 独立 iPad 底栏已通过 safeAreaInset 缩短内容区域，页面可按常规布局。
private struct WorkbenchHasBottomTabBarKey: EnvironmentKey {
    static let defaultValue = false
}

/// 紧凑导航会话详情是否启用悬浮胶囊顶栏；启用后顶部由胶囊自身提供玻璃材质，不再叠加全宽加深雾带。
private struct WorkbenchUsesFloatingCapsuleHeaderKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var workbenchBottomChromeClearance: CGFloat {
        get { self[WorkbenchBottomChromeClearanceKey.self] }
        set { self[WorkbenchBottomChromeClearanceKey.self] = newValue }
    }

    var workbenchHasCompactTabBar: Bool {
        get { self[WorkbenchHasCompactTabBarKey.self] }
        set { self[WorkbenchHasCompactTabBarKey.self] = newValue }
    }

    var workbenchHasBottomTabBar: Bool {
        get { self[WorkbenchHasBottomTabBarKey.self] }
        set { self[WorkbenchHasBottomTabBarKey.self] = newValue }
    }

    var workbenchUsesFloatingCapsuleHeader: Bool {
        get { self[WorkbenchUsesFloatingCapsuleHeaderKey.self] }
        set { self[WorkbenchUsesFloatingCapsuleHeaderKey.self] = newValue }
    }
}

extension View {
}

/// 设置页和工作台侧栏共用的额度窗口模型。集中选择规则后，两个入口不会因为
/// 服务端 primary / secondary 槽位变化而展示不同的三个圆环。
struct CombinedUsageItem: Identifiable {
    /// Codex 用低饱和墨蓝，Claude 两个窗口用陶土色深浅，Gemini 两个窗口用玉青色深浅，与梅子紫热力图和暖白底同温。
    /// 深色外观整体提亮一档，否则墨蓝和玉青会沉进 #1F1F1F 的卡片底。
    private struct Palette {
        let codex: Color
        let claudeLong: Color
        let claudeShort: Color
        let geminiLong: Color
        let geminiShort: Color
    }

    private static let lightPalette = Palette(
        codex: Color(red: 62.0 / 255.0, green: 92.0 / 255.0, blue: 128.0 / 255.0),
        claudeLong: Color(red: 200.0 / 255.0, green: 100.0 / 255.0, blue: 63.0 / 255.0),
        claudeShort: Color(red: 232.0 / 255.0, green: 165.0 / 255.0, blue: 135.0 / 255.0),
        geminiLong: Color(red: 58.0 / 255.0, green: 134.0 / 255.0, blue: 112.0 / 255.0),
        geminiShort: Color(red: 126.0 / 255.0, green: 184.0 / 255.0, blue: 166.0 / 255.0)
    )

    private static let darkPalette = Palette(
        codex: Color(red: 143.0 / 255.0, green: 169.0 / 255.0, blue: 200.0 / 255.0),
        claudeLong: Color(red: 224.0 / 255.0, green: 135.0 / 255.0, blue: 106.0 / 255.0),
        claudeShort: Color(red: 242.0 / 255.0, green: 192.0 / 255.0, blue: 168.0 / 255.0),
        geminiLong: Color(red: 112.0 / 255.0, green: 188.0 / 255.0, blue: 165.0 / 255.0),
        geminiShort: Color(red: 164.0 / 255.0, green: 214.0 / 255.0, blue: 198.0 / 255.0)
    )

    let runtimeProvider: String
    let providerName: String
    let window: CodexUsageWindowDisplay
    let tint: Color

    var id: String {
        "\(runtimeProvider):\(window.id)"
    }

    // 三环最多承载 3 个窗口：优先保证每个有数据的运行时各占一环长窗口（Codex / Claude / Gemini）；
    // 若仅有双运行时（如 Codex+Claude 或 Codex+Gemini），剩余一环补入对应运行时的短窗口（5h）。
    static func make(
        codexDisplay: CodexUsageWindowsDisplay,
        claudeDisplay: CodexUsageWindowsDisplay,
        includesCodex: Bool = true,
        includesClaude: Bool,
        agyDisplay: CodexUsageWindowsDisplay = CodexUsageWindowsDisplay.make(
            rateLimit: nil,
            fallbackDisplayName: "Gemini"
        ),
        includesAgy: Bool = false,
        colorScheme: ColorScheme
    ) -> [CombinedUsageItem] {
        let palette = colorScheme == .dark ? Self.darkPalette : Self.lightPalette
        let codexLong = includesCodex ? preferredLongWindow(in: codexDisplay) : nil
        let claudeLong = includesClaude ? preferredLongWindow(in: claudeDisplay) : nil
        let claudeShort = claudeLong.flatMap { preferredShortWindow(in: claudeDisplay, excluding: $0) }
        let agyLong = includesAgy ? preferredLongWindow(in: agyDisplay) : nil
        let agyShort = agyLong.flatMap { preferredShortWindow(in: agyDisplay, excluding: $0) }
        var items: [CombinedUsageItem] = []

        if let codexLong {
            items.append(
                CombinedUsageItem(
                    runtimeProvider: "codex",
                    providerName: providerName(for: codexDisplay, fallback: "Codex"),
                    window: codexLong,
                    tint: palette.codex
                )
            )
        }

        if let claudeLong {
            items.append(
                CombinedUsageItem(
                    runtimeProvider: "claude",
                    providerName: providerName(for: claudeDisplay, fallback: "Claude"),
                    window: claudeLong,
                    tint: palette.claudeLong
                )
            )
            if agyLong == nil, let claudeShort {
                items.append(
                    CombinedUsageItem(
                        runtimeProvider: "claude",
                        providerName: providerName(for: claudeDisplay, fallback: "Claude"),
                        window: claudeShort,
                        tint: palette.claudeShort
                    )
                )
            }
        }

        if let agyLong {
            items.append(
                CombinedUsageItem(
                    runtimeProvider: "agy",
                    providerName: providerName(for: agyDisplay, fallback: "Gemini"),
                    window: agyLong,
                    tint: palette.geminiLong
                )
            )
            if items.count < 3, let agyShort {
                items.append(
                    CombinedUsageItem(
                        runtimeProvider: "agy",
                        providerName: providerName(for: agyDisplay, fallback: "Gemini"),
                        window: agyShort,
                        tint: palette.geminiShort
                    )
                )
            }
        }

        if items.count < 3, agyLong != nil, let claudeShort {
            items.append(
                CombinedUsageItem(
                    runtimeProvider: "claude",
                    providerName: providerName(for: claudeDisplay, fallback: "Claude"),
                    window: claudeShort,
                    tint: palette.claudeShort
                )
            )
        }

        return Array(items.prefix(3))
    }

    private static func preferredLongWindow(
        in display: CodexUsageWindowsDisplay
    ) -> CodexUsageWindowDisplay? {
        let dayScaleWindows = display.windows.filter(\.isDayScaleWindow)
        return dayScaleWindows.max(by: durationAscending)
            ?? display.windows.max(by: durationAscending)
    }

    private static func preferredShortWindow(
        in display: CodexUsageWindowsDisplay,
        excluding longWindow: CodexUsageWindowDisplay
    ) -> CodexUsageWindowDisplay? {
        display.windows
            .filter { $0.id != longWindow.id }
            .min(by: durationAscending)
    }

    private static func durationAscending(
        _ lhs: CodexUsageWindowDisplay,
        _ rhs: CodexUsageWindowDisplay
    ) -> Bool {
        (lhs.durationMinutes ?? -1) < (rhs.durationMinutes ?? -1)
    }

    /// 已知产品名统一品牌大小写；协议原值仍保留在 runtimeProvider 中。
    private static func providerName(
        for display: CodexUsageWindowsDisplay,
        fallback: String
    ) -> String {
        switch display.displayName.lowercased() {
        case "codex":
            return "Codex"
        case "claude":
            return "Claude"
        case "agy", "antigravity", "gemini":
            return "Gemini"
        default:
            return display.displayName.isEmpty ? fallback : display.displayName
        }
    }
}

/// 同一套三环图形通过尺寸参数同时服务设置卡片和侧栏紧凑入口。
struct CombinedUsageRingsGraphic: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore

    let items: [CombinedUsageItem]
    let expectedRingCount: Int
    let diameter: CGFloat
    let lineWidth: CGFloat
    var ringSpacing: CGFloat = 8

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let ringCount = min(max(expectedRingCount, items.count), 3)
        let ringStep = (lineWidth + ringSpacing) * 2

        ZStack {
            ForEach(0..<ringCount, id: \.self) { index in
                let ringDiameter = diameter - CGFloat(index) * ringStep

                ZStack {
                    Circle()
                        .stroke(tokens.tertiaryText.opacity(0.18), lineWidth: lineWidth)

                    if index < items.count,
                       let progress = items[index].window.remainingProgress {
                        Circle()
                            .trim(from: 0, to: progress)
                            .stroke(
                                items[index].tint,
                                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                            .animation(
                                reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 1),
                                value: progress
                            )
                    }
                }
                .frame(width: ringDiameter, height: ringDiameter)
            }
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
    }
}
