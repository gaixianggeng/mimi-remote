import SwiftUI

struct MimiRelayStatusHeader: View {
    let symbol: String
    let title: String
    let detail: String
    var success = false
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let tint = success ? tokens.success : tokens.accentText
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 76, height: 76)
                .background(tint.opacity(0.11), in: Circle())
                .accessibilityHidden(true)
            Text(title)
                .font(themeStore.uiFont(.title2, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(themeStore.uiFont(.subheadline))
                .lineSpacing(4)
                .foregroundStyle(tokens.secondaryText)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }
}

struct MimiRelayTicket: View {
    let entitlement: ManagedConnectionEntitlement
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.locale) private var locale
    @ScaledMetric(relativeTo: .caption) private var badgeSize: CGFloat = 12
    @ScaledMetric(relativeTo: .title2) private var titleSize: CGFloat = 22
    @ScaledMetric(relativeTo: .subheadline) private var dateSize: CGFloat = 15

    private var legacy: Bool { entitlement.productID == ManagedConnectionProductID.betaRedemption }

    private var title: String {
        if legacy { return L10n.text("ui.relay_ticket_legacy") }
        let annual = entitlement.productID == ManagedConnectionProductID.annual
        return L10n.format("ui.relay_ticket_plan", L10n.text(annual ? "ui.relay_annual" : "ui.relay_monthly"))
    }

    private var badge: String {
        if legacy { return L10n.text("ui.relay_ticket_bound") }
        switch entitlement.status {
        case .trial: return L10n.text("ui.managed_subscription_trial_active")
        case .grace: return L10n.text("ui.relay_ticket_grace")
        case .active: return L10n.text("ui.relay_ticket_active")
        case .expired: return L10n.text("ui.relay_ended_title")
        case .revoked: return L10n.text("ui.relay_revoked_title")
        }
    }

    var body: some View {
        // 先保证套餐和有效期可读。并排放不下时让文字独占整行并自然换行。
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                details.fixedSize()
                Spacer(minLength: 12)
                Image("MimiRelayTicketArtwork")
                    .resizable()
                    .scaledToFit()
                    .frame(minWidth: 72, idealWidth: 72, maxWidth: 118, maxHeight: 118)
                    .accessibilityHidden(true)
            }
            details.fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(maxWidth: .infinity, minHeight: 158, alignment: .leading)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.15, green: 0.05, blue: 0.13),
                    Color(red: 0.28, green: 0.08, blue: 0.21),
                    Color(red: 0.47, green: 0.19, blue: 0.32)
                ],
                startPoint: .bottomLeading, endPoint: .topTrailing
            ),
            in: RoundedRectangle(cornerRadius: 22)
        )
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.managedSubscription.ticket")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(badge)
                .font(themeStore.uiFont(size: badgeSize, weight: .semibold))
                .padding(.horizontal, 11).padding(.vertical, 6)
                .background(.white.opacity(0.18), in: Capsule())
                .padding(.bottom, 8)
            Text(title).font(themeStore.uiFont(size: titleSize, weight: .bold))
            let date = entitlement.expiresAt.formatted(.dateTime.year().month().day().locale(locale))
            Text(entitlement.status == .trial
                ? L10n.format("ui.relay_ticket_trial", date)
                : L10n.format("ui.managed_subscription_valid_until", date))
                .font(themeStore.uiFont(size: dateSize))
        }
    }
}

/// 电脑启用、实际线路和 Apple 订阅分别判断。临时回退不能显示为试连成功。
enum MimiRelaySetup: Equatable {
    case pair, preserve, activating, offline, enable, retry, fallback, ready

    static func state(
        profileRoute: ConnectionProfileRoute?, currentRoute: ConnectionProfileRoute?, requiresPairing: Bool,
        connected: Bool, activating: Bool, hasNotice: Bool
    ) -> Self {
        guard let profileRoute, !requiresPairing else { return .pair }
        guard profileRoute.usesTailcat else { return .preserve }
        if activating { return .activating }
        guard connected else { return .offline }
        if profileRoute.isManaged { return currentRoute?.isManaged == true ? .ready : .fallback }
        return hasNotice ? .retry : .enable
    }

    var title: String {
        switch self {
        case .pair: L10n.text("ui.relay_setup_pair")
        case .preserve: L10n.text("ui.relay_setup_preserve")
        case .activating: L10n.text("ui.relay_activating")
        case .offline: L10n.text("ui.relay_setup_offline")
        case .enable: L10n.text("ui.relay_setup_title")
        case .retry: L10n.text("ui.relay_setup_failed")
        case .fallback: L10n.text("ui.relay_setup_fallback")
        case .ready: L10n.text("ui.relay_setup_ready")
        }
    }

    var detail: String {
        switch self {
        case .pair: L10n.text("ui.relay_setup_pair_detail")
        case .preserve: L10n.text("ui.relay_preserve_connection")
        case .offline: L10n.text("ui.relay_setup_offline_detail")
        case .fallback: L10n.text("ui.relay_setup_fallback_detail")
        case .ready: L10n.text("ui.relay_setup_ready_detail")
        case .enable, .retry, .activating: L10n.text("ui.relay_setup_detail")
        }
    }

    var symbol: String {
        switch self {
        case .pair: "qrcode.viewfinder"
        case .preserve: "network"
        case .offline: "wifi.slash"
        case .retry, .fallback: "exclamationmark.triangle"
        case .enable, .activating: "arrow.triangle.2.circlepath"
        case .ready: "checkmark"
        }
    }
}

enum MimiRelayDetail: Hashable {
    case devices(entitlementID: String)
    case connectionCheck(entitlementID: String, host: HostScope)

    func matches(entitlementID: String?, host: HostScope) -> Bool {
        switch self {
        case .devices(let id):
            return id == entitlementID
        case .connectionCheck(let id, let target):
            return id == entitlementID && target.profileID == host.profileID && target.installationID == host.installationID
        }
    }
}

struct MimiRelayDetailView: View {
    let detail: MimiRelayDetail
    let close: () -> Void
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var entitlementStore: ManagedConnectionEntitlementStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    private var isCurrent: Bool {
        detail.matches(
            entitlementID: entitlementStore.currentGrant?.entitlement.id,
            host: appStore.activeHostScope
        ) && entitlementStore.hasActiveEntitlement
    }

    var body: some View {
        Group {
            if isCurrent {
                switch detail {
                case .connectionCheck:
                    MimiRelayConnectionCheckView()
                case .devices:
                    let tokens = themeStore.tokens(for: colorScheme)
                    Form { ManagedConnectionDeviceListSection() }
                        .themedSettingsForm(tokens: tokens)
                        .settingsDetailPage(tokens: tokens, width: 520)
                        .navigationTitle(L10n.text("ui.relay_devices"))
                        .navigationBarTitleDisplayMode(.inline)
                }
            } else {
                Color.clear.onAppear(perform: close)
            }
        }
    }
}

struct MimiRelayMembershipView: View {
    let entitlement: ManagedConnectionEntitlement
    @Binding var showSetup: Bool
    let scan: () -> Void
    let manage: () -> Void
    let restore: () -> Void
    let plans: () -> Void
    let openDetail: (MimiRelayDetail) -> Void
    let busy: Bool
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var entitlementStore: ManagedConnectionEntitlementStore
    @EnvironmentObject private var controller: TailcatExperimentController
    @EnvironmentObject private var deviceStore: ManagedConnectionDeviceStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var switchTarget: HostScope?
    @State private var reconnecting = false
    @State private var reconnectFailed = false
    private var tokens: ThemeTokens { themeStore.tokens(for: colorScheme) }
    private var legacy: Bool { entitlement.productID == ManagedConnectionProductID.betaRedemption }
    private var profile: ConnectionProfile? { appStore.activeConnectionProfile }

    private var currentRoute: ConnectionProfileRoute? {
        ManagedConnectionDevicesView.currentRoute(
            profileRoute: profile?.connectionRoute,
            tailcatEnabled: controller.isEnabled, tailcatState: controller.state,
            fallbackRoute: appStore.savedFallbackConnectionRoute
        )
    }

    private var notice: String? {
        ManagedConnectionDevicesView.visibleRelayNotice(
            sessionStore.mimiRelayNotice, isActivating: sessionStore.isActivatingMimiRelay
        )
    }

    private var setup: MimiRelaySetup {
        .state(
            profileRoute: profile?.connectionRoute, currentRoute: currentRoute,
            requiresPairing: appStore.requiresRePairing,
            connected: appStore.connectionStatus.isConnected && (currentRoute?.isManaged != true
                || MimiRelayConnectionCheck.isManagedRouteActive(store: appStore, controller: controller)),
            activating: sessionStore.isActivatingMimiRelay, hasNotice: notice != nil
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if showSetup && !legacy {
                setupPage
            } else {
                management
            }
        }
        .padding(20)
        .task(id: entitlement.id) { await deviceStore.refreshDevices() }
        .onChange(of: appStore.activeConnectionProfileID) { _, _ in reconnectFailed = false }
        .sensoryFeedback(.success, trigger: setup) { _, state in state == .ready }
        .confirmationDialog(
            L10n.text("ui.relay_switch_confirm"),
            isPresented: Binding(get: { switchTarget != nil }, set: { if !$0 { switchTarget = nil } }),
            titleVisibility: .visible, presenting: switchTarget
        ) { target in
            Button(L10n.text("ui.relay_switch_to_free")) {
                Task {
                    guard target == appStore.activeHostScope else { return }
                    if await sessionStore.switchToFreeRelay() { showSetup = false }
                }
            }
            Button(L10n.text("ui.cancel"), role: .cancel) {}
        } message: { _ in Text(L10n.text("ui.relay_switch_detail")) }
    }

    @ViewBuilder
    private var setupPage: some View {
        MimiRelayStatusHeader(symbol: setup.symbol, title: setup.title, detail: setup.detail, success: setup == .ready)
        if let profile {
            group {
                row("desktopcomputer", profile.displayName, appStore.connectionStatus.title, accessory: false)
                Divider()
                row("network", L10n.text("ui.current_connection"),
                    ManagedConnectionDevicesView.connectionMethodTitle(route: currentRoute), accessory: false)
            }
        }
        if let notice {
            Label(notice, systemImage: "info.circle")
                .foregroundStyle(tokens.warning).font(themeStore.uiFont(.footnote))
        }
        if reconnectFailed && setup != .ready {
            Text(L10n.text("ui.relay_setup_again")).foregroundStyle(tokens.warning)
        }
        setupAction
            .disabled(busy || reconnecting || sessionStore.isSwitchingToFreeRelay)
        if let profile, profile.connectionRoute.isManaged, !appStore.requiresRePairing {
            if controller.hasFreeRoute(profileID: profile.id) {
                Button(L10n.text(sessionStore.isSwitchingToFreeRelay ? "ui.relay_switching" : "ui.relay_switch_to_free")) {
                    switchTarget = appStore.activeHostScope
                }
                .disabled(sessionStore.isSwitchingToFreeRelay || reconnecting || sessionStore.isActivatingMimiRelay)
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("settings.relay.mimi.switchToFree")
            } else {
                Text(L10n.text("ui.relay_leave_on_computer")).font(themeStore.uiFont(.footnote))
            }
        }
        Button { showSetup = false } label: {
            row("creditcard", L10n.text("ui.relay_back_account"), L10n.format(
                "ui.managed_subscription_valid_until", entitlement.expiresAt.formatted(date: .abbreviated, time: .omitted)
            ))
            .padding(.horizontal, 16)
            .background(tokens.settingsGroupBackground, in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var setupAction: some View {
        switch setup {
        case .activating:
            ProgressView().frame(maxWidth: .infinity, minHeight: 52)
        case .ready:
#if !targetEnvironment(macCatalyst)
            Button {
                openDetail(.connectionCheck(entitlementID: entitlement.id, host: appStore.activeHostScope))
            } label: {
                Label(L10n.text("ui.relay_check_entry"), systemImage: "cellularbars")
            }
            .buttonStyle(MimiRelayPrimaryStyle(tokens: tokens))
            .accessibilityIdentifier("settings.relay.mimi.test")
#endif
        case .pair, .preserve:
            Button(L10n.text("ui.relay_scan_computer"), action: scan)
                .buttonStyle(MimiRelayPrimaryStyle(tokens: tokens))
                .accessibilityIdentifier("settings.relay.mimi.scan")
        case .offline, .fallback:
            Button(action: reconnect) {
                if reconnecting { ProgressView().tint(tokens.primaryActionForeground) }
                else { Text(L10n.text("ui.reconnect")) }
            }
            .buttonStyle(MimiRelayPrimaryStyle(tokens: tokens))
            .accessibilityIdentifier("settings.relay.mimi.reconnect")
        case .enable, .retry:
            Button(L10n.text(setup == .retry ? "ui.relay_setup_retry" : "ui.relay_enable_current")) {
                guard let profile, profile.connectionRoute.usesTailcat, !profile.connectionRoute.isManaged else { return }
                controller.selectRelayService(.mimi, profileID: profile.id)
                sessionStore.reconcileMimiRelay(entitlementStore, retry: true)
            }
            .buttonStyle(MimiRelayPrimaryStyle(tokens: tokens))
            .accessibilityIdentifier("settings.relay.mimi.enable")
        }
    }

    private func reconnect() {
        guard let profile, !reconnecting else { return }
        reconnectFailed = false
        reconnecting = true
        Task {
            defer { reconnecting = false }
            guard profile.id == appStore.activeConnectionProfileID else { return }
            let ok = profile.connectionRoute.isManaged
                ? await sessionStore.retryManagedConnection()
                : await sessionStore.refreshAfterConnectionCommit(maxWait: 10)
            guard profile.id == appStore.activeConnectionProfileID else { return }
            reconnectFailed = !ok
        }
    }

    @ViewBuilder
    private var management: some View {
        MimiRelayTicket(entitlement: entitlement)
        if legacy || entitlement.status == .grace {
            Label(L10n.text(legacy ? "ui.relay_beta_detail" : "ui.relay_grace_detail"), systemImage: "info.circle")
                .font(themeStore.uiFont(.subheadline))
                .foregroundStyle(legacy ? tokens.secondaryText : tokens.warning)
        }
        Text(L10n.text("ui.relay_this_computer")).font(themeStore.uiFont(.headline))
        group {
            if !legacy {
                Button { showSetup = true } label: {
                    row("desktopcomputer", profile?.displayName ?? setup.title,
                        profile == nil ? L10n.text("ui.relay_scan_computer") : setup.title)
                }
                .accessibilityIdentifier("settings.relay.mimi.computer")
                Divider()
            }
            Button {
                openDetail(.devices(entitlementID: entitlement.id))
            } label: {
                row("laptopcomputer.and.iphone", L10n.text("ui.relay_devices"), deviceSummary)
            }
            .accessibilityIdentifier("settings.relay.mimi.devices")
        }
        Text(L10n.text("ui.relay_billing")).font(themeStore.uiFont(.headline))
        group {
            if legacy {
                Button(action: plans) { row("creditcard", L10n.text("ui.relay_plans")) }
            } else {
                managementButton
            }
            Divider()
            Button(action: restore) { row("arrow.clockwise", L10n.text("ui.restore_purchases")) }
                .disabled(busy)
                .accessibilityIdentifier("settings.managedSubscription.restore")
            if !legacy {
                Divider()
                Link(destination: AppExternalLinks.refund) {
                    row("arrow.up.right.square", L10n.text("ui.relay_refund"))
                }
            }
        }
        if !legacy {
            Text(L10n.text("ui.relay_billing_note"))
                .font(themeStore.uiFont(.footnote)).foregroundStyle(tokens.secondaryText)
        }
    }

    private var deviceSummary: String {
        if deviceStore.isRefreshing { return L10n.text("ui.managed_devices_loading") }
        if let error = deviceStore.errorMessage { return error }
        return L10n.format(
            "ui.relay_devices_count", deviceStore.macCount, ManagedConnectionDeviceStore.macLimit,
            deviceStore.mobileCount, ManagedConnectionDeviceStore.mobileLimit
        )
    }

    @ViewBuilder
    private var managementButton: some View {
#if targetEnvironment(macCatalyst)
        Link(destination: AppExternalLinks.manageSubscriptions) { managementLabel }
            .accessibilityIdentifier("settings.managedSubscription.manage")
#else
        Button(action: manage) { managementLabel }
            .accessibilityIdentifier("settings.managedSubscription.manage")
#endif
    }

    private var managementLabel: some View {
        row("creditcard", L10n.text("ui.relay_manage_apple"), L10n.text("ui.relay_billing_detail"))
    }

    private func group<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0, content: content)
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .background(tokens.settingsGroupBackground, in: RoundedRectangle(cornerRadius: 18))
    }

    private func row(_ icon: String, _ title: String, _ subtitle: String? = nil, accessory: Bool = true) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).frame(width: 24).foregroundStyle(tokens.accentText).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(themeStore.uiFont(.body)).foregroundStyle(tokens.primaryText)
                if let subtitle {
                    Text(subtitle).font(themeStore.uiFont(.footnote)).foregroundStyle(tokens.secondaryText)
                }
            }
            Spacer(minLength: 0)
            if accessory {
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(tokens.tertiaryText)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }
}
