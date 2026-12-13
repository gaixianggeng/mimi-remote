import SwiftUI

struct OverviewHeader: View {
    let store: HostStore
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @ScaledMetric private var wide: CGFloat = 560

    enum NextStep {
        case loading, permissions, connections, checkingAssistants, assistants, pairing
    }

    var step: NextStep {
        if store.lifecycle != .ready { return .loading }
        if store.owner != .homebrew && store.agentRegistrationState == .requiresApproval { return .permissions }
        if store.availablePairingNetworks.isEmpty { return .connections }
        if store.canPair { return .pairing }
        if HostModuleGroup.agents.modules.contains(where: {
            store.moduleEnabled($0) && store.runtime(for: $0)?.reason == "refresh_in_progress"
        }) { return .checkingAssistants }
        return .assistants
    }

    private var message: String {
        switch step {
        case .loading: return store.startingDetail ?? "正在检查后台服务和连接方式。"
        case .permissions: return "允许后台服务运行后，即可从移动设备访问。"
        case .connections: return "还没有可用的连接方式。"
        case .checkingAssistants: return "正在检查已启用的助手…"
        case .assistants:
            return HostModuleGroup.agents.modules.contains(where: { store.moduleEnabled($0) })
                ? "暂无可用于配对的助手，请检查助手状态。"
                : "请先启用一个助手并完成登录。"
        case .pairing:
            let available = HostModuleGroup.connections.modules.filter { module in
                guard let network = module.network else { return false }
                return store.availablePairingNetworks.contains(network)
            }
            return available.map { $0 == .tailcat ? "内置连接" : $0.title }.joined(separator: "、") + "可用"
        }
    }

    @ViewBuilder private var action: some View {
        switch step {
        case .loading, .checkingAssistants: ProgressView().controlSize(.small)
        case .permissions:
            Button("打开登录项设置…", systemImage: "gearshape") { store.openLoginItemsSettings() }
        case .connections:
            Button("设置连接", systemImage: "network") { store.workspace.navigate(.connections) }
        case .assistants:
            Button("管理助手", systemImage: "sparkles") { store.workspace.navigate(.assistants) }
        case .pairing:
            Button("配对设备", systemImage: "qrcode") { store.presentPairing() }
                .accessibilityIdentifier("overview.pair")
        }
    }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                Label {
                    Text(store.lifecycle == .ready ? "Mac 服务运行中" : store.lifecycle.title)
                } icon: {
                    Image(systemName: store.lifecycle.symbolName)
                        .foregroundStyle(store.lifecycle == .ready ? Color.mimiSuccess : .secondary)
                }
                .font(.title.weight(.semibold))
                Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Group {
                    if #available(macOS 26, *), !opaque, contrast == .standard {
                        action.buttonStyle(.glassProminent)
                    } else {
                        action.buttonStyle(.borderedProminent)
                    }
                }
                .controlSize(.large)
                .tint(Color.mimiControlAccent)
                .disabled(store.isBusy)
                .padding(.top, 3)
            }
            Spacer(minLength: 0)
            if showsIllustration {
                DeviceIllustration()
                    .frame(width: 193, height: 105)
                    .accessibilityHidden(true)
            }
        }
        .padding(22)
        .background {
            RoundedRectangle(cornerRadius: 18)
                .fill(LinearGradient(colors: [Color.mimiPrimary.opacity(0.045), Color.mimiPrimary.opacity(0.12)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= wide } action: { showsIllustration = $0 }
    }

    @State private var showsIllustration = true
}

private struct DeviceIllustration: View {
    var body: some View {
        ZStack {
            Ellipse()
                .fill(Color.mimiPrimary.opacity(0.08))
                .frame(width: 178, height: 13)
                .offset(y: 43)
            Image(systemName: "laptopcomputer")
                .font(.system(size: 96, weight: .ultraLight))
                .foregroundStyle(Color.mimiPrimary)
                .offset(x: -14)
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 48, height: 48)
                .offset(x: -14, y: -5)
            Image(systemName: "iphone")
                .font(.system(size: 67, weight: .light))
                .foregroundStyle(Color.mimiPrimary)
                .background(.background, in: RoundedRectangle(cornerRadius: 9))
                .offset(x: 61, y: 12)
        }
    }
}

struct RecentSessionsView: View {
    let store: HostStore
    private var sessions: SessionsStore { store.workspace.sessions }
    private var recent: [DesktopSession] {
        sessions.recent(for: store.sessionScope)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("最近会话").font(.title3.weight(.semibold))
                Spacer()
                Button("查看会话") {
                    sessions.browseCurrentFilter()
                    store.workspace.navigate(.sessions)
                }
                .buttonStyle(.link)
            }
            .padding(.bottom, 6)
            switch sessions.phase {
            case .idle, .loading:
                ProgressView(sessions.progressTitle).controlSize(.small).padding(.vertical)
            case .failed(let message):
                HStack {
                    if store.sessionScope.available.isEmpty {
                        Text(store.sessionScope.emptyMessage).foregroundStyle(.secondary)
                        Button("管理助手") { store.workspace.navigate(.assistants) }
                    } else {
                        Text(message).foregroundStyle(.secondary)
                        Button(sessions.needsAssistantCheck ? "重新检查助手" : "重试") {
                            Task { await sessions.loadForDisplay(store, recentOnly: true, force: true) }
                        }
                    }
                }
                .padding(.vertical)
            case .loaded:
                if let notice = sessions.refreshNotice {
                    HStack {
                        Label(notice, systemImage: "clock.arrow.circlepath")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("重试") {
                            Task { await sessions.loadForDisplay(store, recentOnly: true, force: true) }
                        }
                        .disabled(sessions.isRefreshing)
                    }
                    .font(.callout)
                    .padding(.vertical, 6)
                } else if !sessions.notices.isEmpty {
                    Label("部分会话暂时无法读取，可在会话页查看原因。", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary).padding(.vertical, 6)
                }
                if recent.isEmpty && sessions.waitingForFilteredSource {
                    ProgressView().controlSize(.small)
                } else if recent.isEmpty {
                    Text("暂无最近会话。在手机或电脑上使用已启用的助手后，会话会显示在这里。")
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                }
                ForEach(recent) { session in
                    Button {
                        sessions.focus(session)
                        store.workspace.navigate(.sessions)
                    } label: {
                        HStack(spacing: 12) {
                            RuntimeBrandMarkIcon(mark: session.runtime.brandMark, size: 22)
                                .accessibilityLabel(session.runtime.title)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(session.title).fontWeight(.medium).lineLimit(1)
                                Text(session.projectName.isEmpty ? session.runtime.title : session.projectName)
                                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if let updated = session.updatedAt {
                                Text(SessionRowBadge.timeText(for: updated)).font(.callout).foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 9)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(WorkspaceRowStyle())
                    Divider().padding(.leading, 42)
                }
            }
        }
        .padding(.top, 3)
    }
}

struct AssistantOverview: View {
    let store: HostStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("助手").font(.title3.weight(.semibold))
                Spacer()
                Button("管理助手") { store.workspace.navigate(.assistants) }.buttonStyle(.link)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 156), spacing: 8)], alignment: .leading) {
                ForEach(HostModuleGroup.agents.modules) { module in
                    Button {
                        store.workspace.reveal(module)
                    } label: {
                        HStack(spacing: 9) {
                            if let mark = module.brandMark {
                                RuntimeBrandMarkIcon(mark: mark, size: 22)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(module == .deepseek ? "DeepSeek" : module.title).fontWeight(.medium)
                                Text(store.moduleStateTitle(module)).font(.callout).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(WorkspaceRowStyle())
                }
            }
        }
    }
}

struct WorkspaceRowStyle: ButtonStyle {
    var selected = false
    func makeBody(configuration: Configuration) -> some View {
        HighlightedRow(configuration: configuration, selected: selected)
    }

    private struct HighlightedRow: View {
        let configuration: ButtonStyle.Configuration
        let selected: Bool
        @State private var hovered = false
        var body: some View {
            configuration.label
                .background(Color.mimiPrimary.opacity(configuration.isPressed ? 0.18 : selected ? 0.12 : hovered ? 0.06 : 0),
                            in: RoundedRectangle(cornerRadius: 9))
                .onHover { hovered = $0 }
        }
    }
}
