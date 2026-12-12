import Foundation

/// 客户端的显示偏好不能改变后台服务的助手配置。
struct ClientSessionScope: Decodable, Equatable, Sendable {
    let enabled: [String]
    let selection: String
}

/// 概览、筛选栏、会话读取和分页使用同一套范围。选择变更仅调整显示，不重新拉取四路会话。
struct SessionScope: Equatable, Sendable {
    let available: [SessionRuntime]
    let preferred: SessionRuntime?
    let sourceCount: Int
    let hostEnabled: [SessionRuntime]

    init(host: [SessionRuntime], clients: [ClientSessionScope]) {
        hostEnabled = host
        let scopes = clients.filter { !$0.enabled.isEmpty }
        sourceCount = scopes.count
        let union = Set(scopes.flatMap(\.enabled))
        available = scopes.isEmpty ? host : host.filter { union.contains($0.rawValue) }

        let selections = Set(scopes.map(\.selection))
        if selections.count == 1, let raw = selections.first, let choice = SessionRuntime(rawValue: raw),
           available.contains(choice), scopes.allSatisfy({ $0.enabled.contains(raw) }) {
            preferred = choice
        } else {
            preferred = nil
        }
    }

    var emptyMessage: String {
        hostEnabled.isEmpty
            ? "这台 Mac 的助手都已关闭。请在「助手」中启用至少一个。"
            : "App 勾选的助手在这台 Mac 上尚未启用。请检查两端的助手设置。"
    }
}

extension HostStore {
    var sessionScope: SessionScope {
        SessionScope(host: SessionRuntime.enabled(for: self), clients: workspace.presence.sessionScopes)
    }
}
