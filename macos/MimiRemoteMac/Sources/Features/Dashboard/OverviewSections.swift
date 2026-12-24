import SwiftUI

private struct OverviewDetailStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        Color.primary.opacity(environment.colorSchemeContrast == .increased ? 1 : 0.76)
    }
}

struct OverviewClientLink: View {
    let store: HostStore

    var body: some View {
        Button {
            store.workspace.showClients()
        } label: {
            HStack(spacing: 4) {
                Text(store.workspace.presence.state.overviewTitle)
                    .multilineTextAlignment(.leading)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("查看连接")
        .accessibilityHint("查看连接")
        .accessibilityIdentifier("workspace.connectedClients")
    }
}

private struct OverviewSectionLink: View {
    let title: String
    let hint: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title).font(.workspaceHeading)
                Image(systemName: "chevron.right")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(hint)
        .accessibilityAddTraits(.isHeader)
        .accessibilityHint(hint)
    }
}

struct RecentSessionsView: View {
    let store: HostStore
    let rows: [DesktopSession]
    let rowHeight: CGFloat
    let showsFeatured: Bool
    private var sessions: SessionsStore { store.workspace.sessions }

    private func browse() {
        sessions.browseCurrentFilter()
        store.workspace.navigate(.sessions)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                OverviewSectionLink(title: "最近会话", hint: "查看会话", action: browse)
                Spacer()
                if sessions.phase == .loaded, sessions.refreshNotice == nil, sessions.hasOverviewNotice(for: store.sessionScope) {
                    Button(action: browse) {
                        HStack(spacing: 5) {
                            Label("部分会话暂时无法读取", systemImage: "exclamationmark.triangle")
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .font(.callout)
                    .foregroundStyle(OverviewDetailStyle())
                    .help("前往会话查看原因")
                    .accessibilityHint("前往会话查看原因")
                }
            }
            switch sessions.phase {
            case .idle, .loading:
                ProgressView(sessions.progressTitle).controlSize(.small).padding(.vertical)
            case .failed(let message):
                HStack {
                    if store.sessionScope.available.isEmpty {
                        Text(store.sessionScope.emptyMessage).foregroundStyle(.secondary)
                        Button("管理代理") { store.workspace.navigate(.assistants) }
                    } else {
                        Text(message).foregroundStyle(.secondary)
                        Button(sessions.needsAssistantCheck ? "重新检查代理" : "重试") {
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
                }
                if rows.isEmpty && sessions.waitingForFilteredSource {
                    ProgressView().controlSize(.small)
                } else if rows.isEmpty {
                    Text(showsFeatured ? "暂无其他会话" : "在手机或电脑上开始会话后，记录会显示在这里。")
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 12)
                } else {
                    VStack(spacing: 0) {
                        ForEach(rows) { session in
                            sessionRow(session)
                            if session.id != rows.last?.id {
                                Divider().padding(.leading, 46).padding(.trailing, 8)
                            }
                        }
                    }
                    .padding(.horizontal, -8)
                }
            }
        }
    }

    private func sessionRow(_ session: DesktopSession) -> some View {
        let title = session.projectName.isEmpty ? session.title : "\(session.runtime.title)，\(session.title)"
        return Button {
            store.workspace.showSession(session)
        } label: {
            HStack(spacing: 12) {
                RuntimeBrandMarkIcon(mark: session.runtime.brandMark, size: 22).frame(width: 26)
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.title)
                        .font(.workspaceRow)
                        .lineLimit(1)
                        .accessibilityLabel(title)
                    HStack(spacing: 6) {
                        Text(session.projectName.isEmpty ? session.runtime.title : session.projectName)
                            .lineLimit(1)
                        if session.activity != .idle {
                            Text("·").accessibilityHidden(true)
                            Text(SessionRowBadge.activity(session.activity).title).fixedSize()
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(OverviewDetailStyle())
                }
                Spacer(minLength: 0)
                if let updated = session.updatedAt {
                    Text(SessionRowBadge.timeText(for: updated))
                        .font(.callout)
                        .foregroundStyle(OverviewDetailStyle())
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 7)
            .frame(minHeight: rowHeight)
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceRowStyle())
        .help(session.title)
        .accessibilityHint("查看会话详情")
    }
}

struct AssistantOverview: View {
    let store: HostStore
    let rowHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            OverviewSectionLink(title: "代理", hint: "管理代理") { store.workspace.navigate(.assistants) }
            VStack(spacing: 0) {
                ForEach(HostModuleGroup.agents.modules) { module in
                    Button {
                        store.workspace.reveal(module)
                    } label: {
                        HStack(spacing: 12) {
                            if let mark = module.brandMark {
                                RuntimeBrandMarkIcon(mark: mark, size: 22, isMuted: !store.moduleEnabled(module))
                                    .frame(width: 26)
                            }
                            let name = module == .deepseek ? "DeepSeek" : module.title
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 6) {
                                    Text(name).fixedSize()
                                    Spacer(minLength: 0)
                                    WorkspaceModuleStatus(store: store, module: module).fixedSize()
                                }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(name)
                                    WorkspaceModuleStatus(store: store, module: module)
                                }
                            }
                            .font(.workspaceRow)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 8)
                        .frame(minHeight: rowHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(WorkspaceRowStyle())
                    .accessibilityHint("查看代理详情")
                    if module != HostModuleGroup.agents.modules.last {
                        Divider().padding(.leading, 46).padding(.trailing, 8)
                    }
                }
            }
            .padding(.horizontal, -8)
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
