import SwiftUI
import XCTest
@testable import MimiRemoteMac

final class DesktopSessionParserTests: XCTestCase {
    func testTitleUsesNameThenFirstPreviewLineThenPlaceholder() {
        XCTAssertEqual(DesktopSessionParser.title(from: ["name": "  修复登录  ", "preview": "别的"]), "修复登录")
        XCTAssertEqual(DesktopSessionParser.title(from: ["name": "", "preview": "第一行\n第二行"]), "第一行")
        XCTAssertEqual(DesktopSessionParser.title(from: ["name": NSNull(), "preview": "  "]), DesktopSessionParser.untitled)
    }

    func testSubagentsAreNotListedButForksAre() {
        let base: [String: Any] = ["id": "t1", "cwd": "/repo"]
        XCTAssertNotNil(DesktopSessionParser.session(from: base, runtime: .codex))
        XCTAssertNotNil(DesktopSessionParser.session(from: base.merging(["forkedFromId": "t0"]) { $1 }, runtime: .codex))
        XCTAssertNotNil(DesktopSessionParser.session(from: base.merging(["parentThreadId": NSNull()]) { $1 }, runtime: .codex))
        XCTAssertNil(DesktopSessionParser.session(from: base.merging(["parentThreadId": "t0"]) { $1 }, runtime: .codex))
        XCTAssertNil(DesktopSessionParser.session(from: base.merging(["threadSource": "subAgent"]) { $1 }, runtime: .codex))
        XCTAssertNil(DesktopSessionParser.session(
            from: base.merging(["source": ["subAgent": ["thread_spawn": [String: Any]()]]]) { $1 }, runtime: .codex
        ))
        XCTAssertNil(DesktopSessionParser.session(from: ["cwd": "/repo"], runtime: .codex), "没有 id 的条目无法交接")
    }

    func testProjectNamePrefersGatewayAnnotation() throws {
        let annotated = try XCTUnwrap(DesktopSessionParser.session(from: [
            "id": "t1", "cwd": "/Users/me/code/repo/sub",
            "mimiRemote": ["discovery": "global", "projectName": "repo"],
        ], runtime: .claude))
        XCTAssertEqual(annotated.projectName, "repo")
        let plain = try XCTUnwrap(DesktopSessionParser.session(from: ["id": "t2", "cwd": "/Users/me/code/other"], runtime: .claude))
        XCTAssertEqual(plain.projectName, "other")
    }

    func testTimestampsAcceptSecondsAndMilliseconds() {
        let seconds = DesktopSessionParser.date(from: NSNumber(value: 1_794_314_866))
        let millis = DesktopSessionParser.date(from: NSNumber(value: 1_794_314_866_000))
        XCTAssertEqual(seconds, millis)
        XCTAssertNil(DesktopSessionParser.date(from: NSNull()))
        XCTAssertNil(DesktopSessionParser.date(from: NSNumber(value: 0)))
    }

    func testActivityFollowsStatusAndFlags() {
        XCTAssertEqual(DesktopSessionParser.activity(from: ["type": "notLoaded"]), .idle)
        XCTAssertEqual(DesktopSessionParser.activity(from: "idle"), .idle)
        XCTAssertEqual(DesktopSessionParser.activity(from: ["type": "active", "activeFlags": []]), .running)
        XCTAssertEqual(DesktopSessionParser.activity(from: ["type": "active", "activeFlags": ["waitingOnApproval"]]), .waitingForApproval)
        XCTAssertEqual(DesktopSessionParser.activity(from: ["type": "active", "activeFlags": ["waitingOnUserInput"]]), .waitingForInput)
        XCTAssertEqual(DesktopSessionParser.activity(from: ["type": "systemError"]), .failed)
        XCTAssertEqual(DesktopSessionParser.activity(from: nil), .idle)
    }

    func testHolderUsesTheSameSignalsAsThePhone() {
        XCTAssertEqual(DesktopSessionParser.holder(from: ["writerHeldElsewhere": true], runtime: .codex), .otherCodexProcess)
        XCTAssertNil(DesktopSessionParser.holder(from: ["writerHeldElsewhere": false], runtime: .codex))
        XCTAssertNil(DesktopSessionParser.holder(from: [:], runtime: .claude))
        XCTAssertEqual(DesktopSessionParser.holder(from: ["claudeOwner": ["entrypoint": "claude-desktop"]], runtime: .claude), .claudeDesktop)
        XCTAssertEqual(DesktopSessionParser.holder(from: ["claudeOwner": ["entrypoint": "cli"]], runtime: .claude), .claudeTerminal)
        XCTAssertEqual(DesktopSessionParser.holder(from: ["claudeOwner": ["entrypoint": "sdk-ts"]], runtime: .claude), .otherClaudeProcess)
    }

    func testPageKeepsCursorAndDropsEmptyCursor() {
        let page = DesktopSessionParser.page(from: [
            "data": [["id": "a", "cwd": "/x"], ["id": "b", "cwd": "/x", "parentThreadId": "a"]],
            "nextCursor": "mimi_next",
        ], runtime: .codex)
        XCTAssertEqual(page.sessions.map(\.threadID), ["a"])
        XCTAssertEqual(page.nextCursor, "mimi_next")
        XCTAssertNil(DesktopSessionParser.page(from: ["data": [], "nextCursor": ""], runtime: .codex).nextCursor)
    }

    func testSessionIDsAreUniqueAcrossRuntimes() {
        let codex = DesktopSessionParser.session(from: ["id": "same"], runtime: .codex)
        let claude = DesktopSessionParser.session(from: ["id": "same"], runtime: .claude)
        XCTAssertNotEqual(codex?.id, claude?.id)
    }

    func testSearchMatchesTitleOrProject() throws {
        let session = try XCTUnwrap(DesktopSessionParser.session(
            from: ["id": "t", "name": "Fix Login", "mimiRemote": ["projectName": "website"]], runtime: .codex
        ))
        XCTAssertTrue(session.matches("login"))
        XCTAssertTrue(session.matches("WEB"))
        XCTAssertTrue(session.matches("  "))
        XCTAssertFalse(session.matches("deploy"))
    }
}

final class DesktopSessionGroupingTests: XCTestCase {
    func testGroupsByDayAndSortsNewestFirst() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = Date(timeIntervalSince1970: 1_794_400_000) // 上海时间晚上 8 点多
        func session(_ id: String, hoursAgo: Double?) -> DesktopSession {
            DesktopSession(
                threadID: id, runtime: .codex, title: id, projectName: "p", cwd: "/p",
                updatedAt: hoursAgo.map { now.addingTimeInterval(-$0 * 3_600) },
                activity: .idle, holder: nil
            )
        }
        let sections = DesktopSessionGrouping.sections([
            session("older", hoursAgo: 24 * 30),
            session("today-early", hoursAgo: 2),
            session("today-late", hoursAgo: 0.1),
            session("yesterday", hoursAgo: 30),
            session("week", hoursAgo: 24 * 4),
            session("unknown", hoursAgo: nil),
        ], now: now, calendar: calendar)
        XCTAssertEqual(sections.map(\.title), ["今天", "昨天", "最近 7 天", "更早"])
        XCTAssertEqual(sections[0].sessions.map(\.threadID), ["today-late", "today-early"])
        XCTAssertEqual(sections[3].sessions.map(\.threadID), ["older", "unknown"])
    }

    func testBadgesAndTimeText() {
        let now = Date(timeIntervalSince1970: 1_794_400_000)
        let session = DesktopSession(
            threadID: "t", runtime: .claude, title: "t", projectName: "p", cwd: "",
            updatedAt: now, activity: .running, holder: .claudeDesktop
        )
        XCTAssertEqual(SessionRowBadge.badges(for: session).map(\.title), ["运行中", "Claude 桌面版已打开"])
        XCTAssertEqual(SessionRowBadge.timeText(for: nil, now: now), "")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let today = SessionRowBadge.timeText(for: now.addingTimeInterval(-600), now: now, calendar: calendar)
        let yesterday = SessionRowBadge.timeText(for: now.addingTimeInterval(-30 * 3_600), now: now, calendar: calendar)
        XCTAssertFalse(today.isEmpty)
        // 昨天的行显示具体时间，不再写「1 天前」。
        XCTAssertTrue(yesterday.contains(":"), yesterday)
        XCTAssertNotEqual(today, yesterday)
    }
}

final class LocalGatewayClientTests: XCTestCase {
    func testPortComesFromEndpointAndDefaultsTo8787() {
        XCTAssertEqual(LocalGatewayClient.port(fromEndpoint: "http://100.64.0.1:9000"), 9000)
        XCTAssertEqual(LocalGatewayClient.port(fromEndpoint: "http://mimi.local"), 8787)
        XCTAssertNil(LocalGatewayClient.port(fromEndpoint: ""))
    }

    func testThreadListParamsMatchPhoneGlobalDiscovery() {
        let first = LocalGatewayClient.threadListParams(cursor: nil)
        XCTAssertNil(first["cwd"], "不带 cwd 才走网关的受控全局发现")
        XCTAssertNil(first["cursor"])
        XCTAssertEqual(first["sourceKinds"] as? [String], ["cli", "vscode", "appServer", "subAgent"])
        XCTAssertEqual(first["archived"] as? Bool, false)
        XCTAssertEqual(LocalGatewayClient.threadListParams(cursor: "mimi_x")["cursor"] as? String, "mimi_x")
    }

    func testGatewayErrorMessageDropsMachineCode() {
        XCTAssertEqual(LocalJSONRPCChannel.message(from: ["message": "CLAUDE_DISABLED: Claude Code runtime 未启用"]), "Claude Code runtime 未启用")
        XCTAssertEqual(LocalJSONRPCChannel.message(from: ["message": "thread/list.cursor 已失效"]), "thread/list.cursor 已失效")
        XCTAssertEqual(LocalJSONRPCChannel.message(from: [:]), "服务返回了错误。")
    }
}

@MainActor
final class SessionsStoreTests: XCTestCase {
    private struct FakeSource: DesktopSessionSource {
        var results: [SessionRuntime: Result<DesktopSessionListing, LocalGatewayError>]
        var liveResults: [String: Result<DesktopSession, LocalGatewayError>] = [:]

        func prepareList(port: Int) async throws -> DesktopSessionReader {
            { runtime, _ in
                try self.results[runtime, default: .failure(.invalidResponse)].get()
            }
        }

        func readSession(runtime: SessionRuntime, threadID: String, cwd: String, port: Int) async throws -> DesktopSession {
            try liveResults[threadID, default: .failure(.invalidResponse)].get()
        }
    }

    /// 只实现列表、不实现实时读取的来源：交接前复核必须 fail-closed。
    private struct ListOnlySource: DesktopSessionSource {
        func prepareList(port: Int) async throws -> DesktopSessionReader {
            { _, _ in throw LocalGatewayError.invalidResponse }
        }
    }

    private func listing(_ runtime: SessionRuntime, ids: [String], hasMore: Bool = false) -> DesktopSessionListing {
        DesktopSessionListing(sessions: ids.map {
            DesktopSession(threadID: $0, runtime: runtime, title: $0, projectName: "p", cwd: "/p",
                           updatedAt: Date(), activity: .idle, holder: nil)
        }, hasMore: hasMore)
    }

    func testOverviewUsesMostRecentSessionsAcrossRuntimesAndFocusingClearsHiddenFilters() async throws {
        let store = SessionsStore.demo
        let scope = SessionScope(host: SessionRuntime.allCases, clients: [])
        let newest = store.recent(for: scope)
        XCTAssertEqual(newest.count, 3)
        XCTAssertEqual(newest.map(\.runtime), [.codex, .claude, .codex])
        store.filter = .claude
        store.query = "没有匹配的搜索"
        XCTAssertEqual(store.recent(for: scope), newest)
        XCTAssertTrue(store.visibleSections.isEmpty)

        let target = try XCTUnwrap(newest.first)
        store.focus(target)
        XCTAssertEqual(store.query, "")
        XCTAssertEqual(store.filter, .all)
        XCTAssertEqual(store.selectedSession, target)
        XCTAssertEqual(store.scrollAnchor, target.id)
        XCTAssertTrue(store.isShowingDetail)

        store.toggleDetail()
        XCTAssertFalse(store.isShowingDetail)
        XCTAssertEqual(store.selectedSession, target)
        store.toggleDetail()
        XCTAssertEqual(store.selectedSession, target)
        XCTAssertTrue(store.isShowingDetail)
        store.showAll()
        XCTAssertNil(store.selectedSession)
        XCTAssertNil(store.scrollAnchor)
        XCTAssertFalse(store.isShowingDetail)
    }

    private actor MenuSource: DesktopSessionSource {
        private(set) var reads = 0

        func prepareList(port: Int) async throws -> DesktopSessionReader {
            reads += 1
            if reads == 1 { throw LocalGatewayError.invalidResponse }
            return { _, _ in DesktopSessionListing(sessions: [], hasMore: false) }
        }
    }

    func testMenuRefreshRetriesFailureAndBypassesRecentCache() async {
        let host = HostStore.preview(.ready)
        let source = MenuSource()
        let sessions = SessionsStore(source: source)
        host.workspace.sessions = sessions
        await sessions.loadForDisplay(host, recentOnly: true)
        guard case .failed = sessions.phase else { return XCTFail("首次读取应失败") }
        sessions.invalidateDisplayCache()
        await sessions.loadForDisplay(host, recentOnly: true)
        XCTAssertEqual(sessions.phase, .loaded)
        await sessions.loadForDisplay(host, recentOnly: true)
        let cachedReads = await source.reads
        XCTAssertEqual(cachedReads, 2)
        sessions.invalidateDisplayCache()
        await sessions.loadForDisplay(host, recentOnly: true)
        let refreshedReads = await source.reads
        XCTAssertEqual(refreshedReads, 3)
    }

    func testMenuDoesNotOfferSessionsFromAnotherService() async throws {
        let host = HostStore.preview(.ready)
        let sessions = SessionsStore(source: FakeSource(results: [
            .codex: .success(listing(.codex, ids: ["sample"]))
        ]))
        host.workspace.sessions = sessions
        await sessions.reload(endpoint: "http://previous.local:8787", runtimes: [.codex])
        XCTAssertEqual(sessions.sessions.count, 1)
        XCTAssertTrue(sessions.menuRecents(for: host).isEmpty)

        let endpoint = try XCTUnwrap(SessionsStore.endpoint(for: host))
        await sessions.reload(endpoint: endpoint, runtimes: [.codex])
        XCTAssertEqual(sessions.menuRecents(for: host).map(\.threadID), ["sample"])
    }

    func testFilteredRefreshKeepsLocationButHiddenAndRemovedSessionsCannotBeOpened() async throws {
        let store = SessionsStore(source: FakeSource(results: [
            .codex: .success(listing(.codex, ids: ["shared"])),
            .claude: .success(listing(.claude, ids: ["shared"])),
        ]))
        let endpoint = "http://127.0.0.1:8787"
        await store.reload(endpoint: endpoint, runtimes: [.codex, .claude])
        let codex = try XCTUnwrap(store.sessions.first(where: { $0.runtime == .codex }))
        store.focus(codex)
        store.query = "sha"
        store.filter = .codex
        store.scrollAnchor = codex.id
        await store.reload(endpoint: endpoint, runtimes: [.codex, .claude])
        XCTAssertEqual(store.query, "sha")
        XCTAssertEqual(store.filter, .codex)
        XCTAssertEqual(store.scrollAnchor, codex.id)
        XCTAssertEqual(store.selectedSession, codex)
        XCTAssertTrue(store.isShowingDetail)

        store.filter = .claude
        XCTAssertFalse(store.isShowingDetail)
        XCTAssertNil(store.selectedSession)
        store.select(codex.id)
        XCTAssertFalse(store.isShowingDetail)

        store.focus(codex)
        await store.reload(endpoint: endpoint, runtimes: [.claude])
        XCTAssertNil(store.selectedSession)
        XCTAssertFalse(store.isShowingDetail)
        XCTAssertNil(store.scrollAnchor)
        store.focus(codex)
        XCTAssertFalse(store.isShowingDetail)
        XCTAssertEqual(store.sessions.first?.runtime, .claude)
    }

    func testOverviewRefreshRejectsStoppedServiceEvenWithPreviousStatus() async {
        let host = HostStore.preview(.ready)
        let store = SessionsStore.demo
        XCTAssertTrue(store.isDemo)
        await store.reloadFromHost(host)
        XCTAssertEqual(store.phase, .loaded)
        XCTAssertEqual(store.recent(for: host.sessionScope).count, 3)
        host.lifecycle = .stopped
        XCTAssertNotNil(host.status)
        await store.reloadFromHost(host)
        XCTAssertEqual(host.lifecycle, .stopped)
        XCTAssertTrue(store.sessions.isEmpty)
        if case .failed = store.phase {
            XCTAssertFalse(store.isRefreshing)
        } else {
            XCTFail("已停服时不能继续显示旧会话。")
        }
    }

    func testMergesRuntimesAndFilters() async {
        let store = SessionsStore(source: FakeSource(results: [
            .codex: .success(listing(.codex, ids: ["c1"], hasMore: true)),
            .claude: .success(listing(.claude, ids: ["k1", "k2"])),
        ]))
        await store.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.codex, .claude])
        XCTAssertEqual(store.phase, .loaded)
        XCTAssertEqual(store.sessions.count, 3)
        XCTAssertTrue(store.hasMore)
        store.filter = .claude
        XCTAssertEqual(store.visibleSections.flatMap(\.sessions).map(\.threadID).sorted(), ["k1", "k2"])
        store.query = "k2"
        XCTAssertEqual(store.visibleSections.flatMap(\.sessions).map(\.threadID), ["k2"])
        store.query = "nothing"
        XCTAssertTrue(store.isEmptyAfterFiltering)
        XCTAssertFalse(store.filteredHasMore)
        store.choose(.codex)
        XCTAssertTrue(store.filteredHasMore, "当前助手有更多历史时可继续读取")
    }

    func testEmptyFirstPagesStillOfferMore() async {
        let store = SessionsStore(source: FakeSource(results: [
            .codex: .success(listing(.codex, ids: [], hasMore: true)),
        ]))
        await store.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.codex])
        XCTAssertEqual(store.phase, .loaded)
        XCTAssertTrue(store.sessions.isEmpty)
        XCTAssertTrue(store.hasMore)
    }

    func testOneRuntimeFailingKeepsTheOtherWithNotice() async {
        let store = SessionsStore(source: FakeSource(results: [
            .codex: .success(listing(.codex, ids: ["c1"])),
            .claude: .failure(.runtimeUnavailable("Claude Code runtime 未启用")),
        ]))
        await store.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.codex, .claude])
        XCTAssertEqual(store.phase, .loaded)
        XCTAssertEqual(store.sessions.map(\.threadID), ["c1"])
        XCTAssertEqual(store.notices, ["暂时读不到 Claude 会话：Claude Code runtime 未启用"])
    }

    func testAllRuntimesFailingShowsError() async {
        let store = SessionsStore(source: FakeSource(results: [
            .codex: .failure(.connectionFailed("连不上本机的 Mimi 服务。")),
        ]))
        await store.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.codex])
        XCTAssertEqual(store.phase, .failed("连不上本机的 Mimi 服务。"))
        XCTAssertTrue(store.sessions.isEmpty)
    }

    func testOpenInCodexDesktopOpensOrShowsError() async {
        let store = SessionsStore(source: FakeSource(results: [:]))
        let codex = DesktopSession(threadID: "c1", runtime: .codex, title: "c1", projectName: "p", cwd: "/repo",
                                   updatedAt: nil, activity: .running, holder: .otherCodexProcess)
        var opened: [String] = []
        await store.openInCodexDesktop(codex) { opened.append($0) }
        XCTAssertEqual(opened, ["c1"], "不看占用状态，直接打开")
        XCTAssertNil(store.actionError)
        await store.openInCodexDesktop(codex) { _ in throw AgentClientError.commandFailed("没有找到 Codex 桌面版。") }
        XCTAssertEqual(store.actionError, "没有找到 Codex 桌面版。")
        XCTAssertNil(store.workingSessionID)
    }

    func testContinueInTerminalLaunchesGeneratedCommandOrExplains() async {
        let store = SessionsStore(source: FakeSource(results: [:]))
        let codex = DesktopSession(threadID: "c1", runtime: .codex, title: "c1", projectName: "p", cwd: "/repo",
                                   updatedAt: nil, activity: .running, holder: nil)
        var launched: [TerminalHandoffCommand] = []
        await store.continueInTerminal(codex, command: { runtime, id, cwd in
            TerminalHandoffCommand(cwd: cwd, argv: ["codex", "resume", id, runtime.rawValue])
        }, launch: { launched.append($0) })
        XCTAssertEqual(launched, [TerminalHandoffCommand(cwd: "/repo", argv: ["codex", "resume", "c1", "codex"])])

        let busyClaude = DesktopSession(threadID: "k1", runtime: .claude, title: "k1", projectName: "p", cwd: "/repo",
                                        updatedAt: nil, activity: .running, holder: nil)
        await store.continueInTerminal(busyClaude, command: { _, _, _ in
            XCTFail("不该生成命令")
            return TerminalHandoffCommand(cwd: "", argv: [])
        }, launch: { _ in })
        XCTAssertNotNil(store.actionError, "无效的 Claude 会话 ID 必须拒绝交接")

        let agyCLI = DesktopSession(
            threadID: "11111111-2222-4333-8444-555555555555", runtime: .agy, title: "agy", projectName: "p", cwd: "/repo",
            updatedAt: nil, activity: .idle, holder: nil, source: .cli
        )
        launched = []
        let agyStore = SessionsStore(source: FakeSource(
            results: [.agy: .success(DesktopSessionListing(sessions: [agyCLI], hasMore: false))],
            liveResults: [agyCLI.threadID: .success(agyCLI)]
        ))
        await agyStore.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.agy])
        await agyStore.continueInTerminal(
            agyCLI,
            endpoint: "http://127.0.0.1:8787",
            command: { runtime, id, cwd in
                TerminalHandoffCommand(
                    cwd: cwd,
                    argv: ["/usr/local/bin/agy", "--conversation", id, runtime.rawValue],
                    unsetEnv: ["__CFBundleIdentifier", "ANTIGRAVITY_*"]
                )
            },
            launch: { launched.append($0) }
        )
        XCTAssertEqual(launched.count, 1)
        XCTAssertEqual(launched.first?.unsetEnv, ["__CFBundleIdentifier", "ANTIGRAVITY_*"])
        XCTAssertNil(agyStore.actionError)

        let agyDesktop = DesktopSession(
            threadID: "other-1", runtime: .agy, title: "desktop", projectName: "p", cwd: "/repo",
            updatedAt: nil, activity: .idle, holder: nil, source: .other
        )
        await agyStore.continueInTerminal(
            agyDesktop,
            endpoint: "http://127.0.0.1:8787",
            command: { _, _, _ in
                XCTFail("桌面版来源 Antigravity 会话不应生成终端命令")
                return TerminalHandoffCommand(cwd: "", argv: [])
            },
            launch: { _ in XCTFail("桌面版来源 Antigravity 会话不应启动终端") }
        )
        XCTAssertEqual(agyStore.actionError, "这条会话来自 Antigravity 桌面版，暂不支持在终端继续。")
    }

    func testContinueInTerminalRevalidatesAgyLiveStateBeforeLaunching() async throws {
        let threadID = "11111111-2222-4333-8444-555555555555"
        let staleIdle = DesktopSession(
            threadID: threadID, runtime: .agy, title: "agy", projectName: "p", cwd: "/repo",
            updatedAt: nil, activity: .idle, holder: nil, source: .cli
        )

        // 1. 列表快照空闲，但实时状态已变为运行中 -> 拒绝并更新列表快照，不启动终端。
        let runningLive = DesktopSession(
            threadID: threadID, runtime: .agy, title: "agy", projectName: "p", cwd: "/repo",
            updatedAt: nil, activity: .running, holder: nil, source: .cli
        )
        let runningStore = SessionsStore(source: FakeSource(
            results: [.agy: .success(DesktopSessionListing(sessions: [staleIdle], hasMore: false))],
            liveResults: [threadID: .success(runningLive)]
        ))
        await runningStore.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.agy])
        await runningStore.continueInTerminal(
            staleIdle,
            endpoint: "http://127.0.0.1:8787",
            command: { _, _, _ in
                XCTFail("运行中会话不应生成终端命令")
                return TerminalHandoffCommand(cwd: "", argv: [])
            },
            launch: { _ in XCTFail("运行中会话不应启动终端") }
        )
        XCTAssertEqual(runningStore.actionError, "这一轮结束后才能在终端继续。")
        XCTAssertEqual(runningStore.sessions.first?.activity, .running)
        XCTAssertNil(runningStore.workingSessionID)

        // 2. 列表快照空闲，但实时状态已被外部桌面版占用 -> 拒绝并更新列表快照，不启动终端。
        let heldLive = DesktopSession(
            threadID: threadID, runtime: .agy, title: "agy", projectName: "p", cwd: "/repo",
            updatedAt: nil, activity: .running, holder: .agyDesktop, source: .cli
        )
        let heldStore = SessionsStore(source: FakeSource(
            results: [.agy: .success(DesktopSessionListing(sessions: [staleIdle], hasMore: false))],
            liveResults: [threadID: .success(heldLive)]
        ))
        await heldStore.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.agy])
        await heldStore.continueInTerminal(
            staleIdle,
            endpoint: "http://127.0.0.1:8787",
            command: { _, _, _ in
                XCTFail("外部占用会话不应生成终端命令")
                return TerminalHandoffCommand(cwd: "", argv: [])
            },
            launch: { _ in XCTFail("外部占用会话不应启动终端") }
        )
        XCTAssertEqual(heldStore.actionError, "Antigravity 桌面版正在使用这条会话。")
        XCTAssertEqual(heldStore.sessions.first?.holder, .agyDesktop)
        XCTAssertNil(heldStore.workingSessionID)

        // 3. 实时读取超时 -> 给出超时提示并停止，不启动终端。
        let timeoutStore = SessionsStore(source: FakeSource(
            results: [.agy: .success(DesktopSessionListing(sessions: [staleIdle], hasMore: false))],
            liveResults: [threadID: .failure(.timedOut)]
        ))
        await timeoutStore.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.agy])
        await timeoutStore.continueInTerminal(
            staleIdle,
            endpoint: "http://127.0.0.1:8787",
            command: { _, _, _ in
                XCTFail("读取超时时不应生成终端命令")
                return TerminalHandoffCommand(cwd: "", argv: [])
            },
            launch: { _ in XCTFail("读取超时时不应启动终端") }
        )
        XCTAssertEqual(timeoutStore.actionError, "确认 Antigravity 会话最新状态超时，已取消打开。请稍后重试。")
        XCTAssertNil(timeoutStore.workingSessionID)

        // 4. 服务不可用（无 endpoint）或目录刚缺失 -> 拒绝且不启动终端。
        await timeoutStore.continueInTerminal(
            staleIdle,
            endpoint: nil,
            command: { _, _, _ in
                XCTFail("无可用服务时不应生成终端命令")
                return TerminalHandoffCommand(cwd: "", argv: [])
            },
            launch: { _ in XCTFail("无可用服务时不应启动终端") }
        )
        XCTAssertTrue(timeoutStore.actionError?.contains("无法确认") == true)

        let missingCWDLive = DesktopSession(
            threadID: threadID, runtime: .agy, title: "agy", projectName: "", cwd: "", cwdMissing: true,
            updatedAt: nil, activity: .idle, holder: nil, source: .cli
        )
        let missingStore = SessionsStore(source: FakeSource(
            results: [.agy: .success(DesktopSessionListing(sessions: [staleIdle], hasMore: false))],
            liveResults: [threadID: .success(missingCWDLive)]
        ))
        await missingStore.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.agy])
        await missingStore.continueInTerminal(
            staleIdle,
            endpoint: "http://127.0.0.1:8787",
            command: { _, _, _ in
                XCTFail("目录缺失时不应生成终端命令")
                return TerminalHandoffCommand(cwd: "", argv: [])
            },
            launch: { _ in XCTFail("目录缺失时不应启动终端") }
        )
        XCTAssertEqual(missingStore.actionError, "这条会话的工作目录不存在，无法在终端继续。")

        // 5. 实时复核确认仍为空闲 CLI 会话 -> 使用最新目录生成命令并启动终端。
        let updatedIdle = DesktopSession(
            threadID: threadID, runtime: .agy, title: "agy", projectName: "p", cwd: "/repo-latest",
            updatedAt: nil, activity: .idle, holder: nil, source: .cli
        )
        let idleStore = SessionsStore(source: FakeSource(
            results: [.agy: .success(DesktopSessionListing(sessions: [staleIdle], hasMore: false))],
            liveResults: [threadID: .success(updatedIdle)]
        ))
        await idleStore.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.agy])
        var launched: [TerminalHandoffCommand] = []
        await idleStore.continueInTerminal(
            staleIdle,
            endpoint: "http://127.0.0.1:8787",
            command: { runtime, id, cwd in
                XCTAssertEqual(runtime, .agy)
                XCTAssertEqual(id, threadID)
                XCTAssertEqual(cwd, "/repo-latest")
                return TerminalHandoffCommand(
                    cwd: cwd,
                    argv: ["/usr/local/bin/agy", "--conversation", id],
                    unsetEnv: ["__CFBundleIdentifier", "ANTIGRAVITY_*"]
                )
            },
            launch: { launched.append($0) }
        )
        XCTAssertEqual(launched.count, 1)
        XCTAssertEqual(launched.first?.cwd, "/repo-latest")
        XCTAssertNil(idleStore.actionError)
    }

    func testAgyReadOnlyAndDirectInputDenialBlockHandoffEvenAfterList() async throws {
        let thread: [String: Any] = ["id": "handoff-test", "cwd": "/repo", "source": "cli", "status": "idle"]
        let idle = try XCTUnwrap(DesktopSessionParser.session(from: thread, runtime: .agy))
        let flags: [[String: Any]] = [["mimiRemote": ["readOnly": true]], ["canAcceptDirectInput": false]]
        for flag in flags {
            let blocked = try XCTUnwrap(DesktopSessionParser.session(from: thread.merging(flag) { _, new in new }, runtime: .agy))
            let reason = try XCTUnwrap(DesktopSessionActions.terminalUnavailableReason(for: blocked))
            XCTAssertTrue(reason.contains("只允许查看"))
            let store = SessionsStore(source: FakeSource(
                results: [.agy: .success(DesktopSessionListing(sessions: [idle], hasMore: false))],
                liveResults: [idle.threadID: .success(blocked)]
            ))
            let endpoint = "http://127.0.0.1:8787"
            await store.reload(endpoint: endpoint, runtimes: [.agy])
            await store.continueInTerminal(idle, endpoint: endpoint, command: { _, _, _ in
                XCTFail("只读会话不应生成命令")
                throw LocalGatewayError.invalidResponse
            }, launch: { _ in XCTFail("只读会话不得启动终端") })
            XCTAssertEqual(store.actionError, reason)
            XCTAssertEqual(store.sessions.first, blocked)
        }
    }

    func testAgyHandoffStopsWhenServiceOrScopeChangesDuringCommand() async {
        let session = DesktopSession(
            threadID: "handoff-test", runtime: .agy, title: "agy", projectName: "p", cwd: "/repo",
            updatedAt: nil, activity: .idle, holder: nil, source: .cli
        )
        for stopped in [false, true] {
            let store = SessionsStore(source: StatusSource(session: session, status: "idle"))
            let endpoint = "http://127.0.0.1:8787"
            await store.reload(endpoint: endpoint, runtimes: [.agy])
            await store.continueInTerminal(session, endpoint: endpoint, command: { _, id, cwd in
                if stopped {
                    await store.reload(endpoint: nil, runtimes: [.agy])
                } else {
                    await store.reconcileScope(SessionScope(host: [.claude], clients: []))
                }
                return TerminalHandoffCommand(cwd: cwd, argv: ["agy", "--conversation", id])
            }, launch: { _ in XCTFail("服务或可用代理变化后不应启动终端") })
            XCTAssertTrue(store.sessions.isEmpty)
            XCTAssertNil(store.workingSessionID)
        }
    }

    func testAgyHandoffWindowAtMacSplitWidth() async throws {
        func row(_ id: String, _ title: String, _ activity: DesktopSession.Activity, _ source: DesktopSession.Source) -> DesktopSession {
            DesktopSession(threadID: id, runtime: .agy, title: title, projectName: "Atlas", cwd: "/Demo/Atlas",
                           updatedAt: nil, activity: activity, holder: nil, source: source)
        }
        let rows = [
            row("cli", "整理项目文档", .idle, .cli),
            row("running", "检查构建进度", .running, .cli),
            row("desktop", "复核桌面版改动", .idle, .other),
        ]
        let store = SessionsStore(source: FakeSource(results: [.agy: .success(
            DesktopSessionListing(sessions: rows, hasMore: false)
        )]))
        await store.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.agy])
        let host = HostStore.preview(.ready)
        let view = NSHostingView(rootView: SessionsWindowView(host: host, store: store).frame(width: 824, height: 484))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 824, height: 484),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        for session in rows {
            store.select(session.id)
            await Task.yield()
            view.layoutSubtreeIfNeeded()
            XCTAssertEqual(store.selectedSession, session)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let screenshot = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                           uniformTypeIdentifier: "public.png")
            screenshot.name = "AgyHandoff-\(session.threadID)"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
    }

    // 通过真实网关响应解析验证交接，缺失或陌生状态不得启动终端。
    private struct StatusSource: DesktopSessionSource {
        let session: DesktopSession
        let status: String?

        func prepareList(port: Int) async throws -> DesktopSessionReader {
            { _, _ in DesktopSessionListing(sessions: [session], hasMore: false) }
        }

        func readSession(runtime: SessionRuntime, threadID: String, cwd: String, port: Int) async throws -> DesktopSession {
            try await LocalGatewayClient.readLiveSession(runtime: runtime, threadID: threadID, cwd: cwd) { method, _ in
                var thread: [String: Any] = ["id": threadID, "cwd": cwd, "source": "cli"]
                if method == "thread/list" { return ["data": [thread]] }
                if let status { thread["status"] = ["type": status] }
                return ["thread": thread]
            }
        }
    }

    func testContinueInTerminalRequiresKnownLiveStatus() async {
        let session = DesktopSession(
            threadID: "handoff-test", runtime: .agy, title: "agy", projectName: "p", cwd: "/repo",
            updatedAt: nil, activity: .idle, holder: nil, source: .cli
        )
        for status in [nil, "mystery", "notLoaded"] {
            let store = SessionsStore(source: StatusSource(session: session, status: status))
            let endpoint = "http://127.0.0.1:8787"
            await store.reload(endpoint: endpoint, runtimes: [.agy])
            var launched = false
            await store.continueInTerminal(session, endpoint: endpoint, command: { _, id, cwd in
                XCTAssertEqual(status, "notLoaded")
                return TerminalHandoffCommand(cwd: cwd, argv: ["agy", "--conversation", id])
            }, launch: { _ in launched = true })
            XCTAssertEqual(launched, status == "notLoaded")
            XCTAssertEqual(store.actionError, status == "notLoaded" ? nil : "无法确认这条 Antigravity 会话的最新状态，已取消打开。请刷新后重试。")
            XCTAssertNil(store.workingSessionID)
        }
    }

    func testContinueInTerminalRejectsLiveAgySourceChangeThreadMismatchAndDefaultReader() async {
        let threadID = "11111111-2222-4333-8444-555555555555"
        let staleIdle = DesktopSession(
            threadID: threadID, runtime: .agy, title: "agy", projectName: "p", cwd: "/repo",
            updatedAt: nil, activity: .idle, holder: nil, source: .cli
        )

        // 列表快照是 CLI 空闲，但实时复核发现已变成桌面版来源 -> 拒绝并同步来源，不启动终端。
        let desktopLive = DesktopSession(
            threadID: threadID, runtime: .agy, title: "agy", projectName: "p", cwd: "/repo",
            updatedAt: nil, activity: .idle, holder: nil, source: .other
        )
        let desktopStore = SessionsStore(source: FakeSource(
            results: [.agy: .success(DesktopSessionListing(sessions: [staleIdle], hasMore: false))],
            liveResults: [threadID: .success(desktopLive)]
        ))
        await desktopStore.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.agy])
        await desktopStore.continueInTerminal(
            staleIdle,
            endpoint: "http://127.0.0.1:8787",
            command: { _, _, _ in
                XCTFail("桌面版来源不应生成终端命令")
                return TerminalHandoffCommand(cwd: "", argv: [])
            },
            launch: { _ in XCTFail("桌面版来源不应启动终端") }
        )
        XCTAssertEqual(desktopStore.actionError, "这条会话来自 Antigravity 桌面版，暂不支持在终端继续。")
        XCTAssertEqual(desktopStore.sessions.first?.source, .other)
        XCTAssertNil(desktopStore.workingSessionID)

        // 实时复核返回了另一条会话 -> 不能把别条会话的状态用于本次交接。
        let mismatchLive = DesktopSession(
            threadID: "22222222-3333-4444-8555-666666666666", runtime: .agy, title: "other", projectName: "p",
            cwd: "/repo", updatedAt: nil, activity: .idle, holder: nil, source: .cli
        )
        let mismatchStore = SessionsStore(source: FakeSource(
            results: [.agy: .success(DesktopSessionListing(sessions: [staleIdle], hasMore: false))],
            liveResults: [threadID: .success(mismatchLive)]
        ))
        await mismatchStore.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.agy])
        await mismatchStore.continueInTerminal(
            staleIdle,
            endpoint: "http://127.0.0.1:8787",
            command: { _, _, _ in
                XCTFail("会话 ID 不匹配时不应生成终端命令")
                return TerminalHandoffCommand(cwd: "", argv: [])
            },
            launch: { _ in XCTFail("会话 ID 不匹配时不应启动终端") }
        )
        XCTAssertEqual(mismatchStore.actionError, "无法确认这条 Antigravity 会话的最新状态，已取消打开。请刷新后重试。")
        XCTAssertEqual(mismatchStore.sessions.first?.threadID, threadID)
        XCTAssertNil(mismatchStore.workingSessionID)

        // 来源未实现实时读取时，协议默认实现必须拒绝，不能跳过复核直接启动终端。
        let defaultStore = SessionsStore(source: ListOnlySource())
        await defaultStore.continueInTerminal(
            staleIdle,
            endpoint: "http://127.0.0.1:8787",
            command: { _, _, _ in
                XCTFail("未实现实时读取的来源不应生成终端命令")
                return TerminalHandoffCommand(cwd: "", argv: [])
            },
            launch: { _ in XCTFail("未实现实时读取的来源不应启动终端") }
        )
        XCTAssertTrue(defaultStore.actionError?.contains("无法确认") == true)
        XCTAssertNil(defaultStore.workingSessionID)

        do {
            _ = try await ListOnlySource().readSession(runtime: .agy, threadID: threadID, cwd: "/repo", port: 8787)
            XCTFail("默认 readSession 必须 fail-closed")
        } catch let error as LocalGatewayError {
            guard case .runtimeUnavailable = error else { return XCTFail("预期 runtimeUnavailable，实际 \(error)") }
        } catch {
            XCTFail("预期 LocalGatewayError，实际 \(error)")
        }
    }

    func testContinueInTerminalHidesInvalidCommandResponseDetailsAndAllowsRetry() async {
        let store = SessionsStore(source: FakeSource(results: [:]))
        let session = DesktopSession(
            threadID: "c1", runtime: .codex, title: "c1", projectName: "p", cwd: "/repo",
            updatedAt: nil, activity: .idle, holder: nil
        )
        var commandAttempts = 0

        await store.continueInTerminal(session, command: { _, _, _ in
            commandAttempts += 1
            throw AgentClientError.invalidResponse("keyNotFound argv at response.payload")
        }, launch: { _ in XCTFail("异常回执不应启动终端") })

        XCTAssertEqual(store.actionError, "电脑返回的继续会话信息无法识别。请重新启动 Mimi Remote Mac 后再试。")
        XCTAssertFalse(store.actionError?.contains("keyNotFound") == true)
        XCTAssertNil(store.workingSessionID)

        await store.continueInTerminal(session, command: { _, id, cwd in
            commandAttempts += 1
            return TerminalHandoffCommand(cwd: cwd, argv: ["codex", "resume", id])
        }, launch: { _ in throw TerminalLaunchError.commandRejected("Herdr") })
        XCTAssertEqual(commandAttempts, 2, "失败后应能再次生成交接命令")
        XCTAssertEqual(store.actionError, "Herdr 没有接受继续会话的命令。请重试。")
        XCTAssertNil(store.workingSessionID)
    }

    func testMissingServiceOrRuntimesExplainsWhy() async {
        let store = SessionsStore(source: FakeSource(results: [:]))
        await store.reload(endpoint: nil, runtimes: [.codex])
        guard case .failed(let noService) = store.phase else { return XCTFail("服务没运行应提示") }
        XCTAssertTrue(noService.contains("服务没有运行"))
        await store.reload(endpoint: "http://127.0.0.1:8787", runtimes: [])
        guard case .failed(let noRuntime) = store.phase else { return XCTFail("助手全关应提示") }
        XCTAssertTrue(noRuntime.contains("都已关闭"))
    }

    func testEmptyStateDistinguishesDisabledFailedNoSessionsAndSearchMismatch() async {
        // 1. Claude 未启用（仅请求了 Codex）：切换到 Claude 不应误报「没有匹配的会话」。
        let disabledStore = SessionsStore(source: FakeSource(results: [
            .codex: .success(listing(.codex, ids: ["c1"])),
        ]))
        await disabledStore.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.codex])
        XCTAssertNil(disabledStore.emptyState)
        disabledStore.filter = .claude
        XCTAssertEqual(disabledStore.emptyState, .runtimeDisabled(.claude))
        disabledStore.query = "keyword"
        XCTAssertEqual(disabledStore.emptyState, .runtimeDisabled(.claude))

        // 2. Claude 已启用但尚无会话（Codex 有会话且有更多页）：未搜索时切换到 Claude 应提示「还没有 Claude 会话」且不借用 Codex 的 hasMore。
        let emptyClaudeStore = SessionsStore(source: FakeSource(results: [
            .codex: .success(listing(.codex, ids: ["c1"], hasMore: true)),
            .claude: .success(listing(.claude, ids: [], hasMore: false)),
        ]))
        await emptyClaudeStore.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.codex, .claude])
        emptyClaudeStore.filter = .claude
        XCTAssertEqual(emptyClaudeStore.emptyState, .noSessions(.claude, hasMore: false))
        emptyClaudeStore.query = "login"
        XCTAssertEqual(emptyClaudeStore.emptyState, .noMatches(hasMore: false))
        emptyClaudeStore.choose(.all)
        XCTAssertEqual(emptyClaudeStore.emptyState, .noMatches(hasMore: true))

        // 3. Claude 读取失败（Codex 正常）：切换到 Claude 时由空状态直接展示失败原因，顶部提示条不重复展示。
        let failedClaudeStore = SessionsStore(source: FakeSource(results: [
            .codex: .success(listing(.codex, ids: ["c1"])),
            .claude: .failure(.runtimeUnavailable("Claude Code runtime 未启用")),
        ]))
        await failedClaudeStore.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.codex, .claude])
        XCTAssertEqual(failedClaudeStore.visibleNotices, ["暂时读不到 Claude 会话：Claude Code runtime 未启用"])
        let scope = SessionScope(host: [.codex, .claude], clients: [])
        XCTAssertTrue(failedClaudeStore.hasOverviewNotice(for: scope))
        failedClaudeStore.choose(.codex)
        XCTAssertFalse(failedClaudeStore.hasOverviewNotice(for: scope))
        XCTAssertEqual(failedClaudeStore.visibleNotices, [])
        failedClaudeStore.choose(.claude)
        XCTAssertTrue(failedClaudeStore.hasOverviewNotice(for: scope))
        XCTAssertEqual(failedClaudeStore.emptyState, .runtimeFailed(.claude, "Claude Code runtime 未启用"))
        XCTAssertEqual(failedClaudeStore.visibleNotices, [])
    }

    func testRuntimeDisabledPresentationUsesClaudeLoginErrorOrDefaultMessage() {
        let store = HostStore.preview(.ready)
        store.claudeError = "已检测到 Claude Code，但尚未登录。请先在 Claude Code 中完成登录。"
        let signedOut = RuntimeDisabledPresentation.resolve(for: .claude, host: store)
        XCTAssertEqual(signedOut.title, "Claude 尚未启用")
        XCTAssertEqual(signedOut.description, "已检测到 Claude Code，但尚未登录。请先在 Claude Code 中完成登录。")
        XCTAssertEqual(signedOut.primaryButtonTitle, "重新检测并启用")
        XCTAssertTrue(signedOut.showsClaudeLoginActions)

        store.claudeError = nil
        let manualOff = RuntimeDisabledPresentation.resolve(for: .claude, host: store)
        XCTAssertEqual(manualOff.title, "Claude 尚未启用")
        XCTAssertEqual(manualOff.primaryButtonTitle, "启用 Claude")
        XCTAssertFalse(manualOff.showsClaudeLoginActions)
    }
}

final class DesktopSessionActionsTests: XCTestCase {
    private func session(
        _ runtime: SessionRuntime,
        activity: DesktopSession.Activity = .idle,
        holder: DesktopSession.Holder? = nil,
        cwd: String = "/repo",
        cwdMissing: Bool = false,
        source: DesktopSession.Source = .unknown
    ) -> DesktopSession {
        DesktopSession(threadID: UUID().uuidString, runtime: runtime, title: "t", projectName: "p", cwd: cwd,
                       cwdMissing: cwdMissing, updatedAt: nil, activity: activity, holder: holder, source: source)
    }

    func testClaudeDesktopAppIsRecognisedByPrefix() {
        XCTAssertEqual(DesktopSessionParser.holder(from: ["claudeOwner": ["entrypoint": "claude-desktop-3p"]], runtime: .claude), .claudeDesktop)
    }

    func testSourceParserDistinguishesCLIAndAgyDesktopOther() {
        XCTAssertEqual(DesktopSessionParser.source(from: ["source": "cli"]), .cli)
        XCTAssertEqual(DesktopSessionParser.source(from: ["source": " CLI "]), .cli)
        XCTAssertEqual(DesktopSessionParser.source(from: ["source": ["custom": "other"]]), .other)
        XCTAssertEqual(DesktopSessionParser.source(from: ["source": ["custom": "OTHER"]]), .other)
        XCTAssertEqual(DesktopSessionParser.source(from: ["source": ["custom": "vscode"]]), .unknown)
        XCTAssertEqual(DesktopSessionParser.source(from: ["source": "vscode"]), .unknown)
        XCTAssertEqual(DesktopSessionParser.source(from: [:]), .unknown)
    }

    func testTerminalRules() {
        XCTAssertNil(DesktopSessionActions.terminalUnavailableReason(for: session(.codex)))
        XCTAssertNil(DesktopSessionActions.terminalUnavailableReason(for: session(.codex, activity: .running)), "Codex 终端与 Mimi 可同时使用")
        XCTAssertNotNil(DesktopSessionActions.terminalUnavailableReason(for: session(.codex, holder: .otherCodexProcess)))
        XCTAssertNil(DesktopSessionActions.terminalUnavailableReason(for: session(.claude)))
        XCTAssertNil(DesktopSessionActions.terminalUnavailableReason(for: session(.claude, activity: .running)))
        XCTAssertNotNil(DesktopSessionActions.terminalUnavailableReason(for: session(.claude, holder: .claudeDesktop)))
        XCTAssertNotNil(DesktopSessionActions.terminalUnavailableReason(for: session(.claude, holder: .claudeTerminal)))
        XCTAssertNotNil(DesktopSessionActions.terminalUnavailableReason(for: session(.codex, cwd: "")))

        // Antigravity CLI 来源允许空闲或出错态在终端继续；运行中、外部占用、缺失目录和桌面版来源必须拒绝并说明原因。
        XCTAssertNil(DesktopSessionActions.terminalUnavailableReason(for: session(.agy, source: .cli)))
        XCTAssertNil(DesktopSessionActions.terminalUnavailableReason(for: session(.agy, activity: .failed, source: .cli)))
        XCTAssertEqual(
            DesktopSessionActions.terminalUnavailableReason(for: session(.agy, activity: .running, source: .cli)),
            "这一轮结束后才能在终端继续。"
        )
        XCTAssertEqual(
            DesktopSessionActions.terminalUnavailableReason(for: session(.agy, activity: .waitingForApproval, source: .cli)),
            "这一轮结束后才能在终端继续。"
        )
        XCTAssertEqual(
            DesktopSessionActions.terminalUnavailableReason(for: session(.agy, activity: .waitingForInput, source: .cli)),
            "这一轮结束后才能在终端继续。"
        )
        XCTAssertEqual(
            DesktopSessionActions.terminalUnavailableReason(for: session(.agy, holder: .agyDesktop, source: .cli)),
            "Antigravity 桌面版正在使用这条会话。"
        )
        XCTAssertEqual(
            DesktopSessionActions.terminalUnavailableReason(for: session(.agy, cwd: "", cwdMissing: true, source: .cli)),
            "这条会话的工作目录不存在，无法在终端继续。"
        )
        XCTAssertEqual(
            DesktopSessionActions.terminalUnavailableReason(for: session(.agy, cwd: "", source: .cli)),
            "读不到这条会话的工作目录。"
        )
        XCTAssertEqual(
            DesktopSessionActions.terminalUnavailableReason(for: session(.agy, activity: .running, cwd: "", cwdMissing: true, source: .other)),
            "这条会话来自 Antigravity 桌面版，暂不支持在终端继续。"
        )
        XCTAssertEqual(
            DesktopSessionActions.terminalUnavailableReason(for: session(.agy, source: .unknown)),
            "无法确认这条 Antigravity 会话的来源，暂不支持在终端继续。"
        )
        XCTAssertTrue(
            DesktopSessionActions.unsupportedHandoffDescription(for: session(.agy, source: .other)).contains("Antigravity 桌面版")
        )
        XCTAssertTrue(
            DesktopSessionActions.unsupportedHandoffDescription(for: session(.deepseek)).contains("DeepSeek")
        )
    }

    func testTerminalScriptQuotesEveryArgument() {
        let script = TerminalLauncher.script(for: TerminalHandoffCommand(
            cwd: "/Users/me/it's here",
            argv: ["/opt/codex", "resume", "abc-123", "--remote", "unix:///Users/me/.codex/s.sock"]
        ))
        XCTAssertTrue(script.hasPrefix("#!/bin/zsh -l\n"))
        XCTAssertTrue(script.contains(#"cd -- '/Users/me/it'\''s here' || exit 1"#))
        XCTAssertTrue(script.contains(#"exec '/opt/codex' 'resume' 'abc-123' '--remote' 'unix:///Users/me/.codex/s.sock'"#))
        XCTAssertTrue(script.contains(#"rm -f -- "$0""#), "脚本只用一次")
        XCTAssertEqual(TerminalLauncher.shellQuoted("$(id)"), "'$(id)'")
    }

    func testTerminalScriptExportsSessionLocationSafely() {
        var command = TerminalHandoffCommand(cwd: "/repo", argv: ["/bin/claude", "--resume", "abc-123"])
        command.env = ["CLAUDE_CONFIG_DIR": "/srv/it's config", "bad-key; rm": "x"]
        let script = TerminalLauncher.script(for: command)
        XCTAssertTrue(script.contains(#"export CLAUDE_CONFIG_DIR='/srv/it'\''s config'"#), script)
        XCTAssertFalse(script.contains("bad-key"), "变量名不合规的直接丢掉")
        let exportLine = script.range(of: "export CLAUDE_CONFIG_DIR")!.lowerBound
        XCTAssertLessThan(exportLine, script.range(of: "exec ")!.lowerBound, "要在启动命令之前生效")
    }

    func testTerminalScriptUnsetsHostEnvironmentSafely() throws {
        let json = #"""
        {"cwd":"/repo","argv":["/opt/agy","--conversation","11111111-2222-4333-8444-555555555555"],"unsetEnv":["__CFBundleIdentifier","ANTIGRAVITY_*","BAD; rm -rf /","$(id)*"]}
        """#
        let command = try JSONDecoder().decode(TerminalHandoffCommand.self, from: Data(json.utf8))
        let script = TerminalLauncher.script(for: command)
        XCTAssertTrue(script.contains("unset __CFBundleIdentifier 2>/dev/null || true"), script)
        XCTAssertTrue(script.contains(#"for _mimi_env in ${(k)parameters[(I)ANTIGRAVITY_*]}; do unset "$_mimi_env" 2>/dev/null || true; done"#), script)
        XCTAssertFalse(script.contains("rm -rf"), "不合法的 unset 模式必须丢弃")
        XCTAssertFalse(script.contains("$(id)"), "不合法的 unset 模式必须丢弃")
        let unsetPos = try XCTUnwrap(script.range(of: "unset __CFBundleIdentifier")?.lowerBound)
        let execPos = try XCTUnwrap(script.range(of: "exec ")?.lowerBound)
        XCTAssertLessThan(unsetPos, execPos)

        // 旧版 agentd 不返回 unsetEnv 时仍可正常解码。
        let legacyJSON = #"{"cwd":"/repo","argv":["/opt/claude","--resume","abc-123"]}"#
        let legacy = try JSONDecoder().decode(TerminalHandoffCommand.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.unsetEnv)
    }

    func testEmbeddedAgentdHandoffPreservesAccountAndUnsetsHostEnvInZsh() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "mimi-handoff-script-\(UUID().uuidString)", directoryHint: .isDirectory)
        let project = root.appending(path: "project's folder", directoryHint: .isDirectory)
        let account = root.appending(path: "account's home", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: account, withIntermediateDirectories: true)

        let output = root.appending(path: "output.txt")
        let stub = root.appending(path: "agy")
        try """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
            [ "$HOME" = "$EXPECTED_HOME" ] || exit 2
            echo "agy 1.6.4"
            exit 0
        fi
        printf '%s\\n' "${__CFBundleIdentifier-unset}" "${ANTIGRAVITY_APP_DATA_DIR-unset}" "${ANTIGRAVITY_CSRF_TOKEN-unset}" "${_mimi_env-unset}" "$HOME" "$PWD" "$@" > \(TerminalLauncher.shellQuoted(output.path))
        """.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)

        let config = root.appending(path: "config.json")
        let options = [
            "HOME": "~/account's home", "EXPECTED_HOME": account.path, "AGY_ADAPTER_AGY_BIN": stub.path,
            "AGY_ADAPTER_GEMINI_DIR": ".isolated", "AGY_ADAPTER_APP_DATA_DIR": "test-cli",
        ]
        try JSONEncoder().encode(["agy": ["env": options]]).write(to: config)
        let environment = [
            "HOME": root.path, "XDG_CONFIG_HOME": root.path, "AGENTD_CONFIG": config.path,
            "PATH": "/usr/bin:/bin", "__CFBundleIdentifier": "com.google.antigravity",
            "ANTIGRAVITY_APP_DATA_DIR": "polluted", "ANTIGRAVITY_CSRF_TOKEN": "fixture",
        ]
        let threadID = "11111111-2222-4333-8444-555555555555"
        let result = try await ProcessExecutor.shared.run(
            executable: XCTUnwrap(Bundle.main.url(forResource: "agentd", withExtension: nil)),
            arguments: AgentCommandClient.handoffCommandArguments(runtime: .agy, threadID: threadID, cwd: project.path),
            environment: environment
        )
        XCTAssertEqual(result.status, 0)
        let command = try JSONDecoder().decode(TerminalHandoffCommand.self, from: result.stdout)
        XCTAssertEqual(command.env, ["HOME": account.path])
        let script = root.appending(path: "run.command")
        try TerminalLauncher.script(for: command).write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let launched = try await ProcessExecutor.shared.run(
            executable: script, arguments: [], environment: environment
        )
        XCTAssertEqual(launched.status, 0)
        let observed = try String(contentsOf: output, encoding: .utf8)
            .components(separatedBy: "\n")
        XCTAssertEqual(observed, [
            "unset", "unset", "unset", "unset", account.path, project.path,
            "--gemini_dir", ".isolated", "--app_data_dir", "test-cli", "--conversation", threadID, "",
        ])
        XCTAssertFalse(FileManager.default.fileExists(atPath: script.path), "脚本执行后应自删")
    }

    func testHandoffArgumentsAndFriendlyErrors() {
        XCTAssertEqual(
            AgentCommandClient.handoffCommandArguments(runtime: .claude, threadID: "abc", cwd: "/repo"),
            ["handoff-command", "--runtime", "claude", "--thread", "abc", "--cwd", "/repo"]
        )
        XCTAssertEqual(
            AgentCommandClient.handoffCommandArguments(runtime: .agy, threadID: "11111111-2222-4333-8444-555555555555", cwd: "/repo"),
            ["handoff-command", "--runtime", "agy", "--thread", "11111111-2222-4333-8444-555555555555", "--cwd", "/repo"]
        )
        XCTAssertEqual(
            LocalGatewayError.requestRejected(code: -32602, reason: "turn_active", message: "x").errorDescription,
            "这一轮还在运行，结束后再打开。"
        )
        XCTAssertTrue(LocalGatewayError.requestRejected(code: -32080, reason: nil, message: "app-server method 不允许").errorDescription?.contains("重新启动") == true)
        XCTAssertEqual(LocalGatewayError.requestRejected(code: 1, reason: "other", message: "原文").errorDescription, "原文")
    }

    func testTerminalLaunchFailureCopyDoesNotExposeSystemOrTerminalOutput() {
        XCTAssertEqual(
            TerminalLauncher.userFacingError(
                NSError(domain: NSCocoaErrorDomain, code: 4, userInfo: [NSLocalizedDescriptionKey: "private path"]),
                appTitle: "终端"
            ).localizedDescription,
            "没能在终端里打开。请确认终端可以正常启动后重试。"
        )
        XCTAssertEqual(
            TerminalLauncher.userFacingError(TerminalLaunchError.commandRejected("Herdr"), appTitle: "Herdr")
                .localizedDescription,
            "Herdr 没有接受继续会话的命令。请重试。"
        )
        XCTAssertEqual(
            TerminalLauncher.userFacingError(TerminalLaunchError.appNotReady("Herdr"), appTitle: "Herdr")
                .localizedDescription,
            "Herdr 的窗口没有就绪。请打开 Herdr 后重试。"
        )
        XCTAssertEqual(
            TerminalLaunchError.scriptPreparationFailed.localizedDescription,
            "没能准备继续会话的终端命令。请重试。"
        )
        XCTAssertFalse(TerminalLaunchError.appUnavailable("终端").localizedDescription.contains("private path"))
    }
}

final class SessionRuntimeSelectionTests: XCTestCase {
    func testMissingModuleStatusReadsBothRuntimes() throws {
        XCTAssertEqual(SessionRuntime.enabled(in: nil), [.codex, .claude])
        let onlyCodex = try JSONDecoder().decode(AgentModuleStatus.self, from: Data(#"""
        {"codex_enabled":true,"claude_enabled":false,"tailscale_enabled":false,"lan_enabled":true,"tailscale_available":false,"lan_available":true}
        """#.utf8))
        XCTAssertEqual(SessionRuntime.enabled(in: onlyCodex), [.codex])
    }
}

@MainActor
final class SessionsStoreOutcomeTests: XCTestCase {
    private struct SlowClaudeSource: DesktopSessionSource {
        func prepareList(port: Int) async throws -> DesktopSessionReader {
            { runtime, _ in
                // 后到的一路也必须进入结果（#991：Release 构建里 Claude 后返回时被丢掉）。
                if runtime == .claude { try await Task.sleep(for: .milliseconds(80)) }
                return DesktopSessionListing(sessions: [DesktopSession(
                    threadID: runtime.rawValue, runtime: runtime, title: runtime.rawValue, projectName: "p", cwd: "/p",
                    updatedAt: Date(), activity: .idle, holder: nil
                )], hasMore: false)
            }
        }
    }

    func testLaterRuntimeIsNotDropped() async {
        let store = SessionsStore(source: SlowClaudeSource())
        for _ in 0..<5 {
            await store.reload(endpoint: "http://127.0.0.1:8787", runtimes: [.codex, .claude])
            XCTAssertEqual(Set(store.sessions.map(\.runtime)), [.codex, .claude])
            XCTAssertTrue(store.notices.isEmpty)
        }
    }
}
