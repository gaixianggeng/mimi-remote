import Darwin
import os
import XCTest
@testable import MimiRemoteMac

extension CodexLocalSSHIsolationTests {
    private static let externalSwapTestKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcH old@host\n"

    func testAuthorizedKeysRemovalRetainsRevocationAfterSSHDirectoryReplacement() async throws {
        let baseline = makeConfigurator()
        let sshDirectory = baseline.sshDirectory
        let authURL = baseline.authorizedKeysURL
        let movedDirectory = baseline.homeDirectory.appendingPathComponent("moved-ssh", isDirectory: true)
        let original = Data(Self.externalSwapTestKey.utf8)
        try FileManager.default.createDirectory(at: sshDirectory, withIntermediateDirectories: true)
        try original.write(to: authURL)
        try await baseline.configure(verifyConnection: false)
        let entry = try XCTUnwrap(baseline.loadManagedState()?.authorizedKeyEntry)
        let external = Data("# external replacement\r\n".utf8) + original
        let replacement = external + Data((entry + "\n").utf8)

        let failing = makeConfigurator(afterVerifyBeforeCommit: { url in
            guard url == authURL else { return }
            try FileManager.default.moveItem(at: sshDirectory, to: movedDirectory)
            try FileManager.default.createDirectory(at: sshDirectory, withIntermediateDirectories: false)
            try replacement.write(to: authURL)
        })
        do {
            try await failing.remove()
            XCTFail("活动 .ssh 被替换后必须保留撤销记录")
        } catch CodexLocalSSHConfigurator.ConfigError.concurrentModification {}

        XCTAssertEqual(try Data(contentsOf: movedDirectory.appendingPathComponent("authorized_keys")), original)
        XCTAssertEqual(try Data(contentsOf: authURL), replacement)
        XCTAssertEqual(try baseline.loadManagedState()?.authorizedKeyEntry, entry)

        try await baseline.remove()
        XCTAssertEqual(try Data(contentsOf: authURL), external)
        XCTAssertNil(try baseline.loadManagedState())
    }

    func testAuthorizedKeysRollbackRetainsRevocationAfterSSHDirectoryReplacement() async throws {
        let restarted = makeConfigurator()
        let sshDirectory = restarted.sshDirectory
        let authURL = restarted.authorizedKeysURL
        let movedDirectory = restarted.homeDirectory.appendingPathComponent("moved-ssh", isDirectory: true)
        let original = Data(Self.externalSwapTestKey.utf8.dropLast()) + Data([0x0D])
        let externalPrefix = Data("# external replacement\r\n".utf8)
        try FileManager.default.createDirectory(at: sshDirectory, withIntermediateDirectories: true)
        try original.write(to: authURL)

        let verifying = OSAllocatedUnfairLock(initialState: false)
        let failing = makeConfigurator(
            sshExitStatus: 255,
            afterVerifyBeforeCommit: { url in
                guard url == authURL, verifying.withLock({ $0 }) else { return }
                let replacement = externalPrefix + (try Data(contentsOf: authURL))
                try FileManager.default.moveItem(at: sshDirectory, to: movedDirectory)
                try FileManager.default.createDirectory(at: sshDirectory, withIntermediateDirectories: false)
                try replacement.write(to: authURL)
            },
            beforeVerifySSH: { verifying.withLock { $0 = true } }
        )
        do {
            try await failing.configure(verifyConnection: true)
            XCTFail("活动 .ssh 被替换后必须报告授权回滚失败")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed(let detail) {
            XCTAssertTrue(detail.contains("未能自动回滚 ~/.ssh/authorized_keys"), detail)
        }

        XCTAssertEqual(try Data(contentsOf: movedDirectory.appendingPathComponent("authorized_keys")), original)
        let state = try XCTUnwrap(restarted.loadManagedState())
        let entry = try XCTUnwrap(state.authorizedKeyEntry)
        let body = try XCTUnwrap(CodexLocalSSHConfigurator.parseAuthorizedKeyLine(entry)?.keyBody)
        XCTAssertEqual(state.authorizedKeyBody, body)
        XCTAssertEqual(state.residualAuthorizedKeyBodies, [body])
        XCTAssertTrue(state.authorizedKeyAddedLeadingNewline)
        XCTAssertEqual(state.authorizedKeysOriginalTailFingerprint?.matches(data: original), true)
        let external = externalPrefix + original
        XCTAssertEqual(try Data(contentsOf: authURL), external + Data(("\n" + entry + "\n").utf8))

        try await restarted.remove()
        XCTAssertEqual(try Data(contentsOf: authURL), external)
        XCTAssertNil(try restarted.loadManagedState())
    }

    func testRemovalPreservesSameBytesConfigInReplacementOfPreexistingMimiDirectory() async throws {
        let config = makeConfigurator(systemSSHConfigPath: nil)
        try FileManager.default.createDirectory(at: config.mimiSSHDirectory, withIntermediateDirectories: true)
        let original = Data(Self.externalSwapTestKey.utf8)
        try original.write(to: config.authorizedKeysURL)
        try await config.configure(verifyConnection: false)
        let managedConfig = try Data(contentsOf: config.mimiConfigURL)
        let movedDirectory = config.homeDirectory.appendingPathComponent("moved-mimi", isDirectory: true)
        try FileManager.default.moveItem(at: config.mimiSSHDirectory, to: movedDirectory)
        try FileManager.default.createDirectory(at: config.mimiSSHDirectory, withIntermediateDirectories: false)
        try managedConfig.write(to: config.mimiConfigURL)
        var replacement = stat()
        XCTAssertEqual(Darwin.lstat(config.mimiConfigURL.path, &replacement), 0)

        try await config.remove()

        var remaining = stat()
        XCTAssertEqual(Darwin.lstat(config.mimiConfigURL.path, &remaining), 0)
        XCTAssertEqual(remaining.st_dev, replacement.st_dev)
        XCTAssertEqual(remaining.st_ino, replacement.st_ino)
        XCTAssertEqual(try Data(contentsOf: config.mimiConfigURL), managedConfig)
        XCTAssertEqual(try Data(contentsOf: config.authorizedKeysURL), original)
        XCTAssertNil(try config.loadManagedState())
    }

    func testRemovalRetrySkipsReplacementMimiDirectoryAfterAuthorizationFailure() async throws {
        let baseline = makeConfigurator(systemSSHConfigPath: nil)
        try FileManager.default.createDirectory(at: baseline.sshDirectory, withIntermediateDirectories: true)
        let original = Data(Self.externalSwapTestKey.utf8)
        try original.write(to: baseline.authorizedKeysURL)
        try await baseline.configure(verifyConnection: false)
        let installed = try XCTUnwrap(baseline.loadManagedState())
        let identity = try XCTUnwrap(installed.ownedMimiDirectoryIdentity)
        let entry = try XCTUnwrap(installed.authorizedKeyEntry)

        let movedDirectory = baseline.homeDirectory.appendingPathComponent("moved-mimi", isDirectory: true)
        try FileManager.default.moveItem(at: baseline.mimiSSHDirectory, to: movedDirectory)
        try FileManager.default.createDirectory(at: baseline.mimiSSHDirectory, withIntermediateDirectories: false)
        let externalConfig = Data("Host other\n    HostName other.example.invalid\n".utf8)
        try externalConfig.write(to: baseline.mimiConfigURL)
        var replacement = stat()
        XCTAssertEqual(Darwin.lstat(baseline.mimiConfigURL.path, &replacement), 0)

        let failing = makeConfigurator(simulateSyncFailure: { $0 == "~/.ssh/authorized_keys" && $1 == .file })
        do {
            try await failing.remove()
            XCTFail("首次授权撤销失败时必须保留撤销账本")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed(let detail) {
            XCTAssertTrue(detail.contains("同步 ~/.ssh/authorized_keys 的文件失败"), detail)
        }
        let residual = try XCTUnwrap(baseline.loadManagedState())
        XCTAssertEqual(residual.authorizedKeyEntry, entry)
        XCTAssertEqual(residual.mimiDirectoryIdentity, identity)
        XCTAssertNil(residual.ownedMimiDirectoryIdentity)
        XCTAssertEqual(try Data(contentsOf: baseline.authorizedKeysURL), original + Data((entry + "\n").utf8))

        try await baseline.remove()
        var remaining = stat()
        XCTAssertEqual(Darwin.lstat(baseline.mimiConfigURL.path, &remaining), 0)
        XCTAssertEqual(remaining.st_dev, replacement.st_dev)
        XCTAssertEqual(remaining.st_ino, replacement.st_ino)
        XCTAssertEqual(try Data(contentsOf: baseline.mimiConfigURL), externalConfig)
        XCTAssertEqual(try Data(contentsOf: baseline.authorizedKeysURL), original)
        XCTAssertNil(try baseline.loadManagedState())
    }

    func testRemovalRetrySkipsMimiDirectoryCreatedAfterMissingDirectoryAndAuthorizationFailure() async throws {
        let initial = makeConfigurator(systemSSHConfigPath: nil)
        let original = Data(Self.externalSwapTestKey.utf8)
        try FileManager.default.createDirectory(at: initial.sshDirectory, withIntermediateDirectories: true)
        try original.write(to: initial.authorizedKeysURL)
        try await initial.configure(verifyConnection: false)
        let installed = try XCTUnwrap(initial.loadManagedState())
        let identity = try XCTUnwrap(installed.ownedMimiDirectoryIdentity)
        let entry = try XCTUnwrap(installed.authorizedKeyEntry)
        let externalDirectory = initial.homeDirectory.appendingPathComponent("external-mimi", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDirectory, withIntermediateDirectories: false)
        try FileManager.default.removeItem(at: initial.mimiSSHDirectory)

        let failing = makeConfigurator(simulateSyncFailure: { $0 == "~/.ssh/authorized_keys" && $1 == .file })
        do {
            try await failing.remove()
            XCTFail("首次授权撤销失败时必须保留撤销账本")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed(let detail) {
            XCTAssertTrue(detail.contains("同步 ~/.ssh/authorized_keys 的文件失败"), detail)
        }
        let residual = try XCTUnwrap(initial.loadManagedState())
        XCTAssertEqual(residual.authorizedKeyEntry, entry)
        XCTAssertEqual(residual.mimiDirectoryIdentity, identity)
        XCTAssertEqual(residual.mimiDirectoryCreatedByMimi, false)

        try await assertRetryPreservesExternalMimiConfig(initial, externalDirectory: externalDirectory, original: original)
    }

    func testRollbackRetrySkipsMimiDirectoryCreatedAfterDirectoryCleanupAndAuthorizationFailure() async throws {
        let initial = makeConfigurator(systemSSHConfigPath: nil)
        let original = Data(Self.externalSwapTestKey.utf8)
        try FileManager.default.createDirectory(at: initial.sshDirectory, withIntermediateDirectories: true)
        try original.write(to: initial.authorizedKeysURL)
        let externalDirectory = initial.homeDirectory.appendingPathComponent("external-mimi", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDirectory, withIntermediateDirectories: false)

        let originalIdentity = OSAllocatedUnfairLock<CodexLocalSSHConfigurator.FileIdentity?>(initialState: nil)
        let failing = makeConfigurator(
            systemSSHConfigPath: nil,
            sshExitStatus: 255,
            simulateSyncFailure: { label, target in
                label == "~/.ssh/authorized_keys" && target == .file && originalIdentity.withLock { $0 != nil }
            },
            beforeVerifySSH: {
                let identity = try XCTUnwrap(initial.loadManagedState()?.ownedMimiDirectoryIdentity)
                originalIdentity.withLock { $0 = identity }
            }
        )
        do {
            try await failing.configure(verifyConnection: true)
            XCTFail("首次授权回滚失败时必须保留撤销账本")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed(let detail) {
            XCTAssertTrue(detail.contains("未能自动回滚 ~/.ssh/authorized_keys"), detail)
            XCTAssertTrue(detail.contains("同步 ~/.ssh/authorized_keys 的文件失败"), detail)
        }
        let residual = try XCTUnwrap(initial.loadManagedState())
        let identity = try XCTUnwrap(originalIdentity.withLock { $0 })
        XCTAssertNotNil(residual.authorizedKeyEntry)
        XCTAssertEqual(residual.mimiDirectoryIdentity, identity)
        XCTAssertEqual(residual.mimiDirectoryCreatedByMimi, false)

        try await assertRetryPreservesExternalMimiConfig(initial, externalDirectory: externalDirectory, original: original)
    }

    private func assertRetryPreservesExternalMimiConfig(
        _ initial: CodexLocalSSHConfigurator, externalDirectory: URL, original: Data
    ) async throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: initial.mimiSSHDirectory.path))
        // 预留外部目录的 inode，首次失败后才移入托管路径，避免原 inode 被复用。
        try FileManager.default.moveItem(at: externalDirectory, to: initial.mimiSSHDirectory)
        let externalConfig = Data("Host other\n    HostName other.example.invalid\n".utf8)
        try externalConfig.write(to: initial.mimiConfigURL)
        var replacement = stat()
        XCTAssertEqual(Darwin.lstat(initial.mimiConfigURL.path, &replacement), 0)

        let restarted = makeConfigurator(home: initial.homeDirectory, systemSSHConfigPath: nil)
        try await restarted.remove()

        var remaining = stat()
        XCTAssertEqual(Darwin.lstat(restarted.mimiConfigURL.path, &remaining), 0)
        XCTAssertEqual(remaining.st_dev, replacement.st_dev)
        XCTAssertEqual(remaining.st_ino, replacement.st_ino)
        XCTAssertEqual(try Data(contentsOf: restarted.mimiConfigURL), externalConfig)
        XCTAssertEqual(try Data(contentsOf: restarted.authorizedKeysURL), original)
        XCTAssertNil(try restarted.loadManagedState())
    }

    func testAuthorizedKeysRemovalRestoresOriginalTrailingCR() async throws {
        let config = makeConfigurator()
        let original = Data(Self.externalSwapTestKey.utf8.dropLast()) + Data([0x0D])
        try FileManager.default.createDirectory(at: config.sshDirectory, withIntermediateDirectories: true)
        try original.write(to: config.authorizedKeysURL)

        try await config.configure(verifyConnection: false)
        XCTAssertEqual(try config.loadManagedState()?.authorizedKeysOriginalEndedWithCR, true)
        try await config.remove()

        XCTAssertEqual(try Data(contentsOf: config.authorizedKeysURL), original)
    }

    func testAuthorizedKeysRemovalPreservesInsertedCRLFAfterOriginalTrailingCR() async throws {
        let config = makeConfigurator()
        let original = Data(Self.externalSwapTestKey.utf8.dropLast()) + Data([0x0D])
        try FileManager.default.createDirectory(at: config.sshDirectory, withIntermediateDirectories: true)
        try original.write(to: config.authorizedKeysURL)
        try await config.configure(verifyConnection: false)
        let entry = try XCTUnwrap(config.loadManagedState()?.authorizedKeyEntry)
        let expected = original + Data("\n# external inserted line\r\n".utf8)
        try (expected + Data((entry + "\n").utf8)).write(to: config.authorizedKeysURL)

        try await config.remove()

        XCTAssertEqual(try Data(contentsOf: config.authorizedKeysURL), expected)
    }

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
            XCTAssertEqual(try restarted.readRegularFileDataIfPresent(authURL), scenario == .laterEdit ? Data((later + entry + "\n").utf8) : nil)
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

    func testConfirmedInstallCleanupConflictAllowsOnlyJournaledRevocation() async throws {
        let installing = makeConfigurator(simulateHardCrashPoint: .afterAuthorizedKeysSwapCleanupConfirmed)
        let authURL = installing.authorizedKeysURL
        let original = Data(Self.externalSwapTestKey.utf8)
        try FileManager.default.createDirectory(at: installing.sshDirectory, withIntermediateDirectories: true)
        try original.write(to: authURL)

        do {
            try await installing.configure(verifyConnection: false)
            XCTFail("首次配置应在确认交换清理后中断")
        } catch let crash as CodexLocalSSHConfigurator.SimulatedHardCrashError {
            XCTAssertEqual(crash.point, .afterAuthorizedKeysSwapCleanupConfirmed)
        }
        let state = try XCTUnwrap(installing.loadManagedState())
        XCTAssertNotNil(state.pendingTransaction)
        let swap = try XCTUnwrap(state.authorizedKeysSwaps.first)
        XCTAssertNotNil(swap.confirmedCleanup)
        let directory = installing.sshDirectory.appendingPathComponent(swap.directoryName)
        let item = directory.appendingPathComponent("item")
        let replacement = Data("external replacement".utf8)
        try replacement.write(to: item, options: .atomic)
        let installed = try Data(contentsOf: authURL)
        XCTAssertTrue(String(decoding: installed, as: UTF8.self).contains(CodexLocalSSHConfigurator.keyComment))

        let blocked = makeConfigurator(simulateSyncFailure: { label, target in
            label == installing.stateFileURL.lastPathComponent && target == .file
        })
        do {
            try await blocked.remove()
            XCTFail("无法登记撤销交换时必须报错")
        } catch CodexLocalSSHConfigurator.ConfigError.swapRecoveryUnconfirmed { }
        XCTAssertEqual(try Data(contentsOf: authURL), installed)
        XCTAssertEqual(try blocked.loadManagedState()?.authorizedKeysSwaps, [swap])

        let restarted = makeConfigurator()
        do {
            try await restarted.remove()
            XCTFail("旧隔离项仍有冲突时必须报错")
        } catch CodexLocalSSHConfigurator.ConfigError.swapRecoveryUnconfirmed { }
        XCTAssertEqual(try Data(contentsOf: authURL), original)
        XCTAssertEqual(try Data(contentsOf: item), replacement)
        XCTAssertEqual(try restarted.loadManagedState()?.authorizedKeysSwaps, [swap])
    }

    func testFirstRevocationJournalDirectorySyncFailureKeepsRegisteredStageForRetry() async throws {
        let baseline = makeConfigurator()
        let original = Data(Self.externalSwapTestKey.utf8)
        try FileManager.default.createDirectory(at: baseline.sshDirectory, withIntermediateDirectories: true)
        try original.write(to: baseline.authorizedKeysURL)
        try await baseline.configure(verifyConnection: false)
        let active = try Data(contentsOf: baseline.authorizedKeysURL)

        let failing = makeConfigurator(simulateSyncFailure: { label, target in
            guard label == baseline.stateFileURL.lastPathComponent, target == .directory,
                  let swap = try? baseline.loadManagedState()?.authorizedKeysSwaps.first else { return false }
            return swap.confirmedCleanup == nil
        })
        do {
            try await failing.remove()
            XCTFail("首次撤销登记已可见但未同步时应中断撤销")
        } catch CodexLocalSSHConfigurator.ConfigError.committedDirectorySyncFailed { }

        let state = try XCTUnwrap(baseline.loadManagedState())
        XCTAssertEqual(state.authorizedKeysSwaps.count, 1)
        let swap = try XCTUnwrap(state.authorizedKeysSwaps.first)
        XCTAssertNil(swap.confirmedCleanup)
        let directory = baseline.sshDirectory.appendingPathComponent(swap.directoryName)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("item")), original)
        XCTAssertEqual(try Data(contentsOf: baseline.authorizedKeysURL), active)

        let restarted = makeConfigurator()
        try await restarted.remove()
        XCTAssertEqual(try Data(contentsOf: restarted.authorizedKeysURL), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertNil(try restarted.loadManagedState())
    }

    func testStagedAuthorizedKeysSyncFailureStopsBeforeReplacingUserFile() async throws {
        let authLabel = "~/.ssh/authorized_keys"
        let failing = makeConfigurator(simulateSyncFailure: { $0 == authLabel && $1 == .file })
        try FileManager.default.createDirectory(at: failing.sshDirectory, withIntermediateDirectories: true)
        let originalAuth = Data("# existing user authorization file".utf8)
        try originalAuth.write(to: failing.authorizedKeysURL)

        do {
            try await failing.configure(verifyConnection: false)
            XCTFail("暂存授权文件同步失败后必须停止配置")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("同步 \(authLabel) 的文件失败"))
        }
        XCTAssertEqual(try Data(contentsOf: failing.authorizedKeysURL), originalAuth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failing.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: failing.stateFileURL.path))
    }


    func testAuthorizedKeysDirectorySyncFailurePreservesRecoveryUntilRetried() async throws {
        let authLabel = "~/.ssh/authorized_keys"
        let failing = makeConfigurator(simulateSyncFailure: { $0 == authLabel && $1 == .directory })

        do {
            try await failing.configure(verifyConnection: false)
            XCTFail("授权父目录同步失败后必须停止配置")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("同步 \(authLabel) 的目录失败"))
        }
        XCTAssertTrue(try String(contentsOf: failing.authorizedKeysURL, encoding: .utf8).contains(
            CodexLocalSSHConfigurator.keyComment
        ))
        XCTAssertNotNil(try failing.loadManagedState()?.pendingTransaction)

        // 授权已撤销时，目录同步或清账失败仍须保留恢复入口。
        for (label, target) in [(authLabel, CodexLocalSSHConfigurator.SyncTarget.directory), (failing.stateFileURL.lastPathComponent, .file)] {
            let stillFailing = makeConfigurator(simulateSyncFailure: { $0 == label && $1 == target })
            do {
                try await stillFailing.remove()
                XCTFail("授权父目录同步失败后必须保留撤销记录")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("同步 \(label)"))
            }
            XCTAssertEqual(try Data(contentsOf: stillFailing.authorizedKeysURL), Data())
            XCTAssertNotNil(try stillFailing.loadManagedState()?.authorizedKeyEntry)
        }

        let restarted = makeConfigurator()
        try await restarted.remove()
        XCTAssertEqual(try Data(contentsOf: restarted.authorizedKeysURL), Data())
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.stateFileURL.path))
    }


    func testRemovalRevokesActiveAuthorizationWhenConfirmedInstallationCleanupCannotSync() async throws {
        let installing = makeConfigurator(simulateHardCrashPoint: .afterAuthorizedKeysSwapCleanupConfirmed)
        try FileManager.default.createDirectory(at: installing.sshDirectory, withIntermediateDirectories: true)
        let original = Data(Self.externalSwapTestKey.utf8)
        try original.write(to: installing.authorizedKeysURL)
        do {
            try await installing.configure(verifyConnection: false)
            XCTFail("应在首次授权交换确认后中断")
        } catch let crash as CodexLocalSSHConfigurator.SimulatedHardCrashError {
            XCTAssertEqual(crash.point, .afterAuthorizedKeysSwapCleanupConfirmed)
        }
        let state = try XCTUnwrap(installing.loadManagedState())
        let oldSwap = try XCTUnwrap(state.authorizedKeysSwaps.first)
        XCTAssertNotNil(oldSwap.confirmedCleanup)
        let entry = try XCTUnwrap(state.effectiveAuthorizedKeyEntry)
        XCTAssertEqual(try Data(contentsOf: installing.authorizedKeysURL), original + Data((entry + "\n").utf8))

        let failing = makeConfigurator(
            home: installing.homeDirectory,
            simulateSyncFailure: { $0 == oldSwap.directoryName && $1 == .directory }
        )
        do {
            try await failing.remove()
            XCTFail("旧隔离目录同步失败必须报错")
        } catch CodexLocalSSHConfigurator.ConfigError.committedDirectorySyncFailed(let detail) {
            XCTAssertTrue(detail.contains(oldSwap.directoryName), detail)
        }
        XCTAssertEqual(try Data(contentsOf: installing.authorizedKeysURL), original)
        XCTAssertEqual(try installing.loadManagedState()?.authorizedKeysSwaps, [oldSwap])

        let restarted = makeConfigurator(home: installing.homeDirectory)
        try await restarted.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: installing.sshDirectory.appendingPathComponent(oldSwap.directoryName).path))
        XCTAssertEqual(try Data(contentsOf: installing.authorizedKeysURL), original)
        XCTAssertNil(try restarted.loadManagedState())
    }

    func testAuthorizedKeysCleanupResumesAfterConfirmationUnlinkAndJournalFailures() async throws {
        for failure in ["confirmation", "unlink", "directorySync", "journal"] {
            let home = makeConfigurator().homeDirectory.appendingPathComponent(failure, isDirectory: true)
            let baseline = makeConfigurator(home: home)
            try FileManager.default.createDirectory(at: baseline.sshDirectory, withIntermediateDirectories: true)
            let original = Data(Self.externalSwapTestKey.utf8)
            try original.write(to: baseline.authorizedKeysURL)
            try await baseline.configure(verifyConnection: false)

            let clearFailed = OSAllocatedUnfairLock(initialState: false)
            let failing = makeConfigurator(
                home: home,
                simulateUnlinkFailure: { failure == "unlink" && $0 == "~/.ssh/authorized_keys" },
                simulateSyncFailure: { label, target in
                    guard target == .directory, let state = try? baseline.loadManagedState() else { return false }
                    if failure == "directorySync", let artifact = state.authorizedKeysSwaps.first,
                       artifact.confirmedCleanup != nil, label == artifact.directoryName {
                        return true
                    }
                    guard failure == "journal", label == baseline.stateFileURL.lastPathComponent,
                          state.authorizedKeysSwaps.isEmpty else { return false }
                    return clearFailed.withLock { failed in
                        guard !failed else { return false }
                        failed = true
                        return true
                    }
                },
                simulateHardCrashPoint: failure == "confirmation" ? .afterAuthorizedKeysSwapCleanupConfirmed : nil
            )
            do {
                try await failing.remove()
                XCTFail("应在授权交换清理过程中中断：\(failure)")
            } catch let crash as CodexLocalSSHConfigurator.SimulatedHardCrashError {
                XCTAssertEqual(failure, "confirmation")
                XCTAssertEqual(crash.point, .afterAuthorizedKeysSwapCleanupConfirmed)
            } catch let error as CodexLocalSSHConfigurator.ConfigError {
                switch (failure, error) {
                case ("unlink", .swapRecoveryUnconfirmed), ("directorySync", .committedDirectorySyncFailed),
                     ("journal", .committedDirectorySyncFailed): break
                default: XCTFail("未报告预期的清理错误：\(error)")
                }
            }
            let swap = try XCTUnwrap(try baseline.loadManagedState()?.authorizedKeysSwaps.first)
            XCTAssertEqual(swap.confirmedCleanup, swap.expectedDisplaced)
            let directory = baseline.sshDirectory.appendingPathComponent(swap.directoryName)
            let item = directory.appendingPathComponent("item")
            XCTAssertEqual(FileManager.default.fileExists(atPath: item.path), failure == "confirmation" || failure == "unlink")
            XCTAssertEqual(try Data(contentsOf: baseline.authorizedKeysURL), original)

            if failure == "confirmation" {
                let displaced = home.appendingPathComponent("displaced")
                try FileManager.default.moveItem(at: item, to: displaced)
                let replacement = Data("external replacement".utf8)
                try replacement.write(to: item)
                do {
                    try await baseline.remove()
                    XCTFail("确认后换入的同名项必须保留")
                } catch CodexLocalSSHConfigurator.ConfigError.swapRecoveryUnconfirmed {}
                XCTAssertEqual(try Data(contentsOf: item), replacement)
                XCTAssertEqual(try baseline.loadManagedState()?.authorizedKeysSwaps, [swap])
                try FileManager.default.removeItem(at: item)
                try FileManager.default.moveItem(at: displaced, to: item)
            }

            try await baseline.remove()
            XCTAssertEqual(try Data(contentsOf: baseline.authorizedKeysURL), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
            XCTAssertNil(try baseline.loadManagedState())
        }
    }
}
