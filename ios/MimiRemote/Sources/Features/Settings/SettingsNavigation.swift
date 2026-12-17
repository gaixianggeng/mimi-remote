import SwiftUI

/// RootView 在第一帧就知道本场景即将恢复已配对电脑，不必等异步任务写入探测状态。
enum DeviceConnectionPhase: EnvironmentKey {
    case startup, restoringRoute, settled
    static let defaultValue = Self.settled
}

extension EnvironmentValues {
    var deviceConnectionPhase: DeviceConnectionPhase {
        get { self[DeviceConnectionPhase.self] }
        set { self[DeviceConnectionPhase.self] = newValue }
    }
}

struct DeviceConnectionPresentation {
    let status: ConnectionStatus
    let title: String
    let blockingDiagnosis: ConnectionFailureDiagnosis?

    var terminalExplanation: String? { blockingDiagnosis?.summary }
    var isConnecting: Bool { status == .testing }
    var pendingRouteTitle: String? { isConnecting ? L10n.text("ui.waiting") : nil }

    @MainActor
    init(
        appStore: AppStore, sessionStore: SessionStore, phase: DeviceConnectionPhase,
        lanRouteProbe: FallbackRouteProbe? = nil
    ) {
        if let termination = appStore.connectionTermination ?? sessionStore.connectionTermination {
            status = .failed(termination.message)
            title = termination.title
            blockingDiagnosis = ConnectionFailureDiagnosis(summary: termination.message, steps: [])
        } else if sessionStore.isNetworkUnavailable {
            let diagnosis = ConnectionFailureGuidance.diagnosis(
                from: L10n.text("ui.error_offline"),
                route: appStore.activeConnectionProfile?.connectionRoute,
                tailcatExperimentEnabled: appStore.isTailcatExperimentModeEnabled,
                networkEnvironment: TailcatNetworkEnvironment(kind: .none, vpnOrProxyActive: false)
            )
            status = .failed(diagnosis.summary)
            title = L10n.text("ui.offline")
            blockingDiagnosis = diagnosis
        } else {
            blockingDiagnosis = nil
            let hasSavedHost = appStore.activeConnectionProfile != nil
            if hasSavedHost && phase == .restoringRoute {
                // 后台之前的 .connected 对本次恢复还不是证据。
                status = .testing
            } else if appStore.connectionStatus.isConnected {
                status = phase == .settled && lanRouteProbe?.isReachabilityFailure == true
                    ? .failed(L10n.text("ui.route_probe_failed"))
                    : appStore.connectionStatus
            } else if sessionStore.isEstablishingConnection || (hasSavedHost && phase == .startup) {
                status = .testing
            } else {
                status = appStore.connectionStatus
            }
            title = status.isConnected ? L10n.text("ui.connected") : status.title
        }
    }
}

struct DeviceRouteProbeState: Equatable {
    let scope: ConnectionProbeScope
    let isConnected: Bool
    let waitsForConnection: Bool

    @MainActor
    init(appStore: AppStore, presentation: DeviceConnectionPresentation) {
        scope = ConnectionProbeScope(appStore)
        isConnected = presentation.status.isConnected
        waitsForConnection = presentation.isConnecting || presentation.terminalExplanation != nil
            || (appStore.isTailcatExperimentModeEnabled && appStore.tailcatExperimentEndpoint == nil)
    }
}

/// 设置路径放在工作台外壳中。横竖屏更换 NavigationStack 时仍能恢复同一个详情页，
/// 不把这些临时导航信息写进用户偏好或会话恢复格式。
enum SettingsDestination: Hashable {
    case connection
    case appearance
    case language
    case defaultModels
    case defaultPermissions
    case lockScreenApproval
    case diagnostics
    case appDiagnostics
    case doctor
    case support
    case community
    case advanced
    case capabilities
    case about
    case privacyPolicy
    case termsOfUse
    case thirdPartyNotices
    case managedConnection
    case managedConnectionDevices
    case addComputer
    case speedTest
    case tailcat
}

@MainActor
final class SettingsNavigationState: ObservableObject {
    @Published var mePath: [SettingsDestination] = [] {
        didSet { clearErrorWhenEnteringAddComputer(from: oldValue, to: mePath) }
    }
    @Published var devicePath: [SettingsDestination] = [] {
        didSet { clearErrorWhenEnteringAddComputer(from: oldValue, to: devicePath) }
    }
    @Published var profileRenamePresentation = ConnectionProfileRenamePresentationState()
    let connectionDraft = ConnectionSettingsDraft()
    let transientPreferences = SettingsTransientPreferences()

    func finishPairingInDevices(_ completion: PendingConnectionPairingCompletion, activeProfileID: String?) {
        switch completion {
        case .finish:
            if devicePath.last == .addComputer {
                devicePath.removeLast()
            }
        case .managedInDevices(let profileID):
            if profileID == activeProfileID {
                openManagedConnectionInDevices(replacesAddComputer: true)
            } else if devicePath.last == .addComputer {
                devicePath.removeLast()
            }
        case .managedInScannerStack, .managedInWorkbench:
            break
        }
    }

    func openManagedConnectionInDevices(replacesAddComputer: Bool = true) {
        if replacesAddComputer, devicePath.last == .addComputer {
            devicePath[devicePath.count - 1] = .managedConnection
        } else if devicePath.last != .managedConnection {
            devicePath.append(.managedConnection)
        }
    }

    private func clearErrorWhenEnteringAddComputer(
        from oldPath: [SettingsDestination],
        to newPath: [SettingsDestination]
    ) {
        // 导航路径在横竖屏重建时仍保留；只有新推入添加页才开始一轮新反馈。
        if !oldPath.contains(.addComputer), newPath.contains(.addComputer) {
            connectionDraft.beginAddingComputer()
        }
    }
}

/// 回退线路（Tailscale/局域网/HTTPS）的一次探测结果。Tailcat 的探测历史由
/// TailcatExperimentController 持久化，这里只承载非 Tailcat 线路的会话内展示。
struct FallbackRouteProbe: Equatable {
    let checkedAt: Date
    let pathKind: TailscaleNetworkPathResponse.Kind?
    let relayRegion: String?
    let httpMillis: Int?
    let succeeded: Bool
    var isReachabilityFailure = false

    @MainActor
    static func measureLAN(health: () async throws -> Void) async -> Self? {
        let startedAt = Date()
        do {
            try await health()
            guard !Task.isCancelled else { return nil }
            let millis = max(0, Int((Date().timeIntervalSince(startedAt) * 1_000).rounded()))
            return Self(checkedAt: Date(), pathKind: nil, relayRegion: nil, httpMillis: millis, succeeded: true)
        } catch {
            guard !AppStore.isConnectionProbeCancellation(error) else { return nil }
            return Self(
                checkedAt: Date(), pathKind: nil, relayRegion: nil, httpMillis: nil, succeeded: false,
                isReachabilityFailure: ConnectionFailureGuidance.isReachabilityFailure(error)
            )
        }
    }

    @MainActor
    static func measure(using client: AgentAPIClient, appStore: AppStore) async -> Self? {
        let scope = ConnectionProbeScope(appStore)
        let startedAt = Date()
        var httpMillis: Int?
        var succeeded = false
        do {
            _ = try await client.health()
            httpMillis = max(0, Int((Date().timeIntervalSince(startedAt) * 1_000).rounded()))
            succeeded = true
        } catch is CancellationError {
            return nil
        } catch {
            succeeded = false
        }
        guard !Task.isCancelled, scope == ConnectionProbeScope(appStore) else { return nil }
        let path = try? await client.tailscaleNetworkPath()
        return Self(
            checkedAt: Date(), pathKind: path?.kind, relayRegion: path?.relayRegion,
            httpMillis: httpMillis, succeeded: succeeded
        )
    }
}

/// 普通局域网的状态只在当前设备页显示。巡检不改变全局网关连接、线路或凭据。
struct DeviceLANRouteProbeTarget: Equatable {
    let scope: ConnectionProbeScope
    let endpoint: String

    @MainActor
    init?(_ appStore: AppStore) {
        let endpoint = appStore.connectionEndpoint
        guard !appStore.isTailcatExperimentModeEnabled,
              appStore.activeConnectionRoute == .configured,
              appStore.activeConnectionProfile?.connectionRoute == .lan,
              ConnectionProfileRoute.fromEndpoint(endpoint) == .lan else { return nil }
        scope = ConnectionProbeScope(appStore)
        self.endpoint = endpoint
    }

    @MainActor
    static func pollWhileVisible(
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        refresh: () async -> Void
    ) async {
        while !Task.isCancelled {
            await refresh()
            guard !Task.isCancelled else { return }
            do { try await sleep(.seconds(30)) } catch { return }
        }
    }
}

private struct DeviceLANRouteObservation {
    let target: DeviceLANRouteProbeTarget
    let statusRevision: UInt64
    let connectedSocketGeneration: Int?

    @MainActor
    func belongs(to appStore: AppStore) -> Bool {
        target.scope.canVerify(appStore) && target == DeviceLANRouteProbeTarget(appStore)
            && statusRevision == appStore.connectionStatusRevision
    }

    @MainActor
    static func liveSocketGeneration(_ sessionStore: SessionStore?, appStore: AppStore) -> Int? {
        guard let sessionStore, sessionStore.webSocket != nil, sessionStore.webSocketStatus == .connected,
              sessionStore.connectedHostScope == appStore.activeHostScope,
              let fingerprint = sessionStore.connectedCredentialFingerprint,
              appStore.isCurrentCredentialFingerprint(fingerprint) else { return nil }
        return sessionStore.webSocketConnectionGeneration
    }
}

/// 配对成功时若仍在全屏扫码页内展示完成态，等扫码页关闭后再执行返回或续接中转配置。
enum PendingConnectionPairingCompletion: Equatable {
    case finish
    case managedInScannerStack
    case managedInWorkbench(String)
    case managedInDevices(String)

    /// 统一决定扫码或粘贴配对成功后的跳转归属，避免首次连接、添加电脑与设置 sheet 各自处理竞态。
    static func resolve(
        wasConfigured: Bool,
        isPresentedInScanner: Bool,
        wantsMimiRelaySetup: Bool,
        mode: ConnectionSettingsSectionsMode,
        isPresentedInSettingsSheet: Bool,
        activeProfileID: String?,
        usesDevicePath: Bool = false
    ) -> Self {
        guard wantsMimiRelaySetup else { return .finish }
        if usesDevicePath, let activeProfileID { return .managedInDevices(activeProfileID) }
        if wasConfigured && isPresentedInScanner && !(mode == .addComputer && !isPresentedInSettingsSheet) {
            return .managedInScannerStack
        }
        return activeProfileID.map(Self.managedInWorkbench) ?? .finish
    }
}

private struct SettingsSheetDismissKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

private struct EnterWorkbenchFromInitialSetupKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// 独立设置 sheet 传入关闭动作；push 到连接页或添加电脑页后，既保留左上角返回键，
    /// 也在右上角提供「完成」按钮，并在重新配对或添加完成后自动关闭 sheet 回到工作台。
    var settingsSheetDismiss: (() -> Void)? {
        get { self[SettingsSheetDismissKey.self] }
        set { self[SettingsSheetDismissKey.self] = newValue }
    }

    /// 首次连接根页在已开通 Mimi 中转或配对失败时，通过该动作进入工作台并显示底部 Tab 栏。
    var enterWorkbenchFromInitialSetup: (() -> Void)? {
        get { self[EnterWorkbenchFromInitialSetupKey.self] }
        set { self[EnterWorkbenchFromInitialSetupKey.self] = newValue }
    }
}

/// 仅保留当前工作台内的连接表单草稿；输入不触发会话外壳重绘，旋转也不会重置访问码。
@MainActor
final class ConnectionSettingsDraft: ObservableObject {
    @Published var endpoint = ""
    @Published var token = ""
    @Published var didLoadInitialConnection = false
    @Published var pendingManualConnectionIntent: ConnectionQRCodeScanIntent?
    /// 扫码成功后暂存的收尾动作：等全屏扫码页播完完成态并关闭后再触发，避免在 Cover 活跃期间拆页面。
    @Published var pendingPairingCompletion: PendingConnectionPairingCompletion?
    /// 工作台横幅的「重新配对」要把用户直接带到扫码页，但扫码页由连接页持有并呈现：
    /// 横幅只能先打开这一页，再把一次性的请求交给它消费（#554）。
    @Published var pendingRepairRequest = false
    @Published var isSavingConnection = false
    @Published var isAddingConnectionProfile = false
    @Published var profileDisplayName = ""
    @Published var profileOperationID: String?
    var hostSwitchRequestID: UUID?
    @Published var pendingRemovalConfirmation: ConnectionCredentialRemovalConfirmation?
    @Published var isShowingAdvancedManualConnection = false
    @Published var localError: String?
    @Published var hostSwitchFailure: HostSwitchFailure?
    @Published var localErrorRoute: ConnectionProfileRoute?
    @Published var localOnboardingError: MappedPairingError?
    @Published var addComputerError: String?
    @Published var addComputerErrorRoute: ConnectionProfileRoute?
    @Published var addComputerOnboardingError: MappedPairingError?
    @Published var copyingConnectionProfileID: String?
    @Published var copiedConnectionProfileID: String?

    // 同一档案可能重连到新的安装实例。旧请求既不能覆盖新结果，也不能在切换那一帧显示。
    @Published private var computerVersion: (scope: ConnectionProbeScope, value: String)?

    func displayedComputerVersion(in store: AppStore) -> String? {
        guard let computerVersion, computerVersion.scope.canVerify(store) else { return nil }
        return computerVersion.value
    }

    func refreshComputerVersion(
        in store: AppStore,
        fetch: () async throws -> VersionResponse
    ) async {
        guard !Task.isCancelled else { return }
        let scope = ConnectionProbeScope(store)
        computerVersion = nil
        guard scope.canVerify(store), let profile = store.activeConnectionProfile,
              scope.host.profileID == profile.id, let expected = AppStore.normalizedInstallationID(profile.installationID),
              let response = try? await fetch(), !Task.isCancelled, scope.canVerify(store),
              AppStore.normalizedInstallationID(response.installationID) == expected else { return }
        let value = response.version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: \.isNewline) else { return }
        computerVersion = (scope, value)
    }

    // 设备首页线路行的探测状态放草稿里，Section 重建或旋转都不丢。
    // 结果记着属于哪台电脑：切换后不能拿 A 的路径和延迟冒充 B 的。
    @Published private(set) var activeRouteProbeID: UUID?
    var isProbingRoute: Bool { activeRouteProbeID != nil }
    var isManuallyProbingRoute: Bool { isProbingRoute && manualRouteProbeScope != nil }
    private var lanRouteObservation: DeviceLANRouteObservation?
    private var routeProbeTask: Task<Void, Never>?
    private var manualRouteProbeScope: ConnectionProbeScope?
    var measuredRouteGeneration: Int?
    var measuredStatusRevision: UInt64?
    @Published var tailcatRouteProbe: TailcatPathDiagnostic?
    @Published var fallbackRouteProbe: FallbackRouteProbe?
    @Published var routeProbeProfileID: String?
    var copyConnectionTask: Task<Void, Never>?
    var copyFeedbackTask: Task<Void, Never>?

    private var loadedProfileID: String?
    private var loadedEndpoint = ""
    private var loadedToken = ""

    /// SwiftUI 会先取消旧页的 .task 再调度新任务，但旧网络调用可能尚未退出。
    /// 新请求排在旧操作后；被更近请求取代的等待者不会再发起测量。
    func runRouteProbe(
        appStore: AppStore,
        sessionStore: SessionStore? = nil,
        manual: Bool = false,
        measure: @escaping @MainActor () async -> DeviceRouteMeasurement?
    ) async {
        guard !Task.isCancelled, manual || manualRouteProbeScope?.canVerifyAfterRouteChange(appStore) != true else {
            return
        }
        let scope = ConnectionProbeScope(appStore)
        let lanTarget = DeviceLANRouteProbeTarget(appStore)
        let id = UUID()
        let previous = routeProbeTask
        previous?.cancel()
        let task = Task { @MainActor in
            await previous?.value
            guard !Task.isCancelled, scope == ConnectionProbeScope(appStore),
                  lanTarget == nil || lanTarget == DeviceLANRouteProbeTarget(appStore) else { return }
            let revision = appStore.connectionStatusRevision
            let lanObservation = lanTarget.map {
                DeviceLANRouteObservation(
                    target: $0, statusRevision: revision,
                    connectedSocketGeneration: DeviceLANRouteObservation.liveSocketGeneration(sessionStore, appStore: appStore)
                )
            }
            guard let measurement = await measure(), !Task.isCancelled else { return }
            let measuredScope: ConnectionProbeScope
            let measuredRevision: UInt64
            switch measurement {
            case .tailcat(let result):
                guard let resultScope = result.scope, resultScope == ConnectionProbeScope(appStore) else { return }
                measuredScope = resultScope
                measuredRevision = result.statusRevision ?? revision
                tailcatRouteProbe = result.diagnostic
            case .fallback(let result):
                guard scope == ConnectionProbeScope(appStore),
                      lanObservation?.belongs(to: appStore) ?? true else { return }
                measuredScope = scope
                measuredRevision = revision
                lanRouteObservation = lanObservation
                fallbackRouteProbe = result
            }
            routeProbeProfileID = appStore.activeConnectionProfileID
            measuredRouteGeneration = measuredScope.routeGeneration
            measuredStatusRevision = measuredRevision
        }
        routeProbeTask = task
        manualRouteProbeScope = manual ? scope : nil
        activeRouteProbeID = id
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if activeRouteProbeID == id {
            routeProbeTask = nil
            manualRouteProbeScope = nil
            activeRouteProbeID = nil
        }
    }

    func currentLANRouteProbe(appStore: AppStore, sessionStore: SessionStore) -> FallbackRouteProbe? {
        guard !sessionStore.isNetworkUnavailable, sessionStore.connectionTermination == nil,
              let observation = lanRouteObservation, observation.belongs(to: appStore),
              let probe = fallbackRouteProbe else { return nil }
        // 在途探测后新连上的会话是更强的证据；已挂着的旧 socket 可能还没有发现掉线。
        if !probe.succeeded,
           let generation = DeviceLANRouteObservation.liveSocketGeneration(sessionStore, appStore: appStore),
           generation != observation.connectedSocketGeneration { return nil }
        // /healthz 不校验网关凭据，不能把验证失败的档案显示成已连接。
        return probe.succeeded && !appStore.connectionStatus.isConnected ? nil : probe
    }

    func setConnectionAttemptError(
        _ error: String?,
        route: ConnectionProfileRoute?,
        onboardingError: MappedPairingError? = nil,
        forAddComputer: Bool
    ) {
        if forAddComputer {
            addComputerError = error
            addComputerErrorRoute = error == nil ? nil : route
            addComputerOnboardingError = error == nil ? nil : onboardingError
        } else {
            localError = error
            hostSwitchFailure = nil
            localErrorRoute = error == nil ? nil : route
            localOnboardingError = error == nil ? nil : onboardingError
        }
    }

    func applyCommittedConnectionRefresh(
        didLoad: Bool,
        route: ConnectionProfileRoute?,
        forAddComputer: Bool,
        switchRequestID: UUID?,
        error: @autoclosure () -> String?
    ) {
        // 旧切换的首屏刷新可能晚于下一次切换失败，不能清除新失败行。
        guard switchRequestID == nil || hostSwitchRequestID == switchRequestID else { return }
        let message = didLoad || Task.isCancelled ? nil : error()
        setConnectionAttemptError(message, route: route, forAddComputer: forAddComputer)
    }

    func beginAddingComputer() {
        addComputerError = nil
        addComputerErrorRoute = nil
        addComputerOnboardingError = nil
        pendingPairingCompletion = nil
    }

    /// 旋转只重建页面，不会改变来源值，因此保留用户输入。外部连接切换或凭据更新时，
    /// 旧草稿已不再对应当前连接，必须重新载入并退出旧的编辑上下文。
    @discardableResult
    func reloadIfConnectionChanged(profileID: String?, endpoint: String, token: String) -> Bool {
        guard !didLoadInitialConnection ||
                loadedProfileID != profileID ||
                loadedEndpoint != endpoint ||
                loadedToken != token else {
            return false
        }

        didLoadInitialConnection = true
        loadedProfileID = profileID
        loadedEndpoint = endpoint
        loadedToken = token
        self.endpoint = endpoint
        self.token = token
        pendingManualConnectionIntent = nil
        isAddingConnectionProfile = false
        profileDisplayName = ""
        pendingRemovalConfirmation = nil
        isShowingAdvancedManualConnection = false
        localError = nil
        hostSwitchFailure = nil
        localErrorRoute = nil
        localOnboardingError = nil
        addComputerError = nil
        addComputerErrorRoute = nil
        addComputerOnboardingError = nil
        return true
    }
}

struct SettingsDestinationView: View {
    @EnvironmentObject private var appStore: AppStore
    @Environment(\.workbenchHasCompactTabBar) private var hasCompactTabBar
    @Environment(\.workbenchHasBottomTabBar) private var hasBottomTabBar
    @ObservedObject var navigation: SettingsNavigationState
    @ObservedObject var qrScannerPresentation: ConnectionQRCodeScannerPresentation
    let destination: SettingsDestination
    var usesDevicePath = false

    @AppStorage("agentd.developerMode") private var developerModeEnabled = false
    @AppStorage(AppLanguage.preferenceKey) private var appLanguageRawValue = AppLanguage.system.rawValue
    @AppStorage(VoiceInputProvider.storageKey) private var voiceInputProviderRawValue = VoiceInputProvider.resolved(rawValue: nil).rawValue
    @AppStorage(ComposerPermissionMode.defaultStorageKey) private var defaultPermissionModeID = ComposerPermissionMode.defaultMode.rawValue

    /// 紧凑 iPad 使用底部独立 Tab 栏时，系统顶部 Tab 栏在根页与二级页都保持隐藏；
    /// 否则从二级页 pop 回根页时，UIKit 会按根页默认的 `.automatic` 重新把系统顶栏显出来。
    /// iPhone 与使用系统底栏的旧版 iPadOS 紧凑宽度继续保持 `.automatic`；宽屏无 TabView，空操作。
    private var hidesTopTabBar: Bool {
        hasCompactTabBar && !hasBottomTabBar
    }

    var body: some View {
        destinationContent
            .toolbar(hidesTopTabBar ? .hidden : .automatic, for: .tabBar)
    }

    @ViewBuilder
    private var destinationContent: some View {
        switch destination {
        case .connection:
            ConnectionSettingsView(qrScannerPresentation: qrScannerPresentation, navigation: navigation)
        case .appearance:
            AppearanceView(profileID: appStore.activeHostScope.profileID)
        case .language:
            LanguageSettingsView(appLanguageRawValue: $appLanguageRawValue, voiceInputProviderRawValue: $voiceInputProviderRawValue)
        case .defaultModels:
            DefaultModelSettingsView()
        case .defaultPermissions:
            SettingsOptionListView(
                title: L10n.text("ui.default_permissions"),
                options: ComposerPermissionMode.standardModes,
                selection: Binding(
                    get: { ComposerPermissionMode.stored(defaultPermissionModeID) },
                    set: { defaultPermissionModeID = $0.rawValue }
                )
            )
        case .lockScreenApproval:
            LockScreenApprovalSettingsView()
        case .diagnostics:
            DiagnosticsAndSupportSettingsView(showsHistoryDiagnostics: developerModeEnabled)
        case .appDiagnostics:
            AppDiagnosticsSettingsView()
        case .doctor:
            DoctorView(showsHistoryDiagnostics: developerModeEnabled)
        case .support:
            LegalDocumentView(document: .support)
        case .community:
            if let contact = CommunityContact.bundled {
                CommunitySettingsView(contact: contact)
            }
        case .advanced:
            AdvancedDevelopmentSettingsView(developerModeEnabled: $developerModeEnabled)
        case .capabilities:
            CapabilitiesView()
        case .about:
            AboutAndLegalSettingsView()
        case .privacyPolicy:
            LegalDocumentView(document: .privacyPolicy)
        case .termsOfUse:
            LegalDocumentView(document: .termsOfUse)
        case .thirdPartyNotices:
            ThirdPartyNoticesView()
        case .managedConnection:
            ManagedConnectionSubscriptionView(qrScannerPresentation: qrScannerPresentation)
        case .managedConnectionDevices:
            ManagedConnectionDevicesView(qrScannerPresentation: qrScannerPresentation)
        case .addComputer:
            AddComputerView(qrScannerPresentation: qrScannerPresentation, navigation: navigation, usesDevicePath: usesDevicePath)
        case .speedTest:
            ConnectionSpeedTestView(transientPreferences: navigation.transientPreferences)
        case .tailcat:
            TailcatExperimentSettingsView()
        }
    }
}

/// Tab 与宽屏详情共享同一份设置路径和扫码状态，页面只根据入口调整标题和返回行为。
struct WorkbenchSettingsPage: View {
    @Environment(\.workbenchHasCompactTabBar) private var hasCompactTabBar
    @Environment(\.workbenchHasBottomTabBar) private var hasBottomTabBar
    @ObservedObject var navigation: SettingsNavigationState
    @ObservedObject var qrScannerPresentation: ConnectionQRCodeScannerPresentation
    let tab: CompactWorkbenchTab
    let usesCompactNavigation: Bool
    let onOpenDevices: () -> Void
    let onReturnToMe: () -> Void

    private var hidesTopTabBar: Bool {
        hasCompactTabBar && !hasBottomTabBar
    }

    var body: some View {
        Group {
            if tab == .devices {
                NavigationStack(path: $navigation.devicePath) {
                    ConnectionSettingsView(
                        qrScannerPresentation: qrScannerPresentation,
                        navigation: navigation,
                        isDevicesTab: true
                    )
                    .toolbar(hidesTopTabBar ? .hidden : .automatic, for: .tabBar)
                    .navigationDestination(for: SettingsDestination.self) { destination in
                        SettingsDestinationView(
                            navigation: navigation, qrScannerPresentation: qrScannerPresentation,
                            destination: destination, usesDevicePath: true
                        )
                    }

                }
            } else {
                SettingsView(
                    isInitialSetup: false,
                    showsDoneButton: false,
                    showsDeviceEntry: false,
                    onOpenDevices: onOpenDevices,
                    navigation: navigation,
                    qrScannerPresentation: qrScannerPresentation
                )
            }
        }
        .environmentObject(qrScannerPresentation)
        .environment(\.settingsUsesWorkbenchCanvas, true)
    }
}

enum DeviceRouteMeasurement {
    case tailcat(TailcatPathMeasurement)
    case fallback(FallbackRouteProbe)
}
