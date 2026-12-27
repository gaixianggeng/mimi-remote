import SwiftUI

struct ReadyOverview: View {
    let store: HostStore
    let compact: Bool
    let error: String?
    @ScaledMetric private var splitWidth: CGFloat = 686
    @ScaledMetric private var minimumHeight: CGFloat = 270

    var body: some View {
        let sessions = store.workspace.sessions
        let recent = sessions.phase == .loaded ? sessions.recent(for: store.sessionScope, limit: 5) : []
        let header = OverviewHeader(store: store, latest: recent.first)
        let remaining = Array(recent.dropFirst(header.featured == nil ? 0 : 1).prefix(4))
        GeometryReader { geometry in
            let size = geometry.size
            let stacked = size.width < splitWidth
            let inset: CGFloat = stacked ? 24 : 36
            let height = max(minimumHeight, min(size.height * 0.48, size.width / 2.60, 354))
            let row = max(54, min(70, (size.height - height - 104) / 4))
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header.frame(height: height)
                    VStack(alignment: .leading, spacing: 16) {
                        if compact {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 12) {
                                    service
                                    OverviewClientLink(store: store)
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    service
                                    OverviewClientLink(store: store)
                                }
                            }.font(.callout)
                        }
                        if let warning = store.loginItemWarning {
                            Label(warning, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange).textSelection(.enabled)
                        }
                        if let error {
                            Text(error).foregroundStyle(.red).textSelection(.enabled)
                        }
                        let columns = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 22))
                            : AnyLayout(HStackLayout(alignment: .top, spacing: 0))
                        columns {
                            RecentSessionsView(store: store, rows: remaining, rowHeight: row,
                                               showsFeatured: header.featured != nil)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if !stacked {
                                Divider().padding(.horizontal, min(50, size.width * 0.046))
                            }
                            AssistantOverview(store: store, rowHeight: row)
                                .frame(width: stacked ? nil : max(211, min(340, size.width * 0.305)))
                        }
                    }
                    .frame(maxWidth: 1100, alignment: .leading)
                    .padding(.horizontal, inset)
                    .padding(.top, compact ? 18 : 28).padding(.bottom, 22)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .ignoresSafeArea(.container, edges: store.workspace.returnTransport == nil ? .top : [])
    }

    private var service: some View {
        Label("服务运行中", systemImage: "checkmark.circle.fill")
            .foregroundStyle(Color.mimiSuccess)
    }
}

struct OverviewHeader: View {
    let store: HostStore
    var latest: DesktopSession?
    @AppStorage(WorkspaceCover.preference) private var cover = WorkspaceCover.defaultCover
    @Environment(\.colorSchemeContrast) private var contrast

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

    var featured: DesktopSession? { step == .pairing ? latest : nil }

    private var message: String {
        switch step {
        case .loading: store.startingDetail ?? "正在检查后台服务和连接方式。"
        case .permissions: "允许后台服务运行后，即可从移动设备访问。"
        case .connections: "还没有可用的连接方式。"
        case .checkingAssistants: "正在检查已启用的代理…"
        case .assistants:
            HostModuleGroup.agents.modules.contains(where: { store.moduleEnabled($0) })
                ? "暂无可用于配对的代理，请检查代理状态。"
                : "请先启用一个代理并完成登录。"
        case .pairing: store.workspaceNetworkSummary
        }
    }

    var body: some View {
        if store.lifecycle != .ready {
            HostStatusHeader(lifecycle: store.lifecycle)
            Text(message).foregroundStyle(.secondary)
        } else {
            GeometryReader { geometry in
                // 月亮是画面的第二个主体，给它留出独立空间。
                let moonlit = cover == .moonlit && store.workspace.localCover == nil
                let wide = geometry.size.width >= 686
                let inset: CGFloat = wide ? 36 : 24
                ZStack(alignment: .leading) {
                    CoverArtwork(cover: cover, localImage: store.workspace.localCover)
                    VStack(alignment: .leading, spacing: 9) {
                        if let session = featured {
                            HStack(spacing: 8) {
                                RuntimeBrandMarkIcon(mark: session.runtime.brandMark, size: 17)
                                    .environment(\.colorScheme, .dark)
                                Text(session.runtime.title)
                                if !session.projectName.isEmpty {
                                    Text("·")
                                    Text(session.projectName).lineLimit(1)
                                }
                            }.font(.headline)
                            Text(session.title)
                                .font(.system(size: wide ? 34 : 27, weight: .bold))
                                .lineLimit(wide ? 2 : 1).truncationMode(.tail)
                                .accessibilityAddTraits(.isHeader)
                                .help(session.title)
                            sessionStatus(session)
                            Button {
                                store.workspace.showSession(session)
                            } label: {
                                HStack(spacing: 8) {
                                    Text("打开会话")
                                    Image(systemName: "arrow.right").accessibilityHidden(true)
                                }
                            }
                            .accessibilityHint("查看会话详情")
                            .accessibilityIdentifier("overview.openSession")
                            .padding(.top, 10)
                        } else {
                            Text("Mac 服务运行中").font(.largeTitle.bold())
                            Text(message).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                            nextAction.padding(.top, 10)
                        }
                    }
                    .buttonStyle(CoverActionStyle())
                    .foregroundStyle(.white)
                    .padding(.leading, inset)
                    .padding(.top, 34)
                    .frame(maxWidth: geometry.size.width * (moonlit ? 0.41 : 0.55), alignment: .leading)
                }
                .overlay(alignment: .bottomTrailing) {
                    CoverPickerButton(workspace: store.workspace)
                        .padding(.trailing, 14).padding(.bottom, 10)
                }
            }
        }
    }

    private func sessionStatus(_ session: DesktopSession) -> some View {
        HStack(spacing: 7) {
            if session.activity != .idle {
                Image(systemName: session.activity == .running ? "waveform" : "exclamationmark.circle")
                    .accessibilityHidden(true)
                Text(SessionRowBadge.activity(session.activity).title)
                if session.updatedAt != nil { Text("·") }
            }
            if let date = session.updatedAt {
                Text(SessionRowBadge.timeText(for: date))
            } else if session.activity == .idle {
                Text("最近会话")
            }
        }
        .font(.body.weight(.medium))
        .opacity(contrast == .increased ? 1 : 0.9)
    }

    @ViewBuilder private var nextAction: some View {
        Group {
            switch step {
            case .loading, .checkingAssistants: ProgressView().controlSize(.small)
            case .permissions:
                Button("打开登录项设置…", systemImage: "gearshape") { store.openLoginItemsSettings() }
            case .connections:
                Button("设置连接", systemImage: "network") { store.workspace.navigate(.connections) }
            case .assistants:
                Button("管理代理", systemImage: "sparkles") { store.workspace.navigate(.assistants) }
            case .pairing:
                Button("配对设备", systemImage: "qrcode") { store.presentPairing() }
                    .accessibilityIdentifier("overview.pair")
            }
        }.disabled(store.isBusy)
    }
}

private struct CoverActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(.black)
            .padding(.vertical, 9).padding(.horizontal, 18)
            .background(.white, in: Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.76 : 1) : 0.62)
            .contentShape(Capsule())
    }
}
