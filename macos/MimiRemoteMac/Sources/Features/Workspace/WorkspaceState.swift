import SwiftUI

enum WorkspacePage: Int, CaseIterable, Identifiable {
    case overview, sessions, connections, assistants, diagnostics

    var id: Self { self }
    var shortcut: KeyEquivalent { KeyEquivalent(Character(String(rawValue + 1))) }

    var title: String {
        switch self {
        case .overview: "概览"
        case .sessions: "会话"
        case .connections: "连接"
        case .assistants: "代理"
        case .diagnostics: "诊断"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .sessions: "text.bubble"
        case .connections: "link"
        case .assistants: "cube"
        case .diagnostics: "waveform.path.ecg.rectangle"
        }
    }
}

enum WorkspaceSheet: Identifiable {
    case pairing, codexSetup
    var id: Self { self }
}

enum SettingsTab: String, CaseIterable {
    case general, permissions, updates, advanced
}

/// 每个分区持有自己的选择和详情显隐。隐藏详情后再打开会回到上次选择。
struct ModuleSelection: Equatable {
    var selected: HostModuleID
    var isPresented = false

    mutating func reveal(_ module: HostModuleID) {
        selected = module
        isPresented = true
    }
}

@Observable @MainActor
final class WorkspaceState {
    private(set) var page: WorkspacePage = .overview
    var sheet: WorkspaceSheet?
    var settings: SettingsTab = .general
    var agents = ModuleSelection(selected: .codex)
    var networks = ModuleSelection(selected: .tailcat)
    var sessions = SessionsStore()
    let presence = ClientPresence()
    var returnTransport: OnboardingTransport?
    var isDemo = false
    var hidesSidebar = false
    // 用户选取的图片仅留在本次应用进程，不保存原文件、路径或访问书签。
    private(set) var localCover: NSImage?
    @ObservationIgnored private var pendingCover: UUID?

    // 概览和设置共享选择。异步解码完成时，只有最新一次选择可以生效。
    func beginCoverImport() -> UUID {
        let request = UUID()
        pendingCover = request
        return request
    }

    func finishCoverImport(_ request: UUID, image: NSImage?) -> Bool {
        guard pendingCover == request else { return false }
        pendingCover = nil
        if let image { localCover = image }
        return true
    }

    func useBuiltInCover() {
        pendingCover = nil
        localCover = nil
    }

    func showClients() {
        guard sheet == nil else { return }
        networks.isPresented = false
        navigate(.connections)
    }

    func showSession(_ session: DesktopSession) {
        guard sheet == nil else { return }
        sessions.focus(session)
        navigate(.sessions)
    }

    func navigate(_ destination: WorkspacePage) {
        guard sheet == nil else { return }
        page = destination
    }

    func reveal(_ module: HostModuleID) {
        guard sheet == nil else { return }
        if module.isAgent {
            agents.reveal(module)
            navigate(.assistants)
        } else {
            networks.reveal(module)
            navigate(.connections)
        }
    }

    func leavePairing(for destination: WorkspacePage, transport: OnboardingTransport) {
        guard sheet == .pairing else { return }
        sheet = nil
        returnTransport = transport
        navigate(destination)
    }

#if DEBUG
    func prepareDemo() {
        isDemo = true
        sessions = .demo
        presence.installDemo()
    }
#endif
}

extension HostStore {
    var requiresSetup: Bool {
        isOnboardingInProgress || lifecycle == .notConfigured || lifecycle == .migrationRequired
    }

    func presentPairing(_ transport: OnboardingTransport? = nil) {
        guard !requiresSetup, workspace.sheet == nil else { return }
        preferredPairingTransport = transport
        workspace.returnTransport = nil
        workspace.sheet = .pairing
    }

    /// 只有用户点击刷新时才主动读取额度。单纯展示窗口沿用已有的后台监测。
    func refreshWorkspaceStatus() async {
        guard !isBusy, !isRefreshingStatus, !requiresSetup else { return }
        await observeServiceStatePassively()
        if lifecycle == .ready, owner == .macApp, !isBusy {
            _ = try? await fetchAndApplyLatestStatus()
            await refreshTailcatStatus()
        }
    }
}
