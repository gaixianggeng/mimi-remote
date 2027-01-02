import Foundation
import CryptoKit

protocol CredentialInvalidatingError {
    var invalidatesCredentials: Bool { get }
    /// 发出被拒请求时使用的凭据指纹；nil 仅用于无法提供上下文的旧实现或测试替身。
    var rejectedCredentialFingerprint: String? { get }
}

extension CredentialInvalidatingError {
    var rejectedCredentialFingerprint: String? { nil }
}

func isCredentialInvalidatingError(_ error: Error) -> Bool {
    (error as? any CredentialInvalidatingError)?.invalidatesCredentials == true
}

func credentialFingerprintRejectedByError(_ error: Error) -> String? {
    (error as? any CredentialInvalidatingError)?.rejectedCredentialFingerprint
}

/// 只识别传输层明确表达的取消；超时、断网和 HTTP 错误仍是需要用户处理的真实失败。
func isCancellationError(_ error: Error) -> Bool {
    if error is CancellationError {
        return true
    }
    if (error as? HarnessTransportError) == .cancelled {
        return true
    }
    if let urlError = error as? URLError {
        return urlError.code == .cancelled
    }
    let cocoaError = error as NSError
    return cocoaError.domain == NSURLErrorDomain && cocoaError.code == NSURLErrorCancelled
}

/// 只比较不可逆摘要，既能淘汰旧请求，又不会把长期访问码带进错误、日志或诊断状态。
func connectionCredentialFingerprint(_ token: String) -> String {
    SHA256.hash(data: Data(token.utf8))
        .map { String(format: "%02x", $0) }
        .joined()
}

enum AgentAPIError: LocalizedError, CredentialInvalidatingError {
    case invalidEndpoint
    case insecurePublicHTTPEndpoint(host: String)
    case invalidResponse
    case credentialsInvalid(status: Int, credentialFingerprint: String? = nil)
    case server(status: Int, message: String)
    case decoding(Error)

    var invalidatesCredentials: Bool {
        switch self {
        case .credentialsInvalid:
            return true
        case .server(let status, let message):
            return Self.isCredentialRejection(status: status, message: message, authenticationChallenge: nil)
        case .invalidEndpoint, .insecurePublicHTTPEndpoint, .invalidResponse, .decoding:
            return false
        }
    }

    var rejectedCredentialFingerprint: String? {
        if case .credentialsInvalid(_, let credentialFingerprint) = self {
            return credentialFingerprint
        }
        return nil
    }

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return L10n.text("ui.the_connection_address_is_invalid_please_enter_the")
        case .insecurePublicHTTPEndpoint(let host):
            return L10n.format("ui.the_public_http_address_value_has_been_blocked", host)
        case .invalidResponse:
            return L10n.text("ui.agentd_returned_an_invalid_response")
        case .credentialsInvalid:
            return ConnectionTerminationStatus.credentialsInvalid.message
        case .server(let status, let message):
            return L10n.format("ui.http_error_status_message", status, message)
        case .decoding(let error):
            return L10n.format("ui.failed_to_parse_response_value", error.localizedDescription)
        }
    }

    static func isCredentialRejection(
        status: Int,
        message: String,
        authenticationChallenge: String?
    ) -> Bool {
        if status == 401 {
            return true
        }
        guard status == 403 else {
            return false
        }
        return hasCredentialRejectionEvidence(message: message, authenticationChallenge: authenticationChallenge)
    }

    static func hasCredentialRejectionEvidence(message: String, authenticationChallenge: String?) -> Bool {
        if authenticationChallenge?.lowercased().contains("bearer") == true {
            return true
        }
        // agentd 自身的目录、操作审批也会返回 403，不能把这些业务拒绝误报为访问码失效。
        // 这里只接受反向代理和鉴权层常见的通用认证文本。
        let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "forbidden"
            || normalized == "unauthorized"
            || normalized.contains("invalid token")
            || normalized.contains("invalid bearer")
            || normalized.contains("authentication required")
            || normalized.contains("credential")
            || normalized.contains("访问码失效")
            || normalized.contains("认证失败")
            || normalized.contains("鉴权失败")
    }
}

/// agentd `/api/files/read` 的稳定错误码。HTTP 状态保持兼容旧客户端，新客户端按 code 区分
/// “越界 / 缺失 / macOS 隐私拒绝 / 普通读取失败”，不再把所有 403 覆盖成同一句提示。
enum FileAccessErrorCode: String, Decodable {
    case pathOutsideScope = "path_outside_scope"
    case fileAccessDenied = "file_access_denied"
    case fileNotFound = "file_not_found"
    case fileReadFailed = "file_read_failed"
}

enum FilePermissionDomain: String, Decodable {
    case desktop
    case documents
    case downloads
    case photosLibrary = "photos_library"
    case other
}

struct ManagedPairingLinkResponse: Decodable, Equatable {
    let pairURL: String
    let pairExpiresAt: String
    let mode: String

    enum CodingKeys: String, CodingKey {
        case pairURL = "pair_url"
        case pairExpiresAt = "pair_expires_at"
        case mode
    }
}

struct ManagedPairingOperationResponse: Decodable {
    let id: String
    let state: String
    let result: ManagedPairingLinkResponse?
    let code: String?
    let message: String?
}

/// 5 个首次配对 / 中继协商端点的结构化 HTTP 错误（`application/vnd.mimi.onboarding.v1+json` 与旧宿主回退）。
/// 票据 401/403/409/503 绝不触发已保存主机的凭据失效或档案删除。
struct PairingOnboardingAPIError: LocalizedError, Equatable, CredentialInvalidatingError {
    let status: Int
    let mapped: MappedPairingError
    let contentType: String?
    let varyHeader: String?

    var invalidatesCredentials: Bool { false }
    var rejectedCredentialFingerprint: String? { nil }

    var hasExpectedVaryAccept: Bool {
        PairingErrorMapper.hasVaryAccept(varyHeader)
    }

    var code: String? { mapped.isTrusted ? mapped.code : nil }
    var step: PairingOnboardingStep? { mapped.step }
    var action: PairingErrorAction { mapped.action }
    var isTrusted: Bool { mapped.isTrusted }
    var preservesSavedProfiles: Bool { mapped.preservesSavedProfiles }
    var isLegacyFallback: Bool { mapped.isLegacyFallback }
    var userFacingMessage: String { mapped.userFacingMessage }

    var errorDescription: String? {
        userFacingMessage
    }
}

/// 已连接电脑一键接入托管连接的稳定错误（#897）。只解析带 code 的业务错误，
/// 鉴权失败仍走 AgentAPIError，保证凭据失效的处理不变。
enum ManagedPairingLinkAPIError: LocalizedError, Equatable {
    case selfHostedClientsPresent(count: Int)
    case busy
    /// 电脑端版本早于 v1.1.9，没有这个接口。
    case hostTooOld
    case failed(code: String, message: String)

    var errorDescription: String? {
        switch self {
        case .selfHostedClientsPresent(let count):
            return L10n.format("ui.managed_devices_upgrade_reset_message", String(count))
        case .busy:
            return L10n.text("ui.managed_devices_upgrade_busy")
        case .hostTooOld:
            return L10n.text("ui.managed_devices_host_too_old")
        case .failed(let code, _):
            // 旧版异步操作的成功 HTTP 回执也可能带失败原因，只呈现已知业务码。
            switch code {
            case "tailcat_agents_disabled":
                return PairingErrorMapper.localizedMessage(code: "no_enabled_assistant")
            case "tailcat_activation_rollback_failed", "tailcat_activation_rolled_back",
                 "tailcat_enable_failed", "tailcat_enable_rollback_failed", "tailcat_managed_mode_failed",
                 "tailcat_managed_pairing_unavailable", "tailcat_operation_expired", "tailcat_pair_failed",
                 "tailcat_pair_link_failed", "tailcat_status_unavailable", "tailcat_activation_failed":
                return L10n.format("ui.managed_devices_upgrade_failed", code)
            default:
                return PairingErrorMapper.safeFallbackCopy
            }
        }
    }

    static func decode(status: Int, data: Data) -> ManagedPairingLinkAPIError? {
        struct Payload: Decodable {
            let code: String
            let error: String?
            let pairedDeviceCount: Int?

            enum CodingKeys: String, CodingKey {
                case code
                case error
                case pairedDeviceCount = "paired_device_count"
            }
        }
        // 旧版电脑没有路径；新版异步结果过期也会返回 404，必须保留业务原因。
        if status == 404, (try? JSONDecoder().decode(Payload.self, from: data)) == nil {
            return .hostTooOld
        }
        guard status != 401, status != 403,
              let payload = try? JSONDecoder().decode(Payload.self, from: data),
              !payload.code.isEmpty else {
            return nil
        }
        switch payload.code {
        case "tailcat_self_hosted_clients_present":
            return .selfHostedClientsPresent(count: max(payload.pairedDeviceCount ?? 0, 1))
        case "tailcat_operation_in_progress":
            return .busy
        default:
            return .failed(code: payload.code, message: payload.error ?? payload.code)
        }
    }
}

struct FileAccessAPIError: LocalizedError, Equatable {
    let status: Int
    let message: String
    let code: FileAccessErrorCode
    let permissionDomain: FilePermissionDomain?
    let action: String?

    var errorDescription: String? {
        L10n.format("ui.http_error_status_message", status, message)
    }

    static func decode(status: Int, data: Data) -> FileAccessAPIError? {
        struct Payload: Decodable {
            let error: String
            let code: FileAccessErrorCode
            let permissionDomain: FilePermissionDomain?
            let action: String?

            enum CodingKeys: String, CodingKey {
                case error
                case code
                case permissionDomain = "permission_domain"
                case action
            }
        }

        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return nil
        }
        return FileAccessAPIError(
            status: status,
            message: payload.error,
            code: payload.code,
            permissionDomain: payload.permissionDomain,
            action: payload.action
        )
    }
}

enum FilePreviewErrorPresentation {
    static func message(for error: Error) -> String {
        if let fileError = error as? FileAccessAPIError {
            return message(for: fileError)
        }
        if case AgentAPIError.server(let status, _) = error, status == 404 || status == 405 {
            return L10n.text("ui.the_current_agentd_version_does_not_support_file")
        }
        if case AgentAPIError.server(let status, _) = error, status == 403 {
            return L10n.text("ui.the_file_is_not_within_authorization_or_is")
        }
        if case AgentAPIError.server(let status, _) = error, status == 413 {
            return L10n.text("ui.the_file_is_too_large_and_preview_is")
        }
        let failure = UserFacingError(error)
        if failure.category == .offline {
            // 预览失败后用户可以重新打开文件，离线提示对应主动重试。
            return L10n.text("ui.connection_diagnosis_no_network")
        }
        return failure.message
    }

    private static func message(for error: FileAccessAPIError) -> String {
        switch error.code {
        case .pathOutsideScope:
            return L10n.text("ui.file_preview_path_outside_scope")
        case .fileNotFound:
            return L10n.text("ui.file_preview_file_not_found")
        case .fileReadFailed:
            return L10n.text("ui.file_preview_file_read_failed")
        case .fileAccessDenied:
            switch error.permissionDomain {
            case .desktop:
                return L10n.text("ui.file_preview_allow_desktop_on_mac")
            case .documents:
                return L10n.text("ui.file_preview_allow_documents_on_mac")
            case .downloads:
                return L10n.text("ui.file_preview_allow_downloads_on_mac")
            case .photosLibrary:
                return L10n.text("ui.file_preview_allow_photos_library_on_mac")
            case .other:
                // 只有 macOS 宿主会给出 other：EPERM 落在标准目录之外。
                return L10n.text("ui.file_preview_check_file_permissions_on_mac")
            case nil:
                // Linux / Windows 宿主与 macOS 上的普通 POSIX 权限拒绝都不带权限域，不能提 Mac。
                return L10n.text("ui.file_preview_check_file_permissions_on_host")
            }
        }
    }
}

struct EndpointTransportAssessment: Equatable {
    enum Status: Equatable {
        case empty
        case invalid
        case allowedPrivateHTTP
        case allowedHTTPS
        case blockedPublicHTTP
    }

    let status: Status
    let host: String?
    let normalizedEndpoint: String?

    var isAllowed: Bool {
        status == .allowedPrivateHTTP || status == .allowedHTTPS
    }

    var title: String {
        switch status {
        case .empty:
            return L10n.text("ui.waiting_for_input_of_connection_address")
        case .invalid:
            return L10n.text("ui.the_connection_address_format_is_invalid")
        case .allowedPrivateHTTP:
            return L10n.text("ui.private_network_http_address_can_be_connected")
        case .allowedHTTPS:
            return L10n.text("ui.https_address_connectable")
        case .blockedPublicHTTP:
            return L10n.text("ui.public_http_blocked")
        }
    }

    var guidance: String {
        switch status {
        case .empty:
            return L10n.text("ui.it_is_recommended_to_scan_the_tailscale_qr")
        case .invalid:
            return L10n.text("ui.please_enter_the_host_and_port_for_example")
        case .allowedPrivateHTTP:
            return L10n.text("ui.http_only_allows_loopback_tailscale_lan_private_addresses")
        case .allowedHTTPS:
            return L10n.text("ui.public_domain_names_only_allow_connections_via_https")
        case .blockedPublicHTTP:
            let displayHost = host.map { L10n.format("ui.host_in_parentheses", $0) } ?? ""
            return L10n.format("ui.public_network_http_value_will_transmit_the_access", displayHost)
        }
    }
}

enum EndpointTransportPolicy {
    static func assess(_ raw: String) -> EndpointTransportAssessment {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return EndpointTransportAssessment(status: .empty, host: nil, normalizedEndpoint: nil)
        }

        let candidate = trimmed.contains("://") ? trimmed : "http://" + trimmed
        guard var components = URLComponents(string: candidate),
              let rawScheme = components.scheme,
              let rawHost = components.host,
              !rawHost.isEmpty
        else {
            return EndpointTransportAssessment(status: .invalid, host: nil, normalizedEndpoint: nil)
        }

        let scheme = rawScheme.lowercased()
        guard scheme == "http" || scheme == "https" else {
            return EndpointTransportAssessment(status: .invalid, host: rawHost, normalizedEndpoint: nil)
        }
        components.scheme = scheme
        if components.path == "/" {
            components.path = ""
        }
        guard components.path.isEmpty,
              components.query == nil,
              components.fragment == nil,
              components.user == nil,
              components.password == nil
        else {
            return EndpointTransportAssessment(status: .invalid, host: rawHost, normalizedEndpoint: nil)
        }

        if scheme == "https" {
            guard let url = components.url else {
                return EndpointTransportAssessment(status: .invalid, host: rawHost, normalizedEndpoint: nil)
            }
            return EndpointTransportAssessment(
                status: .allowedHTTPS,
                host: normalizedHost(rawHost),
                normalizedEndpoint: url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            )
        }
        guard isAllowedInsecureHost(rawHost) else {
            return EndpointTransportAssessment(
                status: .blockedPublicHTTP,
                host: normalizedHost(rawHost),
                normalizedEndpoint: nil
            )
        }
        // agentd 的约定端口是 8787。私网 HTTP 未显式填写端口时自动补齐，
        // 避免在 Mac 上输入 127.0.0.1 后被 URLSession 静默发送到 80 端口。
        if components.port == nil {
            components.port = 8787
        }
        guard let url = components.url else {
            return EndpointTransportAssessment(status: .invalid, host: rawHost, normalizedEndpoint: nil)
        }
        return EndpointTransportAssessment(
            status: .allowedPrivateHTTP,
            host: normalizedHost(rawHost),
            normalizedEndpoint: url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        )
    }

    static func validatedEndpoint(_ raw: String) throws -> String {
        let assessment = assess(raw)
        switch assessment.status {
        case .allowedPrivateHTTP, .allowedHTTPS:
            guard let endpoint = assessment.normalizedEndpoint else {
                throw AgentAPIError.invalidEndpoint
            }
            return endpoint
        case .blockedPublicHTTP:
            throw AgentAPIError.insecurePublicHTTPEndpoint(host: assessment.host ?? L10n.text("ui.unknown_host"))
        case .empty, .invalid:
            throw AgentAPIError.invalidEndpoint
        }
    }

    static func validatedURL(_ raw: String) throws -> URL {
        let endpoint = try validatedEndpoint(raw)
        guard let url = URL(string: endpoint) else {
            throw AgentAPIError.invalidEndpoint
        }
        return url
    }

    private static func isAllowedInsecureHost(_ host: String) -> Bool {
        let value = normalizedHost(host)
        guard !value.isEmpty else {
            return false
        }
        if value == "localhost" || value == "::1" || value.hasSuffix(".local") || value.hasSuffix(".ts.net") {
            return true
        }
        if value.contains(":") && (value.hasPrefix("fe80:") || value.hasPrefix("fc") || value.hasPrefix("fd")) {
            return true
        }
        let parts = value.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ 0...255 ~= $0 }) else {
            return false
        }
        switch parts[0] {
        case 10, 127:
            return true
        case 100:
            return 64...127 ~= parts[1]
        case 169:
            return parts[1] == 254
        case 172:
            return 16...31 ~= parts[1]
        case 192:
            return parts[1] == 168
        default:
            return false
        }
    }

    private static func normalizedHost(_ host: String) -> String {
        host.trimmingCharacters(in: CharacterSet(charactersIn: "[]").union(.whitespacesAndNewlines)).lowercased()
    }
}

struct AgentAPIClient {
    let endpoint: String
    let token: String
    private let session: URLSession

    init(endpoint: String, token: String, session: URLSession = .shared) {
        self.endpoint = endpoint
        self.token = token
        self.session = session
    }

    func nodeOwnershipProof(challenge: ManagedNodeOwnershipChallenge, macKey: String, pairingMacKey: String) async throws -> ManagedHostNodeOwnershipProof {
        struct Body: Encodable {
            let challengeId: String
            let challengePublicKey: String
            let macTailcatPublicKey: String
            let pairingMacTailcatPublicKey: String
        }
        return try await request(
            path: "/api/tailcat/node-ownership-proof", method: "POST",
            body: JSONEncoder().encode(Body(challengeId: challenge.challengeId, challengePublicKey: challenge.challengePublicKey,
                macTailcatPublicKey: macKey, pairingMacTailcatPublicKey: pairingMacKey))
        )
    }

    /// 仅同步当前客户端的会话展示范围。旧服务缺少此接口时不阻断工作台。
    func sendSessionScope(_ scope: MimiClientPresence.SessionScope) async throws {
        struct Response: Decodable { let ok: Bool }
        guard let client = MimiClientPresence.snapshot(token: token), client.scope == scope else { return }
        try Task.checkCancellation()
        let _: Response = try await request(
            path: "/api/client/session-scope", method: "POST", headers: client.headers,
            body: scope.encoded(), timeout: 4
        )
    }

    func health(timeout: TimeInterval = 20) async throws -> HealthResponse {
        try await request(
            path: "/healthz",
            method: "GET",
            requiresAuth: false,
            body: Optional<Data>.none,
            timeout: timeout
        )
    }

    func claimPairing(
        _ claim: PairingClaimRequest,
        timeout: TimeInterval = PairingErrorMapper.explicitClaimTimeoutSeconds
    ) async throws -> PairingClaimResponse {
        let body = try JSONEncoder().encode(claim)
        return try await request(
            path: "/api/pair/claim",
            method: "POST",
            requiresAuth: false,
            body: body,
            timeout: timeout
        )
    }

    func claimLocalPairing(timeout: TimeInterval = PairingErrorMapper.localDiscoveryTimeoutSeconds) async throws -> PairingClaimResponse {
        try await request(
            path: "/api/pair/local",
            method: "POST",
            requiresAuth: false,
            headers: ["X-Mimi-Local-Pairing": "1"],
            body: Optional<Data>.none,
            timeout: timeout
        )
    }

    func version(timeout: TimeInterval = 20) async throws -> VersionResponse {
        let response: VersionResponse = try await request(
            path: "/api/version",
            method: "GET",
            body: Optional<Data>.none,
            timeout: timeout
        )
        try response.requireCompatible()
        return response
    }

    func desktopHandoff(_ input: DesktopHandoffRequest) async throws -> DesktopHandoffResponse {
        try await request(
            path: "/api/app-server/desktop-handoff", method: "POST",
            body: JSONEncoder().encode(input), timeout: input.action == "status" ? 3 : 16
        )
    }

    func appServerConfig(
        timeout: TimeInterval = 20,
        preferCodex: Bool = false
    ) async throws -> CodexAppServerConfigResponse {
        try await request(
            path: preferCodex ? "/api/app-server/config?runtime=codex" : "/api/app-server/config",
            method: "GET",
            body: Optional<Data>.none,
            timeout: timeout
        )
    }

    func relayDiagnostics() async throws -> RelayDiagnosticsResponse {
        try await request(path: "/api/diagnostics/relay", method: "GET", body: Optional<Data>.none)
    }

    func tailscaleNetworkPath() async throws -> TailscaleNetworkPathResponse {
        try await request(path: "/api/diagnostics/tailscale-path", method: "GET", body: Optional<Data>.none)
    }

    /// 请当前电脑进入托管模式并发起一次托管配对，返回与电脑端二维码相同的链接（#897）。
    /// 进入托管模式会验证新 sidecar、失败时回滚，再生成临时配对节点，所以超时放宽。
    func managedPairingLink(confirmResetSelfHosted: Bool) async throws -> ManagedPairingLinkResponse {
        let body = try JSONSerialization.data(withJSONObject: ["confirm_reset_self_hosted": confirmResetSelfHosted])
        return try await request(
            path: "/api/tailcat/managed-pairing-link",
            method: "POST",
            body: body,
            timeout: 90
        )
    }

    /// 免费 Tailcat 启用中转时电脑会短暂重连；同一 request_id 重发只取回原操作，不重复配对。
    func activateManagedRelay(
        requestID: UUID, onRequestStart: (@MainActor () throws -> Void)? = nil
    ) async throws -> ManagedPairingLinkResponse {
        let path = "/api/tailcat/managed-pairing-operations"
        let body = try JSONSerialization.data(withJSONObject: ["request_id": requestID.uuidString])
        let deadline = Date().addingTimeInterval(90)
        var accepted = false
        while Date() < deadline {
            try Task.checkCancellation()
            do {
                let operation: ManagedPairingOperationResponse = try await request(
                    path: accepted ? path + "/" + requestID.uuidString : path,
                    method: accepted ? "GET" : "POST",
                    body: accepted ? nil : body,
                    timeout: min(10, max(1, deadline.timeIntervalSinceNow)),
                    onRequestStart: accepted ? nil : onRequestStart
                )
                guard operation.id.lowercased() == requestID.uuidString.lowercased() else {
                    throw AgentAPIError.invalidResponse
                }
                accepted = true
                switch operation.state {
                case "completed":
                    guard let result = operation.result else { throw AgentAPIError.invalidResponse }
                    return result
                case "failed":
                    throw ManagedPairingLinkAPIError.failed(
                        code: operation.code ?? "tailcat_activation_failed", message: operation.message ?? ""
                    )
                case "pending": break
                default: throw AgentAPIError.invalidResponse
                }
            } catch let error as URLError where error.code != .cancelled {
                // 只容忍传输中断；鉴权、旧版电脑和业务拒绝必须立即返回。
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw URLError(.timedOut)
    }

    func rollbackManagedRelay(requestID: UUID) async throws {
        struct Response: Decodable { let state: String }
        let _: Response = try await request(
            path: "/api/tailcat/managed-pairing-operations/" + requestID.uuidString + "/rollback",
            method: "POST", body: Data("{}".utf8), timeout: 15
        )
    }

    /// 电脑上选择的中转。旧版电脑没有这个接口，调用方按没有选择信息处理。
    func tailcatRelayChoice() async throws -> ComputerRelayChoice {
        struct Response: Decodable { let relay_service: String; let free_relay_service: String }
        let result: Response = try await request(
            path: "/api/tailcat/relay-choice", method: "GET", body: Optional<Data>.none
        )
        guard let relay = RelayServiceChoice(rawValue: result.relay_service) else {
            throw AgentAPIError.invalidResponse
        }
        return ComputerRelayChoice(relay: relay, free: RelayServiceChoice(rawValue: result.free_relay_service))
    }

    func freeTailcatRoute(
        clientKey: String,
        timeout: TimeInterval = PairingErrorMapper.explicitClaimTimeoutSeconds
    ) async throws -> String {
        struct Response: Decodable { let tailcat_address: String }
        let body = try JSONSerialization.data(withJSONObject: ["client_key": clientKey])
        let result: Response = try await request(
            path: "/api/tailcat/free-route",
            method: "POST",
            body: body,
            timeout: timeout
        )
        guard !result.tailcat_address.isEmpty else { throw PairingLinkError.missingTailcatAddress }
        return result.tailcat_address
    }

    func capabilities(path: String?) async throws -> CapabilityListResponse {
        let body = try JSONEncoder().encode(CapabilityListRequest(path: path))
        return try await request(path: "/api/capabilities/list", method: "POST", body: body)
    }

    func projects() async throws -> [AgentProject] {
        let response: ProjectsResponse = try await request(path: "/api/projects", method: "GET", body: Optional<Data>.none)
        return response.projects
    }

    func resolveWorkspace(path: String) async throws -> AgentWorkspace {
        let body = try JSONEncoder().encode(WorkspaceResolveRequest(path: path))
        let response: WorkspaceResolveResponse = try await request(path: "/api/workspaces/resolve", method: "POST", body: body)
        return response.workspace
    }

    func createWorktree(path: String, name: String?, base: String?, branch: String?) async throws -> WorktreeCreateResponse {
        let body = try JSONEncoder().encode(WorktreeCreateRequest(path: path, name: name, base: base, branch: branch))
        return try await request(path: "/api/worktrees/create", method: "POST", body: body)
    }

    func worktreeBranches(path: String) async throws -> WorktreeBranchListResponse {
        let body = try JSONEncoder().encode(WorktreeBranchListRequest(path: path))
        return try await request(path: "/api/worktrees/branches", method: "POST", body: body)
    }

    func listWorktrees() async throws -> [WorktreeListItem] {
        let response: WorktreeListResponse = try await request(path: "/api/worktrees/list", method: "GET", body: Optional<Data>.none)
        return response.worktrees
    }

    func deleteWorktree(path: String, force: Bool = false) async throws -> WorktreeDeleteResponse {
        let body = try JSONEncoder().encode(WorktreeDeleteRequest(path: path, force: force))
        return try await request(path: "/api/worktrees/delete", method: "POST", body: body)
    }

    func pruneMissingWorktrees() async throws -> WorktreePruneResponse {
        try await request(path: "/api/worktrees/prune", method: "POST", body: Optional<Data>.none)
    }

    func previewWorktreeCleanup() async throws -> WorktreeCleanupResponse {
        let body = try JSONEncoder().encode(WorktreeCleanupRequest.preview)
        return try await request(path: "/api/worktrees/cleanup", method: "POST", body: body)
    }

    func executeWorktreeCleanup(paths: [String], planID: String) async throws -> WorktreeCleanupResponse {
        // 执行请求固定带 dry_run=false + confirm=true，不提供 force 或绕过 blocker 的参数。
        let body = try JSONEncoder().encode(WorktreeCleanupRequest.confirmed(paths: paths, planID: planID))
        return try await request(path: "/api/worktrees/cleanup", method: "POST", body: body)
    }

    func listDirectories(path: String) async throws -> DirectoryListResponse {
        let body = try JSONEncoder().encode(DirectoryListRequest(path: path))
        return try await request(path: "/api/directories/list", method: "POST", body: body)
    }

    func readFile(path: String) async throws -> FileReadResponse {
        let body = try JSONEncoder().encode(FileReadRequest(path: path))
        return try await request(path: "/api/files/read", method: "POST", body: body)
    }

    func readFile(path: String, maxBytes: Int?) async throws -> FileReadResponse {
        guard let maxBytes, maxBytes > 0 else { return try await readFile(path: path) }
        let body = try JSONEncoder().encode(FileReadRequest(path: path))
        let maxEnvelopeBytes = (maxBytes + 2) / 3 * 4 + 16_384
        return try await request(
            path: "/api/files/read?max_bytes=\(maxBytes)",
            method: "POST",
            body: body,
            maxResponseBytes: maxEnvelopeBytes
        )
    }

    func readImageFile(path: String, variant: FileImageVariant, ifVersion: String?) async throws -> FileImageReadResponse {
        let headers = ifVersion.map { ["X-Mimi-If-Content-Version": $0] } ?? [:]
        return try await request(
            path: "/api/files/read?variant=\(variant.rawValue)", method: "POST", headers: headers,
            body: try JSONEncoder().encode(FileReadRequest(path: path))
        )
    }

    func readHistoryMedia(id: String) async throws -> FileReadResponse {
        let encodedID = Self.percentEncodedPathComponent(id)
        return try await request(path: "/api/app-server/history-media/\(encodedID)", method: "GET", body: Optional<Data>.none)
    }

    func readHistoryOutput(id: String) async throws -> FileReadResponse {
        let encodedID = Self.percentEncodedPathComponent(id)
        return try await request(path: "/api/app-server/history-output/\(encodedID)", method: "GET", body: Optional<Data>.none)
    }

    func commandActions(path: String) async throws -> [AgentCommandAction] {
        let body = try JSONEncoder().encode(CommandActionListRequest(path: path))
        let response: CommandActionListResponse = try await request(path: "/api/actions/list", method: "POST", body: body)
        return response.actions
    }

    func runCommandAction(path: String, id: String, confirmed: Bool) async throws -> CommandActionRunResponse {
        let body = try JSONEncoder().encode(CommandActionRunRequest(path: path, id: id, confirmed: confirmed))
        return try await request(path: "/api/actions/run", method: "POST", body: body)
    }

    func gitStatus(path: String, summaryOnly: Bool = false) async throws -> GitStatusResponse {
        let body = try JSONEncoder().encode(GitStatusRequest(path: path, summaryOnly: summaryOnly))
        return try await request(path: "/api/git/status", method: "POST", body: body)
    }

    func gitAction(path: String, action: GitActionKind, files: [String]) async throws -> GitStatusResponse {
        let body = try JSONEncoder().encode(GitActionRequest(path: path, action: action, files: files))
        return try await request(path: "/api/git/action", method: "POST", body: body)
    }

    func gitPatchAction(path: String, action: GitActionKind, patch: String) async throws -> GitStatusResponse {
        let body = try JSONEncoder().encode(GitActionRequest(path: path, action: action, patch: patch))
        return try await request(path: "/api/git/action", method: "POST", body: body)
    }

    func gitCommit(path: String, message: String) async throws -> GitStatusResponse {
        let body = try JSONEncoder().encode(GitCommitRequest(path: path, message: message))
        return try await request(path: "/api/git/commit", method: "POST", body: body)
    }

    func gitPush(path: String, remote: String?) async throws -> GitPushResponse {
        let body = try JSONEncoder().encode(GitPushRequest(path: path, remote: remote))
        return try await request(path: "/api/git/push", method: "POST", body: body)
    }

    func gitQuickPublish(path: String, message: String, remote: String?, confirmed: Bool) async throws -> GitQuickPublishResponse {
        let body = try JSONEncoder().encode(GitQuickPublishRequest(
            path: path,
            message: message,
            remote: remote,
            confirmed: confirmed
        ))
        return try await request(path: "/api/git/quick-publish", method: "POST", body: body, timeout: 90)
    }

    func gitTestFlightStatus(path: String) async throws -> GitTestFlightStatusResponse {
        let body = try JSONEncoder().encode(GitTestFlightStatusRequest(path: path))
        return try await request(path: "/api/git/testflight/status", method: "POST", body: body, timeout: 20)
    }

    func gitTestFlightRun(path: String, whatToTest: String, confirmed: Bool) async throws -> GitTestFlightStatusResponse {
        let body = try JSONEncoder().encode(GitTestFlightRunRequest(
            path: path,
            whatToTest: whatToTest,
            confirmed: confirmed
        ))
        return try await request(path: "/api/git/testflight/run", method: "POST", body: body, timeout: 20)
    }

    func gitCreatePullRequest(path: String, title: String, body prBody: String, draft: Bool) async throws -> GitPullRequestResponse {
        let body = try JSONEncoder().encode(GitPullRequestRequest(path: path, title: title, body: prBody, draft: draft))
        return try await request(path: "/api/git/pull-request", method: "POST", body: body)
    }

    func gitPullRequestStatus(path: String) async throws -> GitPullRequestStatusResponse {
        let body = try JSONEncoder().encode(GitPullRequestStatusRequest(path: path))
        return try await request(path: "/api/git/pull-request/status", method: "POST", body: body)
    }

    func transcribeVoice(
        filename: String,
        contentType: String,
        audioData: Data,
        language: String?
    ) async throws -> VoiceTranscriptionResponse {
        let body = try JSONEncoder().encode(VoiceTranscriptionRequest(
            filename: filename,
            contentType: contentType,
            audioBase64: audioData.base64EncodedString(),
            language: language
        ))
        return try await request(path: "/api/voice/transcribe", method: "POST", body: body, timeout: 60)
    }


    func pushStatus(timeout: TimeInterval = 10) async throws -> PushStatusResponse {
        try await request(
            path: "/api/push/status",
            method: "GET",
            body: Optional<Data>.none,
            timeout: timeout
        )
    }

    func registerPushDevice(
        deviceID: String,
        ticket: String,
        expiresAt: Date,
        platform: String
    ) async throws -> PushDeviceRegistrationResponse {
        struct Body: Encodable {
            let deviceID: String
            let ticket: String
            let expiresAt: String
            let platform: String
            let terminalOnly = true
            let supportsDeepSeekMessages = true

            enum CodingKeys: String, CodingKey {
                case deviceID = "device_id"
                case ticket
                case expiresAt = "expires_at"
                case platform
                case terminalOnly = "terminal_only"
                case supportsDeepSeekMessages = "supports_deepseek_messages"
            }
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let body = try JSONEncoder().encode(Body(
            deviceID: deviceID,
            ticket: ticket,
            expiresAt: formatter.string(from: expiresAt),
            platform: platform
        ))
        let response: PushDeviceRegistrationResponse = try await request(
            path: "/api/push/devices", method: "POST", body: body
        )
        guard response.terminalOnly == true else {
            // 旧版主机可能忽略新字段。不能把仍会推送审批的登记报告为成功。
            try await unregisterPushDevice(deviceID: deviceID)
            throw AgentAPIError.invalidResponse
        }
        return response
    }

    func unregisterPushDevice(deviceID: String) async throws {
        struct Response: Decodable { let removed: Bool? }
        let encoded = deviceID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? deviceID
        let _: Response = try await request(
            path: "/api/push/devices?device_id=\(encoded)",
            method: "DELETE",
            body: Optional<Data>.none
        )
    }

    /// 登记 Live Activity 票据（#830）。agentd 只接受已登记消息提醒的设备，否则回 409。
    func registerLiveActivity(
        deviceID: String,
        kind: LiveActivityTicketKind,
        ticket: String,
        expiresAt: Date,
        activityID: String? = nil
    ) async throws -> LiveActivityRegistrationResponse {
        struct Body: Encodable {
            let deviceID: String
            let kind: String
            let ticket: String
            let expiresAt: String
            let activityID: String?

            enum CodingKeys: String, CodingKey {
                case deviceID = "device_id"
                case kind
                case ticket
                case expiresAt = "expires_at"
                case activityID = "activity_id"
            }
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let body = try JSONEncoder().encode(Body(
            deviceID: deviceID,
            kind: kind.rawValue,
            ticket: ticket,
            expiresAt: formatter.string(from: expiresAt),
            activityID: activityID
        ))
        return try await request(path: "/api/push/live-activities", method: "POST", body: body)
    }

    /// `kind` 为 nil 时注销两类票据；`activityID` 只用于更新票据，与登记时不一致 agentd 就不删。
    func unregisterLiveActivity(
        deviceID: String,
        kind: LiveActivityTicketKind? = nil,
        activityID: String? = nil
    ) async throws {
        struct Response: Decodable { let removed: Bool? }
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "device_id", value: deviceID),
            URLQueryItem(name: "kind", value: kind?.rawValue ?? "all"),
        ] + (activityID.map { [URLQueryItem(name: "activity_id", value: $0)] } ?? [])
        let query = components.percentEncodedQuery ?? ""
        let _: Response = try await request(
            path: "/api/push/live-activities?\(query)",
            method: "DELETE",
            body: Optional<Data>.none
        )
    }

	func submitPushDecision(
        actionID: String,
        deviceID: String,
        decision: LockScreenApprovalDecision,
        timeout: TimeInterval = 12
    ) async throws -> PushDecisionResponse {
        struct Body: Encodable {
            let actionID: String
            let deviceID: String
            let decision: String

			enum CodingKeys: String, CodingKey {
				case actionID = "action_id"
				case deviceID = "device_id"
				case decision
			}
		}
        let body = try JSONEncoder().encode(Body(
            actionID: actionID,
            deviceID: deviceID,
            decision: decision.rawValue
        ))
        return try await request(
            path: "/api/push/actions/decide",
            method: "POST",
            body: body,
            timeout: timeout,
            rejectedSuccessStatuses: [202]
        )
	}

    // 只有已核验的来源能拿到自己的原票，不把原票拼到定位或状态查询 URL。
    private static func pushHeaders(_ ticket: String?) -> [String: String] {
        ticket.map { ["X-Mimi-Push-Ticket": $0] } ?? [:]
    }

    func pushRegistration(deviceID: String, ticket: String?) async throws -> PushDeviceSummary {
        let result: PushDeviceSummary = try await request(
            path: "/api/push/v2/registration?device_id=\(deviceID)", method: "GET",
            headers: Self.pushHeaders(ticket), body: nil, timeout: 8
        )
        guard result.deviceID == deviceID, result.registrationVersion != nil,
              ["active", "paused", "missing", "retired"].contains(result.status ?? "")
        else { throw AgentAPIError.invalidResponse }
        return result
    }

    func updatePushRegistration(
        deviceID: String, previous: String?, ticket: String, expiresAt: Date,
        platform: String, version: Int64, operation: String
    ) async throws -> PushDeviceSummary {
        let body: [String: Any] = [
            "device_id": deviceID, "ticket": ticket,
            "expires_at": ISO8601DateFormatter().string(from: expiresAt),
            "terminal_only": true, "supports_deepseek_messages": true,
            "platform": platform, "registration_version": version, "operation_id": operation
        ]
        let result: PushDeviceSummary = try await request(
            path: "/api/push/v2/registration", method: "PUT",
            headers: Self.pushHeaders(previous), body: JSONSerialization.data(withJSONObject: body), timeout: 10
        )
        guard result.deviceID == deviceID, result.operationID == operation,
              result.registrationVersion.map({ $0 > version }) == true,
              result.status == "active", result.terminalOnly == true else { throw AgentAPIError.invalidResponse }
        return result
    }

    func removePushRegistration(
        deviceID: String, ticket: String, version: Int64, operation: String
    ) async throws {
        struct Response: Decodable { let removed: Bool }
        let body: [String: Any] = [
            "device_id": deviceID, "registration_version": version, "operation_id": operation
        ]
        let _: Response = try await request(
            path: "/api/push/v2/registration", method: "DELETE",
            headers: Self.pushHeaders(ticket), body: JSONSerialization.data(withJSONObject: body), timeout: 8
        )
    }

	func pushActionRoute(
		actionID: String,
		deviceID: String,
        ticket: String? = nil,
        includeResult: Bool = false,
		timeout: TimeInterval = 10
	) async throws -> PushActionRouteResponse {
		let action = actionID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? actionID
		let device = deviceID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? deviceID
        let result = includeResult && ticket != nil ? "&include_result=1" : ""
		return try await request(
			path: "/api/push/actions/route?action_id=\(action)&device_id=\(device)\(result)",
			method: "GET",
            headers: Self.pushHeaders(ticket),
			body: Optional<Data>.none,
			timeout: timeout,
            maxResponseBytes: result.isEmpty ? nil : 256 * 1024
		)
	}

    func dotStatus() async throws -> DotAvailability {
        try await request(path: "/api/dot/status", method: "GET", body: nil, timeout: 8, maxResponseBytes: 4096)
    }

    func dotSnapshot() async throws -> DotSnapshot {
        try await request(path: "/api/dot", method: "GET", body: nil, timeout: 12, maxResponseBytes: 3 * 1024 * 1024)
    }

    func sendDotMessage(conversationID: String, clientID: String, text: String) async throws -> DotSnapshot {
        let data = try JSONEncoder().encode(["conversationId": conversationID, "clientId": clientID, "text": text])
        return try await request(
            path: "/api/dot/messages", method: "POST", body: data, timeout: 12, maxResponseBytes: 3 * 1024 * 1024
        )
    }

    private func request<T: Decodable>(
        path: String,
        method: String,
        requiresAuth: Bool = true,
        headers: [String: String] = [:],
        body: Data?,
        timeout: TimeInterval = 20,
        rejectedSuccessStatuses: Set<Int> = [],
        maxResponseBytes: Int? = nil,
        onRequestStart: (@MainActor () throws -> Void)? = nil
    ) async throws -> T {
        // ATS 为兼容 Tailscale 裸 IP 需要允许 HTTP；每次真正发请求前仍由应用层策略重新校验，避免未来调用点绕过设置页。
        let baseURL = try EndpointTransportPolicy.validatedURL(endpoint)
        guard let url = makeURL(baseURL: baseURL, path: path) else {
            throw AgentAPIError.invalidEndpoint
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        if requiresAuth {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            MimiProtocolContract.applyClientHeaders(to: &request)
        }
        if PairingErrorMapper.isNegotiatedPath(path) {
            request.setValue(PairingErrorMapper.acceptMediaType, forHTTPHeaderField: "Accept")
        }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        if let onRequestStart { try await onRequestStart() }
        let forbidRedirect = path.hasPrefix("/api/push/") || path == "/api/dot" || path.hasPrefix("/api/dot/")
        let delegate: URLSessionTaskDelegate? = forbidRedirect ? PushRedirectPolicy.shared : nil
        let data: Data
        let http: HTTPURLResponse
        if let maxResponseBytes {
            let (stream, response) = try await session.bytes(for: request, delegate: delegate)
            defer { stream.task.cancel() }
            guard let response = response as? HTTPURLResponse else {
                throw AgentAPIError.invalidResponse
            }
            http = response
            let isSuccess = (200..<300).contains(http.statusCode)
            let byteLimit = isSuccess ? maxResponseBytes : min(maxResponseBytes, 65_536)
            if isSuccess, http.expectedContentLength > Int64(byteLimit) {
                throw AgentAPIError.server(status: 413, message: "")
            }
            var streamed = Data(capacity: min(byteLimit, Int(max(0, http.expectedContentLength))))
            for try await byte in stream {
                if streamed.count >= byteLimit {
                    if isSuccess { throw AgentAPIError.server(status: 413, message: "") }
                    break
                }
                streamed.append(byte)
            }
            data = streamed
        } else {
            let (loaded, response) = try await session.data(for: request, delegate: delegate)
            guard let response = response as? HTTPURLResponse else {
                throw AgentAPIError.invalidResponse
            }
            data = loaded
            http = response
        }
        guard (200..<300).contains(http.statusCode) else {
            if PairingErrorMapper.isNegotiatedPath(path),
               let onboardingError = decodeNegotiatedOnboardingError(
                   path: path,
                   requiresAuth: requiresAuth,
                   status: http.statusCode,
                   contentType: http.value(forHTTPHeaderField: "Content-Type"),
                   varyHeader: http.value(forHTTPHeaderField: "Vary"),
                   authenticationChallenge: http.value(forHTTPHeaderField: "WWW-Authenticate"),
                   data: data
               ) {
                throw onboardingError
            }
            let message = decodeError(data)
            // 新版 agentd 会给文件读取失败附带稳定 code；先保留结构化信息，避免 403 被鉴权逻辑吞掉。
            if path.split(separator: "?", maxSplits: 1).first == "/api/files/read",
               let fileError = FileAccessAPIError.decode(status: http.statusCode, data: data) {
                throw fileError
            }
            if (path == "/api/tailcat/managed-pairing-link" || path.hasPrefix("/api/tailcat/managed-pairing-operations")),
               let linkError = ManagedPairingLinkAPIError.decode(status: http.statusCode, data: data) {
                throw linkError
            }
            if requiresAuth,
               AgentAPIError.isCredentialRejection(
                status: http.statusCode,
                message: message,
                authenticationChallenge: http.value(forHTTPHeaderField: "WWW-Authenticate")
            ) {
                throw AgentAPIError.credentialsInvalid(
                    status: http.statusCode,
                    credentialFingerprint: connectionCredentialFingerprint(token)
                )
            }
            throw AgentAPIError.server(status: http.statusCode, message: message)
        }
		// 202 表示 agentd 已接收但仍在处理。决策请求必须把它视为可重试的服务端结果，
		// 不能当成终态清理通知。
        if rejectedSuccessStatuses.contains(http.statusCode) {
            throw AgentAPIError.server(status: http.statusCode, message: decodeError(data))
        }
        if T.self == EmptyResponse.self {
            return EmptyResponse() as! T
        }
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            throw AgentAPIError.decoding(error)
        }
    }

    private func decodeNegotiatedOnboardingError(
        path: String,
        requiresAuth: Bool,
        status: Int,
        contentType: String?,
        varyHeader: String?,
        authenticationChallenge: String?,
        data: Data
    ) -> Error? {
        let mapped = PairingErrorMapper.mapHTTPResponse(
            data: data,
            statusCode: status,
            contentType: contentType,
            varyHeader: varyHeader,
            configured: requiresAuth ? true : nil
        )
        // Legacy managed responses include bearer challenges, missing endpoints and device-count conflicts.
        // Preserve those handlers after trying the onboarding contract and its recognized legacy codes.
        if requiresAuth, !mapped.isTrusted,
           !PairingErrorMapper.isOnboardingMediaType(contentType),
           !PairingErrorMapper.isOnboardingErrorEnvelope(data) {
            if status == 401 || status == 403 {
                let legacy = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                let code = legacy?["code"] as? String
                if code == nil || code == "unauthorized" || code == "forbidden",
                   AgentAPIError.hasCredentialRejectionEvidence(
                       message: legacy?["error"] as? String ?? "",
                       authenticationChallenge: authenticationChallenge
                   ) { return nil }
            }
            if path.hasPrefix("/api/tailcat/managed-pairing-"),
               let legacyError = ManagedPairingLinkAPIError.decode(status: status, data: data) {
                return legacyError
            }
        }
        return PairingOnboardingAPIError(
            status: status,
            mapped: mapped,
            contentType: contentType,
            varyHeader: varyHeader
        )
    }

    private func decodeError(_ data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = object["error"] as? String {
            return error
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? L10n.text("ui.unknown_error")
    }

    private func makeURL(baseURL: URL, path: String) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let normalizedPath = path.hasPrefix("/") ? path : "/" + path
        guard let pathComponents = URLComponents(string: normalizedPath) else {
            return nil
        }
        // history-media 的 ID 可能包含 `/`；调用点已将其编码为单个 path component，
        // 这里必须保留 percent-encoding，不能通过 `path` 解码后再让 URLComponents 把它拆成目录层级。
        components.percentEncodedPath = pathComponents.percentEncodedPath
        components.queryItems = pathComponents.queryItems
        return components.url
    }

    static func normalizedEndpoint(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return "http://" + trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func percentEncodedPathComponent(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#[]@!$&'()*+,;=")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = DateParsers.iso8601Fractional.date(from: raw) {
                return date
            }
            if let date = DateParsers.iso8601.date(from: raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: L10n.format("ui.invalid_date_format_value", raw))
        }
        return decoder
    }()
}

private struct EmptyResponse: Decodable {}

private enum DateParsers {
    static let iso8601Fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}
