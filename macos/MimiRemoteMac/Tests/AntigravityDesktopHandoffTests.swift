import Foundation
import XCTest
@testable import MimiRemoteMac

final class AntigravityDesktopHandoffTests: XCTestCase {
    private let installedWithAgy: Set<String> = [
        SessionOpenTarget.antigravityDesktopBundleID,
        TerminalApp.ghostty.bundleID,
        TerminalApp.terminal.bundleID,
    ]

    private func agySession(
        id: String = "sess-1234",
        title: String = "修复构建",
        cwd: String = "/Demo/Atlas",
        cwdMissing: Bool = false,
        directInputDenied: Bool = false,
        activity: DesktopSession.Activity = .idle,
        holder: DesktopSession.Holder? = nil,
        source: DesktopSession.Source = .cli
    ) -> DesktopSession {
        DesktopSession(
            threadID: id,
            runtime: .agy,
            title: title,
            projectName: "Atlas",
            cwd: cwd,
            cwdMissing: cwdMissing,
            directInputDenied: directInputDenied,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            activity: activity,
            holder: holder,
            source: source
        )
    }

    func testAntigravityTargetCandidatesPreferenceAndUnavailableReasons() {
        let cli = agySession(source: .cli)
        let other = agySession(source: .other)

        XCTAssertEqual(SessionOpenTarget(storageValue: "desktop.antigravity"), .antigravityDesktop)
        XCTAssertEqual(SessionOpenTarget.antigravityDesktop.storageValue, "desktop.antigravity")
        XCTAssertEqual(SessionOpenTarget.antigravityDesktop.title, "Antigravity")
        XCTAssertTrue(SessionOpenTarget.antigravityDesktop.isDesktopApp)

        let cliCandidates = SessionOpenTarget.candidates(for: cli, installedBundleIDs: installedWithAgy)
        XCTAssertEqual(cliCandidates, [.antigravityDesktop, .terminal(.ghostty), .terminal(.terminal)])
        XCTAssertEqual(
            SessionOpenTarget.preferred(stored: "", candidates: cliCandidates, installedBundleIDs: installedWithAgy),
            .antigravityDesktop
        )

        let otherCandidates = SessionOpenTarget.candidates(for: other, installedBundleIDs: installedWithAgy)
        XCTAssertEqual(otherCandidates, [.antigravityDesktop])

        // Mimi 托管运行中的会话允许点击「使用 Antigravity 打开」（点击后弹确认先中断）；
        // 外部 Antigravity 桌面版占用的会话直接拦截。
        XCTAssertNil(SessionOpenTarget.antigravityDesktop.unavailableReason(
            for: agySession(activity: .running),
            installedBundleIDs: installedWithAgy
        ))
        XCTAssertEqual(
            SessionOpenTarget.antigravityDesktop.unavailableReason(
                for: agySession(activity: .running, holder: .agyDesktop),
                installedBundleIDs: installedWithAgy
            ),
            "Antigravity 桌面版正在使用这条会话，请先在原窗口停止或等待结束后再试。"
        )
        XCTAssertEqual(
            SessionOpenTarget.antigravityDesktop.unavailableReason(
                for: agySession(cwdMissing: true),
                installedBundleIDs: installedWithAgy
            ),
            "这条会话的工作目录不存在，无法在 Antigravity 中续接。"
        )
        XCTAssertEqual(
            SessionOpenTarget.antigravityDesktop.unavailableReason(
                for: agySession(directInputDenied: true, activity: .running),
                installedBundleIDs: installedWithAgy
            ),
            "这条会话当前只允许查看，无法中断正在运行的回合。"
        )
        XCTAssertNil(
            SessionOpenTarget.antigravityDesktop.unavailableReason(
                for: agySession(directInputDenied: true, activity: .idle),
                installedBundleIDs: installedWithAgy
            ),
            "空闲只读会话仍可在桌面版新建续接会话"
        )
        XCTAssertEqual(
            SessionOpenTarget.antigravityDesktop.unavailableReason(for: cli, installedBundleIDs: []),
            "没有找到 Antigravity 桌面版。"
        )
    }

    func testDeepLinkURLPreservesPlusAndProjectParam() throws {
        let url = try XCTUnwrap(AntigravityDesktopLink.url(
            projectID: "2024255a-4fbc-46f9-899e-198646555fef",
            prompt: "继续优化 C++ 与 Swift&Go #1787"
        ))
        XCTAssertEqual(url.scheme, "antigravity")
        XCTAssertEqual(url.host, "open")
        // `+` 必须被显式编码为 `%2B`，防止 JS URLSearchParams 解码为空格。
        XCTAssertTrue(url.absoluteString.contains("C%2B%2B"))
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["project"], "2024255a-4fbc-46f9-899e-198646555fef")
        XCTAssertEqual(items["prompt"], "继续优化 C++ 与 Swift&Go #1787")

        let withoutProject = try XCTUnwrap(AntigravityDesktopLink.url(projectID: "../evil", prompt: "hello"))
        let withoutItems = URLComponents(url: withoutProject, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertNil(withoutItems.first { $0.name == "project" })
    }

    func testProjectMatchingSupportsGitFolderPlainFolderAndNearestParent() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agy-proj-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let repoA = tmp.appendingPathComponent("repo-a", isDirectory: true)
        let repoASub = repoA.appendingPathComponent("packages/app", isDirectory: true)
        let repoB = tmp.appendingPathComponent("repo-b", isDirectory: true)
        try FileManager.default.createDirectory(at: repoASub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repoB, withIntermediateDirectories: true)

        let projectsDir = tmp.appendingPathComponent("projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projectsDir, withIntermediateDirectories: true)

        let rootJSON = """
        {"id":"proj-root","projectResources":{"resources":[{"folderUri":"\(tmp.absoluteString)"}]}}
        """
        let repoAJSON = """
        {"id":"proj-a","projectResources":{"resources":[{"gitFolder":{"folderUri":"\(repoA.absoluteString)","defaultBranch":"main"}}]}}
        """
        let badJSON = "{not json"
        try rootJSON.write(to: projectsDir.appendingPathComponent("1.json"), atomically: true, encoding: .utf8)
        try repoAJSON.write(to: projectsDir.appendingPathComponent("2.json"), atomically: true, encoding: .utf8)
        try badJSON.write(to: projectsDir.appendingPathComponent("3.json"), atomically: true, encoding: .utf8)

        let loaded = AntigravityDesktopLink.loadProjects(projectsDirectory: projectsDir)
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(AntigravityDesktopLink.matchProjectID(for: repoA.path, projects: loaded), "proj-a")
        XCTAssertEqual(AntigravityDesktopLink.matchProjectID(for: repoASub.path, projects: loaded), "proj-a", "子目录应命中最近父项目")
        XCTAssertEqual(AntigravityDesktopLink.matchProjectID(for: repoB.path, projects: loaded), "proj-root")
        XCTAssertNil(AntigravityDesktopLink.matchProjectID(for: "/completely/unrelated", projects: loaded))
    }

    func testTurnParsingExcludesToolOutputsAndRedactsSecrets() throws {
        let thread: [String: Any] = [
            "turns": [
                [
                    "id": "turn-1",
                    "status": "completed",
                    "items": [
                        ["type": "userMessage", "content": [["type": "text", "text": "帮我查 api_key=supersecret123456 怎么配"]]],
                        ["type": "commandExecution", "command": "env", "aggregatedOutput": "SECRET_TOKEN=leaked"],
                        ["type": "reasoning", "text": "internal thought"],
                        ["type": "agentMessage", "text": "已检查完成，Bearer abcdefghijklmnopqrstuvwxyz 已脱敏。"],
                    ],
                ],
            ],
        ]
        let turns = DesktopSessionTurn.parseTurns(from: thread)
        XCTAssertEqual(turns.count, 1)
        XCTAssertEqual(turns[0].userTexts, ["帮我查 api_key=supersecret123456 怎么配"])
        XCTAssertEqual(turns[0].assistantTexts, ["已检查完成，Bearer abcdefghijklmnopqrstuvwxyz 已脱敏。"])

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agy-handoff-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let syntheticKey = ["sk", "1234567890abcdef1234567890"].joined(separator: "-")
        let session = agySession(id: "sess-redact-1", title: "测试 \(syntheticKey)")
        let contextPath = try XCTUnwrap(AntigravityDesktopLink.writeHandoffContextFile(
            session: session,
            turns: turns,
            didInterrupt: true,
            directory: tmp
        ))
        let attrs = try FileManager.default.attributesOfItem(atPath: contextPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600, "交接上下文文件必须是 0600 仅当前用户可读")

        let content = try String(contentsOfFile: contextPath, encoding: .utf8)
        XCTAssertFalse(content.contains("supersecret123456"))
        XCTAssertFalse(content.contains("abcdefghijklmnopqrstuvwxyz"))
        XCTAssertFalse(content.contains("SECRET_TOKEN"))
        XCTAssertTrue(content.contains("[REDACTED]"))
        XCTAssertTrue(content.contains("已先中断原运行中回合"))

        let prompt = AntigravityDesktopLink.buildDeepLinkPrompt(
            session: session,
            turns: turns,
            didInterrupt: true,
            contextFilePath: contextPath
        )
        XCTAssertLessThanOrEqual(prompt.count, AntigravityDesktopLink.maxDeepLinkPromptLength)
        XCTAssertFalse(prompt.contains("supersecret123456"))
        XCTAssertFalse(prompt.contains(syntheticKey))
        XCTAssertTrue(prompt.contains(contextPath))
    }

    func testInterruptLiveSessionWaitsUntilIdleAndRefusesExternalHolder() async throws {
        var methods: [String] = []
        var readCount = 0
        let settled = try await LocalGatewayClient.interruptLiveSession(
            runtime: .agy,
            threadID: "t-run",
            cwd: "/Demo/Atlas",
            maxPollAttempts: 4,
            pollInterval: .zero,
            sleep: { _ in }
        ) { method, params in
            methods.append(method)
            switch method {
            case "thread/list":
                return ["data": [["id": "t-run", "cwd": "/Demo/Atlas", "status": ["type": "active"], "source": "cli"]]]
            case "thread/read":
                readCount += 1
                let status: [String: Any] = readCount >= 3 ? ["type": "idle"] : ["type": "active"]
                return ["thread": ["id": "t-run", "cwd": "/Demo/Atlas", "status": status, "source": "cli"]]
            case "turn/interrupt":
                XCTAssertEqual(params["threadId"] as? String, "t-run")
                return [:]
            default:
                return [:]
            }
        }
        XCTAssertEqual(settled.activity, .idle)
        XCTAssertEqual(methods, ["thread/list", "thread/read", "turn/interrupt", "thread/read", "thread/read"])

        // 外部进程占用时不得调用 turn/interrupt。
        var interruptCalled = false
        do {
            _ = try await LocalGatewayClient.interruptLiveSession(
                runtime: .agy,
                threadID: "t-ext",
                cwd: "/Demo/Atlas",
                maxPollAttempts: 2,
                pollInterval: .zero,
                sleep: { _ in }
            ) { method, _ in
                switch method {
                case "thread/list":
                    return ["data": [["id": "t-ext", "cwd": "/Demo/Atlas", "status": ["type": "active"], "source": "other"]]]
                case "thread/read":
                    return ["thread": [
                        "id": "t-ext",
                        "cwd": "/Demo/Atlas",
                        "status": ["type": "active"],
                        "source": ["custom": "other"],
                        "claudeOwner": ["entrypoint": "desktop"],
                    ]]
                case "turn/interrupt":
                    interruptCalled = true
                    return [:]
                default:
                    return [:]
                }
            }
            XCTFail("外部占用必须拒绝中断")
        } catch let error as LocalGatewayError {
            guard case .requestRejected(_, let reason, _) = error else {
                return XCTFail("意外错误：\(error)")
            }
            XCTAssertEqual(reason, "held_elsewhere")
        }
        XCTAssertFalse(interruptCalled)
    }

    @MainActor
    func testStoreOpenInAntigravityConfirmsInterruptBeforeOpeningAndRespectsCancel() async {
        let running = agySession(id: "t-active", activity: .running, source: .cli)
        let settled = agySession(id: "t-active", activity: .idle, source: .cli)
        let turns = [DesktopSessionTurn(id: "turn-1", status: "interrupted", userTexts: ["继续修 bug"], assistantTexts: ["已定位原因"])]

        final class MockSource: DesktopSessionSource, @unchecked Sendable {
            let initial: DesktopSession
            var liveSession: DesktopSession
            var interruptResult: Result<DesktopSession, Error>
            var turns: [DesktopSessionTurn]
            var interruptCalls = 0

            init(initial: DesktopSession, live: DesktopSession, interruptResult: Result<DesktopSession, Error>, turns: [DesktopSessionTurn]) {
                self.initial = initial
                self.liveSession = live
                self.interruptResult = interruptResult
                self.turns = turns
            }

            func prepareList(port: Int) async throws -> DesktopSessionReader {
                let row = initial
                return { _, _ in DesktopSessionListing(sessions: [row], hasMore: false) }
            }

            func readSession(runtime: SessionRuntime, threadID: String, cwd: String, port: Int) async throws -> DesktopSession {
                liveSession
            }

            func readSessionWithTurns(runtime: SessionRuntime, threadID: String, cwd: String, port: Int) async throws -> (session: DesktopSession, turns: [DesktopSessionTurn]) {
                (liveSession, turns)
            }

            func interruptSession(runtime: SessionRuntime, threadID: String, cwd: String, port: Int) async throws -> DesktopSession {
                interruptCalls += 1
                let result = try interruptResult.get()
                liveSession = result
                return result
            }
        }

        let source = MockSource(initial: running, live: running, interruptResult: .success(settled), turns: turns)
        let store = SessionsStore(source: source)
        await store.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.agy])

        // 1) 用户取消中断确认：不调 interrupt，不打开，不弹错误，返回 false（不改写默认偏好）。
        var openedCount = 0
        let cancelled = await store.openInAntigravityDesktop(
            running,
            endpoint: "http://127.0.0.1:8787",
            installedBundleIDs: installedWithAgy,
            confirmInterrupt: { _ in false },
            open: { _, _, _ in openedCount += 1 }
        )
        XCTAssertFalse(cancelled)
        XCTAssertEqual(source.interruptCalls, 0)
        XCTAssertEqual(openedCount, 0)
        XCTAssertNil(store.actionError)

        // 2) 用户确认中断：先 interrupt 等停稳，再读轮次并打开，传入 didInterrupt = true。
        var capturedInterrupted = false
        var capturedTurns: [DesktopSessionTurn] = []
        let confirmed = await store.openInAntigravityDesktop(
            running,
            endpoint: "http://127.0.0.1:8787",
            installedBundleIDs: installedWithAgy,
            confirmInterrupt: { _ in true },
            open: { _, fetchedTurns, didInterrupt in
                openedCount += 1
                capturedInterrupted = didInterrupt
                capturedTurns = fetchedTurns
            }
        )
        XCTAssertTrue(confirmed)
        XCTAssertEqual(source.interruptCalls, 1)
        XCTAssertEqual(openedCount, 1)
        XCTAssertTrue(capturedInterrupted)
        XCTAssertEqual(capturedTurns, turns)
        XCTAssertNil(store.actionError)
    }

    func testReadLiveSessionWithTurnsFetchesSummaryTurnsWhenThreadReadOmitsTurns() async throws {
        var calls: [(method: String, params: [String: Any])] = []
        let snapshot = try await LocalGatewayClient.readLiveSessionWithTurns(
            runtime: .agy,
            threadID: "t-paginated",
            cwd: "/Demo/Atlas"
        ) { method, params in
            calls.append((method, params))
            switch method {
            case "thread/list":
                return ["data": [[
                    "id": "t-paginated",
                    "name": "修复交接历史",
                    "cwd": "/Demo/Atlas",
                    "status": ["type": "idle"],
                    "source": "cli",
                ]]]
            case "thread/read":
                XCTAssertEqual(params["includeTurns"] as? Bool, false)
                // 模拟真实 agentd 网关行为：强制返回 historyMode=paginated 与空 turns。
                return ["thread": [
                    "id": "t-paginated",
                    "name": "修复交接历史",
                    "cwd": "/Demo/Atlas",
                    "status": ["type": "idle"],
                    "source": "cli",
                    "historyMode": "paginated",
                    "turns": [],
                ]]
            case "thread/turns/list":
                XCTAssertEqual(params["threadId"] as? String, "t-paginated")
                XCTAssertEqual(params["sortDirection"] as? String, "desc")
                XCTAssertEqual(params["itemsView"] as? String, "summary")
                return [
                    "data": [
                        [
                            "id": "t-paginated:turn:2",
                            "status": "interrupted",
                            "items": [
                                ["type": "userMessage", "content": [["type": "text", "text": "继续检查 api_key=secret987654321 的脱敏"]]],
                                ["type": "agentMessage", "text": "第二轮已定位到网关重写。"],
                            ],
                        ],
                        [
                            "id": "t-paginated:turn:1",
                            "status": "completed",
                            "items": [
                                ["type": "userMessage", "content": [["type": "text", "text": "先梳理第一轮目标"]]],
                                ["type": "agentMessage", "text": "第一轮完成。"],
                            ],
                        ],
                    ],
                    "nextCursor": NSNull(),
                ]
            default:
                XCTFail("意外 RPC：\(method)")
                return [:]
            }
        }

        XCTAssertEqual(calls.map(\.method), ["thread/list", "thread/read", "thread/turns/list"])
        XCTAssertEqual(snapshot.session.threadID, "t-paginated")
        XCTAssertEqual(snapshot.turns.map(\.id), ["t-paginated:turn:1", "t-paginated:turn:2"])
        XCTAssertEqual(snapshot.turns.last?.userTexts, ["继续检查 api_key=secret987654321 的脱敏"])

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agy-live-turns-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let handoff = try XCTUnwrap(AntigravityDesktopLink.prepareHandoff(
            session: snapshot.session,
            turns: snapshot.turns,
            didInterrupt: true,
            projectsDirectory: tmp,
            handoffDirectory: tmp
        ))
        let contextPath = try XCTUnwrap(handoff.contextFilePath)
        let attrs = try FileManager.default.attributesOfItem(atPath: contextPath)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let content = try String(contentsOfFile: contextPath, encoding: .utf8)
        XCTAssertTrue(content.contains("先梳理第一轮目标"))
        XCTAssertTrue(content.contains("第二轮已定位到网关重写"))
        XCTAssertFalse(content.contains("secret987654321"))
        XCTAssertTrue(content.contains("[REDACTED]"))
        XCTAssertTrue(handoff.prompt.contains("最近一次要求：继续检查 api_key=[REDACTED] 的脱敏"))
        XCTAssertTrue(handoff.prompt.contains(contextPath))
    }

    func testReadLiveSessionWithTurnsPrependsFirstTurnWhenPaginatedAndSupportsLegacyFallbacks() async throws {
        var turnListDirections: [String] = []
        let longSnapshot = try await LocalGatewayClient.readLiveSessionWithTurns(
            runtime: .agy,
            threadID: "t-long",
            cwd: "/Demo/Atlas",
            recentTurnsLimit: 2,
            headTurnsLimit: 2
        ) { method, params in
            switch method {
            case "thread/list":
                return ["data": [["id": "t-long", "cwd": "/Demo/Atlas", "status": ["type": "idle"], "source": ["custom": "other"]]]]
            case "thread/read":
                return ["thread": ["id": "t-long", "cwd": "/Demo/Atlas", "status": ["type": "idle"], "source": ["custom": "other"], "turns": []]]
            case "thread/turns/list":
                let direction = params["sortDirection"] as? String ?? ""
                turnListDirections.append(direction)
                if direction == "desc" {
                    return [
                        "data": [
                            ["id": "turn-10", "status": "completed", "items": [["type": "userMessage", "content": "第 10 轮收尾"]]],
                            ["id": "turn-9", "status": "completed", "items": [["type": "userMessage", "content": "第 9 轮验证"]]],
                        ],
                        "nextCursor": "cursor-older",
                    ]
                }
                return [
                    "turns": [
                        ["id": "turn-0-empty", "status": "completed", "items": [["type": "commandExecution", "command": "ls"]]],
                        ["id": "turn-1", "status": "completed", "items": [["type": "userMessage", "content": "第 1 轮原始目标"]]],
                    ],
                ]
            default:
                return [:]
            }
        }
        XCTAssertEqual(turnListDirections, ["desc", "asc"])
        XCTAssertEqual(longSnapshot.turns.map(\.id), ["turn-1", "turn-9", "turn-10"])
        XCTAssertEqual(longSnapshot.turns.first?.userTexts, ["第 1 轮原始目标"])
        XCTAssertEqual(longSnapshot.turns.last?.userTexts, ["第 10 轮收尾"])

        // 旧后端不支持 thread/turns/list 时，兼容回退到 thread/read 内联 turns，同时保留已校验会话状态。
        let legacySnapshot = try await LocalGatewayClient.readLiveSessionWithTurns(
            runtime: .agy,
            threadID: "t-legacy",
            cwd: "/Demo/Atlas"
        ) { method, _ in
            switch method {
            case "thread/list":
                return ["data": [["id": "t-legacy", "cwd": "/Demo/Atlas", "status": ["type": "idle"], "source": "cli"]]]
            case "thread/read":
                return ["thread": [
                    "id": "t-legacy",
                    "cwd": "/Demo/Atlas",
                    "status": ["type": "idle"],
                    "source": "cli",
                    "turns": [[
                        "id": "legacy-1",
                        "status": "completed",
                        "items": [["type": "userMessage", "content": "旧版内联轮次"]],
                    ]],
                ]]
            case "thread/turns/list":
                throw LocalGatewayError.requestRejected(code: -32601, reason: nil, message: "Method not found")
            default:
                return [:]
            }
        }
        XCTAssertEqual(legacySnapshot.session.threadID, "t-legacy")
        XCTAssertEqual(legacySnapshot.turns.map(\.id), ["legacy-1"])
        XCTAssertEqual(legacySnapshot.turns.first?.userTexts, ["旧版内联轮次"])
    }
}
