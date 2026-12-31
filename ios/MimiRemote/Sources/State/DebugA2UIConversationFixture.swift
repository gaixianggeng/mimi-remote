#if DEBUG
import CryptoKit
import Foundation
import os
import SwiftUI

/// P0.3 对话内联 A2UI 端到端调试夹具（仅 `#if DEBUG`，通过 `--debug-a2ui-conversation` 启动）。
///
/// 走真实的 `CodexAppServerSessionRuntime`、`CodexInboundFrame`、`CodexHTMLCatalog`、
/// `POST /api/artifacts/read`（`URLProtocol`）、`SessionStore`、`A2UIConversationController`、
/// `ConversationView` 与 `ComposerView`，不访问外网、不触发真实模型或 OAuth、不污染宿主默认配置。
@MainActor
struct DebugA2UIConversationFixture: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @StateObject private var isolatedAppStore: AppStore
    @StateObject private var store: SessionStore

    init() {
        let args = ProcessInfo.processInfo.arguments
        let provider = Self.parsedArgument("--debug-a2ui-runtime", in: args) ?? "codex"
        let negotiated = !args.contains("--debug-a2ui-unnegotiated")
        let errorMode = Self.parsedArgument("--debug-a2ui-error", in: args)

        let suiteName = "MimiRemote.DebugA2UIConversation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        let appStore = AppStore(
            defaults: defaults,
            tokenStore: TokenStore(keychain: DebugA2UIConversationKeychain())
        )
        if negotiated {
            appStore.replaceCapabilityNegotiation(
                .init(
                    wasNegotiated: true,
                    declared: [CodexHTMLAccess.htmlCapability, CodexHTMLAccess.a2uiCapability],
                    statuses: []
                ),
                preserving: appStore.activeHostState
            )
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DebugA2UIConversationProtocol.self]
        DebugA2UIConversationProtocol.configure(errorMode: errorMode)

        let project = AgentProject(
            id: "a2ui-conv-project",
            name: "A2UI Integration",
            path: "/tmp/a2ui-conv-fixture"
        )
        let sessionID = "\(provider)-a2ui-session"
        let transport = DebugA2UIConversationTransport(
            sessionID: sessionID,
            turnID: "turn-a2ui-1",
            itemID: "item-a2ui-1",
            runtimeProvider: provider
        )
        let runtime = DebugA2UIConversationTransport.makeRuntime(
            provider: provider,
            allowsA2UI: negotiated,
            transport: transport,
            configuration: configuration,
            project: project
        )
        let apiClient = CodexAppServerSessionAPIClient(runtime: runtime)
        let fileClient = AgentAPIClient(
            endpoint: DebugA2UIConversationProtocol.endpoint,
            token: DebugA2UIConversationProtocol.token,
            session: URLSession(configuration: configuration)
        )

        let conversation = ConversationStore()
        let store = SessionStore(
            appStore: appStore,
            conversationStore: conversation,
            logStore: LogStore(),
            clientFactory: { apiClient },
            workspaceHostClientFactory: { fileClient }
        )

        let date = Date(timeIntervalSince1970: 1_785_005_400)
        let session = AgentSession(
            id: sessionID,
            projectID: project.id,
            project: project.name,
            dir: project.path,
            title: "A2UI Conversation",
            status: "history",
            source: provider,
            runtimeProvider: provider,
            resumeID: sessionID,
            createdAt: date,
            updatedAt: date,
            canAcceptDirectInput: true
        )
        store.projects = [project]
        store.sidebarProjects = [project]
        store.sessions = [session]
        store.selectedProjectID = project.id
        store.selectedSessionID = session.id

        if args.contains("--debug-a2ui-existing-draft") {
            let seeded = ComposerDraftSnapshot(
                text: L10n.text("ui.debug_a2ui_existing_draft"),
                attachments: [.image(url: "data:image/jpeg;base64,AA==", detail: .auto)],
                voiceDraftNeedsReview: false
            )
            store.saveComposerDraft(seeded, for: .session(session.id))
        }

        let prose = """
        Proposed rollout configuration is ready.

        Adjust the options below or inspect `plans/rollout.a2ui.jsonl`.
        """
        let notification = CodexAppServerNotification(
            method: "item/completed",
            params: .object([
                "threadId": .string(session.id),
                "turnId": .string("turn-a2ui-1"),
                "item": .object([
                    "type": .string("agentMessage"),
                    "id": .string("item-a2ui-1"),
                    "text": .string(prose),
                    "phase": .string("final_answer"),
                    "status": .string("completed")
                ])
            ])
        )
        var projector = CodexAppServerEventProjector()
        if case let .messageCompleted(message, metadata) = projector.project(notification) {
            conversation.completeMessage(message, metadata: metadata, fallbackSessionID: session.id)
        }

        if negotiated {
            let descriptor = A2UIArtifactDescriptor(
                sessionID: session.id,
                item: HTMLArtifact.Item(turnID: "turn-a2ui-1", itemID: "item-a2ui-1")!,
                blockID: DebugA2UIConversationTransport.blockID,
                anchor: 0,
                relativePath: "plans/rollout.a2ui.jsonl"
            )
            store.applyA2UIArtifactEvent(
                .granted(runtimeProvider: provider, descriptors: [descriptor])
            )
        }

        _isolatedAppStore = StateObject(wrappedValue: appStore)
        _store = StateObject(wrappedValue: store)
    }

    var body: some View {
        ConversationView()
            .clipped()
            .preferredColorScheme(themeStore.preferredColorScheme)
            .environmentObject(isolatedAppStore)
            .environmentObject(store)
            .environmentObject(store.conversationStore)
    }

    private static func parsedArgument(_ prefix: String, in args: [String]) -> String? {
        let eqPrefix = prefix + "="
        if let value = args.first(where: { $0.hasPrefix(eqPrefix) }) {
            return String(value.dropFirst(eqPrefix.count))
        }
        if let idx = args.firstIndex(of: prefix), args.indices.contains(idx + 1) {
            return args[idx + 1]
        }
        return nil
    }
}

final class DebugA2UIConversationTransport: CodexAppServerTransport {
    static let blockID = "11223344556677889900aabbccddeeff"
    static let artifactID = "ffeeddccbbaa00998877665544332211"

    private let sessionID: SessionID
    private let turnID: TurnID
    private let itemID: String
    private let runtimeProvider: String
    private let lock = NSLock()
    private var inbound: [String] = []
    private var waiter: CheckedContinuation<String?, Error>?
    private var closed = false

    init(sessionID: SessionID, turnID: TurnID, itemID: String, runtimeProvider: String) {
        self.sessionID = sessionID
        self.turnID = turnID
        self.itemID = itemID
        self.runtimeProvider = runtimeProvider
    }

    func connect(url: URL, token: String) async throws {}

    func connect(url: URL, token: String, htmlBinding: String?, artifactCapabilities: String?) async throws {
        // 首次建连即注入一条包含 A2UI 块的实时 item/completed 帧，让连接目录持有真实的 artifactId 授权。
        let event: [String: Any] = [
            "method": "item/completed",
            "params": [
                "threadId": sessionID,
                "turnId": turnID,
                "item": [
                    "id": itemID,
                    "type": "agentMessage",
                    "text": "Review `plans/rollout.a2ui.jsonl`.",
                    "phase": "final_answer",
                    "status": "completed"
                ]
            ],
            "mimiPresentation": [
                "blocks": [[
                    "blockId": Self.blockID,
                    "artifactId": Self.artifactID,
                    "threadId": sessionID,
                    "turnId": turnID,
                    "itemId": itemID,
                    "anchor": 0,
                    "kind": "a2ui",
                    "relativePath": "plans/rollout.a2ui.jsonl"
                ]]
            ]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: event),
           let text = String(data: data, encoding: .utf8) {
            enqueue(text)
        }
    }

    func send(_ text: String) async throws {
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let method = object["method"] as? String else { return }
        guard let id = object["id"] else { return }

        let response: [String: Any]
        switch method {
        case "initialize":
            response = ["id": id, "result": ["userAgent": "debug-a2ui-fixture"]]
        case "thread/items/list":
            response = [
                "id": id,
                "result": [
                    "data": [[
                        "turnId": turnID,
                        "turnStatus": "completed",
                        "item": [
                            "id": itemID,
                            "type": "agentMessage",
                            "text": "Review `plans/rollout.a2ui.jsonl`.",
                            "phase": "final_answer",
                            "status": "completed"
                        ]
                    ]],
                    "nextCursor": NSNull()
                ],
                "mimiPresentation": [
                    "blocks": [[
                        "blockId": Self.blockID,
                        "artifactId": Self.artifactID,
                        "threadId": sessionID,
                        "turnId": turnID,
                        "itemId": itemID,
                        "anchor": 0,
                        "kind": "a2ui",
                        "relativePath": "plans/rollout.a2ui.jsonl"
                    ]]
                ]
            ]
        default:
            response = ["id": id, "result": [:]]
        }
        let data = try JSONSerialization.data(withJSONObject: response)
        enqueue(String(decoding: data, as: UTF8.self))
    }

    func receive() async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if !inbound.isEmpty {
                let next = inbound.removeFirst()
                lock.unlock()
                continuation.resume(returning: next)
            } else if closed {
                lock.unlock()
                continuation.resume(returning: nil)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }

    func close() async {
        lock.lock()
        closed = true
        let pending = waiter
        waiter = nil
        lock.unlock()
        pending?.resume(returning: nil)
    }

    private func enqueue(_ text: String) {
        lock.lock()
        if let pending = waiter {
            waiter = nil
            lock.unlock()
            pending.resume(returning: text)
        } else {
            inbound.append(text)
            lock.unlock()
        }
    }

    static func makeRuntime(
        provider: String,
        allowsA2UI: Bool,
        transport: DebugA2UIConversationTransport,
        configuration: URLSessionConfiguration,
        project: AgentProject
    ) -> CodexAppServerSessionRuntime {
        let wsURL = provider == "codex"
            ? "wss://a2ui-conv-fixture.invalid/api/app-server/ws"
            : "wss://a2ui-conv-fixture.invalid/api/app-server/ws?runtime=\(provider)"
        let channel = CodexAppServerChannelMetadata(
            id: provider,
            runtimeID: provider,
            title: provider.capitalized,
            provider: provider,
            type: "app_server",
            protocolName: nil,
            enabled: true,
            gatewayWSURL: wsURL,
            gatewayAvailable: true,
            managed: true,
            experimental: nil,
            lifecycle: nil,
            bridge: nil,
            methods: ["thread/items/list", "thread/turns/list", "thread/read", "thread/resume"],
            capabilities: nil
        )
        let config = CodexAppServerConfigResponse(
            gatewayWSURL: wsURL,
            runtime: .init(
                type: provider,
                transport: "local",
                managed: true,
                gatewayAvailable: true,
                upstreamConfigured: true,
                running: true,
                initialized: true,
                pendingRequests: 0
            ),
            channels: [channel],
            projects: [project],
            policy: .init(
                allowedMethods: ["thread/items/list", "thread/turns/list", "thread/read", "thread/resume"],
                projectsSource: "fixture"
            )
        )
        return CodexAppServerSessionRuntime(
            endpoint: DebugA2UIConversationProtocol.endpoint,
            token: DebugA2UIConversationProtocol.token,
            runtimeProvider: provider,
            allowsA2UIArtifact: allowsA2UI,
            transportFactory: { transport },
            a2uiReader: A2UIArtifactReader(configuration: configuration),
            initialConfig: config,
            configProvider: { config }
        )
    }
}

final class DebugA2UIConversationProtocol: URLProtocol {
    static let endpoint = "https://a2ui-conv-fixture.invalid"
    static let token = "a2ui-fixture-token"

    private static let errorModeLock = OSAllocatedUnfairLock<String?>(initialState: nil)

    static func configure(errorMode: String?) {
        errorModeLock.withLock { $0 = errorMode }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url,
              url.host == "a2ui-conv-fixture.invalid",
              url.path == "/api/artifacts/read",
              request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.token)",
              request.value(forHTTPHeaderField: CodexHTMLAccess.header)?.count == 64,
              let stream = request.httpBody.map({ InputStream(data: $0) }) ?? request.httpBodyStream else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        stream.open()
        defer { stream.close() }
        let input = (try? JSONSerialization.jsonObject(with: stream)) as? [String: String]
        guard input?["artifactId"] == DebugA2UIConversationTransport.artifactID else {
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let mode = Self.errorModeLock.withLock { $0 }
        switch mode {
        case "413":
            respond(url: url, status: 413, headers: [:], body: Data())
        case "429":
            respond(url: url, status: 429, headers: ["Retry-After": "2"], body: Data())
        case "404_missing":
            respond(
                url: url,
                status: 404,
                headers: [CodexHTMLAccess.errorHeader: CodexHTMLAccess.fileNotFoundError],
                body: Data()
            )
        case "401":
            respond(url: url, status: 401, headers: [:], body: Data())
        case "malformed":
            let bad = Data("{\"version\":\"1.0\",\"createSurface\":{\"surfaceId\":\"bad\",\"components\":[]}}".utf8)
            let version = SHA256.hash(data: bad).map { String(format: "%02x", $0) }.joined()
            respond(
                url: url,
                status: 200,
                headers: ["Content-Type": "application/octet-stream", "X-Mimi-Content-Version": version],
                body: bad
            )
        default:
            let payload = Data(A2UIP0Prompt.writableExampleJSONL.utf8)
            let version = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            if input?["knownContentVersion"] == version {
                respond(url: url, status: 204, headers: ["X-Mimi-Content-Version": version], body: Data())
            } else {
                respond(
                    url: url,
                    status: 200,
                    headers: [
                        "Content-Type": "application/octet-stream",
                        "X-Mimi-Content-Version": version
                    ],
                    body: payload
                )
            }
        }
    }

    private func respond(url: URL, status: Int, headers: [String: String], body: Data) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !body.isEmpty {
            client?.urlProtocol(self, didLoad: body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class DebugA2UIConversationKeychain: KeychainOperating {
    func copyMatching(_ query: CFDictionary, result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
        errSecItemNotFound
    }
    func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus {
        errSecItemNotFound
    }
    func add(_ attributes: CFDictionary) -> OSStatus { errSecSuccess }
    func delete(_ query: CFDictionary) -> OSStatus { errSecSuccess }
}
#endif
