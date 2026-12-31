import Foundation
import XCTest
@testable import MimiRemoteMac

final class ModuleModelsTests: XCTestCase {
    func testEqualAgentEntriesAndIndependentConnections() {
        XCTAssertEqual(HostModuleGroup.agents.modules, [.codex, .claude, .agy, .deepseek])
        XCTAssertEqual(HostModuleGroup.connections.modules, [.tailscale, .lan, .tailcat])
        XCTAssertTrue(ModuleChangePresentation.impact(.claude, enabled: false).contains("所有移动连接"))
        XCTAssertTrue(ModuleChangePresentation.boundary(.agy).contains("Antigravity"))
        XCTAssertTrue(ModuleChangePresentation.boundary(.tailscale).contains("不修改系统"))
    }

    func testUnknownAndNonfiniteQuotaNeverBecomesZero() {
        for used in [nil, Double.nan, Double.infinity] as [Double?] {
            let window = AgentRuntimeRateLimitWindow(usedPercent: used, windowDurationMins: 300, resetsAt: nil)
            XCTAssertNil(window.remainingFraction)
            XCTAssertNil(window.remainingPercentText)
        }
        let exhausted = AgentRuntimeRateLimitWindow(usedPercent: 100, windowDurationMins: 300, resetsAt: nil)
        XCTAssertEqual(exhausted.remainingPercentText, "0%")
    }

    func testNetworkTransactionDecodesOriginalAbsentTailscalePreference() throws {
        let data = Data(#"{"lan_enabled":true,"tailscale_enabled":true,"changed":true,"restart_required":true,"previous":{"allow_lan":false},"applied":{"allow_lan":true,"allow_tailscale":true}}"#.utf8)
        let result = try JSONDecoder().decode(NetworkConfigurationResult.self, from: data)
        XCTAssertNil(result.previous?.allowTailscale)
        XCTAssertEqual(result.applied?.allowTailscale, true)
        XCTAssertEqual(try JSONDecoder().decode(NetworkConfigurationResult.self, from: JSONEncoder().encode(result)), result)
    }
}

@MainActor
final class ModuleControlsTests: XCTestCase {
    func testAllAgentsOffDisablesPairingWithoutDisablingHostService() async {
        let fixture = ModuleFixture(codex: false, claude: false, ts: true, lan: true)
        let store = fixture.store()
        await store.bootstrap()
        XCTAssertEqual(store.lifecycle, .ready)
        XCTAssertFalse(store.canPair)
        XCTAssertTrue(store.pairingUnavailableReason.contains("全部"))
        await store.refreshPairing()
        XCTAssertNil(store.pairing)
        XCTAssertEqual(fixture.pairCalls, 0)
    }

    func testDeepSeekOnlyHostCanPair() async {
        let fixture = ModuleFixture(codex: false, claude: false, ts: true, lan: false, deepSeek: true)
        let store = fixture.store()
        await store.bootstrap()
        XCTAssertEqual(store.lifecycle, .ready)
        XCTAssertTrue(store.deepSeekEnabled)
        XCTAssertEqual(store.availablePairingNetworks, [.tailscale])
        XCTAssertTrue(store.canPair)
        XCTAssertFalse(store.pairingUnavailableReason.contains("全部"))
    }

    func testPiOnlyHostRequiresAnEnabledAndAvailableRuntimeToPair() async {
        let cases: [(Bool, AgentRuntimeConnectionState, Bool)] = [
            (true, .available, true), (true, .connected, true),
            (false, .available, false), (true, .unavailable, false), (true, .disabled, false),
        ]
        for (enabled, state, ready) in cases {
            let pi = AgentRuntimeStatus(
                id: "pi", title: "Pi", enabled: enabled, state: state,
                authMode: nil, planType: nil, reason: nil, rateLimits: nil
            )
            let fixture = ModuleFixture(codex: false, claude: false, ts: true, lan: false, pi: pi)
            fixture.succeedOnPair = true
            let store = fixture.store()
            await store.bootstrap()
            XCTAssertEqual(store.canPair, ready, "Pi enabled=\(enabled) state=\(state)")
            XCTAssertEqual(store.pairingUnavailableReason.contains("全部"), !enabled)
            await store.refreshPairing()
            XCTAssertEqual(fixture.pairCalls, ready ? 1 : 0)
            XCTAssertEqual(store.pairing?.hasTicket == true, ready)
        }
    }

    func testOnlyEnabledAvailableNetworkIsOffered() async {
        let fixture = ModuleFixture(codex: true, claude: false, ts: false, lan: true)
        let store = fixture.store()
        await store.bootstrap()
        XCTAssertEqual(store.availablePairingNetworks, [.localNetwork])
        XCTAssertEqual(store.moduleStateTitle(.tailscale), "已关闭")
        await store.refreshPairing(network: .tailscale)
        XCTAssertNil(store.pairing)
        XCTAssertEqual(fixture.pairCalls, 0)
    }

    func testCodexToggleRequiresResidentConfirmationAndPreservesClaude() async {
        let fixture = ModuleFixture(codex: true, claude: true, ts: true, lan: false)
        let store = fixture.store()
        await store.bootstrap()
        await store.setCodexEnabled(false)
        XCTAssertFalse(store.codexEnabled)
        XCTAssertTrue(store.claudeEnabled)
        XCTAssertNil(store.codexError)
        XCTAssertEqual(fixture.codexCalls, 1)
    }

    func testNetworkFailureRestoresReturnedSnapshotNotBooleanInversion() async {
        let fixture = ModuleFixture(codex: true, claude: true, ts: true, lan: false)
        let store = fixture.store()
        await store.bootstrap()
        fixture.failNextRegistration = true
        await store.setLANEnabled(true)
        XCTAssertNotNil(store.networkError)
        XCTAssertNotNil(store.moduleError(.lan))
        XCTAssertNil(store.moduleError(.tailscale))
        XCTAssertFalse(store.lanEnabled)
        XCTAssertTrue(store.tailscaleEnabled)
        XCTAssertEqual(fixture.restoredNetwork?.previous, NetworkModuleState(allowLAN: false, allowTailscale: true))
    }

    /// reload 把 lifecycle 置为 .starting 后，注销/登记失败且自动恢复也失败。
    /// 操作必须结束在明确的失败/降级态并保留真实错误，不能停在"正在启动"把开关一直锁住。
    func testFailedNetworkModuleChangeDoesNotRemainStarting() async {
        let fixture = ModuleFixture(codex: true, claude: true, ts: true, lan: false)
        let store = fixture.store()
        await store.bootstrap()
        XCTAssertEqual(store.lifecycle, .ready)

        fixture.failNextRegistration = true
        fixture.failNetworkRestore = true
        await store.setLANEnabled(true)

        XCTAssertFalse(store.isBusy)
        XCTAssertNotEqual(store.lifecycle, .starting, "失败后不得继续假装正在启动")
        XCTAssertNotEqual(store.lifecycle, .ready, "退出启动中不等于宣称服务健康")
        XCTAssertNotNil(store.networkError)
        XCTAssertEqual(store.moduleError(.lan), store.networkError)
        // 服务状态仍可确认时应收敛到真实状态，而不是无差别标成失败。
        XCTAssertEqual(store.lifecycle, .degraded(store.networkError ?? ""))
    }

    /// 状态也不可确认时同样不能留在 .starting，错误必须归到正确模块。
    func testFailedNetworkModuleChangeSettlesWithoutTrustworthyStatus() async {
        let fixture = ModuleFixture(codex: true, claude: true, ts: true, lan: false)
        let store = fixture.store()
        await store.bootstrap()

        fixture.failNextRegistration = true
        fixture.failNetworkRestore = true
        fixture.failStatusReads = true
        await store.setLANEnabled(true)

        XCTAssertFalse(store.isBusy)
        XCTAssertNotEqual(store.lifecycle, .starting)
        XCTAssertNotEqual(store.lifecycle, .ready)
        XCTAssertNotNil(store.moduleError(.lan))
        XCTAssertNil(store.moduleError(.tailscale), "错误不得归到未操作的模块")
    }

    /// Codex 分支走同一收尾，不能只在网络路径生效。
    func testFailedCodexModuleChangeDoesNotRemainStarting() async {
        let fixture = ModuleFixture(codex: true, claude: true, ts: true, lan: true)
        let store = fixture.store()
        await store.bootstrap()

        fixture.failNextRegistration = true
        await store.setCodexEnabled(false)

        XCTAssertFalse(store.isBusy)
        XCTAssertNotEqual(store.lifecycle, .starting)
        XCTAssertNotEqual(store.lifecycle, .ready)
        XCTAssertNotNil(store.moduleError(.codex))
    }

    func testClaudeToggleReloadsWhenDiskAlreadyMatchesButResidentDoesNot() async {
        let fixture = ModuleFixture(codex: true, claude: true, claudeOnDisk: false, ts: true, lan: false)
        let store = fixture.store()
        await store.bootstrap()
        let registrationsBeforeToggle = fixture.registrationCalls

        await store.setClaudeEnabled(false)

        XCTAssertFalse(store.claudeEnabled)
        XCTAssertNil(store.claudeError)
        XCTAssertEqual(fixture.registrationCalls, registrationsBeforeToggle + 1)
    }

    func testClaudeEnableReloadsWhenDiskIsOnButResidentIsOff() async {
        let fixture = ModuleFixture(codex: true, claude: false, claudeOnDisk: true, ts: true, lan: false)
        let store = fixture.store()
        await store.bootstrap()
        let registrationsBeforeToggle = fixture.registrationCalls

        await store.setClaudeEnabled(true)

        XCTAssertTrue(store.claudeEnabled)
        XCTAssertNil(store.claudeError)
        XCTAssertEqual(fixture.registrationCalls, registrationsBeforeToggle + 1)
    }

    func testSelectingDisabledLANInPairingPickerDoesNotAutoEnableAndExplicitEnableWorks() async {
        let fixture = ModuleFixture(codex: true, claude: false, ts: true, lan: false)
        fixture.succeedOnPair = true
        let store = fixture.store()
        await store.bootstrap()
        XCTAssertFalse(store.lanEnabled)
        XCTAssertEqual(store.availablePairingNetworks, [.tailscale])
        let registrationsBeforePick = fixture.registrationCalls

        // 选中未启用的局域网通道严格不自动开启、不重启服务。
        let pairingWindow = PairingWindowStore(dependencies: .live(hostStore: store) { _ in })
        await pairingWindow.handleAppear(preferredTransport: .lan)

        XCTAssertFalse(store.lanEnabled)
        XCTAssertEqual(fixture.registrationCalls, registrationsBeforePick)
        XCTAssertNil(store.pairing)
        XCTAssertEqual(fixture.pairCalls, 0)

        // 显式点击开启后执行单次重载并签发二维码。
        await pairingWindow.enableSelectedTransport(.lan)

        XCTAssertTrue(store.lanEnabled)
        XCTAssertEqual(fixture.registrationCalls, registrationsBeforePick + 1)
        XCTAssertEqual(store.availablePairingNetworks, [.tailscale, .localNetwork])
        XCTAssertEqual(pairingWindow.activePairing?.network, .localNetwork)
        XCTAssertNil(store.lastError)
        XCTAssertNil(pairingWindow.pairingError)
        XCTAssertEqual(fixture.pairCalls, 1)
    }

    func testExplicitTailscaleEnableReloadsOnceAndIssuesQR() async {
        let fixture = ModuleFixture(codex: true, claude: false, ts: false, lan: true)
        fixture.succeedOnPair = true
        let store = fixture.store()
        await store.bootstrap()
        XCTAssertFalse(store.tailscaleEnabled)
        let registrationsBefore = fixture.registrationCalls

        let pairingWindow = PairingWindowStore(dependencies: .live(hostStore: store) { _ in })
        await pairingWindow.handleAppear(preferredTransport: .tailscale)
        XCTAssertFalse(store.tailscaleEnabled)
        XCTAssertEqual(fixture.registrationCalls, registrationsBefore)
        XCTAssertEqual(fixture.pairCalls, 0)

        await pairingWindow.enableSelectedTransport(.tailscale)
        XCTAssertTrue(store.tailscaleEnabled)
        XCTAssertEqual(fixture.registrationCalls, registrationsBefore + 1)
        XCTAssertEqual(pairingWindow.activePairing?.network, .tailscale)
        XCTAssertEqual(fixture.pairCalls, 1)
    }

    func testPairingWindowRejectsUnreachableLANEndpoint() async {
        let fixture = ModuleFixture(codex: true, claude: false, ts: false, lan: true)
        fixture.succeedOnPair = true
        let host = fixture.store(lanReachable: false)
        let window = PairingWindowStore(dependencies: .live(hostStore: host) { _ in })
        await window.handleAppear(preferredTransport: .lan)
        await window.issuePairingQR(for: .lan)
        XCTAssertGreaterThan(fixture.pairCalls, 0)
        XCTAssertNil(window.issuedPairing)
        XCTAssertFalse(window.canCopyPairingLink)
        XCTAssertNotNil(window.pairingError)
    }

    func testCanPairIsFalseWhenNoNetworkIsEnabledEvenIfSwitchable() async {
        let fixture = ModuleFixture(codex: true, claude: false, ts: false, lan: false)
        let store = fixture.store()
        await store.bootstrap()
        XCTAssertTrue(store.availablePairingNetworks.isEmpty)
        XCTAssertFalse(store.canPair)
    }

    func testUnavailableLANReportsSpecificReasonInsteadOfGenericNoConnectionError() async {
        let fixture = ModuleFixture(codex: true, claude: false, ts: true, lan: false)
        let store = fixture.store()
        await store.bootstrap()

        await store.refreshPairing(network: .localNetwork)
        XCTAssertNil(store.pairing)
        XCTAssertEqual(store.lastError, "局域网已关闭，请先在连接方式中明确启用。")

        fixture.lanAvailable = false
        await store.setLANEnabled(true)
        await store.refreshPairing(network: .localNetwork)
        XCTAssertNil(store.pairing)
        XCTAssertEqual(store.lastError, "未检测到可用的局域网 IPv4，请确认这台 Mac 已连接 Wi-Fi 或以太网。")
    }

    func testPairingViewPresentationHidesTailcatLoopbackEndpointAndDuplicateWarning() {
        let tailcat = PairingInfo(
            endpoint: "http://127.0.0.1:8787",
            network: .tailcat,
            pairURL: "mimiremote://pair?transport=tailcat",
            expiresAt: "2026-11-17T14:00:00Z",
            warnings: ["Tailcat 二维码在所示时间前有效，且不会包含长期访问码。"]
        )
        let lan = PairingInfo(
            endpoint: "http://192.168.31.20:8787",
            network: .localNetwork,
            pairURL: "mimiremote://pair?network=lan",
            expiresAt: "2026-11-17T14:00:00Z",
            warnings: ["仅用于受信任的局域网；仍需 Mimi 配对鉴权"]
        )

        XCTAssertFalse(PairingView.showsEndpoint(for: tailcat))
        XCTAssertTrue(PairingView.showsEndpoint(for: lan))
        XCTAssertEqual(PairingView.visibleWarnings(for: tailcat, lastError: nil), [])
        XCTAssertEqual(PairingView.visibleWarnings(for: tailcat, lastError: "刷新异常"), ["刷新异常"])
        XCTAssertEqual(
            PairingView.visibleWarnings(for: lan, lastError: nil),
            ["仅用于受信任的局域网；仍需 Mimi 配对鉴权"]
        )
        XCTAssertEqual(
            TailcatRelayPresentation.pairingCaption(mode: .mimi, derpMapURL: ""),
            TailcatRelayPresentation.mimiPairingNote
        )
    }

    func testAgyRuntimeControlErrorUsesDistinctAntigravityCopyInsteadOfClaude() {
        let agyErrors: [ManagedRuntimeControlError] = [
            .signedOut(runtimeID: "agy"),
            .unavailable(runtimeID: "agy"),
            .disabled(runtimeID: "agy"),
            .timedOut(runtimeID: "agy", enabled: true),
            .timedOut(runtimeID: "agy", enabled: false),
        ]
        for error in agyErrors {
            let description = error.localizedDescription
            XCTAssertTrue(description.contains("Antigravity"), "agy error must mention Antigravity: \(description)")
            XCTAssertFalse(description.contains("Claude"), "agy error must never mention Claude: \(description)")
        }
        XCTAssertEqual(ManagedRuntimeControlError.signedOut(runtimeID: "claude").localizedDescription, "Claude Code 尚未登录。")
        XCTAssertEqual(ManagedRuntimeControlError.signedOut(runtimeID: "agy").localizedDescription, "Antigravity 尚未登录。")
        XCTAssertEqual(ManagedRuntimeControlError.unavailable(runtimeID: "agy").localizedDescription, "Antigravity Runtime 未能连接。")
        XCTAssertEqual(ManagedRuntimeControlError.disabled(runtimeID: "agy").localizedDescription, "服务重载后 Antigravity 仍处于关闭状态。")
    }

    func testAgyToggleFailureReportsAntigravityErrorInsteadOfClaude() async {
        let readyStatus = AgentStatus(
            processOK: true, serviceOK: true, processError: nil, serviceError: nil,
            version: "1.0.0", endpoint: "http://127.0.0.1:8787",
            configPath: "/fixture/config/config.json", projects: 1, doctorOK: true,
            doctor: AgentDoctorResults(ok: true, version: "1.0.0", listen: "127.0.0.1:8787", checks: []),
            pairExpires: nil,
            runtimeStatus: AgentRuntimeStatusSnapshot(
                checkedAt: "2030-01-01T00:00:00Z",
                runtimes: [
                    AgentRuntimeStatus(
                        id: "agy", title: "Antigravity", enabled: true, state: .signedOut,
                        authMode: nil, planType: nil, reason: "signed_out", rateLimits: nil
                    ),
                ]
            ),
            moduleStatus: AgentModuleStatus(
                codexEnabled: true, claudeEnabled: false, agyEnabled: true,
                tailscaleEnabled: true, lanEnabled: false, tailscaleAvailable: true, lanAvailable: false
            )
        )
        let agyResult = AgyConfigurationResult(
            enabled: true, available: true, preference: .enabled,
            previousEnabled: false, previousPreference: .disabled,
            changed: false, restartRequired: false, reason: "ready", message: "ok",
            previous: nil, applied: nil
        )
        let agent = AgentCommandClient(
            configExists: { true },
            setup: { _ in throw ModuleTestError.unexpected },
            status: { readyStatus },
            readiness: { readyStatus },
            statusAt: { _ in readyStatus },
            doctor: { _ in DoctorFixResults(fixes: [], results: readyStatus.doctor) },
            configureClaude: { _, _ in throw ModuleTestError.unexpected },
            configureAgy: { _, _ in agyResult },
            setLANAccess: { _ in throw ModuleTestError.unexpected },
            pair: { _ in throw ModuleTestError.unexpected },
            version: { "1.0.0" }
        )
        let services = ServiceManagementClient(
            agentStatus: { .enabled }, agentConfigurationError: { nil },
            isAgentRegistrationCurrent: { true }, markAgentRegistrationCurrent: {},
            registerAgent: {}, unregisterAgent: {}, agentLaunchFailure: { nil },
            mainAppStatus: { .enabled }, registerMainApp: {}, unregisterMainApp: {},
            openLoginItemsSettings: {}
        )
        let store = HostStore(
            agent: agent, services: services,
            homebrew: HomebrewServiceClient(isLoaded: { false }, installedAgentBinary: { nil }, start: {}, stop: {}),
            health: HealthClient(check: { _ in true }, checkDirect: { _ in true }),
            logs: AgentLogClient(recentLines: { _ in [] }, exportLines: { [] })
        )
        await store.bootstrap()
        await store.setAgyEnabled(true)
        let agyError = store.agyError ?? ""
        XCTAssertTrue(agyError.contains("Antigravity 尚未登录"), "Actual agyError: \(agyError)")
        XCTAssertFalse(agyError.contains("Claude"), "agyError must not contain Claude: \(agyError)")
    }
}

private final class ModuleFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var codex: Bool
    private var claude: Bool
    private var deepSeek: Bool
    private let pi: AgentRuntimeStatus?
    private var claudeOnDisk: Bool
    private var ts: Bool
    private var lan: Bool
    private var _lanAvailable = true
    private var _succeedOnPair = false
    private var pendingCodex: Bool?
    private var pendingClaude: Bool?
    private var pendingNetwork: NetworkConfigurationResult?
    private var _pairCalls = 0
    private var _codexCalls = 0
    private var _restoredNetwork: NetworkConfigurationResult?
    private var _registrationCalls = 0
    // Only read/written by the MainActor service-registration stub.
    @MainActor var failNextRegistration = false
    /// 恢复也失败（模拟配置已被其他操作改动的 CAS 冲突）。
    private var _failNetworkRestore = false
    /// 失败收尾时状态不可确认，用于区分"读到真实状态"和"只能进入降级态"两条出口。
    private var _failStatusReads = false
    var lanAvailable: Bool {
        get { lock.withLock { _lanAvailable } }
        set { lock.withLock { _lanAvailable = newValue } }
    }
    var succeedOnPair: Bool {
        get { lock.withLock { _succeedOnPair } }
        set { lock.withLock { _succeedOnPair = newValue } }
    }
    var failNetworkRestore: Bool {
        get { lock.withLock { _failNetworkRestore } }
        set { lock.withLock { _failNetworkRestore = newValue } }
    }
    var failStatusReads: Bool {
        get { lock.withLock { _failStatusReads } }
        set { lock.withLock { _failStatusReads = newValue } }
    }
    var pairCalls: Int { lock.withLock { _pairCalls } }
    var codexCalls: Int { lock.withLock { _codexCalls } }
    var restoredNetwork: NetworkConfigurationResult? { lock.withLock { _restoredNetwork } }
    var registrationCalls: Int { lock.withLock { _registrationCalls } }

    init(codex: Bool, claude: Bool, claudeOnDisk: Bool? = nil, ts: Bool, lan: Bool, deepSeek: Bool = false, pi: AgentRuntimeStatus? = nil) {
        self.codex = codex
        self.claude = claude
        self.deepSeek = deepSeek
        self.pi = pi
        self.claudeOnDisk = claudeOnDisk ?? claude
        self.ts = ts
        self.lan = lan
    }
    func status() -> AgentStatus {
        lock.withLock {
            AgentStatus(processOK: true, serviceOK: true, processError: nil, serviceError: nil,
                        version: "test", endpoint: "http://127.0.0.1:8787", configPath: "/tmp/module-test.json",
                        projects: 1, doctorOK: true,
                        doctor: AgentDoctorResults(ok: true, version: "test", listen: "127.0.0.1:8787", checks: []),
                        pairExpires: nil,
                        runtimeStatus: AgentRuntimeStatusSnapshot(
                            checkedAt: ISO8601DateFormatter().string(from: Date()),
                            runtimes: [
                                AgentRuntimeStatus(
                                    id: "claude", title: "Claude", enabled: claude,
                                    state: claude ? .available : .disabled,
                                    authMode: nil, planType: nil, reason: nil, rateLimits: nil
                                ),
                                AgentRuntimeStatus(
                                    id: "deepseek", title: "DeepSeek", enabled: deepSeek,
                                    state: deepSeek ? .connected : .disabled,
                                    authMode: nil, planType: nil, reason: nil, rateLimits: nil
                                )
                            ] + [pi].compactMap { $0 },
                            refreshing: false,
                            stale: false
                        ),
                        moduleStatus: AgentModuleStatus(codexEnabled: codex, claudeEnabled: claude,
                                                       tailscaleEnabled: ts, lanEnabled: lan,
                                                       tailscaleAvailable: true, lanAvailable: _lanAvailable))
        }
    }
    func apply() {
        lock.withLock {
            if let pendingCodex { codex = pendingCodex; self.pendingCodex = nil }
            if let pendingClaude { claude = pendingClaude; self.pendingClaude = nil }
            if let pendingNetwork {
                ts = pendingNetwork.tailscaleEnabled ?? ts
                lan = pendingNetwork.lanEnabled
                self.pendingNetwork = nil
            }
        }
    }
    @MainActor func store(lanReachable: Bool = true) -> HostStore {
        let agent = AgentCommandClient(
            configExists: { true }, setup: { _ in throw ModuleTestError.unexpected },
            preflight: { _, _ in
                self.lock.withLock {
                    PairingWindowStoreTests.makePairReport(tailscaleEnabled: self.ts, lanEnabled: self.lan)
                }
            },
            status: {
                if self.failStatusReads { throw ModuleTestError.unexpected }
                return self.status()
            },
            readiness: { self.status() }, statusAt: { _ in self.status() },
            doctor: { _ in DoctorFixResults(fixes: [], results: self.status().doctor) },
            configureClaude: { preference, _ in
                self.lock.withLock {
                    if preference == .automatic {
                        return ClaudeConfigurationResult(
                            enabled: self.claude, available: self.claude, preference: .automatic,
                            previousEnabled: self.claudeOnDisk, previousPreference: .automatic,
                            changed: false, restartRequired: false, reason: "test", message: ""
                        )
                    }
                    let target = preference != .disabled
                    let previous = self.claudeOnDisk
                    self.claudeOnDisk = target
                    self.pendingClaude = target
                    return ClaudeConfigurationResult(
                        enabled: target, available: target, preference: preference,
                        previousEnabled: previous, previousPreference: previous ? .enabled : .disabled,
                        changed: previous != target, restartRequired: previous != target,
                        reason: "test", message: ""
                    )
                }
            },
            setLANAccess: { _ in throw ModuleTestError.unexpected },
            pair: { network in
                self.lock.withLock { self._pairCalls += 1 }
                guard self.succeedOnPair else { throw ModuleTestError.unexpected }
                return PairingInfo(
                    endpoint: network == .localNetwork ? "http://192.168.31.10:8787" : "http://100.64.0.1:8787",
                    network: network,
                    pairURL: "mimiremote://pair?network=\(network.rawValue)",
                    expiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(120)),
                    warnings: []
                )
            },
            configureDeepSeek: { _, _ in
                DeepSeekConfigurationResult(
                    enabled: self.deepSeek, available: self.deepSeek, discovered: self.deepSeek,
                    baseURL: nil, message: "fixture", restartRequired: false
                )
            },
            version: { "test" },
            configureCodex: { preference in
                self.lock.withLock {
                    self._codexCalls += 1
                    let enabled = preference == "enabled"
                    let before = CodexModuleState(enabled: self.codex, activation: self.codex ? "enabled" : "disabled")
                    self.pendingCodex = enabled
                    return CodexConfigurationResult(enabled: enabled, available: enabled, changed: true,
                                                    restartRequired: true, reason: "test", message: "",
                                                    previous: before, applied: CodexModuleState(enabled: enabled, activation: preference))
                }
            },
            configureNetwork: { network, enabled in
                self.lock.withLock {
                    let before = NetworkModuleState(allowLAN: self.lan, allowTailscale: self.ts)
                    let after = NetworkModuleState(allowLAN: network == .localNetwork ? enabled : self.lan,
                                                   allowTailscale: network == .tailscale ? enabled : self.ts)
                    let result = NetworkConfigurationResult(lanEnabled: after.allowLAN, changed: true,
                                                            restartRequired: true, tailscaleEnabled: after.allowTailscale,
                                                            previous: before, applied: after)
                    self.pendingNetwork = result
                    return result
                }
            },
            restoreNetwork: { result in
                if self.failNetworkRestore { throw ModuleTestError.unexpected }
                return self.lock.withLock {
                    self._restoredNetwork = result
                    let restored = NetworkConfigurationResult(lanEnabled: result.previous!.allowLAN,
                                                              changed: true, restartRequired: true,
                                                              tailscaleEnabled: result.previous!.allowTailscale,
                                                              previous: result.applied, applied: result.previous)
                    self.pendingNetwork = restored
                    return restored
                }
            }
        )
        let services = ServiceManagementClient(
            agentStatus: { .notRegistered }, agentConfigurationError: { nil },
            isAgentRegistrationCurrent: { true }, markAgentRegistrationCurrent: {}, registerAgent: {
                self.lock.withLock { self._registrationCalls += 1 }
                if self.failNextRegistration { self.failNextRegistration = false; throw ModuleTestError.unexpected }
                self.apply()
            }, unregisterAgent: {}, agentLaunchFailure: { nil }, mainAppStatus: { .enabled }, registerMainApp: {},
            unregisterMainApp: {}, openLoginItemsSettings: {}
        )
        return HostStore(agent: agent, services: services,
                         homebrew: HomebrewServiceClient(isLoaded: { false }, installedAgentBinary: { nil }, start: {}, stop: {}),
                         health: HealthClient(check: { _ in false }, checkDirect: { _ in lanReachable }),
                         logs: AgentLogClient(recentLines: { _ in [] }, exportLines: { [] }))
    }
}
private enum ModuleTestError: Error { case unexpected }
