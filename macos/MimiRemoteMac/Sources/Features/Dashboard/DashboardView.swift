import AppKit
import SwiftUI

enum DashboardRemediationAction: Equatable, Identifiable, Sendable {
    case openLoginItems
    case openHostRecovery
    case openDesktopRelease
    case repairAndStartService
    case recheck
    case openDiagnostics
    case returnToOnboarding

    var id: String {
        switch self {
        case .openLoginItems: "open_login_items"
        case .openHostRecovery: "open_host_recovery"
        case .openDesktopRelease: "open_desktop_release"
        case .repairAndStartService: "repair_and_start_service"
        case .recheck: "recheck"
        case .openDiagnostics: "open_diagnostics"
        case .returnToOnboarding: "return_to_onboarding"
        }
    }

    var title: String {
        switch self {
        case .openLoginItems: "打开登录项设置…"
        case .openHostRecovery: "查看恢复信息…"
        case .openDesktopRelease: "下载桌面端"
        case .repairAndStartService: "修复并启动服务"
        case .recheck: "重新检查"
        case .openDiagnostics: "运行诊断…"
        case .returnToOnboarding: "返回首次设置"
        }
    }
}

struct DashboardRemediation: Equatable, Sendable {
    let title: String
    let message: String
    let primaryAction: DashboardRemediationAction
    let primaryButtonTitle: String
    let secondaryActions: [DashboardRemediationAction]
}

/// 概览页展示规约：统一收敛单一错误文案（消除双份红字），并为 `.degraded` / `.stopped` / `.failed`
/// 提供基于原生证据与被动预检的类型化修复入口。
enum DashboardPresentation {
    static func remediation(
        lifecycle: HostLifecycleState,
        owner: ServiceOwner,
        agentRegistrationState: ServiceRegistrationState,
        hasConfiguration: Bool,
        preflightReport: OnboardingPreflightReport? = nil,
        preflightDiagnostics: [OnboardingCheckID: OnboardingResolvedDiagnostic] = [:]
    ) -> DashboardRemediation? {
        switch lifecycle {
        case .loading, .notConfigured, .migrationRequired, .starting, .ready:
            return nil
        case .degraded(let detail):
            return typedRemediation(
                fallbackTitle: "服务需要处理",
                fallbackMessage: detail,
                primaryStartTitle: "修复并启动服务",
                owner: owner,
                agentRegistrationState: agentRegistrationState,
                hasConfiguration: hasConfiguration,
                preflightReport: preflightReport,
                preflightDiagnostics: preflightDiagnostics
            )
        case .stopped:
            return typedRemediation(
                fallbackTitle: "后台服务已停止",
                fallbackMessage: "服务当前未运行，已有配置和手机配对均已保留。",
                primaryStartTitle: "启动服务",
                owner: owner,
                agentRegistrationState: agentRegistrationState,
                hasConfiguration: hasConfiguration,
                preflightReport: preflightReport,
                preflightDiagnostics: preflightDiagnostics
            )
        case .failed(let detail):
            return typedRemediation(
                fallbackTitle: "服务启动失败",
                fallbackMessage: detail,
                primaryStartTitle: "重试启动服务",
                owner: owner,
                agentRegistrationState: agentRegistrationState,
                hasConfiguration: hasConfiguration,
                preflightReport: preflightReport,
                preflightDiagnostics: preflightDiagnostics
            )
        }
    }

    /// 避免在标题副文/修复卡片已经呈现同一报错时，在概览页底部再打印第二份红字报错。
    static func additionalErrorBanner(
        lifecycle: HostLifecycleState,
        lastError: String?,
        remediation: DashboardRemediation?
    ) -> String? {
        guard let trimmed = lastError?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        let message = DiagnosticLogSanitizer.serviceMessage(trimmed)
        if let remediation {
            return remediation.message == message ? nil : message
        }
        let headerDetail = lifecycle.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        return headerDetail == trimmed ? nil : message
    }

    /// 仪表板「重新检查」先被动同步宿主服务归属与状态，再按最新生命周期刷新被动预检；
    /// 整个过程绝不自动启动、重启或修复服务。
    @MainActor
    static func performRecheck(
        store: HostStore,
        reloadPassivePreflight: () async -> Void
    ) async {
        await store.observeServiceStatePassively()
        await reloadPassivePreflight()
    }

    static func connectionOwnerLabel(owner: ServiceOwner) -> String? {
        switch owner {
        case .macApp:
            return "Mimi Remote Mac"
        case .homebrew:
            return "Homebrew"
        case .none:
            return nil
        }
    }

    private static func typedRemediation(
        fallbackTitle: String,
        fallbackMessage: String,
        primaryStartTitle: String,
        owner: ServiceOwner,
        agentRegistrationState: ServiceRegistrationState,
        hasConfiguration: Bool,
        preflightReport: OnboardingPreflightReport?,
        preflightDiagnostics: [OnboardingCheckID: OnboardingResolvedDiagnostic]
    ) -> DashboardRemediation {
        let configCheck = preflightReport?.checks.first(where: { $0.id == .configStore })
        if let configCheck,
           let code = configCheck.code,
           DiagnosticsStore.hostRecoveryCodes.contains(code)
        {
            let msg = preflightDiagnostics[.configStore]?.message
                ?? OnboardingCopyCatalog.localizedMessage(code: code, step: .configStore)
            return DashboardRemediation(
                title: "配置需要只读恢复",
                message: msg,
                primaryAction: .openHostRecovery,
                primaryButtonTitle: DashboardRemediationAction.openHostRecovery.title,
                secondaryActions: [.recheck]
            )
        }

        if configCheck?.code == "config_requires_newer_version"
            || preflightReport?.checks.first(where: { $0.id == .serviceDaemon })?.code == "service_install_incomplete"
        {
            let code = configCheck?.code == "config_requires_newer_version"
                ? "config_requires_newer_version"
                : "service_install_incomplete"
            let step: OnboardingCheckID = code == "config_requires_newer_version" ? .configStore : .serviceDaemon
            let msg = preflightDiagnostics[step]?.message
                ?? OnboardingCopyCatalog.localizedMessage(code: code, step: step)
            return DashboardRemediation(
                title: "需要更新桌面端",
                message: msg,
                primaryAction: .openDesktopRelease,
                primaryButtonTitle: DashboardRemediationAction.openDesktopRelease.title,
                secondaryActions: [.openDiagnostics]
            )
        }

        let serviceCheck = preflightReport?.checks.first(where: { $0.id == .serviceDaemon })
        if serviceCheck?.code == "service_requires_approval"
            || (agentRegistrationState == .requiresApproval && owner != .homebrew)
        {
            return DashboardRemediation(
                title: "需要允许后台服务运行",
                message: OnboardingCopyCatalog.localizedMessage(
                    code: "service_requires_approval",
                    step: .serviceDaemon
                ),
                primaryAction: .openLoginItems,
                primaryButtonTitle: DashboardRemediationAction.openLoginItems.title,
                secondaryActions: [.recheck, .openDiagnostics]
            )
        }

        let resolvedMessage: String
        if let blocker = preflightReport?.checks.first(where: \.blocking),
           let diag = preflightDiagnostics[blocker.id]
        {
            resolvedMessage = diag.message
        } else {
            resolvedMessage = DiagnosticLogSanitizer.serviceMessage(fallbackMessage)
        }

        var secondary: [DashboardRemediationAction] = [.recheck, .openDiagnostics]
        if !hasConfiguration {
            secondary.insert(.returnToOnboarding, at: 0)
        }

        return DashboardRemediation(
            title: fallbackTitle,
            message: resolvedMessage,
            primaryAction: .repairAndStartService,
            primaryButtonTitle: primaryStartTitle,
            secondaryActions: secondary
        )
    }
}

/// 统一协调仪表板被动预检与「重新检查 / 修复并启动」触发：
/// - 单次点击无论是否触发生命周期变化（如 `.degraded -> .stopped`），都只发起一次被动预检，
///   不与 `.task(id:)` 形成双触发；
/// - 通过单调序号与任务取消隔离重叠响应，防止慢响应回写覆盖更新的诊断结果。
@MainActor
@Observable
final class DashboardPreflightCoordinator {
    struct TriggerKey: Equatable {
        let lifecycle: HostLifecycleState
        let isOnboardingInProgress: Bool
    }

    private(set) var report: OnboardingPreflightReport?
    private(set) var diagnostics: [OnboardingCheckID: OnboardingResolvedDiagnostic] = [:]
    @ObservationIgnored private var requestSequence: UInt64 = 0
    @ObservationIgnored private var inFlightTask: Task<Void, Never>?
    @ObservationIgnored private var handledKey: TriggerKey?
    @ObservationIgnored private var isExecutingAction = false

    func handleLifecycleTask(store: HostStore) async {
        guard !isExecutingAction else { return }
        let currentKey = Self.triggerKey(for: store)
        guard handledKey != currentKey else { return }
        handledKey = currentKey
        await reloadPreflight(store: store)
    }

    func performRecheck(store: HostStore) async {
        guard !isExecutingAction,
              !store.isBusy,
              !store.isRefreshingStatus,
              !store.isOnboardingInProgress
        else { return }
        cancelInFlightPreflight()
        isExecutingAction = true
        await DashboardPresentation.performRecheck(store: store) {
            self.handledKey = Self.triggerKey(for: store)
            self.isExecutingAction = false
            await self.reloadPreflight(store: store)
        }
    }

    func performRepairAndStart(store: HostStore) async {
        guard !isExecutingAction, !store.isBusy else { return }
        cancelInFlightPreflight()
        isExecutingAction = true
        await store.repairAndStartService()
        handledKey = Self.triggerKey(for: store)
        isExecutingAction = false
        await reloadPreflight(store: store)
    }

    func reloadPreflight(store: HostStore) async {
        cancelInFlightPreflight()
        let sequence = requestSequence
        let keyAtStart = Self.triggerKey(for: store)
        let generationAtStart = store.stateGeneration

        report = nil
        diagnostics = [:]

        guard Self.shouldLoadPreflight(for: store) else { return }

        let stage: OnboardingStage = store.hasConfiguration() ? .pair : .setup
        let options = OnboardingPreflightOptions(
            stage: stage,
            progressJSON: false,
            verifiedConfigured: store.hasConfiguration(),
            verifiedCapability: store.verifiedOnboardingCapability
        )

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let raw = try? await store.agent.preflight(options, nil),
                  !Task.isCancelled,
                  self.requestSequence == sequence,
                  Self.triggerKey(for: store) == keyAtStart,
                  store.stateGeneration == generationAtStart,
                  Self.shouldLoadPreflight(for: store)
            else { return }

            let evidence = MacNativePreflightEvidence(
                agentRegistrationState: store.agentRegistrationState,
                mainAppRegistrationState: store.mainAppRegistrationState,
                photosAccessState: store.currentPhotosAccessState,
                localNetworkAccessDenied: false
            )
            let overlaid = MacNativePreflightOverlay.apply(to: raw, evidence: evidence)
            if case .success(let resolved) = OnboardingCopyCatalog.validateReport(
                overlaid,
                platform: .macos,
                expectedStage: stage,
                nativeOverlay: true,
                verifiedCapability: store.verifiedOnboardingCapability
            ) {
                guard self.requestSequence == sequence,
                      Self.triggerKey(for: store) == keyAtStart,
                      store.stateGeneration == generationAtStart,
                      Self.shouldLoadPreflight(for: store)
                else { return }
                self.report = overlaid
                self.diagnostics = resolved
            }
        }
        inFlightTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if requestSequence == sequence {
            inFlightTask = nil
        }
    }

    private func cancelInFlightPreflight() {
        inFlightTask?.cancel()
        inFlightTask = nil
        requestSequence &+= 1
    }

    static func triggerKey(for store: HostStore) -> TriggerKey {
        TriggerKey(lifecycle: store.lifecycle, isOnboardingInProgress: store.isOnboardingInProgress)
    }

    private static func shouldLoadPreflight(for store: HostStore) -> Bool {
        guard !store.isOnboardingInProgress, store.lifecycle != .notConfigured else {
            return false
        }
        switch store.lifecycle {
        case .degraded, .stopped, .failed:
            return true
        default:
            return false
        }
    }
}

struct DashboardView: View {
    let store: HostStore

    var compact = false
    @State private var preflight = DashboardPreflightCoordinator()

    var body: some View {
        let remediation = showsOnboardingWizard ? nil : DashboardPresentation.remediation(
            lifecycle: store.lifecycle,
            owner: store.owner,
            agentRegistrationState: store.agentRegistrationState,
            hasConfiguration: store.hasConfiguration(),
            preflightReport: preflight.report,
            preflightDiagnostics: preflight.diagnostics
        )
        let extraError = showsOnboardingWizard ? nil : DashboardPresentation.additionalErrorBanner(
            lifecycle: store.lifecycle,
            lastError: store.lastError,
            remediation: remediation
        )

        Group {
            if store.lifecycle == .ready && !showsOnboardingWizard {
                ReadyOverview(store: store, compact: compact, error: extraError)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if showsOnboardingWizard {
                            OnboardingView(store: store)
                        } else if store.lifecycle == .migrationRequired {
                            HostStatusHeader(lifecycle: store.lifecycle)
                            MigrationView(store: store)
                        } else {
                            ServiceOverviewView(
                                store: store,
                                remediation: remediation,
                                repairAndStart: { await preflight.performRepairAndStart(store: store) },
                                recheckRecovery: { await preflight.performRecheck(store: store) }
                            )
                        }

                        if !showsOnboardingWizard, let loginWarning = store.loginItemWarning {
                            Label(loginWarning, systemImage: "exclamationmark.triangle.fill")
                                .font(.callout)
                                .foregroundStyle(.orange)
                                .textSelection(.enabled)
                        }

                        if let extraError {
                            Text(extraError)
                                .font(.callout)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(24)
                }
            }
        }
        .task(id: DashboardPreflightCoordinator.triggerKey(for: store)) {
            await preflight.handleLifecycleTask(store: store)
        }
    }

    private var showsOnboardingWizard: Bool {
        store.lifecycle == .notConfigured || store.isOnboardingInProgress
    }
}

private struct ServiceOverviewView: View {
    let store: HostStore
    let remediation: DashboardRemediation?
    let repairAndStart: () async -> Void
    let recheckRecovery: () async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let remediation {
                ContentUnavailableView {
                    Label(remediation.title, systemImage: store.lifecycle.symbolName)
                } description: {
                    Text(remediation.message)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                } actions: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { actions(for: remediation) }
                        VStack(spacing: 10) { actions(for: remediation) }
                    }
                    if case .online = store.workspace.presence.state, store.lifecycle != .stopped {
                        OverviewClientLink(store: store).font(.callout)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 340)
            } else {
                OverviewHeader(store: store)
            }
        }
    }

    @ViewBuilder private func actions(for remediation: DashboardRemediation) -> some View {
        Button(remediation.primaryButtonTitle) { perform(remediation.primaryAction) }
            .buttonStyle(.borderedProminent)
            .disabled(store.isBusy)
        ForEach(remediation.secondaryActions) { action in
            Button(action.title) { perform(action) }
                .buttonStyle(.bordered)
                .disabled(store.isBusy || (action == .recheck && store.isRefreshingStatus))
        }
    }

    private func perform(_ action: DashboardRemediationAction) {
        switch action {
        case .openLoginItems:
            store.openLoginItemsSettings()
        case .openHostRecovery:
            store.requestedDiagnosticsFocus = .hostRecovery
            store.workspace.navigate(.diagnostics)
        case .openDesktopRelease:
            NSWorkspace.shared.open(OnboardingFixURL.desktop.url)
        case .repairAndStartService:
            Task {
                await repairAndStart()
            }
        case .recheck:
            Task {
                await recheckRecovery()
            }
        case .openDiagnostics:
            store.requestedDiagnosticsFocus = .overview
            store.workspace.navigate(.diagnostics)
        case .returnToOnboarding:
            store.beginOnboarding()
        }
    }
}

private struct MigrationView: View {
    let store: HostStore
    @Environment(\.dismiss) private var dismiss
    @State private var confirmsTakeover = false

    var body: some View {
        InfoCard("发现现有 Homebrew 服务") {
            Text("接管会复用现有配置和 iPad Token，停止 Homebrew 后台服务，再启动 App 内签名的 agentd。Homebrew formula 会保留，接管失败时自动恢复。")
                .foregroundStyle(.secondary)
            HStack {
                Button("确认并接管") { confirmsTakeover = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isBusy)
                Button("先保持现状") { dismiss() }
            }
        }
        .alert("接管 Homebrew 服务？", isPresented: $confirmsTakeover) {
            Button("取消", role: .cancel) {}
            Button("开始接管") {
                Task { await store.takeOverHomebrew() }
            }
        } message: {
            Text("切换期间 iPhone 和 iPad 会短暂断开；失败时会自动恢复旧服务。")
        }
    }
}

#if DEBUG
    #Preview("服务可用") {
        DashboardView(store: .preview(.ready))
    }

    #Preview("首次设置") {
        DashboardView(store: .preview(.notConfigured))
    }
#endif
