import Darwin
import os
import XCTest
@testable import MimiRemoteMac

final class CodexLocalSSHConfiguratorTests: XCTestCase {
    private var tempHome: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimi-codex-ssh-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempHome {
            // 若用例把文件收紧成 0400，先恢复写权限确保临时目录能彻底清理。
            if let enumerator = FileManager.default.enumerator(at: tempHome, includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator {
                    _ = Darwin.chmod(url.path, 0o700)
                }
            }
            try? FileManager.default.removeItem(at: tempHome)
        }
        try super.tearDownWithError()
    }

    private static let mockVerifiedHostKeyLine =
        "mimi-local ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockVerifiedHostKey123456789012345678901234\n"

    /// 放行真实 `/usr/bin/ssh-keygen` 与只读 `/usr/bin/ssh -G`，仅桩化真正发起 TCP 22 连接的验连命令。
    private func makeConfigurator(
        home: URL? = nil,
        username: String = "tester",
        systemSSHConfigPath: String? = "/etc/ssh/ssh_config",
        sshExitStatus: Int32 = 0,
        sshStderr: String = "",
        echoStdinOnVerify: Bool = true,
        writeKnownHostOnVerify: Bool = true,
        beforeAtomicCommit: CodexLocalSSHConfigurator.CommitHook? = nil,
        afterVerifyBeforeCommit: CodexLocalSSHConfigurator.CommitHook? = nil,
        afterVerifyBeforeDelete: CodexLocalSSHConfigurator.CommitHook? = nil,
        afterFileQuarantineMove: CodexLocalSSHConfigurator.CommitHook? = nil,
        injectMetadataPreservationError: (@Sendable (_ label: String) -> String?)? = nil,
        simulateHardCrashPoint: CodexLocalSSHConfigurator.HardCrashSimulationPoint? = nil,
        beforeVerifySSH: (@Sendable () throws -> Void)? = nil
    ) -> (CodexLocalSSHConfigurator, CommandRecorder) {
        let recorder = CommandRecorder()
        let configurator = CodexLocalSSHConfigurator(
            homeDirectory: home ?? tempHome,
            username: username,
            systemSSHConfigPath: systemSSHConfigPath,
            runCommand: { executable, arguments, timeout, standardInput in
                await recorder.record(executable: executable.path, arguments: arguments)
                if executable.lastPathComponent == "ssh-keygen" {
                    return try await CodexLocalSSHConfigurator.defaultCommandRunner(
                        executable: executable,
                        arguments: arguments,
                        timeout: timeout,
                        standardInput: standardInput
                    )
                }
                if executable.lastPathComponent == "ssh", arguments.first == "-G" {
                    return try await CodexLocalSSHConfigurator.defaultCommandRunner(
                        executable: executable,
                        arguments: arguments,
                        timeout: timeout,
                        standardInput: standardInput
                    )
                }
                try beforeVerifySSH?()
                if sshExitStatus == 0 && writeKnownHostOnVerify,
                   let opt = arguments.first(where: { $0.hasPrefix("UserKnownHostsFile=") }) {
                    let rawPath = String(opt.dropFirst("UserKnownHostsFile=".count))
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    let existing = (try? String(contentsOfFile: rawPath, encoding: .utf8)) ?? ""
                    if existing.isEmpty {
                        try Self.mockVerifiedHostKeyLine.write(toFile: rawPath, atomically: true, encoding: .utf8)
                    }
                }
                let stdout = (sshExitStatus == 0 && echoStdinOnVerify) ? (standardInput ?? Data()) : Data()
                return CommandResult(
                    status: sshExitStatus,
                    stdout: stdout,
                    stderr: Data(sshStderr.utf8)
                )
            },
            beforeAtomicCommit: beforeAtomicCommit,
            afterVerifyBeforeCommit: afterVerifyBeforeCommit,
            afterVerifyBeforeDelete: afterVerifyBeforeDelete,
            afterFileQuarantineMove: afterFileQuarantineMove,
            injectMetadataPreservationError: injectMetadataPreservationError,
            simulateHardCrashPoint: simulateHardCrashPoint
        )
        return (configurator, recorder)
    }

    // MARK: - Core lifecycle

    func testConfigureFromEmptyHomeCreatesScopedKeyAuthorizedKeyConfigAndVerifies() async throws {
        let (configurator, recorder) = makeConfigurator(username: "alice")
        let initial = await configurator.inspect()
        XCTAssertFalse(initial.isManaged)

        try await configurator.configure(verifyConnection: true)

        let status = await configurator.inspect()
        XCTAssertTrue(status.isReady)
        XCTAssertTrue(status.isManaged)
        XCTAssertTrue(status.effectiveLoopbackVerified)
        XCTAssertFalse(status.hasAnyConflict)

        XCTAssertEqual(try posixPermissions(of: configurator.sshDirectory), 0o700)
        XCTAssertEqual(try posixPermissions(of: configurator.mimiSSHDirectory), 0o700)
        XCTAssertEqual(try posixPermissions(of: configurator.mimiConfigURL), 0o600)
        XCTAssertEqual(try posixPermissions(of: configurator.privateKeyURL), 0o600)
        XCTAssertEqual(try posixPermissions(of: configurator.publicKeyURL), 0o600)
        XCTAssertEqual(try posixPermissions(of: configurator.authorizedKeysURL), 0o600)
        XCTAssertEqual(try posixPermissions(of: configurator.sshConfigURL), 0o600)

        let authorized = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
        XCTAssertTrue(authorized.hasPrefix(#"restrict,from="127.0.0.1,::1" ssh-ed25519 "#))
        XCTAssertTrue(authorized.hasSuffix("mimi-codex-local\n"))

        // ~/.ssh/config 只写入最顶部单行带标记 Include（路径加引号），不写内联 Host 块。
        let userConfig = try String(contentsOf: configurator.sshConfigURL, encoding: .utf8)
        XCTAssertEqual(userConfig, CodexLocalSSHConfigurator.managedIncludeLine + "\n")

        // 所有 Mimi 自有 Host 项与选项均隔离在 ~/.ssh/mimi/config 中。
        let mimiConfig = try String(contentsOf: configurator.mimiConfigURL, encoding: .utf8)
        XCTAssertTrue(mimiConfig.contains("Host \(CodexLocalSSHConfigurator.hostAlias)"))
        XCTAssertTrue(mimiConfig.contains("HostName 127.0.0.1"))
        XCTAssertTrue(mimiConfig.contains("AddressFamily inet"))
        XCTAssertTrue(mimiConfig.contains("Port 22"))
        XCTAssertTrue(mimiConfig.contains("User alice"))
        XCTAssertTrue(mimiConfig.contains("HostKeyAlias \(CodexLocalSSHConfigurator.hostAlias)"))
        XCTAssertTrue(mimiConfig.contains("IdentityFile \"\(configurator.privateKeyURL.path)\""))
        XCTAssertTrue(mimiConfig.contains("IdentitiesOnly yes"))
        XCTAssertTrue(mimiConfig.contains("IdentityAgent none"))
        XCTAssertTrue(mimiConfig.contains("PubkeyAuthentication yes"))
        XCTAssertTrue(mimiConfig.contains("PreferredAuthentications publickey"))
        XCTAssertTrue(mimiConfig.contains("ClearAllForwardings yes"))
        XCTAssertTrue(mimiConfig.contains("UserKnownHostsFile \"\(configurator.expectedKnownHostsPath)\""))
        XCTAssertTrue(mimiConfig.contains("GlobalKnownHostsFile none"))
        XCTAssertTrue(mimiConfig.contains("NoHostAuthenticationForLocalhost no"))
        XCTAssertTrue(mimiConfig.contains("ProxyJump none"))
        XCTAssertTrue(mimiConfig.contains("ControlMaster no"))

        // Mimi 目录内独立主机信任文件已创建且为 0600，未触碰 ~/.ssh/known_hosts。
        XCTAssertEqual(configurator.knownHostsURL.deletingLastPathComponent().standardizedFileURL, configurator.mimiSSHDirectory.standardizedFileURL)
        XCTAssertEqual(try posixPermissions(of: configurator.knownHostsURL), 0o600)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.sshDirectory.appendingPathComponent("known_hosts").path))

        // 验证最后一步使用桌面版实际托管别名 mimi-local 验连（非 -F /dev/null 绕过用户与系统配置）。
        let calls = await recorder.calls
        let liveVerifyCalls = calls.filter { $0.executable == "/usr/bin/ssh" && $0.arguments.first != "-G" }
        XCTAssertEqual(liveVerifyCalls.count, 1)
        let verifyArgs = try XCTUnwrap(liveVerifyCalls.first?.arguments)
        XCTAssertFalse(verifyArgs.contains("/dev/null"))
        XCTAssertTrue(verifyArgs.contains("BatchMode=yes"))
        XCTAssertTrue(verifyArgs.contains("PasswordAuthentication=no"))
        XCTAssertTrue(verifyArgs.contains("HostKeyAlias=\(CodexLocalSSHConfigurator.hostAlias)"))
        XCTAssertTrue(verifyArgs.contains("NoHostAuthenticationForLocalhost=no"))
        XCTAssertTrue(verifyArgs.contains(CodexLocalSSHConfigurator.hostAlias))
        XCTAssertEqual(verifyArgs.last, "/bin/cat")
    }

    func testConfigurePreservesExistingConfigWithoutTrailingNewlineCreatesBackupAndIsIdempotent() async throws {
        let (configurator, recorder) = makeConfigurator(username: "bob")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        let originalConfig = "Host prod\n    HostName 10.0.0.5\n    User deploy"
        try originalConfig.write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)
        let originalAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExistingKey existing@host"
        try originalAuth.write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)

        try await configurator.configure(verifyConnection: true)

        let configAfterFirst = try String(contentsOf: configurator.sshConfigURL, encoding: .utf8)
        XCTAssertEqual(configAfterFirst, CodexLocalSSHConfigurator.managedIncludeLine + "\n" + originalConfig)

        let authAfterFirst = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
        let authLines = authAfterFirst.components(separatedBy: .newlines).filter { !$0.isEmpty }
        XCTAssertEqual(authLines.count, 2)
        XCTAssertEqual(authLines[0], originalAuth)
        XCTAssertTrue(authLines[1].hasPrefix(#"restrict,from="127.0.0.1,::1" ssh-ed25519 "#))

        var privStatFirst = stat()
        XCTAssertEqual(Darwin.lstat(configurator.privateKeyURL.path, &privStatFirst), 0)
        let privDataFirst = try Data(contentsOf: configurator.privateKeyURL)

        // 第二次运行保持只读校验幂等，不重复追加公钥或 Include 行，也不重生成/轮换密钥，更不产生额外私钥临时副本。
        try await configurator.configure(verifyConnection: true)
        XCTAssertEqual(try String(contentsOf: configurator.sshConfigURL, encoding: .utf8), configAfterFirst)
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), authAfterFirst)
        var privStatSecond = stat()
        XCTAssertEqual(Darwin.lstat(configurator.privateKeyURL.path, &privStatSecond), 0)
        XCTAssertEqual(privStatSecond.st_ino, privStatFirst.st_ino, "再次配置不得重生成或轮换密钥")
        XCTAssertEqual(try Data(contentsOf: configurator.privateKeyURL), privDataFirst)
        let calls = await recorder.calls
        let keyCreateCalls = calls.filter {
            $0.executable == "/usr/bin/ssh-keygen" && $0.arguments.contains("-t")
        }
        XCTAssertEqual(keyCreateCalls.count, 1, "首次配置仅应调用一次 ssh-keygen -t ed25519，再次配置不得重生成或轮换密钥")
        let keyDeriveCalls = calls.filter {
            $0.executable == "/usr/bin/ssh-keygen" && $0.arguments.contains("-y")
        }
        for deriveCall in keyDeriveCalls {
            if let fIndex = deriveCall.arguments.firstIndex(of: "-f"), fIndex + 1 < deriveCall.arguments.count {
                XCTAssertTrue(
                    deriveCall.arguments[fIndex + 1].hasPrefix(configurator.mimiSSHDirectory.path + "/"),
                    "ssh-keygen -y 必须直接读取 ~/.ssh/mimi/ 内密钥，不得写入临时私钥副本：\(deriveCall.arguments)"
                )
            }
        }
    }

    func testConfigureRefusesConflictingUnmanagedHostAliasWithoutTouchingExistingFiles() async throws {
        let (configurator, _) = makeConfigurator(username: "carol")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        let customConfig = "Host mimi-local\n    HostName 192.168.1.99\n"
        try customConfig.write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)

        let inspected = await configurator.inspect()
        XCTAssertTrue(inspected.hasConflictingHostAlias)
        XCTAssertFalse(inspected.isReady)

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("已有自定义 mimi-local 时必须拒绝覆盖")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            XCTAssertEqual(error, .conflictingHostAlias("mimi-local"))
        }

        XCTAssertEqual(try String(contentsOf: configurator.sshConfigURL, encoding: .utf8), customConfig)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.privateKeyURL.path))
    }

    func testConfigureRefusesCorruptedManagedMarkers() async throws {
        let (configurator, _) = makeConfigurator(username: "dave")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        let broken = "Include \"~/.ssh/mimi/broken\" \(CodexLocalSSHConfigurator.managedIncludeMarker)\n"
        try broken.write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("标记行被破坏时必须拒绝修改")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            XCTAssertEqual(error, .invalidManagedBlock)
        }
    }

    func testConfigureReportsVerificationFailureClearly() async throws {
        let (configurator, _) = makeConfigurator(
            username: "erin",
            sshExitStatus: 255,
            sshStderr: "ssh: connect to host 127.0.0.1 port 22: Connection refused"
        )

        do {
            try await configurator.configure(verifyConnection: true)
            XCTFail("22 端口拒绝连接时必须报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .verificationFailed(let detail) = error else {
                return XCTFail("期望 verificationFailed，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("远程登录"))
        }
    }

    func testRemoveCleanlyRevertsManagedBlockAuthorizedKeyAndDedicatedKey() async throws {
        let (configurator, _) = makeConfigurator(username: "frank")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        let originalConfig = "Host work\n    HostName 10.1.2.3\n"
        let originalAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeepMe keep@host\n"
        try originalConfig.write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)
        try originalAuth.write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)

        try await configurator.configure(verifyConnection: true)
        let readyBeforeRemove = await configurator.inspect().isReady
        XCTAssertTrue(readyBeforeRemove)

        try await configurator.remove()

        let after = await configurator.inspect()
        XCTAssertFalse(after.isManaged)
        XCTAssertFalse(after.isReady)
        XCTAssertEqual(try String(contentsOf: configurator.sshConfigURL, encoding: .utf8), originalConfig)
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), originalAuth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.publicKeyURL.path))
    }

    // MARK: - P1-1: Key Ownership & Fingerprint Verification

    func testP1_1RefusesUnknownPrivateKeyOnlyWithoutDeletingIt() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.mimiSSHDirectory, withIntermediateDirectories: true)
        let sentinelPrivate = Data("USER-PRIVATE-KEY-DO-NOT-DELETE".utf8)
        try sentinelPrivate.write(to: configurator.privateKeyURL)

        let inspected = await configurator.inspect()
        XCTAssertTrue(inspected.hasConflictingKeyFiles)
        XCTAssertFalse(inspected.isReady)

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("仅有未知私钥时不得删除并应报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingKeyFiles = error else {
                return XCTFail("期望 conflictingKeyFiles，实际：\(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: configurator.privateKeyURL), sentinelPrivate)
    }

    func testP1_1RefusesCompleteUserOwnedKeyPairWithSameFilename() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.mimiSSHDirectory, withIntermediateDirectories: true)
        try await generateRawEd25519Key(at: configurator.privateKeyURL, comment: "user-personal-key")
        let originalPrivate = try Data(contentsOf: configurator.privateKeyURL)
        let originalPublic = try Data(contentsOf: configurator.publicKeyURL)

        let inspected = await configurator.inspect()
        XCTAssertTrue(inspected.hasConflictingKeyFiles)
        XCTAssertFalse(inspected.keyExists)
        XCTAssertFalse(inspected.isReady)

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("完整用户同名密钥不应被 Mimi 直接接管")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingKeyFiles = error else {
                return XCTFail("期望 conflictingKeyFiles，实际：\(error)")
            }
        }

        // 撤销也不得删除未确认归属的同名密钥。
        do {
            try await configurator.remove()
            XCTFail("撤销遇到无归属同名密钥时应报错并保留文件")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingKeyFiles = error else {
                return XCTFail("期望 conflictingKeyFiles，实际：\(error)")
            }
        }

        XCTAssertEqual(try Data(contentsOf: configurator.privateKeyURL), originalPrivate)
        XCTAssertEqual(try Data(contentsOf: configurator.publicKeyURL), originalPublic)
    }

    func testP1_1DetectsReplacedKeyFileDuringInspectConfigureAndRemove() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try await configurator.configure(verifyConnection: false)
        let originalAuthEntry = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)

        // 用户用自己的另一把密钥替换了同名私钥。
        let replacementDir = tempHome.appendingPathComponent("replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: replacementDir, withIntermediateDirectories: true)
        let replacementPriv = replacementDir.appendingPathComponent("new_key")
        try await generateRawEd25519Key(at: replacementPriv, comment: "replaced-by-user")
        let replacementData = try Data(contentsOf: replacementPriv)
        try FileManager.default.removeItem(at: configurator.privateKeyURL)
        try replacementData.write(to: configurator.privateKeyURL)
        _ = Darwin.chmod(configurator.privateKeyURL.path, 0o600)

        let inspected = await configurator.inspect()
        XCTAssertTrue(inspected.hasConflictingKeyFiles)
        XCTAssertFalse(inspected.keyExists)
        XCTAssertFalse(inspected.isReady)

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("密钥被替换后必须停止")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingKeyFiles = error else {
                return XCTFail("期望 conflictingKeyFiles，实际：\(error)")
            }
        }

        // remove 时：已被替换的私钥必须原样保留，已核验归属的公钥、授权行与 config 托管块应撤销，并报告密钥冲突。
        do {
            try await configurator.remove()
            XCTFail("被替换的私钥应报错并保留")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingKeyFiles = error else {
                return XCTFail("期望 conflictingKeyFiles，实际：\(error)")
            }
        }

        XCTAssertEqual(try Data(contentsOf: configurator.privateKeyURL), replacementData, "用户替换后的私钥绝不能被删")
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.publicKeyURL.path), "原属 Mimi 的公钥应已清理")
        let authAfterRemove = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
        XCTAssertNotEqual(authAfterRemove, originalAuthEntry)
        XCTAssertTrue(authAfterRemove.isEmpty)
    }

    func testP1_1RefusesMissingPublicKeyOnExistingConfigWithoutRotatingOrRewriting() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try await configurator.configure(verifyConnection: false)

        try FileManager.default.removeItem(at: configurator.publicKeyURL)
        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("已有配置缺失公钥时只做校验并拒绝，不得自动重建或轮换密钥")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingKeyFiles {
            // 预期
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.publicKeyURL.path))
        let inspected = await configurator.inspect()
        XCTAssertTrue(inspected.isManaged)
        XCTAssertFalse(inspected.isReady)
    }

    // MARK: - P1-2: Structural authorized_keys Parsing, Scoping, Deduplication & Safe Removal

    func testP1_2RejectsUnrestrictedAndNonLoopbackSamePublicKeyAndPreservesUserLinesOnRemove() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try await configurator.configure(verifyConnection: false)
        let pubBody = try XCTUnwrap(
            CodexLocalSSHConfigurator.extractPublicKeyBody(
                from: try String(contentsOf: configurator.publicKeyURL, encoding: .utf8)
            )
        )

        // 1. 追加一条没有 from= 限制的同公钥授权行 -> 必须报告冲突，不得误判就绪。
        let unrestrictedLine = "\(pubBody) user-unrestricted"
        let currentAuth = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
        try (currentAuth + unrestrictedLine + "\n").write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)

        let inspected = await configurator.inspect()
        XCTAssertTrue(inspected.hasConflictingAuthorizedKey)
        XCTAssertFalse(inspected.isReady)

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("存在不受限同公钥授权时必须报告冲突")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingAuthorizedKey = error else {
                return XCTFail("期望 conflictingAuthorizedKey，实际：\(error)")
            }
        }

        // 撤销只删除 Mimi 实际写入的标记行，绝不删除用户自配的同公钥行，并因同公钥仍有残留授权而保留记录并报 conflictingAuthorizedKey。
        do {
            try await configurator.remove()
            XCTFail("同公钥仍有其他有效授权行时，remove 必须保留冲突记录并报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingAuthorizedKey = error else {
                return XCTFail("期望 conflictingAuthorizedKey，实际：\(error)")
            }
        }
        let remaining = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
        XCTAssertEqual(remaining, unrestrictedLine + "\n")
        let managedAfterConflictRemove = await configurator.inspect().isManaged
        XCTAssertTrue(managedAfterConflictRemove, "同公钥残留授权存在时必须保留撤销记录")

        // 用户手工移除该行后，重试 remove() 彻底清空状态。
        try "".write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)
        try await configurator.remove()
        let managedAfterClear = await configurator.inspect().isManaged
        XCTAssertFalse(managedAfterClear)
    }

    func testP1_2HandlesDifferentOptionsMultipleSameKeyLinesAndSimilarComments() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try await configurator.configure(verifyConnection: false)
        let pubBody = try XCTUnwrap(
            CodexLocalSSHConfigurator.extractPublicKeyBody(
                from: try String(contentsOf: configurator.publicKeyURL, encoding: .utf8)
            )
        )
        let managedLine = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
            .trimmingCharacters(in: .newlines)

        // 其他密钥，但在注释与 command= 选项中刻意包含相似文本与 Mimi 公钥文本。
        let otherKeyBody = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherKeyMaterial123456789012345678901234"
        let commentLine = "# \(managedLine)"
        let similarCommentLine = "\(otherKeyBody) restrict,from=\"127.0.0.1,::1\" \(pubBody) mimi-codex-local"
        let similarOptionLine = "from=\"10.0.0.1\",command=\"echo \(pubBody) mimi-codex-local\" \(otherKeyBody) ops"
        let userLoopbackSameKey = "restrict,from=\"127.0.0.1\" \(pubBody) user-local-copy"

        let nonDuplicateCombined = [
            commentLine,
            similarCommentLine,
            similarOptionLine,
            managedLine,
        ].joined(separator: "\n") + "\n"
        try nonDuplicateCombined.write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)

        // 存在相似注释与其他密钥的相似选项（无同公钥重复条目）时，重复 configure 保持只读幂等且保留所有条目。
        try await configurator.configure(verifyConnection: false)
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), nonDuplicateCombined)

        let combined = [
            commentLine,
            similarCommentLine,
            similarOptionLine,
            userLoopbackSameKey,
            managedLine,
        ].joined(separator: "\n") + "\n"
        try combined.write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)

        // 存在同公钥重复条目时，验收校验必须拒绝并保留原文件不覆盖。
        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("托管公钥存在重复授权行时 configure 验收必须拒绝")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingAuthorizedKey {}
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), combined)

        // 测试带 command=、缺少 restrict 或非回环 from= 的同公钥行被识别为冲突。
        let badFromEval = CodexLocalSSHConfigurator.evaluateAuthorizedKeys(
            content: "restrict,from=\"127.0.0.1,10.0.0.9\" \(pubBody) bad\n",
            keyBody: pubBody,
            recordedEntry: managedLine
        )
        XCTAssertTrue(badFromEval.hasConflict)

        let missingRestrictEval = CodexLocalSSHConfigurator.evaluateAuthorizedKeys(
            content: "from=\"127.0.0.1,::1\" \(pubBody) mimi-codex-local\n",
            keyBody: pubBody,
            recordedEntry: managedLine
        )
        XCTAssertTrue(missingRestrictEval.hasConflict)

        let badCommandEval = CodexLocalSSHConfigurator.evaluateAuthorizedKeys(
            content: "restrict,from=\"127.0.0.1\",command=\"/bin/false\" \(pubBody) bad\n",
            keyBody: pubBody,
            recordedEntry: managedLine
        )
        XCTAssertTrue(badCommandEval.hasConflict)

        // remove 只删 Mimi 实际写入的标记行；用户的同公钥行、注释与相似文本行均原样保留，且因同公钥仍有残留授权保留记录并报 conflictingAuthorizedKey。
        do {
            try await configurator.remove()
            XCTFail("存在同公钥多行时，删除 Mimi 标记行后仍须报告残留冲突并保留记录")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingAuthorizedKey = error else {
                return XCTFail("期望 conflictingAuthorizedKey，实际：\(error)")
            }
        }
        let expectedAfterRemove = [
            commentLine,
            similarCommentLine,
            similarOptionLine,
            userLoopbackSameKey,
        ].joined(separator: "\n") + "\n"
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), expectedAfterRemove)
        let managedWithExtraSameKey = await configurator.inspect().isManaged
        XCTAssertTrue(managedWithExtraSameKey)

        // 清理残留同公钥行后，再次 remove 彻底清空状态。
        let withoutUserSameKey = [commentLine, similarCommentLine, similarOptionLine].joined(separator: "\n") + "\n"
        try withoutUserSameKey.write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)
        try await configurator.remove()
        let managedAfterCleanRemove = await configurator.inspect().isManaged
        XCTAssertFalse(managedAfterCleanRemove)

        // 若仅有被外部修改的非 Mimi 标记同公钥行，重配不得复用并清空跟踪记录，必须报错并保留原行与状态。
        let (dedupConfigurator, _) = makeConfigurator(username: "alice")
        try await dedupConfigurator.configure(verifyConnection: false)
        let dedupPubBody = try XCTUnwrap(
            CodexLocalSSHConfigurator.extractPublicKeyBody(
                from: try String(contentsOf: dedupConfigurator.publicKeyURL, encoding: .utf8)
            )
        )
        let customSameKeyOnly = "restrict,from=\"127.0.0.1\" \(dedupPubBody) custom-comment\n"
        try customSameKeyOnly.write(to: dedupConfigurator.authorizedKeysURL, atomically: true, encoding: .utf8)
        do {
            try await dedupConfigurator.configure(verifyConnection: false)
            XCTFail("非 Mimi 标记同公钥行不得被静默复用并丢弃跟踪记录")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingAuthorizedKey = error else {
                return XCTFail("期望 conflictingAuthorizedKey，实际：\(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: dedupConfigurator.authorizedKeysURL, encoding: .utf8), customSameKeyOnly)
        let dedupManaged = await dedupConfigurator.inspect().isManaged
        XCTAssertTrue(dedupManaged)
    }

    func testAuthorizedKeysDoesNotRelaxStrictExistingPermissionsAndDeduplicatesByKeyContent() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        _ = Darwin.chmod(configurator.sshDirectory.path, 0o700)

        let existingAuth = "from=\"10.0.0.2\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeepStrict123456789012345678901234 keep@host"
        try existingAuth.write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(configurator.authorizedKeysURL.path, 0o400)

        try await configurator.configure(verifyConnection: false)

        // 绝不把 0400 的 authorized_keys 放宽到 0600，也不放宽 ~/.ssh；~/.ssh/mimi/ 内所有文件统一 0600。
        XCTAssertEqual(try posixPermissions(of: configurator.authorizedKeysURL), 0o400)
        XCTAssertEqual(try posixPermissions(of: configurator.sshDirectory), 0o700)
        XCTAssertEqual(try posixPermissions(of: configurator.mimiSSHDirectory), 0o700)
        XCTAssertEqual(try posixPermissions(of: configurator.publicKeyURL), 0o600)

        try await configurator.configure(verifyConnection: false)
        XCTAssertEqual(try posixPermissions(of: configurator.publicKeyURL), 0o600)
        XCTAssertEqual(try posixPermissions(of: configurator.authorizedKeysURL), 0o400)

        // 末尾无换行的已有条目必须被正确分行保留，撤销后逐字节恢复且保持 0400。
        let authAfterConfigure = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
        XCTAssertTrue(authAfterConfigure.hasPrefix(existingAuth + "\nrestrict,from=\"127.0.0.1,::1\" "))

        try await configurator.remove()
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), existingAuth)
        XCTAssertEqual(try posixPermissions(of: configurator.authorizedKeysURL), 0o400)
    }

    // MARK: - P1-3: Symlinks, Non-Regular Files, Backup Bytes & Permissions

    func testP1_3RejectsSymlinkConfigWithoutModifyingTargetContentOrPermissions() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)

        let dotfilesDir = tempHome.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfilesDir, withIntermediateDirectories: true)
        let targetConfig = dotfilesDir.appendingPathComponent("ssh_config")
        let targetContent = "Host dotfiles-host\n    HostName 10.10.10.10\n"
        try targetContent.write(to: targetConfig, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(targetConfig.path, 0o644)

        try FileManager.default.createSymbolicLink(at: configurator.sshConfigURL, withDestinationURL: targetConfig)

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("符号链接 ~/.ssh/config 必须被安全拒绝")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .unsafeFileSystemTarget = error else {
                return XCTFail("期望 unsafeFileSystemTarget，实际：\(error)")
            }
        }

        // 链接目标的内容、权限必须原样保持，且不产生损坏的备份文件。
        XCTAssertEqual(try String(contentsOf: targetConfig, encoding: .utf8), targetContent)
        XCTAssertEqual(try posixPermissions(of: targetConfig), 0o644)
        let backups = try FileManager.default.contentsOfDirectory(atPath: configurator.sshDirectory.path)
            .filter { $0.hasPrefix("config.before-mimi.") }
        XCTAssertTrue(backups.isEmpty)
    }

    func testP1_3RejectsSymlinkSSHDirectoryAuthorizedKeysAndNonRegularConfig() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")

        // 1. ~/.ssh 为符号链接
        let realDir = tempHome.appendingPathComponent("real-ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        _ = Darwin.chmod(realDir.path, 0o755)
        try FileManager.default.createSymbolicLink(at: configurator.sshDirectory, withDestinationURL: realDir)

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("符号链接 ~/.ssh 必须被拒绝")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .unsafeFileSystemTarget = error else {
                return XCTFail("期望 unsafeFileSystemTarget，实际：\(error)")
            }
        }
        XCTAssertEqual(try posixPermissions(of: realDir), 0o755)
        try FileManager.default.removeItem(at: configurator.sshDirectory)

        // 2. ~/.ssh/authorized_keys 为符号链接
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        let authTarget = tempHome.appendingPathComponent("external_authorized_keys")
        try "ssh-ed25519 AAAA... ext\n".write(to: authTarget, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(authTarget.path, 0o644)
        try FileManager.default.createSymbolicLink(at: configurator.authorizedKeysURL, withDestinationURL: authTarget)

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("符号链接 authorized_keys 必须被拒绝")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .unsafeFileSystemTarget = error else {
                return XCTFail("期望 unsafeFileSystemTarget，实际：\(error)")
            }
        }
        XCTAssertEqual(try posixPermissions(of: authTarget), 0o644)
        try FileManager.default.removeItem(at: configurator.authorizedKeysURL)

        // 3. ~/.ssh/config 为非常规文件（目录）
        try FileManager.default.createDirectory(at: configurator.sshConfigURL, withIntermediateDirectories: false)
        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("非常规文件 ~/.ssh/config 必须被拒绝")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .unsafeFileSystemTarget = error else {
                return XCTFail("期望 unsafeFileSystemTarget，实际：\(error)")
            }
        }
    }

    // MARK: - P1-4: Real ssh -G Resolution, Precedence Over Host *, Quotes & Include

    func testP1_4OverridesPreexistingHostStarAndPreservesOtherHostsEffectiveSSHConfig() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)

        let existingConfig = """
        ServerAliveInterval 45

        Host *
            User ops
            Port 2222
            ProxyJump bastion.example.com
            ControlMaster auto
            ControlPath ~/.ssh/cm-%r@%h:%p
            RemoteCommand tmux attach

        Host prod
            HostName 10.0.0.5
        """
        try existingConfig.write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)

        let prodBefore = try await configurator.resolveEffectiveSSHConfig(
            configPath: configurator.sshConfigURL.path,
            alias: "prod"
        )
        let otherBefore = try await configurator.resolveEffectiveSSHConfig(
            configPath: configurator.sshConfigURL.path,
            alias: "example.com"
        )

        try await configurator.configure(verifyConnection: false)

        let mimiAfter = try await configurator.resolveEffectiveSSHConfig(
            configPath: configurator.sshConfigURL.path,
            alias: CodexLocalSSHConfigurator.hostAlias
        )
        XCTAssertEqual(mimiAfter.hostname, "127.0.0.1")
        XCTAssertEqual(mimiAfter.port, "22")
        XCTAssertEqual(mimiAfter.user, "alice")
        XCTAssertEqual(mimiAfter.identitiesOnly?.lowercased(), "yes")
        XCTAssertEqual(mimiAfter.identityAgent?.lowercased(), "none")
        XCTAssertEqual(mimiAfter.identityFiles.first, configurator.expectedIdentityFileConfigValue)
        XCTAssertNil(mimiAfter.proxyJump)
        XCTAssertNil(mimiAfter.proxyCommand)
        XCTAssertEqual(mimiAfter.controlMaster?.lowercased(), "false")
        XCTAssertNil(mimiAfter.controlPath)
        XCTAssertNil(mimiAfter.remoteCommand)

        // 修改前后其他主机的有效选项必须完全一致（顶层指令也没有被吞进 Host mimi-local）。
        let prodAfter = try await configurator.resolveEffectiveSSHConfig(
            configPath: configurator.sshConfigURL.path,
            alias: "prod"
        )
        let otherAfter = try await configurator.resolveEffectiveSSHConfig(
            configPath: configurator.sshConfigURL.path,
            alias: "example.com"
        )
        XCTAssertEqual(prodAfter, prodBefore)
        XCTAssertEqual(otherAfter, otherBefore)

        // 撤销后恢复原始配置字节。
        try await configurator.remove()
        XCTAssertEqual(try String(contentsOf: configurator.sshConfigURL, encoding: .utf8), existingConfig)
    }

    func testP1_4DetectsQuotedHostAliasIncludedHostAliasAndMatchHostConflicts() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)

        // 1. 带引号的 Host "mimi-local"
        try "Host \"mimi-local\"\n    HostName 203.0.113.10\n"
            .write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)
        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("带引号的 Host \"mimi-local\" 必须判为冲突")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            XCTAssertEqual(error, .conflictingHostAlias("mimi-local"))
        }

        // 2. Include 子文件中的 Host mimi-local
        let confDir = configurator.sshDirectory.appendingPathComponent("conf.d", isDirectory: true)
        try FileManager.default.createDirectory(at: confDir, withIntermediateDirectories: true)
        try "Host mimi-local\n    HostName 198.51.100.7\n"
            .write(to: confDir.appendingPathComponent("custom.conf"), atomically: true, encoding: .utf8)
        try "Include conf.d/*.conf\nHost work\n    HostName 10.0.0.9\n"
            .write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)

        let inspectedInclude = await configurator.inspect()
        XCTAssertTrue(inspectedInclude.hasConflictingHostAlias)
        XCTAssertFalse(inspectedInclude.isReady)

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("Include 中的 Host mimi-local 必须判为冲突")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            XCTAssertEqual(error, .conflictingHostAlias("mimi-local"))
        }

        // 3. Match host mimi-local
        try "Match host mimi-local\n    HostName 198.51.100.8\n"
            .write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)
        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("Match host mimi-local 必须判为冲突")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            XCTAssertEqual(error, .conflictingHostAlias("mimi-local"))
        }
    }

    // MARK: - P1-6: Concurrency Serialization, Mid-way Rollback, External Edit & Corrupted Remove

    func testP1_6ConcurrentConfigureCallsAreSerializedAndIdempotent() async throws {
        let (configurator, recorder) = makeConfigurator(username: "alice")

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try await configurator.configure(verifyConnection: true)
                }
            }
            try await group.waitForAll()
        }

        let inspected = await configurator.inspect()
        XCTAssertTrue(inspected.isReady)

        let authLines = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
            .split(separator: "\n")
        XCTAssertEqual(authLines.count, 1, "并发调用不得重复写入多条授权行")

        let calls = await recorder.calls
        let keyCreateCalls = calls.filter {
            $0.executable == "/usr/bin/ssh-keygen" && $0.arguments.contains("-t")
        }
        XCTAssertEqual(keyCreateCalls.count, 1, "4 次并发调用串行化后仅应调用一次 ssh-keygen -t ed25519 生成密钥")
        for call in calls where call.executable == "/usr/bin/ssh-keygen" {
            if let fIndex = call.arguments.firstIndex(of: "-f"), fIndex + 1 < call.arguments.count {
                XCTAssertTrue(
                    call.arguments[fIndex + 1].hasPrefix(configurator.mimiSSHDirectory.path + "/"),
                    "ssh-keygen 目标路径必须位于 ~/.ssh/mimi/ 内，不得写入额外临时私钥副本：\(call.arguments)"
                )
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: configurator.privateKeyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: configurator.publicKeyURL.path))
    }

    func testP1_6SecondWriteFailureRollsBackFirstWriteAndGeneratedKeys() async throws {
        try FileManager.default.createDirectory(
            at: tempHome.appendingPathComponent(".ssh", isDirectory: true),
            withIntermediateDirectories: true
        )
        let originalConfig = "Host keep\n    HostName 10.2.3.4\n"
        let originalAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUserKeep12345678901234567890123456789 keep@host\n"
        let sshDir = tempHome.appendingPathComponent(".ssh", isDirectory: true)
        let configURL = sshDir.appendingPathComponent("config")
        let authURL = sshDir.appendingPathComponent("authorized_keys")
        try originalConfig.write(to: configURL, atomically: true, encoding: .utf8)
        try originalAuth.write(to: authURL, atomically: true, encoding: .utf8)

        let (configurator, _) = makeConfigurator(
            username: "alice",
            beforeAtomicCommit: { targetURL in
                if targetURL.lastPathComponent == "authorized_keys" {
                    throw CodexLocalSSHConfigurator.ConfigError.fileOperationFailed("模拟第二次写入失败")
                }
            }
        )

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("第二次写入失败必须抛出错误")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            XCTAssertEqual(error, .fileOperationFailed("模拟第二次写入失败"))
        }

        // 第一次写入的 ~/.ssh/config 与新建密钥必须已完整回滚，且 authorized_keys 保持原样。
        XCTAssertEqual(try String(contentsOf: configurator.sshConfigURL, encoding: .utf8), originalConfig)
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), originalAuth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.publicKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.stateFileURL.path))
    }

    func testP1_6ExternalEditBeforeCommitAbortsWithoutOverwritingAndRollsBack() async throws {
        let sshDir = tempHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        let originalConfig = "Host keep\n    HostName 10.2.3.4\n"
        let originalAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUserKeep12345678901234567890123456789 keep@host\n"
        let externalAuthEdit = originalAuth + "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExternalEdit123456789012345678901234 ext@host\n"
        try originalConfig.write(to: sshDir.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try originalAuth.write(to: sshDir.appendingPathComponent("authorized_keys"), atomically: true, encoding: .utf8)

        let (configurator, _) = makeConfigurator(
            username: "alice",
            beforeAtomicCommit: { targetURL in
                if targetURL.lastPathComponent == "authorized_keys" {
                    // 模拟提交前瞬间其他进程修改了 authorized_keys。
                    try externalAuthEdit.write(to: targetURL, atomically: true, encoding: .utf8)
                }
            }
        )

        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("检测到外部编辑时必须中止")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .concurrentModification = error else {
                return XCTFail("期望 concurrentModification，实际：\(error)")
            }
        }

        // 外部编辑必须被完整保留，Mimi 写入的 config 与新建密钥必须已回滚。
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), externalAuthEdit)
        XCTAssertEqual(try String(contentsOf: configurator.sshConfigURL, encoding: .utf8), originalConfig)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.publicKeyURL.path))
    }

    func testP1_6RemoveStillRevokesAuthorizedKeyAndOwnedKeyWhenConfigMarkersCorrupted() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        let keepAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUserKeep12345678901234567890123456789 keep@host\n"
        try keepAuth.write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)

        try await configurator.configure(verifyConnection: false)

        // 破坏 ~/.ssh/config 的 Mimi Include 标记行。
        let brokenConfig = "Include \"~/.ssh/mimi/broken\" \(CodexLocalSSHConfigurator.managedIncludeMarker)\n"
        try brokenConfig.write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)

        do {
            try await configurator.remove()
            XCTFail("配置标记损坏时仍应向调用方报告 invalidManagedBlock")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            XCTAssertEqual(error, .invalidManagedBlock)
        }

        // 尽管 config 标记损坏，authorized_keys 里的托管授权与 Mimi 专用密钥必须已经撤销！
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), keepAuth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.publicKeyURL.path))
        XCTAssertEqual(try String(contentsOf: configurator.sshConfigURL, encoding: .utf8), brokenConfig)
    }

    // MARK: - P2-1: Byte-for-Byte Round Trip (CRLF, No Trailing Newline, Leading/Trailing Blank Lines)

    func testP2_1ByteForByteRoundTripPreservesCRLFNoTrailingNewlineAndLeadingTrailingBlankLines() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)

        let originalConfig = "\r\n\r\nHost prod\r\n    HostName 10.0.0.5\r\n    User deploy\r\n\r\n# no-trailing-newline"
        let originalAuth = "\r\n# user header\r\nfrom=\"10.0.0.1\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeepOne1234567890123456789012345678 one@host\r\n\r\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeepTwo1234567890123456789012345678 two@host"
        let originalConfigData = Data(originalConfig.utf8)
        let originalAuthData = Data(originalAuth.utf8)

        try originalConfigData.write(to: configurator.sshConfigURL)
        try originalAuthData.write(to: configurator.authorizedKeysURL)

        try await configurator.configure(verifyConnection: false)
        try await configurator.remove()

        XCTAssertEqual(try Data(contentsOf: configurator.sshConfigURL), originalConfigData)
        XCTAssertEqual(try Data(contentsOf: configurator.authorizedKeysURL), originalAuthData)
    }

    // MARK: - Round 2 P1 Regressions

    /// R2 P1-1: authorized_keys 写回失败后，密钥虽已删除，但重试 remove() 不得跳过残留授权，且 inspect().isManaged 保持 true。
    func testR2_P1_1RevokeRetryStillRemovesResidualAuthorizedKeyAfterWriteBackFailure() async throws {
        let (setupConfigurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: setupConfigurator.sshDirectory, withIntermediateDirectories: true)
        let userAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUserStay1234567890123456789012345678 user@host\n"
        try userAuth.write(to: setupConfigurator.authorizedKeysURL, atomically: true, encoding: .utf8)
        try await setupConfigurator.configure(verifyConnection: false)

        // 第一次 remove：authorized_keys 写回失败，但密钥与 config 随后被清理。
        let (failingRemover, _) = makeConfigurator(
            username: "alice",
            beforeAtomicCommit: { targetURL in
                if targetURL.lastPathComponent == "authorized_keys" {
                    throw CodexLocalSSHConfigurator.ConfigError.fileOperationFailed("模拟 authorized_keys 写回失败")
                }
            }
        )
        do {
            try await failingRemover.remove()
            XCTFail("authorized_keys 写回失败必须报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            XCTAssertEqual(error, .fileOperationFailed("模拟 authorized_keys 写回失败"))
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: setupConfigurator.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupConfigurator.publicKeyURL.path))
        let authAfterFirstFail = try String(contentsOf: setupConfigurator.authorizedKeysURL, encoding: .utf8)
        XCTAssertTrue(authAfterFirstFail.contains(CodexLocalSSHConfigurator.keyComment), "写回失败时托管授权仍残留")

        // 此时界面必须保留撤销入口（isManaged == true），且不误报就绪。
        let inspectedMid = await setupConfigurator.inspect()
        XCTAssertTrue(inspectedMid.isManaged, "残留托管授权存在时 isManaged 必须为 true，不能丢失撤销入口")
        XCTAssertTrue(inspectedMid.hasRecordedAuthorizedEntry)
        XCTAssertFalse(inspectedMid.isReady)

        // 第二次重试 remove()：必须成功撤销残留授权并清除状态文件。
        try await setupConfigurator.remove()
        XCTAssertEqual(try String(contentsOf: setupConfigurator.authorizedKeysURL, encoding: .utf8), userAuth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupConfigurator.stateFileURL.path))
        let inspectedAfter = await setupConfigurator.inspect()
        XCTAssertFalse(inspectedAfter.isManaged)
    }

    /// R2 P1-2: CRLF 分行不得漏检注释后的无限制授权、转成 CRLF 的托管行、CRLF 同名 Host 或顶层全局 Port。
    func testR2_P1_2CRLFConflictRevocationAndOtherHostsEffectiveOptions() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)

        // 1. 带首行注释和全局 Port 2222 的 CRLF 配置：配置前后其他主机有效选项必须完全一致（Port 仍是 2222）。
        let crlfGlobalConfig = "# top comment\r\nPort 2222\r\n\r\nHost prod\r\n    HostName 10.0.0.5\r\n"
        try Data(crlfGlobalConfig.utf8).write(to: configurator.sshConfigURL)

        let prodBefore = try await configurator.resolveEffectiveSSHConfig(configPath: configurator.sshConfigURL.path, alias: "prod")
        let otherBefore = try await configurator.resolveEffectiveSSHConfig(configPath: configurator.sshConfigURL.path, alias: "example.com")
        XCTAssertEqual(prodBefore.port, "2222")
        XCTAssertEqual(otherBefore.port, "2222")

        try await configurator.configure(verifyConnection: false)

        let prodAfter = try await configurator.resolveEffectiveSSHConfig(configPath: configurator.sshConfigURL.path, alias: "prod")
        let otherAfter = try await configurator.resolveEffectiveSSHConfig(configPath: configurator.sshConfigURL.path, alias: "example.com")
        XCTAssertEqual(prodAfter, prodBefore, "CRLF 配置含首行注释和顶层 Port 时，无关主机有效选项绝不能变")
        XCTAssertEqual(otherAfter, otherBefore)

        // 2. 将 authorized_keys 转为 CRLF，并在注释后追加同公钥无限制授权 -> 必须检出冲突。
        let pubBody = try XCTUnwrap(
            CodexLocalSSHConfigurator.extractPublicKeyBody(
                from: try String(contentsOf: configurator.publicKeyURL, encoding: .utf8)
            )
        )
        let managedAuthLine = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
            .trimmingCharacters(in: .newlines)
        let crlfAuthWithConflict = "# comment\r\n\(pubBody) unrestricted-after-comment\r\n\(managedAuthLine)\r\n"
        try Data(crlfAuthWithConflict.utf8).write(to: configurator.authorizedKeysURL)

        let conflictInspect = await configurator.inspect()
        XCTAssertTrue(conflictInspect.hasConflictingAuthorizedKey, "CRLF 注释后的同公钥无限制授权不得漏检")
        XCTAssertFalse(conflictInspect.isReady)
        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("CRLF 无限制同公钥授权必须报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingAuthorizedKey = error else {
                return XCTFail("期望 conflictingAuthorizedKey，实际：\(error)")
            }
        }

        // 3. 转成 CRLF 的托管授权行在 remove() 时必须被精准移除，同时保留用户 CRLF 行与原始 CRLF config；因同公钥无限制行仍在，remove 报告残留冲突。
        do {
            try await configurator.remove()
            XCTFail("同公钥仍有无限制授权行时，remove 必须报告残留冲突并保留记录")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingAuthorizedKey = error else {
                return XCTFail("期望 conflictingAuthorizedKey，实际：\(error)")
            }
        }
        XCTAssertEqual(
            try Data(contentsOf: configurator.authorizedKeysURL),
            Data("# comment\r\n\(pubBody) unrestricted-after-comment\r\n".utf8),
            "CRLF 托管授权行必须被撤销，其余 CRLF 行逐字节保留"
        )
        XCTAssertEqual(try Data(contentsOf: configurator.sshConfigURL), Data(crlfGlobalConfig.utf8))
        try Data("# comment\r\n".utf8).write(to: configurator.authorizedKeysURL)
        try await configurator.remove()

        // 4. CRLF 配置中注释后的同名 Host mimi-local 必须被检出冲突。
        let crlfAliasConflict = "# leading comment\r\nHost mimi-local\r\n    HostName 198.51.100.42\r\n"
        try Data(crlfAliasConflict.utf8).write(to: configurator.sshConfigURL)
        let aliasInspect = await configurator.inspect()
        XCTAssertTrue(aliasInspect.hasConflictingHostAlias, "CRLF 注释后的同名 Host 不得漏检")
        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("CRLF 同名 Host 必须判为冲突")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            XCTAssertEqual(error, .conflictingHostAlias("mimi-local"))
        }
    }

    /// R2 P1-3: 密钥在独占临时目录生成并逐个禁止覆盖发布；发布 .pub 遇同名文件时保留原文件并回滚刚发布的私钥；删除前快照变化时保留文件。
    func testR2_P1_3KeyPublishNoOverwriteRollbackAndDeleteSnapshotGuard() async throws {
        // 1. 发布 .pub 前瞬间出现同名用户公钥 -> 拒绝覆盖且回滚已发布的私钥。
        let userPubSentinel = Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUserPubSentinel123456789012345678901234 user-pub\n".utf8)
        let (racyConfig, _) = makeConfigurator(
            username: "alice",
            beforeAtomicCommit: { targetURL in
                if targetURL.lastPathComponent == "\(CodexLocalSSHConfigurator.keyFileName).pub" {
                    try userPubSentinel.write(to: targetURL)
                }
            }
        )
        do {
            try await racyConfig.configure(verifyConnection: false)
            XCTFail("发布 .pub 时出现同名文件必须报错且不得覆盖")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingKeyFiles = error else {
                return XCTFail("期望 conflictingKeyFiles，实际：\(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: racyConfig.publicKeyURL), userPubSentinel, "并发出现的 .pub 绝不能被覆盖")
        XCTAssertFalse(FileManager.default.fileExists(atPath: racyConfig.privateKeyURL.path), "刚发布的私钥必须随回滚清理")
        XCTAssertFalse(FileManager.default.fileExists(atPath: racyConfig.stateFileURL.path))

        // 清理 sentinel 后正常配置，再测试 remove() 异步验指纹后、删除前私钥被替换的竞态。
        try FileManager.default.removeItem(at: racyConfig.publicKeyURL)
        let (normalConfig, _) = makeConfigurator(username: "alice")
        try await normalConfig.configure(verifyConnection: false)

        let replacementSentinel = Data("USER-REPLACED-PRIVATE-KEY-AFTER-VERIFY\n".utf8)
        let (racyRemover, _) = makeConfigurator(
            username: "alice",
            beforeAtomicCommit: { targetURL in
                if targetURL.lastPathComponent == CodexLocalSSHConfigurator.keyFileName {
                    try FileManager.default.removeItem(at: targetURL)
                    try replacementSentinel.write(to: targetURL)
                    _ = Darwin.chmod(targetURL.path, 0o600)
                }
            }
        )
        do {
            try await racyRemover.remove()
            XCTFail("删除前私钥被替换为不同文件时必须中止删除并报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingKeyFiles = error else {
                return XCTFail("期望 conflictingKeyFiles，实际：\(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: normalConfig.privateKeyURL), replacementSentinel, "校验后被替换的同名文件绝不能被误删")
    }

    /// R2 P1-4: 首连验连使用经校验的应用专用主机信任文件，绝不改动 `~/.ssh/known_hosts` 符号链接目标；专用文件为链接时安全拒绝。
    func testR2_P1_4FirstConnectionNeverTouchesSymlinkKnownHostsAndRejectsSymlinkDedicatedFile() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)

        let dotfilesDir = tempHome.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfilesDir, withIntermediateDirectories: true)
        let dotfilesKnownHosts = dotfilesDir.appendingPathComponent("known_hosts")
        let originalKH = "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGitHubHostKey\n"
        try originalKH.write(to: dotfilesKnownHosts, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(dotfilesKnownHosts.path, 0o644)
        let userKnownHosts = configurator.sshDirectory.appendingPathComponent("known_hosts")
        try FileManager.default.createSymbolicLink(at: userKnownHosts, withDestinationURL: dotfilesKnownHosts)

        try await configurator.configure(verifyConnection: true)

        // 用户 dotfiles known_hosts 链接目标内容和权限必须完全原样不变。
        XCTAssertEqual(try String(contentsOf: dotfilesKnownHosts, encoding: .utf8), originalKH)
        XCTAssertEqual(try posixPermissions(of: dotfilesKnownHosts), 0o644)

        // ssh -G 必须解析到应用专用主机信任文件。
        let effective = try await configurator.resolveEffectiveSSHConfig(
            configPath: configurator.sshConfigURL.path,
            alias: CodexLocalSSHConfigurator.hostAlias
        )
        XCTAssertEqual(effective.userKnownHostsFile, configurator.expectedKnownHostsPath)

        // 撤销后清理应用专用主机信任文件。
        try await configurator.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.knownHostsURL.path))

        // 若应用专用主机信任路径本身被替换成符号链接，必须拒绝操作且不改动目标。
        try FileManager.default.createDirectory(
            at: configurator.knownHostsURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: configurator.knownHostsURL, withDestinationURL: dotfilesKnownHosts)
        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("应用专用 known_hosts 为符号链接时必须拒绝")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .unsafeFileSystemTarget = error else {
                return XCTFail("期望 unsafeFileSystemTarget，实际：\(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: dotfilesKnownHosts, encoding: .utf8), originalKH)
        XCTAssertEqual(try posixPermissions(of: dotfilesKnownHosts), 0o644)
    }

    /// R2 P1-5: 桌面版实际解析路径（含后续 Host * 与系统 ssh_config）出现额外 IdentityFile 时必须在写入前停止；Host * 的禁用公钥和转发必须被锁定。
    func testR2_P1_5DetectsExtraIdentityFileInUserAndSystemConfigAndLocksAuthAndForwardings() async throws {
        // 1. 后续 Host * 添加额外 IdentityFile -> 写入前必须停止且不创建任何新文件。
        let (userExtraConfig, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: userExtraConfig.sshDirectory, withIntermediateDirectories: true)
        let extraIdentityConfig = """
        Host *
            IdentityFile ~/.ssh/id_extra
        """
        try extraIdentityConfig.write(to: userExtraConfig.sshConfigURL, atomically: true, encoding: .utf8)

        do {
            try await userExtraConfig.configure(verifyConnection: false)
            XCTFail("后续 Host * 带来额外 IdentityFile 时必须在写入前停止")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .effectiveConfigConflict(let detail) = error else {
                return XCTFail("期望 effectiveConfigConflict，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("IdentityFile"))
        }
        XCTAssertEqual(try String(contentsOf: userExtraConfig.sshConfigURL, encoding: .utf8), extraIdentityConfig)
        XCTAssertFalse(FileManager.default.fileExists(atPath: userExtraConfig.privateKeyURL.path))

        // 2. 系统 ssh_config 添加额外 IdentityFile -> 走桌面版解析路径必须在写入前检出并停止。
        let fakeSysConfig = tempHome.appendingPathComponent("system_ssh_config")
        try "Host *\n    IdentityFile ~/.ssh/system_extra\n".write(to: fakeSysConfig, atomically: true, encoding: .utf8)
        let (sysConflictConfig, _) = makeConfigurator(username: "alice", systemSSHConfigPath: fakeSysConfig.path)
        try FileManager.default.removeItem(at: sysConflictConfig.sshConfigURL)

        do {
            try await sysConflictConfig.configure(verifyConnection: false)
            XCTFail("系统 ssh_config 带来额外 IdentityFile 时必须在写入前停止")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .effectiveConfigConflict = error else {
                return XCTFail("期望 effectiveConfigConflict，实际：\(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: sysConflictConfig.sshConfigURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sysConflictConfig.privateKeyURL.path))

        // 3. 后续 Host * 设置 PubkeyAuthentication no 及各类端口/X11 转发 -> 托管块必须成功锁定且 ssh -G 全部通过。
        let (lockedConfig, _) = makeConfigurator(username: "alice")
        let hostileHostStar = """
        Host *
            PubkeyAuthentication no
            LocalForward 8080 127.0.0.1:80
            RemoteForward 9090 127.0.0.1:90
            DynamicForward 1080
            ForwardX11 yes
            ForwardAgent yes
        """
        try hostileHostStar.write(to: lockedConfig.sshConfigURL, atomically: true, encoding: .utf8)
        try await lockedConfig.configure(verifyConnection: false)

        let effective = try await lockedConfig.resolveEffectiveSSHConfig(
            configPath: lockedConfig.sshConfigURL.path,
            alias: CodexLocalSSHConfigurator.hostAlias
        )
        XCTAssertEqual(effective.identityFiles, [lockedConfig.expectedIdentityFileConfigValue])
        XCTAssertEqual(effective.pubkeyAuthentication?.lowercased(), "true")
        XCTAssertTrue(effective.localForwards.isEmpty)
        XCTAssertTrue(effective.remoteForwards.isEmpty)
        XCTAssertTrue(effective.dynamicForwards.isEmpty)
        XCTAssertEqual(effective.forwardX11?.lowercased(), "no")
        XCTAssertEqual(effective.forwardAgent?.lowercased(), "no")
    }

    /// R2 P1-7: 最终验连失败事务性回滚所有新建文件；更新已有托管块后失败时恢复旧托管块并保留外部编辑。
    func testR2_P1_7FinalVerificationFailureAndUpdatingExistingBlockFailureRollBackTransactionally() async throws {
        // 1. 首次配置在最终验连失败 -> 新密钥、新授权、新配置块、known_hosts 与状态文件必须全部回滚。
        let sshDir = tempHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        let origConfig = "Host work\n    HostName 10.0.0.8\n"
        let origAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOrigKeep1234567890123456789012345678 orig@host\n"
        try origConfig.write(to: sshDir.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try origAuth.write(to: sshDir.appendingPathComponent("authorized_keys"), atomically: true, encoding: .utf8)

        let (failingVerify, _) = makeConfigurator(
            username: "alice",
            sshExitStatus: 255,
            sshStderr: "Permission denied (publickey)."
        )
        do {
            try await failingVerify.configure(verifyConnection: true)
            XCTFail("最终验连失败必须抛出 verificationFailed")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .verificationFailed = error else {
                return XCTFail("期望 verificationFailed，实际：\(error)")
            }
            XCTAssertTrue(error.localizedDescription.contains("已回滚"))
        }

        XCTAssertEqual(try String(contentsOf: failingVerify.sshConfigURL, encoding: .utf8), origConfig, "验连失败后 config 必须完整回滚")
        XCTAssertEqual(try String(contentsOf: failingVerify.authorizedKeysURL, encoding: .utf8), origAuth, "验连失败后不得残留新授权")
        XCTAssertFalse(FileManager.default.fileExists(atPath: failingVerify.privateKeyURL.path), "验连失败后不得残留新私钥")
        XCTAssertFalse(FileManager.default.fileExists(atPath: failingVerify.publicKeyURL.path), "验连失败后不得残留新公钥")
        XCTAssertFalse(FileManager.default.fileExists(atPath: failingVerify.knownHostsURL.path), "验连失败后不得残留新建 known_hosts")
        XCTAssertFalse(FileManager.default.fileExists(atPath: failingVerify.stateFileURL.path), "验连失败后不得残留 state 文件")
    }

    // MARK: - Round 3 P1 & P2 Regressions

    /// R3 P1-1: 独立 known_hosts 变符号链接或 authorized_keys 不可读/不可解码时，inspect 必须保留撤销入口，remove 必须先撤销有效授权再独立报告信任文件错误。
    func testR3_P1_1RevokeAndInspectKeepEntryWhenKnownHostsIsSymlinkOrAuthUnreadable() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        let keepAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeepAlice1234567890123456789012345678 alice@host\n"
        try keepAuth.write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)
        try await configurator.configure(verifyConnection: true)

        // 1. 独立 known_hosts 变成符号链接：inspect 必须标记不安全但保留 isManaged == true；remove 必须先撤销授权、密钥和 config，再报 known_hosts 错误。
        let sentinel = tempHome.appendingPathComponent("sentinel-known-hosts")
        try "KEEP-SENTINEL\n".write(to: sentinel, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: configurator.knownHostsURL)
        try FileManager.default.createSymbolicLink(at: configurator.knownHostsURL, withDestinationURL: sentinel)

        let inspectedWithSymlink = await configurator.inspect()
        XCTAssertTrue(inspectedWithSymlink.hasUnsafeFileSystemState)
        XCTAssertFalse(inspectedWithSymlink.isReady)
        XCTAssertTrue(inspectedWithSymlink.isManaged, "known_hosts 为符号链接时不得隐藏移除入口")
        XCTAssertTrue(inspectedWithSymlink.hasRecordedAuthorizedEntry)

        do {
            try await configurator.remove()
            XCTFail("known_hosts 为符号链接时 remove 必须独立报告 unsafeFileSystemTarget")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .unsafeFileSystemTarget = error else {
                return XCTFail("期望 unsafeFileSystemTarget，实际：\(error)")
            }
        }
        // 关键：在报告 known_hosts 错误前，authorized_keys 里的托管授权、密钥与 config Include 行必须已全部撤销！
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), keepAuth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.publicKeyURL.path))
        XCTAssertEqual(try String(contentsOf: configurator.sshConfigURL, encoding: .utf8), "")
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "KEEP-SENTINEL\n", "不得删除或修改符号链接目标")

        // 2. 清理符号链接后重新配置，然后清理密钥和 config、仅保留 state 与不可解码的 authorized_keys -> inspect 仍须保留撤销入口。
        try FileManager.default.removeItem(at: configurator.knownHostsURL)
        try await configurator.remove()
        try await configurator.configure(verifyConnection: true)
        try FileManager.default.removeItem(at: configurator.privateKeyURL)
        try FileManager.default.removeItem(at: configurator.publicKeyURL)
        try FileManager.default.removeItem(at: configurator.mimiConfigURL)
        try FileManager.default.removeItem(at: configurator.sshConfigURL)
        try FileManager.default.removeItem(at: configurator.knownHostsURL)
        let originalAuthData = try Data(contentsOf: configurator.authorizedKeysURL)
        try Data([0xFF, 0xFE, 0x00]).write(to: configurator.authorizedKeysURL)

        let inspectedBadUTF8 = await configurator.inspect()
        XCTAssertFalse(inspectedBadUTF8.isReady)
        XCTAssertTrue(inspectedBadUTF8.isManaged, "authorized_keys 无法解码但持久化记录仍有托管授权时，不得隐藏移除入口")
        XCTAssertTrue(inspectedBadUTF8.hasRecordedAuthorizedEntry)

        // 恢复可读有效 UTF-8 后再次 remove() 必须彻底撤销。
        try originalAuthData.write(to: configurator.authorizedKeysURL)
        try await configurator.remove()
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), keepAuth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.stateFileURL.path))
    }

    /// R3 P1-3: 最终验连必须绑定到刚核验的冻结快照，并显式固定回环地址、端口、当前用户、专用密钥与专用 known_hosts。
    func testR3_P1_3FinalVerifyBindsToVerifiedSnapshotAndPinsTargetIdentityAndKnownHosts() async throws {
        let (configurator, recorder) = makeConfigurator(username: "alice")
        try await configurator.configure(verifyConnection: true)

        let calls = await recorder.calls
        let verifyCall = try XCTUnwrap(calls.last(where: { $0.executable == "/usr/bin/ssh" && $0.arguments.first != "-G" }))
        let args = verifyCall.arguments
        XCTAssertEqual(args.first, "-F", "最终验连必须绑定到刚核验的冻结快照文件而非重新读取实时 ~/.ssh/config")
        XCTAssertNotEqual(args[1], configurator.sshConfigURL.path, "最终验连应使用独立冻结快照而非实时 ~/.ssh/config")
        XCTAssertTrue(args.contains("-T"))
        XCTAssertTrue(args.contains("HostName=127.0.0.1"))
        XCTAssertTrue(args.contains("Port=22"))
        XCTAssertTrue(args.contains("User=alice"))
        XCTAssertTrue(args.contains("IdentityFile=\"\(configurator.privateKeyURL.path)\""))
        XCTAssertTrue(args.contains("IdentitiesOnly=yes"))
        let ukhArg = try XCTUnwrap(args.first(where: { $0.hasPrefix("UserKnownHostsFile=") }))
        XCTAssertFalse(ukhArg.contains(configurator.expectedKnownHostsPath), "验连必须使用事务内专用信任副本而非实时 known_hosts")
        XCTAssertTrue(args.contains("GlobalKnownHostsFile=none"))
        XCTAssertTrue(args.contains("KnownHostsCommand=none"))
        XCTAssertTrue(args.contains("VerifyHostKeyDNS=no"))
        XCTAssertTrue(args.contains("UpdateHostKeys=no"))
        XCTAssertTrue(args.contains("ProxyJump=none"))
        XCTAssertTrue(args.contains("ProxyCommand=none"))
        XCTAssertEqual(args.last, "/bin/cat")
    }

    /// R3 P1-4: 锁定并校验 StdinNull/RequestTTY/SessionType/ForkAfterAuthentication；双向握手失败必须回滚；系统配置相对 Include 按系统目录解析。
    func testR3_P1_4StdinNullBidirectionalHandshakeAndSystemRelativeInclude() async throws {
        // 1. 后续 Host * 设置 StdinNull yes / RequestTTY force / SessionType none / ForkAfterAuthentication yes -> 托管块必须成功锁定。
        let (lockedConfig, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: lockedConfig.sshDirectory, withIntermediateDirectories: true)
        let hostileTransport = """
        Host *
            StdinNull yes
            RequestTTY force
            SessionType none
            ForkAfterAuthentication yes
        """
        try hostileTransport.write(to: lockedConfig.sshConfigURL, atomically: true, encoding: .utf8)
        try await lockedConfig.configure(verifyConnection: true)

        let effective = try await lockedConfig.resolveEffectiveSSHConfig(
            configPath: lockedConfig.sshConfigURL.path,
            alias: CodexLocalSSHConfigurator.hostAlias
        )
        XCTAssertEqual(effective.stdinNull?.lowercased(), "no")
        XCTAssertEqual(effective.requestTTY?.lowercased(), "auto")
        XCTAssertEqual(effective.sessionType?.lowercased(), "default")
        XCTAssertEqual(effective.forkAfterAuthentication?.lowercased(), "no")

        // 2. 校验函数必须拒绝 StdinNull yes / RequestTTY force / SessionType none / ForkAfterAuthentication yes。
        var broken = effective
        broken.stdinNull = "yes"
        XCTAssertNotNil(CodexLocalSSHConfigurator.validateEffectiveLoopbackConfig(
            broken,
            expectedUser: "alice",
            expectedIdentityFile: lockedConfig.expectedIdentityFileConfigValue,
            expectedKnownHostsFile: lockedConfig.expectedKnownHostsPath
        ))
        broken = effective
        broken.requestTTY = "force"
        XCTAssertNotNil(CodexLocalSSHConfigurator.validateEffectiveLoopbackConfig(
            broken,
            expectedUser: "alice",
            expectedIdentityFile: lockedConfig.expectedIdentityFileConfigValue,
            expectedKnownHostsFile: lockedConfig.expectedKnownHostsPath
        ))
        broken = effective
        broken.sessionType = "none"
        XCTAssertNotNil(CodexLocalSSHConfigurator.validateEffectiveLoopbackConfig(
            broken,
            expectedUser: "alice",
            expectedIdentityFile: lockedConfig.expectedIdentityFileConfigValue,
            expectedKnownHostsFile: lockedConfig.expectedKnownHostsPath
        ))
        broken = effective
        broken.forkAfterAuthentication = "yes"
        XCTAssertNotNil(CodexLocalSSHConfigurator.validateEffectiveLoopbackConfig(
            broken,
            expectedUser: "alice",
            expectedIdentityFile: lockedConfig.expectedIdentityFileConfigValue,
            expectedKnownHostsFile: lockedConfig.expectedKnownHostsPath
        ))

        // 3. 双向代理握手回归：模拟 StdinNull yes（ssh 退出码 0 但 stdout 未回显输入负载）-> 必须判为验证失败并事务回滚。
        try await lockedConfig.remove()
        try? FileManager.default.removeItem(at: lockedConfig.sshConfigURL)
        try? FileManager.default.removeItem(at: lockedConfig.authorizedKeysURL)
        let (stdinNullBrokenVerify, _) = makeConfigurator(username: "alice", sshExitStatus: 0, echoStdinOnVerify: false)
        do {
            try await stdinNullBrokenVerify.configure(verifyConnection: true)
            XCTFail("双向输入输出未回显时必须报 verificationFailed")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .verificationFailed(let detail) = error else {
                return XCTFail("期望 verificationFailed，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("双向"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stdinNullBrokenVerify.privateKeyURL.path), "双向握手失败必须回滚新建密钥")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stdinNullBrokenVerify.authorizedKeysURL.path), "双向握手失败必须回滚新建授权")

        // 4. 系统配置包含相对路径 `Include ssh_config.d/*`（按 /etc/ssh 目录解析而非 ~/.ssh）-> 候选检查必须准确识别其中额外 IdentityFile。
        let fakeEtcSSH = tempHome.appendingPathComponent("fake_etc_ssh", isDirectory: true)
        let fakeEtcSSHD = fakeEtcSSH.appendingPathComponent("ssh_config.d", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeEtcSSHD, withIntermediateDirectories: true)
        let fakeSysConfig = fakeEtcSSH.appendingPathComponent("ssh_config")
        try "Include ssh_config.d/*\n".write(to: fakeSysConfig, atomically: true, encoding: .utf8)
        try "Host *\n    IdentityFile ~/.ssh/system_relative_extra\n".write(
            to: fakeEtcSSHD.appendingPathComponent("10-extra.conf"),
            atomically: true,
            encoding: .utf8
        )
        let (relSysConfig, _) = makeConfigurator(username: "alice", systemSSHConfigPath: fakeSysConfig.path)
        do {
            try await relSysConfig.configure(verifyConnection: false)
            XCTFail("系统配置相对 Include 中的额外 IdentityFile 必须在写入前检出并停止")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .effectiveConfigConflict(let detail) = error else {
                return XCTFail("期望 effectiveConfigConflict，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("IdentityFile"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: relSysConfig.privateKeyURL.path))
    }

    /// R3 P1-6: 回滚必须区分文件不存在与读取失败、逐项记录错误、保留残留授权的可撤销状态，且替换托管块前确认仍是本次写入内容。
    func testR3_P1_6RollbackDistinguishesReadFailureTracksErrorsAndVerifiesManagedBlockBeforeReplacing() async throws {
        // 1. 新建 authorized_keys 在最终验连失败前变为不可读（chmod 000）：绝不能把读取失败误判为不存在并宣称已回滚！
        let authURL = tempHome.appendingPathComponent(".ssh/authorized_keys")
        let (unreadableRollback, _) = makeConfigurator(
            username: "alice",
            sshExitStatus: 255,
            sshStderr: "Connection refused",
            beforeVerifySSH: {
                _ = Darwin.chmod(authURL.path, 0o000)
            }
        )
        do {
            try await unreadableRollback.configure(verifyConnection: true)
            XCTFail("验连与回滚失败必须报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .fileOperationFailed(let detail) = error else {
                return XCTFail("回滚不完整时应抛 fileOperationFailed 明确报告残留，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("未能自动回滚"), "必须明确告知用户存在未回滚项：\(detail)")
            XCTAssertTrue(detail.contains("authorized_keys"))
        }
        // 状态文件必须保留残留授权记录，inspect 必须保留撤销入口；恢复权限后 remove() 必须彻底撤销残留授权！
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadableRollback.stateFileURL.path), "残留授权时必须保留状态文件")
        let inspectedMid = await unreadableRollback.inspect()
        XCTAssertTrue(inspectedMid.isManaged, "回滚残留不可读 authorized_keys 时必须保留撤销入口")
        XCTAssertTrue(inspectedMid.hasRecordedAuthorizedEntry)

        _ = Darwin.chmod(authURL.path, 0o600)
        try await unreadableRollback.remove()
        XCTAssertEqual(try String(contentsOf: authURL, encoding: .utf8), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: unreadableRollback.stateFileURL.path))

        // 2. Phase 4 写回新建的 known_hosts 后，最终状态持久化前 known_hosts 被替换为符号链接 -> 不得静默忽略 known_hosts 回滚失败，也不得动链接目标。
        let freshHome = tempHome.appendingPathComponent("kh-rollback-home", isDirectory: true)
        try FileManager.default.createDirectory(at: freshHome, withIntermediateDirectories: true)
        let sentinel = freshHome.appendingPathComponent("sentinel-kh")
        try "KEEP\n".write(to: sentinel, atomically: true, encoding: .utf8)
        let stateURL = freshHome.appendingPathComponent("Library/Application Support/MimiRemoteMac/codex-local-ssh-state.json")
        let khURL = freshHome.appendingPathComponent(".ssh/mimi/known_hosts")
        let khFailConfigurator = CodexLocalSSHConfigurator(
            homeDirectory: freshHome,
            username: "alice",
            stateFileURL: stateURL,
            runCommand: { executable, arguments, timeout, standardInput in
                if executable.lastPathComponent == "ssh-keygen" || (executable.lastPathComponent == "ssh" && arguments.first == "-G") {
                    return try await CodexLocalSSHConfigurator.defaultCommandRunner(
                        executable: executable,
                        arguments: arguments,
                        timeout: timeout,
                        standardInput: standardInput
                    )
                }
                if let opt = arguments.first(where: { $0.hasPrefix("UserKnownHostsFile=") }) {
                    let rawPath = String(opt.dropFirst("UserKnownHostsFile=".count))
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    try Self.mockVerifiedHostKeyLine.write(toFile: rawPath, atomically: true, encoding: .utf8)
                }
                return CommandResult(status: 0, stdout: standardInput ?? Data(), stderr: Data())
            },
            beforeAtomicCommit: { targetURL in
                if targetURL.lastPathComponent == stateURL.lastPathComponent {
                    // Phase 4 刚提交新建 known_hosts 后、最终写状态前，把 known_hosts 替换为符号链接并触发回滚。
                    try FileManager.default.removeItem(at: khURL)
                    try FileManager.default.createSymbolicLink(at: khURL, withDestinationURL: sentinel)
                    throw CodexLocalSSHConfigurator.ConfigError.fileOperationFailed("模拟最终状态持久化失败")
                }
            }
        )
        do {
            try await khFailConfigurator.configure(verifyConnection: true)
            XCTFail("known_hosts 回滚失败不得静默报告已回滚")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .fileOperationFailed(let detail) = error else {
                return XCTFail("期望 fileOperationFailed 报告 known_hosts 回滚失败，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("known_hosts"))
        }
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "KEEP\n")
    }

    /// R3 P2-1: 原 authorized_keys 无尾换行、追加授权后又被外部转为 CRLF 时，撤销不得留下裸 CR。
    func testR3_P2_1NoTrailingNewlineConvertedToCRLFRevokesWithoutBareCR() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        let originalNoTrailingNewline = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINoNewline12345678901234567890123456 user@host"
        try Data(originalNoTrailingNewline.utf8).write(to: configurator.authorizedKeysURL)

        try await configurator.configure(verifyConnection: false)

        // 外部编辑器将整个文件转换为 CRLF（把 Mimi 追加的前导 LF 转为 \r\n）。
        let lfContent = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
        let crlfContent = lfContent.replacingOccurrences(of: "\n", with: "\r\n")
        try Data(crlfContent.utf8).write(to: configurator.authorizedKeysURL)

        try await configurator.remove()

        let finalData = try Data(contentsOf: configurator.authorizedKeysURL)
        let expectedData = Data((originalNoTrailingNewline + "\r\n").utf8)
        XCTAssertEqual(finalData, expectedData, "无尾换行文件转为 CRLF 后撤销不得剥掉 \\r\\n 的 LF 而残留裸 CR")
        XCTAssertFalse(finalData.last == 0x0D, "绝不能在文件末尾留下裸 CR")
    }

    // MARK: - Round 4 P1 & P2 Structural Regressions

    /// R4 P1-1: ~/.ssh 临时失去目录搜索权限（0600）时，inspect 与 remove 必须区分「无法检查」与「确实缺失」，绝不能清空授权记录或删除状态文件。
    func testR4_P1_1RevokePreservesAuthRecordAndEntryWhenSSHDirLosesSearchPermission() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        let keepAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeepSearchPerm12345678901234567890123 alice@host\n"
        try keepAuth.write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)
        try await configurator.configure(verifyConnection: false)

        // 移除 ~/.ssh 目录搜索权限（0600：对 ~/.ssh 自身的 lstat 仍成功，但访问其内部文件报 EACCES）。
        XCTAssertEqual(Darwin.chmod(configurator.sshDirectory.path, 0o600), 0)
        defer { _ = Darwin.chmod(configurator.sshDirectory.path, 0o700) }

        let inspectedLocked = await configurator.inspect()
        XCTAssertTrue(inspectedLocked.hasUnsafeFileSystemState, "目录不可搜索时必须标记不安全/不可检")
        XCTAssertFalse(inspectedLocked.isReady)
        XCTAssertTrue(inspectedLocked.isManaged, "目录不可搜索但持久化记录仍在时，必须保留撤销入口")
        XCTAssertTrue(inspectedLocked.hasRecordedAuthorizedEntry)

        do {
            try await configurator.remove()
            XCTFail("~/.ssh 不可搜索时 remove 必须报错，绝不能把 EACCES 当成文件不存在并静默成功")
        } catch {
            // 预期抛出文件检查/读取失败错误
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: configurator.stateFileURL.path), "未能确认授权已撤销时绝不能删除状态文件")

        // 恢复 ~/.ssh 搜索权限后：原授权仍在，inspect 仍保留撤销入口，重试 remove() 必须彻底撤销！
        XCTAssertEqual(Darwin.chmod(configurator.sshDirectory.path, 0o700), 0)
        let authBeforeRetry = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
        XCTAssertTrue(authBeforeRetry.contains(CodexLocalSSHConfigurator.keyComment))
        let inspectedRestored = await configurator.inspect()
        XCTAssertTrue(inspectedRestored.isManaged, "恢复权限后撤销重试入口绝不能丢失")
        XCTAssertTrue(inspectedRestored.hasRecordedAuthorizedEntry)

        try await configurator.remove()
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), keepAuth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.stateFileURL.path))
    }

    /// R4 P1-2: 核验后、删除前被原子替换为同名文件时，隔离-核验-删除模型必须拒绝误删并无覆盖恢复替换文件。
    func testR4_P1_2PostVerifySwapNeverDeletesReplacementAndQuarantineRestoresSafely() async throws {
        let (setupConfigurator, _) = makeConfigurator(username: "alice")
        try await setupConfigurator.configure(verifyConnection: false)

        let replacementSentinel = Data("USER-POST-VERIFY-SWAP-SENTINEL\n".utf8)
        let (racyRemover, _) = makeConfigurator(
            username: "alice",
            afterVerifyBeforeDelete: { targetURL in
                if targetURL.lastPathComponent == CodexLocalSSHConfigurator.keyFileName {
                    try FileManager.default.removeItem(at: targetURL)
                    try replacementSentinel.write(to: targetURL)
                    _ = Darwin.chmod(targetURL.path, 0o600)
                }
            }
        )

        do {
            try await racyRemover.remove()
            XCTFail("预核验后被替换为不同文件时必须中止删除并报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingKeyFiles = error else {
                return XCTFail("期望 conflictingKeyFiles，实际：\(error)")
            }
        }

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: setupConfigurator.privateKeyURL.path),
            "核验后被同名替换的文件绝不能被 unlinkat 误删"
        )
        XCTAssertEqual(
            try Data(contentsOf: setupConfigurator.privateKeyURL),
            replacementSentinel,
            "替换文件必须被无覆盖地完整恢复在原路径"
        )
    }

    /// R4 P1-3: 托管块与验连必须禁用 KnownHostsCommand，且验连必须使用事务内信任副本、经归属核验后再写回首次登记的主机密钥。
    func testR4_P1_3VerifyDisablesKnownHostsCommandAndUsesTransactionalKnownHostsCopy() async throws {
        let sshDir = tempHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        let hostileTrustConfig = """
        Host *
            KnownHostsCommand /usr/bin/true
        """
        try hostileTrustConfig.write(to: sshDir.appendingPathComponent("config"), atomically: true, encoding: .utf8)

        let fakeHostKeyLine = "mimi-local ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITxKnownHostsCommitKey1234567890123456789012\n"
        let recorder = CommandRecorder()
        let configurator = CodexLocalSSHConfigurator(
            homeDirectory: tempHome,
            username: "alice",
            runCommand: { executable, arguments, timeout, standardInput in
                await recorder.record(executable: executable.path, arguments: arguments)
                if executable.lastPathComponent == "ssh-keygen" || (executable.lastPathComponent == "ssh" && arguments.first == "-G") {
                    return try await CodexLocalSSHConfigurator.defaultCommandRunner(
                        executable: executable,
                        arguments: arguments,
                        timeout: timeout,
                        standardInput: standardInput
                    )
                }
                // 模拟 ssh 首次验连把主机密钥写入其收到的 UserKnownHostsFile 路径。
                if let opt = arguments.first(where: { $0.hasPrefix("UserKnownHostsFile=") }) {
                    let rawPath = String(opt.dropFirst("UserKnownHostsFile=".count))
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    try fakeHostKeyLine.write(to: URL(fileURLWithPath: rawPath), atomically: true, encoding: .utf8)
                }
                return CommandResult(status: 0, stdout: standardInput ?? Data(), stderr: Data())
            }
        )

        try await configurator.configure(verifyConnection: true)

        // 1. 独立配置必须禁用 KnownHostsCommand 与 NoHostAuthenticationForLocalhost，且 ssh -G 确认未继承 Host * 选项。
        let mimiConfigText = try String(contentsOf: configurator.mimiConfigURL, encoding: .utf8)
        XCTAssertTrue(mimiConfigText.contains("KnownHostsCommand none"), "独立配置必须显式禁用 KnownHostsCommand")
        XCTAssertTrue(mimiConfigText.contains("NoHostAuthenticationForLocalhost no"), "独立配置必须显式禁用 NoHostAuthenticationForLocalhost")

        // 2. 验连参数必须显式禁用 KnownHostsCommand 与 NoHostAuthenticationForLocalhost，且使用事务内副本而非实时 knownHostsURL。
        let calls = await recorder.calls
        let verifyCall = try XCTUnwrap(calls.last(where: { $0.executable == "/usr/bin/ssh" && $0.arguments.first != "-G" }))
        let args = verifyCall.arguments
        XCTAssertTrue(args.contains("KnownHostsCommand=none"), "验连参数必须显式禁用 KnownHostsCommand")
        XCTAssertTrue(args.contains("NoHostAuthenticationForLocalhost=no"), "验连参数必须显式禁用 NoHostAuthenticationForLocalhost")
        let ukhArg = try XCTUnwrap(args.first(where: { $0.hasPrefix("UserKnownHostsFile=") }))
        XCTAssertFalse(
            ukhArg.contains(configurator.expectedKnownHostsPath),
            "验连必须使用事务内的专用信任副本，不得直接打开实时 knownHostsURL：\(ukhArg)"
        )

        // 3. 首次验连写入事务副本的主机密钥必须在归属核验后提交回 ~/.ssh/mimi/known_hosts。
        XCTAssertEqual(
            try String(contentsOf: configurator.knownHostsURL, encoding: .utf8),
            fakeHostKeyLine,
            "事务副本中首次登记的主机密钥必须经归属核验后写回 knownHostsURL"
        )
    }

    /// R4 P1-4: Match command 让桌面代理命令加载额外 IdentityFile/StdinNull 或存在无法忠实冻结的 Include 时，必须明确报错。
    func testR4_P1_4DetectsMatchCommandDesktopProxyDivergenceAndRejectsUnfreezableIncludes() async throws {
        // 1. Match command "*codex*" 仅在桌面版实际代理命令下注入额外 IdentityFile -> 写入前必须检出并拒绝。
        let (matchCmdConfig, _) = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: matchCmdConfig.sshDirectory, withIntermediateDirectories: true)
        let matchCmdText = """
        Match command "*codex*"
            IdentityFile ~/.ssh/match_cmd_extra
        """
        try matchCmdText.write(to: matchCmdConfig.sshConfigURL, atomically: true, encoding: .utf8)
        do {
            try await matchCmdConfig.configure(verifyConnection: false)
            XCTFail("Match command 导致桌面代理命令加载额外 IdentityFile 时必须在写入前停止")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .effectiveConfigConflict(let detail) = error else {
                return XCTFail("期望 effectiveConfigConflict，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("IdentityFile"), "错误信息应指出 IdentityFile 冲突：\(detail)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: matchCmdConfig.privateKeyURL.path))

        // 2. 无法忠实冻结的动态 Include（环境变量 / token）-> 绝不能静默丢弃，必须明确报错。
        let envIncConfigText = "Include ${MIMI_DYNAMIC_SSH_INCLUDE}\n"
        try envIncConfigText.write(to: matchCmdConfig.sshConfigURL, atomically: true, encoding: .utf8)
        do {
            try await matchCmdConfig.configure(verifyConnection: false)
            XCTFail("包含环境变量的无法忠实冻结 Include 必须明确报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .effectiveConfigConflict = error else {
                return XCTFail("期望 effectiveConfigConflict，实际：\(error)")
            }
        }

        // 3. 用户配置 Include 指向符号链接文件（OpenSSH 可读取）-> 绝不能静默丢弃其中额外的 IdentityFile。
        let dotfilesDir = tempHome.appendingPathComponent("dotfiles-inc", isDirectory: true)
        let confD = matchCmdConfig.sshDirectory.appendingPathComponent("conf.d", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfilesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: confD, withIntermediateDirectories: true)
        let dotfileTarget = dotfilesDir.appendingPathComponent("extra.conf")
        try "Host *\n    IdentityFile ~/.ssh/from_symlink_include\n".write(to: dotfileTarget, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: confD.appendingPathComponent("extra.conf"),
            withDestinationURL: dotfileTarget
        )
        try "Include conf.d/*.conf\n".write(to: matchCmdConfig.sshConfigURL, atomically: true, encoding: .utf8)
        do {
            try await matchCmdConfig.configure(verifyConnection: false)
            XCTFail("符号链接 Include 中的额外 IdentityFile 绝不能被静默丢弃")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .effectiveConfigConflict(let detail) = error else {
                return XCTFail("期望 effectiveConfigConflict，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("IdentityFile"), "应检出符号链接 Include 中的额外 IdentityFile：\(detail)")
        }

        // 4. 旧式 127.0.0.1 探测：先放同一夹具的正对照（显式 User alice，任何宿主账户均可稳定通过），再验证负例命中预期的代理差异。
        try "Host 127.0.0.1\n    User alice\n".write(to: matchCmdConfig.sshConfigURL, atomically: true, encoding: .utf8)
        let probePositiveControl = await CodexSharedSetupChecks.probeTarget(
            "127.0.0.1",
            configurator: matchCmdConfig,
            runProbe: { _, _, _, stdin in
                CommandResult(status: 0, stdout: stdin ?? Data(), stderr: Data())
            }
        )
        XCTAssertTrue(probePositiveControl, "同一夹具在无代理差异时正对照必须通过")

        try "Host 127.0.0.1\n    User alice\nMatch command \"*codex*\"\n    StdinNull yes\n"
            .write(to: matchCmdConfig.sshConfigURL, atomically: true, encoding: .utf8)
        let probeRejectedMatchCmd = await CodexSharedSetupChecks.probeTarget(
            "127.0.0.1",
            configurator: matchCmdConfig,
            runProbe: { _, _, _, stdin in
                CommandResult(status: 0, stdout: stdin ?? Data(), stderr: Data())
            }
        )
        XCTAssertFalse(probeRejectedMatchCmd, "旧式 127.0.0.1 探测在 Match command 切断桌面代理 Stdin 时绝不能误报免密就绪")

        try "Host 127.0.0.1\n    User alice\nInclude ${MIMI_UNFREEZABLE_INCLUDE}\n"
            .write(to: matchCmdConfig.sshConfigURL, atomically: true, encoding: .utf8)
        let probeRejectedUnfreezableInc = await CodexSharedSetupChecks.probeTarget(
            "127.0.0.1",
            configurator: matchCmdConfig,
            runProbe: { _, _, _, stdin in
                CommandResult(status: 0, stdout: stdin ?? Data(), stderr: Data())
            }
        )
        XCTAssertFalse(probeRejectedUnfreezableInc, "旧式 127.0.0.1 探测遇到无法忠实冻结的 Include 时绝不能误报免密就绪")
    }

    /// R4 P1-6: 回滚遇到外部改写新增授权行注释时必须按公钥标识检出残留并保留记录；known_hosts 回滚绝不删除同名替换文件或覆盖外部更新。
    func testR4_P1_6RollbackDetectsEditedAddedAuthKeyAndProtectsExternalKnownHosts() async throws {
        // 1. 外部编辑只改了本次新增授权行的注释 -> 精确删除失败，但该公钥仍有效授权，回滚绝不能标记成功或丢弃状态记录！
        let authURL = tempHome.appendingPathComponent(".ssh/authorized_keys")
        let (editedCommentConfig, _) = makeConfigurator(
            username: "alice",
            sshExitStatus: 255,
            sshStderr: "Connection refused",
            beforeVerifySSH: {
                let current = try String(contentsOf: authURL, encoding: .utf8)
                let edited = current.replacingOccurrences(of: CodexLocalSSHConfigurator.keyComment, with: "user-edited-comment")
                try edited.write(to: authURL, atomically: true, encoding: .utf8)
            }
        )
        do {
            try await editedCommentConfig.configure(verifyConnection: true)
            XCTFail("新增授权行注释被外部修改导致未能撤销时，绝不能标记回滚成功")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .fileOperationFailed(let detail) = error else {
                return XCTFail("期望 fileOperationFailed 报告残留授权，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("authorized_keys"), "应明确报告 authorized_keys 残留：\(detail)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: editedCommentConfig.stateFileURL.path), "残留有效授权时绝不能丢弃状态记录")
        let inspectedAfterEdited = await editedCommentConfig.inspect()
        XCTAssertTrue(inspectedAfterEdited.isManaged, "残留授权时必须保留撤销入口")
        XCTAssertTrue(inspectedAfterEdited.hasRecordedAuthorizedEntry)

        // 2. 新建 known_hosts 后在回滚前被替换为同名普通文件 -> 回滚绝不能删除同名替换文件！
        let khReplaceHome = tempHome.appendingPathComponent("kh-ext-replace", isDirectory: true)
        try FileManager.default.createDirectory(at: khReplaceHome, withIntermediateDirectories: true)
        let replaceStateURL = khReplaceHome.appendingPathComponent("Library/Application Support/MimiRemoteMac/codex-local-ssh-state.json")
        let replaceKHURL = khReplaceHome.appendingPathComponent(".ssh/mimi/known_hosts")
        let replacementKHContent = "EXTERNAL-REPLACEMENT-KNOWN-HOSTS-DO-NOT-DELETE\n"

        let khReplaceConfig = CodexLocalSSHConfigurator(
            homeDirectory: khReplaceHome,
            username: "alice",
            stateFileURL: replaceStateURL,
            runCommand: { executable, arguments, timeout, standardInput in
                if executable.lastPathComponent == "ssh-keygen" || (executable.lastPathComponent == "ssh" && arguments.first == "-G") {
                    return try await CodexLocalSSHConfigurator.defaultCommandRunner(
                        executable: executable,
                        arguments: arguments,
                        timeout: timeout,
                        standardInput: standardInput
                    )
                }
                if FileManager.default.fileExists(atPath: replaceKHURL.path) {
                    try FileManager.default.removeItem(at: replaceKHURL)
                }
                try replacementKHContent.write(to: replaceKHURL, atomically: true, encoding: .utf8)
                return CommandResult(status: 255, stdout: Data(), stderr: Data("Connection refused".utf8))
            }
        )
        do {
            try await khReplaceConfig.configure(verifyConnection: true)
            XCTFail("验连失败必须抛错")
        } catch {
            // 预期失败
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: replaceKHURL.path),
            "被外部替换的同名 known_hosts 绝不能被回滚删除"
        )
        XCTAssertEqual(
            try String(contentsOf: replaceKHURL, encoding: .utf8),
            replacementKHContent,
            "同名替换文件的内容必须原样保留"
        )
    }

    /// R4 P2-1: 授权、密钥和配置都已清空，仅独立 known_hosts 清理失败时，必须保留状态与重试入口。
    func testR4_P2_1KnownHostsCleanupFailurePreservesRetryEntry() async throws {
        let (configurator, _) = makeConfigurator(username: "alice")
        try await configurator.configure(verifyConnection: true)

        let sentinel = tempHome.appendingPathComponent("p2-sentinel")
        try "KEEP\n".write(to: sentinel, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: configurator.knownHostsURL)
        try FileManager.default.createSymbolicLink(at: configurator.knownHostsURL, withDestinationURL: sentinel)

        do {
            try await configurator.remove()
            XCTFail("known_hosts 为符号链接时必须报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .unsafeFileSystemTarget = error else {
                return XCTFail("期望 unsafeFileSystemTarget，实际：\(error)")
            }
        }

        // 即使 authorized_keys、密钥与 config 已清理，因 known_hosts 清理失败仍必须保留状态文件与移除重试入口。
        XCTAssertTrue(FileManager.default.fileExists(atPath: configurator.stateFileURL.path), "known_hosts 清理失败时必须保留状态文件")
        let inspectedMid = await configurator.inspect()
        XCTAssertTrue(inspectedMid.isManaged, "known_hosts 单独清理失败时必须保留重试入口")
        XCTAssertTrue(inspectedMid.hasUnsafeFileSystemState)

        // 手动清除异常符号链接后再次 remove() 应彻底清空状态文件。
        try FileManager.default.removeItem(at: configurator.knownHostsURL)
        try await configurator.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.stateFileURL.path))
        let inspectedAfter = await configurator.inspect()
        XCTAssertFalse(inspectedAfter.isManaged)
    }

    func testRollbackAndRestartPreserveSameByteReplacementKeys() async throws {
        let (baseline, _) = makeConfigurator()
        let keys = [baseline.privateKeyURL, baseline.publicKeyURL]
        let originals = keys.map { baseline.homeDirectory.appendingPathComponent($0.lastPathComponent) }
        let (failing, _) = makeConfigurator(beforeAtomicCommit: { url in
            guard url == baseline.mimiConfigURL else { return }
            for (key, original) in zip(keys, originals) {
                try FileManager.default.moveItem(at: key, to: original)
                try Data(contentsOf: original).write(to: key)
            }
            throw CodexLocalSSHConfigurator.ConfigError.fileOperationFailed("模拟密钥发布后配置写入失败")
        })
        do {
            try await failing.configure(verifyConnection: false)
            XCTFail("配置写入失败时应尝试回滚")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed { }

        let state = try XCTUnwrap(baseline.loadManagedState())
        for (key, original) in zip(keys, originals) {
            let recorded = try XCTUnwrap(state.pendingKeyIdentities?[key.lastPathComponent])
            XCTAssertTrue(recorded.matches(try XCTUnwrap(baseline.captureSnapshot(of: original).info)))
            XCTAssertFalse(recorded.matches(try XCTUnwrap(baseline.captureSnapshot(of: key).info)))
            XCTAssertEqual(try Data(contentsOf: key), try Data(contentsOf: original))
        }

        let (restarted, _) = makeConfigurator()
        do {
            try await restarted.remove()
            XCTFail("重启撤销时应报告同字节替换密钥冲突")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingKeyFiles { }
        for (key, original) in zip(keys, originals) {
            XCTAssertEqual(try Data(contentsOf: key), try Data(contentsOf: original))
        }
    }

    func testConcurrentMimiDirectoryPublicationPreservesExternalPermissions() throws {
        let (configurator, _) = makeConfigurator(afterVerifyBeforeCommit: { url in
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            XCTAssertEqual(Darwin.chmod(url.path, 0o755), 0)
        })
        _ = try configurator.ensureSSHDirectory()
        XCTAssertNil(try configurator.ensureMimiSSHDirectory(), "并发创建的目录沿用预建目录语义")
        XCTAssertEqual(try posixPermissions(of: configurator.mimiSSHDirectory), 0o755)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: configurator.sshDirectory.path), ["mimi"])
    }

    func testRemovePreservesSameByteConfigInReplacementMimiDirectoryAndRevokesAuthorization() async throws {
        enum ReplacementTime: String { case beforeRemoval, duringRevocation, beforeDirectoryDeletion }
        for time in [ReplacementTime.beforeRemoval, .duringRevocation, .beforeDirectoryDeletion] {
            let home = tempHome.appendingPathComponent(time.rawValue, isDirectory: true)
            let replacement = home.appendingPathComponent("replacement-mimi", isDirectory: true)
            try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
            let (configurator, _) = makeConfigurator(home: home)
            try await configurator.configure(verifyConnection: false)
            XCTAssertNotNil(try configurator.loadManagedState()?.mimiDirectoryIdentity)
            let directoryOnly = time == .beforeDirectoryDeletion
            let contents = try Data(contentsOf: configurator.mimiConfigURL)
            let replacementItem = directoryOnly ? replacement : replacement.appendingPathComponent("config")
            let publicItem = directoryOnly ? configurator.mimiSSHDirectory : configurator.mimiConfigURL
            if !directoryOnly { try contents.write(to: replacementItem) }
            let expectedInode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: replacementItem.path)[.systemFileNumber] as? NSNumber)

            let trigger = directoryOnly ? configurator.mimiSSHDirectory : configurator.authorizedKeysURL
            let replace: CodexLocalSSHConfigurator.CommitHook = { url in
                guard url == trigger else { return }
                try FileManager.default.moveItem(at: configurator.mimiSSHDirectory, to: home.appendingPathComponent("original-mimi"))
                try FileManager.default.moveItem(at: replacement, to: configurator.mimiSSHDirectory)
            }
            if time == .beforeRemoval { try replace(trigger) }
            let (remover, _) = makeConfigurator(home: home,
                afterVerifyBeforeCommit: time == .duringRevocation ? replace : nil,
                afterVerifyBeforeDelete: directoryOnly ? replace : nil
            )
            do { try await remover.remove() }
            catch CodexLocalSSHConfigurator.ConfigError.concurrentModification where time != .beforeRemoval {}
            let actualInode = try FileManager.default.attributesOfItem(atPath: publicItem.path)[.systemFileNumber] as? NSNumber
            XCTAssertEqual(actualInode, expectedInode, time.rawValue)
            if !directoryOnly { XCTAssertEqual(try Data(contentsOf: publicItem), contents) }
            XCTAssertEqual(try Data(contentsOf: configurator.authorizedKeysURL), Data())
            if time == .beforeRemoval { XCTAssertNil(try configurator.loadManagedState()) }
        }
    }

    func testRemoveRetriesWhenOnlyOwnedMimiDirectoryCleanupFails() async throws {
        for syncFailure in [false, true] {
            let (baseline, _) = makeConfigurator()
            let label = "~/.ssh/mimi"
            _ = try baseline.ensureSSHDirectory()
            let identity = try XCTUnwrap(baseline.ensureMimiSSHDirectory())
            try baseline.saveManagedState(.init(mimiDirectoryIdentity: identity))
            let failing = CodexLocalSSHConfigurator(
                homeDirectory: baseline.homeDirectory,
                simulateUnlinkFailure: { $0 == label && !syncFailure },
                simulateSyncFailure: { $0 == label && $1 == .directory && syncFailure }
            )
            do {
                try await failing.remove()
                XCTFail("仅剩目录时，删除或同步失败也必须报错")
            } catch let error as CodexLocalSSHConfigurator.ConfigError {
                switch (syncFailure, error) {
                case (false, .fileOperationFailed), (true, .committedDirectorySyncFailed): break
                default: XCTFail("意外的目录清理错误：\(error)")
                }
            }
            XCTAssertEqual(try failing.loadManagedState()?.mimiDirectoryIdentity, identity)
            XCTAssertNotNil(try failing.loadManagedState()?.mimiDirectoryQuarantine)
            XCTAssertEqual(FileManager.default.fileExists(atPath: baseline.mimiSSHDirectory.path), !syncFailure)
            try await baseline.remove()
            XCTAssertFalse(FileManager.default.fileExists(atPath: baseline.mimiSSHDirectory.path))
            XCTAssertNil(try baseline.loadManagedState())
        }
    }

    // MARK: - Helpers

    private func generateRawEd25519Key(at url: URL, comment: String) async throws {
        let result = try await CodexLocalSSHConfigurator.defaultCommandRunner(
            executable: URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
            arguments: ["-q", "-t", "ed25519", "-N", "", "-C", comment, "-f", url.path],
            timeout: .seconds(15)
        )
        XCTAssertEqual(result.status, 0, result.stderrText)
    }

    private func posixPermissions(of url: URL) throws -> Int {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return Int(st.st_mode & 0o777)
    }

    // MARK: - PR #1169 r2 Regressions (Raw Byte Xattrs, Quarantine Journal Keep, IgnoreUnknown, Staging Cleanup, Dir Lock)

    func testR2_P1_1PreservesByteDistinctCanonicallyEquivalentXattrsAndCleansUpStagedCopyOnRefusal() async throws {
        let (cfg, _) = makeConfigurator(username: "alice", systemSSHConfigPath: nil)
        try FileManager.default.createDirectory(at: cfg.sshDirectory, withIntermediateDirectories: true)
        _ = Darwin.chmod(cfg.sshDirectory.path, 0o700)

        let originalConfig = "Host prod\n    HostName 10.0.0.5\n"
        try originalConfig.write(to: cfg.sshConfigURL, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(cfg.sshConfigURL.path, 0o600)

        // 两个 Unicode 规范等价但原始 UTF-8 字节不同的扩展属性名（NFC vs NFD）：Swift String 字典会误合并。
        var nfcName: [CChar] = Array("user.mimi.".utf8.map { CChar(bitPattern: $0) }) + [CChar(bitPattern: 0xC3), CChar(bitPattern: 0xA9), 0]
        var nfdName: [CChar] = Array("user.mimi.".utf8.map { CChar(bitPattern: $0) }) + [CChar(bitPattern: 0x65), CChar(bitPattern: 0xCC), CChar(bitPattern: 0x81), 0]
        let nfcVal = Data("value-nfc-only".utf8)
        let nfdVal = Data("value-nfd-only".utf8)

        let rc1: Int32 = nfcVal.withUnsafeBytes { raw in
            nfcName.withUnsafeBufferPointer { nameBuf in
                Darwin.setxattr(cfg.sshConfigURL.path, nameBuf.baseAddress!, raw.baseAddress, raw.count, 0, XATTR_NOFOLLOW)
            }
        }
        let rc2: Int32 = nfdVal.withUnsafeBytes { raw in
            nfdName.withUnsafeBufferPointer { nameBuf in
                Darwin.setxattr(cfg.sshConfigURL.path, nameBuf.baseAddress!, raw.baseAddress, raw.count, 0, XATTR_NOFOLLOW)
            }
        }
        XCTAssertEqual(rc1, 0)
        XCTAssertEqual(rc2, 0)

        func readRawXattr(_ nameBytes: [CChar], at url: URL) -> Data? {
            let sz = nameBytes.withUnsafeBufferPointer { nameBuf in
                Darwin.getxattr(url.path, nameBuf.baseAddress!, nil, 0, 0, XATTR_NOFOLLOW)
            }
            guard sz >= 0 else { return nil }
            var buf = [UInt8](repeating: 0, count: sz)
            let got = nameBytes.withUnsafeBufferPointer { nameBuf in
                Darwin.getxattr(url.path, nameBuf.baseAddress!, &buf, buf.count, 0, XATTR_NOFOLLOW)
            }
            guard got >= 0 else { return nil }
            return Data(buf.prefix(got))
        }

        // 先确认底层文件系统确实分别保存了两条不同字节的 xattr。
        XCTAssertEqual(readRawXattr(nfcName, at: cfg.sshConfigURL), nfcVal)
        XCTAssertEqual(readRawXattr(nfdName, at: cfg.sshConfigURL), nfdVal)

        // 1. configure() 与 remove() 替换文件后，两条字节不同的规范等价 xattr 必须全部完整保留！
        try await cfg.configure(verifyConnection: false)
        XCTAssertEqual(readRawXattr(nfcName, at: cfg.sshConfigURL), nfcVal, "替换后必须完整保留 NFC 扩展属性")
        XCTAssertEqual(readRawXattr(nfdName, at: cfg.sshConfigURL), nfdVal, "替换后必须完整保留 NFD 扩展属性，绝不得被 String 字典合并丢弃")

        try await cfg.remove()
        XCTAssertEqual(readRawXattr(nfcName, at: cfg.sshConfigURL), nfcVal)
        XCTAssertEqual(readRawXattr(nfdName, at: cfg.sshConfigURL), nfdVal)

        // 2. P2-1：元数据无法保留拒绝替换时，暂存目录 .mimi-cas-* 与内部 item 必须彻底清理，不得残留副本！
        let (refusingCfg, _) = makeConfigurator(
            username: "alice",
            systemSSHConfigPath: nil,
            injectMetadataPreservationError: { label in
                label == "~/.ssh/config" ? "模拟元数据保留失败" : nil
            }
        )
        do {
            try await refusingCfg.configure(verifyConnection: false)
            XCTFail("元数据无法保留时必须拒绝替换")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed {}
        let sshEntries = try FileManager.default.contentsOfDirectory(atPath: cfg.sshDirectory.path)
        let leftoverCAS = sshEntries.filter { $0.hasPrefix(".mimi-cas-") }
        XCTAssertTrue(leftoverCAS.isEmpty, "元数据拒绝替换后不得在 ~/.ssh 残留任何 .mimi-cas-* 暂存目录或副本：\(leftoverCAS)")
    }

    func testR2_P1_2KeepsQuarantineJournalWhenVerifyAndRestoreBothFailSoRetryNeverReportsFalseSuccess() async throws {
        let (setupCfg, _) = makeConfigurator(username: "alice", systemSSHConfigPath: nil)
        try await setupCfg.configure(verifyConnection: false)

        // 构造「隔离核验失败 + 恢复原路径也冲突（EEXIST）」：
        // 1) afterVerifyBeforeDelete 修改私钥权限（使隔离核验 snapshotsMatch 失败）；
        // 2) afterFileQuarantineMove 在原路径写入一个占位文件（使 RENAME_EXCL 恢复失败）。
        let targetKeyURL = setupCfg.privateKeyURL
        let (conflictRemover, _) = makeConfigurator(
            username: "alice",
            systemSSHConfigPath: nil,
            afterVerifyBeforeDelete: { url in
                if url == targetKeyURL {
                    _ = Darwin.chmod(url.path, 0o400)
                }
            },
            afterFileQuarantineMove: { qDirURL in
                if qDirURL.deletingLastPathComponent().standardizedFileURL == setupCfg.mimiSSHDirectory.standardizedFileURL {
                    try Data("BLOCKER-AT-ORIGINAL-PATH".utf8).write(to: targetKeyURL)
                }
            }
        )

        do {
            try await conflictRemover.remove()
            XCTFail("核验与恢复均失败时 remove() 必须报错")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingKeyFiles {}

        // 关键断言：隔离账本与密钥归属记录均不得被清除！
        let stateAfterFail = try XCTUnwrap(try setupCfg.loadManagedState())
        let journaled = try XCTUnwrap(stateAfterFail.quarantinedFileArtifacts.first, "核验与恢复均失败时绝不得清除隔离账本")
        XCTAssertEqual(journaled.originalFileName, CodexLocalSSHConfigurator.keyFileName)
        XCTAssertNotNil(stateAfterFail.keyFingerprint, "滞留隔离私钥时不得清除归属指纹")
        let strandedKey = setupCfg.mimiSSHDirectory
            .appendingPathComponent(journaled.quarantineDirectoryName, isDirectory: true)
            .appendingPathComponent("item", isDirectory: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: strandedKey.path))

        // 把原路径占位文件删掉后，若隔离文件已被篡改，重试 remove() 仍必须报错且保留账本，绝不误报成功！
        try FileManager.default.removeItem(at: targetKeyURL)
        let tamperedBytes = Data("TAMPERED-AFTER-STRANDED".utf8)
        _ = Darwin.chmod(strandedKey.path, 0o600)
        try FileManager.default.removeItem(at: strandedKey)
        try tamperedBytes.write(to: strandedKey)

        do {
            try await setupCfg.remove()
            XCTFail("滞留隔离文件与记录指纹不匹配时，重试 remove() 绝不得误报成功")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingKeyFiles {}
        XCTAssertEqual(try Data(contentsOf: strandedKey), tamperedBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: setupCfg.stateFileURL.path), "未成功删除滞留文件时绝不得移除状态文件")
    }

    func testR2_P1_3HonorsIgnoreUnknownForInertDirectivesWhileBlockingDangerousDirectives() async throws {
        let (cfg, _) = makeConfigurator(username: "alice", systemSSHConfigPath: nil)
        try FileManager.default.createDirectory(at: cfg.sshDirectory, withIntermediateDirectories: true)
        _ = Darwin.chmod(cfg.sshDirectory.path, 0o700)

        let markerFile = tempHome.appendingPathComponent("r2-ignoreunknown-marker-\(UUID().uuidString)")
        let extraInclude = cfg.sshDirectory.appendingPathComponent("extra.conf")
        try "Host *\n    User alice\n".write(to: extraInclude, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(extraInclude.path, 0o600)

        // 1. 合法可移植配置：IgnoreUnknown UseKeychain,CustomLinuxOpt 后使用 UseKeychain 与 CustomLinuxOpt，冻结器与 ssh -G 均应通过！
        let portableConfig = """
        IgnoreUnknown UseKeychain,CustomLinuxOpt
        Host 127.0.0.1
            HostName 127.0.0.1
            User alice
            UseKeychain yes
            CustomLinuxOpt enabled
        """
        let frozen = try cfg.materializeEvaluationSSHConfig(userConfigText: portableConfig, includeSystemConfig: false)
        defer { frozen.cleanup() }
        let frozenText = try String(contentsOf: frozen.configFileURL, encoding: .utf8)
        XCTAssertTrue(frozenText.contains("CustomLinuxOpt enabled"), "命中 IgnoreUnknown 的未知指令必须原样保留交由真实 ssh -G 裁决")
        let effective = try await cfg.resolveEffectiveSSHConfig(
            configPath: frozen.configFileURL.path,
            alias: "127.0.0.1",
            includeSystemConfig: false
        )
        XCTAssertEqual(effective.hostname, "127.0.0.1")
        XCTAssertEqual(effective.user, "alice")

        // 1b. 子 Include 声明的 IgnoreUnknown 必须传播回父配置后续指令（与系统 OpenSSH 语义一致）！
        let childIgnoreFile = cfg.sshDirectory.appendingPathComponent("child-ignore.conf")
        try "IgnoreUnknown ChildPropagatedOpt\n".write(to: childIgnoreFile, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(childIgnoreFile.path, 0o600)
        let parentUsingChildIgnore = """
        Include child-ignore.conf
        Host 127.0.0.1
            HostName 127.0.0.1
            User alice
            ChildPropagatedOpt yes
        """
        let frozenChildProp = try cfg.materializeEvaluationSSHConfig(userConfigText: parentUsingChildIgnore, includeSystemConfig: false)
        defer { frozenChildProp.cleanup() }
        let childPropEffective = try await cfg.resolveEffectiveSSHConfig(
            configPath: frozenChildProp.configFileURL.path,
            alias: "127.0.0.1",
            includeSystemConfig: false
        )
        XCTAssertEqual(childPropEffective.hostname, "127.0.0.1")

        // 1c. 非激活 Host 块中的 IgnoreUnknown 不得在真实 ssh -G 中放行其他 Host 块的未知指令！
        let inactiveHostIgnore = """
        Host other-host
            IgnoreUnknown ScopedUnknownOpt
        Host mimi-local
            HostName 127.0.0.1
            User alice
            ScopedUnknownOpt yes
        """
        let frozenScoped = try cfg.materializeEvaluationSSHConfig(userConfigText: inactiveHostIgnore, includeSystemConfig: false)
        defer { frozenScoped.cleanup() }
        do {
            _ = try await cfg.resolveEffectiveSSHConfig(
                configPath: frozenScoped.configFileURL.path,
                alias: "mimi-local",
                includeSystemConfig: false
            )
            XCTFail("非激活 Host 块里的 IgnoreUnknown 不得让 mimi-local 下的未知指令通过 ssh -G")
        } catch CodexLocalSSHConfigurator.ConfigError.effectiveConfigConflict {}

        // 2. IgnoreUnknown 绝不能绕过 Include、Match exec、ProxyCommand，也不能接受 Darwin 方括号字符类或前置/未列出未知指令！
        let blockedConfigs: [(String, String)] = [
            ("IgnoreUnknown cannot bypass Match exec", "IgnoreUnknown Match\nMatch exec \"touch '\(markerFile.path)'\"\n"),
            ("IgnoreUnknown cannot bypass unfreezable Include", "IgnoreUnknown Include\nInclude %h/evil.conf\n"),
            ("unknown before IgnoreUnknown", "CustomLinuxOpt enabled\nIgnoreUnknown CustomLinuxOpt\n"),
            ("unlisted unknown directive", "IgnoreUnknown OtherOpt\nCustomLinuxOpt enabled\n"),
            ("OpenSSH rejects bracket character class", "IgnoreUnknown [a-z]*\nCustomLinuxOpt enabled\n"),
        ]
        for (label, text) in blockedConfigs {
            do {
                let bad = try cfg.materializeEvaluationSSHConfig(userConfigText: text, includeSystemConfig: false)
                bad.cleanup()
                XCTFail("\(label) 必须被拒绝")
            } catch CodexLocalSSHConfigurator.ConfigError.effectiveConfigConflict {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: markerFile.path))
        }

        // IgnoreUnknown ProxyCommand 仍保留 ProxyCommand 给 ssh -G 并在有效配置校验中被拦截。
        let proxyConfig = """
        IgnoreUnknown ProxyCommand
        Host 127.0.0.1
            HostName 127.0.0.1
            User alice
            ProxyCommand nc 198.51.100.1 22
        """
        let frozenProxy = try cfg.materializeEvaluationSSHConfig(userConfigText: proxyConfig, includeSystemConfig: false)
        defer { frozenProxy.cleanup() }
        let proxyEffective = try await cfg.resolveEffectiveSSHConfig(
            configPath: frozenProxy.configFileURL.path,
            alias: "127.0.0.1",
            includeSystemConfig: false
        )
        XCTAssertFalse(CodexLocalSSHConfigurator.isDirectLoopbackConfig(proxyEffective, expectedUser: "alice"))
    }

    func testR2_P2_2DirectorySharedLockSerializesVerifyOnlyRetryWhenLockFileIsAbsent() async throws {
        let (cfg, _) = makeConfigurator(username: "alice", systemSSHConfigPath: nil)
        try await cfg.configure(verifyConnection: false)

        // 删除 .codex-local-ssh.lock，模拟锁文件尚未存在/被清理的场景。
        try? FileManager.default.removeItem(at: cfg.lockFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfg.lockFileURL.path))

        // 模拟另一进程持有状态目录的独占锁 O_EXLOCK（正在写入状态）。
        let stateDir = cfg.stateFileURL.deletingLastPathComponent()
        let writerDirFD = Darwin.open(stateDir.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_EXLOCK | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(writerDirFD, 0, "模拟跨进程写者应能获取状态目录独占锁")

        let finishedFlag = OSAllocatedUnfairLock(initialState: false)
        let verifyTask = Task {
            try await cfg.configure(verifyConnection: false)
            finishedFlag.withLock { $0 = true }
        }

        // 等待 150ms：写者持锁期间，只读校验必须阻塞，绝不能越过并发写者观察半成品！
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(finishedFlag.withLock { $0 }, "锁文件缺失时，只读校验仍须通过状态目录共享锁与跨进程写者串行化")

        // 释放写者目录锁后，只读校验顺利完成且仍不创建锁文件！
        Darwin.close(writerDirFD)
        try await verifyTask.value
        XCTAssertTrue(finishedFlag.withLock { $0 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfg.lockFileURL.path), "只读校验完成后仍不得创建锁文件")
    }

    func testR3_P2_2AnchorLockSerializesVerifyOnlyWhenStateDirectoryIsInitiallyAbsent() async throws {
        let (cfg, _) = makeConfigurator(username: "alice", systemSSHConfigPath: nil)
        let stateDir = cfg.stateFileURL.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: stateDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDir.path), "前置条件：状态目录尚未创建")

        // 模拟跨进程写者在状态目录尚未创建时已持有锚点目录独占锁。
        let anchorFD = Darwin.open(cfg.lockAnchorDirectoryURL.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_EXLOCK | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(anchorFD, 0)

        let finishedFlag = OSAllocatedUnfairLock(initialState: false)
        let task = Task {
            try await cfg.configure(verifyConnection: false)
            finishedFlag.withLock { $0 = true }
        }

        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(finishedFlag.withLock { $0 }, "即使状态目录初始不存在，只读优先流程也必须阻塞等待跨进程锚点独占锁")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateDir.path), "等待锁期间不得提前创建状态目录")

        Darwin.close(anchorFD)
        try await task.value
        XCTAssertTrue(finishedFlag.withLock { $0 })
    }

    func testR3_P1_RollbackPreservesConcurrentlyChmoddedNewAuthAndByteExactCRAndBOM() async throws {
        // 1. 新建 authorized_keys 在验连失败回滚前被外部改为 0640：必须剥离托管行并保留空文件与 0640 权限（绝不删除）。
        let authURL = tempHome.appendingPathComponent(".ssh/authorized_keys")
        let (chmodCfg, _) = makeConfigurator(
            username: "alice",
            systemSSHConfigPath: nil,
            sshExitStatus: 255,
            sshStderr: "Connection refused",
            beforeVerifySSH: {
                _ = Darwin.chmod(authURL.path, 0o640)
            }
        )
        do {
            try await chmodCfg.configure(verifyConnection: true)
            XCTFail("验连失败必须触发回滚并抛出错误")
        } catch CodexLocalSSHConfigurator.ConfigError.verificationFailed {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: authURL.path), "外部已改权为 0640 的新建 authorized_keys 回滚时不得删除")
        XCTAssertEqual(try Data(contentsOf: authURL), Data(), "托管公钥行必须已从 authorized_keys 中剥离")
        var st = stat()
        XCTAssertEqual(Darwin.lstat(authURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o640, "外部修改的 0640 权限必须被保留")

        // 2. 原有 authorized_keys 含 UTF-8 BOM 与尾裸 CR，且外部仅改权为 0640：回滚必须同时保留 0640 与逐字节原始 BOM + 尾裸 CR！
        let bomHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimi-r3-bom-cr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: bomHome.appendingPathComponent(".ssh", isDirectory: true), withIntermediateDirectories: true)
        _ = Darwin.chmod(bomHome.appendingPathComponent(".ssh").path, 0o700)
        defer { try? FileManager.default.removeItem(at: bomHome) }

        let origAuthBytes = Data([0xEF, 0xBB, 0xBF]) + Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockExistingUserKey123456789012345678901234567890 user@mac\r".utf8)
        let origConfigBytes = Data("Host prod\r\n    HostName 10.0.0.5\r".utf8)
        let bomAuthURL = bomHome.appendingPathComponent(".ssh/authorized_keys")
        let bomConfigURL = bomHome.appendingPathComponent(".ssh/config")
        try origAuthBytes.write(to: bomAuthURL)
        try origConfigBytes.write(to: bomConfigURL)
        _ = Darwin.chmod(bomAuthURL.path, 0o600)
        _ = Darwin.chmod(bomConfigURL.path, 0o600)

        let bomCfg = CodexLocalSSHConfigurator(
            homeDirectory: bomHome,
            username: "alice",
            systemSSHConfigPath: nil,
            runCommand: { executable, arguments, timeout, stdinData in
                if executable.path == "/usr/bin/ssh", arguments.first != "-G" {
                    // 外部仅修改权限为 0640（字节未变）
                    _ = Darwin.chmod(bomAuthURL.path, 0o640)
                    _ = Darwin.chmod(bomConfigURL.path, 0o640)
                    return CommandResult(status: 255, stdout: Data(), stderr: Data("Connection refused".utf8))
                }
                return try await CodexLocalSSHConfigurator.defaultCommandRunner(
                    executable: executable,
                    arguments: arguments,
                    timeout: timeout,
                    standardInput: stdinData
                )
            }
        )
        do {
            try await bomCfg.configure(verifyConnection: true)
            XCTFail("验连失败必须回滚")
        } catch CodexLocalSSHConfigurator.ConfigError.verificationFailed {}
        XCTAssertEqual(try Data(contentsOf: bomAuthURL), origAuthBytes, "仅外部改权 0640 时，含 UTF-8 BOM 与尾裸 CR 的 authorized_keys 必须逐字节还原")
        XCTAssertEqual(try Data(contentsOf: bomConfigURL), origConfigBytes, "仅外部改权 0640 时，含尾裸 CR 的 ~/.ssh/config 必须逐字节还原")
        var bomAuthSt = stat()
        XCTAssertEqual(Darwin.lstat(bomAuthURL.path, &bomAuthSt), 0)
        XCTAssertEqual(bomAuthSt.st_mode & 0o777, 0o640, "外部改权 0640 必须在逐字节还原时一并保留")

        // 3. 并发内容编辑（在托管行前插入用户新行）+ UTF-8 BOM + 尾裸 CR + 改权 0640：回滚必须只剥离托管行，保留 BOM、尾裸 CR、新增行与 0640！
        let concurrentAddedLine = Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockConcurrentKey12345678901234567890123456789012 concurrent@mac\n".utf8)
        let bomConcurrentCfg = CodexLocalSSHConfigurator(
            homeDirectory: bomHome,
            username: "alice",
            systemSSHConfigPath: nil,
            runCommand: { executable, arguments, timeout, stdinData in
                if executable.path == "/usr/bin/ssh", arguments.first != "-G" {
                    let current = try Data(contentsOf: bomAuthURL)
                    var edited = Data([0xEF, 0xBB, 0xBF])
                    edited.append(concurrentAddedLine)
                    edited.append(current.dropFirst(3))
                    try edited.write(to: bomAuthURL)
                    _ = Darwin.chmod(bomAuthURL.path, 0o640)
                    return CommandResult(status: 255, stdout: Data(), stderr: Data("Connection refused".utf8))
                }
                return try await CodexLocalSSHConfigurator.defaultCommandRunner(
                    executable: executable,
                    arguments: arguments,
                    timeout: timeout,
                    standardInput: stdinData
                )
            }
        )
        do {
            try await bomConcurrentCfg.configure(verifyConnection: true)
            XCTFail("验连失败必须回滚")
        } catch CodexLocalSSHConfigurator.ConfigError.verificationFailed {}
        let expectedConcurrent = Data([0xEF, 0xBB, 0xBF]) + concurrentAddedLine + origAuthBytes.dropFirst(3)
        XCTAssertEqual(try Data(contentsOf: bomAuthURL), expectedConcurrent, "并发内容改动 + 0640 时回滚必须保留 BOM、尾裸 CR 与并发新增行")
        XCTAssertEqual(Darwin.lstat(bomAuthURL.path, &bomAuthSt), 0)
        XCTAssertEqual(bomAuthSt.st_mode & 0o777, 0o640)
    }

    func testR4_P1_SymlinkedHomeDirectorySucceedsWhileManagedPathSymlinksStayBlocked() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimi-r4-symhome-\(UUID().uuidString)", isDirectory: true)
        let realHome = root.appendingPathComponent("real-home", isDirectory: true)
        let symHome = root.appendingPathComponent("sym-home", isDirectory: true)
        try FileManager.default.createDirectory(at: realHome, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symHome, withDestinationURL: realHome)
        defer { try? FileManager.default.removeItem(at: root) }

        let cfg = CodexLocalSSHConfigurator(
            homeDirectory: symHome,
            username: "alice",
            systemSSHConfigPath: nil
        )
        try await cfg.configure(verifyConnection: false)
        try await cfg.configure(verifyConnection: false) // 只读复验路径同样通过
        try await cfg.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfg.stateFileURL.path))

        // 受管路径 ~/.ssh 为符号链接时必须依然严格拒绝！
        try? FileManager.default.removeItem(at: cfg.sshDirectory)
        let externalDir = root.appendingPathComponent("ext-ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: cfg.sshDirectory, withDestinationURL: externalDir)
        do {
            try await cfg.configure(verifyConnection: false)
            XCTFail("受管路径 ~/.ssh 为符号链接时必须继续被拒绝")
        } catch CodexLocalSSHConfigurator.ConfigError.unsafeFileSystemTarget {}
    }

    func testR4_P2_FreezerDeduplicatesRepeatedIgnoreUnknownInLinearTime() throws {
        let (cfg, _) = makeConfigurator(username: "alice", systemSSHConfigPath: nil)
        let chunk = "IgnoreUnknown CustomLinuxOpt,AnotherPortableOpt\nCustomLinuxOpt enabled\nAnotherPortableOpt yes\n"
        let repeatedConfig = String(repeating: chunk, count: 4_500) // ~427 KB
        let start = ContinuousClock.now
        let frozen = try cfg.materializeEvaluationSSHConfig(userConfigText: repeatedConfig, includeSystemConfig: false)
        let elapsed = start.duration(to: .now)
        frozen.cleanup()
        XCTAssertLessThan(elapsed, .seconds(1), "含大量重复 IgnoreUnknown 规则的 ~450 KB 配置冻结必须在 1 秒内线性完成")
    }

    func testR3_P1_RejectsMisplacedMarkedIncludeBeforeWriting() async throws {
        let (cfg, _) = makeConfigurator(username: "alice", systemSSHConfigPath: nil)
        try FileManager.default.createDirectory(at: cfg.sshDirectory, withIntermediateDirectories: true)
        _ = Darwin.chmod(cfg.sshDirectory.path, 0o700)

        let misplaced = """
        Host prod
            HostName 10.0.0.5
        \(CodexLocalSSHConfigurator.managedIncludeLine)
        """
        let originalBytes = Data(misplaced.utf8)
        try originalBytes.write(to: cfg.sshConfigURL)
        _ = Darwin.chmod(cfg.sshConfigURL.path, 0o600)

        do {
            try await cfg.configure(verifyConnection: false)
            XCTFail("非顶部的已有标记 Include 必须在写入前直接拒绝")
        } catch CodexLocalSSHConfigurator.ConfigError.invalidManagedBlock {}
        XCTAssertEqual(try Data(contentsOf: cfg.sshConfigURL), originalBytes, "拒绝后 ~/.ssh/config 必须保持原样未被移动或改写")
    }
}

private actor CommandRecorder {
    struct Call {
        let executable: String
        let arguments: [String]
    }

    var calls: [Call] = []

    func record(executable: String, arguments: [String]) {
        calls.append(Call(executable: executable, arguments: arguments))
    }
}
