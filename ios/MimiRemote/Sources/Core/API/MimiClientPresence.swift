import Foundation
import os

/// 仅供本机展示。每次启动为每台已配对主机单独生成随机值，不复用可恢复的会话名、
/// 推送标识或硬件标识。同一主机切换线路、重连、同时打开多个助手时共享一个值。
enum MimiClientPresence {
    enum Platform: String, Sendable {
        case iphone, ipad, mac
    }

    struct SessionScope: Encodable, Equatable, Sendable {
        let enabled: [String]
        let selection: String
        let revision: Int

        func encoded() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try encoder.encode(self)
        }
    }

    private struct State: Sendable {
        var platform: Platform?
        var instances: [String: UUID] = [:]
        var scopes: [String: SessionScope] = [:]
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// 仅在启动时从主线程读取设备类型，握手过程中不切换执行器。
    @MainActor
    static func configure(_ platform: Platform) {
        state.withLock { $0.platform = platform }
    }

    /// 在网络去抖前同步写入。稍后建立或重连的任意通道都能拾取同一份选择，
    /// 先前发出的请求即使晚到，也带着比新选择更小的版本号。
    static func rememberScope(
        token: String, enabled: [String], selection: String
    ) -> SessionScope? {
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !enabled.isEmpty,
              selection == "all" || enabled.contains(selection) else { return nil }
        let key = connectionCredentialFingerprint(token)
        return state.withLock { state in
            if let current = state.scopes[key], current.enabled == enabled, current.selection == selection {
                return current
            }
            let scope = SessionScope(
                enabled: enabled,
                selection: selection,
                revision: (state.scopes[key]?.revision ?? 0) + 1
            )
            state.scopes[key] = scope
            return scope
        }
    }

    /// 先合并连续切换，再对短暂断网和网关故障有限重试。每次发送前重新核对
    /// 工作台当前主机、连接代次和选择，不向已切换的主机补发旧偏好。
    @MainActor
    static func synchronize(_ scope: SessionScope, currentClient: () -> AgentAPIClient?) async {
        for delay in [200, 600, 1_800] {
            do {
                try await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, let client = currentClient() else { return }
                try await client.sendSessionScope(scope)
                return
            } catch let error as URLError {
                guard [.timedOut, .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet]
                    .contains(error.code) else { return }
            } catch AgentAPIError.server(let status, _) where [500, 502, 503, 504].contains(status) {
                continue
            } catch {
                // 取消、凭据失效或旧服务缺少接口时不阻塞工作台。重连会再次携带选择。
                return
            }
        }
    }

    static func snapshot(token: String) -> (headers: [String: String], scope: SessionScope?)? {
        guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let key = connectionCredentialFingerprint(token)
        return state.withLock { state in
            guard let platform = state.platform else { return nil }
            let id = state.instances[key] ?? UUID()
            state.instances[key] = id
            let headers = [
                "X-Mimi-Client-Instance": id.uuidString.lowercased(),
                "X-Mimi-Client-Platform": platform.rawValue
            ]
            return (headers, state.scopes[key])
        }
    }

    static func apply(to request: inout URLRequest, token: String) {
        guard let url = request.url,
              var endpoint = URLComponents(url: url, resolvingAgainstBaseURL: false),
              endpoint.path == "/api/app-server/ws" || endpoint.path == HarnessTransportPath.stream
        else { return }
        switch endpoint.scheme {
        case "ws": endpoint.scheme = "http"
        case "wss": endpoint.scheme = "https"
        case "http", "https": break
        default: return
        }
        endpoint.path = ""
        endpoint.query = nil
        guard let origin = endpoint.string,
              (try? EndpointTransportPolicy.validatedEndpoint(origin)) != nil else { return }

        guard let client = snapshot(token: token) else { return }
        for (name, value) in client.headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let scope = client.scope, let body = try? scope.encoded() {
            request.setValue(String(decoding: body, as: UTF8.self), forHTTPHeaderField: "X-Mimi-Session-Scope")
        }
    }
}
