#if DEBUG
import Foundation

/// 统一解析仅用于本地开发与视觉验收的启动参数。
///
/// 将调试配置与 AppStore 的生产状态职责分离，避免预览能力继续扩大核心状态文件。
struct DebugLaunchConfiguration {
    let opensWorkbenchWithoutPairing: Bool
    let seedsWorkbenchUI: Bool
    let seedsStoreScreenshotUI: Bool
    let seedsQueuedTurnsUI: Bool
    let seedsMCPApprovalUI: Bool
    let seedsHistoryUnreadUI: Bool
    /// 侧栏值班表全空的验收截图（#547）：种子里运行 / 等待中的会话一律改成已完成。
    let seedsQuietSidebarUI: Bool
    // TODO(工作区行样式评审): 只服务 A/B/C 三版对比截图，定稿后删除这两个字段。
    let seedsDenseWorkspaceUI: Bool
    /// PR-1 工作区横滑离线性能夹具（可控分页响应 + 连续事件流，仅 DEBUG 生效）。
    let seedsPerfWorkspaceUI: Bool
    let workspaceRowStyle: String?
    let hostPlatformPreview: HostPlatform?
    let endpoint: String?
    let token: String?

    /// App Store 截图只使用公开的演示档案，并且只写入 AppStore 本次进程的内存态。
    /// 这样真实 Mac 名称、MagicDNS、IP 和访问码不会进入截图或持久化存储。
    func applyStoreScreenshotFixture(
        profiles: inout [ConnectionProfile],
        activeProfileID: inout String?,
        endpoint: inout String,
        token: inout String
    ) {
        guard seedsStoreScreenshotUI else { return }
        let primaryProfile = ConnectionProfile(
            id: "debug-store-primary",
            displayName: "Demo Mac Studio",
            endpoint: "http://100.64.0.10:8787",
            tailscaleDNSName: "demo-studio.example.ts.net",
            tailscaleDeviceName: "demo-studio",
            isDisplayNameCustomized: true,
            lastSuccessfulAt: Date(),
            installationID: "debug-store-primary-installation",
            hostPlatform: .apple,
            // 中转页只有内置连接才有内容，UI 测试要走真实的 Mimi 入口。
            connectionRoute: ProcessInfo.processInfo.arguments.contains("--debug-store-route-tailcat")
                ? .customTailcat : nil
        )
        let secondaryProfile = ConnectionProfile(
            id: "debug-store-secondary",
            displayName: ProcessInfo.processInfo.arguments.contains("--debug-store-short-host-name")
                ? "Mac Studio" : "Travel MacBook",
            endpoint: "http://100.64.0.11:8787",
            tailscaleDNSName: "travel-mac.example.ts.net",
            tailscaleDeviceName: "travel-mac",
            isDisplayNameCustomized: true,
            lastSuccessfulAt: Date().addingTimeInterval(-86_400),
            installationID: "debug-store-secondary-installation",
            hostPlatform: .apple
        )
        profiles = [primaryProfile, secondaryProfile]
        activeProfileID = primaryProfile.id
        endpoint = primaryProfile.endpoint
        token = "debug-store-placeholder-token"
    }

    private var screenshotConnectionStatus: ConnectionStatus { .connected("Demo Mac Studio") }

    /// 截图模式下的连接检查始终发布稳定成功态，禁止把演示地址发到真实网络。
    @MainActor
    func applyStoreScreenshotConnectionState(to store: AppStore) -> Bool {
        // 不把 @Published 状态当 inout 传入，否则非截图模式也会写回，误增连接版本。
        guard seedsStoreScreenshotUI else { return false }
        store.connectionStatus = screenshotConnectionStatus
        store.lastError = nil
        return true
    }

    /// 截图模式回到前台时恢复占位凭据，并复用稳定的离线连接状态。
    @discardableResult
    func restoreStoreScreenshotCredentials(
        token: inout String,
        isCredentialMemorySuspended: inout Bool,
        connectionStatus: inout ConnectionStatus,
        lastError: inout String?
    ) -> Bool {
        guard seedsStoreScreenshotUI else { return false }
        token = "debug-store-placeholder-token"
        isCredentialMemorySuspended = false
        connectionStatus = screenshotConnectionStatus
        lastError = nil
        return true
    }

    static func current(processInfo: ProcessInfo = .processInfo) -> DebugLaunchConfiguration {
        var environment = processInfo.environment
        // 共享模拟器可能继承截图开关。单元测试需要各自的连接档案，不能让演示
        // 电脑替换测试绑定。UI 测试仍可用显式启动参数进入截图模式。
        if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil {
            for key in ["MIMI_DEBUG_SEED_STORE_UI", "MIMI_DEBUG_SEED_UI", "MIMI_DEBUG_SKIP_PAIRING"] {
                environment.removeValue(forKey: key)
            }
        }
        return parse(arguments: processInfo.arguments, environment: environment)
    }

    /// 启动参数显式指定了落点页（打开种子会话的 `--debug-open-conversation` 除外）。
    /// 壳层在 onAppear 就应用这些落点，种子工作台随后异步注入，不能再把页面拉回种子会话（#678）。
    static func requestsExplicitRootRoute(arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        let rootRoutes: Set<String> = [
            "--debug-open-devices", "--debug-open-me", "--debug-open-compact-me-sheet", "--debug-open-sessions",
            "--debug-open-workspaces", "--debug-open-settings", "--debug-open-mac-connection",
            "--debug-open-community",
        ]
        return arguments.contains(where: rootRoutes.contains)
    }

    static func parse(
        arguments: [String],
        environment: [String: String]
    ) -> DebugLaunchConfiguration {
        let seedsQueuedTurnsUI = arguments.contains("--debug-seed-queue-ui")
            || boolValue(environment["MIMI_DEBUG_SEED_QUEUE_UI"])
        let seedsMCPApprovalUI = arguments.contains("--debug-seed-mcp-approval-ui")
            || boolValue(environment["MIMI_DEBUG_SEED_MCP_APPROVAL_UI"])
        let seedsHistoryUnreadUI = arguments.contains("--debug-seed-history-unread-ui")
            || boolValue(environment["MIMI_DEBUG_SEED_HISTORY_UNREAD_UI"])
        let seedsQuietSidebarUI = arguments.contains("--debug-seed-quiet-sidebar-ui")
            || boolValue(environment["MIMI_DEBUG_SEED_QUIET_SIDEBAR_UI"])
        let seedsDenseWorkspaceUI = arguments.contains("--debug-seed-dense-workspace-ui")
            || boolValue(environment["MIMI_DEBUG_SEED_DENSE_WORKSPACE_UI"])
        let seedsPerfWorkspaceUI = arguments.contains("--debug-seed-perf-workspace-ui")
        let hostPlatformPreview = argumentValue(named: "--debug-host-platform", in: arguments)
            .map { HostPlatform(serverValue: $0) }
        return DebugLaunchConfiguration(
            opensWorkbenchWithoutPairing: arguments.contains("--debug-skip-pairing")
                || boolValue(environment["MIMI_DEBUG_SKIP_PAIRING"])
                || hostPlatformPreview != nil
                || seedsPerfWorkspaceUI,
            seedsWorkbenchUI: arguments.contains("--debug-seed-ui")
                || boolValue(environment["MIMI_DEBUG_SEED_UI"])
                || seedsQueuedTurnsUI
                || seedsMCPApprovalUI
                || seedsHistoryUnreadUI
                || seedsQuietSidebarUI
                || seedsDenseWorkspaceUI,
            seedsStoreScreenshotUI: arguments.contains("--debug-seed-store-ui")
                || boolValue(environment["MIMI_DEBUG_SEED_STORE_UI"])
                || seedsPerfWorkspaceUI,
            seedsQueuedTurnsUI: seedsQueuedTurnsUI,
            seedsMCPApprovalUI: seedsMCPApprovalUI,
            seedsHistoryUnreadUI: seedsHistoryUnreadUI,
            seedsQuietSidebarUI: seedsQuietSidebarUI,
            seedsDenseWorkspaceUI: seedsDenseWorkspaceUI,
            seedsPerfWorkspaceUI: seedsPerfWorkspaceUI,
            workspaceRowStyle: argumentValue(named: "--debug-workspace-row-style", in: arguments)
                ?? environment["MIMI_DEBUG_WORKSPACE_ROW_STYLE"],
            hostPlatformPreview: hostPlatformPreview,
            endpoint: argumentValue(named: "--debug-endpoint", in: arguments)
                ?? environment["MIMI_DEBUG_ENDPOINT"],
            token: argumentValue(named: "--debug-token", in: arguments)
                ?? environment["MIMI_DEBUG_TOKEN"]
        )
    }

    private static func argumentValue(named name: String, in arguments: [String]) -> String? {
        let inlinePrefix = "\(name)="
        if let inlineValue = arguments.first(where: { $0.hasPrefix(inlinePrefix) }) {
            let value = String(inlineValue.dropFirst(inlinePrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        guard let index = arguments.firstIndex(of: name) else {
            return nil
        }
        let valueIndex = arguments.index(after: index)
        guard arguments.indices.contains(valueIndex),
              !arguments[valueIndex].hasPrefix("--") else {
            return nil
        }
        let value = arguments[valueIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func boolValue(_ rawValue: String?) -> Bool {
        switch rawValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "y", "on":
            return true
        default:
            return false
        }
    }
}
#endif
