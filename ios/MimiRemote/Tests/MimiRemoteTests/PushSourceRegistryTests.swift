import Foundation
import XCTest
@testable import MimiRemote

@MainActor
final class PushSourceRegistryTests: XCTestCase {
    func testTwoSourcesSurviveRestartRenewIndependentlyAndForgetOnlyOne() async throws {
        let flow = try Flow()
        defer { flow.close() }
        await flow.sync("a")
        await flow.sync("b")
        XCTAssertEqual(flow.store.notificationProfileIDs, ["a", "b"])
        XCTAssertEqual(SourceTransport.issues, 2)
        let first = try flow.record("a")
        let second = try flow.record("b")
        XCTAssertNotEqual(first.current?.ticket, second.current?.ticket)
        flow.restart()
        XCTAssertEqual(flow.store.notificationProfileIDs, ["a", "b"])
        await flow.sync("a")
        XCTAssertEqual(SourceTransport.issues, 2)
        SourceTransport.pause("a")
        await flow.sync("a")
        XCTAssertEqual(SourceTransport.issues, 3)
        XCTAssertEqual(try flow.record("a").version, 2)
        XCTAssertEqual(try flow.record("b").version, second.version)
        await flow.store.forgetSource("a", client: flow.client("a"))
        XCTAssertNil(try flow.read("a"))
        XCTAssertEqual(flow.store.notificationProfileIDs, ["b"])
        XCTAssertTrue(SourceTransport.contains("b"))
        XCTAssertFalse(SourceTransport.contains("a"))
        XCTAssertEqual(SourceTransport.revoked, 2)
    }

    func testLostResponseRestoresCandidateWithoutSecondIssueOrSecondPut() async throws {
        let flow = try Flow()
        defer { flow.close() }
        SourceTransport.loseResponse()
        await flow.sync("a")
        XCTAssertNotNil(try flow.record("a").candidate)
        flow.restart()
        await flow.sync("a")
        XCTAssertNil(try flow.record("a").candidate)
        XCTAssertEqual(try flow.record("a").version, 1)
        XCTAssertEqual(SourceTransport.puts, 1)
        XCTAssertEqual(SourceTransport.issues, 1)
        XCTAssertEqual(SourceTransport.revoked, 0)
        XCTAssertEqual(flow.store.notificationProfileIDs, ["a"])
    }

    func testLostResponseThenRetirementRequiresFreshTicket() async throws {
        let flow = try Flow()
        defer { flow.close() }
        SourceTransport.loseResponse()
        await flow.sync("a")
        SourceTransport.retire("a")
        await flow.sync("a")
        XCTAssertEqual(SourceTransport.issues, 2)
        XCTAssertEqual(SourceTransport.revoked, 1)
        XCTAssertEqual(flow.store.notificationProfileIDs, ["a"])
    }

    func testWrongHostAndLockedKeychainDoNotReplaceAnExistingRegistration() async throws {
        let flow = try Flow()
        defer { flow.close() }
        await flow.sync("a")
        let before = try flow.record("a")
        await flow.store.synchronize(client: flow.client("b"), profileID: "a", expectedTag: "a")
        XCTAssertEqual(flow.store.sourceWarnings["a"], "ui.push_source_changed")
        flow.keychain.forcedCopyStatus = errSecInteractionNotAllowed
        await flow.sync("a")
        flow.keychain.forcedCopyStatus = nil
        XCTAssertTrue(before.current?.ticket == (try flow.record("a")).current?.ticket)
        XCTAssertEqual(SourceTransport.issues, 1)
        XCTAssertEqual(SourceTransport.puts, 1)
    }

    func testCloseWhileRegisteringIsRetriedAcrossRestart() async throws {
        let flow = try Flow()
        defer { flow.close() }
        await flow.sync("a")
        await flow.sync("b")
        flow.store.setNotificationsEnabled(false)
        flow.restart()
        XCTAssertTrue(flow.store.hasPendingDisable)
        XCTAssertTrue(flow.store.notificationProfileIDs.isEmpty)
        await flow.store.forgetSource("a", client: nil)
        await flow.store.forgetSource("b", client: flow.client("b"))
        XCTAssertEqual(SourceTransport.revoked, 2)
        XCTAssertFalse(flow.store.hasPendingDisable)
    }

    func testMaintenanceSkipsHealthySourceUntilTokenChangeOrExpiry() async throws {
        let flow = try Flow()
        defer { flow.close() }
        await flow.sync("a")
        let registry = try flow.registry()
        let fingerprint = try flow.record("a").current?.fingerprint
        XCTAssertFalse(registry.due("a", tokenFingerprint: fingerprint))
        XCTAssertTrue(registry.due("a", tokenFingerprint: "changed"))
        XCTAssertTrue(registry.due("a", tokenFingerprint: fingerprint, now: Date().addingTimeInterval(3700)))
        XCTAssertTrue(registry.due("b", tokenFingerprint: fingerprint))
    }

    @MainActor
    private final class Flow {
        let suite = UUID().uuidString
        let defaults: UserDefaults
        let keychain = TestKeychainOperations()
        let session: URLSession
        var store: LockScreenApprovalStore!

        init() throws {
            SourceTransport.reset()
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [SourceTransport.self]
            session = URLSession(configuration: config)
            restart()
        }

        func restart() {
            let transport = session
            store = LockScreenApprovalStore(
                defaults: defaults, ticketStore: PushTicketStore(keychain: keychain),
                identityStore: PushInstallationIdentityStore(keychain: keychain), clearNotificationTitleCache: {},
                providerClientFactory: { PushProviderClient(baseURL: $0, session: transport) },
                requestAuthorization: { true }
            )
            store.handleDeviceToken(Data([0x77]))
        }

        func registry() throws -> PushSourceRegistry {
            let identity = try XCTUnwrap(PushInstallationIdentityStore(keychain: keychain).load())
            return PushSourceRegistry(defaults: defaults, tickets: .init(keychain: keychain),
                                      identity: identity, provider: { PushProviderClient(baseURL: $0) })
        }

        func read(_ id: String) throws -> PushSourceRegistry.Registration? { try registry().read(id) }
        func record(_ id: String) throws -> PushSourceRegistry.Registration { try XCTUnwrap(read(id)) }

        func client(_ id: String) -> AgentAPIClient {
            AgentAPIClient(endpoint: "https://\(id).example", token: "fixture", session: session)
        }

        func sync(_ id: String) async {
            await store.synchronize(client: client(id), profileID: id, expectedTag: id)
        }

        func close() {
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: suite)
            SourceTransport.reset()
        }
    }
}

/// 全部流量由 URLProtocol 在本进程响应，包括签发和撤销。
private final class SourceTransport: URLProtocol {
    private struct Entry {
        let proof: String
        var response: [String: Any]
    }
    private static let lock = NSLock()
    private static var entries = [String: Entry]()
    private static var lost = false
    private static var issued = 0
    private static var deletions = 0
    private static var writes = 0
    static var issues: Int { lock.withLock { issued } }
    static var revoked: Int { lock.withLock { deletions } }
    static var puts: Int { lock.withLock { writes } }
    static func contains(_ id: String) -> Bool { lock.withLock { entries[id] != nil } }
    static func loseResponse() { lock.withLock { lost = true } }
    static func retire(_ id: String) { lock.withLock { entries[id] = nil } }
    static func pause(_ id: String) {
        lock.withLock {
            entries[id]?.response["status"] = "paused"
            entries[id]?.response["reason"] = "invalid_ticket"
        }
    }
    static func reset() {
        lock.withLock { entries = [:]; lost = false; issued = 0; deletions = 0; writes = 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let (status, json) = Self.lock.withLock { handle(url) }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func handle(_ url: URL) -> (Int, [String: Any]) {
        let id = String(url.host!.prefix(1))
        if url.path.hasSuffix("/status") {
            return (200, ["enabled": true, "provider_configured": true, "profile_id": id,
                          "supports_registration_v2": true, "supports_terminal_only": true, "devices": []])
        }
        if url.path.hasSuffix("/ticket") {
            Self.issued += 1
            return (200, ["ticket": "synthetic-\(Self.issued)", "expires_at": "2099-01-01T00:00:00Z"])
        }
        if url.path.hasSuffix("/revoke") {
            Self.deletions += 1
            return (200, [:])
        }
        guard url.path == "/api/push/v2/registration" else { return (404, [:]) }
        let current = Self.entries[id]
        guard request.value(forHTTPHeaderField: "X-Mimi-Push-Ticket") == current?.proof ||
                (current == nil && request.httpMethod == "GET") else { return (403, [:]) }
        if request.httpMethod == "GET" {
            let device = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
            return (200, current?.response ?? ["device_id": device, "status": "missing", "registration_version": 0])
        }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                guard n > 0 else { break }
                data.append(contentsOf: buffer.prefix(n))
            }
        }
        guard var fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = fields["registration_version"] as? Int,
              version == current?.response["registration_version"] as? Int ?? 0 else { return (409, [:]) }
        if request.httpMethod == "DELETE" {
            Self.entries[id] = nil
            return (200, ["removed": true])
        }
        guard let proof = fields.removeValue(forKey: "ticket") as? String else { return (400, [:]) }
        Self.writes += 1
        fields["registration_version"] = version + 1
        fields["status"] = "active"
        Self.entries[id] = Entry(proof: proof, response: fields)
        if Self.lost {
            Self.lost = false
            return (502, [:])
        }
        return (200, fields)
    }
}
