import Foundation

/// agentd 的锁屏审批接口。
///
/// 这里只传 device_id、不透明 Ticket 与一次性 action_id；Device Token 从不经过
/// agentd，会话内容也从不经过 Provider。
struct PushStatusResponse: Decodable, Equatable {
    let enabled: Bool
    let providerConfigured: Bool
    let providerURL: String?
    let environment: String?
    let profileID: String?
    let actionableKinds: [String]?
    let devices: [PushDeviceSummary]?
    /// 支持 `/api/push/live-activities` 的 agentd 才回报 true（#830）；旧版缺字段。
    let liveActivity: Bool?
    let supportsTerminalOnly: Bool?
    let supportsRegistrationV2: Bool?
    let codexObservation: CodexObservation?

    struct CodexObservation: Decodable, Equatable {
        let mode: String
        let reason: String?
    }
    /// 这台 Mac 的 4 位匿名标签，与 Live Activity 的 attributes.hostTag 一致。
    let hostTag: String?

    enum CodingKeys: String, CodingKey {
        case enabled
        case providerConfigured = "provider_configured"
        case providerURL = "provider_url"
        case environment
        case profileID = "profile_id"
        case actionableKinds = "actionable_kinds"
        case devices
        case supportsRegistrationV2 = "supports_registration_v2"
        case codexObservation = "codex_observation"
        case supportsTerminalOnly = "supports_terminal_only"
        case liveActivity = "live_activity"
        case hostTag = "host_tag"
    }
}

struct PushDeviceSummary: Decodable, Equatable {
    let deviceID: String
    let platform: String?
    let expiresAt: String?
    let needsRefresh: Bool?
    let terminalOnly: Bool?
    let supportsDeepSeekMessages: Bool?
    let status: String?
    let reason: String?
    let registrationVersion: Int64?
    let operationID: String?
    let liveActivityStart: Bool?
    let liveActivityUpdate: Bool?

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case platform
        case expiresAt = "expires_at"
        case needsRefresh = "needs_refresh"
        case terminalOnly = "terminal_only"
        case supportsDeepSeekMessages = "supports_deepseek_messages"
        case status, reason
        case registrationVersion = "registration_version"
        case operationID = "operation_id"
        case liveActivityStart = "live_activity_start"
        case liveActivityUpdate = "live_activity_update"
    }
}

/// Live Activity 票据的两种用途（#830）：push-to-start 与单个活动的更新。
enum LiveActivityTicketKind: String, Codable, Equatable {
    case start
    case update

    /// 推送服务签发 Ticket 时的 `kind`。
    var providerKind: PushProviderClient.TicketKind {
        switch self {
        case .start: return .activityStart
        case .update: return .activityUpdate
        }
    }
}

struct LiveActivityRegistrationResponse: Decodable, Equatable {
    let deviceID: String
    let kind: String
    let expiresAt: String

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case kind
        case expiresAt = "expires_at"
    }
}

struct PushDeviceRegistrationResponse: Decodable, Equatable {
    let deviceID: String
    let expiresAt: String
    let needsRefresh: Bool
    let terminalOnly: Bool?
    let supportsDeepSeekMessages: Bool?

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case expiresAt = "expires_at"
        case needsRefresh = "needs_refresh"
        case terminalOnly = "terminal_only"
        case supportsDeepSeekMessages = "supports_deepseek_messages"
    }
}

/// 决策结果刻意区分「已处理」「冲突」「已过期」「未知」。UI 必须如实展示这些
/// 状态——把超时或冲突显示成成功，比不显示更危险。
struct PushDecisionResponse: Decodable, Equatable {
    let outcome: String?
    let state: String?
    let decision: String?
    let runtime: String?
    let reason: String?
}

/// 只有轮次也有意义：电脑已确认本次可读，手机可以据此区分本轮与上次的回复。
struct NotificationResultPreview: Codable, Equatable, Sendable {
    let turnID: String
    let itemID: String?
    let text: String?

    enum CodingKeys: String, CodingKey {
        case turnID = "turn_id"
        case itemID = "item_id"
        case text
    }

    var isValid: Bool {
        guard Self.validID(turnID) else { return false }
        if itemID == nil && text == nil { return true }
        guard let itemID, Self.validID(itemID), let text, text.utf8.count <= 32 * 1024 else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 512 && id == id.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// agentd 的通知定位响应。它只用于打开会话，不携带也不恢复任何审批执行资格。
/// 新字段全部可选：旧版 agentd 不返回时仍按 runtime / thread_id / project_id 定位。
struct PushActionRouteResponse: Decodable, Equatable {
	let runtime: String
	let threadID: String
	let projectID: String
	/// 网关作用域 ID（项目根为项目 ID，worktree / 浏览目录为 ws_ 前缀）。
	let scopeID: String?
	/// 线程真实工作目录；仅经 Bearer 鉴权的定位接口返回，不进入推送载荷。
	let cwd: String?
	/// "message" 或 "approval"。
	let kind: String?
	/// 审批句柄状态（pending / approved / rejected / expired / revoked / unknown）；消息路由为空。
	let state: String?
	/// agentd 是否已为当前 runtime 重新登记该线程的网关授权，允许随后直接 thread/read。
	let threadAuthorized: Bool?
	let resultPreview: NotificationResultPreview?

	init(from decoder: Decoder) throws {
		let values = try decoder.container(keyedBy: CodingKeys.self)
		self.init(
			runtime: try values.decode(String.self, forKey: .runtime),
			threadID: try values.decode(String.self, forKey: .threadID),
			projectID: try values.decode(String.self, forKey: .projectID),
			scopeID: try values.decodeIfPresent(String.self, forKey: .scopeID),
			cwd: try values.decodeIfPresent(String.self, forKey: .cwd),
			kind: try values.decodeIfPresent(String.self, forKey: .kind),
			state: try values.decodeIfPresent(String.self, forKey: .state),
			threadAuthorized: try values.decodeIfPresent(Bool.self, forKey: .threadAuthorized),
			resultPreview: try? values.decode(NotificationResultPreview.self, forKey: .resultPreview)
		)
	}

	init(
		runtime: String,
		threadID: String,
		projectID: String,
		scopeID: String? = nil,
		cwd: String? = nil,
		kind: String? = nil,
		state: String? = nil,
		threadAuthorized: Bool? = nil,
		resultPreview: NotificationResultPreview? = nil
	) {
		self.runtime = runtime
		self.threadID = threadID
		self.projectID = projectID
		self.scopeID = scopeID
		self.cwd = cwd
		self.kind = kind
		self.state = state
		self.threadAuthorized = threadAuthorized
		self.resultPreview = threadAuthorized == true && kind == "message" && resultPreview?.isValid == true
			? resultPreview : nil
	}

	enum CodingKeys: String, CodingKey {
		case runtime
		case threadID = "thread_id"
		case projectID = "project_id"
		case scopeID = "scope_id"
		case cwd
		case kind
		case state
		case threadAuthorized = "thread_authorized"
		case resultPreview = "result_preview"
	}
}

extension PushActionRouteResponse {
    func matches(_ notification: LockScreenApprovalNotification, requireAuthorization: Bool) -> Bool {
        let message = notification.event.isMessage
        guard runtime == notification.runtime.rawValue, !threadID.isEmpty,
              kind == (message ? "message" : "approval") || (!requireAuthorization && kind == nil),
              threadAuthorized == true || (!requireAuthorization && threadAuthorized == nil) else { return false }
        let tag = message ? NotificationSessionTag.messageTag(threadID: threadID)
            : NotificationSessionTag.approvalTag(threadID: threadID)
        return tag == notification.sessionTag
    }
}
