import AppKit
import SwiftUI

/// 会话页沿用已有的桌面版和终端交接。详情仅展示列表元数据，不读取消息内容。
struct SessionsWindowView: View {
    let host: HostStore
    @Bindable var store: SessionsStore
    @State private var installedApps: Set<String> = []
    @State private var claudeDesktop: ClaudeDesktopAvailability = .notInstalled
    @State private var runtimeToEnable: SessionRuntime?
    @State private var copiedID: String?
    @FocusState private var listFocused: Bool
    @FocusState private var searchFocused: Bool
    @ScaledMetric private var splitThreshold: CGFloat = 660

    /// Codex、Claude 与 Antigravity 各记各的「打开」去处，互不影响。
    @AppStorage("sessions.openTarget.codex") private var codexOpenTarget = ""
    @AppStorage("sessions.openTarget.claude") private var claudeOpenTarget = ""
    @AppStorage("sessions.openTarget.agy") private var agyOpenTarget = ""
    @AppStorage("sessions.codexSharedHintMuted") private var codexSharedHintMuted = false
    /// 桌面版没在运行时无从判断接没接共用服务，沿用上一次看到的结果。
    @AppStorage("sessions.codexDesktopSharedSeen") private var codexDesktopSharedSeen = false

    init(host: HostStore, store: SessionsStore) {
        self.host = host
        self.store = store
    }

    var body: some View {
        VStack(spacing: 0) {
            if let status = store.handoffStatus {
                HStack(spacing: 8) {
                    if store.workingSessionID != nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "info.circle")
                    }
                    Text(status).frame(maxWidth: .infinity, alignment: .leading)
                    if store.workingSessionID == nil {
                        Button { store.handoffStatus = nil } label: {
                            Label("关闭提示", systemImage: "xmark").labelStyle(.iconOnly)
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .font(.callout)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.bar)
                .accessibilityIdentifier("sessions.claudeHandoffStatus")
            }
            GeometryReader { geometry in
                if geometry.size.width >= splitThreshold {
                    HSplitView {
                        sessionBrowser
                            .frame(minWidth: 346)
                        if store.isShowingDetail, let session = store.selectedSession {
                            sessionDetail(session, compact: false)
                                .frame(minWidth: 276, idealWidth: 298, maxWidth: 360)
                        }
                    }
                } else if store.isShowingDetail, let session = store.selectedSession {
                    sessionDetail(session, compact: true)
                } else {
                    sessionBrowser
                }
            }
        }
        .navigationTitle("会话")
        .toolbar {
            if enabledRuntimes.contains(.codex) {
                ToolbarItem {
                    Button {
                        host.workspace.sheet = .codexSetup
                    } label: {
                        Label("连接 Codex 桌面版", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(store.isDemo)
                    .help("设置本机 SSH，让 Codex 桌面版和手机共享同一条会话")
                    .accessibilityIdentifier("sessions.codexSharedSetup")
                }
            }
            ToolbarItem {
                Button {
                    Task { await reload() }
                } label: {
                    Label("刷新会话", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(store.isRefreshing)
                .help("刷新会话列表（⌘R）")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    if store.isShowingDetail {
                        hideDetail()
                    } else {
                        store.toggleDetail()
                    }
                } label: {
                    Label(detailActionTitle, systemImage: "sidebar.right")
                }
                .disabled(store.visibleSections.isEmpty)
                .help(detailActionTitle)
                .accessibilityIdentifier("sessions.toggleDetail")
            }
        }
        .task { refreshInstalledApps() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshInstalledApps()
        }
        .onExitCommand {
            if store.isShowingDetail, !searchFocused, host.workspace.sheet == nil {
                hideDetail()
            }
        }
        .alert(
            "没能完成",
            isPresented: Binding(get: { store.actionError != nil }, set: { if !$0 { store.actionError = nil } })
        ) {
            Button("好") { store.actionError = nil }
        } message: {
            Text(store.actionError ?? "")
        }
        .confirmationDialog(
            "启用\(runtimeToEnable?.title ?? "代理")？",
            isPresented: Binding(get: { runtimeToEnable != nil }, set: { if !$0 { runtimeToEnable = nil } }),
            titleVisibility: .visible,
            presenting: runtimeToEnable
        ) { runtime in
            Button("启用 \(runtime.title)") { Task { await enableRuntime(runtime) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("启用代理会重新加载服务，其他设备上正在进行的会话可能短暂中断。")
        }
    }

    private var detailActionTitle: String {
        store.isShowingDetail ? "收起会话详情" : "显示会话详情"
    }

    private func hideDetail() {
        if let id = store.selectedID { store.scrollAnchor = id }
        store.select(nil)
        listFocused = true
    }

    /// 搜索字段只出现在列表上。筛选单独常驻，避免搜索扩展后工具栏溢出。
    private var sessionBrowser: some View {
        VStack(spacing: 0) {
            filterBar
            noticeBar
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .searchable(text: $store.query, placement: .toolbar, prompt: "搜索会话或项目")
        .searchFocused($searchFocused)
    }

    private var filterBar: some View {
        let scope = host.sessionScope
        let choices = scope.available
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                if choices.count > 1 {
                    ViewThatFits(in: .horizontal) {
                        runtimePicker(choices).pickerStyle(.segmented).tint(Color.mimiControlAccent).fixedSize()
                        runtimePicker(choices).pickerStyle(.menu)
                    }
                } else if let runtime = choices.first {
                    RuntimeBrandMarkIcon(mark: runtime.brandMark, size: 16)
                    Text(runtime.title).fontWeight(.medium)
                }
                Spacer(minLength: 0)
                if store.phase == .loaded {
                    Text("\(store.visibleSections.reduce(0) { $0 + $1.sessions.count }) 条")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if store.isRefreshing, store.phase == .loaded { ProgressView().controlSize(.small) }
            }
            if host.workspace.presence.state == .unavailable {
                Label(scope.sourceCount > 0 ? "同步暂时不可用，沿用上次的代理选择。" : "App 选择暂不可用，显示本机已启用的代理。",
                      systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.secondary)
            } else if scope.sourceCount > 0 {
                HStack {
                    Label(scope.sourceCount > 1 ? "合并 \(scope.sourceCount) 个 App 的代理范围" : "使用 App 勾选的代理",
                          systemImage: "ipad.and.iphone")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if choices.count > 1 {
                        Toggle("跟随 App", isOn: Binding(
                            get: { store.followsApp },
                            set: { follow in
                                if follow { store.follow(scope) } else { store.choose(store.filter) }
                            }
                        ))
                        .toggleStyle(.switch)
                        .tint(Color.mimiControlAccent)
                        .controlSize(.small)
                        .help("跟随 App 的当前筛选。多端选择不同时显示全部，手动筛选只影响本机。")
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func runtimePicker(_ choices: [SessionRuntime]) -> some View {
        Picker("代理", selection: Binding(
            get: { store.filter },
            set: { store.choose($0) }
        )) {
            Text("全部").tag(SessionsStore.RuntimeFilter.all)
            ForEach(choices) { runtime in
                Text(runtime.title).tag(SessionsStore.RuntimeFilter(runtime))
            }
        }
        .labelsHidden()
        .accessibilityLabel("按代理筛选会话")
        .accessibilityIdentifier("sessions.filter")
    }

    /// 读取失败的说明放在内容外面：列表为空或搜索无结果时也要看得到原因。
    @ViewBuilder
    private var noticeBar: some View {
        if store.phase == .loaded, let notice = store.refreshNotice {
            HStack {
                Label(notice, systemImage: "clock.arrow.circlepath")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("重试") { Task { await reload() } }
                    .disabled(store.isRefreshing)
            }
            .font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .accessibilityIdentifier("sessions.stale")
        } else if store.phase == .loaded, !store.visibleNotices.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(store.visibleNotices, id: \.self) { notice in
                    Label(notice, systemImage: "exclamationmark.triangle")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityIdentifier("sessions.notices")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch store.phase {
        case .idle, .loading:
            ProgressView(store.progressTitle)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            ContentUnavailableView {
                Label("读不到会话", systemImage: "exclamationmark.bubble")
            } description: {
                Text(message)
            } actions: {
                if SessionsStore.endpoint(for: host) == nil {
                    Button("查看服务状态") { host.workspace.navigate(.overview) }
                } else if store.needsAssistantCheck {
                    Button("重新检查代理") { Task { await reload() } }
                    Button("管理代理") { host.workspace.navigate(.assistants) }
                } else if enabledRuntimes.isEmpty {
                    Button("管理代理") { host.workspace.navigate(.assistants) }
                } else {
                    Button("重试") { Task { await reload() } }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded:
            if store.waitingForFilteredSource && store.visibleSections.isEmpty {
                ProgressView(store.progressTitle)
            } else if let emptyState = store.emptyState {
                emptyStateView(emptyState)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                sessionList
            }
        }
    }

    @ViewBuilder
    private func emptyStateView(_ emptyState: SessionsStore.EmptyState) -> some View {
        switch emptyState {
        case .runtimeDisabled(let runtime):
            let presentation = RuntimeDisabledPresentation.resolve(for: runtime, host: host)
            let isUpdating = runtime == .claude ? host.isUpdatingClaude : (host.updatingModule == .codex)
            ContentUnavailableView {
                Label(presentation.title, systemImage: "exclamationmark.bubble")
            } description: {
                Text(presentation.description)
            } actions: {
                VStack(spacing: 8) {
                    Button(isUpdating ? "正在启用…" : presentation.primaryButtonTitle) {
                        runtimeToEnable = runtime
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isDemo || isUpdating || !host.canChangeModule(runtime.module))

                    if presentation.showsClaudeLoginActions, !store.isDemo {
                        Button("复制登录命令") {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            pasteboard.setString(presentation.loginCommand, forType: .string)
                        }
                        Button("打开终端") {
                            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
            }
        case .runtimeFailed(let runtime, let message):
            ContentUnavailableView {
                Label("暂时读不到 \(runtime.title) 会话", systemImage: "exclamationmark.bubble")
            } description: {
                Text(message)
            } actions: {
                Button("重试") { Task { await reload() } }
            }
        case .noSessions(let runtime, let hasMore):
            // 空页也可能带着后续页（子任务或网关裁掉的条目占满了前几页），
            // 所以空状态里同样要能继续加载，不能把唯一的入口藏起来。
            let title = runtime.map { "还没有 \($0.title) 会话" } ?? "还没有会话"
            let runtimeText = runtime?.title ?? "代理"
            ContentUnavailableView {
                Label(title, systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text(hasMore
                    ? "最近的记录里没有可显示的\(runtime.map { " \($0.title)" } ?? "")会话，可以继续读取更早的。"
                    : "在手机或电脑上开始一段 \(runtimeText) 对话后，会出现在这里。")
            } actions: {
                if hasMore { loadMoreButton }
            }
        case .noMatches(let hasMore):
            ContentUnavailableView {
                Label("没有匹配的会话", systemImage: "magnifyingglass")
            } description: {
                Text(hasMore
                    ? "已读取的会话里没有匹配的，更早的会话还没有读取。"
                    : "换个关键词或代理试试。")
            } actions: {
                Button("清除搜索和筛选") { store.showAll() }
                if hasMore { loadMoreButton }
            }
        }
    }

    private var sessionList: some View {
        ScrollViewReader { proxy in
            List(selection: Binding<String?>(
                get: { store.isShowingDetail ? store.selectedID : nil },
                set: { store.select($0) }
            )) {
                ForEach(store.visibleSections) { section in
                    Section {
                        ForEach(section.sessions) { session in
                            SessionRow(
                                session: session,
                                selected: store.isShowingDetail && store.selectedID == session.id,
                                opening: store.workingSessionID == session.id
                            ) {
                                openControl(for: session)
                            }
                            .tag(session.id)
                            .id(session.id)
                            .contextMenu { sessionMenu(for: session) }
                            .onGeometryChange(for: Bool.self) { geometry in
                                let frame = geometry.frame(in: .named("sessions.viewport"))
                                return frame.minY <= 32 && frame.maxY > 32
                            } action: { atTop in
                                if atTop { store.scrollAnchor = session.id }
                            }
                        }
                    } header: {
                        HStack(spacing: 7) {
                            Text(section.title).font(.headline).foregroundStyle(.primary)
                            Text("\(section.sessions.count)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }
                if store.filteredHasMore && !store.isRefreshing {
                    loadMoreButton
                        .buttonStyle(.borderless)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
            }
            .listStyle(.inset)
            .tint(Color.mimiControlAccent)
            .coordinateSpace(name: "sessions.viewport")
            .focused($listFocused)
            .accessibilityIdentifier("sessions.list")
            .onAppear {
                if let anchor = store.scrollAnchor {
                    proxy.scrollTo(anchor, anchor: .top)
                }
            }
            .onChange(of: store.isShowingDetail) { _, showing in
                if let id = store.selectedID { proxy.scrollTo(id) }
                if !showing, !searchFocused { listFocused = true }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if store.filter.includes(.claude), store.sessions.contains(where: { $0.runtime == .claude }) {
                    Label("切换 Claude 会话前，请先退出正在使用这条会话的外部终端或桌面窗口。", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(.bar)
                }
            }
        }
    }

    private func sessionDetail(_ session: DesktopSession, compact: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if compact {
                    Button { hideDetail() } label: {
                        Label("返回会话列表", systemImage: "chevron.backward")
                    }
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                }
                RuntimeBrandMarkIcon(mark: session.runtime.brandMark, size: 22)
                Text(session.runtime.title).font(.headline)
                if !compact {
                    Spacer()
                    Button { hideDetail() } label: {
                        Label("收起会话详情", systemImage: "xmark.circle.fill")
                            .labelStyle(.iconOnly).font(.title3).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(searchFocused ? nil : .cancelAction)
                    .help("收起会话详情（Esc）")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(session.title)
                            .font(.workspaceHeading)
                            .textSelection(.enabled)
                        if let date = session.updatedAt {
                            Text("更新于 \(date.formatted(date: .abbreviated, time: .shortened))")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(SessionRowBadge.badges(for: session), id: \.self) { badge in
                            Text(badge.title).font(.callout).foregroundStyle(badge.color)
                        }
                    }
                    handoffActions(for: session)
                    Divider()
                    if !session.cwd.isEmpty || !session.projectName.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            Label(session.projectName.isEmpty ? "项目目录" : session.projectName, systemImage: "folder")
                                .font(.headline)
                            if !session.cwd.isEmpty {
                                Text(session.cwd)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                Button("在访达中显示") { revealProject(session) }
                                    .buttonStyle(.borderless)
                                    .disabled(store.isDemo)
                            }
                        }
                    }
                    Button { copySessionID(session) } label: {
                        if copiedID == session.id {
                            Label("已复制会话 ID", systemImage: "checkmark")
                        } else {
                            Label("复制会话 ID", systemImage: "doc.on.doc")
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(store.isDemo)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 6)
            }
            .id(session.id)
        }
        .tint(Color.mimiControlAccent)
        .background(.background.secondary)
        .task(id: copiedID) {
            guard copiedID != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copiedID = nil }
        }
    }

    private func handoffActions(for session: DesktopSession) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let target = preferredTarget(for: session) {
                let targets = candidates(for: session)
                let reason = unavailableReason(for: session, target: target)
                HStack(spacing: 6) {
                    Button { open(session, with: target, remember: true) } label: {
                        Label("使用 \(target.title) 打开", systemImage: target.systemImage)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isDemo || store.workingSessionID != nil || reason != nil)
                    if targets.count > 1 {
                        Menu("其他打开方式", systemImage: "chevron.down") {
                            targetMenu(for: session)
                        }
                        .menuStyle(.button)
                        .menuIndicator(.hidden)
                        .labelStyle(.iconOnly)
                        .disabled(store.isDemo || store.workingSessionID != nil)
                        .help("选择打开方式，并记住这次选择")
                    }
                }
                .controlSize(.large)
                if store.workingSessionID == session.id {
                    ProgressView("正在打开…").controlSize(.small)
                } else if let reason {
                    Text(reason)
                } else if session.runtime == .claude, !store.isDemo {
                    if let desktopReason = unavailableReason(for: session, target: .claudeDesktop) {
                        Text("Claude 桌面版不可用。\(desktopReason)").foregroundStyle(.secondary)
                    } else if target == .claudeDesktop {
                        Text("打开前请确认已在 Claude 桌面版登录并能使用 Code。").foregroundStyle(.secondary)
                    }
                    if session.isActiveTurn {
                        Text("继续前会请你确认是否中断当前回合。").foregroundStyle(.secondary)
                    }
                } else if target == .antigravityDesktop {
                    Text(session.isActiveTurn
                         ? "点击后会先请您确认中断当前回合，再在 Antigravity 新会话中预填续接提示词（不自动发送）。"
                         : "将在 Antigravity 新会话中预填续接提示词（不自动发送）。")
                        .foregroundStyle(.secondary)
                } else if store.isDemo {
                    Text("演示模式下不会打开本机应用。").foregroundStyle(.secondary)
                }
                if session.runtime == .codex, !codexDesktopSharedSeen {
                    Button("连接 Codex 桌面版…") { host.workspace.sheet = .codexSetup }
                        .buttonStyle(.borderless)
                        .disabled(store.isDemo)
                }
            } else {
                Text(DesktopSessionActions.unsupportedHandoffDescription(for: session))
            }
        }
        .font(.callout)
    }

    private func copySessionID(_ session: DesktopSession) {
        guard !store.isDemo else { return }
        let board = NSPasteboard.general
        board.clearContents()
        if board.setString(session.threadID, forType: .string) {
            copiedID = session.id
        } else {
            store.actionError = "无法复制会话 ID，请重试。"
        }
    }

    private func revealProject(_ session: DesktopSession) {
        guard !store.isDemo, !session.cwd.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: session.cwd)])
    }

    private func candidates(for session: DesktopSession) -> [SessionOpenTarget] {
        SessionOpenTarget.candidates(for: session, installedBundleIDs: installedApps)
    }

    private func storedOpenTarget(for runtime: SessionRuntime) -> String {
        if store.isDemo { return "" }
        return switch runtime {
        case .codex: codexOpenTarget
        case .claude: claudeOpenTarget
        case .agy: agyOpenTarget
        case .deepseek: ""
        }
    }

    private func setStoredOpenTarget(_ value: String, for runtime: SessionRuntime) {
        switch runtime {
        case .codex: codexOpenTarget = value
        case .claude: claudeOpenTarget = value
        case .agy: agyOpenTarget = value
        case .deepseek: break
        }
    }

    private func unavailableReason(for session: DesktopSession, target: SessionOpenTarget) -> String? {
        target.unavailableReason(for: session, installedBundleIDs: installedApps, claudeDesktop: claudeDesktop)
    }

    private func preferredTarget(for session: DesktopSession) -> SessionOpenTarget? {
        SessionOpenTarget.preferred(
            stored: storedOpenTarget(for: session.runtime),
            candidates: candidates(for: session),
            installedBundleIDs: installedApps,
            claudeDesktopAllowed: session.runtime == .claude && unavailableReason(for: session, target: .claudeDesktop) == nil
        )
    }

    /// 行尾的「打开 ▾」：左半边用上次选的 App 直接打开，右半边选别的 App。
    @ViewBuilder
    private func openControl(for session: DesktopSession) -> some View {
        if store.workingSessionID == session.id {
            ProgressView()
                .controlSize(.small)
                .frame(minWidth: 28)
        } else if let target = preferredTarget(for: session) {
            let targets = candidates(for: session)
            let reason = unavailableReason(for: session, target: target)
            let allUnavailable = targets.allSatisfy { unavailableReason(for: session, target: $0) != nil }
            Menu {
                sessionMenu(for: session)
            } label: {
                Label {
                    Text(target.buttonTitle(for: session))
                } icon: {
                    if !store.isDemo, let icon = SessionOpenApps.icon(for: target) { Image(nsImage: icon) }
                }
                .labelStyle(.titleAndIcon)
            } primaryAction: {
                open(session, with: target, remember: false)
            }
            .menuStyle(.button)
            .controlSize(.small)
            .fixedSize()
            .disabled(store.isDemo || store.workingSessionID != nil || (allUnavailable && session.runtime != .claude))
            .help(reason ?? (target == .antigravityDesktop
                             ? "在 Antigravity 新会话中预填续接提示词。"
                             : "用 \(target.title) 打开这条会话。"))
            .accessibilityIdentifier("sessions.open.\(session.id)")
        }
    }

    private func open(_ session: DesktopSession, with target: SessionOpenTarget, remember: Bool) {
        guard !store.isDemo, enabledRuntimes.contains(session.runtime) else { return }
        if let reason = unavailableReason(for: session, target: target) {
            store.actionError = reason
            return
        }
        if session.runtime == .claude {
            let endpoint = SessionsStore.endpoint(for: host)
            let command = host.agent.terminalHandoffCommand
            Task {
                if let opened = await store.openClaude(session, target: target, endpoint: endpoint, command: command) {
                    setStoredOpenTarget(opened.storageValue, for: session.runtime)
                }
                refreshInstalledApps()
            }
            return
        }
        switch target {
        case .claudeDesktop: return
        case .codexDesktop:
            Task {
                if await openInCodexDesktop(session), remember {
                    setStoredOpenTarget(target.storageValue, for: session.runtime)
                }
            }
        case .antigravityDesktop:
            let endpoint = SessionsStore.endpoint(for: host)
            let installed = installedApps
            Task {
                let opened = await store.openInAntigravityDesktop(
                    session,
                    endpoint: endpoint,
                    installedBundleIDs: installed,
                    confirmInterrupt: { SessionInterruptConfirmation.confirm(for: $0, target: .antigravityDesktop) }
                ) { activeSession, turns, didInterrupt in
                    guard let prepared = AntigravityDesktopLink.prepareHandoff(
                        session: activeSession,
                        turns: turns,
                        didInterrupt: didInterrupt
                    ) else {
                        throw NSError(domain: "MimiRemoteMac.AntigravityDesktopLink", code: 1, userInfo: [
                            NSLocalizedDescriptionKey: "无法生成 Antigravity 续接链接，请稍后重试。",
                        ])
                    }
                    try await AntigravityDesktopLink.open(url: prepared.url)
                }
                if opened, remember {
                    setStoredOpenTarget(target.storageValue, for: session.runtime)
                }
            }
        case .terminal(let app):
            let command = host.agent.terminalHandoffCommand
            let endpoint = SessionsStore.endpoint(for: host)
            Task {
                let launched = await store.continueInTerminal(session, endpoint: endpoint, command: command) {
                    try await TerminalLauncher.launch($0, in: app, title: session.title)
                }
                if launched, remember {
                    setStoredOpenTarget(target.storageValue, for: session.runtime)
                }
            }
        }
    }

    /// 桌面版没接本机 SSH 时先建议配置；用户选「仍然打开」就不管会话是否被占用，直接打开。
    private func openInCodexDesktop(_ session: DesktopSession) async -> Bool {
        let connection = await CodexDesktopLink.connection()
        if connection != .notRunning { codexDesktopSharedSeen = connection == .shared }
        if !codexDesktopSharedSeen, !codexSharedHintMuted {
            switch CodexSharedHint.present() {
            case .cancel: return false
            case .showGuide:
                host.workspace.sheet = .codexSetup
                return false
            case .openAnyway(let mute):
                codexSharedHintMuted = mute
            }
        }
        return await store.openInCodexDesktop(session) { try await CodexDesktopLink.open(threadID: $0) }
    }

    private var loadMoreButton: some View {
        Button(store.isRefreshing ? "正在读取…" : "加载更早的会话") {
            Task { await store.loadMore(endpoint: SessionsStore.endpoint(for: host), runtimes: enabledRuntimes) }
        }
        .disabled(store.isRefreshing)
        .accessibilityIdentifier("sessions.loadMore")
    }

    @ViewBuilder
    private func targetMenu(for session: DesktopSession) -> some View {
        ForEach(candidates(for: session), id: \.self) { target in
            let reason = unavailableReason(for: session, target: target)
            Button {
                open(session, with: target, remember: true)
            } label: {
                Label {
                    Text(target.menuTitle(for: session, reason: reason))
                } icon: {
                    if !store.isDemo, let icon = SessionOpenApps.icon(for: target) { Image(nsImage: icon) }
                }
            }
            .disabled(store.isDemo || reason != nil || store.workingSessionID != nil)
        }
    }

    @ViewBuilder
    private func sessionMenu(for session: DesktopSession) -> some View {
        let targets = candidates(for: session)
        if targets.isEmpty, session.runtime == .agy,
           let reason = DesktopSessionActions.terminalUnavailableReason(for: session) {
            Button(reason) {}
                .disabled(true)
        } else {
            targetMenu(for: session)
        }
        if session.runtime == .codex, !codexDesktopSharedSeen {
            Button("让 Codex 桌面版和手机同时使用…") { host.workspace.sheet = .codexSetup }
                .disabled(store.isDemo)
        }
        Divider()
        Button("复制会话 ID") { copySessionID(session) }
            .disabled(store.isDemo)
        if !session.cwd.isEmpty {
            Button("在访达中显示项目") { revealProject(session) }
                .disabled(store.isDemo)
        }
    }

    private var enabledRuntimes: [SessionRuntime] {
        host.sessionScope.available
    }

    private func refreshInstalledApps() {
        claudeDesktop = store.isDemo ? .available : ClaudeDesktopLink.availability()
        installedApps = store.isDemo
            ? [
                SessionOpenTarget.codexDesktopBundleID,
                SessionOpenTarget.claudeDesktopBundleID,
                SessionOpenTarget.antigravityDesktopBundleID,
                TerminalApp.terminal.bundleID,
            ]
            : SessionOpenApps.installedBundleIDs()
    }

    private func reload() async {
        refreshInstalledApps()
        await store.reloadFromHost(host)
    }

    private func enableRuntime(_ runtime: SessionRuntime) async {
        let module = runtime.module
        guard !store.isDemo, !host.moduleEnabled(module), host.canChangeModule(module) else { return }
        await host.setModule(module, enabled: true)
    }
}

/// 助手未启用时的标题、原因说明与动作按钮（#1039）。
struct RuntimeDisabledPresentation: Equatable {
    let title: String
    let description: String
    let primaryButtonTitle: String
    let showsClaudeLoginActions: Bool
    let loginCommand: String

    @MainActor
    static func resolve(for runtime: SessionRuntime, host: HostStore) -> RuntimeDisabledPresentation {
        switch runtime {
        case .claude:
            let errorText = host.claudeError?.trimmingCharacters(in: .whitespacesAndNewlines)
            let configMessage = host.claudeConfiguration?.enabled == false
                ? host.claudeConfiguration?.message.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            let reason = host.claudeConfiguration?.reason
            let signedOut = reason == "claude_signed_out"
                || reason == "claude_auth_status_failed"
                || host.runtime(for: .claude)?.state == .signedOut
                || (errorText?.contains("登录") == true)
            let detail: String
            if let errorText, !errorText.isEmpty {
                detail = errorText
            } else if let configMessage, !configMessage.isEmpty {
                detail = configMessage
            } else if signedOut {
                detail = "已检测到 Claude Code，但尚未登录。请先在 Claude Code 中完成登录。"
            } else {
                detail = "Claude 通道当前已关闭。开启后可在这里查看并打开 Claude 会话。"
            }
            let loginCommand = host.runtime(for: .claude)?.effectiveLoginCommand ?? "claude"
            return RuntimeDisabledPresentation(
                title: "Claude 尚未启用",
                description: detail,
                primaryButtonTitle: signedOut ? "重新检测并启用" : "启用 Claude",
                showsClaudeLoginActions: signedOut,
                loginCommand: loginCommand
            )
        case .agy, .deepseek:
            return RuntimeDisabledPresentation(
                title: "\(runtime.title) 尚未启用",
                description: "请在「代理」中检查连接和启用状态。",
                primaryButtonTitle: "启用 \(runtime.title)",
                showsClaudeLoginActions: false, loginCommand: ""
            )
        case .codex:
            let errorText = host.codexError?.trimmingCharacters(in: .whitespacesAndNewlines)
            let guidance = MenuRuntimePresentation.codexUnavailableGuidance(for: host.runtime(for: .codex))
            let detail: String
            if let errorText, !errorText.isEmpty {
                detail = errorText
            } else if let guidance, !guidance.isEmpty {
                detail = guidance
            } else {
                detail = "Codex 通道当前已关闭。开启后可在这里查看并打开 Codex 会话。"
            }
            return RuntimeDisabledPresentation(
                title: "Codex 尚未启用",
                description: detail,
                primaryButtonTitle: "启用 Codex",
                showsClaudeLoginActions: false,
                loginCommand: "codex login"
            )
        }
    }
}

private struct SessionRow<Actions: View>: View {
    let session: DesktopSession
    let selected: Bool
    let opening: Bool
    @ViewBuilder let actions: () -> Actions
    @State private var hovering = false
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        let badges = SessionRowBadge.badges(for: session)
        let time = SessionRowBadge.timeText(for: session.updatedAt)
        HStack(spacing: 12) {
            RuntimeBrandMarkIcon(mark: session.runtime.brandMark, size: 24)
                .frame(width: 28, height: 28)
                .background {
                    if prominence == .increased {
                        RoundedRectangle(cornerRadius: 7).fill(.background)
                    }
                }
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(session.title)
                        .font(.workspaceRow)
                        .lineLimit(1)
                        .help(session.title)
                        .accessibilityLabel("\(session.runtime.title)，\(session.title)")
                    Spacer(minLength: 4)
                    Text(time).font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                }
                HStack(spacing: 8) {
                    Text(session.projectName.isEmpty ? session.runtime.title : session.projectName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    ForEach(badges, id: \.self) { badge in
                        Group {
                            if selected {
                                Text(badge.title).fontWeight(.medium)
                            } else {
                                Text(badge.title).foregroundStyle(badge.color)
                            }
                        }
                        .layoutPriority(1)
                    }
                    Spacer(minLength: 0)
                    if selected || hovering || voiceOver || opening {
                        actions().fixedSize()
                    }
                }
                .frame(minHeight: 20)
                .font(.callout)
            }
        }
        .padding(.vertical, 7)
        .frame(minHeight: 56)
        .overlay(alignment: .leading) {
            if selected && prominence != .increased {
                Capsule().fill(Color.mimiControlAccent)
                    .frame(width: 3, height: 26)
                    .offset(x: -7)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sessions.row.\(session.id)")
    }
}

/// 行尾的状态标记与时间文字，单独拆出便于测试。
enum SessionRowBadge: Hashable {
    case activity(DesktopSession.Activity)
    case holder(DesktopSession.Holder)

    var title: String {
        switch self {
        case .activity(.running): "运行中"
        case .activity(.waitingForApproval): "等待审批"
        case .activity(.waitingForInput): "等待回复"
        case .activity(.failed): "出错"
        case .activity(.idle): ""
        case .holder(.otherCodexProcess), .holder(.otherClaudeProcess): "电脑上已打开"
        case .holder(.agyDesktop): "Antigravity 桌面版已打开"
        case .holder(.claudeDesktop): "Claude 桌面版已打开"
        case .holder(.claudeTerminal): "终端里已打开"
        }
    }

    var color: Color {
        switch self {
        case .activity(.running): .mimiControlAccent
        case .activity(.failed): .red
        case .activity(.waitingForApproval), .activity(.waitingForInput): .orange
        default: .secondary
        }
    }

    var isWarning: Bool {
        if case .activity(let activity) = self { return activity != .idle }
        return false
    }

    static func badges(for session: DesktopSession) -> [SessionRowBadge] {
        var badges: [SessionRowBadge] = []
        if session.activity != .idle { badges.append(.activity(session.activity)) }
        if let holder = session.holder { badges.append(.holder(holder)) }
        return badges
    }

    /// 今天用相对时间（12 分钟前），更早的写日期和时间（昨天 21:40），与分组标题对得上。
    static func timeText(for date: Date?, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date else { return "" }
        if calendar.isDate(date, inSameDayAs: now), date <= now {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .full
            return formatter.localizedString(for: date, relativeTo: now)
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }
}
