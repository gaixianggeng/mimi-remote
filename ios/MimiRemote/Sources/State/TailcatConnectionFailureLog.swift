import Foundation
import Network
#if canImport(CFNetwork)
import CFNetwork
#endif

/// 设备侧的网络环境快照：在 Wi-Fi/蜂窝之外显式记录是否开启了 VPN 或系统代理，
/// 避免小火箭等 PacketTunnel 接管时仅显示「Wi-Fi」导致误判。
struct TailcatNetworkEnvironment: Equatable, Sendable {
    let kind: TailcatConnectionFailure.NetworkKind
    let vpnOrProxyActive: Bool

    static let unknown = TailcatNetworkEnvironment(kind: .unknown, vpnOrProxyActive: false)
}

/// 失败卡片下的三段链路检查项：本机网络 → 中转服务 → 电脑端。
struct ConnectionFailureCheckStep: Equatable, Identifiable, Sendable {
    enum Status: Equatable, Sendable {
        case ok
        case warning
        case failed
        case unknown
    }

    let id: String
    let label: String
    let detail: String
    let status: Status
}

/// 面向用户的连接失败归因结果：一句清晰结论 + 可选的三段链路检查摘要。
struct ConnectionFailureDiagnosis: Equatable, Sendable {
    let summary: String
    let steps: [ConnectionFailureCheckStep]
}

/// 设备侧的连接失败记录，用来和 Mac 的 tailcat-events.log 按时间对照。
/// 只存阶段、错误类别和网络类型：错误原文里可能有 IP、端口和地址串，这里不保留。
struct TailcatConnectionFailure: Codable, Equatable, Identifiable {
    enum Cause: String, Codable, Equatable, Sendable {
        case noNetwork = "no_network"
        case relayUnreachable = "relay_unreachable"
        case peerUnreachable = "peer_unreachable"
        case hostServiceUnavailable = "host_service_unavailable"
        case authentication
        case policy
        case unknown

        init(
            stage: Stage,
            reason: Reason,
            network: NetworkKind,
            error: Error?,
            peerReached: Bool = false
        ) {
            if network == .none {
                self = .noNetwork
                return
            }
            if reason == .authentication {
                self = .authentication
                return
            }
            if reason == .policy {
                self = .policy
                return
            }
            let message = error?.localizedDescription.lowercased() ?? ""
            if message.contains("relay_unreachable") {
                self = .relayUnreachable
                return
            }
            if message.contains("peer_unreachable") {
                self = .peerUnreachable
                return
            }
            if stage == .preflight || stage == .requestProbe {
                if let apiError = error as? AgentAPIError,
                   case let .server(status, _) = apiError,
                   (500...599).contains(status) {
                    self = .hostServiceUnavailable
                    return
                }
                if peerReached && (reason == .timeout || reason == .network) {
                    self = .hostServiceUnavailable
                    return
                }
            }
            if stage == .tunnelStart, reason == .timeout || reason == .network {
                self = .relayUnreachable
                return
            }
            self = .unknown
        }

        var title: String? {
            switch self {
            case .noNetwork:
                return L10n.text("ui.tailcat_failure_cause_no_network")
            case .relayUnreachable:
                return L10n.text("ui.tailcat_failure_cause_relay_unreachable")
            case .peerUnreachable:
                return L10n.text("ui.tailcat_failure_cause_peer_unreachable")
            case .hostServiceUnavailable:
                return L10n.text("ui.tailcat_failure_cause_host_service_unavailable")
            case .authentication:
                return L10n.text("ui.tailcat_failure_reason_authentication")
            case .policy:
                return L10n.text("ui.tailcat_failure_reason_policy")
            case .unknown:
                return nil
            }
        }
    }

    enum Stage: String, Codable {
        case tunnelStart = "tunnel_start"
        case routeProbe = "route_probe"
        case requestProbe = "request_probe"
        case foregroundProbe = "foreground_probe"
        case preflight

        var title: String {
            switch self {
            case .tunnelStart: return L10n.text("ui.tailcat_failure_stage_tunnel_start")
            case .routeProbe: return L10n.text("ui.tailcat_failure_stage_route_probe")
            case .requestProbe: return L10n.text("ui.tailcat_failure_stage_request_probe")
            case .foregroundProbe: return L10n.text("ui.tailcat_failure_stage_foreground_probe")
            case .preflight: return L10n.text("ui.tailcat_failure_stage_preflight")
            }
        }
    }

    enum Reason: String, Codable {
        case network
        case timeout
        case authentication
        case policy
        case unknown

        init(error: Error?) {
            switch ManagedConnectionEventErrorCategory(error: error) {
            case .network: self = .network
            case .timeout: self = .timeout
            case .authentication: self = .authentication
            case .policy: self = .policy
            case .none, .unknown: self = Self.classify(message: error?.localizedDescription)
            }
        }

        /// Tailcat 的错误从 Go 桥接过来，不是 URLError，只能按文本归类。
        private static func classify(message: String?) -> Reason {
            let message = message?.lowercased() ?? ""
            if ["timeout", "timed out", "deadline exceeded"].contains(where: message.contains) {
                return .timeout
            }
            if ["no route to host", "network is", "connection refused", "connection reset", "unreachable"]
                .contains(where: message.contains) {
                return .network
            }
            return .unknown
        }

        var title: String {
            switch self {
            case .network: return L10n.text("ui.tailcat_failure_reason_network")
            case .timeout: return L10n.text("ui.tailcat_failure_reason_timeout")
            case .authentication: return L10n.text("ui.tailcat_failure_reason_authentication")
            case .policy: return L10n.text("ui.tailcat_failure_reason_policy")
            case .unknown: return L10n.text("ui.tailcat_failure_reason_unknown")
            }
        }
    }

    enum NetworkKind: String, Codable {
        case wifi
        case cellular
        case wired
        case other
        case none
        case unknown

        init(path: NWPath) {
            guard path.status == .satisfied else {
                self = .none
                return
            }
            if path.usesInterfaceType(.wifi) {
                self = .wifi
            } else if path.usesInterfaceType(.cellular) {
                self = .cellular
            } else if path.usesInterfaceType(.wiredEthernet) {
                self = .wired
            } else {
                self = .other
            }
        }

        var title: String {
            switch self {
            case .wifi: return L10n.text("ui.tailcat_failure_network_wifi")
            case .cellular: return L10n.text("ui.tailcat_failure_network_cellular")
            case .wired: return L10n.text("ui.tailcat_failure_network_wired")
            case .other: return L10n.text("ui.tailcat_failure_network_other")
            case .none: return L10n.text("ui.tailcat_failure_network_none")
            case .unknown: return L10n.text("ui.tailcat_failure_network_unknown")
            }
        }
    }

    let id: UUID
    let occurredAt: Date
    let stage: Stage
    let reason: Reason
    let network: NetworkKind
    let cause: Cause?
    let vpnOrProxyActive: Bool?

    init(
        id: UUID,
        occurredAt: Date,
        stage: Stage,
        reason: Reason,
        network: NetworkKind,
        cause: Cause? = nil,
        vpnOrProxyActive: Bool? = nil
    ) {
        self.id = id
        self.occurredAt = occurredAt
        self.stage = stage
        self.reason = reason
        self.network = network
        self.cause = cause
        self.vpnOrProxyActive = vpnOrProxyActive
    }

    var resolvedCause: Cause {
        if let cause { return cause }
        if network == .none { return .noNetwork }
        if reason == .authentication { return .authentication }
        if reason == .policy { return .policy }
        return .unknown
    }

    /// 复制给排查者的固定格式：英文枚举值不随语言变化，时间带时区，能直接与 Mac 日志比较。
    var redactedLine: String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        var line = "\(formatter.string(from: occurredAt)) failure stage=\(stage.rawValue) "
            + "reason=\(reason.rawValue) network=\(network.rawValue)"
        if let cause, cause != .unknown {
            line += " cause=\(cause.rawValue)"
        }
        if let vpnOrProxyActive, vpnOrProxyActive {
            line += " vpn_proxy=true"
        }
        return line
    }

    /// 任务取消是 App 自己放弃，不是连接失败。
    static func shouldRecord(_ error: Error?) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError, urlError.code == .cancelled { return false }
        return true
    }
}

enum TailcatConnectionFailureLog {
    static let defaultsKey = "agentd.tailcatExperiment.connectionFailures.v1"
    static let capacity = 20

    static func load(defaults: UserDefaults) -> [TailcatConnectionFailure] {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([TailcatConnectionFailure].self, from: data)
        else { return [] }
        return Array(decoded.prefix(capacity))
    }

    static func save(_ failures: [TailcatConnectionFailure], defaults: UserDefaults) {
        if let encoded = try? JSONEncoder().encode(failures) {
            defaults.set(encoded, forKey: defaultsKey)
        }
    }
}

/// 常驻监听一份网络路径。记录失败时才读取，不触发任何 UI 更新。
final class TailcatNetworkKindReader: @unchecked Sendable {
    static let shared = TailcatNetworkKindReader()

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var kind = TailcatConnectionFailure.NetworkKind.unknown
    private var pathUsesOtherInterface = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let kind = TailcatConnectionFailure.NetworkKind(path: path)
            // iOS 上个人 VPN / PacketTunnel（如 Shadowrocket、Tailscale）活跃时，
            // NWPath 会同时包含 .other 隧道接口。
            let usesOther = path.status == .satisfied && path.usesInterfaceType(.other)
            self.lock.withLock {
                self.kind = kind
                self.pathUsesOtherInterface = usesOther
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.gaixianggeng.mimi.tailcat-network-kind"))
    }

    var current: TailcatConnectionFailure.NetworkKind {
        lock.withLock { kind }
    }

    var currentEnvironment: TailcatNetworkEnvironment {
        let (kind, usesOther) = lock.withLock { (self.kind, self.pathUsesOtherInterface) }
        guard kind != .none else {
            return TailcatNetworkEnvironment(kind: .none, vpnOrProxyActive: false)
        }
        return TailcatNetworkEnvironment(
            kind: kind,
            vpnOrProxyActive: usesOther || Self.hasActiveSystemProxyOrTunnel()
        )
    }

    static func hasActiveSystemProxyOrTunnel(
        settings: [String: Any]? = currentSystemProxySettings()
    ) -> Bool {
        guard let settings else { return false }
        for flagKey in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable"] {
            if let value = settings[flagKey] as? NSNumber, value.intValue != 0 {
                return true
            }
        }
        if let scoped = settings["__SCOPED__"] as? [String: Any] {
            let tunnelPrefixes = ["utun", "ipsec", "ppp", "tap", "tun"]
            for interfaceName in scoped.keys {
                let lowercased = interfaceName.lowercased()
                if tunnelPrefixes.contains(where: { lowercased.hasPrefix($0) }) {
                    return true
                }
            }
        }
        return false
    }

    private static func currentSystemProxySettings() -> [String: Any]? {
#if canImport(CFNetwork)
        return CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]
#else
        return nil
#endif
    }
}
