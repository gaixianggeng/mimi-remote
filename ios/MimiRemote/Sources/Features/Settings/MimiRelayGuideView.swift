import SwiftUI

enum MimiRelayGuide: String, Identifiable {
    case compare, hosting, help

    var id: String { rawValue }
    var title: String {
        switch self {
        case .compare: L10n.text("ui.relay_compare_title")
        case .hosting: L10n.text("ui.relay_hosting")
        case .help: L10n.text("ui.relay_help_title")
        }
    }
}

struct MimiRelayGuideView: View {
    let topic: MimiRelayGuide
    let continueFree: () -> Void
    let restore: (() -> Void)?
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    private var tokens: ThemeTokens { themeStore.tokens(for: colorScheme) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: topic == .compare ? 16 : 22) {
                    switch topic {
                    case .compare: comparison
                    case .hosting: hosting
                    case .help: help
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, topic == .compare ? 12 : 20)
                .font(themeStore.uiFont(.body))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if topic == .compare { comparisonActions }
            }
            .settingsDetailPage(tokens: tokens, width: 540)
            .navigationTitle(topic.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.complete")) { dismiss() }
                        .accessibilityIdentifier("settings.managedSubscription.closeGuide")
                }
            }
        }
        .tint(tokens.accent)
    }

    @ViewBuilder
    private var comparison: some View {
        paragraph("ui.relay_compare_head", "ui.relay_compare_intro", large: true)
        MimiRelayNetworkExample()
        paragraph("ui.relay_compare_free", "ui.relay_compare_free_detail")
        VStack(alignment: .leading, spacing: 0) {
            paragraph("ui.relay_compare_fee", "ui.relay_compare_fee_detail")
            hostingLink
        }
    }

    private var comparisonActions: some View {
        VStack(spacing: 0) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) {
                    freeButton.fixedSize(horizontal: true, vertical: false)
                    returnButton.frame(minWidth: 190)
                }
                VStack(spacing: 4) {
                    returnButton
                    freeButton
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(tokens.background)
    }

    private var returnButton: some View {
        Button(L10n.text("ui.relay_compare_return")) { dismiss() }
            .buttonStyle(MimiRelayPrimaryStyle(tokens: tokens))
            .accessibilityIdentifier("settings.managedSubscription.backToPlans")
    }

    private var freeButton: some View {
        Button(L10n.text("ui.relay_continue_free"), action: continueFree)
            .frame(minHeight: 44)
            .accessibilityIdentifier("settings.managedSubscription.continueFree")
    }

    private var hostingLink: some View {
        NavigationLink {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) { hosting }.padding(20)
            }
            .settingsDetailPage(tokens: tokens, width: 540)
            .navigationTitle(MimiRelayGuide.hosting.title)
            .navigationBarTitleDisplayMode(.inline)
        } label: {
            Label(L10n.text("ui.relay_hosting_title"), systemImage: "server.rack").frame(minHeight: 44)
        }
        .accessibilityIdentifier("settings.managedSubscription.hosting")
    }

    @ViewBuilder
    private var hosting: some View {
        paragraph("ui.relay_hosting_title", "ui.relay_hosting_detail", large: true)
        Text(L10n.text("ui.relay_custom_setup"))
            .lineSpacing(4)
        Link(destination: AppExternalLinks.selfHostedRelay) {
            Label(L10n.text("ui.relay_hosting_guide"), systemImage: "arrow.up.right")
        }
        .buttonStyle(MimiRelayPrimaryStyle(tokens: tokens))
    }

    @ViewBuilder
    private var help: some View {
        Text(L10n.text("ui.relay_help_detail")).lineSpacing(4)
        VStack(alignment: .leading, spacing: 0) {
            if let restore {
                Button(action: restore) {
                    Label(L10n.text("ui.restore_purchases"), systemImage: "arrow.clockwise")
                }
                .frame(minHeight: 48)
                Divider()
            }
            Link(destination: AppExternalLinks.manageSubscriptions) {
                Label(L10n.text("ui.relay_manage_apple"), systemImage: "creditcard")
            }
            .frame(minHeight: 48)
            Divider()
            Link(destination: AppExternalLinks.refund) {
                Label(L10n.text("ui.relay_refund"), systemImage: "arrow.uturn.backward")
            }
            .frame(minHeight: 48)
            Divider()
            hostingLink
            Divider()
            NavigationLink {
                ManagedConnectionPrivacyView()
            } label: {
                Label(L10n.text("ui.managed_privacy_title"), systemImage: "lock.shield")
                    .frame(minHeight: 48)
            }
            .accessibilityIdentifier("settings.managedSubscription.privacy")
            if let contact = CommunityContact.bundled {
                Divider()
                NavigationLink {
                    CommunitySettingsView(contact: contact)
                } label: {
                    Label(L10n.text("ui.join_user_group"), systemImage: "person.2").frame(minHeight: 48)
                }
                .accessibilityIdentifier("settings.managedSubscription.community")
            }
        }
        .padding(.horizontal, 16)
        .background(tokens.settingsGroupBackground, in: RoundedRectangle(cornerRadius: 18))
    }

    private func paragraph(_ title: String, _ body: String, large: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(L10n.text(title))
                .font(themeStore.uiFont(large ? .title2 : .headline, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Text(L10n.text(body))
                .font(themeStore.uiFont(.subheadline))
                .lineSpacing(4)
                .foregroundStyle(tokens.secondaryText)
        }
    }
}

/// 用户主动切换示例，与系统的实时网络和实际线路无关。
struct MimiRelayNetworkExample: View {
    @State private var away = true
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        VStack(alignment: .leading, spacing: 14) {
            Picker(L10n.text("ui.relay_compare_network"), selection: $away) {
                Text(L10n.text("ui.relay_compare_home")).tag(false)
                Text(L10n.text("ui.relay_compare_away")).tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("settings.managedSubscription.networkExample")
            VStack(spacing: 6) {
                HStack(spacing: 9) {
                    tile("desktopcomputer", tokens: tokens)
                    Rectangle().frame(height: 1).opacity(0.35)
                    Image(systemName: away ? "cloud" : "wifi")
                        .contentTransition(.symbolEffect(.replace))
                    Rectangle().frame(height: 1).opacity(0.35)
                    tile("iphone", tokens: tokens)
                }
                .font(.title2)
                .foregroundStyle(tokens.accentText)
                .accessibilityHidden(true)
                Text(L10n.text(away ? "ui.relay_compare_hop" : "ui.relay_compare_direct"))
                    .font(themeStore.uiFont(.caption, weight: .medium))
                    .foregroundStyle(tokens.secondaryText)
            }
            .padding(.vertical, 6)
            Label(L10n.text(away ? "ui.relay_compare_remote" : "ui.relay_compare_local"),
                  systemImage: away ? "info.circle" : "checkmark.circle")
            Label(L10n.text(away ? "ui.relay_compare_options" : "ui.relay_compare_priority"),
                  systemImage: "checkmark.circle.fill")
                .foregroundStyle(tokens.success)
        }
        .font(themeStore.uiFont(.subheadline))
        .padding(16)
        .background(tokens.settingsGroupBackground, in: RoundedRectangle(cornerRadius: 20))
    }

    private func tile(_ symbol: String, tokens: ThemeTokens) -> some View {
        Image(systemName: symbol)
            .frame(width: 52, height: 52)
            .background(tokens.accentSoft, in: RoundedRectangle(cornerRadius: 16))
    }
}
