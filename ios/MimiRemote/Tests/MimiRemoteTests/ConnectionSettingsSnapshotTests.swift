import SnapshotTesting
import SwiftUI
import XCTest
@testable import MimiRemote

/// 共享表单的内容基线覆盖首次配置、已保存电脑和辅助功能字号。
@MainActor
final class ConnectionSettingsSnapshotTests: SimplifiedChineseSnapshotTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        try SnapshotTestEnvironment.requireFixedSimulator()
    }

    func testDevicePageRouteRefreshFollowsVisibilityAndScenePhase() async throws {
        let profile = ConnectionProfile(
            id: "route-test", displayName: "Mac", endpoint: "https://device-route-probe.invalid",
            lastSuccessfulAt: nil, connectionRoute: .lan
        )
        DeviceRouteURLProtocol.reset()
        URLProtocol.registerClass(DeviceRouteURLProtocol.self)
        defer { URLProtocol.unregisterClass(DeviceRouteURLProtocol.self) }
        let navigation = SettingsNavigationState()
        var verifiedDuringManualRefresh = false
        let fixture = makeFixture(profiles: [profile], connectionStatus: .connected("LAN"), routeProbe: { _, _, _ in
            guard DeviceRouteURLProtocol.isBackOnline else { throw URLError(.cannotConnectToHost) }
            verifiedDuringManualRefresh = navigation.connectionDraft.isManuallyProbingRoute
        })
        let page = devicePage(fixture, navigation: navigation)
        func root(_ phase: ScenePhase) -> AnyView {
            AnyView(page.environment(\.scenePhase, phase))
        }
        let (window, host, dismiss) = try presentDevicePage(root(.active))
        defer { dismiss() }

        try await waitFor("进入设备页立即静默测量") {
            window.layoutIfNeeded()
            return DeviceRouteURLProtocol.started == 1 && self.routeRefreshButton(in: window) != nil
        }
        let row = try XCTUnwrap(routeRefreshButton(in: window))
        XCTAssertFalse(row.accessibilityTraits.contains(.notEnabled))
        XCTAssertTrue(row.accessibilityActivate())
        try await waitFor("点击接管自动测量，显示手动刷新进度") {
            DeviceRouteURLProtocol.started == 2 && DeviceRouteURLProtocol.stopped == 1
                && navigation.connectionDraft.isManuallyProbingRoute
                && self.routeRefreshButton(in: window)?.accessibilityTraits.contains(.notEnabled) == true
        }

        host.rootView = AnyView(EmptyView())
        try await waitFor("离页取消手动请求") {
            DeviceRouteURLProtocol.stopped == 2 && !navigation.connectionDraft.isManuallyProbingRoute
        }
        host.rootView = root(.active)
        try await waitFor("返回设备页测得直连") {
            DeviceRouteURLProtocol.started == 3 && navigation.connectionDraft.fallbackRouteProbe?.pathKind == .direct
        }
        let latency = try XCTUnwrap(navigation.connectionDraft.fallbackRouteProbe?.httpMillis)
        let oldLatency = ConnectionRouteFormatting.latencyText(latency)
        func routeText() -> String {
            let row = routeRefreshButton(in: window)
            return [row?.accessibilityLabel, row?.accessibilityValue].compactMap { $0 }.joined(separator: " ")
        }
        try await waitFor("线路行显示实测延迟") { routeText().contains(oldLatency) }
        XCTAssertTrue(fixture.appStore.connectionStatus.isConnected)
        XCTAssertEqual(DeviceRouteURLProtocol.timeout, 5)
        host.rootView = AnyView(EmptyView())
        try await waitFor("成功后离开设备页") { self.routeRefreshButton(in: window) == nil }
        host.rootView = root(.active)
        try await waitFor("重新进入设备页立即测量") { DeviceRouteURLProtocol.started == 4 }
        host.rootView = AnyView(EmptyView())
        try await waitFor("离页取消在途轮询") { DeviceRouteURLProtocol.stopped == 3 }
        host.rootView = root(.active)
        try await waitFor("再次进入设备页立即测量") { DeviceRouteURLProtocol.started == 5 }
        host.rootView = root(.background)
        try await waitFor("后台取消在途轮询") { DeviceRouteURLProtocol.stopped == 4 }
        XCTAssertEqual(navigation.connectionDraft.fallbackRouteProbe?.httpMillis, latency)
        navigation.connectionDraft.fallbackRoutePollInterval = .milliseconds(500)
        host.rootView = root(.active)
        try await waitFor("停机后回前台，标题和线路同时显示失败") {
            let title = self.accessibilityElement(in: window) {
                $0.accessibilityLabel?.contains(L10n.text("ui.connection_failed")) == true
            }
            return title != nil && routeText().contains(L10n.text("ui.route_probe_failed"))
        }
        XCTAssertFalse(routeText().contains(oldLatency))
        XCTAssertNil(navigation.connectionDraft.fallbackRouteProbe?.httpMillis)

        let offlineRow = try XCTUnwrap(routeRefreshButton(in: window))
        DeviceRouteURLProtocol.isBackOnline = true
        XCTAssertTrue(offlineRow.accessibilityActivate())
        try await waitFor("停机后点击线路刷新，标题恢复已连接并显示实测延迟") {
            let title = self.accessibilityElement(in: window) {
                $0.accessibilityLabel?.contains(L10n.text("ui.connected")) == true
            }
            guard let millis = navigation.connectionDraft.fallbackRouteProbe?.httpMillis else { return false }
            return title != nil && routeText().contains(ConnectionRouteFormatting.latencyText(millis))
        }
        XCTAssertTrue(verifiedDuringManualRefresh)
        let restoredLatency = try XCTUnwrap(navigation.connectionDraft.fallbackRouteProbe?.httpMillis)
        DeviceRouteURLProtocol.isBackOnline = false
        try await waitFor("持续停留在设备页，下轮自动测量清除旧延迟并更新标题") {
            let title = self.accessibilityElement(in: window) {
                $0.accessibilityLabel?.contains(L10n.text("ui.connection_failed")) == true
            }
            return title != nil && routeText().contains(L10n.text("ui.route_probe_failed"))
        }
        XCTAssertNil(navigation.connectionDraft.fallbackRouteProbe?.httpMillis)
        XCTAssertFalse(routeText().contains(ConnectionRouteFormatting.latencyText(restoredLatency)))
    }

    func testDevicePageRemeasuresWhenPreflightSelectsIPAfterDNSMeasurement() async throws {
        let profile = ConnectionProfile(
            id: "route-test", displayName: "Mac", endpoint: "http://100.64.0.23:8787",
            tailscaleDNSName: "device-route.example.ts.net", lastSuccessfulAt: nil
        )
        DeviceRouteURLProtocol.reset()
        DeviceRouteURLProtocol.isBackOnline = true
        URLProtocol.registerClass(DeviceRouteURLProtocol.self)
        defer { URLProtocol.unregisterClass(DeviceRouteURLProtocol.self) }
        let ipReply = AsyncStream<Void>.makeStream()
        defer { ipReply.continuation.finish() }
        let checkingIP = expectation(description: "预检正在验证 IP")
        let fixture = makeFixture(profiles: [profile], connectionStatus: .idle) { endpoint, _, _ in
            if endpoint == profile.preferredEndpoint { throw URLError(.cannotConnectToHost) }
            XCTAssertEqual(endpoint, profile.endpoint)
            checkingIP.fulfill()
            for await _ in ipReply.stream { break }
        }
        let app = fixture.appStore
        let generation = app.connectionGeneration
        let preflight = Task { await app.preflightConnection() }
        await fulfillment(of: [checkingIP], timeout: 2)

        let navigation = SettingsNavigationState()
        let draft = navigation.connectionDraft
        let page = devicePage(fixture, navigation: navigation).environment(\.scenePhase, .active)
        let (window, _, dismiss) = try presentDevicePage(AnyView(page))
        defer { dismiss() }
        try await waitFor("预检完成前设备页已测得 DNS 延迟") { draft.fallbackRouteProbe?.httpMillis != nil }
        XCTAssertEqual(app.connectionStatus, .testing)
        XCTAssertEqual(draft.measuredRouteEndpoint, profile.preferredEndpoint)

        // 挂起第二次线路测量，在 IP 延迟返回前检查用户看到的线路行。
        DeviceRouteURLProtocol.isBackOnline = false
        ipReply.continuation.finish()
        let connected = await preflight.value
        XCTAssertTrue(connected)
        XCTAssertEqual(app.connectionEndpoint, profile.endpoint)
        XCTAssertEqual(app.connectionGeneration, generation)
        let expectedHosts = profile.connectionCandidates.compactMap { URL(string: $0)?.host }
        try await waitFor("切到 IP 后立即重测，并隐藏 DNS 延迟") {
            let row = self.routeRefreshButton(in: window)
            let text = [row?.accessibilityLabel, row?.accessibilityValue].compactMap { $0 }.joined(separator: " ")
            return DeviceRouteURLProtocol.measuredHosts == expectedHosts
                && text.contains(L10n.text("ui.route_not_probed"))
        }
    }

    private func devicePage(_ fixture: Fixture, navigation: SettingsNavigationState) -> some View {
        ConnectionSettingsView(
            qrScannerPresentation: fixture.qrScannerPresentation, navigation: navigation, isDevicesTab: true
        )
        .defaultAppStorage(fixture.defaults)
        .environmentObject(fixture.appStore)
        .environmentObject(fixture.sessionStore)
        .environmentObject(fixture.themeStore)
        .environmentObject(fixture.tailcatController)
        .environmentObject(fixture.lockScreenApprovalStore)
        .environmentObject(ManagedConnectionEntitlementStore(
            storeKit: LiveManagedConnectionStoreKitClient(), entitlementAPI: LiveManagedConnectionEntitlementAPIClient()
        ))
    }

    private func presentDevicePage(_ page: AnyView) throws -> (UIWindow, UIHostingController<AnyView>, () -> Void) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: page)
        window.rootViewController = host
        window.makeKeyAndVisible()
        return (window, host, {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        })
    }

    private func waitFor(_ description: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), description)
    }

    private func routeRefreshButton(in root: UIView) -> NSObject? {
        accessibilityElement(in: root) {
            ($0 as? UIAccessibilityIdentification)?.accessibilityIdentifier == "settings.connection.refreshRoute"
        }
    }

    private func accessibilityElement(in root: UIView, matching predicate: (NSObject) -> Bool) -> NSObject? {
        var visited = Set<ObjectIdentifier>()
        func find(_ object: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
            if predicate(object) { return object }
            for child in object.accessibilityElements ?? [] {
                if let element = child as? NSObject, let row = find(element) { return row }
            }
            let count = object.accessibilityElementCount()
            if count > 0 && count != NSNotFound {
                for index in 0..<count {
                    if let child = object.accessibilityElement(at: index) as? NSObject, let row = find(child) { return row }
                }
            }
            for child in (object as? UIView)?.subviews ?? [] {
                if let row = find(child) { return row }
            }
            return nil
        }
        return find(root)
    }

    func testUnconfiguredConnectionSettingsOnCompactWidth() {
        assertConnectionSettings(
            profiles: [],
            width: 393,
            height: 852,
            named: "unconfigured-compact"
        )
    }

    func testUnconfiguredConnectionSettingsOnWideWidth() {
        assertConnectionSettings(
            profiles: [],
            width: 720,
            height: 1_000,
            named: "unconfigured-wide"
        )
    }

    func testUnconfiguredConnectionSettingsOnCompactWidthAtAccessibilitySize() {
        assertConnectionSettings(
            profiles: [],
            width: 393,
            height: 852,
            dynamicTypeSize: .accessibility2,
            named: "unconfigured-compact-accessibility"
        )
    }

    func testUnconfiguredConnectionSettingsOnWideWidthInDarkAppearance() {
        assertConnectionSettings(
            profiles: [],
            width: 720,
            height: 1_000,
            colorScheme: .dark,
            named: "unconfigured-wide-dark"
        )
    }

    func testSavedComputerStartsConnectingWithStaleHTTPFailure() {
        assertConnectionSettings(
            profiles: [makeProfile(
                id: "test-mac", name: "测试电脑", endpoint: "http://100.64.0.10:8787",
                dnsName: "test.tail.example.ts.net", deviceName: "test", platform: .apple
            )], width: 393, height: 852, connectionStatus: .failed("HTTP 请求失败"),
            routeProbe: FallbackRouteProbe(
                checkedAt: Date(), pathKind: .direct, relayRegion: nil, httpMillis: nil, failureMessage: L10n.text("ui.route_probe_failed")
            ),
            phase: .startup, named: "saved-computer-connecting"
        )
    }

    func testSingleUnavailableConnectionKeepsRecoveryActionsVisible() {
        assertConnectionSettings(
            profiles: [
                makeProfile(
                    id: "linux-server",
                    name: "Linux 工作站",
                    endpoint: "http://100.64.0.10:8787",
                    dnsName: "linux-server.tail.example.ts.net",
                    deviceName: "linux-server",
                    platform: .linux
                )
            ],
            width: 393,
            height: 852,
            connectionStatus: .failed("快照中的电脑当前不可用"),
            named: "single-unavailable"
        )
    }

    func testSingleConnectedComputerOnCompactWidth() {
        assertConnectionSettings(
            profiles: [
                makeProfile(
                    id: "studio-mac",
                    name: "工作室 Mac",
                    endpoint: "http://100.64.0.10:8787",
                    dnsName: "studio-mac.tail.example.ts.net",
                    deviceName: "studio-mac",
                    platform: .apple
                )
            ],
            width: 393,
            height: 852,
            colorScheme: .dark,
            connectionStatus: .connected("snapshot"),
            named: "single-connected-compact"
        )
    }

    /// 与设备首页的日常场景一致：当前电脑、另一台已保存电脑和偏好设置同屏出现。
    func testConnectedAndSavedComputersOnCompactWidth() {
        assertConnectionSettings(
            profiles: [
                makeProfile(
                    id: "studio-mac",
                    name: "工作室 Mac",
                    endpoint: "http://100.64.0.10:8787",
                    dnsName: "studio-mac.tail.example.ts.net",
                    deviceName: "studio-mac",
                    platform: .apple
                ),
                makeProfile(
                    id: "linux-server",
                    name: "Linux 工作站",
                    endpoint: "http://100.64.0.20:8787",
                    dnsName: "linux-server.tail.example.ts.net",
                    deviceName: "linux-server",
                    platform: .linux
                )
            ],
            width: 393,
            height: 852,
            colorScheme: .dark,
            connectionStatus: .connected("snapshot"),
            named: "connected-and-saved-compact"
        )
    }

    /// 浅色下的三张分组卡片、卡内分隔线，以及线路行的结论（固定一条探测结果，不走网络）。
    func testConnectedComputerShowsRouteSummaryInLightAppearance() {
        assertConnectionSettings(
            profiles: [
                makeProfile(
                    id: "studio-mac",
                    name: "工作室 Mac",
                    endpoint: "http://100.64.0.10:8787",
                    dnsName: "studio-mac.tail.example.ts.net",
                    deviceName: "studio-mac",
                    platform: .apple
                ),
                makeProfile(
                    id: "linux-server",
                    name: "Linux 工作站",
                    endpoint: "http://100.64.0.20:8787",
                    dnsName: "linux-server.tail.example.ts.net",
                    deviceName: "linux-server",
                    platform: .linux
                )
            ],
            width: 393,
            height: 852,
            connectionStatus: .connected("snapshot"),
            routeProbe: FallbackRouteProbe(
                checkedAt: Date(timeIntervalSince1970: 1_785_105_600),
                pathKind: .derp,
                relayRegion: nil,
                httpMillis: 61,
                failureMessage: nil
            ),
            named: "connected-route-light"
        )
    }

    func testMultipleUnavailableConnectionsAtAccessibilitySize() {
        assertConnectionSettings(
            profiles: [
                makeProfile(
                    id: "studio-mac",
                    name: "工作室 Mac",
                    endpoint: "http://100.64.0.10:8787",
                    dnsName: "studio-mac.tail.example.ts.net",
                    deviceName: "studio-mac",
                    platform: .apple
                ),
                makeProfile(
                    id: "windows-pc",
                    name: "Windows 工作站",
                    endpoint: "http://100.64.0.20:8787",
                    dnsName: "windows-pc.tail.example.ts.net",
                    deviceName: "windows-pc",
                    platform: .windows
                )
            ],
            width: 720,
            height: 1_000,
            dynamicTypeSize: .accessibility2,
            connectionStatus: .failed("快照中的电脑当前不可用"),
            named: "multiple-unavailable-accessibility"
        )
    }

    private func assertConnectionSettings(
        profiles: [ConnectionProfile],
        width: CGFloat,
        height: CGFloat,
        dynamicTypeSize: DynamicTypeSize = .large,
        colorScheme: ColorScheme = .light,
        connectionStatus: ConnectionStatus? = nil,
        routeProbe: FallbackRouteProbe? = nil,
        phase: DeviceConnectionPhase = .settled,
        named name: String,
        file: StaticString = #file,
        testName: String = #function,
        line: UInt = #line
    ) {
        let fixture = makeFixture(
            profiles: profiles,
            connectionStatus: connectionStatus
        )
        // 导航由真实入口持有；这里固定表单容器，独立验证分组、按钮和电脑行的布局。
        // 线路自动探测依赖网络耗时且结果带时间戳，快照里必须关掉，让线路行停在「未检测」；
        // 需要看线路结论时直接给草稿塞一条记在当前电脑名下的探测结果。
        let navigation = SettingsNavigationState()
        if phase == .startup, case .failed(let message) = connectionStatus {
            fixture.appStore.lastError = message
        }
        if let routeProbe {
            navigation.connectionDraft.routeProbeProfileID = profiles.first?.id
            navigation.connectionDraft.measuredRouteGeneration = fixture.appStore.connectionGeneration
            navigation.connectionDraft.measuredRouteEndpoint = fixture.appStore.connectionEndpoint
            navigation.connectionDraft.measuredStatusRevision = fixture.appStore.connectionStatusRevision
            navigation.connectionDraft.fallbackRouteProbe = routeProbe
        }
        let view = ConnectionSettingsView(
            qrScannerPresentation: fixture.qrScannerPresentation,
            navigation: navigation,
            probesRouteAutomatically: false
        )
        // 偏好使用独立存储，避免模拟器里上次手动选择污染视觉基线。
        .defaultAppStorage(fixture.defaults)
        .environmentObject(fixture.appStore)
        .environmentObject(fixture.sessionStore)
        .environmentObject(fixture.themeStore)
        .environmentObject(fixture.tailcatController)
        .environmentObject(fixture.lockScreenApprovalStore)
        // 入口常显后，首次配置页也读取权益状态；快照使用独立状态对象。
        .environmentObject(ManagedConnectionEntitlementStore(
            storeKit: LiveManagedConnectionStoreKitClient(),
            entitlementAPI: LiveManagedConnectionEntitlementAPIClient()
        ))
        .environment(\.deviceConnectionPhase, phase)
        .environment(\.colorScheme, colorScheme)
        .environment(\.dynamicTypeSize, dynamicTypeSize)
        .frame(width: width, height: height)

        if phase == .startup {
            let image = Snapshotting<AnyView, UIImage>.wait(
                for: 0.5, on: .image(drawHierarchyInKeyWindow: true, precision: 0.98, layout: .fixed(width: width, height: height))
            )
            let presentation = DeviceConnectionPresentation(appStore: fixture.appStore, sessionStore: fixture.sessionStore, phase: phase)
            XCTAssertEqual(presentation.title, "连接中")
            XCTAssertEqual(presentation.pendingRouteTitle, "等待中")
            XCTAssertNil(presentation.terminalExplanation)
            let rendered = expectation(description: "实际设备卡片已渲染")
            image.snapshot(AnyView(view)).run { snapshot in
                let attachment = XCTAttachment(image: snapshot)
                attachment.name = name
                attachment.lifetime = .keepAlways
                self.add(attachment)
                rendered.fulfill()
            }
            wait(for: [rendered], timeout: 5)
            return
        }
        if let failure = verifySnapshot(
            of: view,
            as: .wait(
                for: 0.5,
                on: .image(
                    drawHierarchyInKeyWindow: true,
                    precision: 0.98,
                    layout: .fixed(width: width, height: height)
                )
            ),
            named: name,
            snapshotDirectory: referenceSnapshotDirectory,
            file: file,
            testName: testName,
            line: line
        ) {
            XCTFail(failure, file: file, line: line)
        }
    }

    private func makeFixture(
        profiles: [ConnectionProfile],
        connectionStatus: ConnectionStatus?,
        routeProbe: ConnectionRouteProbe? = nil
    ) -> Fixture {
        let suiteName = "ConnectionSettingsSnapshotTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(try! JSONEncoder().encode(profiles), forKey: "agentd.connectionProfiles.v2")
        if let activeProfile = profiles.first {
            defaults.set(activeProfile.id, forKey: "agentd.activeConnectionProfileID.v1")
        }

        let keychain = TestKeychainOperations()
        let tokenStore = TokenStore(keychain: keychain)
        for profile in profiles {
            try! tokenStore.save("snapshot-token", profileID: profile.id)
        }

        let appStore = AppStore(
            defaults: defaults,
            tokenStore: tokenStore,
            prefersLocalConnection: false,
            routeProbe: routeProbe
        )
        if let connectionStatus {
            appStore.connectionStatus = connectionStatus
        }
        let tailcatController = TailcatExperimentController(
            appStore: appStore,
            defaults: defaults,
            tokenStore: tokenStore
        )
        let client = MockSessionStoreClient(projects: [], sessions: [])
        let sessionStore = SessionStore(
            appStore: appStore,
            conversationStore: ConversationStore(),
            logStore: LogStore(),
            tailcatExperimentController: tailcatController,
            clientFactory: { client }
        )

        let themeSuiteName = "ConnectionSettingsSnapshotTests.Theme.\(UUID().uuidString)"
        let themeDefaults = UserDefaults(suiteName: themeSuiteName)!
        themeDefaults.removePersistentDomain(forName: themeSuiteName)
        return Fixture(
            defaults: defaults,
            appStore: appStore,
            sessionStore: sessionStore,
            themeStore: ThemeStore(defaults: themeDefaults),
            tailcatController: tailcatController,
            lockScreenApprovalStore: LockScreenApprovalStore(
                defaults: defaults,
                ticketStore: PushTicketStore(keychain: keychain),
                identityStore: PushInstallationIdentityStore(keychain: keychain)
            ),
            qrScannerPresentation: ConnectionQRCodeScannerPresentation()
        )
    }

    private func makeProfile(
        id: String,
        name: String,
        endpoint: String,
        dnsName: String,
        deviceName: String,
        platform: HostPlatform
    ) -> ConnectionProfile {
        ConnectionProfile(
            id: id,
            displayName: name,
            endpoint: endpoint,
            tailscaleDNSName: dnsName,
            tailscaleDeviceName: deviceName,
            lastSuccessfulAt: Date(timeIntervalSince1970: 1_785_105_600),
            installationID: "installation-\(id)",
            hostPlatform: platform
        )
    }

    private var referenceSnapshotDirectory: String? {
        #if targetEnvironment(simulator)
        nil
        #else
        Bundle(for: Self.self).bundlePath
        #endif
    }
}

@MainActor
private struct Fixture {
    let defaults: UserDefaults
    let appStore: AppStore
    let sessionStore: SessionStore
    let themeStore: ThemeStore
    let tailcatController: TailcatExperimentController
    let lockScreenApprovalStore: LockScreenApprovalStore
    let qrScannerPresentation: ConnectionQRCodeScannerPresentation
}

/// 进入设备页的前五次诊断仅第三次成功。后续请求由主机在线状态决定。
private final class DeviceRouteURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var requests: [URLRequest] = []
    private static var cancellations = 0
    private static var recovered = false
    static var isBackOnline: Bool {
        get { lock.withLock { recovered } }
        set { lock.withLock { recovered = newValue } }
    }
    private var waitingForCancellation = false
    static var started: Int { lock.withLock { requests.count } }
    static var stopped: Int { lock.withLock { cancellations } }
    static var timeout: TimeInterval? { lock.withLock { requests.last?.timeoutInterval } }
    static var measuredHosts: [String] { lock.withLock { requests.compactMap { $0.url?.host } } }
    static func reset() {
        lock.withLock {
            requests = []
            cancellations = 0
            recovered = false
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        ["device-route-probe.invalid", "device-route.example.ts.net", "100.64.0.23"].contains(request.url?.host)
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if Self.started >= 5 && !Self.isBackOnline {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let body: String
        switch request.url?.path {
        case "/healthz":
            body = #"{"ok":true,"version":"test"}"#
        case "/api/diagnostics/tailscale-path":
            let shouldWait = Self.lock.withLock {
                Self.requests.append(request)
                waitingForCancellation = Self.requests.count != 3 && !Self.recovered
                return waitingForCancellation
            }
            if shouldWait { return }
            body = #"{"kind":"direct","observed_at":"2026-01-01T00:00:00Z"}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.lock.withLock {
            guard waitingForCancellation else { return }
            Self.cancellations += 1
            waitingForCancellation = false
        }
    }
}
