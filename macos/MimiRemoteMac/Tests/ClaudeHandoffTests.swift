import AppKit
import XCTest
@testable import MimiRemoteMac

@MainActor
final class ClaudeHandoffTests: XCTestCase {
    private struct Source: DesktopSessionSource {
        let session: DesktopSession
        func prepareList(port: Int) async throws -> DesktopSessionReader {
            { _, _ in DesktopSessionListing(sessions: [session], hasMore: false) }
        }
    }

    @MainActor
    private final class Fixture {
        let endpoint = "http://127.0.0.1:8787"
        let id = UUID().uuidString.lowercased()
        let revision = UUID().uuidString
        let lease = UUID().uuidString
        let turn = UUID().uuidString
        let cwd = FileManager.default.temporaryDirectory.path
        var active = false
        var owner: String?
        var provider = "officialCandidate"
        var hasProtocol = true
        var visible = true
        var pending = false
        var prepared = false
        var launched: String?
        var takeover: String? = "claude-desktop"
        var choice = ClaudeHandoffConfirmation.LoginChoice.attemptImport
        var confirm = true
        var fallback = false
        var app: ClaudeDesktopAvailability = .available
        var rejection: String?
        var stale = false
        var commands = 0
        var dialogs = [String]()
        var requests = [String]()
        var prepareParams = [String: Any]()
        var closeCount = 0
        var store: SessionsStore!
        var afterPrepare: (() async -> Void)?
        var statuses = [String]()

        func readResponse() -> [String: Any] {
            let running = active && !prepared
            var thread: [String: Any] = [
                "id": id, "cwd": cwd, "status": ["type": running ? "active" : "idle"],
                "canAcceptDirectInput": owner == nil, "claudeProvider": provider, "claudeDesktopHistoryVisible": true,
                "path": FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent(visible ? ".claude/projects/test" : "unshared").appendingPathComponent(id + ".jsonl").path,
            ]
            if let owner { thread["claudeOwner"] = ["entrypoint": owner] }
            if hasProtocol {
                let fields: [String: Any] = [
                    "revision": stale && prepared ? UUID().uuidString : revision,
                    "interruptibleTurnId": running ? turn as Any : NSNull(), "reserved": prepared,
                    "queryState": prepared ? "closed" : "running", "pendingInput": pending,
                    "continuing": running, "backgroundTaskCount": 0, "writesLost": false,
                ]
                thread["claudeHandoff"] = fields
            }
            return ["thread": thread]
        }

        func rpc(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
            requests.append(method)
            XCTAssertEqual(params["threadId"] as? String, id)
            switch method {
            case "thread/read":
                XCTAssertEqual(params["includeTurns"] as? Bool, false)
                if launched != nil {
                    if let text = store.handoffStatus { statuses.append(text) }
                    owner = takeover
                }
                return readResponse()
            case "thread/handoff/prepare":
                prepareParams = params
                XCTAssertNil(params["cwd"])
                XCTAssertEqual(params["revision"] as? String, revision)
                XCTAssertEqual(params["turnId"] as? String, active ? turn : nil)
                if let rejection {
                    throw LocalGatewayError.requestRejected(code: -32602, reason: rejection, message: "internal")
                }
                prepared = true
                await afterPrepare?()
                return ["released": true, "handoffId": lease, "holdMs": 20_000]
            case "thread/handoff/finish":
                XCTAssertEqual(params["handoffId"] as? String, lease)
                return ["finished": true]
            default:
                XCTFail("意外调用")
                throw LocalGatewayError.invalidResponse
            }
        }

        func run(_ target: SessionOpenTarget, invalidCommand: Bool = false) async -> SessionOpenTarget? {
            var flow = ClaudeHandoffCoordinator()
            flow.connect = { [unowned self] _, _ in
                ClaudeHandoffGateway(call: self.rpc, close: { self.closeCount += 1 })
            }
            flow.availability = { [unowned self] in app }
            flow.terminalInstalled = { _ in true }
            flow.login = { [unowned self] _ in dialogs.append("login"); return choice }
            flow.fallback = { [unowned self] _ in dialogs.append("fallback"); return fallback }
            flow.confirm = { [unowned self] _, _ in dialogs.append("confirm"); return confirm }
            flow.checkLogin = { [unowned self] in dialogs.append("check") }
            flow.desktop = { [unowned self] _ in launched = "desktop" }
            flow.terminal = { [unowned self] _, _, _ in launched = "terminal" }
            flow.observationTimeout = .milliseconds(100)
            flow.pollingInterval = .milliseconds(5)
            let session = DesktopSession(threadID: id, runtime: .claude, title: "合成交接",
                                         projectName: "示例", cwd: cwd, updatedAt: nil, activity: .idle, holder: nil)
            store = SessionsStore(source: Source(session: session), claudeCoordinator: flow)
            await store.reload(endpoint: endpoint, runtimes: [.claude])
            return await store.openClaude(session, target: target, endpoint: endpoint) { [unowned self] _, id, cwd in
                await self.recordCommand()
                return TerminalHandoffCommand(cwd: cwd, argv: ["/bin/fixture", "--resume", invalidCommand ? "wrong" : id])
            }
        }

        func recordCommand() { commands += 1 }
    }

    func testBothTargetsConfirmTheLiveTurnAndWaitForActualOwner() async {
        for target in [SessionOpenTarget.claudeDesktop, .terminal(.ghostty)] {
            let f = Fixture()
            f.active = true
            f.takeover = target.isDesktopApp ? "claude-desktop" : "cli"
            let result = await f.run(target)
            XCTAssertEqual(result, target)
            XCTAssertEqual(f.dialogs, target.isDesktopApp ? ["login", "confirm"] : ["confirm"])
            XCTAssertEqual(f.requests, ["thread/read", "thread/handoff/prepare", "thread/read", "thread/read", "thread/handoff/finish"])
            XCTAssertEqual(f.prepareParams["target"] as? String, f.launched)
            XCTAssertEqual(f.commands, target.isDesktopApp ? 0 : 1)
            XCTAssertTrue(f.statuses.first?.contains("已发送") == true)
            XCTAssertTrue(f.store.handoffStatus?.contains("已观察到") == true)
            XCTAssertEqual(f.closeCount, 1)
            XCTAssertNil(f.store.actionError)
            XCTAssertNil(f.store.workingSessionID)
        }
    }

    func testLoginCheckCancelOrDeclinedInterruptNeverPrepares() async {
        for choice in [ClaudeHandoffConfirmation.LoginChoice.cancel, .checkLogin, .attemptImport] {
            let f = Fixture()
            f.active = true
            f.choice = choice
            f.confirm = false
            let result = await f.run(.claudeDesktop)
            XCTAssertNil(result)
            XCTAssertEqual(f.requests, ["thread/read"])
            XCTAssertEqual(f.dialogs, choice == .cancel ? ["login"] : choice == .checkLogin ? ["login", "check"] : ["login", "confirm"])
            XCTAssertNil(f.launched)
            XCTAssertNil(f.store.actionError)
        }
    }

    func testExplicitTerminalFallbackRetainsTheSameSessionAndSkipsIdleInterrupt() async {
        for provider in ["customEndpoint", "thirdPartyProvider", "unknown"] {
            let f = Fixture()
            f.provider = provider
            f.fallback = true
            f.choice = .terminal
            f.takeover = "cli"
            let result = await f.run(.claudeDesktop)
            XCTAssertEqual(result, .terminal(.terminal))
            XCTAssertEqual(f.launched, "terminal")
            XCTAssertEqual(f.dialogs, provider == "unknown" ? ["login"] : ["fallback"])
            XCTAssertNil(f.prepareParams["turnId"])
        }
    }

    func testUnsharedHomeAndUnavailableAppRequireExplicitFallback() async {
        for app in [ClaudeDesktopAvailability.available, .notInstalled, .disabledByPolicy, .invalidHandler, .unsupportedVersion] {
            let f = Fixture()
            f.app = app
            f.visible = app != .available
            let result = await f.run(.claudeDesktop)
            XCTAssertNil(result)
            XCTAssertEqual(f.dialogs, ["fallback"])
            XCTAssertFalse(f.prepared)
        }
    }

    func testExternalOwnerOldServiceAndQueuedInputDoNotPromptOrInterrupt() async {
        for reason in ["owner", "old", "queued"] {
            let f = Fixture()
            f.active = true
            f.owner = reason == "owner" ? "cli" : nil
            f.pending = reason == "queued"
            f.hasProtocol = reason != "old"
            let result = await f.run(.claudeDesktop)
            XCTAssertNil(result)
            XCTAssertTrue(f.dialogs.isEmpty)
            XCTAssertFalse(f.prepared)
            XCTAssertNotNil(f.store.actionError)
            if reason == "old" { XCTAssertTrue(f.store.actionError?.contains("更新") == true) }
        }
    }

    func testStaleReleaseOrRefreshNeverLaunchesAndFinishesReservation() async {
        for reload in [false, true] {
            let f = Fixture()
            f.stale = !reload
            if reload {
                f.afterPrepare = { [unowned f] in await f.store.reload(endpoint: f.endpoint, runtimes: [.claude]) }
            }
            let result = await f.run(.claudeDesktop)
            XCTAssertNil(result)
            XCTAssertNil(f.launched)
            XCTAssertEqual(f.requests.last, "thread/handoff/finish")
            XCTAssertNil(f.store.handoffStatus)
        }
    }

    func testFailureBeforeAndAfterConfirmationDoesNotLaunch() async {
        let invalid = Fixture()
        invalid.active = true
        let result = await invalid.run(.terminal(.terminal), invalidCommand: true)
        XCTAssertNil(result)
        XCTAssertFalse(invalid.prepared)
        XCTAssertTrue(invalid.dialogs.isEmpty)
        for reason in ["handoff_unsupported", "background_tasks", "holder_unknown", "owned_elsewhere", "handoff_changed"] {
            let f = Fixture()
            f.rejection = reason
            let opened = await f.run(.claudeDesktop)
            XCTAssertNil(opened)
            XCTAssertNil(f.launched)
            XCTAssertNotNil(f.store.actionError)
            XCTAssertFalse(f.store.actionError?.contains("internal") == true)
            if reason == "background_tasks" { XCTAssertTrue(f.store.actionError?.contains("后台任务") == true) }
        }
    }

    func testDispatchWithoutMatchingHolderCannotUpdatePreference() async {
        for owner in [nil, "cli"] as [String?] {
            let f = Fixture()
            f.takeover = owner
            let result = await f.run(.claudeDesktop)
            XCTAssertNil(result)
            XCTAssertEqual(f.launched, "desktop")
            XCTAssertTrue(f.store.handoffStatus?.contains("未确认") == true)
            if owner == nil { XCTAssertTrue(f.store.handoffStatus?.contains("登录") == true) }
            XCTAssertEqual(f.requests.last, "thread/handoff/finish")
        }
    }
}
