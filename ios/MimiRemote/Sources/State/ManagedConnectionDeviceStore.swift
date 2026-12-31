import Combine
import Foundation

struct ManagedConnectionPairingAuthorization: Equatable, Sendable {
    let sessionID: String
    let grant: String
}

@MainActor
protocol ManagedConnectionPairingAuthorizing: AnyObject {
    func authorizeManagedPairing(
        macInstallationID: String,
        macTailcatPublicKey: String,
        pairingMacTailcatPublicKey: String,
        mobileTailcatPublicKey: String
    ) async throws -> ManagedConnectionPairingAuthorization

    func authorizeManagedPairing(
        macInstallationID: String,
        macTailcatPublicKey: String,
        pairingMacTailcatPublicKey: String,
        mobileTailcatPublicKey: String,
        proveNodeOwnership: ManagedNodeOwnershipProver?
    ) async throws -> ManagedConnectionPairingAuthorization

    func didCompleteManagedPairing(_ authorization: ManagedConnectionPairingAuthorization)
}

extension ManagedConnectionPairingAuthorizing {
    func authorizeManagedPairing(
        macInstallationID: String,
        macTailcatPublicKey: String,
        pairingMacTailcatPublicKey: String,
        mobileTailcatPublicKey: String,
        proveNodeOwnership: ManagedNodeOwnershipProver?
    ) async throws -> ManagedConnectionPairingAuthorization {
        try await authorizeManagedPairing(macInstallationID: macInstallationID, macTailcatPublicKey: macTailcatPublicKey,
            pairingMacTailcatPublicKey: pairingMacTailcatPublicKey, mobileTailcatPublicKey: mobileTailcatPublicKey)
    }
}

@MainActor
final class ManagedConnectionDeviceStore: ObservableObject, ManagedConnectionPairingAuthorizing {
    static let macLimit = 3
    static let mobileLimit = 5

    @Published private(set) var devices: [ManagedConnectionDevice] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var removingDeviceID: String?
    @Published private(set) var errorMessage: String?

    private struct PendingPairingAuthorization {
        let macInstallationID: String
        let macTailcatPublicKey: String
        let pairingMacTailcatPublicKey: String
        let mobileTailcatPublicKey: String
        let requestID: String
        let grant: String
        var session: ManagedConnectionPairingSession?
        let localExpiresAt: Date
    }

    private struct CachedManagementSession {
        let session: ManagedConnectionManagementSession
        let transactionID: UInt64
        let productID: String
        let entitlementID: String?
        let redemptionCode: String?
    }

    private struct ManagementLeaseScope: Equatable {
        let revision: Int
        let entitlementID: String?
        let redemptionCode: String?
    }

    private enum ManagementLeaseError: Error {
        case entitlementChanged
    }

    private let entitlementStore: ManagedConnectionEntitlementStore
    private let api: any ManagedConnectionDeviceAPIClient
    private let identityStore: any ManagedConnectionMobileIdentityStoring
    private let now: () -> Date
    private let makeUUID: () -> UUID
    private let makeToken: () throws -> String
    private var managementSession: CachedManagementSession?
    private var pendingPairing: PendingPairingAuthorization?
    private var registeredEntitlementID: String?
    private var entitlementObservation: AnyCancellable?
    private var entitlementRevision = 0

    init(
        entitlementStore: ManagedConnectionEntitlementStore,
        api: any ManagedConnectionDeviceAPIClient = LiveManagedConnectionDeviceAPIClient(),
        identityStore: (any ManagedConnectionMobileIdentityStoring)? = nil,
        now: @escaping () -> Date = Date.init,
        makeUUID: @escaping () -> UUID = UUID.init,
        makeToken: @escaping () throws -> String = ManagedConnectionSecretGenerator.token
    ) {
        self.entitlementStore = entitlementStore
        self.api = api
        if let identityStore {
            self.identityStore = identityStore
        } else {
            self.identityStore = ManagedConnectionMobileIdentityStore()
        }
        self.now = now
        self.makeUUID = makeUUID
        self.makeToken = makeToken
        entitlementObservation = entitlementStore.$currentGrant
            .map { $0?.entitlement.id }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.resetForEntitlementChange() }
    }

    var macCount: Int { devices.lazy.filter { $0.deviceType == .mac }.count }
    var mobileCount: Int { devices.lazy.filter { $0.deviceType == .mobile }.count }

    var currentDeviceID: String? {
        try? identityStore.loadOrCreate().registeredDeviceID
    }

    func refreshDevices() async {
        guard !isRefreshing else { return }
        let originalScope = currentManagementScope()
        isRefreshing = true
        defer {
            if entitlementRevision == originalScope.revision { isRefreshing = false }
        }
        let observedDeviceIDBeforeRefresh = currentDeviceID
        do {
            let refreshedDevices = try await withRefreshedManagementToken(scope: originalScope) { token in
                try await api.listDevices(managementToken: token)
            }
                .sorted { $0.createdAt > $1.createdAt }
            // 列表在途期间切换了权益时，旧权益的设备列表不能覆盖当前视图，更不能撤销新权益的本机登记。
            guard currentManagementScope() == originalScope else { return }
            devices = refreshedDevices
            try reconcileCurrentDeviceAfterRemoteRevocation(
                refreshedDevices,
                observedDeviceIDBeforeRefresh: observedDeviceIDBeforeRefresh
            )
            errorMessage = nil
        } catch ManagementLeaseError.entitlementChanged {
            return
        } catch {
            guard currentManagementScope() == originalScope else { return }
            errorMessage = userFacingMessage(for: error)
        }
    }

    func removeDevice(_ device: ManagedConnectionDevice) async {
        guard removingDeviceID == nil else { return }
        let originalScope = currentManagementScope()
        removingDeviceID = device.id
        defer {
            if entitlementRevision == originalScope.revision { removingDeviceID = nil }
        }
        do {
            do {
                try await withRefreshedManagementToken(scope: originalScope) { token in
                    try await api.removeDevice(id: device.id, managementToken: token)
                }
            } catch let error as ManagedConnectionDeviceAPIError
                where error.rejectionCode == "device_not_found" {
                // 服务端删除已完成但客户端未收到响应时，重试仍要完成本地凭证轮换。
            }
            guard currentManagementScope() == originalScope else { return }
            try identityStore.rotateCredentialAfterRevocation(deviceID: device.id)
            if currentDeviceID == nil {
                pendingPairing = nil
            }
            devices.removeAll { $0.id == device.id }
            errorMessage = nil
        } catch ManagementLeaseError.entitlementChanged {
            return
        } catch {
            guard currentManagementScope() == originalScope else { return }
            errorMessage = userFacingMessage(for: error)
        }
    }

    func authorizeManagedPairing(
        macInstallationID: String,
        macTailcatPublicKey: String,
        pairingMacTailcatPublicKey: String,
        mobileTailcatPublicKey: String
    ) async throws -> ManagedConnectionPairingAuthorization {
        try await authorizeManagedPairing(macInstallationID: macInstallationID, macTailcatPublicKey: macTailcatPublicKey,
            pairingMacTailcatPublicKey: pairingMacTailcatPublicKey, mobileTailcatPublicKey: mobileTailcatPublicKey,
            proveNodeOwnership: nil)
    }

    func authorizeManagedPairing(
        macInstallationID: String,
        macTailcatPublicKey: String,
        pairingMacTailcatPublicKey: String,
        mobileTailcatPublicKey: String,
        proveNodeOwnership: ManagedNodeOwnershipProver?
    ) async throws -> ManagedConnectionPairingAuthorization {
        let identity = try await ensureMobileDeviceRegistered()
        let pending = try reusableOrNewPendingPairing(
            macInstallationID: macInstallationID,
            macTailcatPublicKey: macTailcatPublicKey,
            pairingMacTailcatPublicKey: pairingMacTailcatPublicKey,
            mobileTailcatPublicKey: mobileTailcatPublicKey
        )
        if let session = pending.session, session.expiresAt > now() {
            return ManagedConnectionPairingAuthorization(sessionID: session.id, grant: pending.grant)
        }

        let session: ManagedConnectionPairingSession
        do {
            session = try await api.authorizePairing(
                deviceToken: identity.deviceToken, requestID: pending.requestID,
                macInstallationID: macInstallationID, mobileTailcatPublicKey: mobileTailcatPublicKey,
                macTailcatPublicKey: macTailcatPublicKey, pairingMacTailcatPublicKey: pairingMacTailcatPublicKey,
                managedPairingGrant: pending.grant
            )
        } catch let error as ManagedConnectionDeviceAPIError where error.rejectionCode == "node_public_key_conflict" {
            guard let proveNodeOwnership else { throw error }
            var request = ManagedPairingOwnershipRequest(
                requestId: pending.requestID, macInstallationId: macInstallationID,
                mobileTailcatPublicKey: mobileTailcatPublicKey, macTailcatPublicKey: macTailcatPublicKey,
                pairingMacTailcatPublicKey: pairingMacTailcatPublicKey, managedPairingGrant: pending.grant
            )
            let challenge = try await api.nodeOwnershipChallenge(deviceToken: identity.deviceToken, request: request)
            request.nodeOwnershipProof = try await proveNodeOwnership(challenge)
            session = try await api.authorizePairing(deviceToken: identity.deviceToken, request: request)
        }
        pendingPairing?.session = session
        return ManagedConnectionPairingAuthorization(sessionID: session.id, grant: pending.grant)
    }

    func didCompleteManagedPairing(_ authorization: ManagedConnectionPairingAuthorization) {
        guard pendingPairing?.grant == authorization.grant else { return }
        pendingPairing = nil
        Task { await refreshDevices() }
    }

    private func ensureMobileDeviceRegistered(allowCredentialRotation: Bool = true) async throws -> ManagedConnectionMobileIdentity {
        let identity = try identityStore.loadOrCreate()
        let grant = try await validEntitlementGrant()
        reconcileEntitlement(grant.entitlement.id)
        do {
            let result = try await api.registerMobileDevice(
                entitlementToken: grant.token,
                installationID: identity.installationID,
                deviceToken: identity.deviceToken
            )
            try identityStore.rememberRegisteredDeviceID(result.device.id)
            return ManagedConnectionMobileIdentity(
                installationID: identity.installationID,
                deviceToken: identity.deviceToken,
                registeredDeviceID: result.device.id
            )
        } catch let error as ManagedConnectionDeviceAPIError where error.rejectionCode == "device_token_conflict" {
            // 换权益时设备 Token 仍属于旧权益。只轮换凭证，保留安装 ID 和连接私钥供后续证明。
            guard allowCredentialRotation, let deviceID = identity.registeredDeviceID else { throw error }
            try identityStore.rotateCredentialAfterRevocation(deviceID: deviceID)
            return try await ensureMobileDeviceRegistered(allowCredentialRotation: false)
        } catch let error as ManagedConnectionDeviceAPIError where error.rejectionCode == "unauthorized" {
            await entitlementStore.refreshEntitlement()
            let refreshedGrant = try await validEntitlementGrant(refreshIfMissing: false)
            reconcileEntitlement(refreshedGrant.entitlement.id)
            let result = try await api.registerMobileDevice(
                entitlementToken: refreshedGrant.token,
                installationID: identity.installationID,
                deviceToken: identity.deviceToken
            )
            try identityStore.rememberRegisteredDeviceID(result.device.id)
            return ManagedConnectionMobileIdentity(
                installationID: identity.installationID,
                deviceToken: identity.deviceToken,
                registeredDeviceID: result.device.id
            )
        }
    }

    private func resetForEntitlementChange() {
        // 切换时立即清空旧列表。即使切回原权益，在途的旧请求也不能再写回。
        entitlementRevision &+= 1
        devices = []
        errorMessage = nil
        isRefreshing = false
        removingDeviceID = nil
    }

    private func reconcileEntitlement(_ id: String) {
        guard registeredEntitlementID != id else { return }
        // 换码或转订阅后，旧配对会话和设备管理凭证仍属于原权益，不能跨权益复用。
        registeredEntitlementID = id
        pendingPairing = nil
        managementSession = nil
    }

    private func validEntitlementGrant(
        refreshIfMissing: Bool = true
    ) async throws -> ManagedConnectionEntitlementGrant {
        let valid = entitlementStore.currentGrant.map { $0.tokenExpiresAt > now() && $0.entitlement.expiresAt > now() }
        if refreshIfMissing, valid != true {
            await entitlementStore.refreshEntitlement()
        }
        guard entitlementStore.canPairNewDevice, let grant = entitlementStore.currentGrant,
              grant.entitlement.expiresAt > now(), grant.tokenExpiresAt > now() else {
            throw ManagedConnectionDeviceStoreError.subscriptionRequired
        }
        return grant
    }

    private func currentManagementScope() -> ManagementLeaseScope {
        ManagementLeaseScope(
            revision: entitlementRevision,
            entitlementID: entitlementStore.currentGrant?.entitlement.id,
            redemptionCode: entitlementStore.managementRedemptionCode
        )
    }

    private func validManagementToken(for expectedScope: ManagementLeaseScope) async throws -> String {
        if let id = entitlementStore.currentGrant?.entitlement.id { reconcileEntitlement(id) }
        guard currentManagementScope() == expectedScope else {
            throw ManagementLeaseError.entitlementChanged
        }
        if let redemptionCode = expectedScope.redemptionCode {
            let productID = ManagedConnectionProductID.betaRedemption
            if let managementSession,
               managementSession.productID == productID,
               managementSession.entitlementID == expectedScope.entitlementID,
               managementSession.redemptionCode == redemptionCode,
               managementSession.session.expiresAt.timeIntervalSince(now()) > 5
            {
                return managementSession.session.token
            }
            let session = try await api.createManagementSession(redemptionCode: redemptionCode)
            if let id = entitlementStore.currentGrant?.entitlement.id { reconcileEntitlement(id) }
            // 签发管理会话的 await 期间若已换码或切换权益，不能把旧权益的 token 写回缓存或继续发请求。
            guard currentManagementScope() == expectedScope else {
                throw ManagementLeaseError.entitlementChanged
            }
            managementSession = CachedManagementSession(
                session: session,
                transactionID: 0,
                productID: productID,
                entitlementID: expectedScope.entitlementID,
                redemptionCode: redemptionCode
            )
            return session.token
        }
        let evidence = try await entitlementStore.managementPurchaseEvidence()
        if let id = entitlementStore.currentGrant?.entitlement.id { reconcileEntitlement(id) }
        guard currentManagementScope() == expectedScope else {
            throw ManagementLeaseError.entitlementChanged
        }
        if let managementSession,
           managementSession.transactionID == evidence.transactionID,
           managementSession.productID == evidence.productID,
           managementSession.entitlementID == expectedScope.entitlementID,
           managementSession.redemptionCode == nil,
           managementSession.session.expiresAt.timeIntervalSince(now()) > 5
        {
            return managementSession.session.token
        }
        let session = try await api.createManagementSession(
            signedAppTransaction: evidence.signedAppTransaction,
            signedTransaction: evidence.signedTransaction
        )
        if let id = entitlementStore.currentGrant?.entitlement.id { reconcileEntitlement(id) }
        guard currentManagementScope() == expectedScope else {
            throw ManagementLeaseError.entitlementChanged
        }
        managementSession = CachedManagementSession(
            session: session,
            transactionID: evidence.transactionID,
            productID: evidence.productID,
            entitlementID: expectedScope.entitlementID,
            redemptionCode: nil
        )
        return session.token
    }

    private func withRefreshedManagementToken<Result>(
        scope expectedScope: ManagementLeaseScope,
        _ request: (String) async throws -> Result
    ) async throws -> Result {
        let token = try await validManagementToken(for: expectedScope)
        do {
            return try await request(token)
        } catch let error as ManagedConnectionDeviceAPIError where error.rejectionCode == "unauthorized" {
            // 收到 401 时若已切到新权益，不能拿新权益的 token 重试旧权益发起的请求。
            guard currentManagementScope() == expectedScope else {
                throw ManagementLeaseError.entitlementChanged
            }
            invalidateManagementSession(matching: token)
        }

        let refreshedToken = try await validManagementToken(for: expectedScope)
        do {
            return try await request(refreshedToken)
        } catch {
            // 第二次 401 仍清除缓存，但不继续重试，避免失效凭证形成请求循环。
            if currentManagementScope() == expectedScope,
               let apiError = error as? ManagedConnectionDeviceAPIError,
               apiError.rejectionCode == "unauthorized" {
                invalidateManagementSession(matching: refreshedToken)
            }
            throw error
        }
    }

    private func invalidateManagementSession(matching token: String) {
        // await 期间可能已有另一请求签发新会话；旧 401 不能清除较新的凭证。
        guard managementSession?.session.token == token else { return }
        managementSession = nil
    }

    private func reusableOrNewPendingPairing(
        macInstallationID: String,
        macTailcatPublicKey: String,
        pairingMacTailcatPublicKey: String,
        mobileTailcatPublicKey: String
    ) throws -> PendingPairingAuthorization {
        if let pendingPairing,
           pendingPairing.macInstallationID == macInstallationID,
           pendingPairing.macTailcatPublicKey == macTailcatPublicKey,
           pendingPairing.pairingMacTailcatPublicKey == pairingMacTailcatPublicKey,
           pendingPairing.mobileTailcatPublicKey == mobileTailcatPublicKey,
           pendingPairing.localExpiresAt > now()
        {
            return pendingPairing
        }
        let pending = PendingPairingAuthorization(
            macInstallationID: macInstallationID,
            macTailcatPublicKey: macTailcatPublicKey,
            pairingMacTailcatPublicKey: pairingMacTailcatPublicKey,
            mobileTailcatPublicKey: mobileTailcatPublicKey,
            requestID: makeUUID().uuidString.lowercased(),
            grant: try makeToken(),
            session: nil,
            localExpiresAt: now().addingTimeInterval(600)
        )
        pendingPairing = pending
        return pending
    }

    private func reconcileCurrentDeviceAfterRemoteRevocation(
        _ refreshedDevices: [ManagedConnectionDevice],
        observedDeviceIDBeforeRefresh: String?
    ) throws {
        // 列表请求发出时尚未登记、或请求在途期间本机已轮换并重新登记为新设备时，
        // 旧列表快照不含该设备并不代表新登记已被远端撤销。
        guard let observedDeviceIDBeforeRefresh,
              let currentDeviceID,
              currentDeviceID == observedDeviceIDBeforeRefresh,
              !refreshedDevices.contains(where: { $0.id == currentDeviceID }) else {
            return
        }
        // DELETE 成功后的进程中断或 Keychain 失败会留下旧本地凭证；每次刷新都重试收敛。
        try identityStore.rotateCredentialAfterRevocation(deviceID: currentDeviceID)
        pendingPairing = nil
    }

    private func userFacingMessage(for error: Error) -> String {
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription,
           !description.isEmpty
        {
            return description
        }
        return L10n.text("ui.managed_devices_network_error")
    }
}

enum ManagedConnectionDeviceStoreError: LocalizedError, Equatable {
    case subscriptionRequired
    case managedQRCodeRequired

    var errorDescription: String? {
        switch self {
        case .subscriptionRequired:
            return L10n.text("ui.managed_devices_subscription_required")
        case .managedQRCodeRequired:
            return L10n.text("ui.managed_devices_qr_required")
        }
    }
}
