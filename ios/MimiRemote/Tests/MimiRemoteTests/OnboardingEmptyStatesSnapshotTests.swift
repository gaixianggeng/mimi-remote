import SwiftUI
import UIKit
import XCTest
@testable import MimiRemote

/// 无主机真实空态的多尺寸、浅深色与辅助功能字号（AX2/AX3）视觉快照与可点击热区基线。
///
/// 固定在 `iPad Pro 13-inch (M5)` 上渲染 `390×844`、`744×1133`、`1133×744` 三种画布，
/// 同时校验在无主机空态渲染期间不发起任何后台网络请求，且交互按钮命中区不小于 44×44 pt。
@MainActor
final class OnboardingEmptyStatesSnapshotTests: SimplifiedChineseSnapshotTestCase {
    func testSessionListNoHostEmptyStatePhoneCompactLightAndDark() async throws {
        try await assertEmptyState(.sessions, width: 390, height: 844, named: "sessions-390x844-compact-light")
        try await assertEmptyState(.sessions, width: 390, height: 844, scheme: .dark, named: "sessions-390x844-compact-dark")
    }

    func testSessionListNoHostEmptyStatePhoneCompactAX2AndAX3() async throws {
        try await assertEmptyState(
            .sessions, width: 390, height: 844, typeSize: .accessibility2, named: "sessions-390x844-compact-ax2"
        )
        try await assertEmptyState(
            .sessions, width: 390, height: 844, scheme: .dark, typeSize: .accessibility3, named: "sessions-390x844-compact-ax3"
        )
    }

    func testWorkspaceNoHostEmptyStatePhoneCompactAndTabletPortrait() async throws {
        try await assertEmptyState(.workspaces, width: 390, height: 844, named: "workspace-390x844-compact-light")
        try await assertEmptyState(
            .workspaces, width: 390, height: 844, scheme: .dark, typeSize: .accessibility2,
            named: "workspace-390x844-compact-dark-ax2"
        )
        try await assertEmptyState(
            .workspaces, width: 744, height: 1_133, typeSize: .accessibility3, named: "workspace-744x1133-compact-light-ax3"
        )
    }

    func testSessionListNoHostEmptyStateTabletPortraitLightAndDark() async throws {
        try await assertEmptyState(.sessions, width: 744, height: 1_133, named: "sessions-744x1133-compact-light")
        try await assertEmptyState(
            .sessions, width: 744, height: 1_133, sizeClass: .regular, scheme: .dark, typeSize: .accessibility2,
            named: "sessions-744x1133-regular-dark-ax2"
        )
    }

    func testRegularWorkbenchEmptyStateLandscapeLightDarkAndAX3() async throws {
        try await assertEmptyState(
            .sessions, width: 1_133, height: 744, sizeClass: .regular, named: "workbench-1133x744-regular-light"
        )
        try await assertEmptyState(
            .sessions, width: 1_133, height: 744, sizeClass: .regular, scheme: .dark, named: "workbench-1133x744-regular-dark"
        )
        try await assertEmptyState(
            .sessions, width: 1_133, height: 744, sizeClass: .regular, typeSize: .accessibility3,
            named: "workbench-1133x744-regular-light-ax3"
        )
    }

    private func assertEmptyState(
        _ route: WorkbenchRestorationRoute, width: CGFloat, height: CGFloat,
        sizeClass: UserInterfaceSizeClass = .compact, scheme: ColorScheme = .light,
        typeSize: DynamicTypeSize = .large, named name: String, testName: String = #function, line: UInt = #line
    ) async throws {
        let fixture = makeNoHostFixture()
        XCTAssertTrue(fixture.sessionStore.appStore.hasNoConfiguredHost)
        let context: UnpairedHostEmptyStateContext = route == .workspaces ? .workspaces : .sessions
        let chrome = width == 1_133 ? UnpairedHostEmptyStateContext.sidebar.connectActionAccessibilityIdentifier : "compact.dock.me"
        try await assertWorkbenchSnapshot(
            sessionStore: fixture.sessionStore, defaults: fixture.defaults, route: route,
            width: width, height: height, idiom: width == 390 ? .phone : .pad, sizeClass: sizeClass,
            scheme: scheme, dynamicTypeSize: typeSize, visible: [context.connectActionAccessibilityIdentifier, chrome],
            named: name, testName: testName, line: line
        )
        XCTAssertEqual(fixture.client.requestCount, 0, "无主机空态不应发出后台请求：\(name)", line: line)
    }
    /// 实测无主机空态交互按钮在不同画布与动态字号下的真实 UIKit 边界，保证命中区均 ≥ 44×44 pt。
    func testUnpairedHostEmptyStateInteractiveTargetsMeetMinimum44ptAcrossSizesAndDynamicTypes() async throws {
        let cases: [(UnpairedHostEmptyStateContext, CGSize, DynamicTypeSize)] = [
            (.sessions, CGSize(width: 390, height: 844), .large),
            (.sessions, CGSize(width: 390, height: 844), .accessibility3),
            (.workspaces, CGSize(width: 744, height: 1_133), .accessibility2),
            (.sidebar, CGSize(width: 300, height: 744), .large),
            (.sidebar, CGSize(width: 300, height: 744), .accessibility3),
        ]

        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)

        for (context, size, dynamicType) in cases {
            let fixture = makeNoHostFixture()
            var connectTapCount = 0
            let view = UnpairedHostEmptyStateView(
                context: context,
                onConnectComputer: {
                    connectTapCount += 1
                }
            )
            .defaultAppStorage(fixture.defaults)
            .environmentObject(fixture.themeStore)
            .environment(\.colorScheme, .light)
            .environment(\.dynamicTypeSize, dynamicType)
            // 单测宿主没有外部辅助技术客户端，也需要让 SwiftUI 生成实际的无障碍元素。
            .environment(\.accessibilityEnabled, true)
            .frame(width: size.width, height: size.height)

            let host = UIHostingController(rootView: view)
            host.overrideUserInterfaceStyle = .light
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                previousKeyWindow?.makeKey()
            }
            host.view.frame = window.bounds
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()

            let targetID = context.connectActionAccessibilityIdentifier
            let deadline = ContinuousClock.now + .seconds(3)
            var matchedElement: NSObject?
            repeat {
                window.layoutIfNeeded()
                matchedElement = findAccessibilityElement(identifier: targetID, in: window)
                if let frame = accessibilityFrame(of: matchedElement, in: window), !frame.isEmpty { break }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline
            let buttonFrame = try XCTUnwrap(
                accessibilityFrame(of: matchedElement, in: window),
                "应渲染可交互按钮 \(targetID) (\(size), \(dynamicType))"
            )
            XCTAssertGreaterThanOrEqual(
                buttonFrame.width,
                44,
                "\(targetID) 宽度不应小于 44pt (\(size), \(dynamicType))"
            )
            XCTAssertGreaterThanOrEqual(
                buttonFrame.height,
                44,
                "\(targetID) 高度不应小于 44pt (\(size), \(dynamicType))"
            )
            XCTAssertTrue(
                matchedElement?.accessibilityActivate() == true,
                "\(targetID) 应可响应激活操作 (\(size), \(dynamicType))"
            )
            XCTAssertEqual(connectTapCount, 1)
            XCTAssertEqual(fixture.client.requestCount, 0)
        }
    }

    private func makeNoHostFixture() -> OnboardingEmptyStateSnapshotFixture {
        let suiteName = "OnboardingEmptyStatesSnapshotTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: TestKeychainOperations()),
            prefersLocalConnection: false
        )
        let client = SnapshotCountingNoHostClient()
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            recentWorkspaceStore: RecentWorkspaceStore(defaults: defaults),
            clientFactory: { client }
        )
        let themeStore = ThemeStore(defaults: defaults)
        return OnboardingEmptyStateSnapshotFixture(
            defaults: defaults,
            sessionStore: sessionStore,
            themeStore: themeStore,
            client: client
        )
    }

    private func accessibilityFrame(of object: NSObject?, in window: UIWindow) -> CGRect? {
        guard let object else { return nil }
        if let view = object as? UIView {
            return view.convert(view.bounds, to: window)
        }
        let frame = object.accessibilityFrame
        return frame.isEmpty ? nil : frame
    }
}

@MainActor
private struct OnboardingEmptyStateSnapshotFixture {
    let defaults: UserDefaults
    let sessionStore: SessionStore
    let themeStore: ThemeStore
    let client: SnapshotCountingNoHostClient
}

private final class SnapshotCountingNoHostClient: SessionStoreAPIClient {
    private let lock = NSLock()
    private var requestCountStorage = 0

    var requestCount: Int {
        lock.withLock { requestCountStorage }
    }

    private func recordRequest() {
        lock.withLock { requestCountStorage += 1 }
    }

    func projects() async throws -> [AgentProject] {
        recordRequest()
        return []
    }

    func modelOptions() async throws -> [CodexAppServerModelOption] {
        recordRequest()
        return []
    }

    func modelOptions(runtimeProvider: String) async throws -> [CodexAppServerModelOption] {
        recordRequest()
        return []
    }

    func sessions(projectID: String?, cursor: String?, limit: Int?) async throws -> [AgentSession] {
        recordRequest()
        return []
    }

    func sessionsPage(projectID: String?, cursor: String?, limit: Int?) async throws -> SessionsPage {
        recordRequest()
        return SessionsPage(sessions: [])
    }

    func sessionsPage(workspace: AgentWorkspace, cursor: String?, limit: Int?) async throws -> SessionsPage {
        recordRequest()
        return SessionsPage(sessions: [])
    }

    func sessionsPage(
        projectID: String?,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        recordRequest()
        return SessionsPage(sessions: [])
    }

    func sessionsPage(
        workspace: AgentWorkspace,
        cursor: String?,
        limit: Int?,
        consistency: SessionListConsistency
    ) async throws -> SessionsPage {
        recordRequest()
        return SessionsPage(sessions: [])
    }

    func controlledGlobalSessionsPage(cursor: String?, limit: Int?) async throws -> SessionsPage {
        recordRequest()
        return SessionsPage(sessions: [])
    }

    func controlledGlobalSessionsPage(runtimeProvider: String, cursor: String?, limit: Int?) async throws -> SessionsPage {
        recordRequest()
        return SessionsPage(sessions: [])
    }

    func session(id: String, afterSeq: EventSequence?) async throws -> SessionResponse {
        recordRequest()
        throw MockError.unimplemented
    }

    func createSession(_ payload: CreateSessionRequest) async throws -> CreateSessionResponse {
        recordRequest()
        throw MockError.unimplemented
    }

    func stopSession(id: String) async throws {
        recordRequest()
    }

    func messages(sessionID: String, before: String?, limit: Int?) async throws -> [CodexHistoryMessage] {
        recordRequest()
        return []
    }
}
