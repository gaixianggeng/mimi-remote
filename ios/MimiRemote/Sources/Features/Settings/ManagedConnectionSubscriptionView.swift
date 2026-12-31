import StoreKit
import SwiftUI

struct ManagedConnectionSubscriptionView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var entitlementStore: ManagedConnectionEntitlementStore
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var tailcatController: TailcatExperimentController
    @ObservedObject var qrScannerPresentation: ConnectionQRCodeScannerPresentation
    var pushDetail: ((MimiRelayDetail) -> Void)?
    @State private var localDetail: MimiRelayDetail?
    @State private var selection: String?
    @State private var guide: MimiRelayGuide?
    @State private var afterGuide: GuideAction?
    @State private var notice: String?
    @State private var isManagingSubscription = false
    @State private var isScanningConnection = false
    @State private var wantsOffer = false
    @State private var showSetup = false
    @State private var checkedPending = false
    @State private var leavingPending = false
    @State private var purchaseInProgress = false
    @State private var restoring = false

    private enum GuideAction { case close, restore }
    private var tokens: ThemeTokens { themeStore.tokens(for: colorScheme) }
    private var busy: Bool { entitlementStore.isBusy || purchaseInProgress || restoring }

    private var displayStatus: ManagedConnectionEntitlementStore.Status {
        Self.displayStatus(entitlementStore.status, grant: entitlementStore.currentGrant, now: Date())
    }

    static func showsOffer(
        _ status: ManagedConnectionEntitlementStore.Status, wantsOffer: Bool
    ) -> Bool {
        switch status {
        case .available: true
        case .expired, .revoked: wantsOffer
        case .entitled(let entitlement): wantsOffer && entitlement.productID == ManagedConnectionProductID.betaRedemption
        default: false
        }
    }

    private var canRestore: Bool {
        !busy && entitlementStore.purchaseWait == nil && displayStatus != .pending
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                content
                footer
            }
            .padding(.bottom, 20)
            .foregroundStyle(tokens.primaryText)
        }
        .settingsDetailPage(tokens: tokens, width: 520)
        .navigationTitle(L10n.text("ui.managed_subscription_title"))
        .navigationBarTitleDisplayMode(.inline)
        .tint(tokens.accent)
        // 首次配对和添加电脑的扫码恢复由布尔导航呈现，子页须留在同一层级。
        // 局部状态放在会员卡 .id 之外，刷新权益时不丢失返回路径。
        .navigationDestination(item: $localDetail) { detail in
            MimiRelayDetailView(detail: detail) {
                if localDetail == detail { localDetail = nil }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if restoring {
                    ProgressView()
                } else if canRestore, entitlementStore.productsUnavailableReason == nil,
                          Self.showsOffer(displayStatus, wantsOffer: wantsOffer) {
                    restoreButton
                }
            }
        }
        .task {
            if entitlementStore.products.isEmpty, entitlementStore.purchaseWait == nil,
               !entitlementStore.isBusy || entitlementStore.status == .loading {
                await entitlementStore.load()
            }
            sessionStore.reconcileMimiRelay(entitlementStore, retry: true)
        }
        .task(id: entitlementStore.waitingProductID) {
            await entitlementStore.loadWaitingProductsIfNeeded()
        }
        .refreshable {
            guard !busy else { return }
            if entitlementStore.purchaseWait != nil { await checkPurchase() }
            else { await entitlementStore.load() }
        }
        .onChange(of: entitlementStore.currentGrant?.entitlement.id) { _, id in
            if id == nil { wantsOffer = false; showSetup = false }
            sessionStore.reconcileMimiRelay(entitlementStore, retry: true)
        }
        .onChange(of: sessionStore.isActivatingMimiRelay, initial: true) { _, activating in
            if activating { showSetup = true }
        }
        .onChange(of: appStore.connectionStatus.isConnected) { _, connected in
            if connected { sessionStore.reconcileMimiRelay(entitlementStore) }
        }
        .onChange(of: entitlementStore.purchaseWait) { oldWait, wait in
            checkedPending = false
            if oldWait != nil, wait == nil, entitlementStore.hasActiveEntitlement,
               !entitlementStore.isRedemptionEntitlement {
                showSetup = true
                wantsOffer = false
            }
        }
        .onChange(of: isManagingSubscription) { _, presented in
            if !presented { Task { await entitlementStore.refreshEntitlement() } }
        }
        .fullScreenCover(
            item: qrScannerPresentation.presentationBinding(for: .relaySubscription),
            onDismiss: { qrScannerPresentation.didDismiss(from: .relaySubscription) }
        ) { intent in
            QRCodeScannerSheet(
                onDismiss: qrScannerPresentation.dismiss,
                onChooseManualConnection: { qrScannerPresentation.dismiss() },
                onOpenManagedConnection: nil,
                purpose: .pairing,
                onCode: { await connectComputer($0, intent: intent) }
            )
        }
        .sheet(item: $guide, onDismiss: completeGuide) { topic in
            MimiRelayGuideView(
                topic: topic,
                continueFree: { afterGuide = .close; guide = nil },
                restore: canRestore ? { afterGuide = .restore; guide = nil } : nil
            )
        }
        .alert(L10n.text("ui.managed_subscription_title"), isPresented: Binding(
            get: { notice != nil }, set: { if !$0 { notice = nil } }
        )) {
            Button(L10n.text("ui.got_it"), role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
        .confirmationDialog(L10n.text("ui.relay_pending_confirm"), isPresented: $leavingPending, titleVisibility: .visible) {
            Button(L10n.text("ui.relay_pending_leave")) { entitlementStore.leavePendingPurchase() }
            Button(L10n.text("ui.cancel"), role: .cancel) {}
        }
#if !targetEnvironment(macCatalyst)
        .manageSubscriptionsSheet(isPresented: $isManagingSubscription)
#endif
        .accessibilityIdentifier("settings.managedSubscription.detail")
    }

    @ViewBuilder
    private var content: some View {
        if let wait = entitlementStore.purchaseWait {
            waiting(wait)
        } else if purchaseInProgress {
            checking
        } else {
            switch displayStatus {
            case .loading, .resolving:
                checking
            case .pending:
                waiting(.pending)
            case .entitled(let entitlement):
                if entitlement.productID == ManagedConnectionProductID.betaRedemption, wantsOffer {
                    offer
                    backToAccount
                } else {
                    MimiRelayMembershipView(
                        entitlement: entitlement, showSetup: $showSetup, scan: requestScan,
                        manage: { isManagingSubscription = true }, restore: restore,
                        plans: { wantsOffer = true }, openDetail: pushDetail ?? { localDetail = $0 },
                        busy: busy || isScanningConnection
                    )
                    .id(entitlement.id)
                }
            case .expired, .revoked:
                if wantsOffer {
                    offer
                } else {
                    ended
                }
            case .available:
                offer
            case .failed(let message):
                problem("ui.relay_verify_title", message, symbol: "exclamationmark.icloud")
                if entitlementStore.currentEvidence != nil {
                    Link(L10n.text("ui.relay_manage_apple"), destination: AppExternalLinks.manageSubscriptions)
                        .frame(minHeight: 44)
                }
            }
        }
    }

    private var checking: some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.large)
            Text(L10n.text("ui.managed_subscription_checking"))
        }
        .padding(.vertical, 80)
    }

    @ViewBuilder
    private var offer: some View {
        if let reason = entitlementStore.productsUnavailableReason {
            if reason == .notSoldInStorefront {
                VStack(spacing: 22) {
                    MimiRelayStatusHeader(
                        symbol: "globe", title: L10n.text("ui.relay_region_title"),
                        detail: L10n.text(Self.productsUnavailableKey(reason))
                    )
                    Button(L10n.text("ui.relay_free_options")) { guide = .compare }
                        .buttonStyle(MimiRelayPrimaryStyle(tokens: tokens))
                    restoreButton
                }
                .padding(20)
                .accessibilityIdentifier("settings.managedSubscription.productsUnavailable")
            } else {
                problem("ui.relay_store_title", L10n.text("ui.relay_store_detail"), symbol: "icloud.slash")
                    .accessibilityIdentifier("settings.managedSubscription.productsUnavailable")
            }
        } else {
            MimiRelayOfferView(
                products: entitlementStore.products, busy: busy, compare: { guide = .compare },
                buy: purchase, selection: $selection
            )
        }
    }

    private func problem(_ title: String, _ detail: String, symbol: String) -> some View {
        VStack(spacing: 18) {
            MimiRelayStatusHeader(symbol: symbol, title: L10n.text(title), detail: detail)
            freeNote
            Button(L10n.text("ui.retry")) { Task { await entitlementStore.load() } }
                .buttonStyle(MimiRelayPrimaryStyle(tokens: tokens))
                .disabled(busy)
            restoreButton
            Button(L10n.text("ui.relay_continue_free")) { dismiss() }
        }
        .padding(20)
    }

    private var ended: some View {
        let expired = displayStatus == .expired
        return VStack(spacing: 20) {
            MimiRelayStatusHeader(
                symbol: expired ? "clock" : "xmark.shield",
                title: L10n.text(expired ? "ui.relay_ended_title" : "ui.relay_revoked_title"),
                detail: L10n.text("ui.relay_ended_detail")
            )
            freeNote
            Button(L10n.text("ui.relay_plans")) { wantsOffer = true }
                .buttonStyle(MimiRelayPrimaryStyle(tokens: tokens))
            restoreButton
            Button(L10n.text("ui.relay_continue_free")) { dismiss() }
        }
        .padding(20)
    }

    private var freeNote: some View {
        Label(L10n.text("ui.relay_free_detail"), systemImage: "wifi")
            .font(themeStore.uiFont(.subheadline))
            .padding(16)
            .background(tokens.settingsGroupBackground, in: RoundedRectangle(cornerRadius: 16))
    }

    private func waiting(_ wait: ManagedConnectionEntitlementStore.PurchaseWait) -> some View {
        let sync = wait == .sync
        return VStack(spacing: 20) {
            MimiRelayStatusHeader(
                symbol: sync ? "arrow.triangle.2.circlepath" : "clock",
                title: L10n.text(sync ? "ui.relay_sync_title" : "ui.relay_pending_title"),
                detail: L10n.text(sync ? "ui.relay_sync_detail" : "ui.relay_pending_detail")
            )
            if let id = entitlementStore.waitingProductID, ManagedConnectionProductID.all.contains(id) {
                let name = entitlementStore.products.first(where: { $0.id == id })?.displayName
                    ?? L10n.text(id == ManagedConnectionProductID.annual ? "ui.relay_annual" : "ui.relay_monthly")
                Label(name, systemImage: "creditcard")
                    .font(themeStore.uiFont(.headline))
            }
            if busy { ProgressView() }
            if checkedPending && !sync {
                Text(L10n.text("ui.relay_pending_checked")).foregroundStyle(tokens.secondaryText)
            }
            Button(L10n.text(sync ? "ui.relay_sync_retry" : "ui.relay_pending_retry")) {
                Task { await checkPurchase() }
            }
            .buttonStyle(MimiRelayPrimaryStyle(tokens: tokens))
            .disabled(busy)
            .accessibilityIdentifier("settings.managedSubscription.checkPurchase")
            Button(L10n.text("ui.relay_continue_free")) { dismiss() }
            if !sync {
                Button(L10n.text("ui.relay_pending_exit")) { leavingPending = true }
                    .font(themeStore.uiFont(.footnote))
                    .disabled(busy)
            }
        }
        .padding(20)
    }

    private func checkPurchase() async {
        await entitlementStore.retryPurchase()
        checkedPending = entitlementStore.purchaseWait == .pending
        if entitlementStore.purchaseWait == .sync {
            notice = L10n.text("ui.relay_sync_detail")
        }
    }

    private var backToAccount: some View {
        Button(L10n.text("ui.relay_back_account")) { wantsOffer = false }
            .frame(minHeight: 44)
    }

    private var restoreButton: some View {
        Button(L10n.text("ui.restore_purchases"), action: restore)
            .disabled(busy)
            .accessibilityIdentifier("settings.managedSubscription.restore")
    }

    private var footer: some View {
        let columns = [GridItem(.adaptive(minimum: 80), spacing: 4)]
        return LazyVGrid(columns: columns, spacing: 2) {
            Button(L10n.text("ui.relay_hosting")) { guide = .hosting }.frame(minHeight: 44)
            Button(L10n.text("ui.relay_help_title")) { guide = .help }
                .frame(minHeight: 44)
                .accessibilityIdentifier("settings.managedSubscription.help")
            Link(L10n.text("ui.terms_of_use"), destination: AppExternalLinks.termsOfUse).frame(minHeight: 44)
            Link(L10n.text("ui.privacy_policy"), destination: AppExternalLinks.privacyPolicy).frame(minHeight: 44)
        }
        .font(themeStore.uiFont(.footnote))
        .padding(.horizontal, 14)
    }

    private func completeGuide() {
        defer { afterGuide = nil }
        switch afterGuide {
        case .close: dismiss()
        case .restore: restore()
        case nil: break
        }
    }

    private func restore() {
        guard canRestore else { return }
        restoring = true
        Task {
            defer { restoring = false }
            switch await entitlementStore.restorePurchases() {
            case .restored:
                wantsOffer = false
                showSetup = appStore.activeConnectionProfile == nil
                notice = L10n.text("ui.relay_restored_detail")
            case .redemptionOnly:
                notice = L10n.text("ui.relay_restore_beta")
            case .noActiveSubscription:
                notice = L10n.text("ui.relay_restore_no_plan")
            case nil:
                notice = entitlementStore.restoreErrorMessage
                checkedPending = entitlementStore.purchaseWait == .pending
            }
        }
    }

    private func purchase(_ product: ManagedConnectionProduct) {
        guard !busy, StoreKit.AppStore.canMakePayments,
              MimiRelayOfferView.selected(selection, in: entitlementStore.products) == product else { return }
        let target = appStore.activeHostScope
        purchaseInProgress = true
        Task {
            defer { purchaseInProgress = false }
            switch await entitlementStore.purchase(productID: product.id, expected: product) {
            case .purchased:
                guard entitlementStore.currentGrant?.entitlement.productID == product.id,
                      entitlementStore.hasActiveEntitlement else { return }
                wantsOffer = false
                showSetup = true
                // 只为发起本次购买的电脑启用。恢复、延迟批准和浏览页面均不代表换线。
                guard target == appStore.activeHostScope, !appStore.requiresRePairing,
                      let profile = appStore.activeConnectionProfile, profile.connectionRoute.usesTailcat,
                      !profile.connectionRoute.isManaged else { return }
                tailcatController.selectRelayService(.mimi, profileID: profile.id)
                sessionStore.reconcileMimiRelay(entitlementStore, retry: true)
            case .offerChanged:
                notice = L10n.text("ui.relay_offer_changed")
            case .failed(let message):
                if case .entitled = displayStatus { notice = message }
            case .pending, .sync, .cancelled, .superseded: break
            }
        }
    }

    private func requestScan() {
        guard entitlementStore.canPairNewDevice else { return }
        qrScannerPresentation.request(
            appStore.activeConnectionProfileID.map { .repairCurrentProfile(expectedProfileID: $0) }
                ?? .initialConnection,
            from: .relaySubscription
        )
    }

    private func connectComputer(_ raw: String, intent: ConnectionQRCodeScanIntent) async -> QRCodeScannerSubmissionResult {
        guard !isScanningConnection, intent.isValid(activeProfileID: appStore.activeConnectionProfileID),
              let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return .rejected(L10n.text("ui.the_current_mac_has_changed_please_try_again"))
        }
        isScanningConnection = true
        defer { isScanningConnection = false }
        do {
            let wasConfigured = appStore.isConfigured
            _ = try await sessionStore.applyPairingURL(url)
            // 手机已明确选了 Mimi；内置连接继续同一个开通流程，局域网与 Tailscale 保留原线路。
            if Self.shouldSelectMimiAfterPairing(route: appStore.activeConnectionProfile?.connectionRoute),
               let id = appStore.activeConnectionProfileID {
                tailcatController.selectRelayService(.mimi, profileID: id)
                if !wasConfigured { sessionStore.mimiRelaySetupProfileID = id }
            }
            showSetup = true
            sessionStore.reconcileMimiRelay(entitlementStore, retry: true)
            Task { @MainActor in
                _ = await sessionStore.refreshAfterConnectionCommit(maxWait: wasConfigured ? 10 : 45)
            }
            return .accepted(L10n.text("ui.this_mac_is_connected"))
        } catch let pairingError as PairingOnboardingAPIError {
            if pairingError.action == .openManagedConnection {
                return .requiresManagedConnection(pairingError.userFacingMessage)
            }
            return .onboardingFailure(pairingError.mapped)
        } catch {
            let attemptedRoute = ConnectionProfileRoute.fromPairingURL(url)
            let message = attemptedRoute == .lan && ConnectionFailureGuidance.isReachabilityFailure(error)
                ? ConnectionFailureGuidance.message(
                    for: error,
                    route: attemptedRoute,
                    hasActiveMimiEntitlement: entitlementStore.hasActiveEntitlement
                )
                : ManagedConnectionDevicesView.pairingErrorMessage(error)
            return .rejected(message)
        }
    }

    /// 中转开通页扫码后，只有内置连接自动选入 Mimi；局域网、Tailscale 与 HTTPS 保留用户所选连接方式。
    static func shouldSelectMimiAfterPairing(route: ConnectionProfileRoute?) -> Bool {
        route?.usesTailcat == true
    }

    /// 中转服务的短状态。还在检查时不显示，避免一闪而过的占位文字。
    static func statusSummary(_ status: ManagedConnectionEntitlementStore.Status) -> String? {
        switch status {
        case .loading, .resolving, .failed:
            return nil
        case .available:
            return L10n.text("ui.managed_subscription_not_active")
        case .pending:
            return L10n.text("ui.managed_subscription_short_pending")
        case .expired:
            return L10n.text("ui.managed_subscription_short_expired")
        case .revoked:
            return L10n.text("ui.managed_subscription_short_revoked")
        case .entitled(let entitlement):
            switch entitlement.status {
            case .trial:
                return L10n.text("ui.managed_subscription_short_trial")
            case .grace:
                return L10n.text("ui.managed_subscription_short_grace")
            case .active:
                return L10n.text("ui.managed_subscription_short_active")
            case .expired:
                return L10n.text("ui.managed_subscription_short_expired")
            case .revoked:
                return L10n.text("ui.managed_subscription_short_revoked")
            }
        }
    }

    /// 年付排在前面：远程连接是长期需求，年付是推荐方案。
    static func displayOrder(_ products: [ManagedConnectionProduct]) -> [ManagedConnectionProduct] {
        products.sorted { lhs, rhs in
            (lhs.id == ManagedConnectionProductID.annual ? 0 : 1)
                < (rhs.id == ManagedConnectionProductID.annual ? 0 : 1)
        }
    }

    /// 刷新时 Store 会短暂回到检查中。已有有效权益的人不该每次进页都看到购买页闪一下。
    static func displayStatus(
        _ status: ManagedConnectionEntitlementStore.Status,
        grant: ManagedConnectionEntitlementGrant?,
        now: Date
    ) -> ManagedConnectionEntitlementStore.Status {
        switch status {
        case .loading, .resolving:
            if let grant, grant.entitlement.expiresAt > now { return .entitled(grant.entitlement) }
            return status
        default:
            return status
        }
    }

    fileprivate static var privacyPoints: [(text: String, systemImage: String)] {
        [
            (L10n.text("ui.managed_privacy_content"), "lock"),
            (L10n.text("ui.managed_privacy_relay"), "arrow.left.arrow.right"),
            (L10n.text("ui.managed_privacy_stored"), "person.crop.circle.badge.xmark"),
            (L10n.text("ui.managed_privacy_location"), "mappin.and.ellipse"),
            (L10n.text("ui.managed_privacy_leave"), "hand.raised")
        ]
    }

    /// 只在中国大陆 App Store 销售（#1006）：其他地区拉不到商品时说清原因和免费替代，
    /// 不能显示成「暂时不可用」让人以为出了故障。
    static func productsUnavailableKey(
        _ reason: ManagedConnectionEntitlementStore.ProductsUnavailableReason
    ) -> String {
        switch reason {
        case .temporarilyUnavailable: "ui.managed_subscription_product_unavailable"
        case .notSoldInStorefront: "ui.managed_subscription_region_unavailable"
        }
    }

}

/// 用大白话说清三件事：内容谁能看、服务器知道什么、我们存什么。必须和隐私政策一致。
/// 内容重要但不是每次都要读，所以放到下一层；开通页只留一个入口。
struct ManagedConnectionPrivacyView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        Form {
            Section {
                ForEach(ManagedConnectionSubscriptionView.privacyPoints, id: \.text) { point in
                    HStack(spacing: SettingsLayoutMetrics.iconSpacing) {
                        Image(systemName: point.systemImage)
                            .font(.system(size: SettingsLayoutMetrics.symbolPointSize, weight: .regular))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(tokens.settingsIconTint)
                            .frame(width: SettingsLayoutMetrics.iconSlot)
                            .accessibilityHidden(true)
                        Text(point.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    // 多行正文要有上下留白，否则文字会贴到分隔线上。
                    .padding(.vertical, 12)
                    .settingsRow()
                    .alignmentGuide(.listRowSeparatorLeading) { _ in
                        SettingsLayoutMetrics.iconSlot + SettingsLayoutMetrics.iconSpacing
                    }
                }
            } header: {
                SettingsGroupHeader(showsDivider: false)
            }
            .settingsGroupRowStyle()
        }
        .themedSettingsForm(tokens: tokens)
        .settingsDetailPage(tokens: tokens)
        .navigationTitle(L10n.text("ui.managed_privacy_title"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.managedSubscription.privacy.detail")
    }
}
