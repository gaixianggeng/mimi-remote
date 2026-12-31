import Combine
import Foundation
import SwiftUI
import UserNotifications

#if canImport(UIKit)
import UIKit
#endif

/// 锁屏审批提醒的客户端协调器。
///
/// 用户偏好默认开启，注册状态单独维护。官方服务直接使用系统授权；
/// 自定义服务仍需信任具体地址，地址变更后不能静默注册。
@MainActor
final class LockScreenApprovalStore: ObservableObject {
    enum Status: Equatable {
        /// 用户没开，或者关掉了。
        case off
        /// 这台 agentd 没有配置推送服务，功能不可用。
        case unavailableOnHost
        /// 用户开了，但系统通知权限被拒；不能谎称锁屏提醒已生效。
        case notificationsDenied
        case permissionRequired
        case hostUpdateRequired
        /// 正在注册或刷新 Ticket。
        case registering
        case active(expiresAt: Date)
        case failed(message: String)
        /// 绑定还在另一台电脑上，而那台电脑联系不上（档案已删、已重装、离线或
        /// Token 被拒）。旧绑定原样保留；UI 据此提供“直接换绑到这台电脑”的出口。
        case previousHostUnavailable
    }

    private enum BindingError: LocalizedError {
        case previousClientUnavailable
        case previousProviderUnavailable
		case providerChanged
		/// 旧 agentd 的注销请求失败。无论是 401、404 还是网络错误，对用户来说都是
		/// “旧电脑联系不上”；具体原因不影响下一步（Provider 撤销后换绑）。
		case previousHostUnreachable
		/// 换绑或关闭时 Provider 没能撤销旧 Ticket；旧绑定必须原样保留。
		case previousBindingRevokeFailed

        var errorDescription: String? {
			switch self {
			case .providerChanged:
				return L10n.text("ui.push_consent_required")
			case .previousClientUnavailable, .previousHostUnreachable:
                return L10n.text("ui.push_previous_host_unavailable")
			case .previousBindingRevokeFailed:
				return L10n.text("ui.push_previous_binding_revoke_failed")
            case .previousProviderUnavailable:
				return L10n.text("ui.push_approval_result_unknown")
			}
        }
    }

	/// 测试需要替换 Provider 与系统通知授权：前者用 URLProtocol 桩，后者不能真的弹
	/// 系统对话框。生产路径保持默认值。
	typealias ProviderClientFactory = (String) -> PushProviderClient
	typealias NotificationAuthorizationRequest = () async throws -> Bool

	private enum Key {
        static let enabled = "lockScreenApproval.enabled"
        static let pendingLegacyRemoval = "messageNotifications.pendingLegacyRemoval"
        static let deviceID = "lockScreenApproval.deviceID"
        static let installation = "lockScreenApproval.installation"
        static let consentedHost = "lockScreenApproval.consentedHost"
		static let consentedProviderURL = "lockScreenApproval.consentedProviderURL"
		static let ticketExpiresAt = "lockScreenApproval.ticketExpiresAt"
		static let registeredProfileID = "lockScreenApproval.registeredProfileID"
		static let registeredProviderURL = "lockScreenApproval.registeredProviderURL"
		static let deviceTokenFingerprint = "lockScreenApproval.deviceTokenFingerprint"
		static let registrationNeedsRepair = "messageNotifications.registrationNeedsRepair"
    }

	private struct HostSupport {
        let registrationV2: Bool
        let tag: String?
        let needsReissue: Bool
        let observationLimited: Bool
		let enabled: Bool
		let providerBaseURL: String?
		let providerHost: String?
		let providerIsOfficial: Bool
		let needsHostUpdate: Bool
		let registeredDeviceTerminalOnly: Bool?
		let registeredDeviceSupportsDeepSeekMessages: Bool?

		/// 本机设备在这台 agentd 上的登记缺少当前 App 已支持的推送能力。nil 表示旧
		/// agentd 不回报该字段，补登记也无从生效，等它升级。
		var registeredDeviceNeedsCapabilityRefresh: Bool {
			registeredDeviceTerminalOnly == false
				|| registeredDeviceSupportsDeepSeekMessages == false
		}
	}

	private struct IdentityResolution {
		let identity: PushInstallationIdentity
		let resetCopiedBinding: Bool
	}

    @Published private(set) var notificationProfileIDs = Set<String>()
    @Published private(set) var sourceWarnings = [String: String]()
    @Published private(set) var tokenRevision = 0
    let resultCache: NotificationResultCache
    /// v2 来源成功写入远端登记后发送 profileID，供实时活动协调器及时补检该来源的远端票据。
    let sourceRegistrationDidWrite = PassthroughSubject<String, Never>()
    private var sources: PushSourceRegistry?
    private var preferenceGeneration = 0
    private var checked = [String: Date]()
    private var lastAuthorization: UNAuthorizationStatus?
    private var forgotten = Set<String>()

    @Published private(set) var status: Status = .off
	@Published private(set) var notificationsEnabled: Bool
	@Published private var hostSupportByProfileID: [String: HostSupport] = [:]
    /// 最近一次锁屏决策的结果。UI 必须如实展示冲突、过期与未知，
    /// 把超时显示成成功比不显示更危险。
    @Published private(set) var lastDecisionMessage: String?

    private let defaults: UserDefaults
    private let center: UNUserNotificationCenter
    private let ticketStore: PushTicketStore
    private let environment: PushEnvironment
	/// 关闭提醒时同步删除 App Group 里的会话标题缓存（gh-418）；功能关掉后
	/// 设备上不该留着一份没有用途的标题副本。测试可注入替身。
	private let clearNotificationTitleCache: () -> Void
	private let providerClientFactory: ProviderClientFactory
	private let requestAuthorization: NotificationAuthorizationRequest
	private let permissionUndetermined: () async -> Bool
	private let identityStore: PushInstallationIdentityStore
    private var identity: PushInstallationIdentity?
	private var deviceTokenContinuations: [CheckedContinuation<String, Error>] = []
	private var cachedDeviceToken: String?
	// MainActor 会在 await 期间重入。注册、Profile 切换和关闭必须经过同一条队列，
	// 避免旧 enable 在 disable 完成后又把远端和本地状态写回 enabled。
	private var bindingOperationInFlight = false
	private var bindingOperationWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        defaults: UserDefaults = .standard,
        center: UNUserNotificationCenter = .current(),
        ticketStore: PushTicketStore = PushTicketStore(),
		identityStore: PushInstallationIdentityStore = PushInstallationIdentityStore(),
        environment: PushEnvironment = .current(),
        resultCache: NotificationResultCache = NotificationResultCache(),
		clearNotificationTitleCache: @escaping () -> Void = { NotificationTitleCacheWriter.clear() },
		providerClientFactory: @escaping ProviderClientFactory = { PushProviderClient(baseURL: $0) },
		permissionUndetermined: (() async -> Bool)? = nil,
		requestAuthorization: NotificationAuthorizationRequest? = nil
    ) {
        self.defaults = defaults
        self.center = center
        self.ticketStore = ticketStore
        self.environment = environment
        self.resultCache = resultCache
		self.notificationsEnabled = MessageNotificationPreferences.migrate(in: defaults)
		self.clearNotificationTitleCache = clearNotificationTitleCache
		self.providerClientFactory = providerClientFactory
		self.permissionUndetermined = permissionUndetermined ?? {
			guard requestAuthorization == nil else { return false }
			return await center.notificationSettings().authorizationStatus == .notDetermined
		}
		self.requestAuthorization = requestAuthorization ?? {
			try await NotificationAuthorizationController.shared.authorize(requestIfNeeded: false)
		}
        self.identityStore = identityStore
        restoreIdentityIfNeeded()
    }

    private func restoreIdentityIfNeeded() {
        guard identity == nil else { return }
		do {
			let resolution = try Self.resolveIdentity(
				defaults: defaults,
				ticketStore: ticketStore,
				identityStore: identityStore
			)
			identity = resolution.identity
			if resolution.resetCopiedBinding {
				Self.resetCopiedBinding(in: defaults)
			}
			defaults.removeObject(forKey: Key.deviceID)
			defaults.removeObject(forKey: Key.installation)
			if ticketStore.load() != nil {
				Self.migrateLegacyConsentForCurrentBinding(in: defaults)
			}
		} catch {
			// Keychain 读取失败时保持旧状态，且绝不生成临时身份去覆盖远端注册。
			identity = nil
			status = .failed(message: L10n.text("ui.push_approval_result_unknown"))
		}
        if let identity {
            sources = PushSourceRegistry(defaults: defaults, tickets: ticketStore,
                                         identity: identity, provider: providerClientFactory)
            publishSources()
        }
        if identity != nil,
		   isEnabled,
		   let expiry = defaults.object(forKey: Key.ticketExpiresAt) as? Date,
		   expiry > Date() {
            status = .active(expiresAt: expiry)
        }
    }

    private var pendingLegacyRemoval: String? {
        guard let id = registeredProfileID, defaults.string(forKey: Key.pendingLegacyRemoval) == id else { return nil }
        return id
    }

    var isEnabled: Bool {
        (defaults.bool(forKey: Key.enabled) && pendingLegacyRemoval == nil) || !(sources?.enabled.isEmpty ?? true)
    }

    func isEnabled(for profileID: String?) -> Bool {
        guard isEnabled, let profileID, profileID != pendingLegacyRemoval else { return false }
		if sources?.enabled.contains(profileID) == true { return notificationsEnabled }
        guard registeredProfileID == profileID else { return false }
		guard hostSupport(for: profileID) != nil else { return true }
		return registeredProviderMatchesCurrentProvider(for: profileID)
    }

	/// 同意绑定规范化后的完整 Provider URL。即使 host 相同，端口或路径改变也要重来。
	func hasConsented(for profileID: String?) -> Bool {
		guard let profileID, let providerURL = hostSupport(for: profileID)?.providerBaseURL else { return false }
		return providerIsOfficial(for: profileID)
			|| defaults.string(forKey: consentKey(profileID)) == providerURL
            || (registeredProfileID == profileID && defaults.string(forKey: Key.consentedProviderURL) == providerURL)
	}

	/// 不等待网络就保存用户意愿，本地通知和并发注册均读取同一个选择。
	func setNotificationsEnabled(_ enabled: Bool) {
		if notificationsEnabled != enabled { preferenceGeneration &+= 1 }
        defaults.set(enabled, forKey: MessageNotificationPreferences.key)
		notificationsEnabled = enabled
        if !enabled {
            resultCache.clear()
            for id in sources?.index.keys.map({ $0 }) ?? [] { sources?.markRemoving(id) }
            sourceWarnings.removeAll()
        }
        publishSources()
		if !enabled {
			clearNotificationTitleCache()
			// 本地待发通知立即开始清理；回调重新读取偏好，避免清理后来重新开启的通知。
			center.getPendingNotificationRequests { [center, defaults] requests in
				guard !MessageNotificationPreferences.isEnabled(in: defaults) else { return }
				center.removePendingNotificationRequests(withIdentifiers: requests.map(\.identifier)
					.filter(UserNotificationSessionReminderScheduler.isRuntimeNotificationID))
			}
			// APNs 没有回调时也必须让关闭操作能进入串行队列。
			handleDeviceTokenFailure(CancellationError())
		}
	}

	var hasPendingDisable: Bool { !notificationsEnabled && (registeredProfileID != nil || sources?.index.isEmpty == false) }

	var notificationStatusDescription: String {
		if hasPendingDisable || pendingLegacyRemoval != nil { return L10n.text("ui.push_disable_incomplete") }
		guard notificationsEnabled else { return L10n.text("ui.push_status_off") }
        if !sourceWarnings.isEmpty && !notificationProfileIDs.isEmpty { return L10n.text("ui.push_partial") }
        if !notificationProfileIDs.isEmpty, status == .off { return L10n.text("ui.push_status_on") }
		switch status {
		case .active: return L10n.text("ui.push_status_on")
		case .permissionRequired: return L10n.text("ui.push_permission_required")
		case .hostUpdateRequired: return L10n.text("ui.push_update_host")
		case .notificationsDenied: return L10n.text("ui.push_status_notifications_denied")
		case .registering: return L10n.text("ui.push_status_registering")
		case .unavailableOnHost: return L10n.text("ui.push_status_unavailable_on_host")
		case .previousHostUnavailable: return L10n.text("ui.push_previous_host_unavailable")
		case .off: return L10n.text("ui.push_status_waiting")
		case .failed: return L10n.text("ui.push_status_unavailable")
		}
	}

    /// 只有经认证的来源才可加入多机登记。旧主机维持原有的单来源兼容模式。
    func synchronize(client: AgentAPIClient, profileID: String, expectedTag: String? = nil,
                     secondary: Bool = false) async {
        await withBindingOperation {
            guard !forgotten.contains(profileID), profileID != pendingLegacyRemoval, !Task.isCancelled else { return }
            restoreIdentityIfNeeded()
            guard identity != nil else { return }
            let previousStatus = status
            defer {
                publishSources()
                if secondary { status = previousStatus }
            }
			if !notificationsEnabled {
				await clearOffStateArtifacts()
				await performDisable(client: client, profileID: profileID, previousHostUnavailable: false)
				return
			}
            guard expectedTag != nil || registeredProfileID == nil || registeredProfileID == profileID else { return }
            await refreshHostSupport(client: client, profileID: profileID)
            guard notificationsEnabled, !Task.isCancelled, !forgotten.contains(profileID) else { return }
            guard let support = hostSupport(for: profileID) else {
                sourceWarnings[profileID] = "ui.push_status_unavailable"
                return
            }
            if let expectedTag, support.tag != expectedTag {
                sourceWarnings[profileID] = "ui.push_source_changed"
                markRegistrationFailed()
                return
            }
            if !support.registrationV2 && (sources?.index[profileID] != nil ||
                (registeredProfileID != profileID && (secondary || registeredProfileID != nil || sources?.index.isEmpty == false))) {
                status = .hostUpdateRequired
                sourceWarnings[profileID] = "ui.push_update_host"
                return
            }
            checked[profileID] = Date()
            sourceWarnings[profileID] = nil
			if hostSupport(for: profileID)?.needsHostUpdate == true {
				// 仅暂停旧电脑的投递。保留绑定归属，避免切换工作台时自动换绑。
				if registeredProfileID == profileID, defaults.bool(forKey: Key.enabled) {
					guard let identity else { markRegistrationFailed(); return }
					do {
						try await client.unregisterPushDevice(deviceID: identity.deviceID)
						defaults.set(false, forKey: Key.enabled)
						defaults.set(true, forKey: Key.registrationNeedsRepair)
                        if sources?.enabled.isEmpty != false { await clearOffStateArtifacts() }
					} catch {
						markRegistrationFailed()
						return
					}
				}
                sourceWarnings[profileID] = "ui.push_update_host"
                status = .hostUpdateRequired
                return
			}
			guard hostSupportsPush(for: profileID) else {
                sourceWarnings[profileID] = "ui.push_status_unavailable_on_host"
                status = .unavailableOnHost
                return
			}
			guard hasConsented(for: profileID) else {
                sourceWarnings[profileID] = "ui.push_consent_required"
                status = .failed(message: L10n.text("ui.push_consent_required"))
                return
			}
			if await permissionUndetermined() {
				status = .permissionRequired
				return
			}
			do {
				guard try await requestNotificationAuthorization() else {
					status = .notificationsDenied
					return
				}
			} catch {
				markRegistrationFailed()
				return
			}
			guard notificationsEnabled else { return }
            if support.observationLimited { sourceWarnings[profileID] = "ui.push_online_only" }
            if support.registrationV2 {
                guard let expectedTag else { markRegistrationFailed(); return }
                await synchronizeSource(client, id: profileID, tag: expectedTag)
                return
            }
            if defaults.bool(forKey: Key.enabled), !support.needsReissue,
               !defaults.bool(forKey: Key.registrationNeedsRepair),
			   registeredProviderMatchesCurrentProvider(for: profileID),
			   // 冷启动的 APNs 回调可能早于主机配置查询；不能用旧 Token 的有效期跳过补注册。
			   cachedDeviceToken.map({ defaults.string(forKey: Key.deviceTokenFingerprint)
				   == Self.deviceTokenFingerprint($0) }) ?? true,
			   let expiry = defaults.object(forKey: Key.ticketExpiresAt) as? Date,
			   expiry.timeIntervalSinceNow >= 7 * 24 * 60 * 60,
			   case .active = status {
				// App 升级后复用有效 Ticket 补登记能力；旧 agentd 未返回字段时等待其升级。
				if hostSupport(for: profileID)?.registeredDeviceNeedsCapabilityRefresh == true {
					do {
						guard let ticket = try ticketStore.loadRequired() else { throw AgentAPIError.invalidResponse }
						_ = try await client.registerPushDevice(
							deviceID: deviceID, ticket: ticket,
							expiresAt: expiry, platform: Self.currentPlatform
						)
					} catch {
						status = .failed(message: L10n.text("ui.push_status_unavailable"))
						return
					}
				}
				registerNotificationInfrastructure()
				return
			}
			await performEnableUntilCurrentDeviceToken(
				client: client, profileID: profileID, providerURL: nil,
				previousClient: nil, previousClientProfileID: nil
			)
		}
	}

	/// 仅供用户点按会话引导或设置操作。冷启动、重连、Token 刷新只查询权限。
	func requestPermissionIfNeeded() async {
		guard notificationsEnabled, await permissionUndetermined(),
		      UIApplication.shared.applicationState == .active else { return }
		do {
			let allowed = try await NotificationAuthorizationController.shared.authorize(requestIfNeeded: true)
			guard notificationsEnabled else { return }
			status = allowed ? .registering : .notificationsDenied
		} catch {
			markRegistrationFailed()
		}
	}

	func hostSupportsPush(for profileID: String?) -> Bool {
		hostSupport(for: profileID)?.enabled == true
	}

	func providerHost(for profileID: String?) -> String? {
		hostSupport(for: profileID)?.providerHost
	}

	func providerIsOfficial(for profileID: String?) -> Bool {
		hostSupport(for: profileID)?.providerIsOfficial == true
	}

	var deviceID: String { identity?.deviceID ?? "" }
	var installationID: String { identity?.installationID ?? "" }
	var registeredProfileID: String? { defaults.string(forKey: Key.registeredProfileID) }
	var registeredProviderURL: String? {
		Self.normalizedProviderURL(defaults.string(forKey: Key.registeredProviderURL))
	}

    // MARK: - 状态刷新

    /// 读取这台 agentd 是否开启并配置了推送服务。这一步不发送任何设备信息。
	func refreshHostSupport(client: AgentAPIClient, profileID: String) async {
		do {
			let response = try await client.pushStatus()
			let advertisedProviderURL = response.providerURL?.isEmpty == false
				? response.providerURL
				: PushProviderClient.defaultBaseURL
			let providerBaseURL = Self.normalizedProviderURL(advertisedProviderURL)
			let providerHost = providerBaseURL.flatMap { URL(string: $0)?.host }
			let registeredDevice = response.devices?.first { $0.deviceID == deviceID }
            let support = HostSupport(
                registrationV2: response.supportsRegistrationV2 == true,
                tag: response.profileID,
                needsReissue: (response.devices != nil && registeredDevice == nil) ||
                    registeredDevice?.needsRefresh == true ||
                    (registeredDevice?.status == "paused" && registeredDevice?.reason == "invalid_ticket"),
                observationLimited: response.codexObservation?.mode == "online_only",
                enabled: response.enabled && response.providerConfigured && providerBaseURL != nil && response.supportsTerminalOnly == true,
				providerBaseURL: providerBaseURL,
				providerHost: providerHost,
				providerIsOfficial: providerBaseURL == Self.normalizedProviderURL(
					PushProviderClient.defaultBaseURL
				),
				needsHostUpdate: response.enabled && response.providerConfigured && response.supportsTerminalOnly != true,
				registeredDeviceTerminalOnly: response.devices == nil ? nil : (registeredDevice?.terminalOnly ?? false),
				registeredDeviceSupportsDeepSeekMessages: registeredDevice?.supportsDeepSeekMessages
			)
			hostSupportByProfileID[profileID] = support
			if !support.enabled, !isEnabled || registeredProfileID == profileID {
				status = support.needsHostUpdate ? .hostUpdateRequired : .unavailableOnHost
			} else if isEnabled,
					  registeredProfileID == profileID,
					  !registeredProviderMatchesCurrentProvider(for: profileID) {
				// 保留旧绑定以便显式换绑时回滚；这里只把开关呈现为需要重新同意。
				status = .failed(message: L10n.text("ui.push_consent_required"))
			} else if !isEnabled && status != .permissionRequired {
				status = .off
			} else if isEnabled, registeredProfileID == profileID,
			          let expiry = defaults.object(forKey: Key.ticketExpiresAt) as? Date,
			          expiry > Date() {
				status = .active(expiresAt: expiry)
			}
		} catch {
            hostSupportByProfileID.removeValue(forKey: profileID)
			if !isEnabled || registeredProfileID == profileID {
				status = .unavailableOnHost
			}
		}
	}

    // MARK: - 开关

	/// 记录用户对当前完整 Provider URL 的同意。没有这一步不会注册任何东西。
	func recordConsent(for profileID: String?) {
        guard let profileID, let providerURL = hostSupport(for: profileID)?.providerBaseURL else { return }
        defaults.set(providerURL, forKey: consentKey(profileID))
        if profileID == registeredProfileID { defaults.set(providerURL, forKey: Key.consentedProviderURL) }
		defaults.removeObject(forKey: Key.consentedHost)
	}

	/// `takeOverPreviousBinding` 只在旧绑定属于另一台电脑且那台电脑联系不上时使用：
	/// 跳过旧 agentd 的注销，以 Provider 撤销旧 Ticket 为准，再为当前电脑重新注册。
	/// 必须由用户在设置页显式确认后才传 true。
	func enable(
		client: AgentAPIClient,
		profileID: String,
		providerURL: String? = nil,
		previousClient: AgentAPIClient? = nil,
		previousClientProfileID: String? = nil,
		takeOverPreviousBinding: Bool = false
	) async {
		setNotificationsEnabled(true)
		await withBindingOperation {
			await performEnableUntilCurrentDeviceToken(
				client: client,
				profileID: profileID,
				providerURL: providerURL,
				previousClient: previousClient,
				previousClientProfileID: previousClientProfileID,
				takeOverPreviousBinding: takeOverPreviousBinding
			)
		}
	}

	private func performEnableUntilCurrentDeviceToken(
		client: AgentAPIClient,
		profileID: String,
		providerURL: String?,
		previousClient: AgentAPIClient?,
		previousClientProfileID: String?,
		takeOverPreviousBinding: Bool = false
	) async {
		await performEnable(
			client: client,
			profileID: profileID,
			providerURL: providerURL,
			previousClient: previousClient,
			previousClientProfileID: previousClientProfileID,
			takeOverPreviousBinding: takeOverPreviousBinding
		)
		// APNs 可能在上一次注册已经读取 cachedDeviceToken 后回调新 Token。
		// 每次成功后重新比较，直到远端绑定与当前缓存一致。
		while notificationsEnabled, isEnabled, registeredProfileID == profileID {
			guard case .active = status,
			      let token = cachedDeviceToken,
			      defaults.string(forKey: Key.deviceTokenFingerprint) != Self.deviceTokenFingerprint(token)
			else {
				return
			}
			await performEnable(
				client: client,
				profileID: profileID,
				providerURL: registeredProviderURL,
				previousClient: nil,
				previousClientProfileID: nil
			)
		}
	}

	private func performEnable(
		client: AgentAPIClient,
		profileID: String,
		providerURL: String?,
		previousClient: AgentAPIClient?,
		previousClientProfileID: String?,
		takeOverPreviousBinding: Bool = false
	) async {
		guard notificationsEnabled else { return }
		guard let identity else {
			status = .failed(message: L10n.text("ui.push_approval_result_unknown"))
			return
		}
        let wasEnabled = defaults.bool(forKey: Key.enabled)
		let previousProfileID = registeredProfileID
		let previousTicket = ticketStore.load()
		let previousProviderURL = registeredProviderURL
		let previousExpiry = defaults.object(forKey: Key.ticketExpiresAt) as? Date
		let needsProfileSwitch = previousProfileID != nil && previousProfileID != profileID
		let support = hostSupportByProfileID[profileID]
		guard support?.enabled == true,
			  let currentProviderURL = support?.providerBaseURL else {
			status = .unavailableOnHost
			return
		}
		guard let baseURL = Self.normalizedProviderURL(providerURL ?? currentProviderURL),
			  baseURL == currentProviderURL else {
			status = .failed(message: L10n.text("ui.push_consent_required"))
			return
		}
		let needsProviderSwitch = previousProviderURL != nil && previousProviderURL != baseURL
		let needsBindingSwitch = needsProfileSwitch || needsProviderSwitch
		let provider = providerClientFactory(baseURL)
		guard hasConsented(for: profileID) else {
			status = .failed(message: L10n.text("ui.push_consent_required"))
			return
		}
		if needsBindingSwitch {
			guard let previousTicket,
			      previousExpiry != nil,
			      let previousProviderURL else {
				status = .failed(message: BindingError.previousProviderUnavailable.localizedDescription)
				return
			}
			if takeOverPreviousBinding {
				// 旧电脑联系不上时不再要求它先注销：真正决定投递的是 Provider 手里的
				// Ticket。撤销成功后 Provider 以 ticket_revoked 拒绝旧 agentd 的投递，
				// 旧 agentd 据此删除这台设备。撤销必须成功；失败就原样保留旧绑定，
				// 绝不制造两边都注册的窗口。
				status = .registering
				do {
					try await providerClientFactory(previousProviderURL).revokeTicket(previousTicket)
				} catch {
					status = .failed(message: BindingError.previousBindingRevokeFailed.localizedDescription)
					return
				}
				clearStoredBinding()
				// 旧绑定已经不存在，剩下的就是一次干净的首次开启；中途失败留下的也是关闭态。
				await performEnable(
					client: client,
					profileID: profileID,
					providerURL: providerURL,
					previousClient: nil,
					previousClientProfileID: nil
				)
				if !isEnabled {
					// 旧绑定已撤销、新注册没成功：此刻功能就是关闭态。按关闭路径清掉标题缓存、
					// 远程通知注册和残留的锁屏卡片，保留 performEnable 给出的失败状态。
					await clearOffStateArtifacts()
				}
				return
			}
			if needsProfileSwitch,
			   previousClient == nil || previousClientProfileID != previousProfileID {
				// 旧档案已删、Tailcat 档案非当前或缺少凭据：没有网络请求可发。
				status = .previousHostUnavailable
				return
			}
		}
		status = .registering
		var issuedTicket: String?
		var issuedExpiry: Date?
		var persistedNewTicket = false
		var previousUnregistrationAttempted = false
		var newRegistrationAttempted = false
		do {
			let granted = try await requestNotificationAuthorization()
			guard notificationsEnabled else { return }
			guard granted else {
				// 权限被拒时也要如实说明：不能一边关着权限一边宣称锁屏提醒已生效。
				defaults.set(wasEnabled, forKey: Key.enabled)
				status = .notificationsDenied
				return
			}
			registerNotificationInfrastructure()
			let token = try await obtainDeviceToken()
			guard notificationsEnabled else { return }
			guard providerIsAuthorized(baseURL, for: profileID) else {
				defaults.set(wasEnabled, forKey: Key.enabled)
				status = .failed(message: L10n.text("ui.push_consent_required"))
				return
			}
			let ticket = try await provider.issueTicket(
				deviceToken: token,
				installation: identity.installationID,
				environment: environment
			)
			issuedTicket = ticket.value
			issuedExpiry = ticket.expiresAt
			guard providerIsAuthorized(baseURL, for: profileID) else {
				throw BindingError.providerChanged
			}

			if needsProfileSwitch {
				guard let previousClient else {
					throw BindingError.previousClientUnavailable
				}
				// 同一安装只允许一个绑定。先撤销旧 agentd 注册，再提交新 Profile。
				previousUnregistrationAttempted = true
				do {
					try await previousClient.unregisterPushDevice(deviceID: identity.deviceID)
				} catch {
					// 401、404、超时或断网在这里都是同一个结论：旧电脑联系不上。
					// 具体错误不改变下一步，用户可以在确认后走 Provider 撤销换绑。
					throw BindingError.previousHostUnreachable
				}
			}

			try ticketStore.save(ticket.value)
			persistedNewTicket = true
			newRegistrationAttempted = true
			_ = try await client.registerPushDevice(
				deviceID: identity.deviceID,
				ticket: ticket.value,
				expiresAt: ticket.expiresAt,
				platform: Self.currentPlatform
			)
			guard providerIsAuthorized(baseURL, for: profileID) else {
				throw BindingError.providerChanged
			}

			if needsBindingSwitch,
			   let previousTicket,
			   let previousProviderURL {
				// 新注册确认后再撤销旧 Ticket；撤销失败会进入下方回滚，避免静默双活。
				try await providerClientFactory(previousProviderURL).revokeTicket(previousTicket)
			}

			defaults.set(true, forKey: Key.enabled)
			defaults.removeObject(forKey: Key.registrationNeedsRepair)
			defaults.set(ticket.expiresAt, forKey: Key.ticketExpiresAt)
			defaults.set(profileID, forKey: Key.registeredProfileID)
			defaults.set(baseURL, forKey: Key.registeredProviderURL)
			defaults.set(Self.deviceTokenFingerprint(token), forKey: Key.deviceTokenFingerprint)
			status = providerIsAuthorized(baseURL, for: profileID)
				? .active(expiresAt: ticket.expiresAt)
				: .failed(message: L10n.text("ui.push_consent_required"))
			if !needsBindingSwitch,
			   let previousTicket,
			   previousTicket != ticket.value {
				try? await providerClientFactory(previousProviderURL ?? baseURL)
					.revokeTicket(previousTicket)
			}
		} catch {
			// 远端响应丢失时也按“可能已经成功”处理，尽力撤销新绑定并恢复旧绑定。
			if newRegistrationAttempted, needsProfileSwitch || previousTicket == nil {
				try? await client.unregisterPushDevice(deviceID: identity.deviceID)
			}
			if newRegistrationAttempted,
			   !needsProfileSwitch,
			   let previousTicket,
			   let previousExpiry {
				_ = try? await client.registerPushDevice(
					deviceID: identity.deviceID,
					ticket: previousTicket,
					expiresAt: previousExpiry,
					platform: Self.currentPlatform
				)
			}
			if previousUnregistrationAttempted,
			   let previousTicket,
			   let previousExpiry,
			   let previousClient {
				_ = try? await previousClient.registerPushDevice(
					deviceID: identity.deviceID,
					ticket: previousTicket,
					expiresAt: previousExpiry,
					platform: Self.currentPlatform
				)
			}
			var revocationFailed = false
			if let issuedTicket {
				do { try await provider.revokeTicket(issuedTicket) }
				catch { revocationFailed = true }
			}
			if previousTicket == nil, revocationFailed, let issuedTicket, let issuedExpiry {
				// 首次注册响应丢失时，远端可能已经成功。撤销未确认前保留本机凭据，
				// 关闭流程必须能在重启后继续重试，而不是把未知状态误报成关闭。
				try? ticketStore.save(issuedTicket)
				defaults.set(true, forKey: Key.enabled)
				defaults.set(true, forKey: Key.registrationNeedsRepair)
				defaults.set(profileID, forKey: Key.registeredProfileID)
				defaults.set(baseURL, forKey: Key.registeredProviderURL)
				defaults.set(issuedExpiry, forKey: Key.ticketExpiresAt)
				markRegistrationFailed()
				return
			}
			if persistedNewTicket {
				if let previousTicket {
					try? ticketStore.save(previousTicket)
				} else {
					try? ticketStore.delete()
				}
			}
			defaults.set(wasEnabled, forKey: Key.enabled)
			switch error as? BindingError {
			case .previousClientUnavailable?, .previousHostUnreachable?:
				// 旧绑定原样保留；由 UI 提供“直接换绑到这台电脑”的出口。
				status = .previousHostUnavailable
			default:
				status = .failed(message: error.localizedDescription)
			}
		}
	}

	/// 把本地绑定彻底清成关闭态：Ticket、注册记录和 Token 指纹都不保留。
	/// 只在 Provider 已经撤销旧 Ticket 之后调用。
	private func clearStoredBinding() {
		try? ticketStore.delete()
        clearLegacyRegistration()
    }

    private func clearLegacyRegistration() {
        defaults.removeObject(forKey: Key.pendingLegacyRemoval)
		defaults.removeObject(forKey: Key.registrationNeedsRepair)
		defaults.set(false, forKey: Key.enabled)
		for key in [Key.ticketExpiresAt, Key.registeredProfileID, Key.registeredProviderURL, Key.deviceTokenFingerprint] {
			defaults.removeObject(forKey: key)
		}
	}

	/// 关闭等价于撤销：删除本地 Ticket、让 agentd 忘记这台设备、请求 Provider
	/// 把 Ticket ID 加入撤销表，并注销远程通知。
	func disable(
		client: AgentAPIClient?,
		profileID: String?,
		previousHostUnavailable: Bool = false
	) async {
		// 旧调用方持有的 client 不能关闭后来切换到的另一台电脑。
		if let profileID, let registeredProfileID, profileID != registeredProfileID {
			markRegistrationFailed()
			return
		}
		setNotificationsEnabled(false)
		await withBindingOperation {
			guard !notificationsEnabled else { return }
			await clearOffStateArtifacts()
			await performDisable(
				client: client,
				profileID: profileID ?? registeredProfileID,
				previousHostUnavailable: previousHostUnavailable
			)
		}
	}

	private func performDisable(
		client: AgentAPIClient?,
		profileID: String?,
		previousHostUnavailable: Bool
	) async {
		if registeredProfileID == nil {
			status = .off
			await clearOffStateArtifacts()
			return
		}
		guard let identity else {
			status = .failed(message: L10n.text("ui.push_approval_result_unknown"))
			return
		}
		guard let profileID, registeredProfileID == profileID else {
			// client 在入队前按 Profile 构造；等待期间绑定可能已切换，旧 client
			// 不能注销当前绑定或清理它的本地状态。
			status = .failed(message: L10n.text("ui.push_approval_result_unknown"))
			return
		}
		guard client != nil || previousHostUnavailable else {
			// 没有来源 client 时不能确认 agentd 已注销；保留全部绑定状态，
			// 让用户恢复连接后重试，而不是只清理本地痕迹。
			status = .failed(message: L10n.text("ui.push_approval_result_unknown"))
			return
		}
		let ticket: String?
		do {
			ticket = try ticketStore.loadRequired()
		} catch {
			// 设备尚未解锁不等于没有凭据；不能因此跳过撤销并显示关闭成功。
			markRegistrationFailed()
			return
		}
		let registeredProviderURL = self.registeredProviderURL
		if ticket != nil && registeredProviderURL == nil {
			status = .failed(message: L10n.text("ui.push_approval_result_unknown"))
			return
		}
		do {
			// 任一远端撤销都可能成功但丢失响应；重新开启时不能复用旧有效期。
			defaults.set(true, forKey: Key.registrationNeedsRepair)
			if let client {
				try await client.unregisterPushDevice(deviceID: identity.deviceID)
			}
			// 旧电脑联系不上时（client 为 nil），Provider 撤销就是关闭的全部保证：
			// 撤销失败必须保留绑定，只清本地痕迹会让 Provider 继续持有一张有效 Ticket。
			if let ticket, let registeredProviderURL {
				do {
					try await providerClientFactory(registeredProviderURL).revokeTicket(ticket)
				} catch {
					throw BindingError.previousBindingRevokeFailed
				}
			}
			try ticketStore.delete()
		} catch {
			status = .failed(message: error.localizedDescription)
			return
		}
        clearLegacyRegistration()
		status = .off
		await clearOffStateArtifacts()
	}

	/// 功能进入关闭态后的本地清理：不会再有推送命中缓存，标题副本随功能一起清掉；
	/// 注销远程通知，并移走已经送达的审批卡片。
	private func clearOffStateArtifacts() async {
		clearNotificationTitleCache()
		await UserNotificationSessionReminderScheduler.cancelRuntimeNotifications(on: center)
		#if canImport(UIKit)
		UIApplication.shared.unregisterForRemoteNotifications()
		#endif
		await removeAllApprovalNotifications()
	}

	/// Ticket 剩余不足一周时在前台刷新，而不是等它过期后悄悄失去提醒能力。
	func refreshTicketIfNeeded(client: AgentAPIClient, profileID: String) async {
		guard notificationsEnabled, isEnabled, registeredProfileID == profileID else { return }
		await withBindingOperation {
			// 等待队列期间用户可能已经关闭功能或切换绑定，执行前必须重新确认。
			guard notificationsEnabled, isEnabled, registeredProfileID == profileID else { return }
			guard registeredProviderMatchesCurrentProvider(for: profileID),
			      hasConsented(for: profileID) else {
				status = .failed(message: L10n.text("ui.push_consent_required"))
				return
			}
			if case .failed = status {
				// 失败状态必须保持可重试，即使旧 Ticket 仍有较长的剩余时间。
			} else if !defaults.bool(forKey: Key.registrationNeedsRepair),
			          let expiry = defaults.object(forKey: Key.ticketExpiresAt) as? Date,
			          expiry.timeIntervalSinceNow >= 7 * 24 * 60 * 60 {
				return
			}
			await performEnableUntilCurrentDeviceToken(
				client: client,
				profileID: profileID,
				providerURL: registeredProviderURL,
				previousClient: nil,
				previousClientProfileID: nil
			)
		}
	}

	/// APNs 在注册过程中回调新 Token 时先排队。当前注册完成后再次比较 fingerprint，
	/// 只有旧 Token 确实被持久化时才补发一次注册。
	func refreshRegistrationAfterDeviceTokenChange(
		client: AgentAPIClient,
		profileID: String
	) async {
		await withBindingOperation {
			guard notificationsEnabled, isEnabled,
			      registeredProfileID == profileID,
			      registeredProviderMatchesCurrentProvider(for: profileID),
			      hasConsented(for: profileID),
			      let token = cachedDeviceToken,
			      defaults.string(forKey: Key.deviceTokenFingerprint) != Self.deviceTokenFingerprint(token)
			else {
				return
			}
			await performEnableUntilCurrentDeviceToken(
				client: client,
				profileID: profileID,
				providerURL: registeredProviderURL,
				previousClient: nil,
				previousClientProfileID: nil
			)
		}
	}

    // MARK: - Device Token

	@discardableResult
	func handleDeviceToken(_ token: Data) -> Bool {
		let hex = token.map { String(format: "%02x", $0) }.joined()
		let fingerprint = Self.deviceTokenFingerprint(hex)
		let shouldRefresh = notificationsEnabled && isEnabled &&
			defaults.string(forKey: Key.deviceTokenFingerprint) != fingerprint
        if cachedDeviceToken != hex && deviceTokenContinuations.isEmpty { tokenRevision &+= 1 }
        cachedDeviceToken = hex
        let waiting = deviceTokenContinuations
        deviceTokenContinuations = []
		for continuation in waiting {
			continuation.resume(returning: hex)
		}
		return shouldRefresh
	}

	func handleDeviceTokenFailure(_ error: Error) {
        let waiting = deviceTokenContinuations
        deviceTokenContinuations = []
		for continuation in waiting {
			continuation.resume(throwing: error)
		}
		if isEnabled {
			status = .failed(message: error.localizedDescription)
		}
    }

    // MARK: - 锁屏决策

    /// 提交锁屏上的允许/拒绝。结果未知时如实说未知，不猜测成功。
	func submitDecision(
        _ decision: LockScreenApprovalDecision,
		for notification: LockScreenApprovalNotification,
		client: AgentAPIClient,
		notificationRequestIdentifier: String? = nil
	) async {
		guard notification.kind.isActionableFromLockScreen else {
			lastDecisionMessage = L10n.text("ui.push_approval_open_app_to_handle")
			return
		}
		guard !notification.isExpired() else {
			lastDecisionMessage = L10n.text("ui.push_approval_expired")
			await removeNotification(
				for: notification,
				requestIdentifier: notificationRequestIdentifier
			)
			return
        }
        do {
            let response = try await client.submitPushDecision(
                actionID: notification.actionID,
                deviceID: notification.deviceID,
                decision: decision
			)
			lastDecisionMessage = Self.message(for: response)
			if response.outcome != "busy" {
				await removeNotification(
					for: notification,
					requestIdentifier: notificationRequestIdentifier
				)
			}
        } catch let error as AgentAPIError {
            // agentd 用 HTTP 状态码表达确定结论。把 404/409/410 一并说成「未知」
            // 是在撒谎：它明明已经告诉我们这条请求被谁、以什么方式处理掉了。
			lastDecisionMessage = Self.message(forServerError: error)
			if Self.isDefinitive(error) {
				await removeNotification(
					for: notification,
					requestIdentifier: notificationRequestIdentifier
				)
            }
        } catch {
            // 真正联系不上时才说未知，而且不自动重试「允许」。
            lastDecisionMessage = L10n.text("ui.push_approval_result_unknown")
		}
	}

	func markDecisionUnknown() {
		lastDecisionMessage = L10n.text("ui.push_approval_result_unknown")
	}

	func markRegistrationFailed() {
		status = .failed(message: L10n.text("ui.push_approval_result_unknown"))
	}

    /// 只有 agentd 明确回答过的状态才算确定；确定之后那张通知不再可操作，应当撤下。
    static func isDefinitive(_ error: AgentAPIError) -> Bool {
        guard case .server(let status, _) = error else { return false }
        return [403, 404, 409, 410].contains(status)
    }

    static func message(forServerError error: AgentAPIError) -> String {
        guard case .server(let status, _) = error else {
            return L10n.text("ui.push_approval_result_unknown")
        }
        switch status {
        case 404, 410:
            // 句柄不存在或已作废：过期、已被前台处理、或 agentd 重启后 fail closed。
            return L10n.text("ui.push_approval_expired")
        case 409:
            return L10n.text("ui.push_approval_conflict")
        case 403:
            return L10n.text("ui.push_approval_device_not_allowed")
        case 202:
            return L10n.text("ui.push_approval_in_progress")
        default:
            // 502 是 agentd 够到了但 runtime 没够到——那才是真正的未知。
            return L10n.text("ui.push_approval_result_unknown")
        }
    }

	/// 收到「已处理」静默推送后清掉对应卡片；前台恢复时再整体对账一次。
	func handleResolved(_ notification: LockScreenApprovalNotification) async {
        // 系统也可能把可见消息交给远程通知回调；只有已处理事件才能撤下通知。
        guard notification.event == .resolved else { return }
		await removeNotification(for: notification)
    }

    /// agentd 对审批句柄给出的终态；定位接口 200 且落在这些状态时，卡片已经不可操作。
    static let terminalApprovalStates: Set<String> = ["approved", "rejected", "expired", "revoked"]

    /// 对账时是否撤下一张已投递的通知。
    ///
    /// 回复通知只在 410（记录已超过保留时间）时撤下：404 可能只是 Mac 上的 agentd
    /// 较旧或重启后丢了定位记录，任务本身还在会话列表里，用户仍能从列表打开。
    /// 审批通知沿用“agentd 明确说结束”的规则，并把新版定位接口返回的终态一并算进去。
    static func shouldRemoveDeliveredNotification(
        _ notification: LockScreenApprovalNotification,
        afterLocate result: Result<PushActionRouteResponse, Error>
    ) -> Bool {
        switch result {
        case .success(let response):
            guard !notification.event.isMessage,
                  response.kind == "approval",
                  let state = response.state else {
                return false
            }
            return terminalApprovalStates.contains(state)
        case .failure(let error):
            guard let apiError = error as? AgentAPIError,
                  case .server(let status, _) = apiError else {
                // 网络失败、服务暂不可用或响应格式异常都保留通知，等待下一次对账。
                return false
            }
            if notification.event.isMessage {
                return status == 410
            }
            return isDefinitive(apiError)
        }
    }

    /// 前台恢复后的权威对账：过期的审批卡片一律清掉，不留下点了没反应的通知。
	func reconcileDeliveredNotifications(
		client: AgentAPIClient? = nil,
        sourceProfileTag: String? = nil,
		now: Date = Date()
	) async {
        let delivered = await center.deliveredNotifications()
        var identifiers: [String] = []
        var candidates = 0
        var expired = 0
        var removedByServer = 0
        var kept = 0
        var otherMac = 0
        for item in delivered {
            guard let payload = LockScreenApprovalNotification(
                userInfo: item.request.content.userInfo
            ) else {
                continue
            }
            candidates += 1
            if payload.isExpired(at: now) {
                identifiers.append(item.request.identifier)
                expired += 1
                continue
            }
            // 已送达的结果只按过期时间回收。定位在用户点按时凭原来源校验。
            guard !payload.event.isMessage, let client, let sourceProfileTag else { continue }
            // 其他 Mac 的通知不能拿当前 Mac 的“找不到”结果来删除。
            guard payload.profileID == sourceProfileTag else {
                otherMac += 1
                continue
            }
            let locate: Result<PushActionRouteResponse, Error>
            do {
                locate = .success(try await client.pushActionRoute(
                    actionID: payload.actionID,
                    deviceID: payload.deviceID
                ))
            } catch {
                locate = .failure(error)
            }
            if Self.shouldRemoveDeliveredNotification(payload, afterLocate: locate) {
                identifiers.append(item.request.identifier)
                removedByServer += 1
            } else {
                kept += 1
            }
        }
        if candidates > 0 {
            // 只记计数：对账涉及多条通知，不写任何单条标识。
            NotificationRouteDiagnostics.record(
                stage: NotificationRouteDiagnostics.Stage.reconcile,
                outcome: identifiers.isEmpty ? "kept_all" : "removed",
                reason: "expired=\(expired) server=\(removedByServer) kept=\(kept) other_mac=\(otherMac)"
                    + (client == nil ? " offline" : "")
            )
        }
		guard !identifiers.isEmpty else { return }
		center.removeDeliveredNotifications(withIdentifiers: identifiers)
	}

    // MARK: - 内部

    private func requestNotificationAuthorization() async throws -> Bool {
        try await requestAuthorization()
    }

    private func obtainDeviceToken() async throws -> String {
        if let cachedDeviceToken {
            return cachedDeviceToken
        }
        #if canImport(UIKit)
        UIApplication.shared.registerForRemoteNotifications()
        #endif
        let timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.handleDeviceTokenFailure(URLError(.timedOut))
        }
        defer { timeout.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            deviceTokenContinuations.append(continuation)
        }
    }

	func registerNotificationInfrastructure() {
		guard notificationsEnabled else { return }
		LockScreenApprovalCategory.register(on: center)
		#if canImport(UIKit)
		UIApplication.shared.registerForRemoteNotifications()
		#endif
	}

	private func removeNotification(
		for notification: LockScreenApprovalNotification,
		requestIdentifier: String? = nil
	) async {
		if let requestIdentifier, !requestIdentifier.isEmpty {
			center.removeDeliveredNotifications(withIdentifiers: [requestIdentifier])
			return
		}
		let identifiers = (await center.deliveredNotifications()).compactMap { item -> String? in
			guard let payload = LockScreenApprovalNotification(
				userInfo: item.request.content.userInfo
			), payload.identifiesSameApproval(as: notification) else {
				return nil
			}
			return item.request.identifier
		}
		guard !identifiers.isEmpty else { return }
		center.removeDeliveredNotifications(withIdentifiers: identifiers)
	}

	private func removeAllApprovalNotifications() async {
		let delivered = await center.deliveredNotifications()
		let identifiers = delivered.compactMap { item -> String? in
			guard LockScreenApprovalNotification(userInfo: item.request.content.userInfo) != nil else {
				return nil
			}
			return item.request.identifier
		}
        guard !identifiers.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

	private func withBindingOperation(_ operation: () async -> Void) async {
		await acquireBindingOperation()
		defer { releaseBindingOperation() }
		guard !Task.isCancelled else { return }
		await operation()
	}

	private func hostSupport(for profileID: String?) -> HostSupport? {
		guard let profileID else { return nil }
		return hostSupportByProfileID[profileID]
	}

	private func registeredProviderMatchesCurrentProvider(for profileID: String) -> Bool {
		guard let support = hostSupport(for: profileID),
		      support.enabled,
		      let currentProviderURL = support.providerBaseURL,
		      let registeredProviderURL else {
			return false
		}
		return registeredProviderURL == currentProviderURL
	}

	private func providerIsAuthorized(_ providerURL: String, for profileID: String) -> Bool {
		hostSupport(for: profileID)?.enabled == true
			&& hostSupport(for: profileID)?.providerBaseURL == providerURL
			&& hasConsented(for: profileID)
	}

	private func acquireBindingOperation() async {
		if !bindingOperationInFlight {
			bindingOperationInFlight = true
			return
		}
		await withCheckedContinuation { continuation in
			bindingOperationWaiters.append(continuation)
		}
	}

	private func releaseBindingOperation() {
		guard !bindingOperationWaiters.isEmpty else {
			bindingOperationInFlight = false
			return
		}
		bindingOperationWaiters.removeFirst().resume()
	}

	private static func resolveIdentity(
		defaults: UserDefaults,
		ticketStore: PushTicketStore,
		identityStore: PushInstallationIdentityStore
	) throws -> IdentityResolution {
		if let stored = try identityStore.load() {
			return IdentityResolution(identity: stored, resetCopiedBinding: false)
		}
		let localTicket = try ticketStore.loadRequired()
		let hasBinding = hasStoredBinding(in: defaults)
		if localTicket != nil,
		   hasBinding,
		   let legacy = PushInstallationIdentity.validated(
			deviceID: defaults.string(forKey: Key.deviceID),
			installationID: defaults.string(forKey: Key.installation)
		   ) {
			// ThisDeviceOnly Ticket 证明这是原设备上的版本升级，旧身份可以一次性迁入。
			try identityStore.save(legacy)
			return IdentityResolution(identity: legacy, resetCopiedBinding: false)
		}
		if localTicket != nil {
			// 卸载后 Keychain 可能留下 Ticket，但 UserDefaults 已清空；身份损坏也会形成
			// 同样的不可验证组合。删除的只是本地孤儿，绝不用复制来的 ID 操作远端。
			try ticketStore.delete()
		}
		let fresh = PushInstallationIdentity.make()
		try identityStore.save(fresh)
		return IdentityResolution(
			identity: fresh,
			resetCopiedBinding: hasBinding
		)
	}

	private static func hasStoredBinding(in defaults: UserDefaults) -> Bool {
		defaults.bool(forKey: Key.enabled)
			|| defaults.object(forKey: Key.ticketExpiresAt) != nil
			|| defaults.string(forKey: Key.registeredProfileID) != nil
			|| defaults.string(forKey: Key.registeredProviderURL) != nil
			|| defaults.string(forKey: Key.deviceTokenFingerprint) != nil
	}

	private static func resetCopiedBinding(in defaults: UserDefaults) {
		// 没有本机 Ticket 说明这是恢复副本或已丢失的绑定。只清本地副本，绝不拿
		// 复制来的 deviceID 去注销或覆盖原设备。
		defaults.set(false, forKey: Key.enabled)
		for key in [
			Key.ticketExpiresAt,
			Key.registeredProfileID,
			Key.registeredProviderURL,
			Key.deviceTokenFingerprint,
			Key.consentedHost,
            Key.pendingLegacyRemoval,
			Key.consentedProviderURL,
		] {
			defaults.removeObject(forKey: key)
		}
	}

	private static func migrateLegacyConsentForCurrentBinding(in defaults: UserDefaults) {
		defer { defaults.removeObject(forKey: Key.consentedHost) }
		guard defaults.string(forKey: Key.consentedProviderURL) == nil,
		      let legacyHost = defaults.string(forKey: Key.consentedHost)?.lowercased(),
		      let registeredProviderURL = normalizedProviderURL(
				defaults.string(forKey: Key.registeredProviderURL)
		      ),
		      URL(string: registeredProviderURL)?.host?.lowercased() == legacyHost else {
			return
		}
		// 旧同意只升级为这台设备已经在用的确切 URL，绝不扩展到同 host 的新路径。
		defaults.set(registeredProviderURL, forKey: Key.consentedProviderURL)
	}

	static func normalizedProviderURL(_ rawValue: String?) -> String? {
		guard let rawValue else { return nil }
		let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
		guard !trimmed.isEmpty,
		      var components = URLComponents(string: trimmed),
		      components.scheme?.lowercased() == "https",
		      let host = components.host?.lowercased(),
		      !host.isEmpty,
		      components.user == nil,
		      components.password == nil,
		      components.query == nil,
		      components.fragment == nil else {
			return nil
		}
		components.scheme = "https"
		components.host = host
		if components.port == 443 {
			components.port = nil
		}
		var path = components.percentEncodedPath
		while path.count > 1, path.hasSuffix("/") {
			path.removeLast()
		}
		if path == "/" {
			path = ""
		}
		components.percentEncodedPath = path
		return components.url?.standardized.absoluteString
	}

	private static func deviceTokenFingerprint(_ token: String) -> String {
		connectionCredentialFingerprint(token)
	}

    static var currentPlatform: String {
        #if canImport(UIKit)
        return UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        #else
        return "ios"
        #endif
    }

    static func message(for response: PushDecisionResponse) -> String {
        switch response.outcome {
        case "proceed":
            return response.decision == LockScreenApprovalDecision.allow.rawValue
                ? L10n.text("ui.push_approval_allowed")
                : L10n.text("ui.push_approval_denied")
        case "idempotent":
            return L10n.text("ui.push_approval_already_handled")
        case "conflict":
            return L10n.text("ui.push_approval_conflict")
        case "gone":
            return L10n.text("ui.push_approval_expired")
        case "forbidden":
            return L10n.text("ui.push_approval_device_not_allowed")
        case "busy":
            return L10n.text("ui.push_approval_in_progress")
        default:
            return L10n.text("ui.push_approval_result_unknown")
        }
    }
}

// MARK: - 按已配对电脑维护会话通知

extension LockScreenApprovalStore {
    private func consentKey(_ id: String) -> String {
        "messageNotifications.consent." + id
    }

    private func publishSources() {
        var ids = sources?.enabled ?? []
        if let legacy = registeredProfileID, defaults.bool(forKey: Key.enabled) { ids.insert(legacy) }
        if let pendingLegacyRemoval { ids.remove(pendingLegacyRemoval) }
        ids.subtract(forgotten)
        if !notificationsEnabled { ids.removeAll() }
        for id in notificationProfileIDs.subtracting(ids) { resultCache.remove(profileID: id) }
        if notificationProfileIDs != ids { notificationProfileIDs = ids }
    }

    func resultKey(scope: HostScope, runtime: String, threadID: String, cwd: String) -> NotificationResultCache.Key? {
        guard notificationsEnabled, notificationProfileIDs.contains(scope.profileID),
              let source = sources?.index[scope.profileID], !source.removing,
              let expiry = source.expires, expiry > Date(),
              source.tag == NotificationSessionTag.profileTag(installationID: scope.installationID) else { return nil }
        return NotificationResultCache.Key(scope: scope, runtime: runtime, threadID: threadID, cwd: cwd)
    }

    func reportedProvider(for id: String) -> String? {
        hostSupport(for: id)?.providerBaseURL
    }

    struct LiveActivitySourceBinding: Equatable {
        let profileID: String
        let providerURL: String
        let deviceID: String
        let installationID: String
        let isMultiSource: Bool
    }

    var liveActivityCandidateProfileIDs: [String] {
        guard notificationsEnabled, identity != nil else { return [] }
        var ids = sources?.enabled ?? []
        if let legacy = registeredProfileID,
           defaults.bool(forKey: Key.enabled),
           legacy != pendingLegacyRemoval {
            ids.insert(legacy)
        }
        ids.subtract(forgotten)
        return ids.sorted()
    }

    /// 优先解析已迁入或新建的 v2 来源登记，再回退旧单机登记，避免清理旧键后丢失实时活动绑定。
    func liveActivityBinding(for profileID: String) -> LiveActivitySourceBinding? {
        guard notificationsEnabled,
              !forgotten.contains(profileID),
              profileID != pendingLegacyRemoval,
              let identity,
              !identity.installationID.isEmpty else {
            return nil
        }
        if let source = sources?.binding(for: profileID) {
            return LiveActivitySourceBinding(
                profileID: source.profileID,
                providerURL: source.providerURL,
                deviceID: source.deviceID,
                installationID: identity.installationID,
                isMultiSource: true
            )
        }
        guard defaults.bool(forKey: Key.enabled),
              registeredProfileID == profileID,
              let providerURL = registeredProviderURL,
              !identity.deviceID.isEmpty else {
            return nil
        }
        return LiveActivitySourceBinding(
            profileID: profileID,
            providerURL: providerURL,
            deviceID: identity.deviceID,
            installationID: identity.installationID,
            isMultiSource: false
        )
    }

    func liveActivityDeviceID(for profileID: String) -> String? {
        if let deviceID = sources?.deviceID(for: profileID) {
            return deviceID
        }
        guard let identity, !identity.deviceID.isEmpty else { return nil }
        return identity.deviceID
    }

    func liveActivityDeviceSummary(
        for profileID: String,
        expectedTag: String?,
        client: AgentAPIClient
    ) async -> PushDeviceSummary? {
        await sources?.fetchSummary(profileID, expectedTag: expectedTag, client: client)
    }

    private func synchronizeSource(_ client: AgentAPIClient, id: String, tag: String) async {
        guard let sources, let url = reportedProvider(for: id), let identity else {
            markRegistrationFailed()
            return
        }
        let generation = preferenceGeneration
        do {
            var previous: PushSourceRegistry.Grant?
            if registeredProfileID == id, let ticket = try ticketStore.loadRequired(),
               let previousURL = registeredProviderURL,
               let expiry = defaults.object(forKey: Key.ticketExpiresAt) as? Date {
                previous = .init(ticket: ticket, expiry: expiry, provider: previousURL,
                                 fingerprint: defaults.string(forKey: Key.deviceTokenFingerprint),
                                 operation: "legacy")
            }
            registerNotificationInfrastructure()
            let result = try await sources.sync(
                id: id, tag: tag, url: url, client: client, environment: environment,
                legacy: previous, fingerprint: cachedDeviceToken.map(Self.deviceTokenFingerprint),
                token: { try await self.obtainDeviceToken() },
                authorized: {
                    self.notificationsEnabled && self.preferenceGeneration == generation &&
                    !self.forgotten.contains(id) && self.providerIsAuthorized(url, for: id)
                }
            )
            if registeredProfileID == id {
                if defaults.string(forKey: Key.consentedProviderURL) == url {
                    defaults.set(url, forKey: consentKey(id))
                }
                try ticketStore.delete()
                clearLegacyRegistration()
            }
            status = .active(expiresAt: result.expiry)
            if result.wrote {
                sourceRegistrationDidWrite.send(id)
            }
        } catch {
            if generation != preferenceGeneration {
                sources.markRemoving(id)
            } else if !Task.isCancelled {
                sourceWarnings[id] = (error as? PushSourceRegistry.RegistrationError) == .missingProof
                    ? "ui.push_missing_proof" : "ui.push_status_unavailable"
                markRegistrationFailed()
                NotificationRouteDiagnostics.record(stage: "registration", outcome: "pending")
            }
        }
    }

    /// 调用方已经经过冷启动和前台恢复门禁。先检查廉价索引，非当前电脑不启动业务连接。
    func maintainSources(appStore: AppStore, force: Bool = false) async {
        guard !Task.isCancelled else { return }
        restoreIdentityIfNeeded()
        guard identity != nil else { return }
        let profiles = appStore.connectionProfiles
        let active = appStore.activeConnectionProfileID
        if !notificationsEnabled {
            if hasPendingDisable { await disableAll(appStore: appStore) }
            return
        }
        guard !appStore.hasPendingKeychainRecovery else { return }
        let auth = await center.notificationSettings().authorizationStatus
        let authorizationChanged = lastAuthorization != auth
        lastAuthorization = auth
        let fingerprint = cachedDeviceToken.map(Self.deviceTokenFingerprint)
        // 空列表也可能只是凭据恢复尚未提交，绝不根据列表缺项推断用户已删除配对。
        var pending = Set((sources?.index ?? [:]).compactMap { $0.value.removing ? $0.key : nil })
        if let pendingLegacyRemoval { pending.insert(pendingLegacyRemoval) }
        for id in pending where !forgotten.contains(id) {
            await forgetSource(id, client: nil)
        }
        let ordered = profiles.filter { $0.id == active } + profiles.filter { $0.id != active }
        for profile in ordered {
            guard !Task.isCancelled, notificationsEnabled, active == appStore.activeConnectionProfileID else { return }
            let id = profile.id
            guard !forgotten.contains(id), let installation = profile.installationID,
                  !installation.isEmpty,
                  appStore.connectionProfiles.contains(where: { $0.id == id && $0.installationID == installation })
            else { continue }
            let tag = NotificationSessionTag.profileTag(installationID: installation)
            guard profiles.filter({ $0.installationID == installation }).count == 1,
                  sources?.index[id].map({ $0.tag == tag }) != false else {
                sourceWarnings[id] = "ui.push_source_changed"
                continue
            }
            if id != active && profile.connectionRoute.usesTailcat {
                if sources?.due(id, tokenFingerprint: fingerprint) != false {
                    sourceWarnings[id] = "ui.push_reconnect_source"
                }
                continue
            }
            let last = checked[id] ?? .distantPast
            let known = sources?.index[id] != nil
            let due = known ? sources?.due(id, tokenFingerprint: fingerprint) == true :
                Date().timeIntervalSince(last) >= 3600 ||
                (id == registeredProfileID && (defaults.string(forKey: Key.deviceTokenFingerprint) != fingerprint ||
                    (defaults.object(forKey: Key.ticketExpiresAt) as? Date ?? .distantPast).timeIntervalSinceNow < 7 * 86400))
            let needsRepair = sourceWarnings[id] == "ui.push_status_unavailable" ||
                sourceWarnings[id] == "ui.push_reconnect_source"
            guard force || due || authorizationChanged || needsRepair else { continue }
            do {
                let client = try await LockScreenApprovalRouting.maintenanceClient(profileID: id, appStore: appStore)
                guard !Task.isCancelled, notificationsEnabled, active == appStore.activeConnectionProfileID else { return }
                await synchronize(client: client, profileID: id, expectedTag: tag, secondary: id != active)
            } catch {
                if !Task.isCancelled { sourceWarnings[id] = "ui.push_status_unavailable" }
            }
        }
    }

    func disableAll(appStore: AppStore) async {
        guard !notificationsEnabled else { return }
        await withBindingOperation {
            guard !notificationsEnabled else { return }
            await clearOffStateArtifacts()
            for id in sources?.index.keys.map({ $0 }) ?? [] {
                let client = try? await LockScreenApprovalRouting.client(profileID: id, appStore: appStore)
                try? await sources?.remove(id, client: client)
            }
            if let legacy = registeredProfileID {
                let client = try? await LockScreenApprovalRouting.client(profileID: legacy, appStore: appStore)
                await performDisable(client: client, profileID: legacy, previousHostUnavailable: client == nil)
            }
            publishSources()
            if !notificationsEnabled {
                status = hasPendingDisable ? .failed(message: L10n.text("ui.push_disable_incomplete")) : .off
            }
        }
    }

    /// 先冻结登记，只有配对删除提交成功才撤票。主机不可达时仍可独立撤销。
    func prepareForRemoval(_ id: String) {
        forgotten.insert(id)
    }

    func cancelRemoval(_ id: String) {
        forgotten.remove(id)
        publishSources()
    }

    func forgetSource(_ id: String, client: AgentAPIClient?) async {
        // 只在配对删除已提交后记录撤销意图。即使此时断网或进程退出，也能按原服务重试。
        if registeredProfileID == id { defaults.set(id, forKey: Key.pendingLegacyRemoval) }
        sources?.markRemoving(id)
        forgotten.insert(id)
        publishSources()
        // 排队期间被取消时操作体不会执行。释放临时冻结，保留持久的撤销标记供下次重试。
        defer {
            defaults.removeObject(forKey: consentKey(id))
            hostSupportByProfileID[id] = nil
            checked[id] = nil
            forgotten.remove(id)
            publishSources()
        }
        await withBindingOperation {
            do {
                if sources?.index[id] != nil { try await sources?.remove(id, client: client) }
                if registeredProfileID == id {
                    if let client { try? await client.unregisterPushDevice(deviceID: deviceID) }
                    if let value = try ticketStore.loadRequired() {
                        guard let url = registeredProviderURL else { throw AgentAPIError.invalidResponse }
                        try await providerClientFactory(url).revokeTicket(value)
                    }
                    try ticketStore.delete()
                    clearLegacyRegistration()
                }
                sourceWarnings[id] = nil
            } catch {
                sourceWarnings[id] = "ui.push_disable_incomplete"
            }
        }
    }

    func verifiedRouteTicket(
        _ notification: LockScreenApprovalNotification, id: String, client: AgentAPIClient
    ) async throws -> String? {
        guard let sources, sources.index[id] != nil else { return try ticketForRoute(notification, id: id) }
        guard try await client.pushStatus(timeout: 5).profileID == notification.profileID else {
            throw LockScreenApprovalRoutingError.sourceProfileUnavailable
        }
        _ = try ticketForRoute(notification, id: id)
        return try await sources.resolvedProof(id, client: client)
    }

    func isMultiSource(_ id: String) -> Bool { sources?.index[id] != nil }

    func ticketForRoute(_ notification: LockScreenApprovalNotification, id: String) throws -> String? {
        guard notificationsEnabled, !forgotten.contains(id), id != pendingLegacyRemoval, !notification.isExpired(at: Date()) else {
            throw LockScreenApprovalRoutingError.sourceProfileUnavailable
        }
        if let sources, sources.index[id] != nil {
            return try sources.routeTicket(id, tag: notification.profileID, deviceID: notification.deviceID)
        }
        guard id == registeredProfileID, deviceID == notification.deviceID, isEnabled else {
            throw LockScreenApprovalRoutingError.sourceCredentialUnavailable
        }
        return nil
    }
}
