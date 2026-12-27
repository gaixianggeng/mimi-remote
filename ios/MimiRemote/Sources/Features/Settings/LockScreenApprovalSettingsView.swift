import SwiftUI
import UIKit

/// 消息通知偏好与实际送达状态分开显示；自定义服务的信任确认只在需要时出现。
struct LockScreenApprovalSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var appStore: AppStore
    @EnvironmentObject private var store: LockScreenApprovalStore
    @AppStorage("agentd.developerMode") private var developerModeEnabled = false
    @State private var isBusy = false
    @State private var showsConsent = false
    @State private var consentID: String?
    @State private var consentURL = ""

    private var needsPermission: Bool {
        store.notificationsEnabled && (store.status == .permissionRequired || store.status == .notificationsDenied)
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        Form {
            Section {
                let label = VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.text("ui.push_receive_notifications"))
                        .font(themeStore.uiFont(.body))
                        .foregroundStyle(tokens.primaryText)
                    Text(store.notificationStatusDescription)
                        .font(themeStore.uiFont(.footnote))
                        .foregroundStyle(tokens.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if needsPermission {
                    label
                } else {
                    Toggle(isOn: toggleBinding) { label }
                        .disabled(isBusy)
                        .accessibilityIdentifier("settings.lockScreenApproval.toggle")
                }

                if store.notificationsEnabled, case .permissionRequired = store.status {
                    Button(L10n.text("ui.push_enable_system")) {
                        Task { await refresh(requestPermission: true) }
                    }
                    .disabled(isBusy)
                    .accessibilityIdentifier("settings.notifications.request")
                } else if case .notificationsDenied = store.status, store.notificationsEnabled {
                    Button(L10n.text("ui.push_open_system_settings")) {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                            openURL(url)
                        }
                    }
                    .accessibilityIdentifier("settings.lockScreenApproval.systemSettings")
                }
                if needsPermission {
                    Button(L10n.text("ui.push_turn_off")) { toggleBinding.wrappedValue = false }
                        .disabled(isBusy)
                }
                if store.hasPendingDisable {
                    Button(L10n.text("ui.push_retry_disable")) {
                        Task { await disable() }
                    }
                    .disabled(isBusy)
                } else if store.notificationsEnabled, !store.sourceWarnings.isEmpty || isFailed {
                    Button(L10n.text("ui.retry")) { Task { await refresh() } }
                        .disabled(isBusy)
                }
            } header: {
                SettingsGroupHeader(showsDivider: false)
            } footer: {
                Text(L10n.text("ui.push_lock_screen_approval_summary"))
                    .settingsSectionFooterStyle()
            }
            .settingsGroupRowStyle()

            if store.notificationsEnabled && !store.sourceWarnings.isEmpty {
                let names = ConnectionProfileDisplayNames(appStore.connectionProfiles)
                Section {
                    ForEach(appStore.connectionProfiles, id: \.id) { profile in
                        if let warning = store.sourceWarnings[profile.id] {
                            VStack(alignment: .leading, spacing: 6) {
                                let name = names[profile.id] ?? profile.displayName
                                Text(names.methodTitle(for: profile.id).map { "\(name) · \($0)" } ?? name)
                                    .font(themeStore.uiFont(.body))
                                Text(L10n.text(warning))
                                    .font(themeStore.uiFont(.footnote))
                                    .foregroundStyle(tokens.secondaryText)
                                if warning == "ui.push_consent_required",
                                   let url = store.reportedProvider(for: profile.id) {
                                    Button(L10n.text("ui.push_trust_custom_service")) {
                                        consentID = profile.id
                                        consentURL = url
                                        showsConsent = true
                                    }
                                    .disabled(isBusy)
                                }
                            }
                        }
                    }
                } header: {
                    SettingsGroupHeader(title: L10n.text("ui.push_partial"))
                }
                .settingsGroupRowStyle()
            }

            Section {
                NavigationLink(value: SettingsDestination.privacyPolicy) {
                    Label(L10n.text("ui.privacy_policy"), systemImage: "hand.raised")
                }
            } header: {
                SettingsGroupHeader()
            }
            .settingsGroupRowStyle()
            if developerModeEnabled {
                Section {
                    Button {
                        UIPasteboard.general.string = NotificationRouteDiagnostics.exportText()
                    } label: {
                        Label(L10n.text("ui.push_route_diagnostics_copy"), systemImage: "doc.on.doc")
                    }
                    .accessibilityIdentifier("settings.lockScreenApproval.copyRouteDiagnostics")
                } header: {
                    SettingsGroupHeader()
                }
                .settingsGroupRowStyle()
            }
        }
        .themedSettingsForm(tokens: tokens)
        .navigationTitle(L10n.text("ui.push_lock_screen_approval"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("settings.lockScreenApproval.detail")
        .task {
            await refresh()
        }
        .sheet(isPresented: $showsConsent) {
            LockScreenApprovalConsentSheet(
                providerHost: consentURL,
                isOfficialService: false,
                onAgree: {
                    showsConsent = false
                    guard let id = consentID, store.reportedProvider(for: id) == consentURL,
                          store.notificationsEnabled else { return }
                    store.recordConsent(for: id)
                    Task { await refresh(requestPermission: true) }
                },
                onCancel: { showsConsent = false }
            )
        }
    }

    private var isFailed: Bool {
        if case .failed = store.status { return true }
        return false
    }

    private var toggleBinding: Binding<Bool> {
        Binding(get: { store.notificationsEnabled }, set: { desired in
            store.setNotificationsEnabled(desired)
            if desired {
                Task { await refresh(requestPermission: true) }
            } else {
                Task { await disable() }
            }
        })
    }

    private func refresh(requestPermission: Bool = false) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        if requestPermission { await store.requestPermissionIfNeeded() }
        await store.maintainSources(appStore: appStore, force: true)
    }

    private func disable() async {
        isBusy = true
        defer { isBusy = false }
        await store.disableAll(appStore: appStore)
    }
}

/// 披露清单单独抽出来，让设置页与测试引用同一份事实，避免两边描述漂移。
enum LockScreenApprovalDisclosure {
    static let leavesDeviceKeys = [
        "ui.push_disclosure_item_device_token",
        "ui.push_disclosure_item_tags",
        "ui.push_disclosure_item_kind",
        "ui.push_disclosure_item_expiry",
    ]

    static let staysOnDeviceKeys = [
        "ui.push_disclosure_item_no_prompt",
        "ui.push_disclosure_item_no_command",
        "ui.push_disclosure_item_no_files",
        "ui.push_disclosure_item_no_token",
    ]
}

struct LockScreenApprovalConsentSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore

    let providerHost: String
    let isOfficialService: Bool
    let onAgree: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        NavigationStack {
            Form {
                Section {
                    Text(L10n.format("ui.push_consent_intro_value", providerHost))
                        .font(themeStore.uiFont(.subheadline))
                        .foregroundStyle(tokens.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 4)
                } header: {
                    SettingsGroupHeader(showsDivider: false)
                } footer: {
                    Text(isOfficialService
                        ? L10n.text("ui.push_consent_official_note")
                        : L10n.text("ui.push_consent_custom_note"))
                        .settingsSectionFooterStyle()
                }
                .settingsGroupRowStyle()

                Section {
                    ForEach(LockScreenApprovalDisclosure.leavesDeviceKeys, id: \.self) { key in
                        Text(L10n.text(key))
                            .font(themeStore.uiFont(.subheadline))
                            .foregroundStyle(tokens.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    SettingsGroupHeader(title: L10n.text("ui.push_disclosure_leaves_device"))
                }
                .settingsGroupRowStyle()

                Section {
                    ForEach(LockScreenApprovalDisclosure.staysOnDeviceKeys, id: \.self) { key in
                        Text(L10n.text(key))
                            .font(themeStore.uiFont(.subheadline))
                            .foregroundStyle(tokens.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    SettingsGroupHeader(title: L10n.text("ui.push_disclosure_stays_local"))
                } footer: {
                    Text(L10n.text("ui.push_consent_retention"))
                        .settingsSectionFooterStyle()
                }
                .settingsGroupRowStyle()
            }
            .themedSettingsForm(tokens: tokens)
            .navigationTitle(L10n.text("ui.push_consent_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.cancel"), action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("ui.push_consent_agree"), action: onAgree)
                        .accessibilityIdentifier("settings.lockScreenApproval.consent.agree")
                }
            }
        }
        .accessibilityIdentifier("settings.lockScreenApproval.consent")
    }
}
