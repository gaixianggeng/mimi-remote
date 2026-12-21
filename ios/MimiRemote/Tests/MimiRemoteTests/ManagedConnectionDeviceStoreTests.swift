import Foundation
import SwiftUI
import XCTest
@testable import MimiRemote

@MainActor
final class ManagedConnectionDeviceStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testLegacyInstallationIdentityAndDeviceTokenMigrateToKeychain() throws {
        let suiteName = "ManagedConnectionDeviceStoreTests.Migration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = TestKeychainOperations()
        let tokenStore = TokenStore(keychain: keychain)
        let installationID = "10000000-0000-4000-8000-000000000001"
        let deviceToken = Self.token(byte: 1)
        defaults.set(installationID, forKey: "managedConnection.mobileInstallationID.v1")
        defaults.set("mobile-device-id", forKey: "managedConnection.mobileDeviceID.v1")
        try tokenStore.saveManagedMobileDeviceToken(deviceToken, installationID: installationID)
        let store = ManagedConnectionMobileIdentityStore(defaults: defaults, tokenStore: tokenStore)

        let identity = try store.loadOrCreate()

        XCTAssertEqual(identity.installationID, installationID)
        XCTAssertEqual(identity.deviceToken, deviceToken)
        XCTAssertEqual(identity.registeredDeviceID, "mobile-device-id")
        XCTAssertEqual(try tokenStore.loadManagedMobileInstallationID(), installationID)
    }

    func testReinstalledIdentityDetectsRemoteRevocationAndReregistersWithStableInstallationID() async throws {
        let suiteName = "ManagedConnectionDeviceStoreTests.Reinstall.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = TestKeychainOperations()
        let tokenStore = TokenStore(keychain: keychain)
        let firstStore = ManagedConnectionMobileIdentityStore(
            defaults: defaults,
            tokenStore: tokenStore,
            makeUUID: { UUID(uuidString: "10000000-0000-4000-8000-000000000001")! },
            makeToken: { Self.token(byte: 1) }
        )
        let first = try firstStore.loadOrCreate()
        try firstStore.rememberRegisteredDeviceID("old-local-cache")

        defaults.removePersistentDomain(forName: suiteName)
        let reinstalledStore = ManagedConnectionMobileIdentityStore(
            defaults: defaults,
            tokenStore: tokenStore,
            makeUUID: { UUID(uuidString: "20000000-0000-4000-8000-000000000002")! },
            makeToken: { Self.token(byte: 2) }
        )
        let reinstalled = try reinstalledStore.loadOrCreate()

        XCTAssertEqual(reinstalled.installationID, first.installationID)
        XCTAssertEqual(reinstalled.deviceToken, first.deviceToken)
        XCTAssertEqual(reinstalled.registeredDeviceID, "old-local-cache")

        let storeKit = MIM260StoreKitFake(evidence: Self.evidence)
        let entitlementStore = ManagedConnectionEntitlementStore(
            storeKit: storeKit,
            entitlementAPI: MIM260EntitlementAPIFake(grant: grant),
            now: { self.now }
        )
        await entitlementStore.refreshEntitlement()
        let api = MIM260DeviceAPIFake(now: now)
        let deviceStore = ManagedConnectionDeviceStore(
            entitlementStore: entitlementStore,
            api: api,
            identityStore: reinstalledStore,
            now: { self.now },
            makeUUID: { UUID(uuidString: "30000000-0000-4000-8000-000000000002")! },
            makeToken: { Self.token(byte: 2) }
        )

        await deviceStore.refreshDevices()
        _ = try await deviceStore.authorizeManagedPairing(
            macInstallationID: "20000000-0000-4000-8000-000000000001",
            macTailcatPublicKey: "nodekey:mac",
            pairingMacTailcatPublicKey: "nodekey:pair-mac",
            mobileTailcatPublicKey: "nodekey:mobile"
        )

        let registeredInstallationID = await api.lastRegisteredInstallationID
        let registeredDeviceToken = await api.lastRegisteredDeviceToken
        XCTAssertEqual(registeredInstallationID, first.installationID)
        XCTAssertNotEqual(registeredDeviceToken, first.deviceToken)
        XCTAssertEqual(registeredDeviceToken, Self.token(byte: 2))
    }

    func testKeychainFailureDoesNotPublishTemporaryInstallationIdentity() throws {
        for (name, keychain) in [
            ("read", TestKeychainOperations(forcedCopyStatus: errSecInteractionNotAllowed)),
            ("write", TestKeychainOperations(forcedAddStatus: errSecInteractionNotAllowed)),
        ] {
            let suiteName = "ManagedConnectionDeviceStoreTests.KeychainFailure.\(name).\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let store = ManagedConnectionMobileIdentityStore(
                defaults: defaults,
                tokenStore: TokenStore(keychain: keychain),
                makeUUID: { UUID(uuidString: "10000000-0000-4000-8000-000000000001")! },
                makeToken: { Self.token(byte: 1) }
            )

            XCTAssertThrowsError(try store.loadOrCreate(), name)
            XCTAssertNil(defaults.string(forKey: "managedConnection.mobileInstallationID.v1"), name)
        }
    }

    func testMobileIdentityPersistsAcrossLaunchAndRotatesOnlyAfterThisDeviceIsRevoked() throws {
        let suiteName = "ManagedConnectionDeviceStoreTests.Identity.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tokenStore = TokenStore(keychain: TestKeychainOperations())
        let tokens = TokenSequence([Self.token(byte: 1), Self.token(byte: 2)])
        let installationID = UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
        let store = ManagedConnectionMobileIdentityStore(
            defaults: defaults,
            tokenStore: tokenStore,
            makeUUID: { installationID },
            makeToken: { try tokens.next() }
        )

        let first = try store.loadOrCreate()
        try store.rememberRegisteredDeviceID("mobile-device-id")
        let relaunched = ManagedConnectionMobileIdentityStore(
            defaults: defaults,
            tokenStore: tokenStore,
            makeToken: { try tokens.next() }
        )
        let restored = try relaunched.loadOrCreate()
        try relaunched.rotateCredentialAfterRevocation(deviceID: "another-device")
        let unchanged = try relaunched.loadOrCreate()
        try relaunched.rotateCredentialAfterRevocation(deviceID: "mobile-device-id")
        let rotated = try relaunched.loadOrCreate()

        XCTAssertEqual(first.installationID, installationID.uuidString.lowercased())
        XCTAssertEqual(restored.installationID, first.installationID)
        XCTAssertEqual(restored.deviceToken, first.deviceToken)
        XCTAssertEqual(restored.registeredDeviceID, "mobile-device-id")
        XCTAssertEqual(unchanged.deviceToken, first.deviceToken)
        XCTAssertEqual(rotated.installationID, first.installationID)
        XCTAssertNotEqual(rotated.deviceToken, first.deviceToken)
        XCTAssertNil(rotated.registeredDeviceID)
    }

    func testNodeConflictObtainsBoundProofAndRetriesOnce() async throws {
        let fixture = await makeFixture()
        await fixture.api.requireOwnershipProof()
        var proofCalls = 0
        _ = try await fixture.store.authorizeManagedPairing(
            macInstallationID: "20000000-0000-4000-8000-000000000001", macTailcatPublicKey: "nodekey:mac",
            pairingMacTailcatPublicKey: "nodekey:pair", mobileTailcatPublicKey: "nodekey:mobile",
            proveNodeOwnership: { challenge in
                proofCalls += 1
                return ManagedNodeOwnershipProof(challengeId: challenge.challengeId, mobile: "mobile-proof", mac: "mac-proof", pairingMac: "pair-proof")
            }
        )
        let request = await fixture.api.lastOwnershipRequest
        let authorizationCount = await fixture.api.authorizationCount
        XCTAssertEqual(proofCalls, 1)
        XCTAssertEqual(authorizationCount, 2)
        XCTAssertEqual(request?.nodeOwnershipProof?.mac, "mac-proof")
        XCTAssertEqual(request?.mobileTailcatPublicKey, "nodekey:mobile")
    }

    func testChangingEntitlementClearsDevicesEvenWhenReplacementListFails() async {
        let fixture = await makeFixture()
        let oldDevices = [
            ManagedConnectionDevice(id: "old-mac", deviceType: .mac, createdAt: now),
            ManagedConnectionDevice(id: "old-phone", deviceType: .mobile, createdAt: now)
        ]
        await fixture.api.setDevices(oldDevices)
        await fixture.store.refreshDevices()
        XCTAssertEqual(fixture.store.macCount, 1)
        XCTAssertEqual(fixture.store.mobileCount, 1)

        await fixture.entitlementStore.refreshEntitlement()
        await fixture.api.setListFailures([.invalidResponse])
        await fixture.store.refreshDevices()
        XCTAssertEqual(fixture.store.devices.count, 2)
        XCTAssertNotNil(fixture.store.errorMessage)

        await fixture.entitlementAPI.setGrant(replacementGrant)
        await fixture.entitlementStore.refreshEntitlement()
        XCTAssertNil(fixture.store.errorMessage)
        XCTAssertTrue(fixture.store.devices.isEmpty)
        await fixture.api.setListFailures([.invalidResponse])
        await fixture.store.refreshDevices()
        XCTAssertNotNil(fixture.store.errorMessage)
        XCTAssertTrue(fixture.store.devices.isEmpty)
        XCTAssertEqual(fixture.store.macCount, 0)
        XCTAssertEqual(fixture.store.mobileCount, 0)
    }

    func testPreviousDeviceListCannotBlockOrOverwriteReplacementRefresh() async {
        for lateFailure in [true, false] {
            let fixture = await makeFixture()
            await fixture.api.blockNextDeviceList()
            let oldRequest = Task { await fixture.store.refreshDevices() }
            await fixture.api.waitForBlockedDeviceList()

            await fixture.entitlementAPI.setGrant(replacementGrant)
            await fixture.entitlementStore.refreshEntitlement()
            XCTAssertFalse(fixture.store.isRefreshing)
            let newDevice = ManagedConnectionDevice(id: "new-phone", deviceType: .mobile, createdAt: now)
            await fixture.api.setDevices([newDevice])
            await fixture.store.refreshDevices()
            XCTAssertEqual(fixture.store.devices, [newDevice])

            await fixture.api.setDevices([])
            if lateFailure { await fixture.api.setListFailures([.invalidResponse]) }
            await fixture.api.releaseBlockedDeviceList()
            await oldRequest.value
            XCTAssertEqual(fixture.store.devices, [newDevice])
            XCTAssertNil(fixture.store.errorMessage)
            XCTAssertFalse(fixture.store.isRefreshing)
        }
    }

    func testChangingEntitlementDoesNotReuseOldPairingSession() async throws {
        let fixture = await makeFixture()
        _ = try await fixture.store.authorizeManagedPairing(
            macInstallationID: "20000000-0000-4000-8000-000000000001", macTailcatPublicKey: "nodekey:mac",
            pairingMacTailcatPublicKey: "nodekey:pair", mobileTailcatPublicKey: "nodekey:mobile"
        )
        let newGrant = replacementGrant
        await fixture.entitlementAPI.setGrant(newGrant)
        await fixture.storeKit.setEvidence(.init(
            transactionID: 43, productID: ManagedConnectionProductID.monthly, signedTransaction: "fixture-second"
        ))
        await fixture.entitlementStore.refreshEntitlement()
        XCTAssertEqual(fixture.entitlementStore.currentGrant?.entitlement.id, newGrant.entitlement.id)
        await fixture.api.failNextRegistrationWithCredentialConflict()
        _ = try await fixture.store.authorizeManagedPairing(
            macInstallationID: "20000000-0000-4000-8000-000000000001", macTailcatPublicKey: "nodekey:mac",
            pairingMacTailcatPublicKey: "nodekey:pair", mobileTailcatPublicKey: "nodekey:mobile"
        )
        let count = await fixture.api.authorizationCount
        XCTAssertEqual(count, 2)
        XCTAssertEqual(fixture.identity.rotatedDeviceIDs, ["mobile-device-id"])
    }

    func testManagedPairingRegistersMobileAndReusesAuthorizationDuringRetry() async throws {
        let fixture = await makeFixture()

        let first = try await fixture.store.authorizeManagedPairing(
            macInstallationID: "20000000-0000-4000-8000-000000000001",
            macTailcatPublicKey: "nodekey:mac",
            pairingMacTailcatPublicKey: "nodekey:pair",
            mobileTailcatPublicKey: "nodekey:mobile"
        )
        let retry = try await fixture.store.authorizeManagedPairing(
            macInstallationID: "20000000-0000-4000-8000-000000000001",
            macTailcatPublicKey: "nodekey:mac",
            pairingMacTailcatPublicKey: "nodekey:pair",
            mobileTailcatPublicKey: "nodekey:mobile"
        )

        let registrationCount = await fixture.api.registrationCount
        let authorizationCount = await fixture.api.authorizationCount
        let authorizedRequest = await fixture.api.lastAuthorizedRequest
        XCTAssertEqual(first, retry)
        XCTAssertEqual(first.sessionID, "30000000-0000-4000-8000-000000000001")
        XCTAssertEqual(registrationCount, 2, "登记接口本身幂等，每次配对都重新确认设备仍有效")
        XCTAssertEqual(authorizationCount, 1, "响应丢失后的同一逻辑配对应复用授权")
        XCTAssertEqual(authorizedRequest?.mobileKey, "nodekey:mobile")
        XCTAssertEqual(authorizedRequest?.macKey, "nodekey:mac")
        XCTAssertEqual(authorizedRequest?.pairingMacKey, "nodekey:pair")
        XCTAssertEqual(fixture.identity.registeredDeviceID, "mobile-device-id")
    }

    func testMacKeyRotationDoesNotReusePairingAuthorization() async throws {
        let fixture = await makeFixture()

        _ = try await fixture.store.authorizeManagedPairing(
            macInstallationID: "20000000-0000-4000-8000-000000000001",
            macTailcatPublicKey: "nodekey:mac-old",
            pairingMacTailcatPublicKey: "nodekey:pair",
            mobileTailcatPublicKey: "nodekey:mobile"
        )
        _ = try await fixture.store.authorizeManagedPairing(
            macInstallationID: "20000000-0000-4000-8000-000000000001",
            macTailcatPublicKey: "nodekey:mac-new",
            pairingMacTailcatPublicKey: "nodekey:pair",
            mobileTailcatPublicKey: "nodekey:mobile"
        )

        let authorizationCount = await fixture.api.authorizationCount
        let authorizedRequest = await fixture.api.lastAuthorizedRequest
        XCTAssertEqual(authorizationCount, 2)
        XCTAssertEqual(authorizedRequest?.macKey, "nodekey:mac-new")
    }

    func testTemporaryPairKeyRotationDoesNotReusePairingAuthorization() async throws {
        let fixture = await makeFixture()

        _ = try await fixture.store.authorizeManagedPairing(
            macInstallationID: "20000000-0000-4000-8000-000000000001",
            macTailcatPublicKey: "nodekey:mac",
            pairingMacTailcatPublicKey: "nodekey:pair-old",
            mobileTailcatPublicKey: "nodekey:mobile"
        )
        _ = try await fixture.store.authorizeManagedPairing(
            macInstallationID: "20000000-0000-4000-8000-000000000001",
            macTailcatPublicKey: "nodekey:mac",
            pairingMacTailcatPublicKey: "nodekey:pair-new",
            mobileTailcatPublicKey: "nodekey:mobile"
        )

        let authorizationCount = await fixture.api.authorizationCount
        let authorizedRequest = await fixture.api.lastAuthorizedRequest
        XCTAssertEqual(authorizationCount, 2)
        XCTAssertEqual(authorizedRequest?.pairingMacKey, "nodekey:pair-new")
    }

    func testMobileQuotaFailureStopsBeforePairingAuthorization() async {
        let fixture = await makeFixture()
        await fixture.api.setRegistrationFailure(
            .rejected(code: "device_limit_reached", deviceType: .mobile, limit: 5)
        )

        do {
            _ = try await fixture.store.authorizeManagedPairing(
                macInstallationID: "20000000-0000-4000-8000-000000000001",
                macTailcatPublicKey: "nodekey:mac",
                pairingMacTailcatPublicKey: "nodekey:pair",
                mobileTailcatPublicKey: "nodekey:mobile"
            )
            XCTFail("第六台移动设备必须被名额门禁拒绝")
        } catch let error as ManagedConnectionDeviceAPIError {
            XCTAssertEqual(
                error,
                .rejected(code: "device_limit_reached", deviceType: .mobile, limit: 5)
            )
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        let authorizationCount = await fixture.api.authorizationCount
        XCTAssertEqual(authorizationCount, 0)
    }

    func testDeviceManagementUsesStoreKitEvidenceAndRevokingCurrentDeviceRotatesToken() async {
        let fixture = await makeFixture()
        let current = ManagedConnectionDevice(
            id: "mobile-device-id",
            deviceType: .mobile,
            createdAt: now.addingTimeInterval(-60)
        )
        fixture.identity.rememberRegisteredDeviceID(current.id)
        await fixture.api.setDevices([
            current,
            ManagedConnectionDevice(
                id: "mac-device-id",
                deviceType: .mac,
                createdAt: now.addingTimeInterval(-120)
            )
        ])

        await fixture.store.refreshDevices()
        await fixture.store.removeDevice(current)

        let evidence = await fixture.api.lastManagementEvidence
        let removed = await fixture.api.removedDeviceIDs
        XCTAssertEqual(evidence?.app, "signed-app-transaction")
        XCTAssertEqual(evidence?.transaction, "signed-transaction")
        XCTAssertEqual(removed, ["mobile-device-id"])
        XCTAssertEqual(fixture.identity.rotatedDeviceIDs, ["mobile-device-id"])
        XCTAssertEqual(fixture.store.macCount, 1)
        XCTAssertEqual(fixture.store.mobileCount, 0)
    }

    func testManagementSessionIsRecreatedWhenVerifiedTransactionChanges() async {
        let fixture = await makeFixture()

        await fixture.store.refreshDevices()
        await fixture.store.refreshDevices()
        await fixture.storeKit.setEvidence(
            ManagedConnectionTransactionEvidence(
                transactionID: 43,
                productID: ManagedConnectionProductID.monthly,
                signedTransaction: "signed-transaction-new-account"
            )
        )
        await fixture.entitlementStore.refreshEntitlement()
        await fixture.store.refreshDevices()

        let sessionCount = await fixture.api.managementSessionCount
        let evidence = await fixture.api.lastManagementEvidence
        XCTAssertEqual(sessionCount, 2, "同一交易复用会话，交易身份变化后必须重新创建")
        XCTAssertEqual(evidence?.transaction, "signed-transaction-new-account")
    }

    func testDeviceRefreshReissuesCachedManagementTokenAfterUnauthorized() async {
        let fixture = await makeFixture()
        await fixture.store.refreshDevices()
        await fixture.api.setListFailures([
            .rejected(code: "unauthorized", deviceType: nil, limit: nil),
            nil,
        ])

        await fixture.store.refreshDevices()

        let sessionCount = await fixture.api.managementSessionCount
        let tokens = await fixture.api.listManagementTokens
        XCTAssertEqual(sessionCount, 2)
        XCTAssertEqual(Array(tokens.suffix(2)), [
            "management-token-1-that-is-long-enough",
            "management-token-2-that-is-long-enough",
        ])
        XCTAssertNil(fixture.store.errorMessage)
    }

    func testDeviceRemovalReissuesCachedManagementTokenAfterUnauthorized() async {
        let fixture = await makeFixture()
        let device = ManagedConnectionDevice(id: "mac-device-id", deviceType: .mac, createdAt: now)
        await fixture.api.setDevices([device])
        await fixture.store.refreshDevices()
        await fixture.api.setRemovalFailures([
            .rejected(code: "unauthorized", deviceType: nil, limit: nil),
            nil,
        ])

        await fixture.store.removeDevice(device)

        let sessionCount = await fixture.api.managementSessionCount
        let tokens = await fixture.api.removeManagementTokens
        let removedDeviceIDs = await fixture.api.removedDeviceIDs
        XCTAssertEqual(sessionCount, 2)
        XCTAssertEqual(tokens, [
            "management-token-1-that-is-long-enough",
            "management-token-2-that-is-long-enough",
        ])
        XCTAssertEqual(removedDeviceIDs, [device.id])
        XCTAssertNil(fixture.store.errorMessage)
    }

    func testSecondUnauthorizedStopsRetryAndLeavesNoCachedManagementToken() async {
        let fixture = await makeFixture()
        await fixture.store.refreshDevices()
        await fixture.api.setListFailures([
            .rejected(code: "unauthorized", deviceType: nil, limit: nil),
            .rejected(code: "unauthorized", deviceType: nil, limit: nil),
        ])

        await fixture.store.refreshDevices()

        let failedSessionCount = await fixture.api.managementSessionCount
        let failedRequestCount = await fixture.api.listManagementTokens.count
        XCTAssertEqual(failedSessionCount, 2)
        XCTAssertEqual(failedRequestCount, 3)
        XCTAssertNotNil(fixture.store.errorMessage)

        await fixture.store.refreshDevices()

        let recoveredSessionCount = await fixture.api.managementSessionCount
        XCTAssertEqual(recoveredSessionCount, 3)
        XCTAssertNil(fixture.store.errorMessage)
    }

    func testStaleUnauthorizedCannotInvalidateNewerManagementToken() async {
        let fixture = await makeFixture()
        let device = ManagedConnectionDevice(id: "mac-device-id", deviceType: .mac, createdAt: now)
        await fixture.api.setDevices([device])
        await fixture.store.refreshDevices()
        await fixture.api.setListFailures([
            .rejected(code: "unauthorized", deviceType: nil, limit: nil),
            nil,
        ])
        await fixture.api.setRemovalFailures([
            .rejected(code: "unauthorized", deviceType: nil, limit: nil),
            nil,
        ])
        await fixture.api.blockNextDeviceList()

        let staleRefresh = Task { await fixture.store.refreshDevices() }
        await fixture.api.waitForBlockedDeviceList()
        await fixture.store.removeDevice(device)
        await fixture.api.releaseBlockedDeviceList()
        await staleRefresh.value

        let sessionCount = await fixture.api.managementSessionCount
        let listTokens = await fixture.api.listManagementTokens
        XCTAssertEqual(sessionCount, 2, "旧请求的 401 不能清除并发撤销已签发的新凭证")
        XCTAssertEqual(Array(listTokens.suffix(2)), [
            "management-token-1-that-is-long-enough",
            "management-token-2-that-is-long-enough",
        ])
        XCTAssertNil(fixture.store.errorMessage)
    }

    func testRevocationReconcilesAfterLocalCredentialRotationInitiallyFails() async {
        let fixture = await makeFixture()
        let current = ManagedConnectionDevice(
            id: "mobile-device-id",
            deviceType: .mobile,
            createdAt: now
        )
        fixture.identity.rememberRegisteredDeviceID(current.id)
        fixture.identity.failNextCredentialRotations()
        await fixture.api.setDevices([current])

        await fixture.store.refreshDevices()
        await fixture.store.removeDevice(current)
        XCTAssertEqual(fixture.identity.registeredDeviceID, current.id)

        await fixture.store.refreshDevices()

        XCTAssertNil(fixture.identity.registeredDeviceID)
        XCTAssertEqual(fixture.identity.rotatedDeviceIDs, [current.id])
        XCTAssertTrue(fixture.store.devices.isEmpty)
        XCTAssertNil(fixture.store.errorMessage)
    }

    func testAlreadyMissingRemoteDeviceStillRotatesLocalCredential() async {
        let fixture = await makeFixture()
        let current = ManagedConnectionDevice(
            id: "mobile-device-id",
            deviceType: .mobile,
            createdAt: now
        )
        fixture.identity.rememberRegisteredDeviceID(current.id)
        await fixture.api.setRemovalFailure(
            .rejected(code: "device_not_found", deviceType: nil, limit: nil)
        )

        await fixture.store.removeDevice(current)

        XCTAssertNil(fixture.identity.registeredDeviceID)
        XCTAssertEqual(fixture.identity.rotatedDeviceIDs, [current.id])
        XCTAssertNil(fixture.store.errorMessage)
    }

    func testRedemptionEntitlementManagesDevicesWithCodeNotStoreKit() async {
        // 没有 StoreKit 交易的兑换码权益，也要能列出和移除设备（#949）。
        let storeKit = MIM260StoreKitFake(
            evidence: ManagedConnectionTransactionEvidence(
                transactionID: 42,
                productID: "no-current-subscription",
                signedTransaction: "unused"
            )
        )
        let entitlementAPI = MIM260EntitlementAPIFake(grant: grant)
        await entitlementAPI.setRedemptionGrant(
            ManagedConnectionEntitlementGrant(
                entitlement: ManagedConnectionEntitlement(
                    id: "entitlement-beta",
                    productID: ManagedConnectionProductID.betaRedemption,
                    status: .active,
                    expiresAt: now.addingTimeInterval(3_600)
                ),
                token: "entitlement-token-that-is-long-enough",
                tokenExpiresAt: now.addingTimeInterval(900)
            )
        )
        let entitlementStore = ManagedConnectionEntitlementStore(
            storeKit: storeKit,
            entitlementAPI: entitlementAPI,
            redemptionCodes: InMemoryManagedConnectionRedemptionCodeStore(),
            now: { self.now }
        )
        await entitlementStore.redeem(code: "MIMI-CODE")
        let api = MIM260DeviceAPIFake(now: now)
        let store = ManagedConnectionDeviceStore(
            entitlementStore: entitlementStore,
            api: api,
            identityStore: MIM260IdentityFake(
                identity: ManagedConnectionMobileIdentity(
                    installationID: "10000000-0000-4000-8000-000000000001",
                    deviceToken: Self.token(byte: 3),
                    registeredDeviceID: nil
                )
            ),
            now: { self.now },
            makeUUID: { UUID(uuidString: "30000000-0000-4000-8000-000000000002")! },
            makeToken: { Self.token(byte: 4) }
        )

        await store.refreshDevices()
        await store.refreshDevices()

        XCTAssertTrue(entitlementStore.hasActiveEntitlement)
        XCTAssertFalse(entitlementStore.canPairNewDevice)
        do {
            _ = try await store.authorizeManagedPairing(
                macInstallationID: "new-computer", macTailcatPublicKey: "nodekey:mac",
                pairingMacTailcatPublicKey: "nodekey:pair", mobileTailcatPublicKey: "nodekey:mobile"
            )
            XCTFail("Legacy access cannot register a new device")
        } catch ManagedConnectionDeviceStoreError.subscriptionRequired {
        } catch {
            XCTFail("Unexpected pairing failure")
        }
        let registrations = await api.registrationCount
        let authorizations = await api.authorizationCount
        XCTAssertEqual(registrations, 0)
        XCTAssertEqual(authorizations, 0)

        let codes = await api.redemptionManagementCodes
        let storeKitSessions = await api.lastManagementEvidence
        XCTAssertEqual(codes, ["MIMI-CODE"], "管理凭证未过期时复用，不重复创建")
        XCTAssertNil(storeKitSessions)
    }

    func testRedeemingReplacementDuringManagementSessionCreationDoesNotPoisonCacheOrCrossGrant() async throws {
        let entitlementAPI = MIM260EntitlementAPIFake(grant: grant)
        let grantA = ManagedConnectionEntitlementGrant(
            entitlement: ManagedConnectionEntitlement(
                id: "beta-entitlement-a",
                productID: ManagedConnectionProductID.betaRedemption,
                status: .active,
                expiresAt: now.addingTimeInterval(3_600)
            ),
            token: "beta-entitlement-token-a-long-enough",
            tokenExpiresAt: now.addingTimeInterval(900)
        )
        let grantB = ManagedConnectionEntitlementGrant(
            entitlement: ManagedConnectionEntitlement(
                id: "beta-entitlement-b",
                productID: ManagedConnectionProductID.betaRedemption,
                status: .active,
                expiresAt: now.addingTimeInterval(3_600)
            ),
            token: "beta-entitlement-token-b-long-enough",
            tokenExpiresAt: now.addingTimeInterval(900)
        )
        await entitlementAPI.setRedemptionGrant(grantA)
        let entitlementStore = ManagedConnectionEntitlementStore(
            storeKit: MIM260StoreKitFake(evidence: Self.evidence),
            entitlementAPI: entitlementAPI,
            redemptionCodes: InMemoryManagedConnectionRedemptionCodeStore(),
            now: { self.now }
        )
        await entitlementStore.redeem(code: "MIMI-AAAA-AAAA-AAAA-AAAA")
        let api = MIM260DeviceAPIFake(now: now)
        await api.useCodeScopedRedemptionTokens()
        await api.blockNextRedemptionSession()
        let store = ManagedConnectionDeviceStore(
            entitlementStore: entitlementStore,
            api: api,
            identityStore: MIM260IdentityFake(
                identity: ManagedConnectionMobileIdentity(
                    installationID: "10000000-0000-4000-8000-000000000001",
                    deviceToken: Self.token(byte: 3),
                    registeredDeviceID: nil
                )
            ),
            now: { self.now },
            makeUUID: { UUID(uuidString: "30000000-0000-4000-8000-000000000002")! },
            makeToken: { Self.token(byte: 4) }
        )

        let refreshA = Task { await store.refreshDevices() }
        await api.waitForBlockedRedemptionSession()

        // 在 A 签发管理会话的 await 窗口内，用户兑换了新码 B。
        await entitlementAPI.setRedemptionGrant(grantB)
        await entitlementStore.redeem(code: "MIMI-BBBB-BBBB-BBBB-BBBB")
        await api.releaseBlockedRedemptionSession()
        await refreshA.value

        // A 的请求应因权益变更中止，不发出跨权益列表请求，也不把 A 的管理 token 写进缓存。
        let tokensAfterA = await api.listManagementTokens
        XCTAssertTrue(tokensAfterA.isEmpty, "旧权益签发返回后不得继续发请求，实际：\(tokensAfterA)")
        XCTAssertNil(store.errorMessage)

        // 新权益 B 发起刷新必须签发并使用 B 自己的管理 token，不能命中被 A 污染的缓存。
        await store.refreshDevices()
        let tokensAfterB = await api.listManagementTokens
        XCTAssertEqual(tokensAfterB, ["redemption-token-MIMI-BBBB-BBBB-BBBB-BBBB"])
    }

    func testUnauthorizedRetryDoesNotCrossIntoReplacementEntitlement() async throws {
        let entitlementAPI = MIM260EntitlementAPIFake(grant: grant)
        let grantA = ManagedConnectionEntitlementGrant(
            entitlement: ManagedConnectionEntitlement(
                id: "beta-entitlement-a",
                productID: ManagedConnectionProductID.betaRedemption,
                status: .active,
                expiresAt: now.addingTimeInterval(3_600)
            ),
            token: "beta-entitlement-token-a-long-enough",
            tokenExpiresAt: now.addingTimeInterval(900)
        )
        let grantB = ManagedConnectionEntitlementGrant(
            entitlement: ManagedConnectionEntitlement(
                id: "beta-entitlement-b",
                productID: ManagedConnectionProductID.betaRedemption,
                status: .active,
                expiresAt: now.addingTimeInterval(3_600)
            ),
            token: "beta-entitlement-token-b-long-enough",
            tokenExpiresAt: now.addingTimeInterval(900)
        )
        await entitlementAPI.setRedemptionGrant(grantA)
        let entitlementStore = ManagedConnectionEntitlementStore(
            storeKit: MIM260StoreKitFake(evidence: Self.evidence),
            entitlementAPI: entitlementAPI,
            redemptionCodes: InMemoryManagedConnectionRedemptionCodeStore(),
            now: { self.now }
        )
        await entitlementStore.redeem(code: "MIMI-AAAA-AAAA-AAAA-AAAA")
        let api = MIM260DeviceAPIFake(now: now)
        await api.useCodeScopedRedemptionTokens()
        let targetDevice = ManagedConnectionDevice(id: "other-mac", deviceType: .mac, createdAt: now)
        await api.setDevices([targetDevice])
        await api.setRemovalFailures([
            ManagedConnectionDeviceAPIError.rejected(code: "unauthorized", deviceType: nil, limit: nil)
        ])
        await api.blockNextRemove()
        let store = ManagedConnectionDeviceStore(
            entitlementStore: entitlementStore,
            api: api,
            identityStore: MIM260IdentityFake(
                identity: ManagedConnectionMobileIdentity(
                    installationID: "10000000-0000-4000-8000-000000000001",
                    deviceToken: Self.token(byte: 3),
                    registeredDeviceID: nil
                )
            ),
            now: { self.now },
            makeUUID: { UUID(uuidString: "30000000-0000-4000-8000-000000000002")! },
            makeToken: { Self.token(byte: 4) }
        )

        let removeTask = Task { await store.removeDevice(targetDevice) }
        await api.waitForBlockedRemove()
        // 首次 DELETE 尚未返回 401 时，用户已切换到新权益 B。
        await entitlementAPI.setRedemptionGrant(grantB)
        await entitlementStore.redeem(code: "MIMI-BBBB-BBBB-BBBB-BBBB")
        await api.releaseBlockedRemove()
        await removeTask.value

        let removeTokens = await api.removeManagementTokens
        let removedIDs = await api.removedDeviceIDs
        XCTAssertEqual(
            removeTokens,
            ["redemption-token-MIMI-AAAA-AAAA-AAAA-AAAA"],
            "401 重试不得跨到新权益 B 再次发起删除"
        )
        XCTAssertTrue(removedIDs.isEmpty)
    }

    func testInFlightDeviceListDoesNotRevokeDeviceRegisteredDuringRefresh() async throws {
        let fixture = await makeFixture()
        // 刷新开始时本机尚未登记，服务端列表为空。
        await fixture.api.setDevices([])
        await fixture.api.blockNextDeviceList()

        let refreshTask = Task { await fixture.store.refreshDevices() }
        await fixture.api.waitForBlockedDeviceList()

        // 列表请求在途期间，本机完成托管配对登记，获得新设备 ID。
        _ = try await fixture.store.authorizeManagedPairing(
            macInstallationID: "20000000-0000-4000-8000-000000000001",
            macTailcatPublicKey: "nodekey:mac",
            pairingMacTailcatPublicKey: "nodekey:pair-mac",
            mobileTailcatPublicKey: "nodekey:mobile"
        )
        XCTAssertEqual(fixture.identity.registeredDeviceID, "mobile-device-id")

        // 旧列表返回空数组，不能把在途期间刚登记成功的本机凭证轮换撤销。
        await fixture.api.releaseBlockedDeviceList()
        await refreshTask.value

        XCTAssertEqual(fixture.identity.registeredDeviceID, "mobile-device-id")
        XCTAssertTrue(fixture.identity.rotatedDeviceIDs.isEmpty, "旧列表快照不得撤销并发新登记的设备")
    }

    func testNativeMembershipAndSetupWithNoComputer() async throws {
        let previous = AppLanguage.stored()
        defer { AppLanguage.store(previous) }
        AppLanguage.store(.simplifiedChinese)
        let suite = "RelayMembership.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = ThemeStore(defaults: defaults)
        let tokens = theme.tokens(for: .light)
        let storage = TokenStore(keychain: TestKeychainOperations())
        let app = MimiRemote.AppStore(defaults: defaults, tokenStore: storage, prefersLocalConnection: false)
        let controller = TailcatExperimentController(appStore: app, defaults: defaults, tokenStore: storage)
        let session = SessionStore(appStore: app, conversationStore: ConversationStore(), logStore: LogStore(),
                                   tailcatExperimentController: controller)
        let fixture = await makeFixture()
        await fixture.api.setDevices([
            ManagedConnectionDevice(id: "laptop", deviceType: .mac, createdAt: now),
            ManagedConnectionDevice(id: "phone", deviceType: .mobile, createdAt: now)
        ])
        await fixture.store.refreshDevices()
        let access = try XCTUnwrap(fixture.entitlementStore.currentGrant?.entitlement)
        XCTAssertEqual(fixture.store.macCount, 1)
        XCTAssertEqual(fixture.store.mobileCount, 1)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for setup in [false, true] {
            let page = NavigationStack {
                ScrollView {
                    MimiRelayMembershipView(
                        entitlement: access, showSetup: .constant(setup), scan: {}, manage: {}, restore: {}, plans: {},
                        openDetail: { _ in }, busy: false
                    )
                }
                .background(tokens.background)
                .navigationTitle(L10n.text("ui.managed_subscription_title"))
                .navigationBarTitleDisplayMode(.inline)
            }
            .foregroundStyle(tokens.primaryText)
            .tint(tokens.accent)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .environmentObject(theme).environmentObject(app).environmentObject(controller)
            .environmentObject(session).environmentObject(fixture.entitlementStore)
            .environmentObject(fixture.store)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
            window.overrideUserInterfaceStyle = .light
            window.rootViewController = UIHostingController(rootView: page)
            window.isHidden = false
            defer { window.isHidden = true }
            try await Task.sleep(for: .milliseconds(180))
            window.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            XCTAssertNil(fixture.store.errorMessage)
            let attachment = XCTAttachment(image: image)
            attachment.name = setup ? "RelaySetup" : "RelayAccount"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func makeFixture() async -> (
        store: ManagedConnectionDeviceStore,
        api: MIM260DeviceAPIFake,
        identity: MIM260IdentityFake,
        entitlementStore: ManagedConnectionEntitlementStore,
        storeKit: MIM260StoreKitFake,
        entitlementAPI: MIM260EntitlementAPIFake
    ) {
        let storeKit = MIM260StoreKitFake(evidence: Self.evidence)
        let entitlementAPI = MIM260EntitlementAPIFake(grant: grant)
        let entitlementStore = ManagedConnectionEntitlementStore(
            storeKit: storeKit,
            entitlementAPI: entitlementAPI,
            now: { self.now }
        )
        await entitlementStore.refreshEntitlement()
        let api = MIM260DeviceAPIFake(now: now)
        let identity = MIM260IdentityFake(
            identity: ManagedConnectionMobileIdentity(
                installationID: "10000000-0000-4000-8000-000000000001",
                deviceToken: Self.token(byte: 3),
                registeredDeviceID: nil
            )
        )
        let store = ManagedConnectionDeviceStore(
            entitlementStore: entitlementStore,
            api: api,
            identityStore: identity,
            now: { self.now },
            makeUUID: {
                UUID(uuidString: "30000000-0000-4000-8000-000000000002")!
            },
            makeToken: { Self.token(byte: 4) }
        )
        return (store, api, identity, entitlementStore, storeKit, entitlementAPI)
    }

    private var replacementGrant: ManagedConnectionEntitlementGrant {
        ManagedConnectionEntitlementGrant(
            entitlement: ManagedConnectionEntitlement(id: "new-entitlement", productID: ManagedConnectionProductID.monthly,
                status: .active, expiresAt: now.addingTimeInterval(3600)),
            token: "new-token-that-is-long-enough", tokenExpiresAt: now.addingTimeInterval(600)
        )
    }

    private var grant: ManagedConnectionEntitlementGrant {
        ManagedConnectionEntitlementGrant(
            entitlement: ManagedConnectionEntitlement(
                id: "entitlement-id",
                productID: ManagedConnectionProductID.monthly,
                status: .active,
                expiresAt: now.addingTimeInterval(3_600)
            ),
            token: "entitlement-token-that-is-long-enough",
            tokenExpiresAt: now.addingTimeInterval(900)
        )
    }

    private static let evidence = ManagedConnectionTransactionEvidence(
        transactionID: 42,
        productID: ManagedConnectionProductID.monthly,
        signedTransaction: "signed-transaction"
    )

    fileprivate static func token(byte: UInt8) -> String {
        Data(repeating: byte, count: 32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private final class TokenSequence {
    private var tokens: [String]

    init(_ tokens: [String]) {
        self.tokens = tokens
    }

    func next() throws -> String {
        guard !tokens.isEmpty else { throw URLError(.unknown) }
        return tokens.removeFirst()
    }
}

private actor MIM260StoreKitFake: ManagedConnectionStoreKitClient {
    private var evidence: ManagedConnectionTransactionEvidence

    init(evidence: ManagedConnectionTransactionEvidence) {
        self.evidence = evidence
    }

    func setEvidence(_ evidence: ManagedConnectionTransactionEvidence) {
        self.evidence = evidence
    }

    func products() async throws -> [ManagedConnectionProduct] { [] }
    func latestLapse() async -> ManagedConnectionLapse? { nil }
    func purchase(productID: String, expected: ManagedConnectionProduct?) async throws -> ManagedConnectionPurchaseOutcome { .cancelled }
    func currentEntitlement(productID: String) async -> ManagedConnectionCurrentEntitlementOutcome {
        productID == evidence.productID ? .verified(evidence) : .none
    }
    nonisolated func transactionUpdates() -> AsyncStream<ManagedConnectionTransactionUpdate> {
        AsyncStream { $0.finish() }
    }
    nonisolated func storefrontUpdates() -> AsyncStream<Void> {
        AsyncStream { $0.finish() }
    }
    func storefrontCountryCode() async -> String? { nil }
    func signedAppTransaction() async throws -> String { "signed-app-transaction" }
    func finish(transactionID: UInt64) async {}
    func syncPurchases() async throws {}
}

private actor MIM260EntitlementAPIFake: ManagedConnectionEntitlementAPIClient {
    private var grant: ManagedConnectionEntitlementGrant

    func setGrant(_ grant: ManagedConnectionEntitlementGrant) {
        self.grant = grant
    }

    init(grant: ManagedConnectionEntitlementGrant) {
        self.grant = grant
    }

    func resolve(
        signedAppTransaction: String,
        signedTransaction: String
    ) async throws -> ManagedConnectionEntitlementGrant {
        grant
    }

    func redeem(code: String) async throws -> ManagedConnectionEntitlementGrant {
        redemptionGrant ?? grant
    }

    private var redemptionGrant: ManagedConnectionEntitlementGrant?

    func setRedemptionGrant(_ grant: ManagedConnectionEntitlementGrant) {
        redemptionGrant = grant
    }
}

@MainActor
private final class MIM260IdentityFake: ManagedConnectionMobileIdentityStoring {
    private var identity: ManagedConnectionMobileIdentity
    private(set) var rotatedDeviceIDs: [String] = []
    private var remainingRotationFailures = 0

    var registeredDeviceID: String? { identity.registeredDeviceID }

    init(identity: ManagedConnectionMobileIdentity) {
        self.identity = identity
    }

    func loadOrCreate() throws -> ManagedConnectionMobileIdentity { identity }

    func rememberRegisteredDeviceID(_ id: String) {
        identity = ManagedConnectionMobileIdentity(
            installationID: identity.installationID,
            deviceToken: identity.deviceToken,
            registeredDeviceID: id
        )
    }

    func failNextCredentialRotations(_ count: Int = 1) {
        remainingRotationFailures = count
    }

    func rotateCredentialAfterRevocation(deviceID: String) throws {
        guard identity.registeredDeviceID == deviceID else { return }
        if remainingRotationFailures > 0 {
            remainingRotationFailures -= 1
            throw URLError(.cannotWriteToFile)
        }
        rotatedDeviceIDs.append(deviceID)
        identity = ManagedConnectionMobileIdentity(
            installationID: identity.installationID,
            deviceToken: ManagedConnectionDeviceStoreTests.token(byte: 9),
            registeredDeviceID: nil
        )
    }
}

private actor MIM260DeviceAPIFake: ManagedConnectionDeviceAPIClient {
    struct AuthorizedRequest: Equatable, Sendable {
        let requestID: String
        let mobileKey: String
        let macKey: String
        let pairingMacKey: String
        let grant: String
    }

    let now: Date
    private(set) var registrationCount = 0
    private(set) var lastRegisteredInstallationID: String?
    private(set) var lastRegisteredDeviceToken: String?
    private(set) var authorizationCount = 0
    private(set) var lastAuthorizedRequest: AuthorizedRequest?
    private(set) var lastManagementEvidence: (app: String, transaction: String)?
    private(set) var removedDeviceIDs: [String] = []
    private(set) var managementSessionCount = 0
    private(set) var listManagementTokens: [String] = []
    private(set) var removeManagementTokens: [String] = []
    private var needsOwnershipProof = false
    private var nextCredentialConflict = false
    private(set) var lastOwnershipRequest: ManagedPairingOwnershipRequest?
    private var registrationFailure: ManagedConnectionDeviceAPIError?
    private var removalFailure: ManagedConnectionDeviceAPIError?
    private var listFailures: [ManagedConnectionDeviceAPIError?] = []
    private var removalFailures: [ManagedConnectionDeviceAPIError?] = []
    private var devices: [ManagedConnectionDevice] = []
    private var shouldBlockNextList = false
    private var blockedListContinuation: CheckedContinuation<Void, Never>?
    private var blockedListWaiters: [CheckedContinuation<Void, Never>] = []
    private var distinctRedemptionTokens = false
    private var shouldBlockNextRedemptionSession = false
    private var blockedRedemptionContinuation: CheckedContinuation<Void, Never>?
    private var blockedRedemptionWaiters: [CheckedContinuation<Void, Never>] = []
    private var shouldBlockNextRemove = false
    private var blockedRemoveContinuation: CheckedContinuation<Void, Never>?
    private var blockedRemoveWaiters: [CheckedContinuation<Void, Never>] = []

    init(now: Date) {
        self.now = now
    }

    func requireOwnershipProof() { needsOwnershipProof = true }
    func failNextRegistrationWithCredentialConflict() { nextCredentialConflict = true }

    func nodeOwnershipChallenge(deviceToken: String, request: ManagedPairingOwnershipRequest) async throws -> ManagedNodeOwnershipChallenge {
        ManagedNodeOwnershipChallenge(challengeId: "10000000-0000-4000-8000-000000000001", challengePublicKey: "challenge-key", expiresAt: now.addingTimeInterval(120))
    }

    func authorizePairing(deviceToken: String, request: ManagedPairingOwnershipRequest) async throws -> ManagedConnectionPairingSession {
        lastOwnershipRequest = request
        needsOwnershipProof = false
        return try await authorizePairing(deviceToken: deviceToken, requestID: request.requestId,
            macInstallationID: request.macInstallationId, mobileTailcatPublicKey: request.mobileTailcatPublicKey,
            macTailcatPublicKey: request.macTailcatPublicKey, pairingMacTailcatPublicKey: request.pairingMacTailcatPublicKey,
            managedPairingGrant: request.managedPairingGrant)
    }

    func setRegistrationFailure(_ error: ManagedConnectionDeviceAPIError) {
        registrationFailure = error
    }

    func setDevices(_ devices: [ManagedConnectionDevice]) {
        self.devices = devices
    }

    func setRemovalFailure(_ error: ManagedConnectionDeviceAPIError?) {
        removalFailure = error
    }

    func setListFailures(_ failures: [ManagedConnectionDeviceAPIError?]) {
        listFailures = failures
    }

    func setRemovalFailures(_ failures: [ManagedConnectionDeviceAPIError?]) {
        removalFailures = failures
    }

    func blockNextDeviceList() {
        shouldBlockNextList = true
    }

    func waitForBlockedDeviceList() async {
        guard blockedListContinuation == nil else { return }
        await withCheckedContinuation { continuation in
            guard blockedListContinuation == nil else {
                continuation.resume()
                return
            }
            blockedListWaiters.append(continuation)
        }
    }

    func releaseBlockedDeviceList() {
        blockedListContinuation?.resume()
        blockedListContinuation = nil
    }

    func useCodeScopedRedemptionTokens() {
        distinctRedemptionTokens = true
    }

    func blockNextRedemptionSession() {
        shouldBlockNextRedemptionSession = true
    }

    func waitForBlockedRedemptionSession() async {
        guard blockedRedemptionContinuation == nil else { return }
        await withCheckedContinuation { continuation in
            guard blockedRedemptionContinuation == nil else {
                continuation.resume()
                return
            }
            blockedRedemptionWaiters.append(continuation)
        }
    }

    func releaseBlockedRedemptionSession() {
        blockedRedemptionContinuation?.resume()
        blockedRedemptionContinuation = nil
    }

    func blockNextRemove() {
        shouldBlockNextRemove = true
    }

    func waitForBlockedRemove() async {
        guard blockedRemoveContinuation == nil else { return }
        await withCheckedContinuation { continuation in
            guard blockedRemoveContinuation == nil else {
                continuation.resume()
                return
            }
            blockedRemoveWaiters.append(continuation)
        }
    }

    func releaseBlockedRemove() {
        blockedRemoveContinuation?.resume()
        blockedRemoveContinuation = nil
    }

    func registerMobileDevice(
        entitlementToken: String,
        installationID: String,
        deviceToken: String
    ) async throws -> ManagedConnectionDeviceRegistration {
        registrationCount += 1
        lastRegisteredInstallationID = installationID
        lastRegisteredDeviceToken = deviceToken
        if nextCredentialConflict {
            nextCredentialConflict = false
            throw ManagedConnectionDeviceAPIError.rejected(code: "device_token_conflict", deviceType: nil, limit: nil)
        }
        if let registrationFailure { throw registrationFailure }
        return ManagedConnectionDeviceRegistration(
            device: ManagedConnectionDevice(
                id: "mobile-device-id",
                deviceType: .mobile,
                createdAt: now
            ),
            created: registrationCount == 1
        )
    }

    func authorizePairing(
        deviceToken: String,
        requestID: String,
        macInstallationID: String,
        mobileTailcatPublicKey: String,
        macTailcatPublicKey: String,
        pairingMacTailcatPublicKey: String,
        managedPairingGrant: String
    ) async throws -> ManagedConnectionPairingSession {
        authorizationCount += 1
        if needsOwnershipProof { throw ManagedConnectionDeviceAPIError.rejected(code: "node_public_key_conflict", deviceType: nil, limit: nil) }
        lastAuthorizedRequest = AuthorizedRequest(
            requestID: requestID,
            mobileKey: mobileTailcatPublicKey,
            macKey: macTailcatPublicKey,
            pairingMacKey: pairingMacTailcatPublicKey,
            grant: managedPairingGrant
        )
        return ManagedConnectionPairingSession(
            id: "30000000-0000-4000-8000-000000000001",
            expiresAt: now.addingTimeInterval(600),
            macSlot: .reserved,
            created: true
        )
    }

    func createManagementSession(
        signedAppTransaction: String,
        signedTransaction: String
    ) async throws -> ManagedConnectionManagementSession {
        managementSessionCount += 1
        lastManagementEvidence = (signedAppTransaction, signedTransaction)
        return ManagedConnectionManagementSession(
            token: "management-token-\(managementSessionCount)-that-is-long-enough",
            expiresAt: now.addingTimeInterval(600)
        )
    }

    private(set) var redemptionManagementCodes: [String] = []

    func createManagementSession(redemptionCode: String) async throws -> ManagedConnectionManagementSession {
        redemptionManagementCodes.append(redemptionCode)
        if shouldBlockNextRedemptionSession {
            shouldBlockNextRedemptionSession = false
            blockedRedemptionWaiters.forEach { $0.resume() }
            blockedRedemptionWaiters.removeAll()
            await withCheckedContinuation { continuation in
                blockedRedemptionContinuation = continuation
            }
        }
        let token = distinctRedemptionTokens
            ? "redemption-token-\(redemptionCode)"
            : "redemption-management-token-that-is-long-enough"
        return ManagedConnectionManagementSession(
            token: token,
            expiresAt: now.addingTimeInterval(600)
        )
    }

    func listDevices(managementToken: String) async throws -> [ManagedConnectionDevice] {
        listManagementTokens.append(managementToken)
        if shouldBlockNextList {
            shouldBlockNextList = false
            blockedListWaiters.forEach { $0.resume() }
            blockedListWaiters.removeAll()
            await withCheckedContinuation { continuation in
                blockedListContinuation = continuation
            }
        }
        if !listFailures.isEmpty, let failure = listFailures.removeFirst() {
            throw failure
        }
        return devices
    }

    func removeDevice(id: String, managementToken: String) async throws {
        removeManagementTokens.append(managementToken)
        if shouldBlockNextRemove {
            shouldBlockNextRemove = false
            blockedRemoveWaiters.forEach { $0.resume() }
            blockedRemoveWaiters.removeAll()
            await withCheckedContinuation { continuation in
                blockedRemoveContinuation = continuation
            }
        }
        if !removalFailures.isEmpty, let failure = removalFailures.removeFirst() {
            throw failure
        }
        if let removalFailure { throw removalFailure }
        removedDeviceIDs.append(id)
        devices.removeAll { $0.id == id }
    }
}
