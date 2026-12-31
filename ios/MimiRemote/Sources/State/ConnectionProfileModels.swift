import Foundation

/// 服务端运行平台的稳定客户端分类。
///
/// agentd 返回 Go 的 `runtime.GOOS`；这里先归一化再持久化，避免 UI 直接依赖服务端字符串，
/// 同时让旧服务端、未来新平台和异常值都安全退回通用电脑图标。
enum HostPlatform: String, Codable, Equatable {
    case apple
    case windows
    case linux
    case unknown

    init(serverValue: String?) {
        let normalized = serverValue?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch normalized {
        case "apple", "darwin", "mac", "macos", "osx":
            self = .apple
        case "windows", "win32", "win64":
            self = .windows
        case "linux":
            self = .linux
        default:
            self = .unknown
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(serverValue: try container.decode(String.self))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    var displayName: String? {
        switch self {
        case .apple:
            return "macOS"
        case .windows:
            return "Windows"
        case .linux:
            return "Linux"
        case .unknown:
            return nil
        }
    }

    var iconKind: HostPlatformIconKind {
        switch self {
        case .apple:
            return .apple
        case .windows:
            return .windows11
        case .linux:
            return .linuxTux
        case .unknown:
            return .genericComputer
        }
    }

    /// 二维码过期后去哪里刷新：Mac 在菜单栏，Windows 在任务栏通知区域，Linux 走托盘或 `agentd pair`。
    /// 平台未知（首次连接、添加新电脑、旧版 agentd 未上报）时用同时覆盖各平台的说法，不能默认是 Mac（#673）。
    var pairingQRCodeExpiredGuidance: String {
        switch self {
        case .apple:
            return L10n.text("ui.the_pairing_qr_code_has_expired_please_re")
        case .windows:
            return L10n.text("ui.pairing_qr_expired_refresh_windows")
        case .linux:
            return L10n.text("ui.pairing_qr_expired_refresh_linux")
        case .unknown:
            return L10n.text("ui.pairing_qr_expired_refresh_generic")
        }
    }

    static func isPairingQRCodeExpiredGuidance(_ message: String) -> Bool {
        [HostPlatform.apple, .windows, .linux, .unknown].contains { $0.pairingQRCodeExpiredGuidance == message }
    }
}

enum HostPlatformIconKind: Equatable {
    case apple
    case windows11
    case linuxTux
    case genericComputer
}

enum ConnectionProfileRoute: String, Codable, Equatable {
    case managedTailcat
    case customTailcat
    case tailscale
    case lan
    case https

    var usesTailcat: Bool {
        self == .managedTailcat || self == .customTailcat
    }

    var isManaged: Bool { self == .managedTailcat }

    var title: String {
        switch self {
        case .managedTailcat:
            return L10n.text("ui.managed_subscription_title")
        case .customTailcat:
            return L10n.text("ui.custom_tailcat")
        case .tailscale:
            return "Tailscale"
        case .lan:
            return L10n.text("ui.local_network")
        case .https:
            return "HTTPS"
        }
    }

    /// 旧版本只区分 configured/tailcat。升级时把旧 Tailcat 明确归入免费自建线路，
    /// configured 则根据已经保存的地址保守分类，避免把现有用户静默转成付费托管。
    static func persistedValue(
        _ rawValue: String?,
        endpoint: String,
        tailscaleDNSName: String?
    ) -> ConnectionProfileRoute {
        switch rawValue {
        case managedTailcat.rawValue:
            return .managedTailcat
        case customTailcat.rawValue, "tailcat":
            return .customTailcat
        case tailscale.rawValue:
            return .tailscale
        case lan.rawValue:
            return .lan
        case https.rawValue:
            return .https
        case "configured", nil:
            return configuredValue(endpoint: endpoint, tailscaleDNSName: tailscaleDNSName)
        default:
            return configuredValue(endpoint: endpoint, tailscaleDNSName: tailscaleDNSName)
        }
    }

    static func configuredValue(
        endpoint: String,
        tailscaleDNSName: String? = nil
    ) -> ConnectionProfileRoute {
        if ConnectionProfile.isTailscaleIPEndpoint(endpoint) ||
            ConnectionProfile.normalizedTailscaleDNSName(URLComponents(string: endpoint)?.host) != nil ||
            tailscaleDNSName != nil {
            return .tailscale
        }
        if URLComponents(string: endpoint)?.scheme?.lowercased() == "https" {
            return .https
        }
        return .lan
    }

    /// 从用户输入的地址或配对链接中的 endpoint 识别连接类型；地址无效或为空时返回 nil，
    /// 避免把空输入、格式错误的链接误归类为局域网。
    static func fromEndpoint(
        _ rawEndpoint: String?,
        tailscaleDNSName: String? = nil
    ) -> ConnectionProfileRoute? {
        guard let rawEndpoint else { return nil }
        let trimmed = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let validated = try? EndpointTransportPolicy.validatedEndpoint(trimmed) else {
            return nil
        }
        return configuredValue(
            endpoint: validated,
            tailscaleDNSName: ConnectionProfile.normalizedTailscaleDNSName(tailscaleDNSName)
        )
    }

    /// 从配对二维码或连接转移链接识别目标连接类型。
    static func fromPairingURL(_ url: URL) -> ConnectionProfileRoute? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "mimiremote" || scheme == "mimi" else {
            return nil
        }
        let items = components.queryItems ?? []
        let transport = items.first(where: { $0.name == "transport" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if transport == "tailcat" {
            if RelayServiceChoice.fromPairingURL(url) == .mimi {
                return .managedTailcat
            }
            let hasManagedID = !(items.first(where: { $0.name == "managed_mac_installation_id" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let hasManagedKey = !(items.first(where: { $0.name == "managed_mac_tailcat_public_key" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return (hasManagedID && hasManagedKey) ? .managedTailcat : .customTailcat
        }
        let endpoint = items.first(where: { $0.name == "endpoint" })?.value
        let tailscaleDNSName = items.first(where: { $0.name == "tailscale_dns_name" })?.value
        return fromEndpoint(endpoint, tailscaleDNSName: tailscaleDNSName)
    }

    static func fromPairingInput(_ rawValue: String) -> ConnectionProfileRoute? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
            return nil
        }
        return fromPairingURL(url)
    }

    // 只保留给旧测试和调用点的源码兼容别名；新版持久化永远写入明确类型。
    static var configured: ConnectionProfileRoute { .tailscale }
    static var tailcat: ConnectionProfileRoute { .customTailcat }
}

/// 一台已保存电脑的本地连接档案。
///
/// `id` 是客户端数据隔离命名空间；`installationID` 是 agentd 返回的稳定安装身份；
/// `endpoint` 只是可变路由，不能作为跨电脑数据主键。
struct ConnectionProfile: Codable, Identifiable, Equatable {
    let id: String
    var displayName: String
    var endpoint: String
    var tailscaleDNSName: String?
    var tailscaleDeviceName: String?
    /// 宿主设备名（macOS 优先系统「电脑名称」，否则主机名）。
    ///
    /// 与路由无关：Tailcat 与局域网宿主没有 Tailscale 名称，它是这些档案默认显示名的唯一来源。
    /// 它只是展示元数据，不参与身份、路由或凭据判断。
    var hostDeviceName: String?
    var isDisplayNameCustomized: Bool
    var lastSuccessfulAt: Date?
    var installationID: String?
    var hostPlatform: HostPlatform
    var connectionRoute: ConnectionProfileRoute
    var revision: UInt64

    enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case endpoint
        case tailscaleDNSName
        case tailscaleDeviceName
        case hostDeviceName
        case isDisplayNameCustomized
        case lastSuccessfulAt
        case installationID
        case hostPlatform
        case connectionRoute
        case revision
    }

    init(
        id: String,
        displayName: String,
        endpoint: String,
        tailscaleDNSName: String? = nil,
        tailscaleDeviceName: String? = nil,
        hostDeviceName: String? = nil,
        isDisplayNameCustomized: Bool? = nil,
        lastSuccessfulAt: Date?,
        installationID: String? = nil,
        hostPlatform: HostPlatform = .unknown,
        connectionRoute: ConnectionProfileRoute? = nil,
        revision: UInt64 = 0
    ) {
        self.id = id
        let acceptsTailscaleMetadata = Self.isTailscaleIPEndpoint(endpoint)
        let normalizedDNSName = acceptsTailscaleMetadata
            ? Self.normalizedTailscaleDNSName(tailscaleDNSName)
            : nil
        let normalizedDeviceName = acceptsTailscaleMetadata
            ? Self.normalizedTailscaleDeviceName(
                tailscaleDeviceName,
                dnsName: normalizedDNSName
            )
            : nil
        let resolvedRoute = connectionRoute ?? ConnectionProfileRoute.configuredValue(
            endpoint: endpoint,
            tailscaleDNSName: normalizedDNSName
        )
        let normalizedHostDeviceName = Self.acceptsHostDeviceName(endpoint: endpoint, route: resolvedRoute)
            ? Self.normalizedHostDeviceName(hostDeviceName) : nil
        let trimmedDisplayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let inferredCustomization = !trimmedDisplayName.isEmpty &&
            trimmedDisplayName != Self.fallbackDisplayName(endpoint: endpoint)
        self.isDisplayNameCustomized = isDisplayNameCustomized ?? inferredCustomization
        self.displayName = self.isDisplayNameCustomized
            ? trimmedDisplayName
            : (normalizedHostDeviceName
                ?? normalizedDeviceName
                ?? Self.fallbackDisplayName(endpoint: endpoint))
        self.endpoint = endpoint
        self.tailscaleDNSName = normalizedDNSName
        self.tailscaleDeviceName = normalizedDeviceName
        self.hostDeviceName = normalizedHostDeviceName
        self.lastSuccessfulAt = lastSuccessfulAt
        self.installationID = installationID
        self.hostPlatform = hostPlatform
        self.connectionRoute = resolvedRoute
        self.revision = revision
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        let decodedDisplayName = try container.decode(String.self, forKey: .displayName)
        endpoint = try container.decode(String.self, forKey: .endpoint)
        // LAN 档案即使从新版 agentd 的 /api/version 看到名称，也不启用 Tailscale
        // 路由；只有保留了 Tailscale IP 回退地址的档案才接受 MagicDNS 元数据。
        tailscaleDNSName = Self.isTailscaleIPEndpoint(endpoint)
            ? Self.normalizedTailscaleDNSName(
                try container.decodeIfPresent(String.self, forKey: .tailscaleDNSName)
            )
            : nil
        tailscaleDeviceName = Self.isTailscaleIPEndpoint(endpoint)
            ? Self.normalizedTailscaleDeviceName(
                try container.decodeIfPresent(String.self, forKey: .tailscaleDeviceName),
                dnsName: tailscaleDNSName
            )
            : nil
        connectionRoute = ConnectionProfileRoute.persistedValue(
            try container.decodeIfPresent(String.self, forKey: .connectionRoute),
            endpoint: endpoint,
            tailscaleDNSName: tailscaleDNSName
        )
        // 旧档案没有设备名字段；旧版本留下的本机 loopback 名称也不能在重载时复活。
        hostDeviceName = Self.acceptsHostDeviceName(endpoint: endpoint, route: connectionRoute)
            ? Self.normalizedHostDeviceName(try container.decodeIfPresent(String.self, forKey: .hostDeviceName))
            : nil
        let trimmedDisplayName = decodedDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        isDisplayNameCustomized = try container.decodeIfPresent(
            Bool.self,
            forKey: .isDisplayNameCustomized
        ) ?? (
            !trimmedDisplayName.isEmpty &&
                trimmedDisplayName != Self.fallbackDisplayName(endpoint: endpoint)
        )
        displayName = isDisplayNameCustomized
            ? trimmedDisplayName
            : (hostDeviceName
                ?? tailscaleDeviceName
                ?? Self.fallbackDisplayName(endpoint: endpoint))
        lastSuccessfulAt = try container.decodeIfPresent(Date.self, forKey: .lastSuccessfulAt)
        installationID = try container.decodeIfPresent(String.self, forKey: .installationID)
        hostPlatform = try container.decodeIfPresent(HostPlatform.self, forKey: .hostPlatform) ?? .unknown
        revision = try container.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
    }

    /// DNS 路由优先，扫码得到的 IP Endpoint 永远保留为回退地址。
    /// 两者都只是路由候选，不能参与 Profile 身份或数据分区。
    var connectionCandidates: [String] {
        Self.connectionCandidates(endpoint: endpoint, tailscaleDNSName: tailscaleDNSName)
    }

    static func connectionCandidates(endpoint: String, tailscaleDNSName: String?) -> [String] {
        var values: [String] = []
        if let tailscaleDNSName,
           let preferred = Self.endpoint(endpoint, replacingHostWith: tailscaleDNSName) {
            values.append(preferred)
        }
        values.append(endpoint)
        var seen = Set<String>()
        return values.filter {
            seen.insert(AgentAPIClient.normalizedEndpoint($0)).inserted
        }
    }

    var preferredEndpoint: String {
        connectionCandidates.first ?? endpoint
    }

    /// Tailcat 档案使用各自保存的代理地址。直连档案按实际候选分类，兼容旧版误标的档案。
    var routeForHostSwitch: ConnectionProfileRoute {
        connectionRoute.usesTailcat ? connectionRoute : .configuredValue(endpoint: preferredEndpoint)
    }

    static func endpoint(_ fallbackEndpoint: String, replacingHostWith dnsName: String?) -> String? {
        guard let dnsName = normalizedTailscaleDNSName(dnsName),
              var components = URLComponents(string: fallbackEndpoint) else {
            return nil
        }
        components.host = dnsName
        guard let candidate = components.url?.absoluteString else {
            return nil
        }
        return try? EndpointTransportPolicy.validatedEndpoint(candidate)
    }

    static func normalizedTailscaleDNSName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        guard value.count <= 253, value.hasSuffix(".ts.net") else {
            return nil
        }
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 3, labels.allSatisfy({ label in
            guard !label.isEmpty, label.count <= 63,
                  label.first != "-", label.last != "-" else {
                return false
            }
            return label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }) else {
            return nil
        }
        return value
    }

    static func normalizedTailscaleDeviceName(_ raw: String?, dnsName: String?) -> String? {
        let derived = dnsName?.split(separator: ".", maxSplits: 1).first.map(String.init)
        let value = raw?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value, !value.isEmpty, value.count <= 63,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return derived
        }
        return value
    }

    /// 宿主设备名只做长度与控制字符校验：它来自宿主系统设置，不参与路由推导，
    /// 因此不像 MagicDNS 名称那样需要后缀与字符集约束。
    static func normalizedHostDeviceName(_ raw: String?) -> String? {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value, !value.isEmpty, value.count <= 63,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            return nil
        }
        return value
    }

    static func isTailscaleIPEndpoint(_ endpoint: String) -> Bool {
        guard let host = URLComponents(string: endpoint)?.host?
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        else {
            return false
        }
        if host.hasPrefix("fd7a:115c:a1e0:") {
            return true
        }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
            .compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ 0...255 ~= $0 }) else {
            return false
        }
        return octets[0] == 100 && 64...127 ~= octets[1]
    }

    static func fallbackDisplayName(endpoint: String) -> String {
        guard let host = URLComponents(string: endpoint)?.host,
              !host.isEmpty else {
            return L10n.text("ui.my_mac")
        }
        if host == "127.0.0.1" || host == "::1" || host == "localhost" {
            return L10n.text("ui.this_mac")
        }
        return host
    }

    static func acceptsHostDeviceName(endpoint: String, route: ConnectionProfileRoute) -> Bool {
        route.usesTailcat || !HostConnectionEndpointPolicy.isLoopbackEndpoint(endpoint)
    }

    /// 合并本次验证与已存档案的 Tailscale 元数据；本次结果优先，缺失时保留旧值。
    static func resolvedTailscaleMetadata(
        prepared: PreparedConnectionSettings,
        existing: ConnectionProfile
    ) -> (dnsName: String?, deviceName: String?) {
        let dnsName = prepared.tailscaleDNSName ?? existing.tailscaleDNSName
        let deviceName = normalizedTailscaleDeviceName(
            prepared.tailscaleDeviceName ?? existing.tailscaleDeviceName,
            dnsName: dnsName
        )
        return (dnsName, deviceName)
    }

    /// 未自定义名字时的自动显示名：宿主设备名优先，其次 Tailscale 设备名，最后退回地址。
    ///
    /// 用户填写的名字（且不是地址占位）与已经自定义过的档案始终优先，不被自动刷新覆盖。
    static func resolvedDisplay(
        existing: ConnectionProfile?,
        requested: String?,
        endpoint: String,
        hostDeviceName: String?,
        tailscaleDeviceName: String?
    ) -> (name: String, customized: Bool) {
        if let existing, existing.isDisplayNameCustomized {
            return (existing.displayName, true)
        }
        let fallback = fallbackDisplayName(endpoint: endpoint)
        let normalizedRequested = requested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !normalizedRequested.isEmpty, normalizedRequested != fallback {
            return (normalizedRequested, true)
        }
        let automaticName = normalizedHostDeviceName(hostDeviceName)
            ?? tailscaleDeviceName
            ?? fallback
        return (automaticName, false)
    }
}

/// 只按存盘顺序和切换菜单使用的连接方式编号。编号不写进档案，也不能作为改名初值。
struct ConnectionProfileDisplayNames {
    private var names: [String: String] = [:]
    private var qualifiers: [String: String] = [:]
    private var methods: [String: HostSwitchConnectionMethod] = [:]
    private var reserved = Set<String>()

    init(_ profiles: [ConnectionProfile]) {
        let groups = Dictionary(grouping: profiles, by: \.displayName)
        for (name, group) in groups {
            var counts: [HostSwitchConnectionMethod: Int] = [:]
            for profile in group {
                guard group.count > 1 else {
                    names[profile.id] = name
                    continue
                }
                let method = HostSwitchConnectionMethod.forHostSwitch(profile: profile)
                var ordinal = counts[method, default: 0] + 1
                // 同一路线先保留所有原名，即使带编号的名字排在后面。
                while ordinal > 1, let reserved = groups["\(name) (\(ordinal))"],
                      reserved.contains(where: { HostSwitchConnectionMethod.forHostSwitch(profile: $0) == method }) {
                    ordinal += 1
                }
                counts[method] = ordinal
                names[profile.id] = ordinal == 1 ? name : "\(name) (\(ordinal))"
                methods[profile.id] = method
            }
        }

        // 不同线路分别编号后，自动编号仍可能和另一条线路的原名重合。
        var ambiguousNames = Set<String>()
        for name in names.values where !reserved.insert(name).inserted {
            ambiguousNames.insert(name)
        }
        // 拼接线路后也可能撞上用户自己取的完整名字。保留所有现有名称，只给生成的提示补号。
        for profile in profiles {
            guard let name = names[profile.id], ambiguousNames.contains(name) else { continue }
            let method = methods[profile.id] ?? HostSwitchConnectionMethod.forHostSwitch(profile: profile)
            methods[profile.id] = method
            let qualifier = availableQualifier(method.displayTitle, after: name)
            reserved.insert("\(name) · \(qualifier)")
            qualifiers[profile.id] = qualifier
        }
    }

    private func availableQualifier(_ route: String, after name: String) -> String {
        var qualifier = route
        var ordinal = 2
        while reserved.contains("\(name) · \(qualifier)") {
            qualifier = "\(route) (\(ordinal))"
            ordinal += 1
        }
        return qualifier
    }

    /// 没有独立线路标签的提示和确认框，只有在最终显示名相同时才需要补上线路。
    func standaloneName(for id: String?) -> String? {
        guard let id, let name = names[id] else { return nil }
        guard let qualifier = qualifiers[id] else { return name }
        return "\(name) · \(qualifier)"
    }

    /// 同行已展示存档线路时用短名。实际线路不同时才需要额外读出存档线路和编号。
    func spokenNameIfAmbiguous(for id: String, alongside method: HostSwitchConnectionMethod) -> String? {
        guard methods[id] != method, let name = names[id], let qualifier = qualifiers[id] else { return nil }
        return L10n.format("ui.host_switch_a11y_name_and_route", name, qualifier)
    }

    subscript(id: String?) -> String? { id.flatMap { names[$0] } }

    func methodTitle(for id: String) -> String? {
        qualifiers[id] ?? methods[id]?.displayTitle
    }

    /// “之前”一行既要保留临时回退所用的线路，也不能在拼接后变成另一台电脑的完整名称。
    func previousMethodTitle(for id: String, name: String, method: HostSwitchConnectionMethod) -> String {
        if methods[id] == method, let qualifier = qualifiers[id] { return qualifier }
        let route = method.displayTitle
        if qualifiers[id] == nil, !reserved.contains("\(name) · \(route)") { return route }
        let via = method == .unknown ? route : L10n.format("ui.host_switch_effective_method", route)
        return availableQualifier(via, after: name)
    }
}

struct ConnectionProfileSettingsItem: Identifiable, Equatable {
    let profile: ConnectionProfile
    let isCurrent: Bool
    let displayName: String
    let standaloneName: String
    let methodTitle: String?

    var id: String { profile.id }
    var canSwitch: Bool { !isCurrent }
    var canDelete: Bool { !isCurrent }
}

struct ConnectionProfileSettingsModel: Equatable {
    let current: ConnectionProfileSettingsItem?
    let others: [ConnectionProfileSettingsItem]
    let savedCount: Int

    init(profiles: [ConnectionProfile], activeProfileID: String?) {
        let names = ConnectionProfileDisplayNames(profiles)
        let items = profiles
            .sorted { lhs, rhs in
                let lhsDate = lhs.lastSuccessfulAt ?? .distantPast
                let rhsDate = rhs.lastSuccessfulAt ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
            .map { profile in
                ConnectionProfileSettingsItem(
                    profile: profile,
                    isCurrent: profile.id == activeProfileID,
                    displayName: names[profile.id] ?? profile.displayName,
                    standaloneName: names.standaloneName(for: profile.id) ?? profile.displayName,
                    methodTitle: names.methodTitle(for: profile.id)
                )
            }
        current = items.first(where: \.isCurrent)
        others = items.filter { !$0.isCurrent }
        // 设置概览展示所有已保存设备；当前仍只有一个激活连接。
        savedCount = items.count
    }
}

/// 在自己的另一台设备上复用电脑连接时使用的短期导入链接。
///
/// 格式沿用宿主端已经提供的 `mimiremote://` 协议；区别仅在于已保存档案
/// 持有长期访问码，因此使用 `connect` 路由并通过 `expires_at` 限制 App 的导入窗口。
struct ConnectionTransferLink: Equatable {
    static let validityInterval: TimeInterval = 10 * 60

    let url: URL
    let expiresAt: Date

    init(
        endpoint: String,
        token: String,
        issuedAt: Date = Date(),
        validityInterval: TimeInterval = Self.validityInterval
    ) throws {
        let normalizedEndpoint = try EndpointTransportPolicy.validatedEndpoint(endpoint)
        let normalizedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedToken.isEmpty else {
            throw ConnectionProfileError.missingToken
        }

        let expiresAt = issuedAt.addingTimeInterval(validityInterval)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        var components = URLComponents()
        components.scheme = "mimiremote"
        components.host = "connect"
        // 与 agentd 的 url.Values.Encode 输出保持相同字段和稳定顺序，方便跨端排查。
        components.queryItems = [
            URLQueryItem(name: "endpoint", value: normalizedEndpoint),
            URLQueryItem(name: "expires_at", value: formatter.string(from: expiresAt)),
            URLQueryItem(name: "issued_at", value: formatter.string(from: issuedAt)),
            URLQueryItem(name: "token", value: normalizedToken)
        ]
        guard let url = components.url else {
            throw PairingLinkError.unsupportedURL
        }

        self.url = url
        self.expiresAt = expiresAt
    }
}

/// 删除连接凭据前展示的纯值确认模型。
/// 这里只保存目标和文案，不持有删除闭包，确保第一次点击按钮只会进入确认态。
struct ConnectionCredentialRemovalConfirmation: Identifiable, Equatable {
    enum Target: Equatable {
        case current(profileID: String?)
        case savedProfile(profileID: String)
    }

    let target: Target
    let displayName: String?

    static func forgettingCurrent(_ profile: ConnectionProfile?, displayName: String? = nil) -> Self {
        Self(
            target: .current(profileID: profile?.id),
            displayName: displayName ?? profile?.displayName
        )
    }

    static func deletingSavedProfile(_ profile: ConnectionProfile, displayName: String? = nil) -> Self {
        Self(
            target: .savedProfile(profileID: profile.id),
            displayName: displayName ?? profile.displayName
        )
    }

    var id: String {
        switch target {
        case .current(let profileID):
            return "forget-current:\(profileID ?? "legacy")"
        case .savedProfile(let profileID):
            return "delete-profile:\(profileID)"
        }
    }

    var title: String {
        switch target {
        case .current:
            return L10n.text("ui.forgot_your_current_mac")
        case .savedProfile:
            return L10n.format("ui.delete_value_c193903e", displayName ?? L10n.text("ui.this_mac"))
        }
    }

    var message: String {
        switch target {
        case .current:
            let targetName = displayName.map { "“\($0)”" } ?? L10n.text("ui.current_mac")
            return L10n.format("ui.this_will_delete_value_s_access_code_from", targetName)
        case .savedProfile:
            let targetName = displayName ?? L10n.text("ui.this_mac")
            return L10n.format("ui.this_will_delete_value_s_connection_profile_and", targetName)
        }
    }

    var confirmButtonTitle: String {
        switch target {
        case .current:
            return L10n.text("ui.forget_this_mac")
        case .savedProfile:
            return L10n.text("ui.delete_connection_file")
        }
    }
}

enum ConnectionProfileError: LocalizedError, Equatable {
    case notFound
    case missingToken
    case installationIdentityRequired
    case installationIdentityMismatch(profileName: String)
    case duplicateInstallation(profileName: String)
    case preparedContextExpired
    case preparedContextConsumed
    case preparedContextMismatch
    case cannotDeleteCurrent
    case operationInProgress
    case invalidDisplayName
    case displayNameTooLong(maximum: Int)

    var errorDescription: String? {
        switch self {
        case .notFound:
            return L10n.text("ui.the_connection_file_cannot_be_found_for_this")
        case .missingToken:
            return L10n.text("ui.the_access_code_for_this_mac_does_not")
        case .installationIdentityRequired:
            return L10n.text("ui.agentd_version_too_old_for_multi_mac")
        case .installationIdentityMismatch(let profileName):
            return L10n.format("ui.mac_installation_identity_mismatch", profileName)
        case .duplicateInstallation(let profileName):
            return L10n.format("ui.mac_already_saved_as_value", profileName)
        case .preparedContextExpired:
            return L10n.text("ui.prepared_connection_expired")
        case .preparedContextConsumed:
            return L10n.text("ui.prepared_connection_consumed")
        case .preparedContextMismatch:
            return L10n.text("ui.prepared_connection_mismatch")
        case .cannotDeleteCurrent:
            return L10n.text("ui.please_switch_to_another_mac_before_deleting_this")
        case .operationInProgress:
            return L10n.text("ui.another_mac_connection_operation_is_still_in_progress")
        case .invalidDisplayName:
            return L10n.text("ui.mac_name_cannot_be_empty")
        case .displayNameTooLong(let maximum):
            return L10n.format("ui.mac_name_can_be_up_to_value_characters", maximum)
        }
    }

    static func isUserFacingMessage(_ message: String) -> Bool {
        let fixedMessages = [
            Self.notFound,
            .missingToken,
            .installationIdentityRequired,
            .preparedContextExpired,
            .preparedContextConsumed,
            .preparedContextMismatch,
            .cannotDeleteCurrent,
            .operationInProgress,
            .invalidDisplayName,
        ].compactMap(\.errorDescription)
        if fixedMessages.contains(message) {
            return true
        }
        let sentinel = "\u{0000}"
        let templates = [
            L10n.format("ui.mac_installation_identity_mismatch", sentinel),
            L10n.format("ui.mac_already_saved_as_value", sentinel),
            L10n.format("ui.mac_name_can_be_up_to_value_characters", sentinel),
        ]
        return templates.contains { template in
            let parts = template.components(separatedBy: sentinel)
            guard parts.count == 2 else { return false }
            return message.hasPrefix(parts[0]) && message.hasSuffix(parts[1]) &&
                message.count > parts[0].count + parts[1].count
        }
    }
}

enum PreparedConnectionProfileTarget: Equatable {
    case currentOrNew(displayName: String?)
    case newProfile(id: String, displayName: String)
    case existingProfile(id: String)
}

enum PreparedConnectionRoute: Equatable {
    case tailscale
    case lan
    case https
    case customTailcat(address: String)
    case managedTailcat(address: String)

    var profileRoute: ConnectionProfileRoute {
        switch self {
        case .tailscale: return .tailscale
        case .lan: return .lan
        case .https: return .https
        case .customTailcat: return .customTailcat
        case .managedTailcat: return .managedTailcat
        }
    }

    var usesTailcat: Bool { profileRoute.usesTailcat }

    var tailcatAddress: String? {
        switch self {
        case .customTailcat(let address), .managedTailcat(let address):
            return address
        case .tailscale, .lan, .https:
            return nil
        }
    }

    static func configured(
        endpoint: String,
        tailscaleDNSName: String? = nil
    ) -> PreparedConnectionRoute {
        switch ConnectionProfileRoute.configuredValue(
            endpoint: endpoint,
            tailscaleDNSName: tailscaleDNSName
        ) {
        case .tailscale:
            return .tailscale
        case .lan:
            return .lan
        case .https:
            return .https
        case .managedTailcat, .customTailcat:
            return .lan
        }
    }

    static func tailcat(address: String) -> PreparedConnectionRoute {
        .customTailcat(address: address)
    }
}

/// 已完成目标电脑验证、等待事务提交的值对象。
struct PreparedConnectionSettings: Equatable {
    /// 扫码或手动配置的可恢复地址；配对时通常是 Tailscale IP。
    let endpoint: String
    /// 本次已完成 REST/WebSocket 验证的真实路由，提交后供所有请求复用。
    let activeEndpoint: String
    let route: PreparedConnectionRoute
    let token: String
    let profileTarget: PreparedConnectionProfileTarget
    let validatedAt: Date
    let installationID: String?
    let tailscaleDNSName: String?
    let tailscaleDeviceName: String?
    /// 宿主设备名。与 Tailscale 元数据不同，它不按路由过滤：Tailcat 与局域网宿主
    /// 也必须能把它写进档案，作为未自定义名字时的默认显示名。
    let hostDeviceName: String?
    let hostPlatform: HostPlatform
    let hostContext: PreparedHostContext?
    let capabilityNegotiation: HostCapabilityNegotiation

    init(
        endpoint: String,
        activeEndpoint: String? = nil,
        route: PreparedConnectionRoute? = nil,
        token: String,
        profileTarget: PreparedConnectionProfileTarget = .currentOrNew(displayName: nil),
        validatedAt: Date = Date(),
        installationID: String? = nil,
        tailscaleDNSName: String? = nil,
        tailscaleDeviceName: String? = nil,
        hostDeviceName: String? = nil,
        hostPlatform: HostPlatform = .unknown,
        hostContext: PreparedHostContext? = nil,
        capabilityNegotiation: HostCapabilityNegotiation = .notNegotiated
    ) {
        self.endpoint = endpoint
        self.activeEndpoint = activeEndpoint ?? endpoint
        // agentd 的 version 可通过任意线路返回 Tailscale 信息；它不能改变此次连接方式。
        self.route = route ?? .configured(endpoint: endpoint)
        self.token = token
        self.profileTarget = profileTarget
        self.validatedAt = validatedAt
        self.installationID = installationID
        self.tailscaleDNSName = ConnectionProfile.isTailscaleIPEndpoint(endpoint)
            ? ConnectionProfile.normalizedTailscaleDNSName(tailscaleDNSName)
            : nil
        self.tailscaleDeviceName = ConnectionProfile.isTailscaleIPEndpoint(endpoint)
            ? ConnectionProfile.normalizedTailscaleDeviceName(
                tailscaleDeviceName,
                dnsName: self.tailscaleDNSName
            )
            : nil
        self.hostDeviceName = ConnectionProfile.normalizedHostDeviceName(hostDeviceName)
        self.hostPlatform = hostPlatform
        self.hostContext = hostContext
        self.capabilityNegotiation = capabilityNegotiation
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.endpoint == rhs.endpoint &&
            lhs.activeEndpoint == rhs.activeEndpoint &&
            lhs.route == rhs.route &&
            lhs.token == rhs.token &&
            lhs.profileTarget == rhs.profileTarget &&
            lhs.validatedAt == rhs.validatedAt &&
            lhs.installationID == rhs.installationID &&
            lhs.tailscaleDNSName == rhs.tailscaleDNSName &&
            lhs.tailscaleDeviceName == rhs.tailscaleDeviceName &&
            lhs.hostDeviceName == rhs.hostDeviceName &&
            lhs.hostPlatform == rhs.hostPlatform &&
            lhs.hostContext === rhs.hostContext &&
            lhs.capabilityNegotiation == rhs.capabilityNegotiation
    }
}
