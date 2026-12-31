import AppKit
import SwiftUI

enum MenuBarPresentation {
    static func showsUnconfiguredGuideCard(
        lifecycle: HostLifecycleState,
        isOnboardingInProgress: Bool,
        hasConfiguration: Bool
    ) -> Bool {
        lifecycle == .notConfigured || isOnboardingInProgress || (lifecycle == .loading && !hasConfiguration)
    }

    static func unconfiguredGuideTitle(isOnboardingInProgress: Bool) -> String {
        isOnboardingInProgress ? "继续完成首次设置" : "完成首次设置"
    }

    static func unconfiguredGuideMessage(isOnboardingInProgress: Bool) -> String {
        if isOnboardingInProgress {
            return "首次设置尚未完成。回到设置向导选择代码目录并检查代理与连接方式，完成后即可在此管理全部开关。"
        }
        return "完成首次设置后，即可在这里管理 AI 编程代理、手机连接方式并生成配对二维码。"
    }

    static func unconfiguredGuideButtonTitle(isOnboardingInProgress: Bool) -> String {
        isOnboardingInProgress ? "继续首次设置…" : "完成首次设置…"
    }

    static func visibleErrorMessage(lifecycle: HostLifecycleState, lastError: String?) -> String? {
        guard let trimmed = lastError?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        if let detail = lifecycle.detail?.trimmingCharacters(in: .whitespacesAndNewlines),
           detail == trimmed
        {
            return nil
        }
        return DiagnosticLogSanitizer.serviceMessage(trimmed)
    }

    static func connectionTitle(_ state: ClientPresence.State) -> String {
        switch state {
        case .loading: "正在检查连接…"
        case .offline: "服务未就绪"
        case .unavailable: "连接状态未知"
        case .online(let snapshot):
            if snapshot.unidentifiedConnections > 0 {
                snapshot.summary
            } else {
                snapshot.clients.isEmpty ? "暂无设备连接" : "已连接 \(snapshot.clients.count) 台设备"
            }
        }
    }

    @MainActor
    static func statusDetail(_ store: HostStore) -> String {
        switch store.lifecycle {
        case .loading: "正在读取服务状态…"
        case .notConfigured: "请先完成首次设置"
        case .migrationRequired: "可保留配置和配对"
        case .starting: store.startingDetail ?? "正在恢复设备连接…"
        case .ready: connectionTitle(store.workspace.presence.state)
        case .degraded, .failed: "打开概览查看修复建议"
        case .stopped: "可在概览启动服务"
        }
    }
}

struct MenuBarContentView: View {
    let store: HostStore
    let updates: AppUpdateStore
    let delegate: WorkspaceDelegate
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var refreshing = false
    @State private var connectionRead: (request: ConnectionRequest, previousSnapshot: Int)?
    @State private var loadingSessions = false
    @State private var connectionRevision = 0

    private var workspace: WorkspaceState { store.workspace }
    private var sessions: SessionsStore { workspace.sessions }
    private var canNavigate: Bool { !store.requiresSetup && workspace.sheet == nil }
    private var ready: Bool { !store.requiresSetup && store.lifecycle == .ready }

    private var endpoint: String? {
        guard ready, store.status?.serviceOK == true else { return nil }
        return SessionsStore.endpoint(for: store)
    }

    private struct ConnectionRequest: Equatable {
        let ready: Bool
        let endpoint: String?
        let revision: Int
    }

    private struct RecentRequest: Equatable {
        let endpoint: String
        let available: [SessionRuntime]
        let revision: Int
    }

    private var connectionRequest: ConnectionRequest {
        ConnectionRequest(ready: ready, endpoint: endpoint, revision: connectionRevision)
    }

    private var recentRequest: RecentRequest? {
        guard let endpoint, !checkingConnections, !workspace.isDemo,
              case .online = workspace.presence.state,
              loadingSessions || !sessions.isRefreshing else { return nil }
        return RecentRequest(endpoint: endpoint, available: store.sessionScope.available, revision: connectionRevision)
    }

    var body: some View {
        VStack(spacing: 10) {
            header
            if ready {
                recentSessions
            } else if !store.requiresSetup {
                Button("查看会话", systemImage: WorkspacePage.sessions.symbol) { show(.sessions) }
                    .disabled(!canNavigate)
                    .keyboardShortcut("2")
                    .buttonStyle(.link)
            }
            actions
        }
        .padding(12)
        .frame(width: 278)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial)
        .background(MenuBarWindowPositionGuard())
        .task(id: connectionRequest) { await readConnections() }
        .onChange(of: workspace.presence.state) { _, state in
            // 主窗口切页可能会结束轮询，此时仍打开的菜单需要自己的快照。
            if state == .loading && ready { connectionRevision &+= 1 }
        }
        // 主窗口仍在读取时不抢占它。旧任务完成或被取消后，重新检查共享缓存。
        .task(id: recentRequest) {
            guard recentRequest != nil, !Task.isCancelled else { return }
            loadingSessions = true
            defer { loadingSessions = false }
            await sessions.loadForDisplay(store, recentOnly: true)
        }
        .onDisappear { connectionRead = nil }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Button {
                if ready {
                    workspace.showClients()
                } else {
                    workspace.navigate(.overview)
                }
                show(.dashboard)
            } label: {
                HStack(spacing: 9) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable().frame(width: 34, height: 34)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            if ready {
                                Circle().fill(Color.mimiSuccess).frame(width: 7, height: 7)
                            }
                            Text(ready ? "服务运行中" : store.lifecycle.title)
                                .font(.headline)
                        }
                        statusDetail
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(workspace.sheet != nil)
            .help(ready ? "\(store.workspaceNetworkSummary) · 查看连接" : "打开主窗口")
            .accessibilityHint(ready ? "查看连接" : "打开主窗口")
            Button {
                Task {
                    refreshing = true
                    defer { refreshing = false }
                    await store.refreshWorkspaceStatus()
                    sessions.invalidateDisplayCache()
                    connectionRevision &+= 1
                }
            } label: {
                Label("刷新状态", systemImage: "arrow.clockwise")
                    .symbolEffect(.rotate, isActive: refreshing || store.isRefreshingStatus)
            }
            .disabled(refreshing || store.isRefreshingStatus || store.isBusy || store.requiresSetup)
            .help("刷新服务和最近会话 (⌘R)")
            .keyboardShortcut("r")
            Button(action: settings) {
                Label("设置…", systemImage: "gearshape")
            }
            .overlay(alignment: .topTrailing) {
                if updates.showsUpdateNotice {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.caption2)
                        .symbolRenderingMode(.palette)
                        .offset(x: 1, y: -1)
                        .foregroundStyle(.white, .blue)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel(updates.showsUpdateNotice ? "设置，有新版本" : "设置")
            .help(updates.showsUpdateNotice ? "有新版本，查看更新" : "设置 (⌘,)")
            .keyboardShortcut(",")
        }
        .labelStyle(.iconOnly)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .modifier(MenuControlStyle())
    }

    @ViewBuilder private var statusDetail: some View {
        let detail = MenuBarPresentation.statusDetail(store)
        if ready && checkingConnections {
            Text("正在检查连接…")
        } else if ready, case .online = workspace.presence.state {
            ViewThatFits(in: .horizontal) {
                Text("\(store.workspaceNetworkSummary) · \(detail)").fixedSize()
                Text(detail)
            }
        } else {
            Text(detail)
        }
    }

    private var recentSessions: some View {
        let rows = checkingConnections ? [] : sessions.menuRecents(for: store)
        return VStack(spacing: 1) {
            HStack {
                Text("最近会话").fontWeight(.medium).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    sessions.browseCurrentFilter()
                    show(.sessions)
                } label: {
                    HStack(spacing: 3) {
                        Text("查看全部")
                        Image(systemName: "chevron.right").imageScale(.small)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.mimiPrimary)
                .help("查看会话 (⌘2)")
                .keyboardShortcut("2")
            }
            .font(.caption)
            .padding(.horizontal, 8).padding(.vertical, 5)
            if !rows.isEmpty && (sessions.refreshNotice != nil || sessions.hasOverviewNotice(for: store.sessionScope)) {
                Text(sessions.refreshNotice == nil ? "部分会话暂时无法读取" : "正在显示上次读取的会话")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if rows.isEmpty {
                Text(emptyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 10)
            }
            ForEach(Array(rows.enumerated()), id: \.element.id) { offset, session in
                sessionRow(session, number: offset + 1)
            }
        }
        .disabled(!canNavigate)
        .padding(5)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 13))
    }

    private var checkingConnections: Bool {
        guard !workspace.isDemo else { return false }
        guard let connectionRead, connectionRead.request == connectionRequest else { return true }
        return workspace.presence.state == .loading || workspace.presence.snapshotRevision == connectionRead.previousSnapshot
    }

    private var emptyText: String {
        guard endpoint != nil else { return "暂时无法读取会话" }
        if checkingConnections { return "正在读取会话…" }
        guard case .online = workspace.presence.state else { return "暂时无法读取会话" }
        if store.sessionScope.available.isEmpty {
            return store.sessionScope.hostEnabled.isEmpty ? "没有已启用的代理" : "当前范围内没有可用代理"
        }
        if sessions.isRefreshing { return sessions.progressTitle }
        switch sessions.phase {
        case .idle, .loading: return "正在读取会话…"
        case .failed: return "暂时无法读取会话"
        case .loaded:
            return sessions.hasOverviewNotice(for: store.sessionScope) ? "部分会话暂时无法读取" : "暂无最近会话"
        }
    }

    private func sessionRow(_ session: DesktopSession, number: Int) -> some View {
        let badge = SessionRowBadge.activity(session.activity)
        return Button {
            guard !checkingConnections, sessions.openFromMenu(session, on: store) else { return }
            show(.dashboard)
        } label: {
            HStack(spacing: 8) {
                RuntimeBrandMarkIcon(mark: session.runtime.brandMark, size: 15)
                Text(session.title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                if session.activity != .idle {
                    Text(badge.title)
                        .foregroundStyle(session.activity == .running ? Color.mimiPrimary : badge.color)
                        .font(.caption).fixedSize()
                }
                Text("\(number)").monospacedDigit().foregroundStyle(.secondary).font(.callout)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceRowStyle())
        .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: [])
        .help("\(session.runtime.title) · \(session.title)")
        .accessibilityLabel("\(session.runtime.title)，\(session.title) \(badge.title)")
    }

    private var actions: some View {
        HStack(spacing: 7) {
            Button {
                show(.dashboard)
            } label: {
                Label(store.requiresSetup ? "设置向导" : "主窗口", systemImage: "macwindow")
                    .frame(maxWidth: .infinity)
            }
            .modifier(MenuControlStyle(prominent: true))
            .tint(Color.mimiControlAccent.mix(with: .black, by: colorScheme == .dark ? 0.30 : 0))
            .help(store.requiresSetup ? "回到设置向导 (⌘0)" : "打开主窗口 (⌘0)")
            .keyboardShortcut("0")
            Button {
                show(.pairing)
            } label: {
                Label("配对设备", systemImage: "qrcode").frame(maxWidth: .infinity)
            }
            .disabled(!canNavigate || store.isBusy)
            .help("配对设备 (⇧⌘P)")
            .keyboardShortcut("p", modifiers: [.shift, .command])
            Button(role: .destructive) {
                dismiss()
                DispatchQueue.main.async { NSApp.terminate(nil) }
            } label: {
                Label("退出并停止服务…", systemImage: "power")
            }
            .buttonBorderShape(.circle)
            .labelStyle(.iconOnly)
            .disabled(store.isBusy || store.isStoppingForQuit)
            .help(store.isStoppingForQuit ? "正在停止服务…" : "退出并停止服务… (⌘Q)")
            .keyboardShortcut("q")
            .accessibilityLabel(store.isStoppingForQuit ? "正在停止服务" : "退出并停止服务…")
        }
        .controlSize(.large)
        .labelStyle(.titleAndIcon)
        .lineLimit(1)
        .modifier(MenuControlStyle())
    }

    private func readConnections() async {
        guard ready, !workspace.isDemo, !Task.isCancelled else { return }
        // 主窗口隐藏时不再轮询。展开面板只取一次连接快照，再按客户端的代理范围读取会话。
        connectionRead = (connectionRequest, workspace.presence.snapshotRevision)
        await workspace.presence.refresh(ready: store.status?.serviceOK == true, fetch: store.agent.connectedClients)
    }

    private func settings() {
        dismiss()
        if updates.showsUpdateNotice { workspace.settings = .updates }
        DispatchQueue.main.async {
            openSettings()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func show(_ window: AppWindow) {
        dismiss()
        DispatchQueue.main.async { delegate.show(window) }
    }
}

private struct MenuControlStyle: ViewModifier {
    var prominent = false

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else if prominent {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

enum MenuBarWindowPlacement {
    static func correctedOriginY(
        windowFrame: CGRect,
        screenFrame: CGRect,
        menuBarHeight: CGFloat
    ) -> CGFloat {
        let highestAllowedOrigin = screenFrame.maxY - max(0, menuBarHeight) - windowFrame.height
        return min(windowFrame.minY, highestAllowedOrigin)
    }
}

private struct MenuBarWindowPositionGuard: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        MenuBarWindowProbeView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? MenuBarWindowProbeView)?.scheduleAdjustment()
    }
}

private final class MenuBarWindowProbeView: NSView {
    private var adjustmentScheduled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleAdjustment()
    }

    override func layout() {
        super.layout()
        scheduleAdjustment()
    }

    func scheduleAdjustment() {
        guard !adjustmentScheduled else { return }
        adjustmentScheduled = true

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.adjustmentScheduled = false
            self.keepWindowBelowMenuBar()
        }
    }

    private func keepWindowBelowMenuBar() {
        guard let window, let screen = window.screen else { return }

        let currentFrame = window.frame
        let correctedY = MenuBarWindowPlacement.correctedOriginY(
            windowFrame: currentFrame,
            screenFrame: screen.frame,
            menuBarHeight: inferredMenuBarHeight(for: screen)
        )
        guard correctedY < currentFrame.minY - 0.5 else { return }

        // 全屏空间会把隐藏状态栏的锚点放到屏幕顶端；只修正垂直越界，保留系统计算的水平锚点。
        var correctedFrame = currentFrame
        correctedFrame.origin.y = correctedY
        window.setFrame(correctedFrame, display: true, animate: false)
    }

    private func inferredMenuBarHeight(for screen: NSScreen) -> CGFloat {
        let targetInset = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let visibleMenuBarInset = NSScreen.screens
            .map { max(0, $0.frame.maxY - $0.visibleFrame.maxY) }
            .max() ?? 0

        return max(NSStatusBar.system.thickness, max(targetInset, visibleMenuBarInset))
    }
}

#if DEBUG
    #Preview("菜单栏 · 等待迁移") {
        MenuBarContentView(store: .preview(.migrationRequired), updates: AppUpdateStore(), delegate: WorkspaceDelegate())
    }

    #Preview("菜单栏 · 服务可用") {
        MenuBarContentView(store: .preview(.ready), updates: AppUpdateStore(), delegate: WorkspaceDelegate())
    }
#endif
