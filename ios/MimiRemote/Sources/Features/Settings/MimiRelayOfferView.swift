import StoreKit
import SwiftUI

struct MimiRelayPrimaryStyle: ButtonStyle {
    let tokens: ThemeTokens
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 52)
            .foregroundStyle(tokens.primaryActionForeground)
            .background(tokens.primaryAction, in: Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.76 : 1) : 0.55)
    }
}

struct MimiRelayArtwork: View {
    var body: some View {
        Image("MimiRelayHero")
            .resizable()
            .scaledToFit()
            .accessibilityHidden(true)
    }
}

extension ManagedConnectionProduct {
    var relayPlanName: String {
        L10n.text(id == ManagedConnectionProductID.annual ? "ui.relay_annual" : "ui.relay_monthly")
    }

    var relayPrice: String {
        L10n.format("ui.managed_subscription_price_period", displayPrice, displayPeriod)
    }

    var relayTrial: String? {
        guard isEligibleForTrial, let displayTrialPeriod, !displayTrialPeriod.isEmpty else { return nil }
        return displayTrialPeriod
    }

    var relayPurchaseTitle: String {
        if let relayTrial { return L10n.format("ui.relay_trial_action", relayTrial) }
        return L10n.format("ui.relay_subscribe_action", relayPrice)
    }

    var relayRenewal: String {
        relayTrial != nil
            ? L10n.format("ui.relay_trial_renewal", relayPrice)
            : L10n.format("ui.relay_paid_renewal", displayPrice, relayPrice)
    }
}

/// 方案按钮只切换选择。确认按钮和续订说明始终读取同一份 StoreKit 报价。
struct MimiRelayOfferView: View {
    let products: [ManagedConnectionProduct]
    let busy: Bool
    let compare: () -> Void
    let buy: (ManagedConnectionProduct) -> Void
    @Binding var selection: String?
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    private var tokens: ThemeTokens { themeStore.tokens(for: colorScheme) }

    static func selected(_ id: String?, in products: [ManagedConnectionProduct]) -> ManagedConnectionProduct? {
        products.first { $0.id == id } ?? products.first { $0.id == ManagedConnectionProductID.annual } ?? products.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MimiRelayArtwork()
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(L10n.text("ui.relay_offer_title"))
                        .font(themeStore.uiFont(.title2, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Text(L10n.text("ui.relay_offer_intro"))
                        .font(themeStore.uiFont(.subheadline))
                        .foregroundStyle(tokens.secondaryText)
                        .lineSpacing(3)
                        .accessibilityIdentifier("settings.managedSubscription.intro")
                }
                VStack(alignment: .leading, spacing: 10) {
                    benefit("desktopcomputer", L10n.text("ui.relay_offer_computer"))
                    benefit("lock.shield", L10n.text("ui.relay_offer_encryption"))
                    benefit("laptopcomputer.and.iphone", L10n.format(
                        "ui.relay_offer_limits", ManagedConnectionDeviceStore.macLimit,
                        ManagedConnectionDeviceStore.mobileLimit
                    ))
                }
                .accessibilityIdentifier("settings.managedSubscription.benefits")

                if let selected = Self.selected(selection, in: products) {
                    VStack(spacing: 5) {
                        ViewThatFits(in: .horizontal) {
                            HStack { cycleTitle.fixedSize(); Spacer(); compareButton.fixedSize() }
                            VStack(alignment: .leading, spacing: 0) { cycleTitle; compareButton }
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        planPicker(selected: selected)
                    }
                    checkout(selected)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var cycleTitle: some View {
        Text(L10n.text("ui.relay_offer_cycle"))
            .font(themeStore.uiFont(.headline))
            .accessibilityAddTraits(.isHeader)
    }

    private var compareButton: some View {
        Button(action: compare) {
            HStack(spacing: 3) {
                Text(L10n.text("ui.relay_compare_title"))
                Image(systemName: "chevron.forward").font(.caption2)
            }
            .font(themeStore.uiFont(.subheadline, weight: .medium))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("settings.managedSubscription.compare")
    }

    private func benefit(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tokens.accentText)
                .frame(width: 23)
                .accessibilityHidden(true)
            Text(text).font(themeStore.uiFont(.subheadline))
        }
    }

    private func planPicker(selected: ManagedConnectionProduct) -> some View {
        let stacked = typeSize >= .xxLarge
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        return layout {
            ForEach(ManagedConnectionSubscriptionView.displayOrder(products)) { product in
                let checked = product.id == selected.id
                Button {
                    selection = product.id
                } label: {
                    planCard(product, checked: checked)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(checked ? .isSelected : [])
                .accessibilityIdentifier("settings.managedSubscription.product.\(product.id)")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .disabled(busy)
    }

    private func planCard(_ product: ManagedConnectionProduct, checked: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(product.relayPlanName).font(themeStore.uiFont(.subheadline, weight: .semibold))
                Spacer(minLength: 3)
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(checked ? tokens.accent : tokens.tertiaryText)
                    .accessibilityHidden(true)
            }
            Text(product.relayPrice)
                .font(themeStore.uiFont(.title3, weight: .bold))
                .monospacedDigit()
            Text(detail(product))
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(checked ? tokens.accentText : tokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(13)
        .background(checked ? tokens.accentSoft : tokens.settingsGroupBackground, in: shape)
        .overlay { shape.strokeBorder(checked ? tokens.accent : tokens.border, lineWidth: checked ? 2 : 1) }
        .contentShape(shape)
    }

    private func detail(_ product: ManagedConnectionProduct) -> String {
        guard product.id == ManagedConnectionProductID.annual else { return L10n.text("ui.relay_monthly_detail") }
        if let monthly = products.first(where: { $0.id == ManagedConnectionProductID.monthly }),
           let saved = product.annualSavings(comparedTo: monthly) {
            return L10n.format("ui.relay_annual_saving", saved)
        }
        return L10n.text("ui.relay_annual_detail")
    }

    private func checkout(_ selected: ManagedConnectionProduct) -> some View {
        VStack(spacing: 7) {
            if StoreKit.AppStore.canMakePayments {
                Button { buy(selected) } label: {
                    HStack {
                        if busy { ProgressView().tint(tokens.primaryActionForeground) }
                        Text(selected.relayPurchaseTitle)
                    }
                }
                .buttonStyle(MimiRelayPrimaryStyle(tokens: tokens))
                .disabled(busy)
                .accessibilityIdentifier("settings.managedSubscription.buy")
                Text(selected.relayRenewal)
                    .font(themeStore.uiFont(.footnote, weight: .medium))
                    .accessibilityIdentifier("settings.managedSubscription.renewal")
                Text(L10n.text("ui.relay_cancel_terms"))
                    .foregroundStyle(tokens.secondaryText)
            } else {
                Text(L10n.text("ui.relay_payment_restricted"))
            }
            Text(L10n.text("ui.managed_subscription_region_notice"))
                .foregroundStyle(tokens.secondaryText)
                .accessibilityIdentifier("settings.managedSubscription.regionNotice")
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
        .font(themeStore.uiFont(.caption))
    }
}
