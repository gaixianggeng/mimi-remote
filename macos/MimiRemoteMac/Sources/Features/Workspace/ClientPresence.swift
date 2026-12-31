import SwiftUI

/// 只读取本机控制接口给出的匿名序号和白名单字段。后台不会把连接凭据发到这里。
struct ClientSnapshot: Decodable, Equatable, Sendable {
    struct Client: Identifiable, Decodable, Equatable, Sendable {
        let id: Int
        let platform: String
        let runtimes: [String]
        let connectedAt: String
        var sessionScope: ClientSessionScope? = nil

        enum CodingKeys: String, CodingKey {
            case id, platform, runtimes
            case connectedAt = "connected_at"
            case sessionScope = "session_scope"
        }

        // 缺少平台信息时仍能识别 Mimi 客户端，不能由此推断安装版本。
        private var deviceName: String? {
            switch platform {
            case "ipad": "iPad"
            case "iphone": "iPhone"
            case "mac": "Mac"
            default: nil
            }
        }

        var compactTitle: String {
            deviceName ?? (platform == "legacy" ? "Mimi Remote" : "未识别平台")
        }

        var title: String {
            deviceName.map { "Mimi Remote · \($0)" } ?? compactTitle
        }

        var symbol: String {
            switch platform {
            case "ipad": "ipad"
            case "iphone": "iphone"
            case "mac": "laptopcomputer"
            default: "apps.iphone"
            }
        }

        var runtimeTitles: String {
            runtimes.compactMap { HostModuleID(rawValue: $0) }
                .filter(\.isAgent).map(\.title).joined(separator: "、")
        }

        var enabledTitles: String? {
            guard let sessionScope else { return nil }
            let titles = sessionScope.enabled.compactMap { SessionRuntime(rawValue: $0)?.title }
            return titles.isEmpty ? nil : titles.joined(separator: "、")
        }

        var selectedTitle: String? {
            guard let sessionScope else { return nil }
            if sessionScope.selection == "all" { return "全部" }
            return SessionRuntime(rawValue: sessionScope.selection)?.title
        }

        var start: Date? {
            try? Date(connectedAt, strategy: .iso8601)
        }
    }

    let clients: [Client]
    let unidentifiedConnections: Int

    enum CodingKeys: String, CodingKey {
        case clients
        case unidentifiedConnections = "unidentified_connections"
    }

    var summary: String {
        if unidentifiedConnections > 0 {
            let count = "\(unidentifiedConnections) 条未识别连接"
            return clients.isEmpty ? count : "\(clients.count) 个客户端 · \(count)"
        }
        return clients.isEmpty ? "当前没有客户端连接" : "\(clients.count) 个客户端已连接"
    }
}

@Observable @MainActor
final class ClientPresence {
    enum State: Equatable {
        case loading, offline, unavailable, online(ClientSnapshot)

        var overviewTitle: String {
            guard case .online(let snapshot) = self else { return title }
            guard !snapshot.clients.isEmpty else {
                return snapshot.unidentifiedConnections > 0 ? snapshot.summary : "暂无客户端连接"
            }
            let names = snapshot.clients.prefix(3).map(\.compactTitle).joined(separator: "、")
            let suffix = snapshot.clients.count > 3 ? "…" : ""
            let identified = "\(snapshot.clients.count) 个客户端已连接（\(names)\(suffix)）"
            guard snapshot.unidentifiedConnections > 0 else { return identified }
            return "\(identified) · \(snapshot.unidentifiedConnections) 条未识别连接"
        }

        var title: String {
            switch self {
            case .loading: "正在检查连接…"
            case .offline: "服务未就绪"
            case .unavailable: "暂时无法获取在线状态"
            case .online(let snapshot): snapshot.summary
            }
        }
    }

    private(set) var state = State.loading
    private(set) var sessionScopes: [ClientSessionScope] = []
    // 主窗口轮询与菜单共用快照。仅已采纳的结果能让等候中的菜单继续读取会话。
    private(set) var snapshotRevision = 0
    private var generation = 0
    private var demo: ClientSnapshot?

    func invalidate() {
        generation &+= 1
        state = .loading
    }

    func refresh(ready: Bool, fetch: @Sendable () async throws -> ClientSnapshot) async {
        generation &+= 1
        let current = generation
        defer {
            if current == generation && !Task.isCancelled { snapshotRevision &+= 1 }
        }
        guard ready else {
            sessionScopes = []
            state = .offline
            return
        }
        if let demo {
            sessionScopes = demo.clients.compactMap(\.sessionScope)
            state = .online(demo)
            return
        }
        let snapshot = try? await fetch()
        guard !Task.isCancelled, current == generation else { return }
        if let snapshot, snapshot.unidentifiedConnections >= 0,
           Set(snapshot.clients.map(\.id)).count == snapshot.clients.count {
            let scopes = snapshot.clients.compactMap(\.sessionScope)
            if sessionScopes != scopes { sessionScopes = scopes }
            if state != .online(snapshot) { state = .online(snapshot) }
        } else {
            // 短时读失败不应突然扩大浏览范围，服务重启及空快照会清除已知偏好。
            state = .unavailable
        }
    }

#if DEBUG
    func installDemo() {
        demo = ClientSnapshot(clients: [
            .init(id: 1, platform: "ipad", runtimes: ["codex", "claude"],
                  connectedAt: Date.now.addingTimeInterval(-860).ISO8601Format(),
                  sessionScope: ClientSessionScope(enabled: ["codex", "claude", "agy"], selection: "all")),
            .init(id: 2, platform: "iphone", runtimes: ["codex"],
                  connectedAt: Date.now.addingTimeInterval(-190).ISO8601Format(),
                  sessionScope: ClientSessionScope(enabled: ["codex", "claude", "deepseek"], selection: "codex"))
        ], unidentifiedConnections: 0)
        if let demo {
            sessionScopes = demo.clients.compactMap(\.sessionScope)
            state = .online(demo)
        }
    }
#endif
}

struct ClientPanel: View {
    let store: HostStore

    @ScaledMetric private var textWidth: CGFloat = 355

    var body: some View {
        let state = store.workspace.presence.state
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 24) {
                    illustration(state)
                    clients(state).frame(minWidth: textWidth)
                }
                clients(state)
            }
            if case .online(let snapshot) = state {
                Text(snapshot.unidentifiedConnections > 0
                     ? "同一个 App 可能建立多条连接。无法确认来源的连接会单独计数。"
                     : "仅显示当前与这台 Mac 保持连接的 App。突然断网时，状态可能延迟 2～3 分钟更新。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("workspace.connectedClients")
    }

    private func illustration(_ state: ClientPresence.State) -> some View {
        let devices: [String]
        if case .online(let snapshot) = state {
            devices = snapshot.clients.prefix(2).map(\.platform)
        } else {
            devices = []
        }
        return VStack(spacing: 4) {
            ConnectionOrbit(platforms: devices, localImage: store.workspace.localCover)
                .aspectRatio(460/320, contentMode: .fit)
            Text("这台 Mac").font(.headline)
            Text(store.lifecycle == .ready ? store.workspaceNetworkSummary : store.lifecycle.title)
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(minWidth: 220, idealWidth: 306, maxWidth: 340)
    }

    private func clients(_ state: ClientPresence.State) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("客户端").font(.workspaceHeading).accessibilityAddTraits(.isHeader)
            switch state {
            case .online(let snapshot):
                Text(snapshot.summary).foregroundStyle(.secondary)
                ForEach(snapshot.clients) { client in
                    Divider()
                    ConnectedClientRow(client: client)
                }
            case .loading, .offline, .unavailable:
                Text(state.title).foregroundStyle(.secondary)
                if state == .unavailable {
                    Text("请检查后台服务是否支持客户端列表。稍后会自动重试。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ConnectedClientRow: View {
    let client: ClientSnapshot.Client

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: client.symbol)
                    .font(.title2)
                    .frame(width: 26)
                    .foregroundStyle(Color.mimiControlAccent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(client.compactTitle).font(.workspaceRow)
                    if !client.runtimeTitles.isEmpty {
                        Text(client.runtimeTitles).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 4) {
                    Label("在线", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Color.mimiSuccess)
                    if let date = client.start {
                        Text("已连接 \(date, style: .relative)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            .accessibilityElement(children: .combine)
            if client.enabledTitles != nil || client.selectedTitle != nil {
                DisclosureGroup("App 的代理选择") {
                    VStack(alignment: .leading, spacing: 4) {
                        if let enabled = client.enabledTitles { Text("已选代理 · \(enabled)") }
                        if let selection = client.selectedTitle { Text("会话筛选 · \(selection)") }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
                .foregroundStyle(.secondary)
                .padding(.leading, 36)
            }
        }
        .font(.callout)
    }
}
