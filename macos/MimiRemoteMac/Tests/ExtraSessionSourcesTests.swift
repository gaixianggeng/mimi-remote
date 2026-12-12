import Foundation
import XCTest
@testable import MimiRemoteMac

final class ExtraSessionSourcesTests: XCTestCase {
    @MainActor
    func testEnabledSourcesFollowModuleAndHarnessSettingsWithoutChangingLegacyFallback() async throws {
        XCTAssertEqual(SessionRuntime.enabled(in: nil), [.codex, .claude])
        let host = HostStore.preview(.ready)
        let modules = AgentModuleStatus(
            codexEnabled: false, claudeEnabled: false, agyEnabled: true,
            tailscaleEnabled: false, lanEnabled: true, tailscaleAvailable: false, lanAvailable: true
        )
        host.status = AgentStatus(
            processOK: true, serviceOK: true, processError: nil, serviceError: nil, version: "1",
            endpoint: "http://mimi-demo.local", configPath: "", projects: 0, doctorOK: true,
            doctor: try XCTUnwrap(host.status?.doctor), pairExpires: nil, moduleStatus: modules
        )
        host.deepSeekConfiguration = DeepSeekConfigurationResult(
            enabled: true, available: true, discovered: true, baseURL: nil, message: "", restartRequired: false
        )
        XCTAssertEqual(SessionRuntime.enabled(for: host), [.agy, .deepseek])
        XCTAssertEqual(SessionRuntime.enabled(for: host).map(\.module), [.agy, .deepseek])
        host.deepSeekConfiguration = nil
        XCTAssertEqual(SessionRuntime.enabled(for: host), [.agy])
    }

    func testAntigravityUsesAuthorizedPagesAndDoesNotMislabelExternalOwnership() async throws {
        var cursors: [String?] = []
        let result = try await LocalGatewayClient.readThreadList(runtime: .agy, pageBudget: 2) { cursor in
            cursors.append(cursor)
            if cursor == nil {
                return [
                    "data": [["id": "t1", "name": "第一条", "cwd": "/Demo/Atlas"]],
                    "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "same_page_retry"],
                    "nextCursor": "retry",
                ]
            }
            if cursor == "retry" {
                return [
                    "data": [["id": "t1", "name": "重复"]],
                    "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
                    "nextCursor": "next",
                ]
            }
            return [
                "data": [
                    ["id": "child", "parentThreadId": "t1"],
                    ["id": "t2", "preview": "第二条\n内容", "status": ["type": "active"],
                     "claudeOwner": ["entrypoint": "desktop"], "cwd": "/Demo/lost", "cwdMissing": true],
                ] as [[String: Any]],
                "listMeta": ["schemaVersion": 1, "complete": false, "pageDisposition": "advance"],
            ]
        }
        XCTAssertEqual(cursors, [nil, "retry", "next"])
        XCTAssertEqual(result.sessions.map(\.id), ["agy:t1", "agy:t2"])
        XCTAssertEqual(result.sessions.map(\.title), ["第一条", "第二条"])
        XCTAssertEqual(result.sessions.first?.projectName, "Atlas")
        XCTAssertEqual(result.sessions.last?.holder, .agyDesktop)
        XCTAssertEqual(result.sessions.last?.activity, .running)
        XCTAssertEqual(result.sessions.last?.cwd, "")
        XCTAssertEqual(result.sessions.last?.projectName, "")
        XCTAssertFalse(result.hasMore)
        XCTAssertNotNil(result.warning)
    }

    func testAntigravityDoesNotRetryUnresolvedPageForever() async throws {
        var calls = 0
        let listing = try await LocalGatewayClient.readThreadList(runtime: .agy, pageBudget: 1) { _ in
            calls += 1
            return [
                "data": [["id": "t1"]],
                "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "same_page_retry"],
                "nextCursor": "same-page",
            ]
        }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(listing.sessions.count, 1)
        XCTAssertNotNil(listing.warning)
        XCTAssertFalse(listing.hasMore)
    }

    func testHarnessSendsNativeGlobalListWithoutCursorOrDirectory() throws {
        let request = try LocalGatewayClient().harnessListRequest(port: 9001, token: "fixture", rpcID: "example")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:9001/api/harness/rpc")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
        XCTAssertFalse(request.httpShouldHandleCookies)
        let json = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody))
        let object = try XCTUnwrap(json as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["rpcId", "method", "args"])
        XCTAssertEqual(object["rpcId"] as? String, "example")
        XCTAssertEqual(object["method"] as? String, "session/list")
        let args = try XCTUnwrap(object["args"] as? [String: Any])
        XCTAssertEqual(Array(args.keys), ["_request"])
        XCTAssertEqual((args["_request"] as? [String: Any])?.count, 0)
    }

    func testHarnessParsesNativeSummaryAndIgnoresDuplicateAndChildSessions() throws {
        let body = #"""
        {"type":"server-response","rpcId":"example","result":{"ok":true,"value":{"items":[
            {"sessionId":"t1","cwd":"/Demo/Notes","running":true,"updatedAt":1710000000333,
             "projections":{"values":{"title":" 更新笔记 "}}},
            {"sessionId":"t1","cwd":"/Demo/Older"},
            {"sessionId":"t2","parentSessionId":"t1"},
            {"sessionId":"t3","origin":"subagent"},
            {"sessionId":"t4","blank":true},
            {"sessionId":"t5","updatedAt":2000}
        ]}}}
        """#
        let listing = try LocalGatewayClient.decodeHarnessListing(data: Data(body.utf8), status: 200, rpcID: "example")
        XCTAssertEqual(listing.sessions.map(\.id), ["deepseek:t1", "deepseek:t5"])
        XCTAssertEqual(listing.sessions.first?.title, "更新笔记")
        XCTAssertEqual(listing.sessions.first?.activity, .running)
        XCTAssertEqual(listing.sessions.first?.projectName, "Notes")
        XCTAssertEqual(listing.sessions.last?.title, DesktopSessionParser.untitled)
        XCTAssertEqual(listing.sessions.last?.updatedAt, Date(timeIntervalSince1970: 2))
        XCTAssertFalse(listing.hasMore)
        XCTAssertNil(listing.warning)
    }

    func testHarnessKeepsEmptyListDistinctFromFailureAndNeverEchoesUpstreamDetails() throws {
        let success = #"{"type":"server-response","rpcId":"example","result":{"ok":true,"value":{"items":[]}}}"#
        let result = try LocalGatewayClient.decodeHarnessListing(data: Data(success.utf8), status: 200, rpcID: "example")
        XCTAssertTrue(result.sessions.isEmpty)
        for (status, body) in [
            (403, success), (404, success), (503, success),
            (200, success.replacingOccurrences(of: "example", with: "other")),
            (200, success.replacingOccurrences(of: "items", with: "threads")),
            (200, success.replacingOccurrences(of: "[]", with: #"[{"sessionId":" "}]"#)),
            (200, #"{"type":"server-response","rpcId":"example","result":{"ok":false,"error":{"message":"private detail"}}}"#),
        ] {
            XCTAssertThrowsError(try LocalGatewayClient.decodeHarnessListing(data: Data(body.utf8), status: status, rpcID: "example")) {
                XCTAssertFalse($0.localizedDescription.contains("private detail"))
            }
        }
    }

    func testListingSupportDoesNotImplyTerminalOrDesktopHandoff() {
        let installed = Set([SessionOpenTarget.codexDesktopBundleID, TerminalApp.terminal.bundleID])
        for runtime in [SessionRuntime.agy, .deepseek] {
            let session = DesktopSession(
                threadID: "row", runtime: runtime, title: "样例", projectName: "Atlas", cwd: "/Demo/Atlas",
                updatedAt: nil, activity: .idle, holder: nil
            )
            XCTAssertFalse(runtime.supportsTerminalHandoff)
            XCTAssertNil(runtime.desktopOpenTarget)
            XCTAssertTrue(SessionOpenTarget.candidates(for: runtime, installedBundleIDs: installed).isEmpty)
            XCTAssertNotNil(SessionOpenTarget.codexDesktop.unavailableReason(for: session, installedBundleIDs: installed))
            XCTAssertNotNil(SessionOpenTarget.terminal(.terminal).unavailableReason(for: session, installedBundleIDs: installed))
        }
    }
}
