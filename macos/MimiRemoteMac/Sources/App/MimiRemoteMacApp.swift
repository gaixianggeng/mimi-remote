import AppKit
import Darwin
import SwiftUI

/// Mimi Remote Mac 使用主窗口和菜单栏；后台 Codex App Server 由 agentd 托管。
@main
enum MimiRemoteMacMain {
    @MainActor
    static func main() {
        if CommandLine.arguments.dropFirst().contains(DesktopHandoffControl.flag) {
            Darwin.exit(DesktopHandoffControl.run())
        }
#if DEBUG
        if let testHome = ProcessInfo.processInfo.environment["MIMI_TEST_SSH_CRASH_STAGING_HOME"],
           !testHome.isEmpty {
            runDebugSSHStagingCrashHelper(homePath: testHome)
        }
#endif
        // 覆盖升级后，旧 LaunchAgent 可能仍带着该参数启动新二进制。
        // 这里只退出，绝不恢复已移除的共享 daemon，也不误开第二个菜单栏 App。
        if CommandLine.arguments.contains("--codex-daemon-supervisor") {
            return
        }
        // LaunchAgent 以 supervisor 模式启动主可执行文件：必须早于任何 UI、隔离副本提示和
        // Store 初始化，只接受唯一的固定参数，任何多余参数都按用法错误退出。
        if CodexFrontDoorInvocation.isRequested(CommandLine.arguments) {
            guard let configuration = CodexFrontDoorInvocation.configuration(CommandLine.arguments) else {
                Darwin.exit(EX_USAGE)
            }
            Darwin.exit(AgentdSupervisor.run { bundleURL, homeDirectoryURL in
                .frontDoor(bundleURL: bundleURL, homeDirectoryURL: homeDirectoryURL, configPath: configuration.path)
            })
        }
        if AgentdSupervisorInvocation.isRequested(CommandLine.arguments) {
            guard AgentdSupervisorInvocation.matches(CommandLine.arguments) else {
                Darwin.exit(EX_USAGE)
            }
            Darwin.exit(AgentdSupervisor.run())
        }
        if let error = ServiceManagementClient.installationLocationError() {
            // 必须先于 Store/bootstrap：隔离副本连登录项和已有服务的注销都不能执行。
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let alert = NSAlert()
            alert.messageText = "请先安装 Mimi Remote Mac"
            alert.informativeText = error
            alert.addButton(withTitle: ServiceManagementClient.openApplicationsFolderButtonTitle)
            alert.addButton(withTitle: "退出")
            app.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                ServiceManagementClient.openApplicationsFolder()
            }
            return
        }
        MimiRemoteMacApp.main()
    }

#if DEBUG
    /// 仅 Debug 单测使用：在独立子进程中执行真实独占密钥暂存并落盘 inode 后立即 `SIGKILL` 自杀，验证跳过 Swift `defer` 时的磁盘残留可被 `remove()` 按 inode 完整清理。
    private static func runDebugSSHStagingCrashHelper(homePath: String) -> Never {
        let homeURL = URL(fileURLWithPath: homePath, isDirectory: true)
        Task.detached {
            let configurator = CodexLocalSSHConfigurator(
                homeDirectory: homeURL,
                username: "alice",
                systemSSHConfigPath: nil,
                beforeAtomicCommit: { targetURL in
                    if targetURL.lastPathComponent == CodexLocalSSHConfigurator.keyFileName {
                        _ = Darwin.kill(Darwin.getpid(), SIGKILL)
                        // 阻塞当前线程，防止多核环境下 SIGKILL 投递前闭包返回并继续执行 renameatx_np 移走暂存私钥。
                        while true {
                            _ = Darwin.pause()
                        }
                    }
                }
            )
            _ = try? await configurator.configure(verifyConnection: false)
            Darwin._exit(2)
        }
        dispatchMain()
    }
#endif
}

struct MimiRemoteMacApp: App {
    @State private var store: HostStore
    @State private var updates: AppUpdateStore
    @NSApplicationDelegateAdaptor(WorkspaceDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @AppStorage("showMenuBarExtra") private var showsMenu = true

    init() {
#if DEBUG
        let demo = ProcessInfo.processInfo.arguments.contains("--debug-seed-ui")
        let store = demo ? HostStore.preview(.ready) : HostStore.live()
#else
        let store = HostStore.live()
#endif
        _store = State(initialValue: store)
        let updates = AppUpdateStore()
        _updates = State(initialValue: updates)
        guard !WorkspaceDelegate.runningTests, !store.workspace.isDemo else { return }
        Task { await store.bootstrap() }
        Task { await updates.runAutomaticChecks() }
    }

    var body: some Scene {
        let _ = delegate.bind(store: store, openWindow: openWindow)
        Window("Mimi Remote Mac", id: AppWindow.dashboard.rawValue) {
            WorkspaceView(store: store)
                .background(WorkspaceWindowReader(delegate: delegate))
        }
        .defaultSize(width: 1060, height: 680)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commands {
            SidebarCommands()
            CommandGroup(after: .appInfo) {
                Button("检查更新…") {
                    store.workspace.settings = .updates
                    openSettings()
                    Task { await updates.check(manual: true) }
                }
                .disabled(store.workspace.isDemo || updates.isChecking)
            }
            CommandMenu("前往") {
                Button("打开主窗口") { delegate.show() }
                    .keyboardShortcut("0")
                Divider()
                ForEach(WorkspacePage.allCases) { page in
                    Button(page.title) {
                        store.workspace.navigate(page)
                        delegate.show()
                    }
                    .keyboardShortcut(page.shortcut)
                    .disabled(store.requiresSetup || store.workspace.sheet != nil)
                }
                Divider()
                Button("配对设备…") { delegate.show(.pairing) }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(store.requiresSetup || store.workspace.sheet != nil)
            }
        }

        MenuBarExtra(isInserted: $showsMenu) {
            MenuBarContentView(store: store, updates: updates, delegate: delegate)
        } label: {
            // 菜单栏使用稳定的品牌标记，服务状态交由弹窗内的语义图标表达。
            HStack(spacing: 2) {
                MimiMenuBarMark()
                if updates.showsUpdateNotice {
                    Image(systemName: "arrow.down.circle")
                }
            }
            .accessibilityLabel("Mimi Remote Mac：\(store.lifecycle.title)\(updates.showsUpdateNotice ? "，有新版本可更新" : "")")
        }
        .menuBarExtraStyle(.window)

        Settings {
            MacSettingsView(store: store, updates: updates)
        }
    }
}

private struct MimiMenuBarMark: View {
    var body: some View {
        Image("MimiMenuBarIcon")
            .resizable()
            .renderingMode(.template)
            .interpolation(.high)
            .scaledToFit()
            // 只缩小可见字标，保留原标签占位，避免点击区域和菜单栏间距一起缩水。
            .frame(width: 22, height: 16)
            .frame(width: 25, height: 18)
    }
}

enum AppWindow: String {
    case dashboard
    case pairing
    case diagnostics
    case sessions
    case codexSharedSetup
}
