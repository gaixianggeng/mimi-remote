import SwiftUI

struct WorkspaceSidebar: View {
    let store: HostStore
    let showsClients: Bool
    private var workspace: WorkspaceState { store.workspace }

    var body: some View {
        VStack(spacing: 0) {
            Button { workspace.navigate(.overview) } label: {
                HStack(spacing: 9) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable().frame(width: 36, height: 36).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(workspace.isDemo ? "Mimi · 演示" : "Mimi Remote")
                            .font(.system(size: 14, weight: .semibold))
                        HStack(spacing: 5) {
                            if store.lifecycle == .ready {
                                Circle().fill(.green).frame(width: 6, height: 6)
                            } else {
                                Image(systemName: store.lifecycle.symbolName)
                            }
                            Text(store.lifecycle == .ready ? "服务运行中" : store.lifecycle.title)
                        }.font(.callout).foregroundStyle(.primary.opacity(0.78))
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(store.lifecycle == .ready ? store.workspaceNetworkSummary : store.lifecycle.title)
            .padding(.horizontal, 14).padding(.top, 6).padding(.bottom, 16)

            List(selection: Binding<WorkspacePage?>(
                get: { workspace.page },
                set: { if let page = $0 { workspace.navigate(page) } }
            )) {
                ForEach(WorkspacePage.allCases) { page in
                    Label {
                        Text(page.title)
                    } icon: {
                        WorkspacePageIcon(page: page, selected: workspace.page == page)
                    }
                    .padding(.vertical, 5)
                    .tag(page)
                    .accessibilityIdentifier("workspace.\(page)")
                }
                if showsClients {
                    Section {
                        clients
                    } header: {
                        Text("设备").font(.callout.weight(.semibold))
                            .foregroundStyle(.primary.opacity(0.83))
                            .padding(.top, 12)
                    }
                }
            }
            .listStyle(.sidebar)
            .tint(Color.mimiControlAccent)

            SettingsLink {
                Label("设置", systemImage: "gearshape")
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceRowStyle()).padding(10)
        }
    }

    @ViewBuilder private var clients: some View {
        let state = workspace.presence.state
        if case .online(let snapshot) = state, !snapshot.clients.isEmpty {
            ForEach(snapshot.clients.prefix(3)) { client in
                Button { workspace.showClients() } label: {
                    HStack {
                        Label { Text(client.compactTitle) } icon: {
                            Image(systemName: client.symbol).foregroundStyle(Color.mimiControlAccent)
                        }
                        Spacer()
                        Circle().fill(.green).frame(width: 6, height: 6)
                    }.frame(minHeight: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue("已连接")
                .help("查看连接")
            }
            if snapshot.clients.count > 3 || snapshot.unidentifiedConnections > 0 {
                statusLink(snapshot.summary)
            }
        } else {
            statusLink(state.overviewTitle)
        }
    }

    private func statusLink(_ title: String) -> some View {
        Button { workspace.showClients() } label: {
            Text(title).font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("查看连接")
        .accessibilityHint("查看连接")
    }
}

private struct WorkspacePageIcon: View {
    let page: WorkspacePage
    let selected: Bool
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 14
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let icon = Image(systemName: page.symbol)
            .symbolRenderingMode(.monochrome)
            .symbolVariant(selected ? .fill : .none)
            .imageScale(.medium)
            .font(.system(size: size, weight: .regular))

        if prominence == .increased {
            icon.foregroundStyle(.primary)
        } else if selected {
            icon.foregroundStyle(Color.mimiControlAccent)
        } else {
            icon.foregroundStyle(Color.primary.opacity(contrast == .increased ? 1 : 0.67))
        }
    }
}
