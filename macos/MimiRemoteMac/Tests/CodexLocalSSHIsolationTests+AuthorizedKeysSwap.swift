import Darwin
import os
import XCTest
@testable import MimiRemoteMac

extension CodexLocalSSHIsolationTests {
    private static let externalSwapTestKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH old@host\n"

    func testAuthorizedKeysSwapRecoveryPreservesExternalVersions() async throws {
        for scenario in [SwapScenario.install, .directorySync, .laterEdit, .laterDeletion] {
            try await assertAuthorizedKeysSwapRecovery(scenario)
        }
    }

    func testInterruptedAuthorizedKeysRemovalAndRollbackRecoverExternalRevocation() async throws {
        for scenario in [SwapScenario.remove, .rollback] {
            try await assertAuthorizedKeysSwapRecovery(scenario)
        }
    }

    func testAuthorizedKeysSwapRecoveryRestoresExternalSymlink() async throws {
        try await assertAuthorizedKeysSwapRecovery(.symlink)
    }

    func testAuthorizedKeysRecoveryReadFailureKeepsOldKeyRevokedOnRestart() async throws {
        try await assertAuthorizedKeysSwapRecovery(.recoveryRead)
    }

    func testAuthorizedKeysRemovalDisplacedReadFailureKeepsMimiKeyRevoked() async throws {
        try await assertRevocationSwapReadFailure(rollback: false)
    }

    func testAuthorizedKeysRollbackDisplacedReadFailureKeepsMimiKeyRevoked() async throws {
        try await assertRevocationSwapReadFailure(rollback: true)
    }

    private func assertRevocationSwapReadFailure(rollback: Bool) async throws {
        let initial = makeConfigurator(sshExitStatus: 255)
        let authURL = initial.authorizedKeysURL
        let original = "# external authorization file\n" + Self.externalSwapTestKey
        try FileManager.default.createDirectory(at: initial.sshDirectory, withIntermediateDirectories: true)
        try original.write(to: authURL, atomically: true, encoding: .utf8)
        if !rollback { try await initial.configure(verifyConnection: false) }

        let injectedReadFailure = OSAllocatedUnfairLock(initialState: false)
        let syncedDirectories = OSAllocatedUnfairLock(initialState: Set<String>())
        let failing = CodexLocalSSHConfigurator(
            homeDirectory: initial.homeDirectory,
            username: initial.username,
            runCommand: initial.runCommand,
            simulateRecoveredPublicationReadFailure: {
                injectedReadFailure.withLock { injected in
                    guard !injected else { return false }
                    injected = true
                    return true
                }
            },
            simulateSyncFailure: { label, target in
                if target == .directory, injectedReadFailure.withLock({ $0 }) {
                    syncedDirectories.withLock { _ = $0.insert(label) }
                }
                return false
            }
        )
        do {
            if rollback { try await failing.configure(verifyConnection: true) }
            else { try await failing.remove() }
            XCTFail("首次读取换下的授权文件失败时应报告错误")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed(let detail) {
            XCTAssertTrue(detail.contains("读取换下的授权文件失败"), detail)
        }

        XCTAssertTrue(injectedReadFailure.withLock { $0 })
        XCTAssertEqual(try Data(contentsOf: authURL), Data(original.utf8))
        let state = try XCTUnwrap(failing.loadManagedState())
        XCTAssertEqual(state.pendingTransaction != nil, rollback)
        XCTAssertEqual(state.authorizedKeysSwaps.count, 1)
        let swap = try XCTUnwrap(state.authorizedKeysSwaps.first)
        XCTAssertNotNil(swap.expectedDisplaced)
        let entry = try XCTUnwrap(state.effectiveAuthorizedKeyEntry)
        let preserved = initial.sshDirectory.appendingPathComponent(swap.directoryName).appendingPathComponent("item")
        XCTAssertEqual(try Data(contentsOf: preserved), Data((original + entry + "\n").utf8))
        XCTAssertTrue(syncedDirectories.withLock { $0.isSuperset(of: ["~/.ssh/authorized_keys", swap.directoryName]) })

        let restarted = makeConfigurator(home: initial.homeDirectory)
        for _ in 0..<2 {
            try await restarted.remove()
            XCTAssertEqual(try Data(contentsOf: authURL), Data(original.utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: preserved.path))
            XCTAssertNil(try restarted.loadManagedState())
        }
    }

    private enum SwapScenario: String, Sendable {
        case install, directorySync, laterEdit, laterDeletion, remove, rollback, symlink, recoveryRead

        var isRemoval: Bool { self == .remove || self == .recoveryRead }
        var isRevocation: Bool { isRemoval || self == .rollback }
    }

    private func assertAuthorizedKeysSwapRecovery(_ scenario: SwapScenario) async throws {
        let home = makeConfigurator().homeDirectory.appendingPathComponent(scenario.rawValue, isDirectory: true)
        let restarted = makeConfigurator(home: home)
        let authURL = restarted.authorizedKeysURL
        let linkTarget = home.appendingPathComponent("external-authorization")
        let authLabel = "~/.ssh/authorized_keys"
        let external = "# external authorization file\n"
        let original = external + Self.externalSwapTestKey
        try FileManager.default.createDirectory(at: restarted.sshDirectory, withIntermediateDirectories: true)
        try original.write(to: authURL, atomically: true, encoding: .utf8)
        if scenario.isRemoval { try await restarted.configure(verifyConnection: false) }
        if scenario == .symlink { try external.write(to: linkTarget, atomically: true, encoding: .utf8) }

        let failing = makeConfigurator(
            home: home,
            sshExitStatus: scenario == .rollback ? 255 : 0,
            afterVerifyBeforeCommit: { url in
                guard url == authURL else { return }
                if scenario == .rollback,
                   try !String(contentsOf: url, encoding: .utf8).contains(CodexLocalSSHConfigurator.keyComment) { return }
                if scenario == .symlink {
                    try FileManager.default.removeItem(at: url)
                    try FileManager.default.createSymbolicLink(at: url, withDestinationURL: linkTarget)
                } else {
                    try external.write(to: url, atomically: true, encoding: .utf8)
                }
            },
            simulateSwapBackFailure: { scenario != .directorySync && $0 == authLabel },
            simulateSyncFailure: { scenario == .directorySync && $0 == authLabel && $1 == .directory },
            simulateHardCrashPoint: scenario.isRevocation ? .afterAuthorizedKeysRevocationSwap : nil
        )

        do {
            if scenario.isRemoval { try await failing.remove() }
            else { try await failing.configure(verifyConnection: scenario == .rollback) }
            XCTFail("预期授权交换中断：\(scenario)")
        } catch let crash as CodexLocalSSHConfigurator.SimulatedHardCrashError {
            XCTAssertTrue(scenario.isRevocation)
            XCTAssertEqual(crash.point, .afterAuthorizedKeysRevocationSwap)
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            switch (scenario, error) {
            case (.directorySync, .committedDirectorySyncFailed): break
            case (.install, .swapRecoveryUnconfirmed), (.laterEdit, .swapRecoveryUnconfirmed),
                 (.laterDeletion, .swapRecoveryUnconfirmed), (.symlink, .swapRecoveryUnconfirmed): break
            default: return XCTFail("未报告预期的交换中断：\(error)")
            }
        }

        let state = try XCTUnwrap(restarted.loadManagedState())
        XCTAssertEqual(state.authorizedKeysSwaps.count, 1)
        let swap = try XCTUnwrap(state.authorizedKeysSwaps.first)
        let entry = try XCTUnwrap(state.effectiveAuthorizedKeyEntry)
        XCTAssertEqual(state.pendingTransaction != nil, !scenario.isRemoval)
        XCTAssertEqual(state.effectiveAuthorizedKeyBody, try XCTUnwrap(restarted.readPublicKeyBody()))
        let preserved = restarted.sshDirectory.appendingPathComponent(swap.directoryName).appendingPathComponent("item")
        let published = scenario.isRevocation ? original : original + entry + "\n"
        let swappedBack = scenario == .directorySync
        XCTAssertEqual(try String(contentsOf: authURL, encoding: .utf8), swappedBack ? external : published)
        XCTAssertEqual(try String(contentsOf: preserved, encoding: .utf8), swappedBack ? published : external)

        if scenario == .recoveryRead {
            let syncedDirectories = OSAllocatedUnfairLock(initialState: Set<String>())
            let readFailing = CodexLocalSSHConfigurator(
                homeDirectory: home,
                simulateRecoveredPublicationReadFailure: { true },
                simulateSyncFailure: { label, target in
                    if target == .directory {
                        syncedDirectories.withLock { _ = $0.insert(label) }
                    }
                    return false
                }
            )
            do {
                try await readFailing.remove()
                XCTFail("读取隔离的授权发布版本失败时应报告错误")
            } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed { }
            XCTAssertEqual(try String(contentsOf: authURL, encoding: .utf8), external)
            XCTAssertEqual(try String(contentsOf: preserved, encoding: .utf8), published)
            XCTAssertEqual(try readFailing.loadManagedState()?.authorizedKeysSwaps, [swap])
            XCTAssertTrue(syncedDirectories.withLock { $0.isSuperset(of: [authLabel, swap.directoryName]) })
        }

        if scenario == .laterEdit || scenario == .laterDeletion {
            let later = external + "# later external edit\n"
            if scenario == .laterEdit { try (later + entry + "\n").write(to: authURL, atomically: false, encoding: .utf8) }
            else { try FileManager.default.removeItem(at: authURL) }
            do {
                try await restarted.remove()
                XCTFail("撤销必须报告未决交换")
            } catch CodexLocalSSHConfigurator.ConfigError.swapRecoveryUnconfirmed { }
            XCTAssertEqual(try restarted.readRegularFileDataIfPresent(authURL), scenario == .laterEdit ? Data(later.utf8) : nil)
            XCTAssertEqual(try String(contentsOf: preserved, encoding: .utf8), external)
            XCTAssertEqual(try restarted.loadManagedState()?.authorizedKeysSwaps, [swap])
        } else {
            var externalInfo = stat()
            XCTAssertEqual(Darwin.lstat((swappedBack || scenario == .recoveryRead ? authURL : preserved).path, &externalInfo), 0)
            let retrying = scenario == .recoveryRead ? makeConfigurator(home: home) : restarted
            for _ in 0..<(scenario.isRevocation ? 2 : 1) {
                do {
                    try await retrying.remove()
                    XCTAssertNotEqual(scenario, .symlink)
                } catch CodexLocalSSHConfigurator.ConfigError.unsafeFileSystemTarget {
                    XCTAssertEqual(scenario, .symlink)
                }
                var activeInfo = stat()
                XCTAssertEqual(Darwin.lstat(authURL.path, &activeInfo), 0)
                XCTAssertEqual(activeInfo.st_ino, externalInfo.st_ino)
                XCTAssertEqual(try String(contentsOf: authURL, encoding: .utf8), external)
                XCTAssertFalse(FileManager.default.fileExists(atPath: preserved.path))
            }
            if scenario == .symlink {
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: authURL.path), linkTarget.path)
                XCTAssertEqual(try String(contentsOf: linkTarget, encoding: .utf8), external)
                XCTAssertEqual(try restarted.loadManagedState()?.authorizedKeysSwaps, [])
            } else {
                XCTAssertNil(try restarted.loadManagedState())
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.publicKeyURL.path))
    }
}
