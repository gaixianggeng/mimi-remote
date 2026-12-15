import SwiftUI

struct WorkspaceView: View {
    let store: HostStore
    @Environment(\.openSettings) private var openSettings
    @State private var narrow = false
    @State private var opensNarrowSidebar = false
    @State private var restart = false
    @State private var visible = true
    @State private var reading = false
    @State private var selectionRevision = 0

    private var workspace: WorkspaceState { store.workspace }

    private var columns: Binding<NavigationSplitViewVisibility> {
        Binding {
            (narrow ? !opensNarrowSidebar : workspace.hidesSidebar) ? .detailOnly : .all
        } set: { visibility in
            if narrow {
                opensNarrowSidebar = visibility != .detailOnly
            } else {
                workspace.hidesSidebar = visibility == .detailOnly
            }
        }
    }

    var body: some View {
        @Bindable var workspace = workspace
        Group {
            if store.requiresSetup {
                DashboardView(store: store)
                    .navigationTitle("Mimi Remote Mac")
            } else {
                NavigationSplitView(columnVisibility: columns) {
                    sidebar
                        .navigationSplitViewColumnWidth(min: 168, ideal: 196, max: 240)
                } detail: {
                    content
                        .navigationTitle(workspace.page.title)
                        .toolbar { workspaceToolbar }
                }
                .navigationSplitViewStyle(.balanced)
                .onGeometryChange(for: Bool.self) { $0.size.width < 865 } action: { compact in
                    narrow = compact
                    opensNarrowSidebar = false
                }
                .onChange(of: workspace.page) { _, _ in opensNarrowSidebar = false }
            }
        }
        .frame(minWidth: 600, minHeight: 480)
        .sheet(item: $workspace.sheet, onDismiss: { store.preferredPairingTransport = nil }) { item in
            switch item {
            case .pairing:
                PairingView(store: store)
            case .codexSetup:
                if workspace.isDemo {
                    ContentUnavailableView("演示模式", systemImage: "laptopcomputer",
                                           description: Text("演示时不会更改这台 Mac 的 SSH 设置。"))
                        .frame(width: 420, height: 210)
                    Button("完成") { workspace.sheet = nil }.keyboardShortcut(.cancelAction).padding()
                } else {
                    CodexSharedSetupView(coordinator: .shared)
                }
            }
        }
        .onChange(of: store.requiresSetup) { _, required in
            if required {
                workspace.sheet = nil
                workspace.returnTransport = nil
                workspace.navigate(.overview)
            }
        }
        .onChange(of: store.requestedSettingsSection, initial: true) { _, section in
            guard let section else { return }
            store.requestedSettingsSection = nil
            switch section {
            case .assistants: workspace.navigate(.assistants)
            case .connections: workspace.reveal(.tailcat)
            case .fileAccess:
                workspace.settings = .permissions
                openSettings()
            }
        }
        .alert("重新启动 Mac 服务？", isPresented: $restart) {
            Button("取消", role: .cancel) {}
            Button("重新启动", role: .destructive) { Task { await store.restartService() } }
        } message: {
            Text("移动连接会短暂断开，执行中的任务可能受影响。已有配置和配对会保留。")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            guard let window = note.object as? NSWindow,
                  window.identifier?.rawValue == AppWindow.dashboard.rawValue else { return }
            visible = window.occlusionState.contains(.visible)
        }
        .task(id: polling) { await observeClients() }
        .onChange(of: store.sessionScope, initial: true) { old, scope in
            workspace.sessions.reconcileScope(scope)
            // 选择变化时先切本地筛选，再由唯一的视图任务检查缓存。
            // 首次出现及请求进行中不重复触发本机检查。
            if old.preferred != scope.preferred, old.available == scope.available,
               workspace.sessions.followsApp, !workspace.sessions.isRefreshing {
                selectionRevision &+= 1
            }
        }
        .task(id: sessionRequest) {
            guard let request = sessionRequest else { return }
            await workspace.sessions.loadForDisplay(store, recentOnly: request.recentOnly)
        }
    }

    private var sidebar: some View {
        List(selection: Binding<WorkspacePage?>(
            get: { workspace.page },
            set: { if let page = $0 { workspace.navigate(page) } }
        )) {
            Section(workspace.isDemo ? "Mimi Remote · 演示" : "Mimi Remote") {
                ForEach(WorkspacePage.allCases) { page in
                    WorkspaceLabel(page: page, selected: workspace.page == page)
                        .tag(page)
                        .padding(.vertical, 4)
                        .accessibilityIdentifier("workspace.\(page)")
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 6) {
                Button {
                    workspace.navigate(.overview)
                } label: {
                    Label(store.lifecycle.title, systemImage: store.lifecycle.symbolName)
                        .foregroundStyle(store.lifecycle == .ready ? Color.mimiSuccess : .secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                Divider()
                SettingsLink {
                    Label("设置", systemImage: "gearshape")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder private var content: some View {
        @Bindable var workspace = workspace
        VStack(spacing: 0) {
            if let transport = workspace.returnTransport {
                HStack {
                    Button("返回配对", systemImage: "arrow.turn.up.left") { store.presentPairing(transport) }
                    Text("返回时会重新检查配对条件。").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("取消返回", systemImage: "xmark") { workspace.returnTransport = nil }
                        .labelStyle(.iconOnly).buttonStyle(.plain)
                }
                .padding(12)
                Divider()
            }
            switch workspace.page {
            case .overview: DashboardView(store: store)
            case .sessions: SessionsWindowView(host: store, store: workspace.sessions)
            case .connections: ModuleBrowser(store: store, group: .connections, selection: $workspace.networks)
            case .assistants: ModuleBrowser(store: store, group: .agents, selection: $workspace.agents)
            case .diagnostics: DiagnosticsView(store: store)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ToolbarContentBuilder private var workspaceToolbar: some ToolbarContent {
        if workspace.page == .overview || workspace.page == .connections || workspace.page == .assistants {
            ToolbarItem {
                Button("刷新", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    .keyboardShortcut("r")
                    .disabled(reading || store.isRefreshingStatus || store.isBusy)
                    .help("刷新状态 (⌘R)")
            }
        }
        if workspace.page == .connections {
            ToolbarItem {
                Button("配对设备", systemImage: "qrcode") { store.presentPairing() }
                    .disabled(store.isBusy)
            }
        }
        if workspace.page == .overview || workspace.page == .diagnostics {
            ToolbarItem {
                Menu("服务操作", systemImage: "ellipsis.circle") {
                    Button("重新启动服务…") { restart = true }
                        .disabled(store.owner != .macApp || store.isBusy)
                    Button("高级设置…") {
                        workspace.settings = .advanced
                        openSettings()
                    }
                }
                .help("服务操作")
            }
        }
    }

    private func refresh() async {
        guard !reading else { return }
        reading = true
        defer { reading = false }
        await store.refreshWorkspaceStatus()
        if polling.active { await readClients() }
        if workspace.page == .overview, store.lifecycle == .ready {
            await workspace.sessions.reloadFromHost(store)
        }
    }

    private struct SessionRequest: Equatable {
        let endpoint: String?
        let available: [SessionRuntime]
        let recentOnly: Bool
        let serviceReady: Bool
        let selectionRevision: Int
    }

    private var sessionRequest: SessionRequest? {
        guard visible, !store.requiresSetup, workspace.page == .sessions ||
                (workspace.page == .overview && store.lifecycle == .ready) else { return nil }
        // 冷启动先等本机的轻量客户端快照，避免先对被 App 关闭的助手发起列举。
        if polling.ready && workspace.presence.state == .loading { return nil }
        return SessionRequest(endpoint: SessionsStore.endpoint(for: store),
                              available: store.sessionScope.available,
                              recentOnly: workspace.page == .overview,
                              serviceReady: polling.ready,
                              selectionRevision: selectionRevision)
    }

    private struct Polling: Equatable {
        var active: Bool
        var ready: Bool
        var endpoint: String?
    }

    private var polling: Polling {
        Polling(active: visible && !store.requiresSetup &&
                (workspace.page == .overview || workspace.page == .connections || workspace.page == .sessions),
                ready: store.status?.serviceOK == true && store.lifecycle != .stopped && store.lifecycle != .starting,
                endpoint: store.status?.endpoint)
    }

    private func readClients() async {
        await workspace.presence.refresh(ready: polling.ready, fetch: store.agent.connectedClients)
    }

    private func observeClients() async {
        let configuration = polling
        guard configuration.active else {
            workspace.presence.invalidate()
            return
        }
        while !Task.isCancelled {
            await readClients()
            guard configuration.ready, !workspace.isDemo, !Task.isCancelled else { return }
            let failed = workspace.presence.state == .unavailable
            do { try await Task.sleep(for: .seconds(failed ? 15 : 5)) } catch { return }
        }
    }
}
