import SwiftUI

/// 名额属于订阅，不属于当前电脑。只显示服务端登记的设备类型和时间，名称序号仅用于本次列表。
struct ManagedConnectionDeviceListSection: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore
    @EnvironmentObject private var deviceStore: ManagedConnectionDeviceStore
    @EnvironmentObject private var entitlementStore: ManagedConnectionEntitlementStore
    @State private var pendingRemoval: Removal?
    @State private var removedName: String?

    private struct Removal {
        let device: ManagedConnectionDevice
        let name: String
        let entitlementID: String
    }

    private var tokens: ThemeTokens { themeStore.tokens(for: colorScheme) }

    var body: some View {
        Group {
            Section {
                Text(L10n.format(
                    "ui.relay_offer_limits", ManagedConnectionDeviceStore.macLimit, ManagedConnectionDeviceStore.mobileLimit
                ))
                .settingsRow(.descriptive)
                if deviceStore.isRefreshing && deviceStore.devices.isEmpty {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text(L10n.text("ui.managed_devices_loading"))
                    }
                } else if let error = deviceStore.errorMessage {
                    VStack(alignment: .leading, spacing: 10) {
                        Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(tokens.warning)
                        Button(L10n.text("ui.retry")) { Task { await deviceStore.refreshDevices() } }
                            .disabled(deviceStore.isRefreshing)
                    }
                    .settingsRow(.descriptive)
                } else if let removedName {
                    Label(L10n.format("ui.relay_device_removed", removedName), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(tokens.success)
                        .settingsRow(.descriptive)
                } else if deviceStore.devices.isEmpty {
                    Text(L10n.text("ui.managed_devices_empty")).foregroundStyle(tokens.secondaryText)
                }
            } header: {
                SettingsGroupHeader(title: L10n.text("ui.relay_devices_intro"), showsDivider: false)
            } footer: {
                Text(L10n.text("ui.relay_quota_notice")).settingsSectionFooterStyle()
            }
            .settingsGroupRowStyle()

            if !deviceStore.devices.isEmpty {
                devices(.mac, limit: ManagedConnectionDeviceStore.macLimit)
                devices(.mobile, limit: ManagedConnectionDeviceStore.mobileLimit)
            }
        }
        .task { await deviceStore.refreshDevices() }
        .confirmationDialog(
            L10n.format("ui.relay_device_title", pendingRemoval?.name ?? ""),
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible, presenting: pendingRemoval
        ) { target in
            Button(L10n.text("ui.managed_devices_remove_action"), role: .destructive) {
                Task { await remove(target) }
            }
            Button(L10n.text("ui.cancel"), role: .cancel) {}
        } message: { _ in
            Text(L10n.text(entitlementStore.isRedemptionEntitlement
                ? "ui.relay_device_legacy_removal" : "ui.relay_device_removal"))
        }
    }

    private func devices(_ type: ManagedConnectionDeviceType, limit: Int) -> some View {
        let list = deviceStore.devices.filter { $0.deviceType == type }
        let label = L10n.text(type == .mac ? "ui.managed_devices_mac" : "ui.managed_devices_mobile")
        return Section {
            ForEach(Array(list.enumerated()), id: \.element.id) { index, device in
                let name = device.id == deviceStore.currentDeviceID
                    ? L10n.text("ui.managed_devices_this_device")
                    : L10n.format("ui.relay_device_index", label, index + 1)
                deviceRow(device, name: name)
            }
            if list.isEmpty { Text(L10n.text("ui.managed_devices_empty")).foregroundStyle(tokens.secondaryText) }
        } header: {
            SettingsGroupHeader(title: "\(label) · \(list.count)/\(limit)")
        } footer: {
            if type == .mobile {
                Text(L10n.text("ui.relay_device_privacy")).settingsSectionFooterStyle()
            }
        }
        .settingsGroupRowStyle()
    }

    private func deviceRow(_ device: ManagedConnectionDevice, name: String) -> some View {
        HStack(spacing: SettingsLayoutMetrics.iconSpacing) {
            Image(systemName: device.deviceType == .mac ? "laptopcomputer" : "iphone")
                .frame(width: SettingsLayoutMetrics.iconSlot)
                .foregroundStyle(tokens.settingsIconTint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                Text(L10n.format(
                    "ui.relay_device_joined", device.createdAt.formatted(date: .abbreviated, time: .shortened)
                ))
                .font(themeStore.uiFont(.footnote))
                .foregroundStyle(tokens.secondaryText)
            }
            Spacer(minLength: 8)
            if deviceStore.removingDeviceID == device.id {
                ProgressView()
            } else {
                Button(role: .destructive) {
                    guard let id = entitlementStore.currentGrant?.entitlement.id else { return }
                    pendingRemoval = Removal(device: device, name: name, entitlementID: id)
                } label: {
                    Image(systemName: "trash").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(deviceStore.removingDeviceID != nil || deviceStore.isRefreshing || entitlementStore.isBusy)
                .accessibilityLabel(L10n.format("ui.relay_device_title", name))
            }
        }
        .settingsRow(.descriptive)
        .accessibilityElement(children: .contain)
    }

    private func remove(_ target: Removal) async {
        guard entitlementStore.currentGrant?.entitlement.id == target.entitlementID,
              deviceStore.devices.contains(target.device) else { return }
        removedName = nil
        await deviceStore.removeDevice(target.device)
        guard entitlementStore.currentGrant?.entitlement.id == target.entitlementID,
              deviceStore.errorMessage == nil,
              !deviceStore.devices.contains(where: { $0.id == target.device.id }) else { return }
        removedName = target.name
    }
}
