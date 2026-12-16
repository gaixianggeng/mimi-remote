import AppKit
import SwiftUI

/// 只有 GUI 持有此代理。后台 supervisor 共用可执行文件，继续使用包的 LSUIElement 策略。
@MainActor
final class WorkspaceDelegate: NSObject, NSApplicationDelegate {
    private weak var store: HostStore?
    private var openMain: (() -> Void)?
    weak var window: NSWindow?
    private var confirmingQuit = false
    private var backgroundLaunch = false

    static var runningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func bind(store: HostStore, openWindow: OpenWindowAction) {
        self.store = store
        openMain = { openWindow(id: AppWindow.dashboard.rawValue) }
    }

    static func backgroundLaunch(event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == kAEOpenApplication else { return false }
        let reason = event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
        return [keyAELaunchedAsLogInItem, keyAELaunchedAsServiceItem].contains { key in
            reason == key || event.paramDescriptor(forKeyword: key)?.booleanValue == true
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard !Self.runningTests else { return }
        backgroundLaunch = Self.backgroundLaunch(event: NSAppleEventManager.shared().currentAppleEvent)
        NSApp.setActivationPolicy(.regular)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.runningTests, !backgroundLaunch,
              !Self.backgroundLaunch(event: NSAppleEventManager.shared().currentAppleEvent) else { return }
        DispatchQueue.main.async { self.show() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return false
    }

    func show(_ destination: AppWindow = .dashboard) {
        guard !Self.runningTests else { return }
        if let store, store.workspace.sheet == nil, !store.requiresSetup {
            switch destination {
            case .dashboard: break
            case .sessions: store.workspace.navigate(.sessions)
            case .diagnostics: store.workspace.navigate(.diagnostics)
            case .pairing: store.presentPairing()
            case .codexSharedSetup: store.workspace.sheet = .codexSetup
            }
        }
        if let window, window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            window.attachedSheet?.makeKeyAndOrderFront(nil)
        } else {
            openMain?()
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (title, destination) in [("打开主窗口", AppWindow.dashboard), ("查看会话", .sessions), ("配对设备…", .pairing)] {
            let item = menu.addItem(withTitle: title, action: #selector(openDockItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = destination.rawValue
            item.isEnabled = destination == .dashboard || (store?.requiresSetup == false && store?.workspace.sheet == nil)
        }
        return menu
    }

    @objc private func openDockItem(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let destination = AppWindow(rawValue: raw) else { return }
        show(destination)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !Self.runningTests, let store, !store.workspace.isDemo else { return .terminateNow }
        if store.isStoppingForQuit {
            return store.lifecycle == .stopped && store.owner == .none ? .terminateNow : .terminateCancel
        }
        // 注销和关机由系统管理，避免在系统退出流程中注销用户的后台登录项。
        if let reason = NSAppleEventManager.shared().currentAppleEvent?
            .paramDescriptor(forKeyword: kAEQuitReason)?.enumCodeValue,
           [kAELogOut, kAEShutDown, kAERestart, kAEReallyLogOut].contains(reason) {
            return .terminateNow
        }
        guard !confirmingQuit else { return .terminateCancel }
        confirmingQuit = true
        defer { confirmingQuit = false }
        let alert = NSAlert()
        if store.isBusy {
            alert.messageText = "请等当前操作完成后再退出"
            alert.addButton(withTitle: "好")
            alert.runModal()
            return .terminateCancel
        }
        alert.messageText = "退出 Mimi 并停止服务？"
        alert.informativeText = "已连接的手机和平板会断开。若要保持连接，直接关闭主窗口即可。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "退出并停止服务").hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn {
            // 即使发起退出时主窗口已经关闭，失败也要让用户看到服务状态。
            store.requestStopServiceAndQuit { [weak self, weak store] in
                store?.workspace.sheet = nil
                store?.workspace.navigate(.overview)
                self?.show()
            }
        }
        return .terminateCancel
    }
}

struct WorkspaceWindowReader: NSViewRepresentable {
    let delegate: WorkspaceDelegate

    final class Reader: NSView {
        weak var receiver: WorkspaceDelegate?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { receiver?.window = window }
        }
    }

    func makeNSView(context: Context) -> Reader {
        let reader = Reader()
        reader.receiver = delegate
        return reader
    }

    func updateNSView(_ nsView: Reader, context: Context) {}
}
