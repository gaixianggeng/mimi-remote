import Network
import SwiftUI

/// 同时观察专用蜂窝路径和系统实际选用的默认路径。蜂窝可用时，流量仍可能走 Wi-Fi。
struct MimiRelayConnectionCheck {
    enum Network: Equatable {
        case checking, unavailable, wifi, other, cellular

        static func classify(
            cellularAvailable: Bool, satisfied: Bool, usesWiFi: Bool, usesEthernet: Bool, usesCellular: Bool
        ) -> Self {
            guard cellularAvailable else { return .unavailable }
            if usesWiFi { return .wifi }
            return satisfied && usesCellular && !usesEthernet ? .cellular : .other
        }
    }

    enum Result: Equatable {
        case changed, failed, wrongComputer
        case connected(ManagedConnectionEventPath)
    }

    private(set) var network: Network = .checking
    private(set) var attempt: UUID?
    private(set) var result: Result?

    var succeeded: Bool {
        if case .connected = result { return true }
        return false
    }

    var canPerformAction: Bool {
        attempt == nil && (succeeded || network == .cellular)
    }

    mutating func updateNetwork(_ network: Network) {
        guard network != self.network else { return }
        self.network = network
        connectionChanged()
    }

    mutating func connectionChanged() {
        // 成功记录的是刚才的试连。打开控制中心、恢复 Wi-Fi 或重连都不应抹掉它。
        if !succeeded { reset() }
    }

    mutating func reset() {
        attempt = nil
        result = nil
    }

    mutating func start() {
        guard canPerformAction, !succeeded else { return }
        result = nil
        attempt = UUID()
    }

    mutating func finish(_ result: Result, attempt: UUID) {
        guard self.attempt == attempt else { return }
        self.attempt = nil
        self.result = result
    }

    @MainActor
    static func run(
        expectedInstallationID: String?,
        isCurrent: () -> Bool,
        measure: () async -> TailcatPathDiagnostic?,
        identify: () async throws -> String?
    ) async -> Result {
        guard !Task.isCancelled, isCurrent() else { return .changed }
        guard let expected = AppStore.normalizedInstallationID(expectedInstallationID) else {
            return .wrongComputer
        }
        // 本次 DISCO Ping 只描述线路。必须另用当前身份请求电脑，不能拿历史延迟或握手当作试连成功。
        let diagnostic = await measure()
        guard !Task.isCancelled, isCurrent(), let diagnostic else { return .changed }
        do {
            let actual = try await identify()
            guard !Task.isCancelled, isCurrent() else { return .changed }
            guard AppStore.normalizedInstallationID(actual) == expected else { return .wrongComputer }
            return .connected(diagnostic.succeeded ? ManagedConnectionEventPath(tailcatPath: diagnostic.path) : .unknown)
        } catch {
            return !Task.isCancelled && isCurrent() ? .failed : .changed
        }
    }

    @MainActor
    static func isManagedRouteActive(store: AppStore, controller: TailcatExperimentController) -> Bool {
        guard store.activeConnectionProfile?.connectionRoute.isManaged == true,
              store.isTailcatExperimentModeEnabled, store.activeConnectionRoute == .tailcat,
              let endpoint = store.tailcatExperimentEndpoint, store.activeRouteEndpoint == endpoint,
              controller.isEnabled, case .connected(let active) = controller.state else { return false }
        return AgentAPIClient.normalizedEndpoint(active) == endpoint
    }

    @MainActor
    static func probe(
        store: AppStore, controller: TailcatExperimentController, onCellular: () -> Bool
    ) async -> Result {
        let scope = ConnectionProbeScope(store)
        guard let profile = store.activeConnectionProfile, profile.connectionRoute.isManaged,
              profile.id == scope.host.profileID,
              AppStore.normalizedInstallationID(profile.installationID) == AppStore.normalizedInstallationID(scope.host.installationID),
              let endpoint = store.tailcatExperimentEndpoint else { return .changed }

        return await run(expectedInstallationID: profile.installationID) {
            guard onCellular(), scope.canVerify(store), !store.requiresRePairing,
                  store.authenticatedCredentialFingerprint != nil,
                  store.tailcatExperimentEndpoint == endpoint else { return false }
            return isManagedRouteActive(store: store, controller: controller)
        } measure: {
            await controller.refreshPathDiagnostic()?.diagnostic
        } identify: {
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.httpCookieStorage = nil
            config.timeoutIntervalForResource = 8
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let client = AgentAPIClient(endpoint: endpoint, token: store.token, session: session)
            return try await client.version(timeout: 8).installationID
        }
    }
}

struct MimiRelayConnectionCheckView: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var controller: TailcatExperimentController
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var check = MimiRelayConnectionCheck()

    private var tokens: ThemeTokens { themeStore.tokens(for: colorScheme) }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                statusHeader
                VStack(spacing: 14) {
                    if !succeeded {
                        Label(networkLabel, systemImage: isReady ? "cellularbars" : "network")
                            .foregroundStyle(isReady ? tokens.success : tokens.secondaryText)
                            .settingsDetailFont(weight: .medium)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                    }
                    Label(appStore.activeConnectionProfile?.displayName ?? L10n.text("ui.relay_this_computer"),
                          systemImage: "desktopcomputer")
                        .settingsTitleFont(weight: .semibold)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(18)
                .background(tokens.surface, in: RoundedRectangle(cornerRadius: 20))
                action
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 32)
        }
        .foregroundStyle(tokens.primaryText)
        .settingsDetailPage(tokens: tokens, width: 520)
        .navigationTitle(L10n.text("ui.relay_check_title"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: scenePhase) {
            check.updateNetwork(.checking)
            if scenePhase == .active { await monitorNetwork() }
        }
        .task(id: check.attempt) {
            guard let attempt = check.attempt else { return }
            let result = await MimiRelayConnectionCheck.probe(store: appStore, controller: controller) {
                scenePhase == .active && check.attempt == attempt && isReady
            }
            guard !Task.isCancelled else { return }
            check.finish(result, attempt: attempt)
        }
        .onChange(of: appStore.activeHostScope) { _, _ in check.connectionChanged() }
        .onChange(of: appStore.connectionGeneration) { _, _ in check.connectionChanged() }
        .onChange(of: controller.state) { _, _ in check.connectionChanged() }
        .onDisappear { check.reset() }
        .accessibilityIdentifier("settings.relay.connectionCheck")
    }

    private var isReady: Bool { check.network == .cellular }

    private var succeeded: Bool { check.succeeded }

    private var statusHeader: some View {
        VStack(spacing: 12) {
            Group {
                if check.attempt != nil {
                    ProgressView().controlSize(.large)
                } else {
                    Image(systemName: succeeded ? "checkmark" : (check.result == nil ? "antenna.radiowaves.left.and.right" : "exclamationmark"))
                        .font(.system(size: 30, weight: .medium))
                }
            }
            .foregroundStyle(statusTint)
            .frame(width: 76, height: 76)
            .background(statusTint.opacity(0.10), in: Circle())
            .accessibilityHidden(true)
            Text(title)
                .settingsFont(size: 25, relativeTo: .title2, weight: .bold)
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .settingsTitleFont()
                .foregroundStyle(tokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
    }

    private var statusTint: Color {
        if succeeded { return tokens.success }
        return check.result == nil ? tokens.accentText : tokens.warning
    }

    private var action: some View {
        Button {
            if succeeded { dismiss() } else { check.start() }
        } label: {
            Text(buttonLabel)
                .settingsTitleFont(weight: .semibold)
                .foregroundStyle(tokens.primaryActionForeground)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(tokens.primaryAction, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!check.canPerformAction)
        .opacity(check.canPerformAction ? 1 : 0.5)
        .accessibilityIdentifier("settings.relay.connectionCheck.start")
    }

    private var buttonLabel: String {
        if succeeded { return L10n.text("ui.complete") }
        if check.attempt != nil { return L10n.text("ui.relay_check_running") }
        return check.result == nil ? L10n.text("ui.relay_check_begin") : L10n.text("ui.retry")
    }

    private var networkLabel: String {
        switch check.network {
        case .checking: L10n.text("ui.relay_check_detecting")
        case .unavailable: L10n.text("ui.relay_check_unavailable")
        case .wifi: L10n.text("ui.relay_check_wifi")
        case .other: L10n.text("ui.relay_check_waiting")
        case .cellular: L10n.text("ui.relay_check_cellular")
        }
    }

    private var title: String {
        if check.attempt != nil { return L10n.text("ui.relay_check_running") }
        switch check.result {
        case .connected: return L10n.text("ui.relay_check_success")
        case .wrongComputer: return L10n.text("ui.relay_check_identity")
        case .failed, .changed: return L10n.text("ui.relay_check_failed")
        case nil: return isReady ? L10n.text("ui.relay_check_ready") : L10n.text("ui.relay_check_prepare")
        }
    }

    private var detail: String {
        if check.attempt != nil { return L10n.text("ui.relay_check_keep") }
        switch check.result {
        case .connected(.direct): return L10n.text("ui.relay_check_direct")
        case .connected(.derp), .connected(.peerRelay): return L10n.text("ui.relay_check_relay")
        case .connected(.unknown): return L10n.text("ui.relay_check_verified")
        case .wrongComputer: return L10n.text("ui.relay_check_pair")
        case .failed: return L10n.text("ui.relay_check_recover")
        case .changed: return L10n.text("ui.relay_check_changed")
        case nil: return isReady ? L10n.text("ui.relay_check_usage") : L10n.text("ui.relay_check_manual")
        }
    }

    private func monitorNetwork() async {
        let system = NWPathMonitor()
        let cellular = NWPathMonitor(requiredInterfaceType: .cellular)
        // 在回调队列中固定每一次网络变化，不能等主线程空闲后再读最后一次状态，
        // 否则试连期间短暂切入 Wi-Fi、再切回蜂窝网络可能被漏掉。
        let (updates, continuation) = AsyncStream<MimiRelayConnectionCheck.Network>.makeStream()
        let queue = DispatchQueue(label: "com.gaixianggeng.mimi.relay.check")
        @Sendable func publish(_ path: NWPath, cellularPath: NWPath) {
            continuation.yield(.classify(
                cellularAvailable: cellularPath.status == .satisfied,
                satisfied: path.status == .satisfied,
                usesWiFi: path.usesInterfaceType(.wifi),
                usesEthernet: path.usesInterfaceType(.wiredEthernet),
                usesCellular: path.usesInterfaceType(.cellular)
            ))
        }
        system.pathUpdateHandler = { [weak cellular] path in
            if let cellular { publish(path, cellularPath: cellular.currentPath) }
        }
        cellular.pathUpdateHandler = { [weak system] path in
            if let system { publish(system.currentPath, cellularPath: path) }
        }
        system.start(queue: queue)
        cellular.start(queue: queue)
        defer {
            system.cancel()
            cellular.cancel()
            continuation.finish()
        }
        for await network in updates {
            guard !Task.isCancelled else { return }
            check.updateNetwork(network)
        }
    }
}
