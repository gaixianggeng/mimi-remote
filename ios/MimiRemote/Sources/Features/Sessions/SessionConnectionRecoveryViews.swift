import SwiftUI

/// 会话主界面连接失败的三段诊断解析：复用设置页 `ConnectionFailureGuidance.diagnosis(...)`，
/// 同时严格排除鉴权失效与策略拒绝终态，避免覆盖重新配对引导。
@MainActor
enum SessionListFailureDiagnosisResolver {
    static func resolve(
        rawMessage: String,
        route: ConnectionProfileRoute?,
        activeTermination: ConnectionTerminationStatus?,
        requiresRePairing: Bool,
        tailcatExperimentEnabled: Bool,
        hasActiveMimiEntitlement: Bool,
        latestTailcatFailure: TailcatConnectionFailure?,
        networkEnvironment: TailcatNetworkEnvironment?
    ) -> ConnectionFailureDiagnosis? {
        guard activeTermination == nil, !requiresRePairing else {
            return nil
        }
        let classified = SessionConnectionAutoRecoveryInput.classifyNonRecoverableFailure(
            connectionStatus: .failed(rawMessage),
            lastError: nil,
            appTermination: activeTermination,
            sessionTermination: nil,
            requiresRePairing: requiresRePairing,
            sessionErrorCategory: nil,
            latestTailcatFailure: latestTailcatFailure
        )
        guard !classified.isAuthentication, !classified.isPolicy else {
            return nil
        }
        return ConnectionFailureGuidance.diagnosis(
            from: rawMessage,
            route: route,
            activeTermination: nil,
            tailcatExperimentEnabled: tailcatExperimentEnabled,
            hasActiveMimiEntitlement: hasActiveMimiEntitlement,
            latestTailcatFailure: latestTailcatFailure,
            networkEnvironment: networkEnvironment
        )
    }
}

/// 列表有可见会话时的轻量顶部重连条幅状态。
struct SessionListReconnectBannerState: Equatable {
    enum Kind: Equatable {
        case offline
        case connectionFailed
        case policyRejected
    }

    let kind: Kind
    let message: String
    let allowsRetry: Bool
    let showsDiagnosticsAction: Bool

    @MainActor
    static func resolve(
        presentationState: SessionListPresentationState,
        hasNoConfiguredHost: Bool,
        isEstablishingConnection: Bool,
        connectionStatus: ConnectionStatus,
        isMissingTailcatEndpoint: Bool,
        isNetworkUnavailable: Bool,
        appTermination: ConnectionTerminationStatus?,
        sessionTermination: ConnectionTerminationStatus?,
        requiresRePairing: Bool,
        sessionErrorCategory: UserFacingErrorCategory?,
        latestTailcatFailure: TailcatConnectionFailure?,
        networkEnvironment: TailcatNetworkEnvironment?
    ) -> Self? {
        guard presentationState == .content,
              !hasNoConfiguredHost,
              !isEstablishingConnection else {
            return nil
        }
        guard appTermination == nil,
              sessionTermination == nil,
              !requiresRePairing,
              sessionErrorCategory != .authenticationExpired else {
            return nil
        }

        if isNetworkUnavailable {
            return SessionListReconnectBannerState(
                kind: .offline,
                message: L10n.text("ui.session_reconnect_banner_offline"),
                allowsRetry: true,
                showsDiagnosticsAction: true
            )
        }

        let rawMessage: String
        switch connectionStatus {
        case .failed(let message):
            rawMessage = message
        case .connected, .idle:
            guard isMissingTailcatEndpoint else { return nil }
            rawMessage = L10n.text("ui.connection_interrupted")
        case .testing:
            return nil
        }

        let classified = SessionConnectionAutoRecoveryInput.classifyNonRecoverableFailure(
            connectionStatus: .failed(rawMessage),
            lastError: nil,
            appTermination: appTermination,
            sessionTermination: sessionTermination,
            requiresRePairing: requiresRePairing,
            sessionErrorCategory: sessionErrorCategory,
            latestTailcatFailure: latestTailcatFailure
        )
        if classified.isAuthentication {
            return nil
        }
        if classified.isPolicy {
            return SessionListReconnectBannerState(
                kind: .policyRejected,
                message: UserFacingError(rawMessage: rawMessage).message,
                allowsRetry: false,
                showsDiagnosticsAction: true
            )
        }

        let message = conciseFailureMessage(
            raw: rawMessage,
            latestTailcatFailure: latestTailcatFailure,
            networkEnvironment: networkEnvironment
        )
        return SessionListReconnectBannerState(
            kind: .connectionFailed,
            message: message,
            allowsRetry: true,
            showsDiagnosticsAction: true
        )
    }

    @MainActor
    private static func conciseFailureMessage(
        raw: String,
        latestTailcatFailure: TailcatConnectionFailure?,
        networkEnvironment: TailcatNetworkEnvironment?
    ) -> String {
        let vpnOrProxy = latestTailcatFailure?.vpnOrProxyActive
            ?? networkEnvironment?.vpnOrProxyActive
            ?? false
        let cause = latestTailcatFailure?.resolvedCause
        if cause == .relayUnreachable || raw.lowercased().contains("relay_unreachable") {
            return vpnOrProxy
                ? L10n.text("ui.session_reconnect_banner_relay_unreachable_vpn_proxy")
                : L10n.text("ui.session_reconnect_banner_relay_unreachable")
        }
        if cause == .peerUnreachable || raw.lowercased().contains("peer_unreachable") {
            return L10n.text("ui.session_reconnect_banner_peer_unreachable")
        }
        if cause == .hostServiceUnavailable {
            return L10n.text("ui.session_reconnect_banner_host_service_unavailable")
        }
        let userMessage = UserFacingError(rawMessage: raw).message.trimmingCharacters(in: .whitespacesAndNewlines)
        return userMessage.isEmpty ? L10n.text("ui.connection_interrupted") : userMessage
    }
}

/// 在不把 `TailcatExperimentController` 强加为 `SessionListView` 必填 `@EnvironmentObject` 的前提下，
/// 安全订阅其故障诊断发布。
private struct OptionalTailcatFailureObserver<Content: View>: View {
    let controller: TailcatExperimentController?
    @ViewBuilder let content: (TailcatConnectionFailure?, TailcatNetworkEnvironment?) -> Content

    var body: some View {
        if let controller {
            ActiveTailcatFailureObserver(controller: controller, content: content)
        } else {
            content(nil, nil)
        }
    }
}

private struct ActiveTailcatFailureObserver<Content: View>: View {
    @EnvironmentObject private var appStore: AppStore
    @ObservedObject var controller: TailcatExperimentController
    @ViewBuilder let content: (TailcatConnectionFailure?, TailcatNetworkEnvironment?) -> Content

    var body: some View {
        content(
            controller.activeFailure(for: appStore.activeConnectionProfileID),
            controller.currentNetworkEnvironment
        )
    }
}

/// 会话列表整页错误态（`.runtimeUnavailable` / `.loadFailed` / `.networkUnavailable`）。
/// 连接失败且非鉴权终态时展示三段链路诊断与「检查连接」快捷入口。
struct SessionListFailureUnavailableView: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @Environment(\.hasActiveMimiEntitlement) private var hasActiveMimiEntitlement

    let state: SessionListPresentationState
    let tokens: ThemeTokens
    let onRetry: () -> Void
    let onOpenConnection: (() -> Void)?

    var body: some View {
        OptionalTailcatFailureObserver(controller: sessionStore.tailcatExperimentController) { latestFailure, networkEnvironment in
            content(latestFailure: latestFailure, networkEnvironment: networkEnvironment)
        }
    }

    @ViewBuilder
    private func content(
        latestFailure: TailcatConnectionFailure?,
        networkEnvironment: TailcatNetworkEnvironment?
    ) -> some View {
        switch state {
        case .networkUnavailable:
            failureContent(
                title: L10n.text("ui.network_is_unavailable"),
                systemImage: "wifi.slash",
                fallbackMessage: L10n.text("ui.the_network_is_unavailable_and_synchronization_has_been"),
                diagnosis: nil,
                allowsRetry: true,
                showsCheckConnection: false
            )
        case .runtimeUnavailable(let fallbackMessage):
            let rawMessage = rawConnectionFailureMessage(fallback: fallbackMessage)
            let activeTermination = appStore.connectionTermination ?? sessionStore.connectionTermination
            let classified = SessionConnectionAutoRecoveryInput.classifyNonRecoverableFailure(
                connectionStatus: .failed(rawMessage),
                lastError: appStore.lastError,
                appTermination: appStore.connectionTermination,
                sessionTermination: sessionStore.connectionTermination,
                requiresRePairing: appStore.requiresRePairing,
                sessionErrorCategory: sessionStore.errorPresentation?.category,
                latestTailcatFailure: latestFailure
            )
            let diagnosis = SessionListFailureDiagnosisResolver.resolve(
                rawMessage: rawMessage,
                route: appStore.activeConnectionProfile?.connectionRoute,
                activeTermination: activeTermination,
                requiresRePairing: appStore.requiresRePairing,
                tailcatExperimentEnabled: appStore.isTailcatExperimentModeEnabled,
                hasActiveMimiEntitlement: hasActiveMimiEntitlement,
                latestTailcatFailure: latestFailure,
                networkEnvironment: networkEnvironment
            )
            let allowsRetry = activeTermination == nil
                && !appStore.requiresRePairing
                && !classified.isAuthentication
                && !classified.isPolicy
            failureContent(
                title: L10n.text("ui.session_runtime_unavailable"),
                systemImage: "exclamationmark.triangle",
                fallbackMessage: fallbackMessage,
                diagnosis: diagnosis,
                allowsRetry: allowsRetry,
                showsCheckConnection: onOpenConnection != nil
            )
        case .loadFailed(let message):
            failureContent(
                title: L10n.text("ui.session_loading_failed"),
                systemImage: "exclamationmark.triangle",
                fallbackMessage: message,
                diagnosis: nil,
                allowsRetry: true,
                showsCheckConnection: onOpenConnection != nil
            )
        default:
            EmptyView()
        }
    }

    private func rawConnectionFailureMessage(fallback: String) -> String {
        if case .failed(let statusMessage) = appStore.connectionStatus,
           !statusMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return statusMessage
        }
        if let lastError = appStore.lastError,
           !lastError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return lastError
        }
        return fallback
    }

    private func failureContent(
        title: String,
        systemImage: String,
        fallbackMessage: String,
        diagnosis: ConnectionFailureDiagnosis?,
        allowsRetry: Bool,
        showsCheckConnection: Bool
    ) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            if let diagnosis {
                ConnectionFailureDiagnosisView(
                    diagnosis: diagnosis,
                    tokens: tokens,
                    style: .centeredCompact,
                    summaryAccessibilityIdentifier: "sessions.empty.diagnosisSummary",
                    stepsAccessibilityIdentifier: "sessions.empty.diagnosisSteps"
                )
            } else {
                Text(fallbackMessage)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    actionButtons(
                        allowsRetry: allowsRetry,
                        showsCheckConnection: showsCheckConnection
                    )
                }
                VStack(spacing: 10) {
                    actionButtons(
                        allowsRetry: allowsRetry,
                        showsCheckConnection: showsCheckConnection
                    )
                }
            }
        }
        .accessibilityIdentifier("sessions.empty.failure")
    }

    @ViewBuilder
    private func actionButtons(
        allowsRetry: Bool,
        showsCheckConnection: Bool
    ) -> some View {
        if allowsRetry {
            Button(L10n.text("ui.try_again"), action: onRetry)
                .buttonStyle(.borderedProminent)
                .foregroundStyle(tokens.primaryActionForeground)
                .controlSize(.large)
                .tint(tokens.primaryAction)
                .accessibilityIdentifier("sessions.empty.retry")
        }
        if showsCheckConnection, let onOpenConnection {
            if allowsRetry {
                Button(L10n.text("ui.session_connection_check"), action: onOpenConnection)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityIdentifier("sessions.empty.checkConnection")
            } else {
                Button(L10n.text("ui.session_connection_check"), action: onOpenConnection)
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(tokens.primaryActionForeground)
                    .controlSize(.large)
                    .tint(tokens.primaryAction)
                    .accessibilityIdentifier("sessions.empty.checkConnection")
            }
        }
    }
}

/// 仅在自动恢复成功时通知宽屏列表补刷活跃目录分页，避免把 `@EnvironmentObject` 强加给 `SessionListView`。
struct SessionListAutoRecoveryWorkspaceSync: View {
    @ObservedObject var coordinator: SessionConnectionAutoRecovery
    let onAutoRecoverySucceeded: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: coordinator.lastAutoRecoverySuccessRevision) { _, _ in
                onAutoRecoverySucceeded()
            }
    }
}

/// 列表有可见会话时的轻量顶部连接异常条幅：提示简洁原因，支持一键重试与打开连接诊断。
/// 外层列表需先用 `SessionListReconnectBannerState.resolve(...) != nil` 门控，避免 `List` 在正常连接时分配空白行。
struct SessionListReconnectBannerContainer: View {
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore

    let presentationState: SessionListPresentationState
    let tokens: ThemeTokens
    let onRetry: () -> Void
    let onOpenConnection: (() -> Void)?

    var body: some View {
        OptionalTailcatFailureObserver(controller: sessionStore.tailcatExperimentController) { latestFailure, networkEnvironment in
            if let banner = SessionListReconnectBannerState.resolve(
                presentationState: presentationState,
                hasNoConfiguredHost: appStore.hasNoConfiguredHost,
                isEstablishingConnection: sessionStore.isEstablishingConnection,
                connectionStatus: appStore.connectionStatus,
                isMissingTailcatEndpoint: sessionStore.isMissingTailcatEndpoint,
                isNetworkUnavailable: sessionStore.isNetworkUnavailable,
                appTermination: appStore.connectionTermination,
                sessionTermination: sessionStore.connectionTermination,
                requiresRePairing: appStore.requiresRePairing,
                sessionErrorCategory: sessionStore.errorPresentation?.category,
                latestTailcatFailure: latestFailure,
                networkEnvironment: networkEnvironment
            ) {
                SessionListReconnectBannerView(
                    banner: banner,
                    tokens: tokens,
                    onRetry: onRetry,
                    onOpenConnection: onOpenConnection
                )
                .frame(maxWidth: WorkspaceStripLayout.maxContentWidth - 40, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
        }
    }
}

struct SessionListReconnectBannerView: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let banner: SessionListReconnectBannerState
    let tokens: ThemeTokens
    let onRetry: () -> Void
    let onOpenConnection: (() -> Void)?

    private var iconName: String {
        switch banner.kind {
        case .offline:
            return "wifi.slash"
        case .connectionFailed, .policyRejected:
            return "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    statusTrigger
                    actionsRow
                }
            } else {
                HStack(spacing: 10) {
                    statusTrigger
                    Spacer(minLength: 4)
                    actionsRow
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(tokens.elevatedSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(tokens.warning.opacity(0.32), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sessions.banner.reconnect")
    }

    @ViewBuilder
    private var statusTrigger: some View {
        if banner.showsDiagnosticsAction, let onOpenConnection {
            Button(action: onOpenConnection) {
                statusLabel(showsChevron: true)
            }
            .buttonStyle(.plain)
            .accessibilityHint(L10n.text("ui.session_reconnect_banner_diagnostics_hint"))
            .accessibilityIdentifier("sessions.banner.diagnostics")
        } else {
            statusLabel(showsChevron: false)
        }
    }

    private func statusLabel(showsChevron: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: iconName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tokens.warning)
                .accessibilityHidden(true)

            Text(banner.message)
                .font(themeStore.uiFont(.footnote, weight: .medium))
                .foregroundStyle(tokens.primaryText)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tokens.tertiaryText)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var actionsRow: some View {
        if banner.allowsRetry {
            Button(action: onRetry) {
                Text(L10n.text("ui.session_reconnect_banner_retry"))
                    .font(themeStore.uiFont(.footnote, weight: .semibold))
                    .foregroundStyle(tokens.primaryActionForeground)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(minHeight: 30)
                    .background(Capsule(style: .continuous).fill(tokens.primaryAction))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityIdentifier("sessions.banner.retry")
        }
    }
}
