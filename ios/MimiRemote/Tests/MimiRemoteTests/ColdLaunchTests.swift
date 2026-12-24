import SwiftUI
import XCTest
@testable import MimiRemote

#if !targetEnvironment(macCatalyst)
@MainActor
final class ColdLaunchTests: XCTestCase {
    private func makeStores() -> (AppStore, SessionStore) {
        let app = makeIsolatedAppStore()
        app.endpoint = "http://localhost:8000"
        app.token = UUID().uuidString
        let sessions = SessionStore(
            appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
            networkPathStatusSource: StaticNetworkPathStatusSource(.satisfied)
        )
        return (app, sessions)
    }

    func testLaunchYieldsToFirstUsableContentIncludingEmptyCatalog() {
        let (app, sessions) = makeStores()
        let start = ContinuousClock.now
        let launch = ColdLaunch(start: start)
        func stage(_ route: WorkbenchRestorationRoute = .sessions, complete: Bool = false) -> ColdLaunch.Stage? {
            launch.stage(
                app: app, sessions: sessions, route: route, bootstrapped: complete,
                hasExternalDestination: false, now: start
            )
        }

        XCTAssertEqual(stage(), .connecting, "启动任务尚未执行的首帧")
        app.markLiveConnectionEstablished()
        XCTAssertEqual(stage(), .sessions)
        XCTAssertEqual(stage(.workspaces), .workspaces)
        XCTAssertEqual(stage(.session(id: "sample", source: .sessions)), .restoring)
        XCTAssertNil(stage(complete: true))
        sessions.loadedWorkspaceCatalogScope = app.activeHostScope
        XCTAssertNil(stage(), "空目录也无需继续等待")
        sessions.recentWorkspaces = [AgentWorkspace(id: "first", name: "app", path: "/app")]
        XCTAssertNil(stage(.workspaces))
        XCTAssertEqual(stage(), .sessions, "有常用目录时，目录先到不代表会话页已经可用")
        sessions.settleInitialSessionLibrary(profileID: app.activeHostScope.profileID)
        XCTAssertNil(stage())
        sessions.loadedWorkspaceCatalogScope = nil
        sessions.recentWorkspaces = []
        sessions.selectedSessionID = "sample"
        XCTAssertNil(stage(), "恢复到已有会话后交给详情页")
    }

    func testLaunchHoldsThroughBootstrapAndPartialSessionsUntilInitialLibrarySettles() {
        let (app, sessions) = makeStores()
        let start = ContinuousClock.now
        let launch = ColdLaunch(start: start)
        func stage(_ route: WorkbenchRestorationRoute = .sessions, complete: Bool = false) -> ColdLaunch.Stage? {
            launch.stage(
                app: app, sessions: sessions, route: route, bootstrapped: complete,
                hasExternalDestination: false, now: start
            )
        }

        app.markLiveConnectionEstablished()
        sessions.loadedWorkspaceCatalogScope = app.activeHostScope
        sessions.recentWorkspaces = [AgentWorkspace(id: "first", name: "app", path: "/app")]
        sessions.sessions = [
            AgentSession(
                id: "s1", projectID: "first", project: "app", dir: "/app", title: "首条会话",
                status: SessionStatus.completed.rawValue, source: "codex", resumeID: "s1",
                createdAt: nil, updatedAt: Date(timeIntervalSince1970: 1)
            )
        ]

        XCTAssertEqual(
            stage(.sessions, complete: true), .sessions,
            "bootstrap 返回且首个工作区已写入 sessions 后，只要会话页仍在等初始会话库落定，就不能提前退场露出圆环"
        )
        XCTAssertEqual(
            stage(.session(id: "sample", source: .sessions), complete: false), .restoring,
            "恢复目标会话尚未选中时，首个工作区写入列表不应提前切到列表加载态"
        )
        XCTAssertNil(stage(.session(id: "sample", source: .sessions), complete: true))

        sessions.setErrorMessage("load failed")
        XCTAssertNil(stage(.sessions, complete: true), "出现可读错误时必须立即让出页面展示重试入口")
        sessions.setErrorMessage(nil)
        XCTAssertEqual(stage(.sessions, complete: true), .sessions)

        sessions.settleInitialSessionLibrary(profileID: app.activeHostScope.profileID)
        XCTAssertNil(stage(.sessions, complete: true), "初始会话库落定后直接淡出到可用列表")
    }

    func testLaunchBudgetDoesNotEndConnectionWarmUpOrReplay() {
        let (app, sessions) = makeStores()
        let start = ContinuousClock.now
        var launch = ColdLaunch(start: start)
        func stage(after delay: Duration) -> ColdLaunch.Stage? {
            launch.stage(
                app: app, sessions: sessions, route: .sessions, bootstrapped: false,
                hasExternalDestination: false, now: start + delay
            )
        }

        app.connectionStatus = .failed("preflight")
        XCTAssertNil(stage(after: .zero))
        let warmUp = sessions.beginConnectionWarmUp()
        defer { sessions.endConnectionWarmUp(warmUp) }
        XCTAssertEqual(stage(after: .milliseconds(1999)), .connecting)
        XCTAssertNil(stage(after: .seconds(2)))
        XCTAssertTrue(sessions.isEstablishingConnection)
        launch.dismiss(animated: true)
        XCTAssertTrue(launch.allowsFadeOut)
        XCTAssertNil(stage(after: .milliseconds(100)), "提前让出后，即使还在预算内也不能重播")
        launch.dismiss()
        XCTAssertFalse(launch.allowsFadeOut, "外部跳转或换机等显式中断立即切换，不做淡出")
    }

    func testLaunchSkipsPairingExternalRoutesSwitchesAndDefiniteFailures() {
        let (app, sessions) = makeStores()
        let start = ContinuousClock.now
        let launch = ColdLaunch(start: start)
        func stage(external: Bool = false) -> ColdLaunch.Stage? {
            launch.stage(
                app: app, sessions: sessions, route: .sessions, bootstrapped: false,
                hasExternalDestination: external, now: start
            )
        }

        app.token = ""
        XCTAssertNil(stage())
        app.token = UUID().uuidString
        let warmUp = sessions.beginConnectionWarmUp()
        defer { sessions.endConnectionWarmUp(warmUp) }
        XCTAssertEqual(stage(), .connecting)
        XCTAssertNil(stage(external: true))
        sessions.publishStatusFeedback("done", presentation: .toast)
        XCTAssertNil(stage())
        sessions.dismissOperationFeedback()
        sessions.setConnectionSwitchTargetProfileID("another")
        XCTAssertNil(stage())
        sessions.setConnectionSwitchTargetProfileID(nil)
        sessions.networkReachabilityStatus = .unsatisfied
        XCTAssertNil(stage())
        sessions.networkReachabilityStatus = .satisfied
        XCTAssertEqual(stage(), .connecting)
        app.markCredentialsInvalid()
        XCTAssertNil(stage())
    }

    func testOverlayKeepsWorkbenchMountedAndDismissesWithoutNetworkEvents() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let launched = expectation(description: "工作台在开屏期间启动")
        let dismissed = expectation(description: "无网络事件时开屏自行退出")
        var launch = ColdLaunch()
        let binding = Binding(get: { launch }, set: { updated in
            launch = updated
            if updated.deadline == nil { dismissed.fulfill() }
        })
        let view = Color.red
            .ignoresSafeArea()
            .task {
                XCTAssertNotNil(launch.deadline)
                launched.fulfill()
            }
            .modifier(ColdLaunchOverlay(launch: binding, stage: .connecting))
            .environment(\.scenePhase, .active)
            .environment(\.colorScheme, .light)
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.isHidden = false
        await fulfillment(of: [launched, dismissed], timeout: 4, enforceOrder: true)
        XCTAssertNil(launch.deadline)
        XCTAssertTrue(launch.allowsFadeOut, "2 秒超时退场保留淡出过渡")
    }

    func testLaunchScreenLayouts() throws {
        let previous = AppLanguage.stored()
        defer { AppLanguage.store(previous) }
        func render(
            _ name: String, _ width: CGFloat, _ height: CGFloat, _ scheme: ColorScheme,
            _ stage: ColdLaunch.Stage, typeSize: DynamicTypeSize = .large
        ) throws {
            let screen = ColdLaunchScreen(stage: stage)
                .frame(width: width, height: height)
                .environment(\.colorScheme, scheme)
                .environment(\.dynamicTypeSize, typeSize)
                .environment(\.scenePhase, .inactive)
            let renderer = ImageRenderer(content: screen)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage)
            XCTAssertEqual(image.size, CGSize(width: width, height: height))
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        AppLanguage.store(.simplifiedChinese)
        try render("LaunchLight", 393, 852, .light, .connecting)
        try render("LaunchDark", 393, 852, .dark, .connecting)
        try render("LaunchPad", 1194, 834, .dark, .workspaces)
        AppLanguage.store(.english)
        try render("LaunchLargeType", 320, 568, .light, .connecting, typeSize: .accessibility3)
    }
}
#endif
