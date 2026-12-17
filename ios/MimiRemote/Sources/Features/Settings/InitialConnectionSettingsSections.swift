import AVFoundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 扫码 Cover 必须由当前真正显示的页面呈现；这个标识用来把同一个 presentation
/// 对象绑定到唯一一个还在被呈现层级里的宿主，避免多个 Cover 同时抢呈现。
enum ConnectionQRCodeScannerHost: String {
    case connectionSettings
    case addComputer
    case managedConnection
    case relaySubscription
}

@MainActor
final class ConnectionQRCodeScannerPresentation: ObservableObject {
    typealias SubmissionHandler = (
        _ rawValue: String,
        _ intent: ConnectionQRCodeScanIntent
    ) async -> QRCodeScannerSubmissionResult

    @Published var intent: ConnectionQRCodeScanIntent?
    /// 真实 Cover 生命周期：从呈现开始到系统 `onDismiss` 回调完成为止保持为 true。
    /// `dismiss()` 会立即清空 `intent` 以触发收起动画，但宿主视图必须等到 `didDismiss()` 后再切换。
    @Published private(set) var isCoverPresented = false
    @Published private(set) var isRequestingCameraAuthorization = false
    @Published private(set) var host: ConnectionQRCodeScannerHost = .connectionSettings
    @Published private(set) var managedConnectionHost: ConnectionQRCodeScannerHost?
    private var pendingManagedConnectionHost: ConnectionQRCodeScannerHost?
    private var pendingManagedConnectionAction: (() -> Void)?

    private let cameraAuthorizationStatus: () -> AVAuthorizationStatus
    private var submissionHandler: SubmissionHandler?
    private var manualConnectionHandler: ((ConnectionQRCodeScanIntent) -> Void)?
    private var dismissalHandler: (() -> Void)?

    init(cameraAuthorizationStatus: @escaping () -> AVAuthorizationStatus = {
        AVCaptureDevice.authorizationStatus(for: .video)
    }) {
        self.cameraAuthorizationStatus = cameraAuthorizationStatus
    }

    /// 只有 `host` 指向的宿主会真正呈现扫码页；其它页面拿到的绑定始终是 nil。
    func presentationBinding(
        for host: ConnectionQRCodeScannerHost
    ) -> Binding<ConnectionQRCodeScanIntent?> {
        Binding(
            get: { [weak self] in
                guard let self, self.host == host else {
                    return nil
                }
                return self.intent
            },
            set: { [weak self] newValue in
                guard let self, self.host == host else {
                    return
                }
                // Cover 关闭时 SwiftUI 写回 nil；新的呈现只允许经 request(_:from:) 进入。
                if newValue == nil {
                    self.intent = nil
                }
            }
        )
    }

    func request(
        _ requestedIntent: ConnectionQRCodeScanIntent,
        from host: ConnectionQRCodeScannerHost,
        onSubmit: SubmissionHandler? = nil,
        onChooseManualConnection: ((ConnectionQRCodeScanIntent) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        guard !isCoverPresented, !isRequestingCameraAuthorization else {
            return
        }

        self.host = host
        submissionHandler = onSubmit
        manualConnectionHandler = onChooseManualConnection
        dismissalHandler = onDismiss
        pendingManagedConnectionHost = nil
        pendingManagedConnectionAction = nil

        guard cameraAuthorizationStatus() == .notDetermined else {
            intent = requestedIntent
            isCoverPresented = true
            return
        }

        // 这里必须由 SettingsView 持有的引用对象承接回调。系统权限弹窗期间 Form
        // 可能重建 Section；若回调只写 Section 自己的 @State，结果会落到已经失效的
        // 视图实例上，首次扫码便不会继续展示 Sheet。
        isRequestingCameraAuthorization = true
        AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
            // 权限回调会早于系统弹窗的 dismiss 动画结束。若同一帧设置 sheet item，
            // UIKit 会拒绝新的 presenter，但绑定已经变成非 nil，SwiftUI 之后也不会
            // 再尝试。留出一个很短的系统过渡窗口，再提交唯一一次呈现状态。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                guard let self else {
                    return
                }
                self.isRequestingCameraAuthorization = false
                if self.intent == nil {
                    self.intent = requestedIntent
                    self.isCoverPresented = true
                }
            }
        }
    }

    func dismiss() {
        intent = nil
    }

    /// 扫码失败页的「开通托管连接」：关掉扫码页，由发起扫码的那一页推出开通页。
    func openManagedConnection(onDismiss action: (() -> Void)? = nil) {
        if let action {
            pendingManagedConnectionAction = action
            pendingManagedConnectionHost = nil
        } else {
            pendingManagedConnectionHost = host
            pendingManagedConnectionAction = nil
        }
        intent = nil
    }

    /// 扫码成功后需要同栈推出中转页时，只登记目标而不提前清空 `intent`，
    /// 让扫码页完整展示成功态并自然收起，在 `didDismiss()` 中再推出中转页。
    func scheduleManagedConnectionOnDismiss() {
        pendingManagedConnectionHost = host
    }

    /// 与扫码 Cover 同理，只让发起扫码的宿主页推出开通页。
    func managedConnectionBinding(for host: ConnectionQRCodeScannerHost) -> Binding<Bool> {
        Binding(
            get: { [weak self] in self?.managedConnectionHost == host },
            set: { [weak self] isPresented in
                guard let self, !isPresented, self.managedConnectionHost == host else { return }
                self.managedConnectionHost = nil
            }
        )
    }

    func chooseManualConnection(for intent: ConnectionQRCodeScanIntent) {
        manualConnectionHandler?(intent)
    }

    func submit(
        _ rawValue: String,
        intent: ConnectionQRCodeScanIntent
    ) async -> QRCodeScannerSubmissionResult {
        guard let submissionHandler else {
            return .rejected(L10n.text("ui.the_connection_was_not_completed_please_confirm_that"))
        }
        return await submissionHandler(rawValue, intent)
    }

    func didDismiss(from owner: ConnectionQRCodeScannerHost) {
        guard host == owner, isCoverPresented else { return }
        let finish = dismissalHandler
        let openManaged = pendingManagedConnectionAction
        let managedHost = pendingManagedConnectionHost
        submissionHandler = nil
        manualConnectionHandler = nil
        dismissalHandler = nil
        pendingManagedConnectionAction = nil
        pendingManagedConnectionHost = nil
        isCoverPresented = false
        finish?()
        // 关闭动画结束后才推出开通页；Cover 还在退场时推送，导航栈不会接受。
        if let openManaged {
            openManaged()
        } else if let managedHost {
            managedConnectionHost = managedHost
        }
    }
}

/// 设备链路拆成两页：设备首页负责日常管理，添加电脑是独立的一次性流程。
/// 两页共用同一份连接草稿和回调，避免安装引导、连接配置和日常管理各自演进出一套状态。
enum ConnectionSettingsSectionsMode: Equatable {
    case deviceHome
    case addComputer
}

// 首次连接流程按功能区拆出，主设置页只负责导航和页面编排。
struct InitialConnectionSettingsSections: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.deviceConnectionPhase) private var deviceConnectionPhase
    @Environment(\.settingsSheetDismiss) private var settingsSheetDismiss
    @Environment(\.enterWorkbenchFromInitialSetup) private var enterWorkbenchFromInitialSetup
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var tailcatController: TailcatExperimentController
    /// 只在托管入口可见时读取；快照测试不注入它，入口也不会显示。
    @EnvironmentObject private var managedConnectionEntitlementStore: ManagedConnectionEntitlementStore
    @ObservedObject var qrScannerPresentation: ConnectionQRCodeScannerPresentation
    @ScaledMetric(relativeTo: .body) private var profileTitlePointSize = 17.0
    @ScaledMetric(relativeTo: .subheadline) private var profileDetailPointSize = 15.0

    @ObservedObject var draft: ConnectionSettingsDraft
    let transientPreferences: SettingsTransientPreferences
    let mode: ConnectionSettingsSectionsMode

    private var endpoint: String {
        get { draft.endpoint }
        nonmutating set { draft.endpoint = newValue }
    }
    private var token: String {
        get { draft.token }
        nonmutating set { draft.token = newValue }
    }
    private var pendingManualConnectionIntent: ConnectionQRCodeScanIntent? {
        get { draft.pendingManualConnectionIntent }
        nonmutating set { draft.pendingManualConnectionIntent = newValue }
    }
    private var isSavingConnection: Bool {
        get { draft.isSavingConnection }
        nonmutating set { draft.isSavingConnection = newValue }
    }
    /// 系统相机扫码等外部链接正在配对（只在还没有任何电脑时发布，#728）。
    private var isOpeningPairingLink: Bool {
        sessionStore.pairingLinkAttempt == .connecting
    }
    private var isAddingConnectionProfile: Bool {
        get { draft.isAddingConnectionProfile }
        nonmutating set { draft.isAddingConnectionProfile = newValue }
    }
    private var profileDisplayName: String {
        get { draft.profileDisplayName }
        nonmutating set { draft.profileDisplayName = newValue }
    }
    private var profileOperationID: String? {
        get { draft.profileOperationID }
        nonmutating set { draft.profileOperationID = newValue }
    }
    private var pendingRemovalConfirmation: ConnectionCredentialRemovalConfirmation? {
        get { draft.pendingRemovalConfirmation }
        nonmutating set { draft.pendingRemovalConfirmation = newValue }
    }
    private var isShowingAdvancedManualConnection: Bool {
        get { draft.isShowingAdvancedManualConnection }
        nonmutating set { draft.isShowingAdvancedManualConnection = newValue }
    }
    private var localError: String? {
        get { draft.localError }
        nonmutating set {
            draft.localError = newValue
            draft.hostSwitchFailure = nil
            if newValue == nil {
                draft.localErrorRoute = nil
                draft.localOnboardingError = nil
            }
        }
    }
    /// 首次连接也渲染在设备页；连接尝试按页面用途写入对应错误，设备管理的迟到结果
    /// 仍写 localError，不能覆盖正在添加电脑时的粘贴或扫码反馈。
    private var connectionAttemptError: String? {
        get { showsAddComputerError ? draft.addComputerError : draft.localError }
        nonmutating set {
            setConnectionAttemptError(newValue, route: nil, onboardingError: nil, forAddComputer: showsAddComputerError)
        }
    }
    private var showsAddComputerError: Bool {
        mode == .addComputer || appStore.connectionProfiles.isEmpty
    }
    private func setConnectionAttemptError(
        _ error: String?,
        route: ConnectionProfileRoute? = nil,
        onboardingError: MappedPairingError? = nil,
        forAddComputer: Bool
    ) {
        draft.setConnectionAttemptError(error, route: route, onboardingError: onboardingError, forAddComputer: forAddComputer)
    }
    private var copyingConnectionProfileID: String? {
        get { draft.copyingConnectionProfileID }
        nonmutating set { draft.copyingConnectionProfileID = newValue }
    }
    private var copiedConnectionProfileID: String? {
        get { draft.copiedConnectionProfileID }
        nonmutating set { draft.copiedConnectionProfileID = newValue }
    }
    private var copyConnectionTask: Task<Void, Never>? {
        get { draft.copyConnectionTask }
        nonmutating set { draft.copyConnectionTask = newValue }
    }
    private var copyFeedbackTask: Task<Void, Never>? {
        get { draft.copyFeedbackTask }
        nonmutating set { draft.copyFeedbackTask = newValue }
    }

    let onRequestProfileRename: (ConnectionProfile) -> Void
    /// 手动表单只在添加电脑页渲染；设备首页上的扫码/重新配对回落到手动时，由外壳把那一页推出来。
    var onRequestManualConnection: (() -> Void)? = nil
    /// 配对或添加电脑提交成功后的导航收尾（由添加页自动返回上一层，或由独立设置 sheet 自动关闭）。
    var usesDevicePath = false
    var onPairingCompleted: ((PendingConnectionPairingCompletion) -> Void)? = nil
    /// 快照容器要的是确定的静态画面：探测结果带时间戳、spinner 取决于网络耗时，都不能进基线。
    /// 同时关掉进入页面时的连接状态核实，快照里的状态就是传入的状态。
    var probesRouteAutomatically = true

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Group {
            switch mode {
            case .deviceHome:
                deviceHomeSections(tokens: tokens)
            case .addComputer:
                addComputerSection(tokens: tokens)
            }
        }
        .settingsGroupRowStyle()
        .settingsStandardListRow()
        .alignmentGuide(.listRowSeparatorLeading) { _ in SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing }
        // 连接地址/Token 是高频编辑状态，放在这个小子树里，避免每次删字都重绘整个设置页。
        .onAppear(perform: loadInitialConnectionIfNeeded)
        // 横幅的「重新配对」先打开这一页，再在这里消费一次性请求。
        // task 不保证外层 sheet 已完成转场；扫码呈现必须经过实际交互验收。
        .task(id: draft.pendingRepairRequest) {
            guard draft.pendingRepairRequest else { return }
            draft.pendingRepairRequest = false
            guard mode == .deviceHome else { return }
            beginRepairingCurrentProfile()
        }
        // 外部链接由 App 层配对，这一页只显示进度和结果：开始时清掉上一轮反馈，
        // 失败原因写进本页错误行后立即消费，避免以后回到这一页又看到旧错误（#728）。
        .task(id: sessionStore.pairingLinkAttempt) {
            switch sessionStore.pairingLinkAttempt {
            case .idle:
                return
            case .connecting:
                setConnectionAttemptError(nil, route: nil, onboardingError: nil, forAddComputer: showsAddComputerError)
            case .failed(let message):
                setConnectionAttemptError(
                    message,
                    route: sessionStore.lastPairingLinkRoute,
                    onboardingError: sessionStore.lastPairingOnboardingError,
                    forAddComputer: showsAddComputerError
                )
                sessionStore.pairingLinkAttempt = .idle
            }
        }
        .onChange(of: appStore.activeConnectionProfileID) { _, _ in
            loadInitialConnectionIfNeeded()
        }
        .onChange(of: appStore.endpoint) { _, _ in
            loadInitialConnectionIfNeeded()
        }
        .onChange(of: appStore.token) { _, _ in
            loadInitialConnectionIfNeeded()
        }
        .onDisappear {
            copyConnectionTask?.cancel()
            copyFeedbackTask?.cancel()
            if mode == .deviceHome { draft.hostSwitchFailure = nil }
        }
        .task {
            // 根启动任务负责自动配对和提交；这里与它复用同一个探测 Task，只更新设置页提示，
            // 避免两个连接事务争抢后导致 bootstrap 提前返回。
            _ = await appStore.detectLocalAgent()
        }
        .task(id: automaticRouteProbeState) {
            await autoRefreshRouteProbeIfNeeded()
        }
        .task(id: appStore.activeHostScope) {
            await preflightConnectionIfNeeded()
        }
    }

    /// 设备首页是用户看连接状态的地方，进入时重新核实，而不是展示上一次探测留下的结论。
    private func preflightConnectionIfNeeded() async {
        guard probesRouteAutomatically, mode == .deviceHome,
              deviceConnectionPhase == .settled, appStore.isConfigured,
              devicePresentation.terminalExplanation == nil else { return }
        sessionStore.lastPairingLinkRoute = nil
        _ = await appStore.preflightConnection()
    }

    private var automaticRouteProbeState: DeviceRouteProbeState {
        DeviceRouteProbeState(appStore: appStore, presentation: devicePresentation)
    }

    private var usesLANDeviceProbe: Bool { DeviceLANRouteProbeTarget(appStore) != nil }

    private var automaticLANRouteProbeTarget: DeviceLANRouteProbeTarget? {
        guard probesRouteAutomatically, scenePhase == .active, deviceConnectionPhase == .settled,
              appStore.isConfigured, !automaticRouteProbeState.waitsForConnection else { return nil }
        return DeviceLANRouteProbeTarget(appStore)
    }

    /// 切到这台电脑就该直接看到延迟，不必先点刷新；30 秒内已有结果就不重复打扰网络。
    private func autoRefreshRouteProbeIfNeeded() async {
        guard probesRouteAutomatically, mode == .deviceHome, appStore.isConfigured,
              !usesLANDeviceProbe else { return }
        // 新鲜度按电脑判断：上一台电脑 10 秒前测过，不等于这一台不用测。
        guard !automaticRouteProbeState.waitsForConnection else { return }
        if routeProbeBelongsToActiveProfile && !(appStore.connectionStatus.isConnected && routeProbeFailed) {
            let lastCheckedAt = appStore.isTailcatExperimentModeEnabled
                ? draft.tailcatRouteProbe?.checkedAt
                : draft.fallbackRouteProbe?.checkedAt
            if let lastCheckedAt, Date().timeIntervalSince(lastCheckedAt) < 30 {
                return
            }
        }
        await refreshRouteProbe()
    }

    /// 设备首页显示当前电脑、运行版本、连接状态和线路。
    /// 一台都没存过时这一页就是添加流程本身，不让新用户先去找右上角的加号。
    @ViewBuilder
    private func deviceHomeSections(tokens: ThemeTokens) -> some View {
        let model = appStore.connectionProfileSettingsModel

        if let current = model.current {
            currentComputerSection(current, tokens: tokens)
                .task(id: automaticLANRouteProbeTarget) {
                    guard automaticLANRouteProbeTarget != nil else { return }
                    await DeviceLANRouteProbeTarget.pollWhileVisible { await refreshRouteProbe() }
                }
            otherComputersSection(model.others, ownsPresentation: false)
        } else if !model.others.isEmpty {
            // 忘记当前电脑后仍会留下已保存的其它电脑；此时由这一组承接确认弹窗。
            // 没有当前电脑卡片可挂错误行，外部链接配对失败等本页反馈单独成组显示（#959）。
            if let message = localError.map({
                ConnectionFailureGuidance.friendlyMessage(
                    from: $0,
                    route: draft.localErrorRoute ?? sessionStore.lastPairingLinkRoute,
                    activeTermination: nil,
                    tailcatExperimentEnabled: false,
                    hasActiveMimiEntitlement: managedConnectionEntitlementStore.hasActiveEntitlement
                )
            }) {
                Section {
                    connectionErrorMessageRow(message, tokens: tokens)
                }
                .settingsGroupRowStyle()
            }
            otherComputersSection(model.others, ownsPresentation: true)
        } else {
            firstConnectionGuideSections(tokens: tokens)

#if DEBUG
            // 调试入口只在还没有任何电脑时出现，不混在日常设备管理里。
            Section {
                Button {
                    appStore.enterDebugWorkbenchWithoutPairing()
                } label: {
                    ConnectionRowLabel(title: L10n.text("ui.debug_enter_the_workbench"), systemImage: "wrench.and.screwdriver")
                }
                .accessibilityIdentifier("settings.debugEnterWorkbench")
            } header: {
                SettingsGroupHeader()
            }
            .settingsGroupRowStyle()
#endif
        }
    }

    /// 当前电脑、连接状态和连接方式过去是三个分组，回答的却是同一个问题。
    /// 首行只做设备识别，其下显示电脑报告的版本、线路、配置与诊断。
    private func currentComputerSection(
        _ item: ConnectionProfileSettingsItem,
        tokens: ThemeTokens
    ) -> some View {
        connectionPresentationSection {
            currentComputerRow(item)
                .task(id: automaticRouteProbeState) {
                    guard probesRouteAutomatically, devicePresentation.status.isConnected,
                          !automaticRouteProbeState.waitsForConnection else { return }
                    await draft.refreshComputerVersion(in: appStore) {
                        try await appStore.client().version(timeout: 3)
                    }
                }

            if copiedConnectionProfileID == item.id {
                // 访问码提醒只在真正复制的那一刻出现，不再常驻设备首页。
                Text(L10n.text("ui.connection_info_copy_security_notice"))
                    .font(themeStore.uiFont(.footnote))
                    .foregroundStyle(tokens.secondaryText)
                    .settingsRow(.descriptive)
                    .accessibilityIdentifier("settings.profile.copyNotice")
            }

            connectionDiagnosisRow(displayErrorDiagnosis, tokens: tokens)

            if devicePresentation.status.isConnected, let version = draft.displayedComputerVersion(in: appStore) {
                ConnectionRowLabel(title: L10n.text("ui.computer_version"), value: version, systemImage: "info.circle")
                    .accessibilityIdentifier("settings.connection.computerVersion")
                    .settingsStandardListRow()
            }
            routeStatusRow(tokens: tokens)
            connectionMethodRows(tokens: tokens)

            NavigationLink(value: SettingsDestination.speedTest) {
                ConnectionRowLabel(
                    title: L10n.text("ui.connection_diagnostics"),
                    value: connectionDiagnosticsSummary,
                    systemImage: "stethoscope"
                )
            }
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.connectionSpeedTest")
        } header: {
            SettingsGroupHeader(title: L10n.text("ui.current_mac"), showsDivider: false)
        } footer: {
            EmptyView()
        }
    }

    /// 线路行：切到这台电脑就能直接看到走哪条路、多少延迟，并原地刷新。
    private func routeStatusRow(tokens: ThemeTokens) -> some View {
        RouteStatusRow(
            value: devicePresentation.pendingRouteTitle ?? routeProbeSummary,
            isFailed: !devicePresentation.isConnecting && routeProbeFailed,
            isBusy: !devicePresentation.isConnecting && (
                usesLANDeviceProbe ? draft.isManuallyProbingRoute : draft.isProbingRoute
            ),
            isEnabled: appStore.isConfigured && !devicePresentation.isConnecting
        ) {
            Task { await refreshRouteProbe(reconnectIfNeeded: true) }
        }
    }

    /// 只承认为当前电脑探测出的结果；持久化的 Tailcat 历史和上一台电脑的结果都不算。
    private var routeProbeBelongsToActiveProfile: Bool {
        if usesLANDeviceProbe { return currentLANRouteProbe != nil }
        return draft.routeProbeProfileID != nil
            && draft.routeProbeProfileID == appStore.activeConnectionProfileID
            && draft.measuredRouteGeneration == appStore.connectionGeneration
            && !(appStore.connectionStatus.isConnected && measuredRouteFailed
                && draft.measuredStatusRevision != appStore.connectionStatusRevision)
    }

    private var routeProbeFailed: Bool {
        routeProbeBelongsToActiveProfile && measuredRouteFailed
    }

    private var measuredRouteFailed: Bool {
        if appStore.isTailcatExperimentModeEnabled {
            return draft.tailcatRouteProbe.map(ConnectionRouteFormatting.isFailure) ?? false
        }
        return draft.fallbackRouteProbe.map { !$0.succeeded } ?? false
    }

    /// 首页线路行只写「直连/中转 · 延迟」，保证放进一行；HTTP 耗时、DERP 区域和探测时间在「连接方式」页。
    private var routeProbeSummary: String {
        guard routeProbeBelongsToActiveProfile else {
            return L10n.text("ui.route_not_probed")
        }
        if appStore.isTailcatExperimentModeEnabled {
            guard let diagnostic = draft.tailcatRouteProbe else {
                return L10n.text("ui.route_not_probed")
            }
            return ConnectionRouteFormatting.briefSummary(diagnostic)
        }
        guard let probe = draft.fallbackRouteProbe else {
            return L10n.text("ui.route_not_probed")
        }
        return ConnectionRouteFormatting.briefSummary(probe)
    }

    /// Tailcat 走 disco-ping + health 计时（controller 持久化历史）；
    /// 回退线路走 tailscaleNetworkPath + 同样的 health 计时，两边口径一致。
    private func refreshRouteProbe(reconnectIfNeeded: Bool = false) async {
        await draft.runRouteProbe(appStore: appStore, sessionStore: sessionStore, manual: reconnectIfNeeded) {
            if appStore.isTailcatExperimentModeEnabled {
                return await tailcatController.refreshPathDiagnostic(
                    appStore: appStore,
                    reconnectIfNeeded: reconnectIfNeeded
                ).map(DeviceRouteMeasurement.tailcat)
            }
            guard appStore.isConfigured, let client = try? appStore.client() else { return nil }
            if usesLANDeviceProbe {
                return await FallbackRouteProbe.measureLAN {
                    _ = try await client.health(timeout: 5)
                }.map(DeviceRouteMeasurement.fallback)
            }
            return await FallbackRouteProbe.measure(using: client, appStore: appStore).map(DeviceRouteMeasurement.fallback)
        }
    }

    /// 其它电脑和添加电脑回答的是同一个问题：「还能连哪台」。合成一组：已保存的电脑在上，
    /// 末行是添加电脑，像 Wi-Fi 列表末尾的「其他…」。已经存过电脑时添加是低频操作，
    /// 首页只留一个入口；扫码、粘贴、安装说明和手动地址都在添加电脑页。
    /// 切换前先验证、扫码失败保留当前电脑这类机制说明不再常驻脚注。
    @ViewBuilder
    private func otherComputersSection(
        _ items: [ConnectionProfileSettingsItem],
        ownsPresentation: Bool
    ) -> some View {
        let header = SettingsGroupHeader(
            title: L10n.text("ui.other_computers"),
            showsDivider: !ownsPresentation
        )

        let rows = Group {
            ForEach(items) { item in
                otherComputerRow(item)
                if let failure = draft.hostSwitchFailure, failure.targetProfileID == item.id {
                    HostSwitchFailureInlineRow(failure: failure)
                }
            }
            if sessionStore.isConnectionSwitchInProgress {
                Button {
                    sessionStore.cancelConnectionSwitch()
                } label: {
                    ConnectionRowLabel(title: L10n.text("ui.cancel_computer_switch"), systemImage: "xmark.circle")
                }
                .settingsStandardListRow()
                .accessibilityIdentifier("settings.profile.cancelSwitch")
            }
            addComputerEntryRow
        }

        if ownsPresentation {
            connectionPresentationSection {
                rows
            } header: {
                header
            } footer: {
                EmptyView()
            }
        } else {
            Section {
                rows
            } header: {
                header
            }
            .settingsGroupRowStyle()
        }
    }

    private func currentComputerRow(_ item: ConnectionProfileSettingsItem) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)

        return HStack(
            alignment: dynamicTypeSize.isAccessibilitySize ? .firstTextBaseline : .center,
            spacing: SettingsLayoutMetrics.iconSpacing
        ) {
            computerGlyph(item)

            VStack(alignment: .leading, spacing: 5) {
                // 名称和状态各占一行起点，窄屏或大字号下允许完整换行。
                // 线路、连接方式、诊断都是它下面的单行功能行，不再挤进这一块（#575）。
                computerNameText(item, tokens: tokens)

                HStack(spacing: 6) {
                    computerSubtitle(
                        item,
                        state: devicePresentation.title,
                        stateTint: statusColor
                    )
                    .font(themeStore.uiFont(size: profileDetailPointSize))
                    .fixedSize(horizontal: false, vertical: true)

                    if devicePresentation.isConnecting {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            profileMenu(item)
        }
        .padding(.vertical, 12)
        .frame(minHeight: SettingsLayoutMetrics.deviceRowHeight)
        .alignmentGuide(.listRowSeparatorLeading) { _ in SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.profile.\(item.id)")
    }

    private func otherComputerRow(_ item: ConnectionProfileSettingsItem) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)
        // 大字号下动作换到下一行，保证名称仍有完整阅读宽度。
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))

        return layout {
            HStack(
                alignment: dynamicTypeSize.isAccessibilitySize ? .firstTextBaseline : .center,
                spacing: SettingsLayoutMetrics.iconSpacing
            ) {
                computerGlyph(item)

                VStack(alignment: .leading, spacing: 5) {
                    computerNameText(item, tokens: tokens)

                    // 没有实际检测过就只能说「已保存」；没连接不等于确认离线。
                    computerSubtitle(
                        item,
                        state: L10n.text("ui.computer_saved"),
                        stateTint: tokens.secondaryText
                    )
                    .font(themeStore.uiFont(size: profileDetailPointSize))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 0) {
                if profileOperationID == item.id {
                    // 先验证再切换：验证期间这台电脑还不是当前电脑。
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text(L10n.text("ui.verifying_connection"))
                            .font(themeStore.uiFont(size: profileDetailPointSize))
                            .foregroundStyle(tokens.secondaryText)
                    }
                    .frame(minHeight: 44)
                } else {
                    // 列表里只连一台：点它是把当前电脑换成这台，文案直说「切换」。
                    // 画成描边小胶囊：只有一个粗体词时读起来像标签，不像按钮；
                    // 不用填充，填充底色已经留给「当前电脑」这类选中状态。
                    // 另一台还在验证时可以直接改选这台，新选择取代旧的（#801）。
                    let isSwitchDisabled = isSavingConnection
                        || (profileOperationID != nil && !sessionStore.isConnectionSwitchInProgress)
                    Button {
                        Task { await switchConnectionProfile(id: item.id) }
                    } label: {
                        Text(L10n.text("ui.switch_computer"))
                            .font(themeStore.uiFont(size: profileDetailPointSize, weight: .medium))
                            .foregroundStyle(tokens.accent)
                            .padding(.horizontal, SettingsChoiceMetrics.capsuleHorizontalPadding)
                            .padding(.vertical, 5)
                            .frame(minHeight: 32)
                            .overlay(Capsule().strokeBorder(tokens.groupRule, lineWidth: 1))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(isSwitchDisabled ? 0.45 : 1)
                    .disabled(isSwitchDisabled)
                    .accessibilityIdentifier("settings.profile.switch.\(item.id)")
                }

                profileMenu(item)
            }
            .padding(.leading, dynamicTypeSize.isAccessibilitySize ? SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing : 0)
        }
        // 与当前电脑行同一行高，两组电脑行节奏一致。
        .padding(.vertical, 12)
        .frame(minHeight: SettingsLayoutMetrics.deviceRowHeight)
        .alignmentGuide(.listRowSeparatorLeading) { _ in SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.profile.\(item.id)")
    }

    private var currentLANRouteProbe: FallbackRouteProbe? {
        draft.currentLANRouteProbe(appStore: appStore, sessionStore: sessionStore)
    }

    private var devicePresentation: DeviceConnectionPresentation {
        DeviceConnectionPresentation(
            appStore: appStore, sessionStore: sessionStore, phase: deviceConnectionPhase,
            lanRouteProbe: mode == .deviceHome ? currentLANRouteProbe : nil
        )
    }

    private func computerGlyph(_ item: ConnectionProfileSettingsItem) -> some View {
        // 平台图标用品牌原色：彩虹苹果、四色 Windows、黑白橙 Tux 一眼就能分出电脑，
        // 比统一染成图标色更容易识别。只有未知平台的通用电脑轮廓继承设置行的图标色。
        HostPlatformGlyph(
            kind: item.profile.hostPlatform.iconKind,
            size: SettingsLayoutMetrics.symbolPointSize
        )
        .foregroundStyle(themeStore.tokens(for: colorScheme).settingsIconTint)
        .frame(width: SettingsLayoutMetrics.iconSlot, height: SettingsLayoutMetrics.iconSlot)
        .alignmentGuide(.firstTextBaseline) { [titleSize = profileTitlePointSize] dimensions in
            dimensions.height / 2 + titleSize * 0.36
        }
        .accessibilityHidden(true)
    }

    private func computerNameText(
        _ item: ConnectionProfileSettingsItem,
        tokens: ThemeTokens
    ) -> some View {
        Text(item.profile.displayName)
            .font(themeStore.uiFont(size: profileTitlePointSize, weight: .semibold))
            .foregroundStyle(tokens.primaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 副标题只承担识别与状态，地址留给连接诊断页，不在日常页面展示截断的原始地址。
    private func computerSubtitle(
        _ item: ConnectionProfileSettingsItem,
        state: String,
        stateTint: Color
    ) -> Text {
        let tokens = themeStore.tokens(for: colorScheme)
        let stateText = Text(state).fontWeight(item.isCurrent ? .medium : .regular).foregroundStyle(stateTint)
        guard let platformName = item.profile.hostPlatform.displayName else {
            return stateText
        }
        return Text("\(platformName) · ").foregroundStyle(tokens.secondaryText) + stateText
    }

    /// 重命名、查看连接信息和移除都属于低频管理动作，收进「更多」而不是摆在行里。
    private func profileMenu(_ item: ConnectionProfileSettingsItem) -> some View {
        Menu {
            // 图标按钮看不出复制的是地址还是含访问码的完整信息，这里用明确的操作名。
            Button {
                copyConnectionInfo(for: item.profile)
            } label: {
                Label(L10n.text("ui.copy_connection_info"), systemImage: "doc.on.doc")
            }
            .disabled(copyingConnectionProfileID != nil)
            .accessibilityHint(L10n.text("ui.connection_info_copy_security_notice"))
            .accessibilityIdentifier("settings.profile.copy.\(item.id)")

            Button(L10n.text("ui.rename")) {
                localError = nil
                onRequestProfileRename(item.profile)
            }
            .accessibilityIdentifier("settings.profile.rename.\(item.id)")

            if item.isCurrent {
                Button(L10n.text("ui.scan_the_qr_code_again_to_pair")) {
                    beginRepairingCurrentProfile()
                }
                .accessibilityIdentifier("settings.connection.repairQRCode")
                Divider()
                Button(L10n.text("ui.forget_this_mac"), role: .destructive) {
                    pendingRemovalConfirmation = .forgettingCurrent(item.profile)
                }
                .accessibilityIdentifier("settings.connection.forget")
            } else {
                Button(L10n.text("ui.delete"), role: .destructive) {
                    pendingRemovalConfirmation = .deletingSavedProfile(item.profile)
                }
                .accessibilityIdentifier("settings.profile.delete.\(item.id)")
            }
        } label: {
            // 图标贴右，与相邻行的导航箭头落在同一列；44pt 命中区向左延伸（#563）。
            Image(systemName: "ellipsis.circle")
                .font(.system(size: SettingsLayoutMetrics.symbolPointSize, weight: .regular))
                .foregroundStyle(themeStore.tokens(for: colorScheme).secondaryText)
                .frame(width: 44, height: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .disabled(isSavingConnection || profileOperationID != nil)
        .accessibilityLabel(L10n.format("ui.manage_value", item.profile.displayName))
    }

    /// 连接方式在配对那一刻就由链接决定了（想换局域网就得用局域网链接重新配对），
    /// 所以这里只展示当前方式，不提供切换；高级配置在行内导航的 Tailcat 页里。
    @ViewBuilder
    private func connectionMethodRows(tokens: ThemeTokens) -> some View {
        // 先是连接方式，再是它下面的中转：中转只对内置连接有意义，顺序要体现这层从属关系。
        if appStore.isConfigured {
            NavigationLink(value: SettingsDestination.tailcat) {
                ConnectionRowLabel(
                    title: L10n.text("ui.connection_method"),
                    value: currentConnectionMethodTitle,
                    systemImage: "point.3.connected.trianglepath.dotted"
                )
            }
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.connection.tailcat")
        }

        NavigationLink(value: SettingsDestination.managedConnectionDevices) {
            ConnectionRowLabel(
                title: L10n.text("ui.relay_service_title"),
                value: ManagedConnectionDevicesView.currentRelayTitle(
                    route: currentConnectionRoute,
                    savedChoice: tailcatController.relayServiceChoice(profileID: appStore.activeConnectionProfileID ?? ""),
                    freeChoice: tailcatController.lastFreeRelayChoice(profileID: appStore.activeConnectionProfileID ?? "")
                ),
                systemImage: "network"
            )
        }
        .settingsStandardListRow()
        .accessibilityIdentifier("settings.connection.managedConnection")
    }

    private var currentConnectionRoute: ConnectionProfileRoute? {
        ManagedConnectionDevicesView.currentRoute(
            profileRoute: appStore.activeConnectionProfile?.connectionRoute,
            tailcatEnabled: tailcatController.isEnabled, tailcatState: tailcatController.state,
            fallbackRoute: appStore.savedFallbackConnectionRoute
        )
    }

    private var currentConnectionMethodTitle: String {
        ManagedConnectionDevicesView.connectionMethodTitle(route: currentConnectionRoute)
    }

    /// 设备首页的添加入口：一行推进添加电脑页，那一页再给扫码主按钮和粘贴。
    private var addComputerEntryRow: some View {
        NavigationLink(value: SettingsDestination.addComputer) {
            ConnectionRowLabel(
                title: L10n.text("ui.add_mac"),
                systemImage: "plus.circle"
            )
        }
        .settingsStandardListRow()
        .accessibilityIdentifier("settings.connection.otherAddMethods")
    }

    /// 首页只说明上一次诊断的结论和时间，不让旧结果冒充当前在线状态。
    private var connectionDiagnosticsSummary: String {
        guard let report = appStore.lastConnectionTestReport else {
            return L10n.text("ui.diagnostics_have_not_been_run_yet")
        }
        let outcome = report.failedStage == nil
            ? L10n.text("ui.diagnostics_last_check_passed")
            : L10n.text("ui.diagnostics_last_check_failed")
        // 首页只放得下一行：当天写时刻、昨天写「昨天」、更早写月/日，完整时间在诊断页。
        return "\(outcome) · \(ConnectionRouteFormatting.compactTimeText(report.startedAt))"
    }

    /// Mac Catalyst 上本机助手可以免扫码直连；检测到时在扫码按钮上方说明。
    @ViewBuilder
    private func localAgentDetectionRow(tokens: ThemeTokens) -> some View {
#if targetEnvironment(macCatalyst)
        if appStore.localAgentDetected {
            VStack(alignment: .leading, spacing: 5) {
                Label(
                    appStore.isUsingLocalConnection ? L10n.text("ui.directly_connected_through_local_assistant") : L10n.text("ui.assistant_has_been_detected_on_this_mac"),
                    systemImage: "checkmark.circle.fill"
                )
                .font(themeStore.uiFont(.body, weight: .semibold))
                .foregroundStyle(tokens.success)
                if !appStore.isConfigured {
                    Text(localAgentPairingHint)
                        .font(themeStore.uiFont(.footnote))
                        .foregroundStyle(themeStore.tokens(for: colorScheme).secondaryText)
                }
            }
            .padding(.vertical, 2)
        }
#endif
    }

    /// 添加电脑是一次性流程：扫码是唯一主操作，安装指引与手动地址都排在它下面。
    private func addComputerSection(tokens: ThemeTokens) -> some View {
        connectionPresentationSection {
            localAgentDetectionRow(tokens: tokens)
            // 扫码是唯一主按钮；粘贴是它旁边的次级图标按钮，两者同一行等高。
            ConnectionPrimaryActionsLayout(layoutDirection: layoutDirection) {
                Button(action: beginScanningHost) {
                    ConnectionActionLabel(
                        title: L10n.text("ui.scan_qr_code_on_computer"),
                        systemImage: "qrcode.viewfinder",
                        isBusy: qrScannerPresentation.isRequestingCameraAuthorization,
                        busyTint: tokens.primaryActionForeground
                    )
                    .frame(maxHeight: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(tokens.primaryAction)
                .controlSize(.large)
                .accessibilityIdentifier("settings.connection.scanQRCode")
                .foregroundStyle(tokens.primaryActionForeground)

                Button(action: pasteConnectionInfo) {
                    Image(systemName: "clipboard")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(tokens.secondaryText)
                .controlSize(.regular)
                .accessibilityLabel(L10n.text("ui.paste_connection_info"))
                .accessibilityHint(L10n.text("ui.paste_connection_info_hint"))
                .help(L10n.text("ui.paste_connection_info"))
                .accessibilityIdentifier("settings.connection.pasteConnectionInfo")
            }
            .disabled(isSavingConnection || qrScannerPresentation.isRequestingCameraAuthorization)
            // 不覆盖 buttonBorderShape：沿用系统给 bordered 按钮的默认外形，
            // 和连接诊断、手动连接里的按钮保持同一套圆角。
            .padding(.top, SettingsLayoutMetrics.rowHorizontalInset)
            .padding(.bottom, 8)
            .listRowSeparator(.hidden)

            // 扫码或粘贴失败时，错误紧贴在触发它的按钮下面。只认这次操作自己的反馈，
            // 当前那台电脑的全局错误不属于这一页。手动表单展开时改由表单自己渲染，
            // 两处不会同时出现，也不会有第二条同标识的元素干扰既有 UI 测试。
            if !isShowingAdvancedManualConnection {
                connectionErrorMessageRow(addComputerErrorMessage, tokens: tokens)
            }

            if appStore.connectionProfiles.isEmpty {
                // 新用户扫不到码通常是因为电脑端还没装，先把这一步说清楚。
                Text(L10n.text("ui.install_guide_hint"))
                    .font(themeStore.uiFont(.footnote))
                    .foregroundStyle(tokens.secondaryText)
                    .settingsRow(.descriptive)
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("settings.connection.installHint")
            }

            HostInstallationSetupView(transientPreferences: transientPreferences)
            manualConnectionRow(tokens: tokens)
        } header: {
            SettingsGroupHeader(title: L10n.text("ui.add_mac"), showsDivider: false)
        } footer: {
            Text(connectionSectionFooter)
                .settingsSectionFooterStyle()
        }
    }

    /// 一台电脑都没有时，这一页就是第一次上手的全部说明（#554）：先说电脑上要准备什么，
    /// 再说二维码在电脑上哪里打开，最后才是扫码。扫码排在第一位时，用户会去扫一个此刻还不存在的码。
    /// Mac App 不显示地址和访问码，DMG 用户扫不了码时唯一能走的是「复制配对链接 → 粘贴」，
    /// 所以粘贴在这里是写明文字的次按钮，而不是只有图标；地址 + 访问码收在最后一行。
    @ViewBuilder
    private func firstConnectionGuideSections(tokens: ThemeTokens) -> some View {
        // 新用户可能先点了兑换链接：告诉他结果和下一步，配对后工作台会接着带他走完。
        if managedConnectionEntitlementStore.isRedemptionEntitlement {
            Section {
                Label(L10n.text("ui.managed_redemption_first_connection"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(tokens.success)
                    .accessibilityIdentifier("settings.firstConnection.redeemed")
            }
            .settingsGroupRowStyle()
        } else if let message = managedConnectionEntitlementStore.redemptionErrorMessage {
            Section {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(tokens.warning)
            }
            .settingsGroupRowStyle()
        }
        // 系统相机外链唤起或扫码失败时，用户往往停在页面顶部（尤其步骤 1 展开时）；
        // 在顶部直接给出进度与错误反馈及重试入口，避免把反馈埋在两屏之外的步骤 3。
        if isOpeningPairingLink {
            Section {
                HStack(spacing: SettingsLayoutMetrics.iconSpacing) {
                    ProgressView()
                        .frame(width: SettingsLayoutMetrics.iconSlot)
                    Text(L10n.text("ui.connecting"))
                        .font(themeStore.uiFont(.body))
                        .foregroundStyle(tokens.primaryText)
                }
                .settingsRow()
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.firstConnection.connecting")
            }
            .settingsGroupRowStyle()
        } else if let message = addComputerErrorMessage, !isShowingAdvancedManualConnection {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(tokens.warning)
                        .font(themeStore.uiFont(.footnote))
                        .fixedSize(horizontal: false, vertical: true)
                    Button(action: beginScanningHost) {
                        ConnectionActionLabel(
                            title: L10n.text("ui.scan_qr_code_on_computer"),
                            systemImage: "qrcode.viewfinder",
                            isBusy: qrScannerPresentation.isRequestingCameraAuthorization,
                            busyTint: tokens.primaryActionForeground
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(tokens.primaryAction)
                    .foregroundStyle(tokens.primaryActionForeground)
                    .controlSize(.regular)
                    .disabled(isSavingConnection || qrScannerPresentation.isRequestingCameraAuthorization)
                    .accessibilityIdentifier("settings.firstConnection.errorScanQRCode")

                    if case .openURL(let fixURL) = draft.addComputerOnboardingError?.action {
                        Link(destination: fixURL.url) {
                            ConnectionActionLabel(
                                title: L10n.text("ui.pairing_onboarding_open_guide"),
                                systemImage: "arrow.up.right"
                            )
                        }
                        .buttonStyle(.bordered)
                        .tint(tokens.secondaryText)
                        .foregroundStyle(tokens.primaryText)
                        .controlSize(.regular)
                        .accessibilityIdentifier("settings.firstConnection.errorGuide")
                    }

                    if let enterWorkbenchFromInitialSetup {
                        Button(action: enterWorkbenchFromInitialSetup) {
                            ConnectionActionLabel(
                                title: L10n.text("ui.connect_later"),
                                systemImage: "rectangle.grid.2x2"
                            )
                        }
                        .buttonStyle(.bordered)
                        .tint(tokens.secondaryText)
                        .foregroundStyle(tokens.primaryText)
                        .controlSize(.regular)
                        .accessibilityIdentifier("settings.firstConnection.errorEnterWorkbench")
                    }
                }
                .settingsRow(.descriptive)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.firstConnection.errorBanner")
            }
            .settingsGroupRowStyle()
        }
        Section {
            FirstConnectionAssistantGuideRow()

            HostInstallationSetupView(transientPreferences: transientPreferences)
        } header: {
            FirstConnectionStepHeader(
                step: 1,
                title: L10n.text("ui.first_connection_step_prepare"),
                intro: L10n.text("ui.first_connection_intro")
            )
        } footer: {
            Text(L10n.text("ui.first_connection_codex_note"))
                .lineSpacing(2)
                .settingsSectionFooterStyle()
        }
        .settingsGroupRowStyle()

        Section {
            Text(L10n.text("ui.first_connection_open_qr_detail"))
                .settingsDetailFont()
                .lineSpacing(3)
                .foregroundStyle(tokens.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 14)
                .settingsRow()
                .accessibilityIdentifier("settings.firstConnection.openQRCode")
        } header: {
            FirstConnectionStepHeader(step: 2, title: L10n.text("ui.first_connection_step_open_qr"))
        }
        .settingsGroupRowStyle()

        connectionPresentationSection {
            localAgentDetectionRow(tokens: tokens)

            VStack(spacing: 10) {
                Button(action: beginScanningHost) {
                    ConnectionActionLabel(
                        title: isOpeningPairingLink
                            ? L10n.text("ui.connecting")
                            : L10n.text("ui.scan_qr_code_on_computer"),
                        systemImage: "qrcode.viewfinder",
                        isBusy: qrScannerPresentation.isRequestingCameraAuthorization || isOpeningPairingLink,
                        busyTint: tokens.primaryActionForeground
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(tokens.primaryAction)
                .controlSize(.large)
                .foregroundStyle(tokens.primaryActionForeground)
                .accessibilityIdentifier("settings.connection.scanQRCode")

                Button(action: pasteConnectionInfo) {
                    ConnectionActionLabel(
                        title: L10n.text("ui.paste_pairing_link"),
                        systemImage: "doc.on.clipboard"
                    )
                }
                // 与安装说明里的分享按钮同一种次按钮：中性底、正文色文字。
                .buttonStyle(.bordered)
                .tint(tokens.secondaryText)
                .foregroundStyle(tokens.primaryText)
                .controlSize(.large)
                .accessibilityHint(L10n.text("ui.paste_connection_info_hint"))
                .accessibilityIdentifier("settings.connection.pasteConnectionInfo")
            }
            .disabled(
                isSavingConnection || isOpeningPairingLink || qrScannerPresentation.isRequestingCameraAuthorization
            )
            .padding(.top, SettingsLayoutMetrics.rowHorizontalInset)
            .padding(.bottom, 8)
            .listRowSeparator(.hidden)

            if !isShowingAdvancedManualConnection {
                connectionErrorMessageRow(addComputerErrorMessage, tokens: tokens)
            }

            Text(L10n.text("ui.first_connection_paste_hint"))
                .settingsCaptionStyle()
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 12)
                .settingsRow()
                .listRowSeparator(.hidden, edges: .top)
                .accessibilityIdentifier("settings.firstConnection.pasteHint")

            manualConnectionRow(tokens: tokens)

            // 中转是扫码之外的可选服务，可以购买订阅，也可以输入邀请码。
            NavigationLink(value: SettingsDestination.managedConnection) {
                ConnectionRowLabel(title: L10n.text("ui.managed_subscription_title"), systemImage: "network")
            }
            .settingsStandardListRow()
            .accessibilityIdentifier("settings.firstConnection.invite")
            SettingsExternalLinkRow(
                title: L10n.text("ui.usage_help"),
                systemImage: "questionmark.circle",
                destination: AppExternalLinks.support
            )
            .accessibilityIdentifier("settings.firstConnection.help")
        } header: {
            FirstConnectionStepHeader(step: 3, title: L10n.text("ui.first_connection_step_scan"))
        } footer: {
            Text(connectionSectionFooter)
                .settingsSectionFooterStyle()
        }
    }

    /// 手动地址是恢复入口，默认折叠：保留完整能力，但不和扫码主路径竞争注意力。
    private func manualConnectionRow(tokens: ThemeTokens) -> some View {
        DisclosureGroup(isExpanded: manualConnectionExpandedBinding) {
            VStack(alignment: .leading, spacing: 12) {
                if isAddingConnectionProfile {
                    connectionFieldLabel(L10n.text("ui.display_name")) {
                        TextField(L10n.text("ui.example_studio_mac"), text: $draft.profileDisplayName)
                            .textInputAutocapitalization(.words)
                            .accessibilityIdentifier("settings.profileDisplayName")
                    }
                }
                connectionFieldLabel(L10n.text("ui.connection_address")) {
                    StableEndpointTextField(placeholder: endpointPlaceholder, text: $draft.endpoint)
                        .frame(minHeight: 28)
                }
                connectionFieldLabel(L10n.text("ui.access_code")) {
                    SecureField(L10n.text("ui.enter_access_code"), text: $draft.token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                EndpointTransportNotice(assessment: endpointTransportAssessment)
                Button {
                    Task { await save() }
                } label: {
                    HStack(spacing: 8) {
                        if isSavingConnection {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(isSavingConnection ? L10n.text("ui.connecting") : manualSaveButtonTitle)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(tokens.primaryActionForeground)
                .tint(tokens.primaryAction)
                .disabled(!canSubmit)

                // 提交失败时错误就出现在按钮下方：首启页没有「当前电脑」卡片，
                // 不在这里渲染的话用户点完「连接」看到的是一次没有任何反馈的白屏。
                connectionErrorMessageRow(addComputerErrorMessage, tokens: tokens)
            }
            .foregroundStyle(tokens.primaryText)
            // 展开内容与标题同在一行，底部要自己留出与下一行的距离。
            .padding(.top, 6)
            .padding(.bottom, 14)
        } label: {
            ConnectionRowLabel(title: manualConnectionTitle, systemImage: "keyboard")
        }
        .disclosureGroupStyle(SettingsDisclosureGroupStyle())
        .accessibilityIdentifier("settings.connection.manual")
    }

    /// 业务回调和弹窗只挂到每条连接流程中的一个原生 Section，
    /// 避免系统权限弹窗期间因多个 presenter 同时存在而重复呈现。
    private func connectionPresentationSection<Content: View, Header: View, Footer: View>(
        @ViewBuilder content: () -> Content,
        @ViewBuilder header: () -> Header,
        @ViewBuilder footer: () -> Footer
    ) -> some View {
        Section {
            content()
        } header: {
            header()
        } footer: {
            footer()
        }
        .settingsGroupRowStyle()
        .confirmationDialog(
            activeRemovalConfirmation?.title ?? L10n.text("ui.confirm_to_delete_connection_credentials"),
            isPresented: removalConfirmationBinding,
            titleVisibility: .visible,
            presenting: activeRemovalConfirmation
        ) { confirmation in
            Button(confirmation.confirmButtonTitle, role: .destructive) {
                Task {
                    await performCredentialRemoval(confirmation)
                }
            }
            .accessibilityIdentifier(removalConfirmationAccessibilityIdentifier(confirmation))

            Button(L10n.text("ui.cancel"), role: .cancel) {
                pendingRemovalConfirmation = nil
            }
        } message: { confirmation in
            Text(confirmation.message)
        }
    }

    /// 删除与忘记只在设备首页发起。添加电脑页 push 上来后两页同时活着，
    /// 若两处都绑同一份状态，系统会同时收到两个呈现请求。
    private var activeRemovalConfirmation: ConnectionCredentialRemovalConfirmation? {
        mode == .deviceHome ? pendingRemovalConfirmation : nil
    }

    private var removalConfirmationBinding: Binding<Bool> {
        Binding(
            get: { activeRemovalConfirmation != nil },
            set: { isPresented in
                if !isPresented {
                    pendingRemovalConfirmation = nil
                }
            }
        )
    }

    private var manualConnectionExpandedBinding: Binding<Bool> {
        Binding(
            get: { isShowingAdvancedManualConnection },
            set: { isExpanded in
                if isExpanded, !isShowingAdvancedManualConnection {
                    if appStore.activeConnectionProfile != nil {
                        prepareAddingConnectionProfile()
                    } else {
                        isAddingConnectionProfile = false
                        endpoint = ""
                        token = ""
                        connectionAttemptError = nil
                    }
                }
                isShowingAdvancedManualConnection = isExpanded
            }
        )
    }

    private var connectionSectionFooter: String {
        if !appStore.isConfigured && !appStore.localAgentDetected {
            return L10n.text("ui.pairing_information_only_transmitted_between_your_devices")
        }
        return L10n.text("ui.add_computer_scan_hint")
    }

    private var localAgentPairingHint: String {
        switch appStore.connectionStatus {
        case .testing:
            return L10n.text("ui.automatically_claiming_local_credentials_and_verifying_codex_connection")
        case .failed(let message):
            return PairingErrorMapper.isUserFacingMessage(message)
                ? message : L10n.text("ui.the_automatic_connection_is_not_completed_please_upgrade")
        case .idle, .connected:
            return L10n.text("ui.the_local_assistant_will_be_automatically_connected_older")
        }
    }

    private var endpointPlaceholder: String {
#if targetEnvironment(macCatalyst)
        L10n.text("ui.native_or_tailscale_address")
#else
        L10n.text("ui.tailscale_address")
#endif
    }

    private var manualConnectionTitle: String {
        guard appStore.activeConnectionProfile != nil else {
            return L10n.text("ui.manual_connection")
        }
        if !isShowingAdvancedManualConnection || isAddingConnectionProfile {
            return L10n.text("ui.add_mac_manually")
        }
        return L10n.text("ui.manually_update_your_current_mac")
    }

    private var manualSaveButtonTitle: String {
        if isAddingConnectionProfile {
            return L10n.text("ui.add_and_connect")
        }
        return appStore.isConfigured ? L10n.text("ui.update_connection") : L10n.text("ui.connect")
    }

    private func connectionFieldLabel<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(themeStore.uiFont(.caption, weight: .semibold))
                .foregroundStyle(themeStore.tokens(for: colorScheme).secondaryText)
            content()
        }
        .accessibilityElement(children: .contain)
    }

    private var canSubmit: Bool {
        !isSavingConnection &&
        !isOpeningPairingLink &&
        !isConnectionTesting &&
        endpointTransportAssessment.isAllowed &&
        !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var endpointTransportAssessment: EndpointTransportAssessment {
        EndpointTransportPolicy.assess(endpoint)
    }

    private var isConnectionTesting: Bool {
        if case .testing = appStore.connectionStatus {
            return true
        }
        return false
    }

    private var connectionTestDurationText: String? {
        guard let milliseconds = appStore.lastConnectionTestDurationMillis else {
            return nil
        }
        return AppStore.connectionTestDurationText(milliseconds: milliseconds)
    }

    private var statusColor: Color {
        switch devicePresentation.status {
        case .connected:
            return themeStore.tokens(for: colorScheme).success
        case .failed:
            return themeStore.tokens(for: colorScheme).warning
        case .testing, .idle:
            return .secondary
        }
    }

    @ViewBuilder
    private func connectionDiagnosisRow(
        _ diagnosis: ConnectionFailureDiagnosis?,
        tokens: ThemeTokens
    ) -> some View {
        if let diagnosis {
            ConnectionFailureDiagnosisView(diagnosis: diagnosis, tokens: tokens)
        }
    }

    @ViewBuilder
    private func connectionErrorMessageRow(
        _ message: String?,
        tokens: ThemeTokens
    ) -> some View {
        if let message {
            ConnectionFailureDiagnosisView(
                diagnosis: ConnectionFailureDiagnosis(summary: message, steps: []),
                tokens: tokens
            )
        }
    }

    static let managedConnectionLANHintSnooze: TimeInterval = 7 * 24 * 60 * 60

    static func showsManagedConnectionLANHint(
        route: ConnectionProfileRoute?,
        connectionFailed: Bool,
        confirmedNotSubscribed: Bool,
        dismissedAt: Date?,
        now: Date
    ) -> Bool {
        guard route == .lan, connectionFailed, confirmedNotSubscribed else { return false }
        guard let dismissedAt else { return true }
        return now.timeIntervalSince(dismissedAt) >= managedConnectionLANHintSnooze
    }

    /// 「添加电脑」页只显示本轮添加流程自己的反馈。
    ///
    /// 全局的 `appStore.lastError` 描述的是**当前这台电脑**：它的线路断了、或凭据已过期，
    /// 都与用户此刻想添加一台新电脑无关。照搬 `displayErrorMessage` 会让这类错误在页面一打开
    /// 时就贴到扫码/粘贴按钮下面，看起来像是刚才那次操作失败；又因为它优先于添加错误，
    /// 还会把新产生的粘贴错误盖掉。设备首页保留全局口径不变，那里两者确实指向同一台电脑。
    private var addComputerErrorMessage: String? {
        guard let raw = draft.addComputerError else { return nil }
        return ConnectionFailureGuidance.friendlyMessage(
            from: raw,
            route: draft.addComputerErrorRoute,
            activeTermination: nil,
            tailcatExperimentEnabled: false,
            hasActiveMimiEntitlement: managedConnectionEntitlementStore.hasActiveEntitlement
        )
    }

    private var displayErrorDiagnosis: ConnectionFailureDiagnosis? {
        if localError == nil {
            if let diagnosis = devicePresentation.blockingDiagnosis {
                return diagnosis
            }
            if devicePresentation.isConnecting { return nil }
        }
        let raw: String
        let route: ConnectionProfileRoute?
        let activeTermination: ConnectionTerminationStatus?
        if let localError {
            raw = localError
            route = draft.localErrorRoute ?? currentConnectionRoute
            activeTermination = draft.localErrorRoute == nil ? appStore.connectionTermination : nil
        } else if let lastError = appStore.lastError {
            raw = lastError
            route = sessionStore.lastPairingLinkRoute ?? currentConnectionRoute
            activeTermination = appStore.connectionTermination
        } else {
            return nil
        }
        let latestFailure = tailcatController.activeFailure(for: appStore.activeConnectionProfileID)
        return ConnectionFailureGuidance.diagnosis(
            from: raw,
            route: route,
            activeTermination: activeTermination,
            tailcatExperimentEnabled: appStore.isTailcatExperimentModeEnabled,
            hasActiveMimiEntitlement: managedConnectionEntitlementStore.hasActiveEntitlement,
            latestTailcatFailure: latestFailure,
            networkEnvironment: tailcatController.currentNetworkEnvironment
        )
    }

    private var displayErrorMessage: String? { displayErrorDiagnosis?.summary }

    private func loadInitialConnectionIfNeeded() {
        draft.reloadIfConnectionChanged(
            profileID: appStore.activeConnectionProfileID,
            endpoint: appStore.endpoint,
            token: appStore.token
        )
    }

    private func prepareAddingConnectionProfile() {
        isAddingConnectionProfile = true
        profileDisplayName = ""
        endpoint = ""
        token = ""
        connectionAttemptError = nil
    }

    private var scannerHost: ConnectionQRCodeScannerHost {
        mode == .addComputer ? .addComputer : .connectionSettings
    }

    private func beginScanningHost() {
        setConnectionAttemptError(nil, route: nil, forAddComputer: showsAddComputerError)
        let intent: ConnectionQRCodeScanIntent = appStore.activeConnectionProfile == nil
            ? .initialConnection
            : .addConnectionProfile
        pendingManualConnectionIntent = nil
        draft.pendingPairingCompletion = nil
        requestScanner(intent)
    }

    private func pasteConnectionInfo() {
        guard let rawValue = UIPasteboard.general.string?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawValue.isEmpty else {
            connectionAttemptError = L10n.text("ui.clipboard_does_not_contain_connection_info")
            return
        }
        let intent: ConnectionQRCodeScanIntent = appStore.activeConnectionProfile == nil
            ? .initialConnection
            : .addConnectionProfile
        Task {
            _ = await applyScannedConnection(rawValue, intent: intent)
        }
    }

    private func copyConnectionInfo(for profile: ConnectionProfile) {
        copyConnectionTask?.cancel()
        copyingConnectionProfileID = profile.id
        copyConnectionTask = Task {
            defer {
                if copyingConnectionProfileID == profile.id {
                    copyingConnectionProfileID = nil
                }
            }
            do {
                let link = try await appStore.connectionTransferLink(profileID: profile.id)
                try Task.checkCancellation()
                // 不设置 localOnly，才能通过系统通用剪贴板交给用户自己的另一台设备。
                // 同时设置系统过期时间，减少长期访问码在剪贴板中停留的窗口。
                UIPasteboard.general.setItems(
                    [[UTType.plainText.identifier: link.url.absoluteString]],
                    options: [.expirationDate: link.expiresAt]
                )
                localError = nil
                copiedConnectionProfileID = profile.id
                copyFeedbackTask?.cancel()
                copyFeedbackTask = Task {
                    try? await Task.sleep(for: .seconds(1.6))
                    guard !Task.isCancelled, copiedConnectionProfileID == profile.id else {
                        return
                    }
                    copiedConnectionProfileID = nil
                }
            } catch is CancellationError {
                return
            } catch {
                localError = error.localizedDescription
            }
        }
    }

    private func requestScanner(_ intent: ConnectionQRCodeScanIntent) {
        qrScannerPresentation.request(
            intent, from: scannerHost,
            onSubmit: { rawValue, intent in
                // 「扫电脑」入口扫到另一台设备出示的邀请码：按系统相机打开链接处理，
                // 后续启用和跳转由工作台统一完成，不报成配对失败（#989）。
                if let url = URL(string: rawValue.trimmingCharacters(in: .whitespacesAndNewlines)),
                   let link = ManagedRedemptionLink(url: url) {
                    await managedConnectionEntitlementStore.redeemFromLink(link)
                    return managedConnectionEntitlementStore.redemptionScanResult
                }
                return await applyScannedConnection(rawValue, intent: intent)
            },
            onChooseManualConnection: { intent in
                pendingManualConnectionIntent = intent
            },
            onDismiss: finishQRCodeScannerPresentation
        )
    }

    private func beginRepairingCurrentProfile() {
        guard let activeProfileID = appStore.activeConnectionProfileID else {
            localError = L10n.text("ui.the_current_mac_has_changed_please_try_again")
            return
        }
        setConnectionAttemptError(nil, route: nil, forAddComputer: false)
        pendingManualConnectionIntent = nil
        draft.pendingPairingCompletion = nil
        requestScanner(.repairCurrentProfile(expectedProfileID: activeProfileID))
    }

    private func finishQRCodeScannerPresentation() {
        defer {
            pendingManualConnectionIntent = nil
        }
        if let completion = draft.pendingPairingCompletion {
            draft.pendingPairingCompletion = nil
            onPairingCompleted?(completion)
            return
        }
        guard let intent = pendingManualConnectionIntent else {
            isShowingAdvancedManualConnection = false
            return
        }
        guard intent.isValid(activeProfileID: appStore.activeConnectionProfileID) else {
            connectionAttemptError = L10n.text("ui.the_current_mac_has_changed_please_try_again")
            isShowingAdvancedManualConnection = false
            return
        }

        switch intent {
        case .initialConnection:
            isAddingConnectionProfile = false
            profileDisplayName = ""
            endpoint = ""
            token = ""
            connectionAttemptError = nil
        case .addConnectionProfile:
            prepareAddingConnectionProfile()
        case .repairCurrentProfile:
            isAddingConnectionProfile = false
            profileDisplayName = appStore.activeConnectionProfile?.displayName ?? ""
            endpoint = appStore.endpoint
            token = ""
            connectionAttemptError = nil
        }
        isShowingAdvancedManualConnection = true
        // 已有电脑时首页不内联添加流程，表单在添加电脑页：不推过去用户会看到一片空。
        if mode == .deviceHome, !appStore.connectionProfiles.isEmpty {
            onRequestManualConnection?()
        }
    }

    private func switchConnectionProfile(id: String) async {
        let requestID = UUID()
        draft.hostSwitchRequestID = requestID
        let targetProfile = appStore.connectionProfiles.first(where: { $0.id == id })
        let targetRoute = targetProfile?.routeForHostSwitch
        let targetMethod = HostSwitchConnectionMethod.forHostSwitch(profile: targetProfile)
        let targetName = targetProfile?.displayName ?? L10n.text("ui.this_mac")
        setConnectionAttemptError(nil, route: nil, forAddComputer: false)
        profileOperationID = id
        // 被改选取代的旧切换会晚一步结束，不能清掉新选择的进度。
        defer {
            if draft.hostSwitchRequestID == requestID {
                draft.hostSwitchRequestID = nil
                profileOperationID = nil
            }
        }
        var previousHost: HostSwitchPreviousHost?
        do {
            _ = try await sessionStore.switchConnectionProfile(id: id) { previousHost = $0 }
            endpoint = appStore.endpoint
            token = appStore.token
            isAddingConnectionProfile = false
            _ = await refreshCommittedConnection(
                maxWait: 10,
                route: currentConnectionRoute ?? targetRoute,
                forAddComputer: false,
                switchRequestID: requestID
            )
        } catch is CancellationError {
            // App 退后台或任务被系统取消时不把仍可用的旧连接标成失败。
        } catch {
            guard draft.hostSwitchRequestID == requestID else { return }
            let stillConnected = sessionStore.isPreviousHostStillConnected(
                previous: previousHost,
                attemptedTargetRoute: targetRoute
            )
            draft.hostSwitchFailure = HostSwitchFailure.make(
                targetProfileID: id,
                targetName: targetName,
                targetRoute: targetRoute,
                targetMethod: targetMethod,
                error: error,
                previous: previousHost,
                previousStillConnected: stillConnected,
                hasActiveMimiEntitlement: managedConnectionEntitlementStore.hasActiveEntitlement
            )
        }
    }

    private func deleteConnectionProfile(id: String) async {
        do {
            try await sessionStore.deleteConnectionProfile(id: id)
            localError = nil
        } catch {
            localError = error.localizedDescription
        }
    }

    private func performCredentialRemoval(_ confirmation: ConnectionCredentialRemovalConfirmation) async {
        pendingRemovalConfirmation = nil
        switch confirmation.target {
        case .current(let expectedProfileID):
            guard expectedProfileID == appStore.activeConnectionProfileID else {
                // 弹窗展示期间连接可能被 URL Scheme 或其它入口切换；不能误删后来成为当前的档案。
                localError = L10n.text("ui.the_current_mac_has_changed_please_try_again")
                return
            }
            await clearPairing()
        case .savedProfile(let profileID):
            await deleteConnectionProfile(id: profileID)
        }
    }

    private func removalConfirmationAccessibilityIdentifier(
        _ confirmation: ConnectionCredentialRemovalConfirmation
    ) -> String {
        switch confirmation.target {
        case .current:
            return "settings.connection.forget.confirm"
        case .savedProfile(let profileID):
            return "settings.profile.delete.confirm.\(profileID)"
        }
    }

    private func save() async {
        let errorBelongsToAddComputer = showsAddComputerError
        let attemptedRoute = ConnectionProfileRoute.fromEndpoint(endpoint)
        setConnectionAttemptError(nil, route: nil, forAddComputer: errorBelongsToAddComputer)
        isSavingConnection = true
        defer { isSavingConnection = false }
        do {
            let wasConfigured = appStore.isConfigured
            if isAddingConnectionProfile {
                _ = try await sessionStore.addConnectionProfile(
                    endpoint: endpoint,
                    token: token,
                    displayName: profileDisplayName
                )
            } else {
                _ = try await sessionStore.applyConnectionSettings(
                    endpoint: endpoint,
                    token: token
                )
            }
            endpoint = appStore.endpoint
            token = appStore.token
            isAddingConnectionProfile = false
            onPairingCompleted?(.finish)
            guard await refreshCommittedConnection(
                maxWait: wasConfigured ? 10 : 45,
                route: currentConnectionRoute ?? attemptedRoute,
                forAddComputer: errorBelongsToAddComputer
            ) else {
                return
            }
        } catch let error where CodexAppServerConnection.isExplicitCancellation(error) {
            // 握手可能用传输错误包装取消；只有明确取消才清除提示。
            setConnectionAttemptError(nil, route: nil, forAddComputer: errorBelongsToAddComputer)
        } catch {
            let message = ConnectionFailureGuidance.message(
                for: error,
                route: attemptedRoute,
                tailcatExperimentEnabled: !errorBelongsToAddComputer && appStore.isTailcatExperimentModeEnabled,
                hasActiveMimiEntitlement: managedConnectionEntitlementStore.hasActiveEntitlement
            )
            if !errorBelongsToAddComputer || appStore.activeConnectionProfile == nil {
                appStore.connectionStatus = .failed(error.localizedDescription)
                appStore.lastError = error.localizedDescription
            }
            setConnectionAttemptError(
                message,
                route: attemptedRoute,
                forAddComputer: errorBelongsToAddComputer
            )
        }
    }

    private func applyScannedConnection(
        _ rawValue: String,
        intent: ConnectionQRCodeScanIntent
    ) async -> QRCodeScannerSubmissionResult {
        let errorBelongsToAddComputer = showsAddComputerError
        let attemptedRoute = ConnectionProfileRoute.fromPairingInput(rawValue)
            ?? (intent.isRepair ? currentConnectionRoute : nil)
        setConnectionAttemptError(nil, route: nil, forAddComputer: errorBelongsToAddComputer)
        isSavingConnection = true
        guard intent.isValid(activeProfileID: appStore.activeConnectionProfileID) else {
            isSavingConnection = false
            let message = L10n.text("ui.the_current_mac_has_changed_please_try_again")
            setConnectionAttemptError(message, route: nil, forAddComputer: errorBelongsToAddComputer)
            return .rejected(message)
        }
        do {
            let wasConfigured = appStore.isConfigured
            let raw = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: raw) else {
                throw PairingLinkError.unsupportedURL
            }
            let wasAddingConnectionProfile = intent.addsConnectionProfile
            if wasAddingConnectionProfile {
                _ = try await sessionStore.addConnectionProfile(
                    pairingURL: url,
                    displayName: ""
                )
            } else {
                _ = try await sessionStore.applyPairingURL(url)
            }
            endpoint = appStore.endpoint
            token = appStore.token
            isAddingConnectionProfile = false
            let isPresentedInScanner = qrScannerPresentation.isCoverPresented || qrScannerPresentation.intent != nil
            let completion = PendingConnectionPairingCompletion.resolve(
                wasConfigured: wasConfigured,
                isPresentedInScanner: isPresentedInScanner,
                wantsMimiRelaySetup: RelayServiceChoice.fromPairingURL(url) == .mimi,
                mode: mode,
                isPresentedInSettingsSheet: settingsSheetDismiss != nil,
                activeProfileID: appStore.activeConnectionProfileID,
                usesDevicePath: usesDevicePath
            )
            if completion == .managedInScannerStack {
                qrScannerPresentation.scheduleManagedConnectionOnDismiss()
            } else if case .managedInWorkbench(let deferredMimiProfileID) = completion {
                // 立即以状态驱动登记后续 Mimi 中转配置，不依赖可能被替换的宿主视图关闭回调；
                // RootView 与工作台会等待扫码 Cover 的 isCoverPresented 归零后再消费。
                sessionStore.mimiRelaySetupProfileID = deferredMimiProfileID
            }
            if isPresentedInScanner {
                draft.pendingPairingCompletion = completion
            } else {
                onPairingCompleted?(completion)
            }
            // 二维码在这里已经完成真实连接验证并提交。首屏数据继续后台加载，
            // 不让扫码页额外卡住最多 45 秒，也不要求用户重复扫描配对码。
            Task { @MainActor in
                defer { isSavingConnection = false }
                _ = await refreshCommittedConnection(
                    maxWait: wasConfigured ? 10 : 45,
                    route: currentConnectionRoute ?? attemptedRoute,
                    forAddComputer: errorBelongsToAddComputer
                )
            }
            return .accepted(
                wasAddingConnectionProfile
                    ? L10n.text("ui.added_and_switched_to_this_mac")
                    : L10n.text("ui.this_mac_is_connected")
            )
        } catch is CancellationError {
            isSavingConnection = false
            setConnectionAttemptError(nil, route: nil, forAddComputer: errorBelongsToAddComputer)
            return .cancelled
        } catch let pairingError as PairingOnboardingAPIError {
            isSavingConnection = false
            let message = connectionAttemptMessage(
                for: pairingError,
                route: attemptedRoute,
                intent: intent
            )
            // 401 短票等配对失败绝不破坏已连接的既有档案或触发凭据失效。
            if !intent.addsConnectionProfile || appStore.activeConnectionProfile == nil {
                if appStore.activeConnectionProfile == nil || !appStore.connectionStatus.isConnected {
                    appStore.connectionStatus = .failed(message)
                }
                appStore.lastError = message
            }
            setConnectionAttemptError(
                message,
                route: attemptedRoute,
                onboardingError: pairingError.mapped,
                forAddComputer: errorBelongsToAddComputer
            )
            if pairingError.action == .openManagedConnection {
                return .requiresManagedConnection(message)
            }
            if message == pairingError.userFacingMessage {
                return .onboardingFailure(pairingError.mapped)
            }
            return .rejected(message)
        } catch {
            isSavingConnection = false
            let message = connectionAttemptMessage(
                for: error,
                route: attemptedRoute,
                intent: intent
            )
            if !intent.addsConnectionProfile || appStore.activeConnectionProfile == nil {
                appStore.connectionStatus = .failed(error.localizedDescription)
                appStore.lastError = message
            }
            setConnectionAttemptError(
                message,
                route: attemptedRoute,
                onboardingError: nil,
                forAddComputer: errorBelongsToAddComputer
            )
            // 扫码页失败时仍全屏停留，指引要在这里就能看到，不能等用户关掉扫码页。
            if (error as? TailcatPairingError) == .managedConnectionRequired {
                return .requiresManagedConnection(message)
            }
            return .rejected(message)
        }
    }

    /// 二维码在本地就被判定过期，此时还没连上那台电脑。只有「重新配对当前电脑」能确定
    /// 二维码来自哪个平台；首次连接和添加电脑扫的是另一台机器，必须用通用指引（#673）。
    private func connectionAttemptMessage(
        for error: Error,
        route: ConnectionProfileRoute?,
        intent: ConnectionQRCodeScanIntent
    ) -> String {
        let repairPlatform: HostPlatform?
        if case .repairCurrentProfile = intent {
            repairPlatform = appStore.activeConnectionProfile?.hostPlatform
        } else {
            repairPlatform = nil
        }
        return ConnectionFailureGuidance.message(
            for: error,
            route: route,
            repairPlatform: repairPlatform,
            tailcatExperimentEnabled: !intent.addsConnectionProfile && appStore.isTailcatExperimentModeEnabled,
            hasActiveMimiEntitlement: managedConnectionEntitlementStore.hasActiveEntitlement
        )
    }

    private func refreshCommittedConnection(
        maxWait: TimeInterval,
        route: ConnectionProfileRoute?,
        forAddComputer: Bool,
        switchRequestID: UUID? = nil
    ) async -> Bool {
        let outcome = await sessionStore.refreshAfterConnectionCommitOutcome(maxWait: maxWait)
        guard outcome != .cancelled, !Task.isCancelled else { return false }
        let didLoad = outcome == .loaded
        draft.applyCommittedConnectionRefresh(
            didLoad: didLoad,
            route: route,
            forAddComputer: forAddComputer,
            switchRequestID: switchRequestID,
            error: appStore.lastError ?? sessionStore.errorMessage
        )
        return didLoad
    }

    private func clearPairing() async {
        do {
            try await sessionStore.clearCurrentConnectionProfile()
            endpoint = appStore.endpoint
            token = appStore.token
            localError = nil
        } catch {
            localError = error.localizedDescription
        }
    }
}
