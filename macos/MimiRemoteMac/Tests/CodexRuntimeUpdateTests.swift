import Foundation
import XCTest
@testable import MimiRemoteMac

@MainActor
final class CodexRuntimeUpdateTests: XCTestCase {
    private nonisolated static let pending = CodexRuntimeVersions(
        installedVersion: "0.161.0", runningVersion: "0.155.1", updateAvailable: true
    )
    private nonisolated static let current = CodexRuntimeVersions(
        installedVersion: "0.161.0", runningVersion: "0.161.0", updateAvailable: false
    )
    private nonisolated static let featureMismatch = CodexRuntimeVersions(
        installedVersion: "0.161.0", runningVersion: "0.161.0", updateAvailable: false,
        featureMismatch: true
    )
    private nonisolated static let featureFixed = CodexRuntimeVersions(
        installedVersion: "0.161.0", runningVersion: "0.161.0", updateAvailable: false,
        featureMismatch: false
    )

    func testAgentInspectorDistinguishesSwitchFromConnectionRepair() {
        XCTAssertEqual(WorkspacePage.assistants.title, "代理")
        XCTAssertEqual(HostModuleGroup.agents.title, "AI 编程代理")
        XCTAssertFalse(Self.pending.versionsMatch)
        XCTAssertEqual(Self.pending.recoveryAction, "切换到 0.161.0")
        XCTAssertTrue(Self.featureMismatch.versionsMatch)
        XCTAssertEqual(Self.featureMismatch.recoveryAction, "修复连接")
        XCTAssertTrue(Self.current.versionsMatch)
        XCTAssertNil(Self.current.recoveryAction)
        let olderInstall = CodexRuntimeVersions(
            installedVersion: "0.155.1", runningVersion: "0.161.0", updateAvailable: false
        )
        XCTAssertFalse(olderInstall.versionsMatch)
        XCTAssertNil(olderInstall.recoveryAction)
    }

    func testRuntimeCommandMapsKnownFailureWithoutExposingUnexpectedOutput() async throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: script) }
        let contents = """
        #!/bin/sh
        if [ "$1 $2 $3" = "codex-front update --restart" ]; then
            echo '错误：未能确认 Codex 后台已安全退出，暂不启动新的后台。请重新检查或运行诊断。' >&2
        else
            echo '错误：请先启动 Mimi 的 Codex 服务，再检查版本。' >&2
            echo 'private-test-output' >&2
        fi
        exit 1
        """
        try contents.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let client = AgentCommandClient.live(executor: ProcessExecutor(), binaryOverride: script)
        do {
            _ = try await client.updateCodexRuntime(true)
            XCTFail("切换失败必须显示原因")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("已停止切换"))
            XCTAssertFalse(error.localizedDescription.contains("退出码"))
        }
        do {
            _ = try await client.codexRuntimeVersions()
            XCTFail("检查失败必须提示重试")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("暂时无法读取"))
            XCTAssertFalse(error.localizedDescription.contains("private-test-output"))
        }
    }

    func testFailedRecheckClearsPreviousSuccessAndStaleVersion() async {
        let reads = UpdateReadSequence()
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = {
            if await reads.next() == 1 { return Self.pending }
            throw AgentClientError.commandFailed("无法读取版本")
        }
        agent.updateCodexRuntime = { _ in Self.current }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        await store.update()
        XCTAssertNotNil(store.notice)
        await store.refresh()
        XCTAssertNil(store.versions)
        XCTAssertNil(store.notice)
        XCTAssertEqual(store.error, "无法读取版本")
    }

    func testReportsSuccessOnlyAfterVerifiedVersionSwitch() async {
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = { Self.pending }
        agent.updateCodexRuntime = { _ in Self.current }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        XCTAssertEqual(store.versions, Self.pending)
        await store.update()
        XCTAssertEqual(store.versions, Self.current)
        XCTAssertTrue(store.notice?.contains("0.161.0") == true)
        XCTAssertNil(store.error)
        XCTAssertFalse(store.isUpdating)
    }

    func testBusyBackendKeepsVersionAndActionableError() async {
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = { Self.pending }
        agent.updateCodexRuntime = { _ in
            throw AgentClientError.commandFailed("请等待任务和排队消息完成后重试。")
        }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        await store.update()
        XCTAssertEqual(store.versions, Self.pending)
        XCTAssertTrue(store.error?.contains("排队消息") == true)
        XCTAssertTrue(store.updateFailed)
        XCTAssertNil(store.notice)
    }

    func testUnavailableReplacementDoesNotKeepMisleadingRunningVersion() async {
        let reads = UpdateReadSequence()
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = {
            if await reads.next() == 1 { return Self.pending }
            throw AgentClientError.commandFailed("无法读取版本")
        }
        agent.updateCodexRuntime = { _ in
            throw AgentClientError.commandFailed("旧版已退出，新版尚未连接成功。")
        }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        await store.update()
        XCTAssertNil(store.versions)
        XCTAssertTrue(store.error?.contains("新版尚未连接") == true)
        XCTAssertTrue(store.updateFailed)
        XCTAssertNil(store.notice)
    }

    func testWrongVersionResponseCannotClaimSuccess() async {
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = { Self.pending }
        agent.updateCodexRuntime = { _ in
            CodexRuntimeVersions(installedVersion: "0.161.0", runningVersion: "0.155.1", updateAvailable: false)
        }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        await store.update()
        XCTAssertNil(store.notice)
        XCTAssertTrue(store.error?.contains("尚未完成") == true)
    }

    func testRepeatedClicksAndRefreshDoNotRaceWithSwitch() async {
        let gate = RuntimeUpdateGate()
        let reads = UpdateReadSequence()
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = { _ = await reads.next(); return Self.pending }
        agent.updateCodexRuntime = { _ in
            await gate.suspend()
            return Self.current
        }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        let first = Task { await store.update() }
        await gate.waitUntilSuspended()
        XCTAssertTrue(store.isUpdating)
        await store.update()
        await store.refresh()
        let count = await reads.count
        XCTAssertEqual(count, 1)
        await gate.resume()
        await first.value
        XCTAssertEqual(store.versions, Self.current)
        XCTAssertFalse(store.isUpdating)
    }

    func testCurrentRuntimeDoesNotRunUpdate() async {
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = { Self.current }
        agent.updateCodexRuntime = { _ in XCTFail("无需切换时不能调用管理命令"); return Self.current }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        await store.update()
        XCTAssertNil(store.notice)
    }

    func testSameVersionFeatureMismatchCanBeRepairedAfterConfirmation() async {
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = { Self.featureMismatch }
        agent.updateCodexRuntime = { restart in
            XCTAssertTrue(restart, "必须将用户确认传给后台修复命令")
            return Self.featureFixed
        }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        XCTAssertTrue(store.versions?.needsRecovery == true)
        await store.update(restart: true)
        XCTAssertEqual(store.versions, Self.featureFixed)
        XCTAssertTrue(store.notice?.contains("连接已修复") == true)
        XCTAssertNil(store.error)
    }

    func testRemainingFeatureMismatchCannotClaimSuccess() async {
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = { Self.featureMismatch }
        agent.updateCodexRuntime = { _ in Self.featureMismatch }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        await store.update()
        XCTAssertEqual(store.versions, Self.featureMismatch)
        XCTAssertNil(store.notice)
        XCTAssertTrue(store.error?.contains("尚未修复") == true)
        XCTAssertTrue(store.updateFailed)
    }

    func testMissingFeatureResultCannotClaimKnownMismatchWasFixed() async {
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = { Self.featureMismatch }
        agent.updateCodexRuntime = { _ in Self.current }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        await store.update()
        XCTAssertEqual(store.versions, Self.featureMismatch)
        XCTAssertNil(store.notice)
        XCTAssertTrue(store.error?.contains("尚未修复") == true)
        XCTAssertTrue(store.updateFailed)
    }

    func testConnectionsBlockUpdateUntilRecheckConfirmsReleased() async {
        let reads = UpdateReadSequence()
        let updates = UpdateReadSequence()
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = {
            if await reads.next() == 1 {
                return CodexRuntimeVersions(installedVersion: "0.161.0", runningVersion: "0.155.1",
                    updateAvailable: true, connections: .init(mimi: 1, codex: 3, other: 0))
            }
            return Self.pending
        }
        agent.updateCodexRuntime = { _ in _ = await updates.next(); return Self.current }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        XCTAssertTrue(store.hasSharedConnections)
        XCTAssertEqual(store.versions?.connections?.total, 4)
        await store.update()
        let blockedCalls = await updates.count
        XCTAssertEqual(blockedCalls, 0)
        await store.refresh()
        XCTAssertFalse(store.hasSharedConnections)
        await store.update()
        let completedCalls = await updates.count
        XCTAssertEqual(completedCalls, 1)
    }

    func testConfirmedRestartProceedsWithSharedConnections() async {
        var agent = AgentCommandClient.live()
        agent.codexRuntimeVersions = {
            CodexRuntimeVersions(installedVersion: "0.161.0", runningVersion: "0.155.1",
                updateAvailable: true, connections: .init(mimi: 1, codex: 3, other: 0))
        }
        agent.updateCodexRuntime = { restart in
            XCTAssertTrue(restart, "必须将用户确认传给后台命令")
            return Self.current
        }
        let store = CodexRuntimeUpdateStore(agent: agent)
        await store.refresh()
        await store.update(restart: true)
        XCTAssertEqual(store.versions, Self.current)
        XCTAssertNotNil(store.notice)
        XCTAssertNil(store.error)
    }

    func testVersionResponseRequiresBothVersionsAndUpdateState() throws {
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(
            CodexRuntimeVersions.self,
            from: Data(#"{"installed_version":"0.161.0","running_version":"0.155.1","update_available":true}"#.utf8)
        )
        XCTAssertEqual(legacy, Self.pending)
        XCTAssertNil(legacy.featureMismatch)
        XCTAssertTrue(legacy.needsRecovery)
        let legacyCurrent = try decoder.decode(CodexRuntimeVersions.self, from: Data(
            #"{"installed_version":"0.161.0","running_version":"0.161.0","update_available":false}"#.utf8))
        XCTAssertNil(legacyCurrent.featureMismatch)
        XCTAssertFalse(legacyCurrent.needsRecovery)
        XCTAssertThrowsError(try decoder.decode(
            CodexRuntimeVersions.self, from: Data(#"{"update_available":true}"#.utf8)
        ))
        let featureMismatch = try decoder.decode(CodexRuntimeVersions.self, from: Data(
            #"{"installed_version":"0.161.0","running_version":"0.161.0","update_available":false,"feature_mismatch":true}"#.utf8))
        XCTAssertEqual(featureMismatch, Self.featureMismatch)
        XCTAssertTrue(featureMismatch.needsRecovery)
        let withConnections = try decoder.decode(CodexRuntimeVersions.self, from: Data(
            #"{"installed_version":"0.161.0","running_version":"0.155.1","update_available":true,"connections":{"mimi":1,"codex":3,"other":0}}"#.utf8))
        XCTAssertEqual(withConnections.connections, .init(mimi: 1, codex: 3, other: 0))
    }
}

private actor UpdateReadSequence {
    private(set) var count = 0
    func next() -> Int { count += 1; return count }
}

private actor RuntimeUpdateGate {
    private var continuation: CheckedContinuation<Void, Never>?
    func suspend() async { await withCheckedContinuation { continuation = $0 } }
    func waitUntilSuspended() async {
        while continuation == nil { await Task.yield() }
    }
    func resume() { continuation?.resume(); continuation = nil }
}
