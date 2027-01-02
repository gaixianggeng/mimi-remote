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
                    "data": [["id": "t1", "name": "第一条", "cwd": "/Demo/Atlas", "source": "cli"]],
                    "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "same_page_retry"],
                    "nextCursor": "retry",
                ]
            }
            if cursor == "retry" {
                return [
                    "data": [["id": "t1", "name": "重复", "source": "cli"]],
                    "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
                    "nextCursor": "next",
                ]
            }
            return [
                "data": [
                    ["id": "child", "parentThreadId": "t1"],
                    ["id": "t2", "preview": "第二条\n内容", "status": ["type": "active"],
                     "claudeOwner": ["entrypoint": "desktop"], "source": ["custom": "other"],
                     "cwd": "/Demo/lost", "cwdMissing": true],
                ] as [[String: Any]],
                "listMeta": ["schemaVersion": 1, "complete": false, "pageDisposition": "advance"],
            ]
        }
        XCTAssertEqual(cursors, [nil, "retry", "next"])
        XCTAssertEqual(result.sessions.map(\.id), ["agy:t1", "agy:t2"])
        XCTAssertEqual(result.sessions.map(\.title), ["第一条", "第二条"])
        XCTAssertEqual(result.sessions.first?.projectName, "Atlas")
        XCTAssertEqual(result.sessions.first?.source, .cli)
        XCTAssertEqual(result.sessions.first?.cwdMissing, false)
        XCTAssertEqual(result.sessions.last?.holder, .agyDesktop)
        XCTAssertEqual(result.sessions.last?.activity, .running)
        XCTAssertEqual(result.sessions.last?.source, .other)
        XCTAssertEqual(result.sessions.last?.cwdMissing, true)
        XCTAssertEqual(result.sessions.last?.cwd, "")
        XCTAssertEqual(result.sessions.last?.projectName, "")
        XCTAssertFalse(result.hasMore)
        XCTAssertNotNil(result.warning)
    }

    func testBusyListRetriesSamePageOnceWithinBudget() async throws {
        var cursors: [String?] = []
        let listing = try await LocalGatewayClient.readThreadList(runtime: .agy, pageBudget: 2) { cursor in
            cursors.append(cursor)
            if cursors.count == 2 {
                throw LocalGatewayError.requestRejected(code: -32080, reason: "history_request_in_flight", message: "")
            }
            var page: [String: Any] = [
                "data": [["id": cursor ?? "first"]],
                "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
            ]
            if cursor == nil { page["nextCursor"] = "next" }
            return page
        }
        XCTAssertEqual(cursors, [nil, "next", "next"])
        XCTAssertEqual(listing.sessions.map(\.threadID), ["first", "next"])
        XCTAssertFalse(listing.hasMore)
        XCTAssertNil(listing.warning)
    }

    func testBusyListIsBoundedAndPolicyRefusalsAreNotRetriedOrMisreported() async {
        for (reason, expectedAttempts) in [
            ("history_request_in_flight", 2), ("history_budget_limited", 1), ("unknown", 1),
        ] {
            var calls = 0
            do {
                _ = try await LocalGatewayClient.readThreadList(runtime: .agy, pageBudget: 1) { _ in
                    calls += 1
                    throw LocalGatewayError.requestRejected(code: -32080, reason: reason, message: "private detail")
                }
                XCTFail("应报告请求被拒")
            } catch {
                XCTAssertEqual(calls, expectedAttempts)
                XCTAssertFalse(error.localizedDescription.contains("重新启动"))
                XCTAssertFalse(error.localizedDescription.contains("private detail"))
            }
        }
    }

    func testLeavingPageDuringBusyListStopsRetry() async {
        var calls = 0
        do {
            _ = try await LocalGatewayClient.readThreadList(runtime: .codex, pageBudget: 1) { _ in
                calls += 1
                withUnsafeCurrentTask { $0?.cancel() }
                throw LocalGatewayError.requestRejected(code: -32080, reason: "history_request_in_flight", message: "")
            }
            XCTFail("已取消的请求不应返回数据")
        } catch {
            XCTAssertTrue(error is CancellationError)
            XCTAssertEqual(calls, 1)
        }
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
        let installed = Set([
            SessionOpenTarget.codexDesktopBundleID,
            TerminalApp.ghostty.bundleID,
            TerminalApp.herdr.bundleID,
            TerminalApp.terminal.bundleID,
        ])
        let deepSeek = DesktopSession(
            threadID: "row", runtime: .deepseek, title: "样例", projectName: "Atlas", cwd: "/Demo/Atlas",
            updatedAt: nil, activity: .idle, holder: nil
        )
        XCTAssertFalse(SessionRuntime.deepseek.supportsTerminalHandoff)
        XCTAssertNil(SessionRuntime.deepseek.desktopOpenTarget)
        XCTAssertTrue(SessionOpenTarget.candidates(for: .deepseek, installedBundleIDs: installed).isEmpty)
        XCTAssertTrue(SessionOpenTarget.candidates(for: deepSeek, installedBundleIDs: installed).isEmpty)
        XCTAssertNotNil(SessionOpenTarget.codexDesktop.unavailableReason(for: deepSeek, installedBundleIDs: installed))
        XCTAssertNotNil(SessionOpenTarget.terminal(.terminal).unavailableReason(for: deepSeek, installedBundleIDs: installed))

        // Antigravity 支持桌面版新会话续接（CLI 与 other 均支持），CLI 来源同时支持终端交接，并独立记录偏好键。
        XCTAssertTrue(SessionRuntime.agy.supportsTerminalHandoff)
        XCTAssertEqual(SessionRuntime.agy.desktopOpenTarget, .antigravityDesktop)
        XCTAssertEqual(SessionRuntime.agy.openTargetPreferenceKey, "sessions.openTarget.agy")
        XCTAssertEqual(
            SessionOpenTarget.candidates(for: .agy, installedBundleIDs: installed),
            [.antigravityDesktop, .terminal(.ghostty), .terminal(.herdr), .terminal(.terminal)]
        )
        XCTAssertEqual(
            SessionOpenTarget.candidates(for: .agy, installedBundleIDs: []),
            [.antigravityDesktop, .terminal(.terminal)],
            "Antigravity 未装桌面版且无其他终端时至少保底系统终端"
        )

        let agyCLI = DesktopSession(
            threadID: "cli-1", runtime: .agy, title: "CLI 会话", projectName: "Atlas", cwd: "/Demo/Atlas",
            updatedAt: nil, activity: .idle, holder: nil, source: .cli
        )
        let agyDesktop = DesktopSession(
            threadID: "other-1", runtime: .agy, title: "桌面版会话", projectName: "Atlas", cwd: "/Demo/Atlas",
            updatedAt: nil, activity: .idle, holder: nil, source: .other
        )
        let agyUnknown = DesktopSession(
            threadID: "unk-1", runtime: .agy, title: "未知来源会话", projectName: "Atlas", cwd: "/Demo/Atlas",
            updatedAt: nil, activity: .idle, holder: nil, source: .unknown
        )
        XCTAssertTrue(agyCLI.supportsTerminalHandoff)
        XCTAssertFalse(agyDesktop.supportsTerminalHandoff)
        XCTAssertFalse(agyUnknown.supportsTerminalHandoff)
        XCTAssertEqual(
            SessionOpenTarget.candidates(for: agyCLI, installedBundleIDs: installed),
            [.antigravityDesktop, .terminal(.ghostty), .terminal(.herdr), .terminal(.terminal)]
        )
        XCTAssertEqual(SessionOpenTarget.candidates(for: agyDesktop, installedBundleIDs: installed), [.antigravityDesktop])
        XCTAssertEqual(SessionOpenTarget.candidates(for: agyUnknown, installedBundleIDs: installed), [.antigravityDesktop])
        XCTAssertNil(SessionOpenTarget.terminal(.ghostty).unavailableReason(for: agyCLI, installedBundleIDs: installed))
        XCTAssertNotNil(SessionOpenTarget.codexDesktop.unavailableReason(for: agyCLI, installedBundleIDs: installed))
        XCTAssertEqual(
            SessionOpenTarget.terminal(.ghostty).unavailableReason(for: agyDesktop, installedBundleIDs: installed),
            "这条会话来自 Antigravity 桌面版，暂不支持在终端继续。"
        )
        XCTAssertEqual(
            SessionOpenTarget.terminal(.ghostty).unavailableReason(for: agyUnknown, installedBundleIDs: installed),
            "无法确认这条 Antigravity 会话的来源，暂不支持在终端继续。"
        )
        XCTAssertEqual(
            SessionOpenTarget.preferred(
                stored: "",
                candidates: SessionOpenTarget.candidates(for: agyCLI, installedBundleIDs: installed),
                installedBundleIDs: installed
            ),
            .terminal(.ghostty),
            "未安装 Antigravity 桌面版时默认选第一个已安装终端"
        )
        XCTAssertEqual(
            SessionOpenTarget.preferred(
                stored: "terminal.herdr",
                candidates: SessionOpenTarget.candidates(for: agyCLI, installedBundleIDs: installed),
                installedBundleIDs: installed
            ),
            .terminal(.herdr)
        )
    }

    func testReadLiveSessionAuthorizesViaListThenCallsThreadReadWithoutTurns() async throws {
        var calls: [(String, [String: Any])] = []
        let live = try await LocalGatewayClient.readLiveSession(
            runtime: .agy,
            threadID: "t-live",
            cwd: "/Demo/Atlas"
        ) { method, params in
            calls.append((method, params))
            if method == "thread/list" {
                XCTAssertEqual(params["cwd"] as? String, "/Demo/Atlas")
                return [
                    "data": [["id": "t-live", "cwd": "/Demo/Atlas", "source": "cli"]],
                    "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
                ]
            }
            XCTAssertEqual(method, "thread/read")
            XCTAssertEqual(params["threadId"] as? String, "t-live")
            XCTAssertEqual(params["includeTurns"] as? Bool, false)
            return [
                "thread": [
                    "id": "t-live",
                    "name": "最新标题",
                    "cwd": "/Demo/Atlas",
                    "source": "cli",
                    "status": ["type": "active", "activeFlags": []],
                    "claudeOwner": ["entrypoint": "desktop"],
                ]
            ]
        }
        XCTAssertEqual(calls.map(\.0), ["thread/list", "thread/read"])
        XCTAssertEqual(live.threadID, "t-live")
        XCTAssertEqual(live.source, .cli)
        XCTAssertEqual(live.activity, .running)
        XCTAssertEqual(live.holder, .agyDesktop)
    }

    func testReadLiveSessionFallsBackToGlobalListWhenScopedCWDIsRejectedAndRejectsMissingOrTimeout() async throws {
        var listCWDs: [String?] = []
        let liveMissing = try await LocalGatewayClient.readLiveSession(
            runtime: .agy,
            threadID: "t-deleted-dir",
            cwd: "/Demo/Deleted"
        ) { method, params in
            if method == "thread/list" {
                let cwd = params["cwd"] as? String
                listCWDs.append(cwd)
                if cwd != nil {
                    throw LocalGatewayError.requestRejected(code: -32080, reason: nil, message: "cwd 不在授权工作区内")
                }
                return [
                    "data": [["id": "t-deleted-dir", "cwd": "/Demo/Deleted", "cwdMissing": true, "source": "cli"]],
                    "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
                ]
            }
            return [
                "thread": [
                    "id": "t-deleted-dir",
                    "cwd": "/Demo/Deleted",
                    "source": "cli",
                    "status": ["type": "notLoaded"],
                    "mimiRemote": ["cwdMissing": true],
                ]
            ]
        }
        XCTAssertEqual(listCWDs, ["/Demo/Deleted", nil])
        XCTAssertTrue(liveMissing.cwdMissing)
        XCTAssertEqual(liveMissing.cwd, "")

        do {
            _ = try await LocalGatewayClient.readLiveSession(runtime: .agy, threadID: "t-timeout", cwd: "/Demo/Atlas") { method, _ in
                if method == "thread/list" {
                    return [
                        "data": [["id": "t-timeout", "cwd": "/Demo/Atlas", "source": "cli"]],
                        "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
                    ]
                }
                throw LocalGatewayError.timedOut
            }
            XCTFail("thread/read 超时必须抛出错误")
        } catch let error as LocalGatewayError {
            XCTAssertEqual(error, .timedOut)
        }

        do {
            _ = try await LocalGatewayClient.readLiveSession(runtime: .agy, threadID: "t-gone", cwd: "/Demo/Atlas") { method, _ in
                XCTAssertEqual(method, "thread/list", "未授权时不得调用 thread/read")
                return [
                    "data": [],
                    "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
                ]
            }
            XCTFail("找不到会话时必须失败")
        } catch let error as LocalGatewayError {
            guard case .runtimeUnavailable = error else { return XCTFail("预期 runtimeUnavailable，实际 \(error)") }
        }
    }

    func testAgyHistoryLimitDoesNotTriggerGlobalLookup() async throws {
        var requests = 0
        let limit = LocalGatewayError.requestRejected(code: -32080, reason: "history_budget_limited", message: "")
        do {
            _ = try await LocalGatewayClient.readLiveSession(runtime: .agy, threadID: "limit-test", cwd: "/Demo") { _, params in
                requests += 1
                XCTAssertEqual(params["cwd"] as? String, "/Demo")
                throw limit
            }
            XCTFail("读取受限时不应继续查询")
        } catch let error as LocalGatewayError {
            XCTAssertEqual(error, limit)
        }
        XCTAssertEqual(requests, 1)
    }

    func testAgyCommandReportsSafeActionableFailures() async throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: script) }
        let client = AgentCommandClient.live(executor: ProcessExecutor(), binaryOverride: script)
        for (message, expected) in [
            ("Antigravity CLI 1.5.14 过旧，需要 1.5.16 或更新版本才能在终端继续会话。", "1.5.16"),
            ("找不到可用的 Antigravity CLI：private-detail", "安装位置"),
            ("会话的工作目录不存在：private-detail", "工作目录不存在"),
            ("Antigravity 的 HOME 必须是绝对路径或以 ~/ 开头", "HOME"),
            ("private-detail", "查看诊断"),
        ] {
            let contents = "#!/bin/sh\necho '错误：\(message)' >&2\nexit 1\n"
            try contents.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            do {
                _ = try await client.terminalHandoffCommand(.agy, "handoff-test", "/Demo")
                XCTFail("生成命令失败时必须提示")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected))
                XCTAssertFalse(error.localizedDescription.contains("private-detail"))
            }
        }
    }

    func testReadLiveSessionRejectsMissingMalformedOrUnknownAgyStatusAndAcceptsKnownStatuses() async throws {
        // 合法状态：notLoaded / idle / systemError / active 均应保留正常解析。
        let validCases: [(Any, DesktopSession.Activity)] = [
            (["type": "notLoaded"], .idle),
            (["type": "idle"], .idle),
            (["type": "systemError"], .failed),
            (["type": "active"], .running),
            (["type": "active", "activeFlags": [String]()], .running),
            (["type": "active", "activeFlags": ["waitingOnApproval"]], .waitingForApproval),
            (["type": "active", "activeFlags": ["waitingOnUserInput"]], .waitingForInput),
            (["type": "active", "activeFlags": ["waitingOnUserInput", "waitingOnApproval"]], .waitingForApproval),
            ("notLoaded", .idle),
            ("idle", .idle),
            ("systemError", .failed),
            ("active", .running),
        ]
        for (rawStatus, expectedActivity) in validCases {
            let live = try await LocalGatewayClient.readLiveSession(
                runtime: .agy,
                threadID: "t-valid",
                cwd: "/Demo/Atlas"
            ) { method, _ in
                if method == "thread/list" {
                    return [
                        "data": [["id": "t-valid", "cwd": "/Demo/Atlas", "source": "cli"]],
                        "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
                    ]
                }
                return [
                    "thread": [
                        "id": "t-valid",
                        "cwd": "/Demo/Atlas",
                        "source": "cli",
                        "status": rawStatus,
                    ]
                ]
            }
            XCTAssertEqual(live.activity, expectedActivity)
        }

        // 缺失、畸形或未知状态必须 fail-closed 抛出 invalidResponse，不得静默降级为 idle。
        let invalidStatuses: [Any?] = [
            nil,
            NSNull(),
            123,
            [String: Any](),
            ["type": 123],
            ["type": "unknownType"],
            "busy",
            ["type": "idle", "activeFlags": ["waitingOnApproval"]],
            ["type": "active", "activeFlags": "not-an-array"],
            ["type": "active", "activeFlags": [123]],
            ["type": "active", "activeFlags": NSNull()],
        ]
        for rawStatus in invalidStatuses {
            do {
                _ = try await LocalGatewayClient.readLiveSession(
                    runtime: .agy,
                    threadID: "t-invalid-status",
                    cwd: "/Demo/Atlas"
                ) { method, _ in
                    if method == "thread/list" {
                        return [
                            "data": [["id": "t-invalid-status", "cwd": "/Demo/Atlas", "source": "cli", "status": ["type": "active"]]],
                            "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
                        ]
                    }
                    var thread: [String: Any] = [
                        "id": "t-invalid-status",
                        "cwd": "/Demo/Atlas",
                        "source": "cli",
                    ]
                    if let rawStatus {
                        thread["status"] = rawStatus
                    }
                    return ["thread": thread]
                }
                XCTFail("异常 status \(String(describing: rawStatus)) 不得放行")
            } catch let error as LocalGatewayError {
                XCTAssertEqual(error, .invalidResponse)
            }
        }
    }

    func testReadLiveSessionRetriesBusyPageAndPaginatesBeforeThreadRead() async throws {
        var listCursors: [String?] = []
        var readCount = 0
        let live = try await LocalGatewayClient.readLiveSession(
            runtime: .agy,
            threadID: "t-later",
            cwd: "/Demo/Atlas"
        ) { method, params in
            if method == "thread/list" {
                listCursors.append(params["cursor"] as? String)
                switch listCursors.count {
                case 1:
                    // 同一页仍在确认归属：网关随 same_page_retry 下发重取游标，下一次按该游标重取。
                    return [
                        "data": [["id": "t-other", "cwd": "/Demo/Atlas", "source": "cli"]],
                        "nextCursor": "retry-1",
                        "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "same_page_retry"],
                    ]
                case 2:
                    return [
                        "data": [["id": "t-other", "cwd": "/Demo/Atlas", "source": "cli"]],
                        "nextCursor": "p2",
                        "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
                    ]
                case 3:
                    return [
                        "data": [[
                            "id": "t-later", "cwd": "/Demo/Atlas", "source": "cli",
                            "status": ["type": "active", "activeFlags": ["waitingOnUserInput"]],
                        ]],
                        "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
                    ]
                default:
                    XCTFail("不应继续请求 thread/list 第 \(listCursors.count) 页")
                    return [:]
                }
            }
            readCount += 1
            XCTAssertEqual(method, "thread/read")
            XCTAssertEqual(params["threadId"] as? String, "t-later")
            XCTAssertEqual(params["includeTurns"] as? Bool, false)
            return [
                "thread": [
                    "id": "t-later",
                    "cwd": "/Demo/Atlas",
                    "source": ["custom": "other"],
                    "status": ["type": "active", "activeFlags": ["waitingOnUserInput"]],
                ]
            ]
        }
        XCTAssertEqual(listCursors, [nil, "retry-1", "p2"])
        XCTAssertEqual(readCount, 1)
        XCTAssertEqual(live.threadID, "t-later")
        XCTAssertEqual(live.source, .other)
        XCTAssertEqual(live.activity, .waitingForInput)
    }

    func testReadLiveSessionRejectsMalformedListAndThreadReadWithoutFallbackOnTimeout() async throws {
        // 作用域列表的 data 不是数组：fail-closed，不把这个异常当作目录被拒绝回退全局列表。
        var malformedCalls = 0
        do {
            _ = try await LocalGatewayClient.readLiveSession(runtime: .agy, threadID: "t-bad-list", cwd: "/Demo/Atlas") { _, _ in
                malformedCalls += 1
                return ["data": "not-an-array"]
            }
            XCTFail("畸形列表响应必须失败")
        } catch let error as LocalGatewayError {
            XCTAssertEqual(error, .invalidResponse)
        }
        XCTAssertEqual(malformedCalls, 1)

        // 作用域列表超时不是策略拒绝，必须直接返回超时，不能改打全局列表。
        var timeoutCalls = 0
        do {
            _ = try await LocalGatewayClient.readLiveSession(runtime: .agy, threadID: "t-timeout", cwd: "/Demo/Atlas") { _, _ in
                timeoutCalls += 1
                throw LocalGatewayError.timedOut
            }
            XCTFail("超时必须失败")
        } catch let error as LocalGatewayError {
            XCTAssertEqual(error, .timedOut)
        }
        XCTAssertEqual(timeoutCalls, 1)

        // thread/read 返回的 thread 缺失、ID 不匹配或仍是畸形状态，都返回 invalidResponse。
        let badThreads: [[String: Any]] = [
            [:],
            ["thread": ["id": "t-other-id", "cwd": "/Demo/Atlas", "source": "cli", "status": ["type": "idle"]]],
            ["thread": ["id": "t-read", "cwd": "/Demo/Atlas", "source": "cli"]],
        ]
        for badThread in badThreads {
            var methods: [String] = []
            do {
                _ = try await LocalGatewayClient.readLiveSession(runtime: .agy, threadID: "t-read", cwd: "/Demo/Atlas") { method, _ in
                    methods.append(method)
                    if method == "thread/list" {
                        return [
                            "data": [["id": "t-read", "cwd": "/Demo/Atlas", "source": "cli"]],
                            "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "advance"],
                        ]
                    }
                    return badThread
                }
                XCTFail("异常 thread/read 响应 \(badThread) 必须失败")
            } catch let error as LocalGatewayError {
                XCTAssertEqual(error, .invalidResponse)
            }
            XCTAssertEqual(methods, ["thread/list", "thread/read"])
        }

        // 全局列表持续 same_page_retry 时只重取一次，找不到会话即停止且不调用 thread/read。
        var fallbackCalls = 0
        do {
            _ = try await LocalGatewayClient.readLiveSession(runtime: .agy, threadID: "t-missing", cwd: "/Demo/Atlas") { method, params in
                XCTAssertEqual(method, "thread/list")
                fallbackCalls += 1
                if params["cwd"] != nil {
                    // 模拟目录刚被删除：作用域列表被策略拒绝，回退全局列表。
                    throw LocalGatewayError.requestRejected(code: -32080, reason: "cwd_not_allowed", message: "cwd 不在授权工作区")
                }
                return [
                    "data": [],
                    "nextCursor": "g2",
                    "listMeta": ["schemaVersion": 1, "complete": true, "pageDisposition": "same_page_retry"],
                ]
            }
            XCTFail("持续确认归属且找不到会话时必须失败")
        } catch let error as LocalGatewayError {
            guard case .runtimeUnavailable = error else { return XCTFail("预期 runtimeUnavailable，实际 \(error)") }
        }
        XCTAssertEqual(fallbackCalls, 3, "作用域被拒一次 + 全局 same_page_retry 重取一次")
    }
}

/// 只在测试的临时 URLSession 拦截请求，不接触本机正在运行的后台服务。
private final class SessionAccessProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1", url.path == "/api/pair/local",
              request.httpMethod == "POST", request.timeoutInterval > 25,
              request.value(forHTTPHeaderField: "X-Mimi-Local-Pairing") == "1",
              request.value(forHTTPHeaderField: "Accept") == "application/vnd.mimi.onboarding.v1+json",
              request.value(forHTTPHeaderField: "Authorization") == nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let status: Int
        let data: String
        switch url.port {
        case 4001:
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        case 4002:
            status = 503
            data = #"{"error":{"code":"probe_timeout"}}"#
        case 4003:
            status = 503
            data = #"{"error":{"code":"no_enabled_assistant"}}"#
        case 4004:
            status = 403
            data = #"{"error":{"code":"probe_timeout"}}"#
        case 4005:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        default:
            status = 200
            data = #"{"token":"fixture"}"#
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(data.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class SessionAccessTests: XCTestCase {
    private let endpoint = "http://127.0.0.1:8787"

    private actor Source: DesktopSessionSource {
        private(set) var preparations = 0
        private var failure: LocalGatewayError?

        func fail(with error: LocalGatewayError?) {
            failure = error
        }

        func prepareList(port: Int) async throws -> DesktopSessionReader {
            preparations += 1
            if let failure { throw failure }
            return { runtime, _ in
                let session = DesktopSession(
                    threadID: "row", runtime: runtime, title: runtime.title, projectName: "Project",
                    cwd: "", updatedAt: nil, activity: .idle, holder: nil
                )
                return DesktopSessionListing(sessions: [session], hasMore: true)
            }
        }
    }

    func testCheckAllowsFullServerBudgetAndDistinguishesTimeoutRejectionAndConnectionFailure() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SessionAccessProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = LocalGatewayClient(session: session, requestTimeout: 5)
        let token = try await client.claimToken(port: 4000)
        XCTAssertEqual(token, "fixture")
        for port in 4001...4005 {
            do {
                _ = try await client.claimToken(port: port)
                XCTFail("不应允许读取")
            } catch let error as LocalGatewayError {
                switch (port, error) {
                case (4001, .accessCheckTimedOut), (4002, .accessCheckTimedOut), (4003, .assistantNotReady),
                     (4004, .claimRejected), (4005, .connectionFailed): break
                default: XCTFail("错误类型不符合预期 \(port) \(error)")
                }
            }
        }
    }

    func testOneCheckForAllAssistantsAndRefreshTimeoutPreservesListSelectionAndSearch() async throws {
        let source = Source()
        let store = SessionsStore(source: source)
        await store.reload(endpoint: endpoint, runtimes: SessionRuntime.allCases)
        let requests = await source.preparations
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(store.sessions.count, 4)
        let priorRows = store.sessions
        store.choose(.codex)
        store.query = "Project"
        let selection = try XCTUnwrap(priorRows.first { $0.runtime == .codex })
        store.select(selection.id)
        store.scrollAnchor = selection.id
        await source.fail(with: .accessCheckTimedOut)
        await store.reload(endpoint: endpoint, runtimes: SessionRuntime.allCases)
        XCTAssertEqual(store.phase, .loaded)
        XCTAssertEqual(store.sessions, priorRows)
        XCTAssertEqual(store.selectedSession, selection)
        XCTAssertEqual(store.scrollAnchor, selection.id)
        XCTAssertTrue(store.isShowingDetail)
        XCTAssertEqual(store.query, "Project")
        XCTAssertTrue(store.filteredHasMore)
        XCTAssertNotNil(store.refreshNotice)
        XCTAssertFalse(store.isRefreshing)
        XCTAssertFalse(store.isCheckingAccess)
        await source.fail(with: nil)
        await store.reload(endpoint: endpoint, runtimes: SessionRuntime.allCases)
        XCTAssertNil(store.refreshNotice)
        XCTAssertEqual(store.selectedSession, selection)
    }

    func testTimeoutNeverRestoresOtherHostOrHidesRejection() async {
        let source = Source()
        let store = SessionsStore(source: source)
        await source.fail(with: .accessCheckTimedOut)
        await store.reload(endpoint: endpoint, runtimes: [.codex])
        guard case .failed(let message) = store.phase else { return XCTFail("首次检查超时应可重试") }
        XCTAssertTrue(message.contains("超时"))
        XCTAssertFalse(message.contains("连不上"))
        for (target, error) in [
            ("http://127.0.0.1:9000", LocalGatewayError.accessCheckTimedOut),
            (endpoint, .claimRejected("拒绝")),
            (endpoint, .assistantNotReady)
        ] {
            await source.fail(with: nil)
            await store.reload(endpoint: endpoint, runtimes: [.codex])
            XCTAssertEqual(store.sessions.count, 1)
            await source.fail(with: error)
            await store.reload(endpoint: target, runtimes: [.codex])
            XCTAssertTrue(store.sessions.isEmpty)
            XCTAssertNil(store.refreshNotice)
            XCTAssertEqual(store.needsAssistantCheck, error == .assistantNotReady)
        }
    }

    func testManualRecheckCanUseFreshEvidenceBeforeSlowSiblingFinishes() async throws {
        let gate = AsyncStream.makeStream(of: Void.self)
        defer { gate.continuation.finish() }
        var completed = false
        var checks = 0
        let result = try await SessionsStore.prepareAfterRecheck(earlyCheckAfter: .zero) {
            for await _ in gate.stream { break }
            completed = true
        } prepare: {
            checks += 1
            XCTAssertFalse(completed)
            gate.continuation.yield()
            return { _, _ in DesktopSessionListing(sessions: [], hasMore: false) }
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(checks, 1)
        _ = try await result(.codex, 1)
    }

    func testEarlyCheckCanWaitForQueuedRefreshButNeverRetriesDenial() async {
        for firstError in [LocalGatewayError.assistantNotReady, .claimRejected("拒绝")] {
            let gate = AsyncStream.makeStream(of: Void.self)
            defer { gate.continuation.finish() }
            var completed = false
            var checks = 0
            do {
                _ = try await SessionsStore.prepareAfterRecheck(earlyCheckAfter: .zero) {
                    for await _ in gate.stream { break }
                    completed = true
                } prepare: {
                    checks += 1
                    if checks == 1 {
                        gate.continuation.yield()
                        throw firstError
                    }
                    XCTAssertTrue(completed)
                    return { _, _ in DesktopSessionListing(sessions: [], hasMore: false) }
                }
                XCTAssertEqual(firstError, .assistantNotReady)
                XCTAssertEqual(checks, 2)
            } catch {
                XCTAssertEqual(error as? LocalGatewayError, .claimRejected("拒绝"))
                XCTAssertEqual(checks, 1)
            }
        }
    }

    func testManualRetryRechecksAssistantOnlyWhenRequested() async {
        let host = HostStore.preview(.ready)
        let source = Source()
        let store = SessionsStore(source: source)
        let sequence = host.statusRequestSequence
        await source.fail(with: .assistantNotReady)
        await store.loadForDisplay(host, recentOnly: false)
        XCTAssertTrue(store.needsAssistantCheck)
        XCTAssertEqual(host.statusRequestSequence, sequence)
        await source.fail(with: nil)
        await store.reloadFromHost(host)
        XCTAssertEqual(host.statusRequestSequence, sequence + 1)
        XCTAssertFalse(store.needsAssistantCheck)
        XCTAssertEqual(store.phase, .loaded)
        await store.reloadFromHost(host)
        XCTAssertEqual(host.statusRequestSequence, sequence + 1)
    }
}
