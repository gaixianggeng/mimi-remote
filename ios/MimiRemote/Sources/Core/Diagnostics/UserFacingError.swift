import Foundation

/// 用户可见错误的分类。
///
/// 主界面只按分类回答「发生了什么、接下来能做什么」；HTTP 状态码、JSON-RPC 错误码、
/// WebSocket / app-server 术语和解码细节一律留在 `UserFacingError.technicalDetail`，
/// 供「详情」展开、复制和诊断使用，不再直接铺到聊天主界面（#508）。
enum UserFacingErrorCategory: String, Equatable, Sendable {
    /// 本机没有网络。
    case offline
    /// 有网络但连不上电脑（找不到主机、拒绝连接、安全连接失败等）。
    case hostUnreachable
    /// 曾经连上，但当前链路已经断开。
    case connectionLost
    /// 链路断开且已经在自动重连：这是进行中的状态，不是需要用户处理的错误。
    case reconnecting
    case timedOut
    case sessionListUnavailable
    case authenticationExpired
    case permissionDenied
    /// 电脑端版本过旧或当前通道不支持这项操作。
    case unsupported
    case rateLimited
    /// 电脑上的服务内部出错或暂时不可用。
    case hostError
    /// 电脑明确拒绝了这次请求（参数、冲突、策略等）。
    case rejected
    /// 要找的内容在电脑上已不存在（过期、被删除或 thread 已不在）。不是版本问题。
    case notFound
    /// 电脑端策略拒绝了连接，自动重连已停止；重复连接只会得到同一结论。
    case policyRejected
    /// 电脑返回的数据无法解析。
    case invalidResponse
    /// 请求可能已经执行，客户端无法确认结果。
    case outcomeUnknown
    case unknown
    /// 原文本身就是可读的业务说明，不含协议细节，原样展示。
    case described
}

/// 发起请求的场景。同一个 HTTP 状态在不同请求里含义不同，例如历史图片 / 输出的 404
/// 是缓存过期，而不是电脑端版本过旧。
enum UserFacingErrorContext: Equatable, Sendable {
    case general
    case historyMedia
    case historyOutput
}

struct UserFacingError: Equatable, Sendable {
    let category: UserFacingErrorCategory
    /// 已本地化、可以直接展示的一句话说明。
    let message: String
    /// 原始技术描述。nil 表示 `message` 已经是全部信息，没有可展开的详情。
    let technicalDetail: String?

    init(category: UserFacingErrorCategory, message: String, technicalDetail: String? = nil) {
        self.category = category
        self.message = message
        let detail = technicalDetail?.trimmingCharacters(in: .whitespacesAndNewlines)
        // 详情与正文相同就没有展开的意义，避免出现一个点开后什么都没多的「详情」。
        self.technicalDetail = (detail?.isEmpty ?? true) || detail == message ? nil : detail
    }

    /// 已经是用户文案的说明（例如 App 自己写的本地化提示）。
    static func described(_ message: String) -> UserFacingError {
        UserFacingError(category: .described, message: message)
    }

    /// 进行中的状态（例如自动重连）应使用中性样式，不能再冠以「错误」。
    var isInProgress: Bool {
        category == .reconnecting
    }

    /// 是否值得在提示上直接给出「重新连接」入口。离线由网络横幅负责，凭据失效由重新配对
    /// 横幅负责，这里只覆盖点一下就可能恢复的链路类失败。
    var suggestsReconnect: Bool {
        switch category {
        case .hostUnreachable, .connectionLost, .timedOut, .hostError:
            return true
        default:
            return false
        }
    }

    /// 用格式化后的文案替换正文，保留分类与技术详情。用于「重命名失败：%@」这类带动作前缀的提示。
    func withMessage(_ message: String) -> UserFacingError {
        UserFacingError(category: category, message: message, technicalDetail: technicalDetail)
    }
}

extension UserFacingError {
    init(_ error: Error, context: UserFacingErrorContext = .general) {
        let rawDescription = error.localizedDescription
        if let pairingError = error as? PairingOnboardingAPIError {
            self.init(
                category: Self.category(for: pairingError),
                message: pairingError.userFacingMessage,
                technicalDetail: nil
            )
            return
        }
        if case AgentAPIError.server(404, _) = error, context != .general {
            let key = context == .historyMedia
                ? "ui.the_historical_image_cache_has_expired_please_refresh"
                : "ui.the_historical_output_cache_has_expired_please_refresh"
            self.init(category: .notFound, message: L10n.text(key), technicalDetail: rawDescription)
            return
        }
        if case CodexAppServerSessionRuntimeError.channelUnavailable(let diagnostic) = error {
            self.init(category: .described, message: diagnostic.localizedMessage, technicalDetail: diagnostic.lastProbeError)
            return
        }
        if let structured = Self.structuredAppServerReason(in: error) {
            self.init(category: .described, message: structured, technicalDetail: rawDescription)
            return
        }
        if let reason = Self.readableServerReason(in: error) {
            // 电脑端给出的可读原因（例如 Codex 未登录）比分类文案更有用，直接作为正文。
            self.init(category: .described, message: reason, technicalDetail: rawDescription)
            return
        }
        if error is FileAccessAPIError {
            // 文件访问错误已有按错误码细分的可读说明，比通用分类更准确。
            self.init(
                category: .permissionDenied,
                message: FilePreviewErrorPresentation.message(for: error),
                technicalDetail: rawDescription
            )
            return
        }
        if case .unsafeParameter(let reason)? = error as? CodexAppServerRequestBuilderError {
            // 本地参数校验的原因本身是可读说明（如「基础分支不能为空」），只去掉 app-server 外壳。
            self.init(category: .described, message: reason, technicalDetail: rawDescription)
            return
        }
        if case .business(let remote)? = error as? HarnessTransportError,
           let message = remote.message?.trimmingCharacters(in: .whitespacesAndNewlines),
           !message.isEmpty,
           !Self.containsTechnicalDetail(message) {
            self.init(category: .described, message: message, technicalDetail: remote.diagnosticCode)
            return
        }
        if Self.isReadableAsIs(error) {
            self = .described(rawDescription)
            return
        }
        guard let category = Self.category(for: error) ?? Self.categoryForUndescribedError(error) else {
            self.init(rawMessage: rawDescription)
            return
        }
        self.init(
            category: category,
            message: Self.message(for: category),
            technicalDetail: Self.technicalDetail(for: error, rawDescription: rawDescription)
        )
    }

    /// 只拿得到字符串的出口（WebSocket 回调、运行时 error 通知等）的兜底翻译。
    ///
    /// 不含协议细节的原文原样保留；含有细节时按关键字归类，并尽量保留「审批失败：」这类
    /// 动作前缀，让用户仍知道是哪一步没有完成。
    init(rawMessage: String) {
        let trimmed = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isConnectionPolicyRejection(trimmed) {
            self.init(category: .policyRejected, message: Self.message(for: .policyRejected), technicalDetail: trimmed)
            return
        }
        guard Self.containsTechnicalDetail(trimmed) else {
            self = .described(trimmed)
            return
        }
        if let split = Self.actionPrefix(in: trimmed),
           !Self.containsTechnicalDetail(split.prefix) {
            let category = Self.category(forRawMessage: split.remainder)
            self.init(
                category: category,
                message: split.prefix + split.separator + Self.message(for: category),
                technicalDetail: trimmed
            )
            return
        }
        let category = Self.category(forRawMessage: trimmed)
        self.init(category: category, message: Self.message(for: category), technicalDetail: trimmed)
    }

    /// 运行时 error 通知（模型服务、agentd 转发的本轮失败原因）。
    ///
    /// 这里的原文描述的是模型侧的失败，不是手机到电脑的链路，不能套用「连不上电脑」之类的
    /// 链路文案。可读的原文（如上下文超限）原样保留；夹带协议细节时只给一句结论，原文进详情。
    init(runtimeFailureMessage: String) {
        let trimmed = runtimeFailureMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        // 运行时原文里的请求地址只对排障有用；App 自己的说明可能带示例地址，所以只在这里算作细节。
        let mentionsURL = trimmed.range(of: "https?://", options: [.regularExpression, .caseInsensitive]) != nil
        guard Self.containsTechnicalDetail(trimmed) || mentionsURL else {
            self = .described(trimmed)
            return
        }
        self.init(category: .unknown, message: L10n.text("ui.error_run_failed"), technicalDetail: trimmed)
    }

    static func message(for category: UserFacingErrorCategory) -> String {
        switch category {
        case .offline:
            return L10n.text("ui.error_offline")
        case .hostUnreachable:
            return L10n.text("ui.error_host_unreachable")
        case .connectionLost:
            return L10n.text("ui.error_connection_lost")
        case .reconnecting:
            return L10n.text("ui.error_reconnecting")
        case .timedOut:
            return L10n.text("ui.error_timed_out")
        case .sessionListUnavailable:
            return L10n.text("ui.error_session_list_unavailable")
        case .authenticationExpired:
            return ConnectionTerminationStatus.credentialsInvalid.message
        case .permissionDenied:
            return L10n.text("ui.error_permission_denied")
        case .unsupported:
            return L10n.text("ui.error_unsupported")
        case .rateLimited:
            return L10n.text("ui.error_rate_limited")
        case .hostError:
            return L10n.text("ui.error_host_error")
        case .rejected:
            return L10n.text("ui.error_rejected")
        case .notFound:
            return L10n.text("ui.error_not_found")
        case .policyRejected:
            return L10n.text("ui.error_connection_policy_rejected")
        case .invalidResponse:
            return L10n.text("ui.error_invalid_response")
        case .outcomeUnknown:
            return L10n.text("ui.error_outcome_unknown")
        case .unknown, .described:
            return L10n.text("ui.error_unknown")
        }
    }

    // MARK: - 结构化错误分类

    /// 自带描述已经是可执行说明的错误（配置地址、允许列表、上游 Codex 不可用等），
    /// 原样展示，不再交给字符串兜底，避免说明里的示例地址被误判为技术细节。
    private static func isReadableAsIs(_ error: Error) -> Bool {
        switch error {
        case AgentAPIError.invalidEndpoint, AgentAPIError.insecurePublicHTTPEndpoint:
            return true
        case CodexAppServerRequestBuilderError.projectNotAllowlisted,
             CodexAppServerRequestBuilderError.pathNotAllowlisted:
            return true
        case CodexAppServerConnectionError.appServer(let appServerError):
            return isUpstreamUnavailable(appServerError)
        case let appServerError as CodexAppServerError:
            return isUpstreamUnavailable(appServerError)
        default:
            return false
        }
    }

    private static func isUpstreamUnavailable(_ error: CodexAppServerError) -> Bool {
        // 上游 Codex 不可用已有专门的可读说明（检查 SSH / Codex App Server）。
        error.data?.objectValue?["reason"]?.stringValue == "codex_upstream_unavailable"
    }

    /// nil 表示该错误自带的描述已经是用户文案（配置错误、业务说明等），交给字符串兜底判断。
    static func category(for error: Error) -> UserFacingErrorCategory? {
        if let pairingError = error as? PairingOnboardingAPIError {
            return category(for: pairingError)
        }
        if let urlError = error as? URLError {
            return category(forURLErrorCode: urlError.code)
        }
        if error is DecodingError {
            return .invalidResponse
        }
        if case CodexAppServerSessionRuntimeError.forkResultUnconfirmed = error {
            return .outcomeUnknown
        }
        if let apiError = error as? AgentAPIError {
            switch apiError {
            case .invalidEndpoint, .insecurePublicHTTPEndpoint:
                return nil
            case .invalidResponse, .decoding:
                return .invalidResponse
            case .credentialsInvalid:
                return .authenticationExpired
            case .server(let status, _):
                return apiError.invalidatesCredentials ? .authenticationExpired : category(forHTTPStatus: status)
            }
        }
        if let connectionError = error as? CodexAppServerConnectionError {
            switch connectionError {
            case .disconnected, .notInitialized:
                return .connectionLost
            case .duplicateRequestID:
                return .unknown
            case .timeout("thread/list", _), .outcomeUnknown("thread/list", _, _):
                return .sessionListUnavailable
            case .timeout:
                return .timedOut
            case .outcomeUnknown:
                return .outcomeUnknown
            case .appServer(let appServerError):
                return category(forJSONRPCCode: appServerError.code)
            case .decoding:
                return .invalidResponse
            case .transport(let underlying):
                if connectionError.invalidatesCredentials {
                    return .authenticationExpired
                }
                return category(for: underlying) ?? .connectionLost
            }
        }
        if let appServerError = error as? CodexAppServerError {
            return category(forJSONRPCCode: appServerError.code)
        }
        if let harnessError = error as? HarnessTransportError {
            return category(forHarnessError: harnessError)
        }
        if let compatibilityError = error as? ProtocolCompatibilityError {
            switch compatibilityError {
            case .serverTooOld:
                return .unsupported
            case .clientTooOld, .invalidServerMetadata:
                return .invalidResponse
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return category(forURLErrorCode: URLError.Code(rawValue: nsError.code))
        }
        return nil
    }

    private static func category(for pairingError: PairingOnboardingAPIError) -> UserFacingErrorCategory {
        // 401 短票失败与配对协商错误绝不归类为已保存主机凭据失效（.authenticationExpired）。
        switch pairingError.code {
        case "pair_ticket_expired", "pair_ticket_invalid", "pair_clock_skew",
             "workspace_confirmation_required", "pair_managed_grant_conflict",
             "pair_managed_entitlement_required", "invalid_request":
            return .rejected
        case "pair_local_forbidden":
            return .permissionDenied
        case "pair_host_unreachable", "tailcat_relay_unreachable":
            return .hostUnreachable
        case "probe_timeout", "command_timeout":
            return .timedOut
        case "tailcat_busy":
            return .hostError
        case "no_enabled_assistant", "pair_token_mismatch", "internal_error", "embedded_binary_missing":
            return .described
        default:
            return .described
        }
    }

    static func category(forHTTPStatus status: Int) -> UserFacingErrorCategory {
        switch status {
        case 401:
            return .authenticationExpired
        case 403:
            return .permissionDenied
        case 404:
            return .notFound
        case 405, 501:
            return .unsupported
        case 408, 504:
            return .timedOut
        case 429:
            return .rateLimited
        case 500...599:
            return .hostError
        case 400...499:
            return .rejected
        default:
            return .unknown
        }
    }

    static func category(forJSONRPCCode code: Int) -> UserFacingErrorCategory {
        switch code {
        case -32601:
            return .unsupported
        case -32700, -32600, -32602:
            return .rejected
        default:
            return .hostError
        }
    }

    private static func category(forURLErrorCode urlErrorCode: URLError.Code) -> UserFacingErrorCategory {
        switch urlErrorCode {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive:
            return .offline
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed,
             .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .clientCertificateRejected, .clientCertificateRequired:
            return .hostUnreachable
        case .networkConnectionLost:
            return .connectionLost
        case .timedOut:
            return .timedOut
        case .userAuthenticationRequired, .userCancelledAuthentication:
            return .authenticationExpired
        case .badServerResponse, .cannotParseResponse, .cannotDecodeContentData,
             .cannotDecodeRawData, .zeroByteResource:
            return .invalidResponse
        default:
            return .unknown
        }
    }

    private static func category(forHarnessError harnessError: HarnessTransportError) -> UserFacingErrorCategory {
        switch harnessError {
        case .unauthorized:
            return .authenticationExpired
        case .rejected, .business:
            return .rejected
        case .server(let status, _):
            return category(forHTTPStatus: status)
        case .malformedResponse:
            return .invalidResponse
        case .notConnected, .closed, .continuityLost:
            return .connectionLost
        case .timedOut:
            return .timedOut
        case .carrier:
            // 中继用 carrier 帧同时传达「上游临时不可用」和「权限 / 协议拒绝」；只有前者值得重连。
            return harnessError.shouldReconnect ? .hostError : .rejected
        case .unsupportedInteraction:
            return .unsupported
        case .unattributedResponse, .cancelled:
            return .unknown
        }
    }

    /// 没有自带说明的 Swift 错误只会得到 Foundation 的兜底句「操作无法完成（X 错误 1。）」，
    /// 该句随系统语言变化，不能靠字符串识别；按「既不是 LocalizedError、也没有本地化描述」判断。
    private static func categoryForUndescribedError(_ error: Error) -> UserFacingErrorCategory? {
        guard !(error is LocalizedError) else {
            return nil
        }
        let nsError = error as NSError
        return nsError.userInfo[NSLocalizedDescriptionKey] == nil ? .unknown : nil
    }

    private static func technicalDetail(for error: Error, rawDescription: String) -> String {
        // 不是 LocalizedError 的 Swift 错误只有「操作无法完成 (X error N.)」这种描述，
        // 补上类型与 case，支持人员才能对上是哪一类失败。
        guard !(error is LocalizedError) else {
            return rawDescription
        }
        let reflected = String(reflecting: error)
        return reflected == rawDescription ? rawDescription : "\(reflected) — \(rawDescription)"
    }

    // MARK: - 电脑端可读原因

    /// 识别 app-server / 适配器结构化认证与通道状态错误（如 B11 未登录），
    /// 避免落入通用 hostError 并误导用户点击「重新连接」。
    private static func structuredAppServerReason(in error: Error) -> String? {
        let appServerError: CodexAppServerError
        switch error {
        case CodexAppServerConnectionError.appServer(let err):
            appServerError = err
        case let err as CodexAppServerError:
            appServerError = err
        default:
            return nil
        }
        let data = appServerError.data?.objectValue
        let code = data?["code"]?.stringValue?.lowercased()
        let bridgeStatus = data?["bridgeStatus"]?.stringValue?.lowercased()
        let loweredMessage = appServerError.message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if code == "agy_adapter_start_failed", appServerError.code == -32081 {
            return L10n.text("ui.workspace_agy_adapter_start_failed")
        }
        if code == "agy_adapter_limit_exceeded", appServerError.code == -32081 {
            return L10n.text("ui.workspace_agy_connection_limit")
        }
        if code == "agy_authentication_required" || bridgeStatus == "agy_signed_out" {
            return L10n.text("ui.runtime_diagnostic_agy_signed_out_message")
        }
        if let bridgeStatus, ["agy_unsupported", "agy_missing", "claude_unsupported"].contains(bridgeStatus) {
            let cliVersion = data?["cliVersion"]?.stringValue
            let minimumCLIVersion = data?["minimumCLIVersion"]?.stringValue ?? data?["minimumVersion"]?.stringValue
            let diagnostic = RuntimeChannelDiagnostic(
                provider: bridgeStatus.hasPrefix("claude") ? "claude" : "agy",
                status: bridgeStatus,
                cliVersion: cliVersion,
                minimumCLIVersion: minimumCLIVersion,
                lastProbeError: appServerError.message,
                fix: data?["fix"]?.stringValue
            )
            return diagnostic.localizedMessage
        }
        if loweredMessage.contains("authentication required") {
            return L10n.text("ui.error_runtime_authentication_required")
        }
        if code == "agy_adapter_unavailable", appServerError.code == -32081 {
            return L10n.text("ui.workspace_agy_connection_failed")
        }
        return nil
    }

    /// 可以直接展示给用户的电脑端原因。只收白名单内的类别（模型账号登录态等需要用户在电脑上
    /// 处理的事），并排除协议细节和 HTTP 通用短语；其余原因仍只进详情。
    static func readableServerReason(in error: Error) -> String? {
        let candidate: String?
        switch error {
        case AgentAPIError.server(let status, let message) where status != 401:
            candidate = message
        case CodexAppServerConnectionError.appServer(let appServerError):
            candidate = appServerError.message
        case let appServerError as CodexAppServerError:
            candidate = appServerError.message
        default:
            candidate = nil
        }
        guard let reason = candidate.flatMap(presentableComputerReason),
              matchesReadableReasonAllowlist(reason) else {
            return nil
        }
        return reason
    }

    /// 电脑端原文能否直接上主界面的统一门槛：单行、不超过 240 字、不是 HTML 错误页、
    /// 没有协议细节、地址、路径、主机名或凭据，也不是访问码失效；非中文界面不显示中文原文。
    /// 通过时返回去掉首尾空白的原文。
    static func presentableComputerReason(_ text: String) -> String? {
        let reason = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty,
              reason.count <= 240,
              !reason.contains("\n"),
              !reason.contains("<"),
              !containsTechnicalDetail(reason),
              !containsSensitiveDetail(reason),
              !isCredentialRejectionReason(reason) else {
            return nil
        }
        // 原因是电脑端写的，没有随 App 语言本地化；非中文界面遇到中文原因时退回分类文案。
        if !interfaceIsChinese, reason.range(of: "\\p{Han}", options: .regularExpression) != nil {
            return nil
        }
        return reason
    }

    /// 白名单：只有这些需要用户自己处理的原因才会进入正文。英文按整词匹配，
    /// 避免「catalog in」「design in」这类子串误中。
    private static let readableReasonAllowlist: [NSRegularExpression] = [
        "\\b(?:codex|claude(?: auth)?) login\\b",
        "\\bnot logged in\\b",
        "\\blog ?in (?:again|first|to)\\b",
        "\\bplease (?:log|sign) in\\b",
        "\\bsign in (?:again|first|to)\\b",
        "登录"
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static func matchesReadableReasonAllowlist(_ reason: String) -> Bool {
        let range = NSRange(reason.startIndex..., in: reason)
        return readableReasonAllowlist.contains { $0.firstMatch(in: reason, options: [], range: range) != nil }
    }

    /// 上主界面的原文不能带地址、路径、主机名或疑似凭据；命中任意一项时退回分类文案，原文只留在详情。
    /// 规则刻意从严：宁可多退回分类文案，也不把电脑上的路径、地址或凭据铺到主界面。
    private static let sensitiveDetailPatterns: [NSRegularExpression] = [
        // 任意协议地址。
        "[a-z][a-z0-9+.-]*://",
        // 路径：斜杠前是开头或任何非单词字符（含全角标点、等号），斜杠后任意非空白字符（含中文目录）。
        "(?:^|[^A-Za-z0-9_/])(?:~|\\.{1,2})?/[^\\s/]",
        // Windows 盘符路径、UNC 路径与不带盘符的反斜杠路径。
        "\\b[A-Za-z]:[\\\\/]",
        "\\\\\\\\[A-Za-z0-9_.-]+",
        "\\\\[A-Za-z][^\\s\\\\]*\\\\",
        // IPv4；IPv6 必须含「::」或十六进制字母，避免把 12:30:45 这类时间当成地址。
        "\\b\\d{1,3}(?:\\.\\d{1,3}){3}\\b",
        "(?<![\\w:])(?=[0-9a-f:]*(?:::|[a-f][0-9a-f]*:|:[0-9a-f]*[a-f]))[0-9a-f]{0,4}(?::[0-9a-f]{0,4}){2,7}(?![\\w:])",
        // 主机名：任何「名字.字母后缀」、主机部分含字母的 host:port、localhost、ssh 输出里的 host / port。
        "\\b[a-z0-9-]+(?:\\.[a-z0-9-]+)*\\.[a-z]{2,}\\b",
        "\\b(?=[a-z0-9.-]*[a-z])[a-z0-9.-]+:\\d{2,5}\\b",
        "\\blocalhost\\b",
        "\\bhostname\\s+\\S+",
        // 「host 名字」只在名字像主机名（含数字、点或连字符）时算，避免误伤「on this host first」。
        "\\bhost\\s+[A-Za-z0-9_]*[.0-9-][A-Za-z0-9_.-]*",
        "\\b(?:for|by) user\\s+\\S+",
        // 账号与无后缀的局域网主机名（build-mac、mac-mini）。
        "\\bdenied to\\s+\\S+",
        "\\b[a-z0-9]+(?:-[a-z0-9]+)*-(?:mac|mini|pc|host|server|desktop|laptop|nas|box)\\b",
        "\\b(?:mac|mini|imac|macbook)-[a-z0-9-]+\\b",
        "(?:^|\\s)@[A-Za-z0-9_-]+",
        // 邮箱。
        "[^\\s@]+@[^\\s@]+",
        // 凭据：常见前缀、关键字本身、中文凭据词、全半角赋值、关键字后紧跟的短值、Basic / Bearer。
        "\\b(?:sk|ghp|gho|ghs|ghu|github_pat|glpat|xox[a-z])[-_][A-Za-z0-9_-]{4,}",
        "\\b(?:bearer|token|secret|password|passwd|pwd|api[\\s_-]?key|access[_-]?key|cookie|session[_-]?id)\\b",
        "(?:密码|口令|令牌|密钥|凭据|凭证|验证码|配对码)",
        "\\b[A-Za-z_][A-Za-z0-9_.-]*\\s*[=＝]\\s*\\S",
        "\\b(?:key|auth|authorization|credential|pass|passwd|password|pwd|token|secret)s?\\s*[:：]\\s*\\S",
        "\\b(?:key|pass|password|token|secret)\\s+[A-Za-z0-9_-]*\\d[A-Za-z0-9_-]*\\b",
        "\\b(?:basic|bearer)\\s+[A-Za-z0-9+/=._-]{6,}",
        // 长串或字母数字混排串（疑似 Token / ID）。
        "\\b[A-Za-z0-9_\\-]{24,}\\b",
        "\\b(?=[A-Za-z0-9_-]*\\d)(?=[A-Za-z0-9_-]*[A-Za-z])[A-Za-z0-9_-]{12,}\\b"
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func containsSensitiveDetail(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return sensitiveDetailPatterns.contains { $0.firstMatch(in: text, options: [], range: range) != nil }
    }

    /// 当前界面语言是否为中文：以分类文案自身是否含汉字为准，与 L10n 的实际取值保持一致。
    private static var interfaceIsChinese: Bool {
        message(for: .unknown).range(of: "\\p{Han}", options: .regularExpression) != nil
    }

    /// 访问码失效有专门的重新配对流程，不能被电脑端的原始说法替换掉。
    private static func isCredentialRejectionReason(_ reason: String) -> Bool {
        AgentAPIError.isCredentialRejection(status: 403, message: reason, authenticationChallenge: nil)
    }

    /// 连接被电脑端策略拒绝。只认 App 自己拼出的那句固定说法（中英两种界面语言的模板前缀），
    /// 不按「policy / 策略」关键字猜：沙箱策略、审批策略等参数错误也会带这些词，却不是连接被拒。
    static func isConnectionPolicyRejection(_ text: String) -> Bool {
        let key = "ui.the_connection_was_rejected_by_server_policy_and"
        return [AppLanguage.english, .simplifiedChinese].contains { language in
            let template = L10n.text(key, language: language)
            guard let placeholder = template.range(of: "%@") else {
                return false
            }
            let prefix = String(template[..<placeholder.lowerBound])
            return !prefix.isEmpty && text.hasPrefix(prefix)
        }
    }

    // MARK: - 字符串兜底分类

    private static let technicalMarkers: [NSRegularExpression] = [
        "websocket",
        "json-?rpc",
        "app-server",
        "\\bagentd\\b",
        "\\bhttp\\s*\\d{3}\\b",
        "decodingerror",
        "keynotfound",
        "typemismatch",
        "valuenotfound",
        "datacorrupted",
        "nsurlerrordomain",
        "error domain=",
        "-32[0-7]\\d{2}\\b",
        "request id",
        "\\b(?:thread|turn|model|review|account)/[a-z]+",
        // Foundation 对非 LocalizedError 的默认描述：英文「…(Module.Type error 1.)」与
        // 中文「…（Module.Type错误1。）」。中文写成转义，避免被当作界面文案。
        "\\([\\w.]+ error -?\\d+\\.\\)",
        "\\uFF08[\\w.]+\\u9519\\u8BEF-?\\d+\\u3002\\uFF09"
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    static func containsTechnicalDetail(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return technicalMarkers.contains { $0.firstMatch(in: text, options: [], range: range) != nil }
    }

    static func category(forRawMessage text: String) -> UserFacingErrorCategory {
        let lowered = text.lowercased()
        func containsAny(_ needles: [String]) -> Bool {
            needles.contains { lowered.contains($0) }
        }
        let reconnectStopped = containsAny(["已停止", "stopped"])
        if !reconnectStopped, containsAny(["重连", "重新接入", "正在连接", "reconnect", "is connecting"]) {
            return .reconnecting
        }
        if containsAny(["超时", "timed out", "timeout"]) {
            return .timedOut
        }
        if let status = firstCapturedInt(in: text, pattern: "\\bhttp\\s*(\\d{3})\\b") {
            return category(forHTTPStatus: status)
        }
        if let code = firstCapturedInt(in: text, pattern: "(-32[0-7]\\d{2})\\b") {
            return category(forJSONRPCCode: code)
        }
        if containsAny(["未连接", "断开", "not connected", "disconnected", "connection was lost", "connection lost", "传输失败", "transfer failed"]) {
            return .connectionLost
        }
        if containsAny(["解析", "parsing", "failed to parse", "decodingerror", "keynotfound", "typemismatch", "valuenotfound", "datacorrupted", "invalid response", "无效响应"]) {
            return .invalidResponse
        }
        if containsAny(["不支持", "not support", "unsupported", "method not found"]) {
            return .unsupported
        }
        return .unknown
    }

    private static func firstCapturedInt(in text: String, pattern: String) -> Int? {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = expression.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(text[range])
    }

    /// 拆出「审批失败：」「Approval failed: 」这类短动作前缀。前缀过长时更像一整句说明，
    /// 不拆，避免把半句话当成标题。
    private static func actionPrefix(in text: String) -> (prefix: String, separator: String, remainder: String)? {
        let candidates = ["：", ": "].compactMap { separator -> (String.Index, String)? in
            text.range(of: separator).map { ($0.lowerBound, separator) }
        }
        guard let (index, separator) = candidates.min(by: { $0.0 < $1.0 }) else {
            return nil
        }
        let prefix = String(text[..<index]).trimmingCharacters(in: .whitespaces)
        let remainder = String(text[text.index(index, offsetBy: separator.count)...])
        guard !prefix.isEmpty, prefix.count <= 32, !remainder.isEmpty else {
            return nil
        }
        return (prefix, separator, remainder)
    }
}
