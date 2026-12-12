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
        case .assistants: "助手"
        case .diagnostics: "诊断"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .sessions: "text.bubble"
        case .connections: "network"
        case .assistants: "sparkles.rectangle.stack"
        case .diagnostics: "waveform.path.ecg.rectangle"
        }
    }
}

/// SF Symbols 的画布比例各不相同。以网格为基准，给横向符号多一点宽度。
struct WorkspaceLabel: View {
    let page: WorkspacePage
    let selected: Bool

    private var size: CGFloat {
        switch page {
        case .overview, .connections: 16
        case .sessions, .assistants: 17
        case .diagnostics: 18
        }
    }

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: page.symbol)
                .symbolRenderingMode(.monochrome)
                .resizable()
                .scaledToFit()
                .fontWeight(.medium)
                .frame(width: size, height: size)
                .frame(width: 20, height: 20)
                .foregroundStyle(selected ? Color.mimiPrimary : Color.primary.opacity(0.72))
                .accessibilityHidden(true)
            Text(page.title)
                .fontWeight(selected ? .semibold : .regular)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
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
