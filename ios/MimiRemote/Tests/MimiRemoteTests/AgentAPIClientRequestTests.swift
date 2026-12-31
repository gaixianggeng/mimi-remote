import Foundation
import XCTest
@testable import MimiRemote

/// 这组测试锁定移动端到 agentd 的 REST 请求契约。
///
/// 上层 SessionStore 测试会注入 mock API；这里专门拦截真实 URLSession 请求，
/// 以便后端路由、鉴权、字段名或危险操作确认参数发生漂移时立即失败。
final class AgentAPIClientRequestTests: XCTestCase {
    func testStructuredFileAccessErrorKeepsPermissionMetadata() throws {
        let data = Data(#"{"error":"operation not permitted","code":"file_access_denied","permission_domain":"documents","action":"allow_on_mac"}"#.utf8)

        let error = try XCTUnwrap(FileAccessAPIError.decode(status: 403, data: data))

        XCTAssertEqual(error.status, 403)
        XCTAssertEqual(error.message, "operation not permitted")
        XCTAssertEqual(error.code, .fileAccessDenied)
        XCTAssertEqual(error.permissionDomain, .documents)
        XCTAssertEqual(error.action, "allow_on_mac")
    }

    func testReadFileThrowsStructuredFileAccessError() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StructuredFileErrorURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = AgentAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "file-error-token",
            session: session
        )

        do {
            _ = try await client.readFile(path: "/Users/demo/Documents/example.md")
            XCTFail("结构化文件权限响应必须抛出 FileAccessAPIError")
        } catch let error as FileAccessAPIError {
            XCTAssertEqual(error.code, .fileAccessDenied)
            XCTAssertEqual(error.permissionDomain, .documents)
            XCTAssertEqual(error.action, "allow_on_mac")
        } catch {
            XCTFail("应返回 FileAccessAPIError，实际为：\(error)")
        }
    }

    func testLegacyServerErrorIsNotDecodedAsStructuredFileError() {
        let data = Data(#"{"error":"路径不在允许范围内或不可访问"}"#.utf8)

        XCTAssertNil(FileAccessAPIError.decode(status: 403, data: data))
        XCTAssertEqual(
            FilePreviewErrorPresentation.message(for: AgentAPIError.server(status: 403, message: "legacy")),
            L10n.text("ui.the_file_is_not_within_authorization_or_is")
        )
    }

    func testFilePreviewErrorPresentationDistinguishesStructuredFailures() {
        func fileError(_ code: FileAccessErrorCode, _ domain: FilePermissionDomain?, status: Int = 403) -> FileAccessAPIError {
            FileAccessAPIError(status: status, message: "denied", code: code, permissionDomain: domain, action: nil)
        }

        XCTAssertEqual(
            FilePreviewErrorPresentation.message(for: fileError(.fileAccessDenied, .documents)),
            L10n.text("ui.file_preview_allow_documents_on_mac")
        )
        let photosGuidance = FilePreviewErrorPresentation.message(for: fileError(.fileAccessDenied, .photosLibrary))
        XCTAssertEqual(photosGuidance, L10n.text("ui.file_preview_allow_photos_library_on_mac"))
        XCTAssertTrue(photosGuidance.contains("agentd"))
        XCTAssertEqual(
            FilePreviewErrorPresentation.message(for: fileError(.fileAccessDenied, .other)),
            L10n.text("ui.file_preview_check_file_permissions_on_mac")
        )
        let hostNeutral = FilePreviewErrorPresentation.message(for: fileError(.fileAccessDenied, nil))
        XCTAssertEqual(hostNeutral, L10n.text("ui.file_preview_check_file_permissions_on_host"))
        XCTAssertFalse(hostNeutral.contains("Mac"), "没有权限域时宿主可能是 Linux 或 Windows，提示不能指向 Mac")
        XCTAssertEqual(
            FilePreviewErrorPresentation.message(for: fileError(.fileNotFound, nil)),
            L10n.text("ui.file_preview_file_not_found")
        )
        XCTAssertEqual(
            FilePreviewErrorPresentation.message(for: fileError(.fileReadFailed, nil, status: 500)),
            L10n.text("ui.file_preview_file_read_failed")
        )
        XCTAssertEqual(
            FilePreviewErrorPresentation.message(for: fileError(.pathOutsideScope, nil)),
            L10n.text("ui.file_preview_path_outside_scope")
        )
    }

    func testFilePreviewErrorPresentationUsesReadableRequestFailureMessages() {
        let decodingError = DecodingError.dataCorrupted(
            .init(codingPath: [], debugDescription: "Invalid preview fixture")
        )
        let cases: [(Error, String)] = [
            (URLError(.notConnectedToInternet), "ui.connection_diagnosis_no_network"),
            (URLError(.cannotConnectToHost), "ui.error_host_unreachable"),
            (AgentAPIError.server(status: 500, message: "JSON-RPC preview fixture"), "ui.error_host_error"),
            (AgentAPIError.decoding(decodingError), "ui.error_invalid_response")
        ]

        for (error, key) in cases {
            XCTAssertEqual(FilePreviewErrorPresentation.message(for: error), L10n.text(key))
        }
    }

    func testFilePreviewErrorPresentationKeepsSpecificPreviewGuidance() {
        let olderHost = L10n.text("ui.the_current_agentd_version_does_not_support_file")
        for status in [404, 405] {
            let error = AgentAPIError.server(status: status, message: "Legacy preview fixture")
            XCTAssertEqual(FilePreviewErrorPresentation.message(for: error), olderHost)
        }
        XCTAssertEqual(
            FilePreviewErrorPresentation.message(for: AgentAPIError.server(status: 413, message: "Too large")),
            L10n.text("ui.the_file_is_too_large_and_preview_is")
        )
        XCTAssertEqual(
            FilePreviewErrorPresentation.message(for: FilePreviewStoreError.invalidPayload),
            L10n.text("ui.file_preview_content_is_invalid")
        )
    }

    func testFileImageVariantsKeepLegacyBodyAndUseConditionalRequestHeader() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AgentAPIRequestStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = AgentAPIClient(endpoint: "https://fixture.invalid", token: "fixture", session: session)

        for (variant, version) in [(FileImageVariant.preview, Optional("v1")), (.original, nil)] {
            AgentAPIRequestStubURLProtocol.reset()
            do {
                _ = try await client.readImageFile(path: "/sample.png", variant: variant, ifVersion: version)
                XCTFail("Expected request-capture stub to return 500")
            } catch AgentAPIError.server(let status, _) {
                XCTAssertEqual(status, 500)
            }
            let request = try XCTUnwrap(AgentAPIRequestStubURLProtocol.lastRequest())
            XCTAssertEqual(request.url?.query, "variant=\(variant.rawValue)")
            XCTAssertEqual(request.url?.path, "/api/files/read")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Mimi-If-Content-Version"), version)
            let body = try XCTUnwrap(request.httpBody)
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body), ["path": "/sample.png"])
        }
    }

    func testFileImageDecodesLegacyContentAndVersionOnlyResponses() throws {
        let legacy = Data(#"{"path":"/a","name":"a","content_type":"image/png","size":1,"content_base64":"YQ=="}"#.utf8)
        guard case .content(let content, nil) = try JSONDecoder().decode(FileImageReadResponse.self, from: legacy) else {
            return XCTFail("Expected complete legacy image")
        }
        XCTAssertEqual(content.contentBase64, "YQ==")
        XCTAssertNil(content.originalByteCount)
        let derived = Data(#"{"path":"/a","name":"a.jpg","content_type":"image/jpeg","size":1,"content_base64":"YQ==","original_byte_count":42}"#.utf8)
        guard case .content(let preview, _) = try JSONDecoder().decode(FileImageReadResponse.self, from: derived) else {
            return XCTFail("Expected derived image")
        }
        XCTAssertEqual(preview.originalByteCount, 42)
        let unchanged = Data(#"{"unchanged":true,"contentVersion":"sample-version"}"#.utf8)
        guard case .unchanged(let version) = try JSONDecoder().decode(FileImageReadResponse.self, from: unchanged) else {
            return XCTFail("Expected unchanged image")
        }
        XCTAssertEqual(version, "sample-version")
        XCTAssertThrowsError(try JSONDecoder().decode(FileImageReadResponse.self, from: Data(#"{"unchanged":true}"#.utf8)))
    }

    func testEveryRESTRequestMatchesAgentDContract() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AgentAPIRequestStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let client = AgentAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "mobile-contract-token",
            session: session
        )
        let workspacePath = "/Users/demo/project"
        let criticalJourney = try criticalJourneyContractFixture()

        let contracts: [RESTRequestContract] = [
            .init("rollback relay", path: "/api/tailcat/managed-pairing-operations/30000000-0000-4000-8000-000000000001/rollback", method: "POST", timeout: 15, json: [:]) { client in
                try await client.rollbackManagedRelay(requestID: UUID(uuidString: "30000000-0000-4000-8000-000000000001")!)
            },
            .init("health", path: "/healthz", method: "GET", requiresAuth: false) { client in
                _ = try await client.health()
            },
            .init(
                "pair claim",
                path: criticalJourney.rest.pairClaim.path,
                method: criticalJourney.rest.pairClaim.method,
                requiresAuth: criticalJourney.rest.pairClaim.requiresAuth,
                timeout: PairingErrorMapper.explicitClaimTimeoutSeconds,
                headers: ["Accept": PairingErrorMapper.acceptMediaType],
                json: [
                    "endpoint": "http://100.64.0.8:8787",
                    "issued_at": "2026-07-23T10:00:00Z",
                    "expires_at": "2026-07-23T10:10:00Z",
                    "pair_sig": "signed-ticket"
                ]
            ) { client in
                _ = try await client.claimPairing(PairingClaimRequest(
                    endpoint: "http://100.64.0.8:8787",
                    issuedAt: "2026-07-23T10:00:00Z",
                    expiresAt: "2026-07-23T10:10:00Z",
                    pairSignature: "signed-ticket"
                ))
            },
            .init(
                "local pair claim",
                path: "/api/pair/local",
                method: "POST",
                requiresAuth: false,
                timeout: PairingErrorMapper.localDiscoveryTimeoutSeconds,
                headers: [
                    "X-Mimi-Local-Pairing": "1",
                    "Accept": PairingErrorMapper.acceptMediaType
                ]
            ) { client in
                _ = try await client.claimLocalPairing()
            },
            .init(
                "free tailcat route",
                path: "/api/tailcat/free-route",
                method: "POST",
                timeout: PairingErrorMapper.explicitClaimTimeoutSeconds,
                headers: ["Accept": PairingErrorMapper.acceptMediaType],
                json: ["client_key": "nodekey:mobile-client"]
            ) { client in
                _ = try await client.freeTailcatRoute(clientKey: "nodekey:mobile-client")
            },
            .init("version", path: "/api/version", method: "GET") { client in
                _ = try await client.version()
            },
            .init("app-server config", path: "/api/app-server/config", method: "GET") { client in
                _ = try await client.appServerConfig()
            },
            .init(
                "desktop preview", path: "/api/app-server/desktop-handoff", method: "POST", timeout: 16,
                json: ["thread_id": "original", "action": "prepare", "confirmed": false]
            ) { client in
                _ = try await client.desktopHandoff(.init(threadID: "original"))
            },
            .init(
                "confirmed desktop quit", path: "/api/app-server/desktop-handoff", method: "POST", timeout: 16,
                json: ["thread_id": "original", "action": "quit", "confirmation_id": "preview", "confirmed": true]
            ) { client in
                _ = try await client.desktopHandoff(.init(threadID: "original", confirming: "preview"))
            },
            .init(
                "desktop quit status", path: "/api/app-server/desktop-handoff", method: "POST", timeout: 3,
                json: ["thread_id": "original", "action": "status", "confirmation_id": "preview", "confirmed": false]
            ) { client in
                _ = try await client.desktopHandoff(.init(threadID: "original", checking: "preview"))
            },
            .init("relay diagnostics", path: "/api/diagnostics/relay", method: "GET") { client in
                _ = try await client.relayDiagnostics()
            },
            .init("tailscale path diagnostics", path: "/api/diagnostics/tailscale-path", method: "GET") { client in
                _ = try await client.tailscaleNetworkPath()
            },
            .init(
                "capability list",
                path: "/api/capabilities/list",
                method: "POST",
                json: ["path": workspacePath]
            ) { client in
                _ = try await client.capabilities(path: workspacePath)
            },
            .init("projects", path: "/api/projects", method: "GET") { client in
                _ = try await client.projects()
            },
            .init(
                "workspace resolve",
                path: "/api/workspaces/resolve",
                method: "POST",
                json: ["path": workspacePath]
            ) { client in
                _ = try await client.resolveWorkspace(path: workspacePath)
            },
            .init(
                "worktree create",
                path: "/api/worktrees/create",
                method: "POST",
                json: [
                    "path": workspacePath,
                    "name": "feature",
                    "base": "main",
                    "branch": "codex/contracts"
                ]
            ) { client in
                _ = try await client.createWorktree(
                    path: workspacePath,
                    name: "feature",
                    base: "main",
                    branch: "codex/contracts"
                )
            },
            .init(
                "worktree branches",
                path: "/api/worktrees/branches",
                method: "POST",
                json: ["path": workspacePath]
            ) { client in
                _ = try await client.worktreeBranches(path: workspacePath)
            },
            .init("worktree list", path: "/api/worktrees/list", method: "GET") { client in
                _ = try await client.listWorktrees()
            },
            .init(
                "worktree delete",
                path: "/api/worktrees/delete",
                method: "POST",
                json: ["path": workspacePath, "force": true]
            ) { client in
                _ = try await client.deleteWorktree(path: workspacePath, force: true)
            },
            .init("worktree prune", path: "/api/worktrees/prune", method: "POST") { client in
                _ = try await client.pruneMissingWorktrees()
            },
            .init(
                "worktree cleanup preview",
                path: "/api/worktrees/cleanup",
                method: "POST",
                json: [:]
            ) { client in
                _ = try await client.previewWorktreeCleanup()
            },
            .init(
                "worktree cleanup execute",
                path: "/api/worktrees/cleanup",
                method: "POST",
                json: [
                    "dry_run": false,
                    "confirm": true,
                    "paths": ["/Users/demo/worktrees/old"],
                    "plan_id": "cleanup-plan"
                ]
            ) { client in
                _ = try await client.executeWorktreeCleanup(
                    paths: ["/Users/demo/worktrees/old"],
                    planID: "cleanup-plan"
                )
            },
            .init(
                "directory list",
                path: "/api/directories/list",
                method: "POST",
                json: ["path": workspacePath]
            ) { client in
                _ = try await client.listDirectories(path: workspacePath)
            },
            .init(
                "file read",
                path: "/api/files/read",
                method: "POST",
                json: ["path": workspacePath + "/README.md"]
            ) { client in
                _ = try await client.readFile(path: workspacePath + "/README.md")
            },
            .init(
                "history media",
                path: "/api/app-server/history-media/media%2Fone%3Ftwo",
                method: "GET",
                requiresEncodedPath: true
            ) { client in
                _ = try await client.readHistoryMedia(id: "media/one?two")
            },
            .init(
                "history output",
                path: "/api/app-server/history-output/output%2Fone%3Ftwo",
                method: "GET",
                requiresEncodedPath: true
            ) { client in
                _ = try await client.readHistoryOutput(id: "output/one?two")
            },
            .init(
                "command action list",
                path: "/api/actions/list",
                method: "POST",
                json: ["path": workspacePath]
            ) { client in
                _ = try await client.commandActions(path: workspacePath)
            },
            .init(
                "command action run",
                path: "/api/actions/run",
                method: "POST",
                json: ["path": workspacePath, "id": "lint", "confirmed": true]
            ) { client in
                _ = try await client.runCommandAction(path: workspacePath, id: "lint", confirmed: true)
            },
            .init(
                "git status",
                path: "/api/git/status",
                method: "POST",
                json: ["path": workspacePath]
            ) { client in
                _ = try await client.gitStatus(path: workspacePath)
            },
            .init(
                "git status summary",
                path: "/api/git/status",
                method: "POST",
                json: ["path": workspacePath, "summary_only": true]
            ) { client in
                _ = try await client.gitStatus(path: workspacePath, summaryOnly: true)
            },
            .init(
                "git file action",
                path: "/api/git/action",
                method: "POST",
                json: ["path": workspacePath, "action": "stage", "files": ["README.md"]]
            ) { client in
                _ = try await client.gitAction(path: workspacePath, action: .stage, files: ["README.md"])
            },
            .init(
                "git patch action",
                path: "/api/git/action",
                method: "POST",
                json: [
                    "path": workspacePath,
                    "action": "stage_patch",
                    "files": [],
                    "patch": "@@ -1 +1 @@\n-old\n+new\n"
                ]
            ) { client in
                _ = try await client.gitPatchAction(
                    path: workspacePath,
                    action: .stagePatch,
                    patch: "@@ -1 +1 @@\n-old\n+new\n"
                )
            },
            .init(
                "git commit",
                path: "/api/git/commit",
                method: "POST",
                json: ["path": workspacePath, "message": "test: lock API contract"]
            ) { client in
                _ = try await client.gitCommit(path: workspacePath, message: "test: lock API contract")
            },
            .init(
                "git push",
                path: "/api/git/push",
                method: "POST",
                json: ["path": workspacePath, "remote": "origin"]
            ) { client in
                _ = try await client.gitPush(path: workspacePath, remote: "origin")
            },
            .init(
                "git quick publish",
                path: "/api/git/quick-publish",
                method: "POST",
                timeout: 90,
                json: [
                    "path": workspacePath,
                    "message": "feat: publish",
                    "remote": "origin",
                    "confirmed": true
                ]
            ) { client in
                _ = try await client.gitQuickPublish(
                    path: workspacePath,
                    message: "feat: publish",
                    remote: "origin",
                    confirmed: true
                )
            },
            .init(
                "git TestFlight status",
                path: "/api/git/testflight/status",
                method: "POST",
                json: ["path": workspacePath]
            ) { client in
                _ = try await client.gitTestFlightStatus(path: workspacePath)
            },
            .init(
                "git TestFlight run",
                path: "/api/git/testflight/run",
                method: "POST",
                json: [
                    "path": workspacePath,
                    "what_to_test": "Verify request contracts",
                    "confirmed": true
                ]
            ) { client in
                _ = try await client.gitTestFlightRun(
                    path: workspacePath,
                    whatToTest: "Verify request contracts",
                    confirmed: true
                )
            },
            .init(
                "git pull request create",
                path: "/api/git/pull-request",
                method: "POST",
                json: [
                    "path": workspacePath,
                    "title": "Contract coverage",
                    "body": "Body",
                    "draft": true
                ]
            ) { client in
                _ = try await client.gitCreatePullRequest(
                    path: workspacePath,
                    title: "Contract coverage",
                    body: "Body",
                    draft: true
                )
            },
            .init(
                "git pull request status",
                path: "/api/git/pull-request/status",
                method: "POST",
                json: ["path": workspacePath]
            ) { client in
                _ = try await client.gitPullRequestStatus(path: workspacePath)
            },
            .init(
                "voice transcription",
                path: "/api/voice/transcribe",
                method: "POST",
                timeout: 60,
                json: [
                    "filename": "voice.m4a",
                    "content_type": "audio/mp4",
                    "audio_base64": "aGVsbG8=",
                    "language": "zh-CN"
                ]
            ) { client in
                _ = try await client.transcribeVoice(
                    filename: "voice.m4a",
                    contentType: "audio/mp4",
                    audioData: Data("hello".utf8),
                    language: "zh-CN"
                )
            }
        ]

        for contract in contracts {
            AgentAPIRequestStubURLProtocol.reset()

            do {
                try await contract.perform(client)
                XCTFail("\(contract.name) 应收到测试桩的 500 响应")
            } catch let error as PairingOnboardingAPIError {
                XCTAssertTrue(PairingErrorMapper.isNegotiatedPath(contract.path))
                XCTAssertEqual(error.status, 500)
                XCTAssertFalse(error.isTrusted)
                XCTAssertEqual(error.userFacingMessage, PairingErrorMapper.safeFallbackCopy)
            } catch let error as AgentAPIError {
                XCTAssertFalse(PairingErrorMapper.isNegotiatedPath(contract.path))
                guard case .server(let status, _) = error else {
                    XCTFail("\(contract.name) 应保留 HTTP 服务端错误，实际为 \(error)")
                    continue
                }
                XCTAssertEqual(status, 500, "\(contract.name) 不应在发送前失败")
            }

            let request = try XCTUnwrap(
                AgentAPIRequestStubURLProtocol.lastRequest(),
                "\(contract.name) 没有发出 HTTP 请求"
            )
            assert(request, matches: contract)
        }
    }

    private func assert(_ request: URLRequest, matches contract: RESTRequestContract) {
        XCTAssertEqual(request.url?.host, "127.0.0.1", "\(contract.name) host")
        XCTAssertEqual(request.url?.port, 8787, "\(contract.name) port")
        if contract.requiresEncodedPath {
            let percentEncodedPath = request.url.flatMap {
                URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath
            }
            XCTAssertEqual(percentEncodedPath, contract.path, "\(contract.name) percent-encoded path")
        } else {
            XCTAssertEqual(request.url?.path, contract.path, "\(contract.name) path")
        }
        XCTAssertEqual(request.httpMethod, contract.method, "\(contract.name) method")
        XCTAssertEqual(request.timeoutInterval, contract.timeout, accuracy: 0.01, "\(contract.name) timeout")

        if contract.requiresAuth {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer mobile-contract-token", "\(contract.name) auth")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: MimiProtocolContract.clientRevisionHeader),
                String(MimiProtocolContract.currentRevision),
                "\(contract.name) client protocol revision"
            )
            XCTAssertEqual(
                request.value(forHTTPHeaderField: MimiProtocolContract.minimumServerRevisionHeader),
                String(MimiProtocolContract.minimumSupportedServerRevision),
                "\(contract.name) minimum server protocol revision"
            )
        } else {
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "\(contract.name) 不应携带长期访问码")
            XCTAssertNil(
                request.value(forHTTPHeaderField: MimiProtocolContract.clientRevisionHeader),
                "\(contract.name) 未认证入口不应协商业务协议"
            )
            XCTAssertNil(
                request.value(forHTTPHeaderField: MimiProtocolContract.minimumServerRevisionHeader),
                "\(contract.name) 未认证入口不应协商业务协议"
            )
        }
        for (field, value) in contract.headers {
            XCTAssertEqual(request.value(forHTTPHeaderField: field), value, "\(contract.name) \(field)")
        }

        guard let expectedJSON = contract.json else {
            XCTAssertNil(request.httpBody, "\(contract.name) 不应发送 JSON body")
            XCTAssertNil(request.value(forHTTPHeaderField: "Content-Type"), "\(contract.name) 不应声明 JSON body")
            return
        }
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json", "\(contract.name) content type")
        let body = request.httpBody ?? Data()
        do {
            let actual = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            XCTAssertNotNil(actual, "\(contract.name) body 必须是 JSON object")
            if let actual {
                XCTAssertTrue(
                    NSDictionary(dictionary: actual).isEqual(to: expectedJSON),
                    "\(contract.name) JSON 不匹配，actual=\(actual), expected=\(expectedJSON)"
                )
            }
        } catch {
            XCTFail("\(contract.name) body 不能解析为 JSON：\(error)")
        }
    }
}

private struct RESTRequestContract {
    let name: String
    let path: String
    let method: String
    let requiresAuth: Bool
    let requiresEncodedPath: Bool
    let timeout: TimeInterval
    let headers: [String: String]
    let json: [String: Any]?
    let perform: (AgentAPIClient) async throws -> Void

    init(
        _ name: String,
        path: String,
        method: String,
        requiresAuth: Bool = true,
        requiresEncodedPath: Bool = false,
        timeout: TimeInterval = 20,
        headers: [String: String] = [:],
        json: [String: Any]? = nil,
        perform: @escaping (AgentAPIClient) async throws -> Void
    ) {
        self.name = name
        self.path = path
        self.method = method
        self.requiresAuth = requiresAuth
        self.requiresEncodedPath = requiresEncodedPath
        self.timeout = timeout
        self.headers = headers
        self.json = json
        self.perform = perform
    }
}

private final class AgentAPIRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var request: URLRequest?

    func reset() {
        lock.withLock { request = nil }
    }

    func record(_ request: URLRequest) {
        lock.withLock { self.request = request }
    }

    func lastRequest() -> URLRequest? {
        lock.withLock { request }
    }
}

private final class AgentAPIRequestStubURLProtocol: URLProtocol {
    private static let recorder = AgentAPIRequestRecorder()

    static func reset() {
        recorder.reset()
    }

    static func lastRequest() -> URLRequest? {
        recorder.lastRequest()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        // URLSession 在部分平台会把 JSON 放进 httpBodyStream；统一还原到 httpBody，
        // 才能让契约测试真实校验每个请求的 payload，而不是依赖平台实现细节。
        var capturedRequest = request
        if capturedRequest.httpBody == nil, let stream = capturedRequest.httpBodyStream {
            capturedRequest.httpBody = Self.readAll(from: stream)
        }
        Self.recorder.record(capturedRequest)
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: 500,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"error":"request contract captured"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func readAll(from stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4 * 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class StructuredFileErrorURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: 403,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(
            self,
            didLoad: Data(#"{"error":"operation not permitted","code":"file_access_denied","permission_domain":"documents","action":"allow_on_mac"}"#.utf8)
        )
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension AgentAPIClientRequestTests {
    func testAllFivePairingEndpointsNegotiateAcceptDecodeV1AndFallbackForLegacyHosts() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NegotiatedPairingStubURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let client = AgentAPIClient(
            endpoint: "http://127.0.0.1:8787",
            token: "saved-host-token",
            session: session
        )
        let sampleClaim = PairingClaimRequest(
            endpoint: "http://100.64.0.8:8787",
            issuedAt: "2026-07-23T10:00:00Z",
            expiresAt: "2026-07-23T10:10:00Z",
            pairSignature: "signed-ticket"
        )

        // 1. /api/pair/claim: 401 pair_ticket_expired with v1 media type & Vary: Accept (NEVER credentialsInvalid)
        NegotiatedPairingStubURLProtocol.configure(
            statusCode: 401,
            contentType: "application/vnd.mimi.onboarding.v1+json; charset=utf-8",
            vary: "Accept",
            body: #"{"ok":false,"error":{"code":"pair_ticket_expired","step":"network_any","message":"expired","fix":{"kind":"retry"}}}"#
        )
        do {
            _ = try await client.claimPairing(sampleClaim)
            XCTFail("Expected PairingOnboardingAPIError")
        } catch let error as PairingOnboardingAPIError {
            XCTAssertEqual(error.status, 401)
            XCTAssertEqual(error.code, "pair_ticket_expired")
            XCTAssertEqual(error.step, .networkAny)
            XCTAssertEqual(error.action, .retry)
            XCTAssertTrue(error.isTrusted)
            XCTAssertTrue(error.hasExpectedVaryAccept)
            XCTAssertFalse(isCredentialInvalidatingError(error))
            XCTAssertTrue(error.preservesSavedProfiles)
        }
        let claimRequest = try XCTUnwrap(NegotiatedPairingStubURLProtocol.lastRequest())
        XCTAssertEqual(claimRequest.value(forHTTPHeaderField: "Accept"), PairingErrorMapper.acceptMediaType)
        XCTAssertEqual(claimRequest.timeoutInterval, 45, accuracy: 0.01)

        // 2. /api/pair/local: 403 pair_local_forbidden preserves local header and 2s timeout
        NegotiatedPairingStubURLProtocol.configure(
            statusCode: 403,
            contentType: "application/vnd.mimi.onboarding.v1+json",
            vary: "Accept",
            body: #"{"ok":false,"error":{"code":"pair_local_forbidden","step":"service_daemon","message":"forbidden","fix":{"kind":"retry"}}}"#
        )
        do {
            _ = try await client.claimLocalPairing()
            XCTFail("Expected PairingOnboardingAPIError")
        } catch let error as PairingOnboardingAPIError {
            XCTAssertEqual(error.status, 403)
            XCTAssertEqual(error.code, "pair_local_forbidden")
            XCTAssertEqual(error.step, .serviceDaemon)
            XCTAssertFalse(isCredentialInvalidatingError(error))
        }
        let localRequest = try XCTUnwrap(NegotiatedPairingStubURLProtocol.lastRequest())
        XCTAssertEqual(localRequest.value(forHTTPHeaderField: "X-Mimi-Local-Pairing"), "1")
        XCTAssertEqual(localRequest.value(forHTTPHeaderField: "Accept"), PairingErrorMapper.acceptMediaType)
        XCTAssertEqual(localRequest.timeoutInterval, 2, accuracy: 0.01)

        // 3. /api/tailcat/managed-pairing-link: 409 workspace_confirmation_required
        NegotiatedPairingStubURLProtocol.configure(
            statusCode: 409,
            contentType: "application/vnd.mimi.onboarding.v1+json",
            vary: "Origin, Accept",
            body: #"{"ok":false,"error":{"code":"workspace_confirmation_required","step":"workspace_root","message":"confirm","fix":{"kind":"choose_path","target":"workspace_root"}}}"#
        )
        do {
            _ = try await client.managedPairingLink(confirmResetSelfHosted: false)
            XCTFail("Expected PairingOnboardingAPIError")
        } catch let error as PairingOnboardingAPIError {
            XCTAssertEqual(error.status, 409)
            XCTAssertEqual(error.code, "workspace_confirmation_required")
            XCTAssertEqual(error.step, .workspaceRoot)
            XCTAssertTrue(error.hasExpectedVaryAccept)
            XCTAssertFalse(isCredentialInvalidatingError(error))
        }
        XCTAssertEqual(
            NegotiatedPairingStubURLProtocol.lastRequest()?.value(forHTTPHeaderField: "Accept"),
            PairingErrorMapper.acceptMediaType
        )

        // 4. /api/tailcat/managed-pairing-operations: 503 no_enabled_assistant
        NegotiatedPairingStubURLProtocol.configure(
            statusCode: 503,
            contentType: "application/vnd.mimi.onboarding.v1+json",
            vary: "Accept",
            body: #"{"ok":false,"error":{"code":"no_enabled_assistant","step":"assistant_any","message":"none","fix":{"kind":"open_url","url":"https://github.com/gaixianggeng/mimi-remote/blob/main/docs/quickstart.md"}}}"#
        )
        do {
            _ = try await client.activateManagedRelay(requestID: UUID())
            XCTFail("Expected PairingOnboardingAPIError")
        } catch let error as PairingOnboardingAPIError {
            XCTAssertEqual(error.status, 503)
            XCTAssertEqual(error.code, "no_enabled_assistant")
            XCTAssertEqual(error.action, .openURL(.guide))
        }
        XCTAssertEqual(
            NegotiatedPairingStubURLProtocol.lastRequest()?.value(forHTTPHeaderField: "Accept"),
            PairingErrorMapper.acceptMediaType
        )

        // 5. /api/tailcat/free-route: legacy code fallback + v2 rejection with zero execution
        NegotiatedPairingStubURLProtocol.configure(
            statusCode: 503,
            contentType: "application/json",
            vary: nil,
            body: #"{"error":"no agents","code":"tailcat_agents_disabled"}"#
        )
        do {
            _ = try await client.freeTailcatRoute(clientKey: "nodekey:test")
            XCTFail("Expected legacy PairingOnboardingAPIError")
        } catch let error as PairingOnboardingAPIError {
            XCTAssertTrue(error.isLegacyFallback)
            XCTAssertEqual(error.code, "no_enabled_assistant")
            XCTAssertEqual(error.action, .openURL(.guide))
            XCTAssertFalse(error.hasExpectedVaryAccept)
        }
        XCTAssertEqual(
            NegotiatedPairingStubURLProtocol.lastRequest()?.value(forHTTPHeaderField: "Accept"),
            PairingErrorMapper.acceptMediaType
        )

        // Unsupported v2 media type -> untrusted safe fallback with zero action
        NegotiatedPairingStubURLProtocol.configure(
            statusCode: 401,
            contentType: "application/vnd.mimi.onboarding.v2+json",
            vary: "Accept",
            body: #"{"ok":false,"error":{"code":"pair_ticket_expired","step":"network_any","message":"expired","fix":{"kind":"retry"}}}"#
        )
        do {
            _ = try await client.claimPairing(sampleClaim)
            XCTFail("Expected untrusted PairingOnboardingAPIError")
        } catch let error as PairingOnboardingAPIError {
            XCTAssertFalse(error.isTrusted)
            XCTAssertEqual(error.action, .none)
            XCTAssertEqual(error.userFacingMessage, PairingErrorMapper.safeFallbackCopy)
            XCTAssertFalse(isCredentialInvalidatingError(error))
        }

        // Old host 401 on /api/pair/claim with string error -> ticket error, NEVER credentialsInvalid
        NegotiatedPairingStubURLProtocol.configure(
            statusCode: 401,
            contentType: "application/json",
            vary: nil,
            body: #"{"error":"配对二维码已过期"}"#
        )
        do {
            _ = try await client.claimPairing(sampleClaim)
            XCTFail("Expected legacy 401 PairingOnboardingAPIError")
        } catch let error as PairingOnboardingAPIError {
            XCTAssertTrue(error.isLegacyFallback)
            XCTAssertEqual(error.code, "pair_ticket_expired")
            XCTAssertFalse(isCredentialInvalidatingError(error))
            XCTAssertTrue(error.preservesSavedProfiles)
        }

        let entitlement = #"{"ok":false,"error":{"code":"pair_managed_entitlement_required","step":"network_tailcat","message":"private detail","fix":{"kind":"open_settings","target":"managed_connection"}}}"#
        for (media, vary, status) in [
            (PairingErrorMapper.acceptMediaType, nil as String?, 403),
            (PairingErrorMapper.acceptMediaType, "Origin", 403),
            ("application/json", "Accept", 403),
            (PairingErrorMapper.acceptMediaType, "Accept", 401)
        ] {
            NegotiatedPairingStubURLProtocol.configure(statusCode: status, contentType: media, vary: vary, body: entitlement)
            do {
                _ = try await client.claimPairing(sampleClaim)
                XCTFail("Incomplete negotiation or invalid status must fail closed")
            } catch let error as PairingOnboardingAPIError {
                XCTAssertFalse(error.isTrusted)
                XCTAssertEqual(error.action, .none)
                XCTAssertEqual(error.userFacingMessage, PairingErrorMapper.safeFallbackCopy)
            }
        }
        for (status, body, code) in [
            (503, #"{"error":"全部 AI 编程助手已关闭，请先启用助手","code":"tailcat_agents_disabled"}"#, "no_enabled_assistant"),
            (401, #"{"code":"pair_ticket_expired"}"#, "pair_ticket_expired"),
            (401, #"{"error":"配对票据 issued_at 超出允许范围"}"#, "pair_clock_skew")
        ] {
            NegotiatedPairingStubURLProtocol.configure(statusCode: status, contentType: "application/json", vary: nil, body: body)
            do {
                _ = try await client.managedPairingLink(confirmResetSelfHosted: false)
                XCTFail("Expected a legacy pairing error")
            } catch let error as PairingOnboardingAPIError {
                XCTAssertEqual(error.code, code)
                XCTAssertTrue(error.isLegacyFallback)
                XCTAssertFalse(isCredentialInvalidatingError(error))
            }
        }

        NegotiatedPairingStubURLProtocol.configure(
            statusCode: 401, contentType: "application/json", vary: nil,
            body: #"{"code":"pair_ticket_invalid","error":"invalid token","grant":"private detail"}"#
        )
        do {
            _ = try await client.freeTailcatRoute(clientKey: "nodekey:test")
            XCTFail("Expected a sanitized ticket failure")
        } catch let error as PairingOnboardingAPIError {
            XCTAssertEqual(error.userFacingMessage, PairingErrorMapper.safeFallbackCopy)
            XCTAssertFalse(isCredentialInvalidatingError(error))
        }

        // Authenticated managed endpoint returning regular 401 bearer rejection keeps credentialsInvalid
        NegotiatedPairingStubURLProtocol.configure(
            statusCode: 401,
            contentType: "application/json",
            vary: nil,
            body: #"{"error":"unauthorized"}"#
        )
        do {
            _ = try await client.freeTailcatRoute(clientKey: "nodekey:test")
            XCTFail("Expected bearer credentialsInvalid")
        } catch let error as AgentAPIError {
            XCTAssertTrue(isCredentialInvalidatingError(error))
        }
    }
}

private final class NegotiatedPairingStubURLProtocol: URLProtocol {
    private struct StubResponse {
        let statusCode: Int
        let contentType: String
        let vary: String?
        let body: String
    }

    private static let lock = NSLock()
    private static var response = StubResponse(statusCode: 500, contentType: "application/json", vary: nil, body: "{}")
    private static var recordedRequest: URLRequest?

    static func configure(statusCode: Int, contentType: String, vary: String?, body: String) {
        lock.withLock {
            response = StubResponse(statusCode: statusCode, contentType: contentType, vary: vary, body: body)
            recordedRequest = nil
        }
    }

    static func lastRequest() -> URLRequest? {
        lock.withLock { recordedRequest }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let stub = Self.lock.withLock { () -> StubResponse in
            Self.recordedRequest = request
            return Self.response
        }
        var headers = ["Content-Type": stub.contentType]
        if let vary = stub.vary {
            headers["Vary"] = vary
        }
        guard let url = request.url,
              let httpResponse = HTTPURLResponse(
                url: url,
                statusCode: stub.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: httpResponse, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(stub.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
