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
    private var generation = 0
    private var demo: ClientSnapshot?

    func invalidate() {
        generation &+= 1
        state = .loading
    }

    func refresh(ready: Bool, fetch: @Sendable () async throws -> ClientSnapshot) async {
        generation &+= 1
        let current = generation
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
    var compact = false

    var body: some View {
        let state = store.workspace.presence.state
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("已连接的客户端", systemImage: "ipad.and.iphone")
                    .font(.headline)
                Spacer()
                if compact {
                    Button("查看连接") {
                        store.workspace.networks.isPresented = false
                        store.workspace.navigate(.connections)
                    }
                    .buttonStyle(.link)
                }
            }
            switch state {
            case .online(let snapshot):
                if compact {
                    HStack(spacing: 8) {
                        ForEach(snapshot.clients.prefix(3)) { client in
                            Image(systemName: client.symbol)
                                .foregroundStyle(Color.mimiPrimary)
                                .accessibilityLabel(client.title)
                        }
                        Text(snapshot.summary)
                        if !snapshot.clients.isEmpty {
                            Text(snapshot.clients.prefix(3).map(\.compactTitle)
                                .joined(separator: "、") + (snapshot.clients.count > 3 ? "…" : ""))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text(snapshot.summary).foregroundStyle(.secondary)
                    ForEach(snapshot.clients) { client in
                        Divider()
                        HStack(spacing: 12) {
                            Image(systemName: client.symbol)
                                .font(.title2)
                                .frame(width: 28)
                                .foregroundStyle(Color.mimiPrimary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(client.title).fontWeight(.medium)
                                if !client.runtimeTitles.isEmpty {
                                    Text("已连接 · \(client.runtimeTitles)").foregroundStyle(.secondary)
                                }
                                if let enabled = client.enabledTitles {
                                    Text("App 勾选 · \(enabled)").font(.callout).foregroundStyle(.secondary)
                                }
                                if let selection = client.selectedTitle {
                                    Text("会话筛选 · \(selection)").font(.callout).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 4) {
                                Label("在线", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(Color.mimiSuccess)
                                if let date = client.start {
                                    Text("已连接 \(date, style: .relative)")
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                            }
                            .font(.callout)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    Text(snapshot.unidentifiedConnections > 0
                         ? "同一个 App 可能建立多条连接。无法确认来源的连接会单独计数。"
                         : "仅显示当前与这台 Mac 保持连接的 App。突然断网时，状态可能延迟 2～3 分钟更新。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            case .loading, .offline, .unavailable:
                Text(state.title).foregroundStyle(.secondary)
                if state == .unavailable, !compact {
                    Text("请检查后台服务是否支持客户端列表。稍后会自动重试。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityIdentifier("workspace.connectedClients")
    }
}
