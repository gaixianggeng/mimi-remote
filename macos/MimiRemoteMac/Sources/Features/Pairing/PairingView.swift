import AppKit
import Foundation
import SwiftUI

struct PairingView: View {
    let store: HostStore

    @State private var pairingStore: PairingWindowStore?
    @State private var isApplyingRelay = false

    var body: some View {
        PairingSheet(store: store, pairingStore: pairingStore, isApplyingRelay: $isApplyingRelay)
            .presentationSizing(.fitted)
            .task {
                let controller = ensurePairingStore()
                let preferred = store.preferredPairingTransport
                store.preferredPairingTransport = nil
                await controller.handleAppear(preferredTransport: preferred)
            }
            .onChange(of: store.preferredPairingTransport) { _, preferred in
                guard let preferred, let pairingStore else { return }
                store.preferredPairingTransport = nil
                pairingStore.selectTransport(preferred)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if !isApplyingRelay { pairingStore?.handleApplicationDidBecomeActive() }
            }
            .task(id: pairingStore?.issuedPairing?.expiresAt) {
                guard let pairingStore, pairingStore.issuedPairing != nil else { return }
                while !Task.isCancelled && pairingStore.issuedPairing != nil {
                    pairingStore.clearIssuedPairingIfExpired()
                    if pairingStore.issuedPairing == nil { break }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
            .onChange(of: isApplyingRelay) { _, applying in
                if applying {
                    pairingStore?.cancelPreflight()
                    pairingStore?.invalidateIssuedPairing()
                }
            }
            .onChange(of: store.canPair) { _, ready in
                if !ready, !isApplyingRelay, pairingStore?.issuedPairing != nil {
                    pairingStore?.startPreflight()
                }
            }
            .onDisappear {
                pairingStore?.handleDisappear()
            }
    }

    static func showsEndpoint(for pairing: PairingInfo) -> Bool {
        guard pairing.network != .tailcat else { return false }
        return !pairing.endpoint.isEmpty
    }

    static func visibleWarnings(for pairing: PairingInfo, lastError: String?) -> [String] {
        // 内置连接的有效期已由二维码旁的倒计时展示，不再重复渲染静态实验提示框挤压页面。
        let filtered = pairing.warnings.filter { warning in
            !(pairing.network == .tailcat && warning.hasPrefix("Tailcat 二维码"))
        }
        return filtered + [lastError].compactMap { $0 }
    }

    private func ensurePairingStore() -> PairingWindowStore {
        if let pairingStore { return pairingStore }
        let created = PairingWindowStore(
            dependencies: .live(hostStore: store, openWindow: { window in
                leavePairing(for: window == .diagnostics ? .diagnostics : .overview)
            }) { target in
                handleOpenSettings(target)
            },
            verifiedCapability: store.verifiedOnboardingCapability
        )
        pairingStore = created
        return created
    }

    private func handleOpenSettings(_ target: OnboardingSettingsTarget) {
        switch target {
        case .loginItems:
            store.openLoginItemsSettings()
        case .filesAndFolders:
            store.openFilesAndFoldersSettings()
        case .localNetwork:
            store.openLocalNetworkSettings()
        case .photos:
            store.openPhotosPrivacySettings()
        case .fullDiskAccess:
            store.openFullDiskAccessSettings()
        case .dateTime:
            store.openDateTimeSettings()
        case .assistants:
            leavePairing(for: .assistants)
        case .managedConnection:
            leavePairing(for: .connections)
            store.workspace.reveal(.tailcat)
        case .connections:
            leavePairing(for: .connections)
        case .hostRecovery:
            store.requestedDiagnosticsFocus = .hostRecovery
            leavePairing(for: .diagnostics)
        case .windowsFirewall, .windowsNetworkProfile:
            break
        }
    }

    private func leavePairing(for page: WorkspacePage) {
        guard let pairingStore else { return }
        pairingStore.invalidateIssuedPairing()
        store.workspace.leavePairing(for: page, transport: pairingStore.selectedTransport)
    }
}

/// 生命周期和配对请求由 PairingView 管理，所有呈现状态共用同一个弹窗。
struct PairingSheet: View {
    let store: HostStore
    let pairingStore: PairingWindowStore?
    @Binding var isApplyingRelay: Bool
    @Environment(\.dismiss) private var dismiss

    private var cannotDismiss: Bool {
        isApplyingRelay || pairingStore?.isApplyingFix == true || pairingStore?.isEnablingTransport == true
    }

    /// 主窗口最小为 600 × 480 pt。标题、切换器和操作都包含在弹窗尺寸内。
    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("配对设备")
                    .font(.workspaceHeading)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(cannotDismiss)
            }
            if let controller = pairingStore {
                PairingNetworkPicker(
                    selection: Binding(
                        get: { controller.selectedTransport },
                        set: { controller.selectTransport($0) }
                    ),
                    recommended: controller.recommendedTransport,
                    isDisabled: cannotDismiss,
                    transports: controller.orderedTransports
                )
                if !isApplyingRelay, let pairing = controller.activePairing, let url = pairing.pairURL {
                    pairingContent(controller, pairing: pairing, pairURL: url)
                } else {
                    pairingStatus(controller)
                }
            } else {
                PairingLoadingState()
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .frame(width: 568, height: 400)
        .tint(Color.mimiControlAccent)
        .background(.background)
        .interactiveDismissDisabled(cannotDismiss)
    }

    /// 检查未完成时不保留旧码。长诊断和自建中转错误放在同一个滚动区，关闭和切换始终可见。
    private func pairingStatus(_ controller: PairingWindowStore) -> some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 12) {
                    if isApplyingRelay {
                        PairingLoadingState(title: "正在切换中转服务", message: "完成后将重新检查配对条件。")
                    } else {
                        mainContent(controller)
                        relayPicker(controller)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .id(controller.selectedTransport)
        }
    }

    @ViewBuilder
    private func mainContent(_ pairingStore: PairingWindowStore) -> some View {
        if pairingStore.isServiceRequiresApproval {
            serviceApprovalGateView(pairingStore)
        } else if pairingStore.isCheckingPreflight && pairingStore.report == nil {
            PairingLoadingState(
                title: "正在检查配对条件",
                message: "正在核对后台服务、可用代理与连接方式，不会自动开启任何通道。"
            )
        } else if let preflightError = pairingStore.preflightError {
            PairingPreflightBlockedView(
                title: "暂时无法确认配对条件",
                diagnostic: preflightError,
                isWorking: pairingStore.isCheckingPreflight,
                onPrimaryAction: { Task { await pairingStore.performDiagnosticAction(preflightError) } },
                onRetry: { Task { await pairingStore.runPreflight() } }
            )
        } else if !pairingStore.canIssuePairingQR
            && !(pairingStore.corePrerequisitesReady
                && pairingStore.canExplicitlyEnable(pairingStore.selectedTransport))
        {
            prerequisitesBlockedView(pairingStore)
        } else if !pairingStore.isTransportReady(pairingStore.selectedTransport) {
            selectedTransportCardView(pairingStore)
        } else if pairingStore.isIssuingPairing {
            PairingLoadingState()
        } else if let pairingError = pairingStore.pairingError {
            PairingPreflightBlockedView(
                title: "暂时无法生成二维码",
                diagnostic: pairingError,
                isWorking: pairingStore.isIssuingPairing || pairingStore.isCheckingPreflight,
                onPrimaryAction: { Task { await pairingStore.performDiagnosticAction(pairingError) } },
                onRetry: { Task { await pairingStore.issuePairingQR(for: pairingStore.selectedTransport) } }
            )
        } else if pairingStore.didExpireCurrentPairing {
            PairingUnavailableState(
                title: "二维码已过期",
                description: "刷新二维码后重新扫描。已配对的设备不受影响。",
                buttonTitle: "刷新二维码",
                isRetrying: pairingStore.isIssuingPairing,
                retry: { Task { await pairingStore.issuePairingQR(for: pairingStore.selectedTransport) } }
            )
        } else {
            PairingUnavailableState(
                title: "准备就绪",
                description: "点击下方按钮生成新的短期配对二维码。",
                buttonTitle: "生成二维码",
                isRetrying: pairingStore.isIssuingPairing,
                retry: { Task { await pairingStore.issuePairingQR(for: pairingStore.selectedTransport) } }
            )
        }
    }

    private func serviceApprovalGateView(_ pairingStore: PairingWindowStore) -> some View {
        InfoCard("需要先允许后台服务运行") {
            Text(OnboardingCopyCatalog.localizedMessage(
                code: "service_requires_approval",
                step: .serviceDaemon
            ))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                Button("打开登录项设置…") {
                    store.openLoginItemsSettings()
                }
                .buttonStyle(.borderedProminent)

                Button("重新检查") {
                    Task { await pairingStore.runPreflight() }
                }
                .disabled(pairingStore.isCheckingPreflight)
            }
        }
    }

    private func prerequisitesBlockedView(_ pairingStore: PairingWindowStore) -> some View {
        InfoCard("配对前需要完成以下检查") {
            ForEach(pairingStore.blockingChecks) { check in
                PairingCheckItemRow(
                    check: check,
                    resolved: pairingStore.diagnostic(for: check),
                    isConfigured: pairingStore.report?.configured ?? false,
                    isWorking: pairingStore.isCheckingPreflight || pairingStore.isApplyingFix || pairingStore.isEnablingTransport,
                    onPrimary: { Task { await pairingStore.performCheckPrimaryAction(for: check) } },
                    onSecondary: { Task { await pairingStore.performCheckSecondaryAction(for: check) } }
                )
                if check.id == .assistantAny {
                    ForEach(pairingStore.assistantChecks.filter { $0.state != .ok }) { assistant in
                        PairingCheckItemRow(
                            check: assistant,
                            resolved: pairingStore.diagnostic(for: assistant),
                            isConfigured: pairingStore.report?.configured ?? false,
                            isWorking: pairingStore.isCheckingPreflight || pairingStore.isApplyingFix,
                            onPrimary: { Task { await pairingStore.performCheckPrimaryAction(for: assistant) } },
                            onSecondary: { Task { await pairingStore.performCheckSecondaryAction(for: assistant) } }
                        )
                        .padding(.leading, 12)
                    }
                }
                if check.id == .networkAny {
                    ForEach(pairingStore.networkChecks.filter { $0.state != .ok }) { network in
                        PairingCheckItemRow(
                            check: network,
                            resolved: pairingStore.diagnostic(for: network),
                            isConfigured: pairingStore.report?.configured ?? false,
                            isWorking: pairingStore.isCheckingPreflight || pairingStore.isEnablingTransport,
                            onPrimary: { Task { await pairingStore.performCheckPrimaryAction(for: network) } },
                            onSecondary: { Task { await pairingStore.performCheckSecondaryAction(for: network) } }
                        )
                        .padding(.leading, 12)
                    }
                }
                if check.id != pairingStore.blockingChecks.last?.id {
                    Divider().opacity(0.35)
                }
            }

            HStack(spacing: 10) {
                Button("重新检查") {
                    Task { await pairingStore.runPreflight() }
                }
                .disabled(pairingStore.isCheckingPreflight || pairingStore.isEnablingTransport)

                if pairingStore.canExplicitlyEnable(pairingStore.selectedTransport) {
                    Button("启用\(pairingStore.selectedTransport.localizedTitle)") {
                        Task { await pairingStore.enableSelectedTransport(pairingStore.selectedTransport) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pairingStore.isEnablingTransport)
                }
            }
            .padding(.top, 4)
        }
    }

    private func selectedTransportCardView(_ pairingStore: PairingWindowStore) -> some View {
        let transport = pairingStore.selectedTransport
        let transportCheck = pairingStore.check(for: transport.checkID)
        let resolved = transportCheck.flatMap { pairingStore.diagnostic(for: $0) }
        return InfoCard("\(transport.localizedTitle) 尚未就绪") {
            if let transportCheck {
                PairingCheckItemRow(
                    check: transportCheck,
                    resolved: resolved,
                    isConfigured: pairingStore.report?.configured ?? false,
                    isWorking: pairingStore.isCheckingPreflight || pairingStore.isEnablingTransport,
                    hidesPrimaryAction: pairingStore.canExplicitlyEnable(transport),
                    onPrimary: { Task { await pairingStore.performCheckPrimaryAction(for: transportCheck) } },
                    onSecondary: { Task { await pairingStore.performCheckSecondaryAction(for: transportCheck) } }
                )
            } else {
                Text("该连接方式当前未启用或不可用。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let pairingError = pairingStore.pairingError {
                Text(pairingError.message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if pairingStore.canExplicitlyEnable(transport) {
                    Button(pairingStore.isEnablingTransport ? "正在启用并复核…" : "启用\(transport.localizedTitle)") {
                        Task { await pairingStore.enableSelectedTransport(transport) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(pairingStore.isEnablingTransport)
                }

                Button("重新检查") {
                    Task { await pairingStore.runPreflight() }
                }
                .disabled(pairingStore.isCheckingPreflight || pairingStore.isEnablingTransport)
            }
        }
    }

    private func pairingContent(
        _ controller: PairingWindowStore,
        pairing: PairingInfo,
        pairURL: String
    ) -> some View {
        let warnings = PairingView.visibleWarnings(for: pairing, lastError: controller.pairingError?.message)
        return HStack(spacing: 22) {
            PairingCodeCard(value: pairURL)
            VStack(alignment: .leading, spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("用 iPhone 或 iPad 扫码")
                                .font(.workspaceHeading)
                            Text("打开 Mimi Remote，轻点「连接电脑」，扫描左侧二维码或粘贴配对链接。")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .help("在 App Store 搜索 Mimi Remote")
                        }
                        if PairingView.showsEndpoint(for: pairing) {
                            Divider()
                            VStack(alignment: .leading, spacing: 4) {
                                Text("本机地址").font(.headline)
                                Text(pairing.endpoint)
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                                    .environment(\.layoutDirection, .leftToRight)
                            }
                        }
                        relayPicker(controller)
                        if let warning = controller.mainAppLoginItemWarning {
                            VStack(alignment: .leading, spacing: 6) {
                                Label(warning, systemImage: "exclamationmark.triangle")
                                    .font(.callout)
                                Button("打开登录项设置…") { store.openLoginItemsSettings() }
                                    .controlSize(.small)
                            }
                        }
                        if !warnings.isEmpty {
                            PairingWarningList(warnings: warnings)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
                }
                .scrollBounceBehavior(.basedOnSize)
                .defaultScrollAnchor(.center, for: .alignment)
                .id(controller.selectedTransport)

                if !pairing.expiresAt.isEmpty {
                    PairingExpiryStatus(rawValue: pairing.expiresAt, inline: true)
                }
                PairingActionBar(
                    didCopy: controller.didCopyPairingLink,
                    canCopy: controller.canCopyPairingLink,
                    copy: { _ = controller.copyPairingLink() },
                    refresh: { Task { await controller.issuePairingQR(for: controller.selectedTransport) } }
                )
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private func relayPicker(_ controller: PairingWindowStore) -> some View {
        if controller.selectedTransport == .tailcat, controller.report?.configured == true {
            Divider()
            TailcatRelayPicker(store: store, showsCaption: false, isApplying: $isApplyingRelay) {
                await controller.runPreflight()
            }
            .disabled(controller.isIssuingPairing || controller.isEnablingTransport)
            .accessibilityElement(children: .contain)
        }
    }
}

private struct PairingCheckItemRow: View {
    let check: OnboardingCheck
    let resolved: OnboardingResolvedDiagnostic?
    let isConfigured: Bool
    let isWorking: Bool
    var hidesPrimaryAction = false
    let onPrimary: () -> Void
    let onSecondary: () -> Void

    var body: some View {
        let visiblePrimary = hidesPrimaryAction || resolved?.primaryAction == .skip ? nil : resolved?.primaryAction
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                OnboardingStateIcon(state: check.state)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(check.id.localizedTitle)
                        .font(.callout.weight(.semibold))
                    Text(resolved?.message ?? OnboardingCopyCatalog.safeFallbackCopy)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if resolved?.isTrusted == true,
                       visiblePrimary != nil || resolved?.secondaryAction != nil
                    {
                        HStack(spacing: 8) {
                            if let primary = visiblePrimary {
                                Button(primaryTitle(primary), action: onPrimary)
                                .controlSize(.small)
                                .disabled(isWorking)
                            }
                            if let secondary = resolved?.secondaryAction {
                                Button(resolved?.secondaryLabel ?? OnboardingActionLabels.primaryTitle(
                                    for: secondary,
                                    code: resolved?.code,
                                    isConfigured: isConfigured
                                ), action: onSecondary)
                                .controlSize(.small)
                                .disabled(isWorking)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
    private func primaryTitle(_ action: OnboardingFix) -> String {
        switch action {
        case .choosePath, .runFix(.doctorFix): "打开诊断…"
        case .runFix(.takeoverHomebrew): "查看服务归属…"
        case .runFix(.saveSetup): "继续首次设置…"
        default: OnboardingActionLabels.primaryTitle(for: action, code: resolved?.code, isConfigured: isConfigured)
        }
    }

}

private struct PairingPreflightBlockedView: View {
    let title: String
    let diagnostic: OnboardingResolvedDiagnostic
    let isWorking: Bool
    let onPrimaryAction: () -> Void
    let onRetry: () -> Void

    var body: some View {
        PairingPlaceholder(
            symbol: "exclamationmark.triangle",
            symbolColor: .orange,
            title: title,
            message: diagnostic.message,
            isMessageSelectable: true
        ) {
            HStack(spacing: 10) {
                if diagnostic.isTrusted, let fix = diagnostic.primaryAction, fix != .retry {
                    Button(OnboardingActionLabels.primaryTitle(
                        for: fix,
                        code: diagnostic.code,
                        isConfigured: true
                    ), action: onPrimaryAction)
                    .modifier(PairingActionButtonStyleModifier(isProminent: true))
                    .disabled(isWorking)
                }
                Button("重新检查", action: onRetry)
                    .modifier(PairingActionButtonStyleModifier(isProminent: diagnostic.primaryAction == nil || diagnostic.primaryAction == .retry))
                    .disabled(isWorking)
            }
            .controlSize(.large)
        }
    }
}

private struct PairingNetworkPicker: View {
    @Binding var selection: OnboardingTransport
    let recommended: OnboardingTransport?
    let isDisabled: Bool
    let transports: [OnboardingTransport]

    var body: some View {
        VStack(spacing: 6) {
            Picker("连接方式", selection: $selection) {
                ForEach(transports, id: \.self) { transport in
                    Text(label(for: transport))
                        .tag(transport)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.regular)
            .frame(maxWidth: .infinity)
            .disabled(isDisabled)
            .accessibilityHint("选择用于生成配对二维码的连接网络")

            Label(hint, systemImage: hintSymbol)
                .font(.callout)
                .foregroundStyle(.primary.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.center)
        }
        .accessibilityElement(children: .contain)
    }

    private func label(for transport: OnboardingTransport) -> String {
        if recommended == transport {
            return "\(transport.localizedTitle)（推荐）"
        }
        return transport.localizedTitle
    }

    private var hint: String {
        switch selection {
        case .tailscale:
            "两台设备需接入同一个 Tailscale 网络"
        case .tailcat:
            "支持跨网连接，无需安装其他工具"
        case .lan:
            "两台设备需连接同一个受信任的局域网"
        }
    }

    private var hintSymbol: String {
        switch selection {
        case .tailscale: "network"
        case .lan: "wifi"
        case .tailcat: "point.3.connected.trianglepath.dotted"
        }
    }
}

private struct PairingCodeCard: View {
    let value: String

    var body: some View {
        QRCodeView(value: value, size: 216)
            .padding(14)
            .background(.white, in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(.black.opacity(0.1))
            }
            .accessibilityValue("可扫描")
    }
}

struct PairingExpiryStatus: View {
    let rawValue: String
    var inline = false

    var body: some View {
        if let expiryDate = Self.expiryDate(from: rawValue) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                statusLabel(at: context.date, expiryDate: expiryDate)
            }
        } else {
            Label(Self.fallbackText(for: rawValue), systemImage: "lock.shield")
                .pairingStatusCapsule(foregroundColor: .secondary)
                .accessibilityLabel("配对二维码有效期")
                .accessibilityValue(Self.fallbackText(for: rawValue))
        }
    }

    private func statusLabel(at now: Date, expiryDate: Date) -> some View {
        let expired = expiryDate <= now
        let text = statusText(at: now, expiryDate: expiryDate)
        let label = Label(text, systemImage: expired ? "exclamationmark.lock" : "clock.badge.checkmark")
        return Group {
            if inline {
                label.font(.callout.monospacedDigit())
                    .foregroundStyle(expired ? Color.orange : .primary.opacity(0.8))
            } else {
                label.pairingStatusCapsule(foregroundColor: expired ? .orange : .secondary)
            }
        }
        .accessibilityLabel("配对二维码有效期")
        .accessibilityValue(text)
    }

    static func expiryDate(from rawValue: String) -> Date? {
        OnboardingDateParser.parseRFC3339(rawValue)
    }

    static func fallbackText(for rawValue: String) -> String {
        if rawValue.contains("后") || rawValue.contains("有效") || rawValue.contains("失效") {
            return rawValue
        }
        return "有效至 \(rawValue)"
    }

    func statusText(at now: Date, expiryDate: Date) -> String {
        let remaining = expiryDate.timeIntervalSince(now)
        if remaining <= 0 {
            return "二维码已失效"
        }
        if remaining < 60 {
            return "\(max(1, Int(ceil(remaining)))) 秒后失效"
        }
        if remaining < 60 * 60 {
            return "\(Int(ceil(remaining / 60))) 分钟后失效"
        }
        if Calendar.current.isDate(expiryDate, inSameDayAs: now) {
            return "有效至 \(expiryDate.formatted(date: .omitted, time: .shortened))"
        }
        return "有效至 \(expiryDate.formatted(date: .abbreviated, time: .shortened))"
    }
}

private extension View {
    func pairingStatusCapsule(foregroundColor: Color) -> some View {
        font(.caption.weight(.medium))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.055), in: Capsule())
            .overlay {
                Capsule()
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            }
    }
}

private struct PairingWarningList: View {
    let warnings: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(warnings, id: \.self) { warning in
                Label {
                    Text(warning)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.16), lineWidth: 1)
        }
    }
}

private struct PairingActionBar: View {
    let didCopy: Bool
    let canCopy: Bool
    let copy: () -> Void
    let refresh: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { actions }
            VStack(spacing: 6) { actions }
        }
        .controlSize(.regular)
        .buttonStyle(.bordered)
    }

    @ViewBuilder private var actions: some View {
        Button(action: copy) {
            Label(didCopy ? "已复制" : "复制配对链接", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                .frame(maxWidth: .infinity, minHeight: 20)
        }
        .disabled(!canCopy)
        .help("复制当前有效的短期配对链接")
        .accessibilityLabel(didCopy ? "配对链接已复制" : "复制配对链接")

        Button(action: refresh) {
            Label("刷新二维码", systemImage: "arrow.clockwise")
                .labelStyle(.iconOnly)
                .frame(minWidth: 22, minHeight: 20)
        }
        .keyboardShortcut("r", modifiers: .command)
        .help("生成一张新的短期配对二维码（⌘R）")
    }
}

private struct PairingLoadingState: View {
    var title = "正在生成二维码"
    var message = "配对码仅在短时间内有效。"

    var body: some View {
        PairingPlaceholder(
            symbol: "qrcode.viewfinder",
            symbolColor: .accentColor,
            title: title,
            message: message
        ) {
            ProgressView()
                .controlSize(.small)
        }
    }
}

private struct PairingUnavailableState: View {
    let title: String
    let description: String
    var buttonTitle = "重新生成"
    let isRetrying: Bool
    let retry: () -> Void

    var body: some View {
        PairingPlaceholder(
            symbol: "qrcode",
            symbolColor: .secondary,
            title: title,
            message: description,
            isMessageSelectable: true
        ) {
            Button(action: retry) {
                HStack(spacing: 6) {
                    if isRetrying {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text(isRetrying ? "正在重新生成" : buttonTitle)
                }
                .frame(minWidth: 132, minHeight: 22)
                .contentShape(Rectangle())
            }
            .modifier(PairingActionButtonStyleModifier(isProminent: true))
            .controlSize(.large)
            .disabled(isRetrying)
            .keyboardShortcut("r", modifiers: .command)
            .accessibilityLabel(isRetrying ? "正在重新生成二维码" : buttonTitle)
            .accessibilityHint("重试生成一张新的短期配对二维码")
            .accessibilityValue(isRetrying ? "进行中" : "可重试")
        }
    }
}

private struct PairingPlaceholder<Action: View>: View {
    let symbol: String
    let symbolColor: Color
    let title: String
    let message: String
    var isMessageSelectable = false
    @ViewBuilder let action: () -> Action

    @ViewBuilder private var messageText: some View {
        let base = Text(message)
            .font(.callout)
            .foregroundStyle(.primary.opacity(0.8))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        if isMessageSelectable {
            base.textSelection(.enabled)
        } else {
            base
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(symbolColor)

            VStack(spacing: 7) {
                Text(title)
                    .font(.title3.weight(.semibold))

                messageText
            }

            action()
                .padding(.top, 2)
        }
        .frame(maxWidth: 440)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PairingActionButtonStyleModifier: ViewModifier {
    let isProminent: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if isProminent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else if isProminent {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

#if DEBUG
    #Preview {
        PairingSheet(store: .preview(.ready), pairingStore: nil, isApplyingRelay: .constant(false))
    }
#endif
