import AppKit
import SwiftUI

enum ModuleRowPresentation {
    static func subtitle(for module: HostModuleID) -> String? {
        module == .tailcat ? HostStore.tailcatTagline : nil
    }

    static func badge(for module: HostModuleID) -> String? {
        nil
    }
}

struct ModuleRowIcon: View {
    let module: HostModuleID

    var body: some View {
        if let mark = module.brandMark {
            RuntimeBrandMarkIcon(mark: mark, size: 25)
        } else {
            Image(systemName: module.symbol)
                .foregroundStyle(.secondary)
        }
    }
}

struct ModuleStateLabel: View {
    let title: String
    let color: Color
    let isWorking: Bool

    var body: some View {
        HStack(spacing: 5) {
            if isWorking {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            }
            Text(title)
                .lineLimit(1)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("状态：\(title)")
    }
}

struct ModuleDetailView: View {
    let store: HostStore
    let module: HostModuleID
    @State private var deepSeekAction: DeepSeekConfigurationAction?
    @State private var deepSeekStartupURL = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let error = store.moduleError(module) {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if module.isAgent {
                agentDetail
            } else {
                connectionDetail
            }
            Button("查看诊断") { store.workspace.navigate(.diagnostics) }
            .disabled(store.isBusy)
        }
        .fixedSize(horizontal: false, vertical: true)
        .task {
            if module == .deepseek { await store.inspectDeepSeek() }
        }
        .alert("更改 DeepSeek 连接？", isPresented: Binding(
            get: { deepSeekAction != nil }, set: { if !$0 { deepSeekAction = nil } }
        ), presenting: deepSeekAction) { action in
            Button("取消", role: .cancel) {}
            Button("继续") {
                let link = deepSeekStartupURL.trimmingCharacters(in: .whitespacesAndNewlines)
                deepSeekStartupURL = ""
                Task { await store.configureDeepSeek(action, startupURL: action == .connect ? link : nil) }
            }
        } message: { _ in
            Text(ModuleChangePresentation.impact(.deepseek, enabled: true))
        }
    }

    @ViewBuilder private var agentDetail: some View {
        if let guidance = MenuRuntimePresentation.codexUnavailableGuidance(for: store.runtime(for: module)) {
            Text(guidance)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link("如何安装 Codex", destination: OnboardingView.codexSetupURL)
                .font(.callout)
        } else if let runtime = store.runtime(for: module) {
            if let version = runtime.version, module != .codex || store.owner != .macApp || !store.codexEnabled {
                Text("版本 \(version)").font(.callout).textSelection(.enabled)
            }
            if let plan = runtime.effectivePlanType { Text(plan).font(.callout).foregroundStyle(.secondary) }
            if runtime.enabled, store.status?.runtimeStatus?.isExpired() == false,
               runtime.state == .available || runtime.state == .connected,
               let windows = runtime.rateLimits?.windows, !windows.isEmpty {
                ForEach(Array(windows.enumerated()), id: \.offset) { _, window in
                    HStack(spacing: 8) {
                        if let fraction = window.remainingFraction {
                            ZStack {
                                Circle().stroke(.secondary.opacity(0.2), lineWidth: 3)
                                Circle().trim(from: 0, to: fraction)
                                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                    .rotationEffect(.degrees(-90))
                            }
                            .frame(width: 24, height: 24)
                            .accessibilityHidden(true)
                        }
                        Text("\(window.durationLabel) · \(window.remainingPercentText.map { "剩余 \($0)" } ?? "额度未知")")
                            .font(.caption.monospacedDigit())
                        if let reset = window.resetDate {
                            Text(reset, style: .relative).font(.callout).foregroundStyle(.secondary)
                                .help("额度重置时间")
                        }
                    }
                }
            } else {
                Text("额度未知或尚未刷新").font(.callout).foregroundStyle(.secondary)
            }
        }
        Text(agentDetailCaption)
            .font(.callout).foregroundStyle(.secondary)
        if module == .deepseek {
            Text(store.deepSeekStatusDetail).font(.callout)
            if let baseURL = store.deepSeekConfiguration?.baseURL, !baseURL.isEmpty {
                Text("服务地址：\(baseURL)").font(.callout).textSelection(.enabled)
            }
            // Harness 有自己的登录与模型管理，这里只负责把它连上 agentd。
            Button("重新检测并更新") { deepSeekAction = .refresh }
            .controlSize(.small)
            .disabled(!store.canChangeDeepSeek || store.isUpdatingDeepSeek)

            DisclosureGroup("手动连接") {
                SecureField("Harness 启动链接", text: $deepSeekStartupURL,
                          prompt: Text("粘贴 dsh web 输出的完整链接"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("deepseek.startupURL")
                Button("验证并连接") {
                    deepSeekAction = .connect
                }
                .disabled(
                    !store.canChangeDeepSeek || store.isUpdatingDeepSeek ||
                        deepSeekStartupURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
                Text("适用于终端启动或未被自动发现的服务。链接含访问凭据，不会显示在服务地址中。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("加载通道会重启 agentd，现有连接会短暂重连；Mimi 不会安装、启动或停止 Harness。")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            if module == .claude {
                Toggle("回合结束提示卡", isOn: Binding(
                    get: { store.claudeTurnHintsEnabled },
                    set: { enabled in Task { await store.setClaudeTurnHintsEnabled(enabled) } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(store.isBusy || store.owner != .macApp)
                .accessibilityHint("控制 Claude 是否在完成回复后生成总结、建议回复和新会话提议")
                Text("关闭后，Claude 不再生成 Mimi 的回合总结、建议回复和新会话提议。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("复制登录命令") {
                    guard let command = loginCommand else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                }
                .disabled(loginCommand == nil)
                Button("打开终端") {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            .controlSize(.small)
        }
    }

    private var loginCommand: String? {
        if module == .claude { return "claude" }
        if module == .agy { return "agy" }
        return store.runtime(for: module)?.effectiveLoginCommand
    }

    private var agentDetailCaption: String {
        switch module {
        case .codex: "使用 Mac 上的 Codex。关闭只阻止 Mimi 使用该代理，不退出 Codex Desktop。"
        case .claude: "使用本机 Claude Code 与 bridge；请在 Mac 上完成安装和登录。"
        case .agy: "使用本机 Antigravity CLI (agy) 与 ACP 适配器；请在终端运行 agy 完成安装和登录。"
        default: "使用本机运行中的 DeepSeek Harness。关闭只断开 Mimi 的连接，不影响 Harness 本身。"
        }
    }

    @ViewBuilder private var connectionDetail: some View {
        Text(ModuleChangePresentation.boundary(module))
            .font(.callout).foregroundStyle(.secondary)
        if module == .tailcat {
            Text(store.tailcatStatusDetail).font(.callout)
            TailcatRelaySettings(store: store)
        }
        if module == .tailscale {
            Text("请在 Tailscale 应用中完成安装、登录和连接。本机有地址不代表手机已连通。")
                .font(.callout).foregroundStyle(.secondary)
        }
        if module != .tailcat, let network = module.network, store.canPair, store.availablePairingNetworks.contains(network) {
            Button("通过 \(module.title) 配对…") {
                store.presentPairing(OnboardingTransport.allCases.first { $0.pairingNetwork == network })
            }
            .disabled(store.isBusy)
            .controlSize(.small)
        }
    }
}
