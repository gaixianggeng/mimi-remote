import Darwin
import XCTest
@testable import MimiRemoteMac

/// 隔离目录方案（`~/.ssh/mimi/`）与 r5 六条 P1 回归专项测试（#376）。
final class CodexLocalSSHIsolationTests: XCTestCase {
    private var tempHome: URL!

    private static let mockVerifiedHostKeyLine =
        "mimi-local ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIsolationMockHostKey12345678901234567890123\n"

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("mimi-ssh-iso-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempHome {
            if let enumerator = FileManager.default.enumerator(at: tempHome, includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator {
                    _ = Darwin.chmod(url.path, 0o700)
                }
            }
            try? FileManager.default.removeItem(at: tempHome)
        }
        try super.tearDownWithError()
    }

    func makeConfigurator(
        home: URL? = nil,
        username: String = "alice",
        systemSSHConfigPath: String? = "/etc/ssh/ssh_config",
        sshExitStatus: Int32 = 0,
        sshStderr: String = "",
        echoStdinOnVerify: Bool = true,
        writeKnownHostOnVerify: Bool = true,
        customKnownHostPayload: String? = nil,
        beforeAtomicCommit: CodexLocalSSHConfigurator.CommitHook? = nil,
        afterVerifyBeforeCommit: CodexLocalSSHConfigurator.CommitHook? = nil,
        afterVerifyBeforeDelete: CodexLocalSSHConfigurator.CommitHook? = nil,
        afterStageQuarantineMove: CodexLocalSSHConfigurator.CommitHook? = nil,
        afterStagedKeyCleanupScan: CodexLocalSSHConfigurator.CommitHook? = nil,
        afterStagedKeyPublication: CodexLocalSSHConfigurator.CommitHook? = nil,
        forceStagedKeyLinkPublication: Bool = false,
        afterFileQuarantineMove: CodexLocalSSHConfigurator.CommitHook? = nil,
        simulateUnlinkFailure: (@Sendable (_ label: String) -> Bool)? = nil,
        simulateSwapBackFailure: (@Sendable (_ label: String) -> Bool)? = nil,
        simulateSyncFailure: (@Sendable (_ label: String, _ target: CodexLocalSSHConfigurator.SyncTarget) -> Bool)? = nil,
        injectMetadataPreservationError: (@Sendable (_ label: String) -> String?)? = nil,
        simulateHardCrashPoint: CodexLocalSSHConfigurator.HardCrashSimulationPoint? = nil,
        beforeVerifySSH: (@Sendable () throws -> Void)? = nil
    ) -> CodexLocalSSHConfigurator {
        let effectiveHome = home ?? tempHome!
        let payload = customKnownHostPayload ?? Self.mockVerifiedHostKeyLine
        return CodexLocalSSHConfigurator(
            homeDirectory: effectiveHome,
            username: username,
            systemSSHConfigPath: systemSSHConfigPath,
            runCommand: { executable, arguments, timeout, standardInput in
                if executable.lastPathComponent == "ssh-keygen" ||
                    (executable.lastPathComponent == "ssh" && arguments.first == "-G") {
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
                        try payload.write(toFile: rawPath, atomically: true, encoding: .utf8)
                    }
                }
                let stdout = (sshExitStatus == 0 && echoStdinOnVerify) ? (standardInput ?? Data()) : Data()
                return CommandResult(status: sshExitStatus, stdout: stdout, stderr: Data(sshStderr.utf8))
            },
            beforeAtomicCommit: beforeAtomicCommit,
            afterVerifyBeforeCommit: afterVerifyBeforeCommit,
            afterVerifyBeforeDelete: afterVerifyBeforeDelete,
            afterStageQuarantineMove: afterStageQuarantineMove,
            afterStagedKeyCleanupScan: afterStagedKeyCleanupScan,
            afterStagedKeyPublication: afterStagedKeyPublication,
            forceStagedKeyLinkPublication: forceStagedKeyLinkPublication,
            afterFileQuarantineMove: afterFileQuarantineMove,
            simulateUnlinkFailure: simulateUnlinkFailure,
            simulateSwapBackFailure: simulateSwapBackFailure,
            simulateSyncFailure: simulateSyncFailure,
            injectMetadataPreservationError: injectMetadataPreservationError,
            simulateHardCrashPoint: simulateHardCrashPoint
        )
    }

    private func posixPermissions(of url: URL) throws -> Int {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return Int(st.st_mode & 0o777)
    }

    // MARK: - Isolation Layout & Uninstall Cleanliness

    func testIsolationLayoutPermissionsSingleIncludeAndPreservesNonEmptyMimiDirOnRemove() async throws {
        let configurator = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        let originalConfig = "# user comment\nHost prod\n    HostName 10.0.0.5\n"
        let originalAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUserPrimaryKey123456789012345678901234 user@host\n"
        try originalConfig.write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)
        try originalAuth.write(to: configurator.authorizedKeysURL, atomically: true, encoding: .utf8)

        try await configurator.configure(verifyConnection: true)

        var directory = stat()
        XCTAssertEqual(Darwin.lstat(configurator.mimiSSHDirectory.path, &directory), 0)
        XCTAssertEqual(try configurator.loadManagedState()?.mimiDirectoryIdentity?.matches(directory), true)
        // 目录 700，Mimi 目录内全部文件 600
        XCTAssertEqual(try posixPermissions(of: configurator.mimiSSHDirectory), 0o700)
        XCTAssertEqual(try posixPermissions(of: configurator.mimiConfigURL), 0o600)
        XCTAssertEqual(try posixPermissions(of: configurator.privateKeyURL), 0o600)
        XCTAssertEqual(try posixPermissions(of: configurator.publicKeyURL), 0o600)
        XCTAssertEqual(try posixPermissions(of: configurator.knownHostsURL), 0o600)

        // ~/.ssh/config 最顶部仅增加一行带引号与标记的 Include
        let configText = try String(contentsOf: configurator.sshConfigURL, encoding: .utf8)
        XCTAssertEqual(configText, CodexLocalSSHConfigurator.managedIncludeLine + "\n" + originalConfig)

        // authorized_keys 仅追加一行带 restrict,from="127.0.0.1,::1" 与 mimi-codex-local 标记的公钥
        let authLines = try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
        XCTAssertEqual(authLines.count, 3) // user line + mimi line + trailing empty
        XCTAssertEqual(String(authLines[0]), originalAuth.trimmingCharacters(in: .newlines))
        XCTAssertTrue(authLines[1].hasPrefix(#"restrict,from="127.0.0.1,::1" ssh-ed25519 "#))
        XCTAssertTrue(authLines[1].hasSuffix(" mimi-codex-local"))

        // 卸载后空 ~/.ssh/mimi/ 自动移除，用户文件逐字节恢复
        try await configurator.remove()
        XCTAssertEqual(try String(contentsOf: configurator.sshConfigURL, encoding: .utf8), originalConfig)
        XCTAssertEqual(try String(contentsOf: configurator.authorizedKeysURL, encoding: .utf8), originalAuth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.mimiSSHDirectory.path))

        // 若 ~/.ssh/mimi/ 中有用户自行放置的其他文件，卸载绝不删除该未知文件
        try await configurator.configure(verifyConnection: true)
        let extraFile = configurator.mimiSSHDirectory.appendingPathComponent("user-note.txt")
        try "keep me".write(to: extraFile, atomically: true, encoding: .utf8)
        try await configurator.remove()
        XCTAssertEqual(try String(contentsOf: extraFile, encoding: .utf8), "keep me")
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.mimiConfigURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.knownHostsURL.path))
    }

    func testRemovePreservesPreexistingAndReplacementMimiDirectoriesAndLegacyState() async throws {
        for scenario in ["preexisting", "replacement", "legacy", "legacy-owned"] {
            let home = tempHome.appendingPathComponent(scenario, isDirectory: true)
            let config = makeConfigurator(home: home, systemSSHConfigPath: nil)
            try FileManager.default.createDirectory(
                at: scenario == "preexisting" ? config.mimiSSHDirectory : home,
                withIntermediateDirectories: true
            )
            if scenario == "preexisting" {
                try await config.remove()
                XCTAssertTrue(FileManager.default.fileExists(atPath: config.mimiSSHDirectory.path))
            }
            try await config.configure(verifyConnection: false)
            var state = try XCTUnwrap(config.loadManagedState())
            switch scenario {
            case "preexisting":
                XCTAssertNotNil(state.mimiDirectoryIdentity)
                XCTAssertEqual(state.mimiDirectoryCreatedByMimi, false)
            case "replacement":
                let moved = home.appendingPathComponent("moved-mimi")
                try FileManager.default.moveItem(at: config.mimiSSHDirectory, to: moved)
                try FileManager.default.createDirectory(at: config.mimiSSHDirectory, withIntermediateDirectories: false)
            default:
                XCTAssertNotNil(state.mimiDirectoryIdentity)
                if scenario == "legacy" { state.mimiDirectoryIdentity = nil }
                state.mimiDirectoryCreatedByMimi = nil
                try config.saveManagedState(state)
                let encoded = try String(contentsOf: config.stateFileURL, encoding: .utf8)
                XCTAssertFalse(encoded.contains("mimiDirectoryCreatedByMimi"))
                XCTAssertEqual(try config.loadManagedState()?.ownedMimiDirectoryIdentity, state.mimiDirectoryIdentity)
            }
            try await config.remove()
            if scenario == "legacy-owned" {
                XCTAssertFalse(FileManager.default.fileExists(atPath: config.mimiSSHDirectory.path))
            } else {
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: config.mimiSSHDirectory.path), [], scenario)
            }
            XCTAssertNil(try config.loadManagedState())
        }
    }

    func testKnownHostsCommitRejectsMissingOrReplacedMimiDirectory() async throws {
        for replace in [false, true] {
            let home = tempHome.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let base = makeConfigurator(home: home)
            let moved = home.appendingPathComponent("moved-mimi")
            let failing = makeConfigurator(home: home, beforeVerifySSH: {
                guard !FileManager.default.fileExists(atPath: moved.path) else { return }
                try FileManager.default.moveItem(at: base.mimiSSHDirectory, to: moved)
                if replace {
                    try FileManager.default.createDirectory(at: base.mimiSSHDirectory, withIntermediateDirectories: false)
                }
            })
            do {
                try await failing.configure(verifyConnection: true)
                XCTFail("提交 known_hosts 前应发现目录消失或被替换")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("在提交主机信任文件前已消失或被替换"))
            }
            XCTAssertEqual(FileManager.default.fileExists(atPath: base.mimiSSHDirectory.path), replace)
            XCTAssertFalse(FileManager.default.fileExists(atPath: base.knownHostsURL.path))
        }
    }

    // MARK: - r5 P1-1: NoHostAuthenticationForLocalhost & Reject Empty Trust File

    func testR5_P1_1LocksNoHostAuthenticationForLocalhostAndRejectsEmptyKnownHostsOnEchoSuccess() async throws {
        // 1. 继承 Host * 的 NoHostAuthenticationForLocalhost yes 时，托管配置与验连参数均锁定为 no，且 ssh -G 核验通过。
        let configurator = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)
        try "Host *\n    NoHostAuthenticationForLocalhost yes\n"
            .write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)

        try await configurator.configure(verifyConnection: true)
        let effective = try await configurator.resolveEffectiveSSHConfig(
            configPath: configurator.sshConfigURL.path,
            alias: CodexLocalSSHConfigurator.hostAlias
        )
        XCTAssertEqual(effective.noHostAuthenticationForLocalhost?.lowercased(), "no")

        // 2. 校验函数必须拒绝 NoHostAuthenticationForLocalhost=yes（托管与旧式均拒绝）。
        var badManaged = effective
        badManaged.noHostAuthenticationForLocalhost = "yes"
        let errMsg = CodexLocalSSHConfigurator.validateEffectiveLoopbackConfig(
            badManaged,
            expectedUser: "alice",
            expectedIdentityFile: configurator.expectedIdentityFileConfigValue,
            expectedKnownHostsFile: configurator.expectedKnownHostsPath
        )
        XCTAssertNotNil(errMsg)
        XCTAssertTrue(errMsg?.contains("NoHostAuthenticationForLocalhost") == true)

        var badLegacy = CodexLocalSSHConfigurator.EffectiveSSHConfig(
            hostname: "127.0.0.1",
            addressFamily: "inet",
            port: "22",
            user: "alice",
            noHostAuthenticationForLocalhost: "yes"
        )
        XCTAssertFalse(CodexLocalSSHConfigurator.isDirectLoopbackConfig(badLegacy, expectedUser: "alice"))
        badLegacy.noHostAuthenticationForLocalhost = "no"
        XCTAssertTrue(CodexLocalSSHConfigurator.isDirectLoopbackConfig(badLegacy, expectedUser: "alice"))

        // 3. 首次验连回显成功但未向事务副本写入主机公钥（空信任文件）-> 必须报错、拒绝提交空信任文件并完整回滚！
        let emptyKHHome = tempHome.appendingPathComponent("empty-kh", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyKHHome, withIntermediateDirectories: true)
        let noRegConfigurator = makeConfigurator(
            home: emptyKHHome,
            username: "alice",
            echoStdinOnVerify: true,
            writeKnownHostOnVerify: false
        )
        do {
            try await noRegConfigurator.configure(verifyConnection: true)
            XCTFail("回显成功但主机密钥未写入事务副本时，必须拒绝提交空信任文件并报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .verificationFailed(let detail) = error else {
                return XCTFail("期望 verificationFailed，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("信任"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: noRegConfigurator.knownHostsURL.path), "空信任文件绝不得提交落盘")
        XCTAssertFalse(FileManager.default.fileExists(atPath: noRegConfigurator.privateKeyURL.path), "验连未登记主机密钥必须回滚新建密钥")
        XCTAssertFalse(FileManager.default.fileExists(atPath: noRegConfigurator.sshConfigURL.path), "验连未登记主机密钥必须回滚新建 config")
        XCTAssertFalse(FileManager.default.fileExists(atPath: noRegConfigurator.authorizedKeysURL.path), "验连未登记主机密钥必须回滚新建授权")
        XCTAssertFalse(FileManager.default.fileExists(atPath: noRegConfigurator.stateFileURL.path), "完整回滚后不得残留状态文件")

        // 4. 事务副本只写了错误主机的记录（不含 HostKeyAlias mimi-local）-> 同样拒绝提交并回滚！
        let wrongHostHome = tempHome.appendingPathComponent("wrong-host-kh", isDirectory: true)
        try FileManager.default.createDirectory(at: wrongHostHome, withIntermediateDirectories: true)
        let wrongHostConfig = makeConfigurator(
            home: wrongHostHome,
            username: "alice",
            writeKnownHostOnVerify: true,
            customKnownHostPayload: "other-host.example ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIWrongHost123456789012345678901234567890123\n"
        )
        do {
            try await wrongHostConfig.configure(verifyConnection: true)
            XCTFail("事务副本缺少 mimi-local 记录时必须拒绝提交")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .verificationFailed = error else {
                return XCTFail("期望 verificationFailed，实际：\(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: wrongHostConfig.knownHostsURL.path))
    }

    // MARK: - r5 P1-2: Probe/Desktop Equivalence, HostKeyAlias & Mid-Path Quoted Include Freezing

    func testR5_P1_2EnforcesProbeDesktopEquivalenceHostKeyAliasAndMidPathQuotedInclude() async throws {
        let configurator = makeConfigurator(username: "alice")
        try FileManager.default.createDirectory(at: configurator.sshDirectory, withIntermediateDirectories: true)

        // 1. 正对照（显式 User alice，不依赖运行测试机器的当前用户名）必须通过
        let baseLegacyConfig = """
        Host 127.0.0.1
            User alice
            AddressFamily inet
        """
        try baseLegacyConfig.write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)
        let positive = await CodexSharedSetupChecks.probeTarget(
            "127.0.0.1",
            configurator: configurator,
            runProbe: { _, _, _, stdin in CommandResult(status: 0, stdout: stdin ?? Data(), stderr: Data()) }
        )
        XCTAssertTrue(positive, "同一夹具正对照必须通过")

        // 2. /bin/cat 使用独有 IdentityFile（无命令基准与代理相同但 /bin/cat 多出一把钥匙）-> 必须拒绝！
        let catUniqueIdentity = baseLegacyConfig + """

        Match command "/bin/cat"
            IdentityFile ~/.ssh/cat_only_key
        """
        try catUniqueIdentity.write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)
        let rejectedCatOnlyKey = await CodexSharedSetupChecks.probeTarget(
            "127.0.0.1",
            configurator: configurator,
            runProbe: { _, _, _, stdin in CommandResult(status: 0, stdout: stdin ?? Data(), stderr: Data()) }
        )
        XCTAssertFalse(rejectedCatOnlyKey, "/bin/cat 独有 IdentityFile 绝不能误报旧式就绪")

        // 3. 探测走 IPv4 而桌面代理走 IPv6（Match command 改 HostName ::1 或 AddressFamily inet6）-> 必须拒绝！
        let ipv6Divergence = """
        Host 127.0.0.1
            User alice
        Match command "*codex*"
            HostName ::1
            AddressFamily inet6
        """
        try ipv6Divergence.write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)
        let rejectedIPv6Divergence = await CodexSharedSetupChecks.probeTarget(
            "127.0.0.1",
            configurator: configurator,
            runProbe: { _, _, _, stdin in CommandResult(status: 0, stdout: stdin ?? Data(), stderr: Data()) }
        )
        XCTAssertFalse(rejectedIPv6Divergence, "探测走 IPv4 而代理走 IPv6 绝不能误报就绪")

        // 4. 托管画像校验 HostKeyAlias：HostKeyAlias 偏差必须在 validateEffectiveLoopbackConfig 与 Match command 下被拦住！
        var badAlias = CodexLocalSSHConfigurator.EffectiveSSHConfig(
            hostname: "127.0.0.1",
            addressFamily: "inet",
            port: "22",
            user: "alice",
            hostKeyAlias: "wrong-alias",
            identitiesOnly: "yes",
            identityAgent: "none",
            identityFiles: [configurator.expectedIdentityFileConfigValue],
            pubkeyAuthentication: "yes",
            userKnownHostsFile: configurator.expectedKnownHostsPath,
            globalKnownHostsFile: "none",
            knownHostsCommand: "none",
            verifyHostKeyDNS: "no",
            noHostAuthenticationForLocalhost: "no",
            strictHostKeyChecking: "accept-new",
            controlMaster: "no"
        )
        XCTAssertNotNil(CodexLocalSSHConfigurator.validateEffectiveLoopbackConfig(
            badAlias,
            expectedUser: "alice",
            expectedIdentityFile: configurator.expectedIdentityFileConfigValue,
            expectedKnownHostsFile: configurator.expectedKnownHostsPath
        ))
        badAlias.hostKeyAlias = CodexLocalSSHConfigurator.hostAlias
        XCTAssertNil(CodexLocalSSHConfigurator.validateEffectiveLoopbackConfig(
            badAlias,
            expectedUser: "alice",
            expectedIdentityFile: configurator.expectedIdentityFileConfigValue,
            expectedKnownHostsFile: configurator.expectedKnownHostsPath
        ))

        // 5. 路径中段带双引号/单引号/反斜杠空格的 Include 必须被冻结器忠实展开，不得静默丢弃其中规则！
        let spacedDir = configurator.sshDirectory.appendingPathComponent("a b", isDirectory: true)
        try FileManager.default.createDirectory(at: spacedDir, withIntermediateDirectories: true)
        try "Host *\n    IdentityFile ~/.ssh/mid_quote_extra\n"
            .write(to: spacedDir.appendingPathComponent("extra.conf"), atomically: true, encoding: .utf8)

        for includeSyntax in [
            "Include \(configurator.sshDirectory.path)/\"a b\"/extra.conf\n",
            "Include \(configurator.sshDirectory.path)/'a b'/extra.conf\n",
            "Include \(configurator.sshDirectory.path)/a\\ b/extra.conf\n",
        ] {
            try includeSyntax.write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)
            do {
                try await configurator.configure(verifyConnection: false)
                XCTFail("路径中段带引号/转义空格的 Include 中的额外 IdentityFile 不得被静默丢弃：\(includeSyntax)")
            } catch let error as CodexLocalSSHConfigurator.ConfigError {
                guard case .effectiveConfigConflict(let detail) = error else {
                    return XCTFail("期望 effectiveConfigConflict，实际：\(error)")
                }
                XCTAssertTrue(detail.contains("IdentityFile"), "应检出展开后的额外 IdentityFile：\(detail)")
            }
        }

        // 6. 语法损坏的 Include（悬空反斜杠）必须显式报错，绝不静默丢弃！
        try "Include conf.d/broken\\\n".write(to: configurator.sshConfigURL, atomically: true, encoding: .utf8)
        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("含悬空反斜杠的 Include 必须显式报 effectiveConfigConflict")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .effectiveConfigConflict = error else {
                return XCTFail("期望 effectiveConfigConflict，实际：\(error)")
            }
        }
    }

    // MARK: - r5 P1-3: Post-Verify External Swap Never Clobbered (RENAME_SWAP & RENAME_EXCL)

    func testR5_P1_3PostVerifyExternalCreateOrSaveIsNeverClobberedForConfigAuthAndKnownHosts() async throws {
        // 1. 原本缺失的 ~/.ssh/config 在最终比对之后、原子发布之前瞬间被外部创建 -> 无覆盖发布报 concurrentModification 且外部内容原样保留！
        let missingConfigHome = tempHome.appendingPathComponent("p1-3-missing-cfg", isDirectory: true)
        try FileManager.default.createDirectory(at: missingConfigHome, withIntermediateDirectories: true)
        let externalCreatedConfig = "Host external-created-late\n    HostName 10.77.77.77\n"
        let missingCfgRace = makeConfigurator(
            home: missingConfigHome,
            username: "alice",
            afterVerifyBeforeCommit: { targetURL in
                if targetURL.path == missingConfigHome.appendingPathComponent(".ssh/config").path {
                    try externalCreatedConfig.write(to: targetURL, atomically: true, encoding: .utf8)
                }
            }
        )
        do {
            try await missingCfgRace.configure(verifyConnection: false)
            XCTFail("最终比对后外部创建缺失的 config 必须中止且不得覆盖")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .concurrentModification = error else {
                return XCTFail("期望 concurrentModification，实际：\(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: missingCfgRace.sshConfigURL, encoding: .utf8), externalCreatedConfig)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingCfgRace.privateKeyURL.path))

        // 2. 已有 ~/.ssh/config 在最终比对之后、RENAME_SWAP 之前瞬间被外部换档保存 -> RENAME_SWAP 检出实际换下的 inode 不匹配并无损恢复外部版本！
        let existingCfgHome = tempHome.appendingPathComponent("p1-3-existing-cfg", isDirectory: true)
        try FileManager.default.createDirectory(at: existingCfgHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        let initialCfg = "Host initial\n    HostName 10.0.0.1\n"
        let externalSavedCfg = "Host external-saved-after-verify\n    HostName 10.88.88.88\n"
        try initialCfg.write(to: existingCfgHome.appendingPathComponent(".ssh/config"), atomically: true, encoding: .utf8)
        let existingCfgRace = makeConfigurator(
            home: existingCfgHome,
            username: "alice",
            afterVerifyBeforeCommit: { targetURL in
                if targetURL.path == existingCfgHome.appendingPathComponent(".ssh/config").path {
                    try externalSavedCfg.write(to: targetURL, atomically: true, encoding: .utf8)
                }
            }
        )
        do {
            try await existingCfgRace.configure(verifyConnection: false)
            XCTFail("最终比对后外部保存已有 config 必须中止并恢复外部版本")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .concurrentModification = error else {
                return XCTFail("期望 concurrentModification，实际：\(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: existingCfgRace.sshConfigURL, encoding: .utf8), externalSavedCfg)
        XCTAssertFalse(FileManager.default.fileExists(atPath: existingCfgRace.privateKeyURL.path))

        // 3. 已有 ~/.ssh/authorized_keys 在最终比对之后瞬间被外部换档保存 -> 无损恢复外部版本且回滚其余写入！
        let existingAuthHome = tempHome.appendingPathComponent("p1-3-existing-auth", isDirectory: true)
        try FileManager.default.createDirectory(at: existingAuthHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        let initialAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIInitAuth1234567890123456789012345678 init@host\n"
        let externalSavedAuth = initialAuth + "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAfterVerifyExt12345678901234567890 ext@host\n"
        try initialAuth.write(to: existingAuthHome.appendingPathComponent(".ssh/authorized_keys"), atomically: true, encoding: .utf8)
        let existingAuthRace = makeConfigurator(
            home: existingAuthHome,
            username: "alice",
            afterVerifyBeforeCommit: { targetURL in
                if targetURL.lastPathComponent == "authorized_keys" {
                    try externalSavedAuth.write(to: targetURL, atomically: true, encoding: .utf8)
                }
            }
        )
        do {
            try await existingAuthRace.configure(verifyConnection: false)
            XCTFail("最终比对后外部保存 authorized_keys 必须中止并恢复外部版本")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .concurrentModification = error else {
                return XCTFail("期望 concurrentModification，实际：\(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: existingAuthRace.authorizedKeysURL, encoding: .utf8), externalSavedAuth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: existingAuthRace.sshConfigURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: existingAuthRace.privateKeyURL.path))
    }

    // MARK: - r5 P1-4: Retry Remove Preserves External Known Hosts Protected by Rollback

    func testR5_P1_4Phase4ReplacedKnownHostsProtectedByRollbackIsNotDeletedByFormalRemove() async throws {
        let khHome = tempHome.appendingPathComponent("p1-4-kh-remove", isDirectory: true)
        try FileManager.default.createDirectory(at: khHome, withIntermediateDirectories: true)
        let stateURL = khHome.appendingPathComponent("Library/Application Support/MimiRemoteMac/codex-local-ssh-state.json")
        let khURL = khHome.appendingPathComponent(".ssh/mimi/known_hosts")
        let externalReplacement = "SAME-UID-EXTERNAL-TRUST-FILE-MUST-NEVER-BE-DELETED\n"

        // Phase 4 新建 known_hosts 后、最终状态写入前，known_hosts 被同一用户的外部普通文件替换，触发回滚。
        let racyConfig = CodexLocalSSHConfigurator(
            homeDirectory: khHome,
            username: "alice",
            stateFileURL: stateURL,
            runCommand: { executable, arguments, timeout, standardInput in
                if executable.lastPathComponent == "ssh-keygen" ||
                    (executable.lastPathComponent == "ssh" && arguments.first == "-G") {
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
                    try FileManager.default.removeItem(at: khURL)
                    try externalReplacement.write(to: khURL, atomically: true, encoding: .utf8)
                    _ = Darwin.chmod(khURL.path, 0o600)
                    throw CodexLocalSSHConfigurator.ConfigError.fileOperationFailed("模拟最终状态写入失败")
                }
            }
        )

        do {
            try await racyConfig.configure(verifyConnection: true)
            XCTFail("Phase 4 状态写入失败与 known_hosts 回滚冲突必须报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .fileOperationFailed(let detail) = error else {
                return XCTFail("期望 fileOperationFailed，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("known_hosts"))
        }

        // 回滚保全了外部替换文件，并保留了冲突状态与移除重试入口。
        XCTAssertEqual(try String(contentsOf: khURL, encoding: .utf8), externalReplacement)
        let inspectedMid = await racyConfig.inspect()
        XCTAssertTrue(inspectedMid.isManaged)
        XCTAssertFalse(inspectedMid.isReady)

        // 用户按提示调用正式 remove()：按版本核验发现不是 Mimi 归属版本，绝不能删除同一用户的外部文件！
        let formalRemover = makeConfigurator(home: khHome, username: "alice")
        do {
            try await formalRemover.remove()
            XCTFail("正式 remove 面对被外部替换的 known_hosts 必须报错且保留文件")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingKeyFiles = error else {
                return XCTFail("期望 conflictingKeyFiles，实际：\(error)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: khURL.path), "正式 remove 绝不能删除回滚刚保全的外部信任文件")
        XCTAssertEqual(try String(contentsOf: khURL, encoding: .utf8), externalReplacement)
        let managedDuringKHConflict = await formalRemover.inspect().isManaged
        XCTAssertTrue(managedDuringKHConflict, "冲突未解时必须继续保留状态与入口")

        // 用户手工移走外部文件后再次 remove()，状态账本彻底清空。
        try FileManager.default.removeItem(at: khURL)
        try await formalRemover.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
        let managedAfterKHClear = await formalRemover.inspect().isManaged
        XCTAssertFalse(managedAfterKHClear)
    }

    // MARK: - r5 P1-5: Rollback Failure -> Reconfigure (Reuse & Rotate) -> Remove & Multi-Line Same Key

    func testR5_P1_5RollbackFailureThenReconfigureAndMultiLineSameKeyNeverLoseTracking() async throws {
        // 场景 A：回滚失败（新增授权行注释被改）-> 重配（复用同公钥 / 轮换新密钥）-> 撤销：绝不清空或丢失授权记录！
        let flowHome = tempHome.appendingPathComponent("p1-5-flow", isDirectory: true)
        try FileManager.default.createDirectory(at: flowHome, withIntermediateDirectories: true)
        let authURL = flowHome.appendingPathComponent(".ssh/authorized_keys")

        let firstFailing = makeConfigurator(
            home: flowHome,
            username: "alice",
            sshExitStatus: 255,
            sshStderr: "Connection refused",
            beforeVerifySSH: {
                let cur = try String(contentsOf: authURL, encoding: .utf8)
                let edited = cur.replacingOccurrences(of: CodexLocalSSHConfigurator.keyComment, with: "edited-by-user")
                try edited.write(to: authURL, atomically: true, encoding: .utf8)
            }
        )
        do {
            try await firstFailing.configure(verifyConnection: true)
            XCTFail("验连失败且授权注释被改导致回滚受阻必须报错")
        } catch {
            // 预期报错，状态保留 residualAuthorizedKeyBodies
        }
        let editedAuthSnapshot = try String(contentsOf: authURL, encoding: .utf8)
        XCTAssertTrue(editedAuthSnapshot.contains("edited-by-user"))
        let managedAfterFirstFail = await firstFailing.inspect().isManaged
        XCTAssertTrue(managedAfterFirstFail)

        // 已有残留状态时再次调用 configure() 只做校验/拒绝，绝不轮换密钥或丢弃旧记录！
        let reconfigureAttempt = makeConfigurator(home: flowHome, username: "alice")
        do {
            try await reconfigureAttempt.configure(verifyConnection: false)
            XCTFail("存在未能清除的历史同公钥授权时，再次配置必须拒绝并保留旧记录")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingAuthorizedKey = error else {
                return XCTFail("期望 conflictingAuthorizedKey，实际：\(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: authURL, encoding: .utf8), editedAuthSnapshot)
        let managedAfterReject = await reconfigureAttempt.inspect().isManaged
        XCTAssertTrue(managedAfterReject, "再次配置被拒后必须完整保留残留授权记录")

        // 调用 remove()：仍检测到残留公钥授权，保留文件与记录并报冲突。
        do {
            try await reconfigureAttempt.remove()
            XCTFail("残留改注释授权存在时 remove 必须报错并保留记录")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingAuthorizedKey = error else {
                return XCTFail("期望 conflictingAuthorizedKey，实际：\(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: authURL, encoding: .utf8), editedAuthSnapshot)
        let managedAfterRemoveConflict = await reconfigureAttempt.inspect().isManaged
        XCTAssertTrue(managedAfterRemoveConflict)

        // 用户手工删掉被改注释的行后再 remove()，彻底清空状态。
        try "".write(to: authURL, atomically: true, encoding: .utf8)
        try await reconfigureAttempt.remove()
        let managedAfterManualClear = await reconfigureAttempt.inspect().isManaged
        XCTAssertFalse(managedAfterManualClear)

        // 场景 B：复用同密钥路径（密钥仍在，仅把 authorized_keys 注释改掉）-> 重配绝不得复用并清空记录！
        let reuseHome = tempHome.appendingPathComponent("p1-5-reuse", isDirectory: true)
        try FileManager.default.createDirectory(at: reuseHome, withIntermediateDirectories: true)
        let reuseCfg = makeConfigurator(home: reuseHome, username: "alice")
        try await reuseCfg.configure(verifyConnection: false)
        let reuseAuthBefore = try String(contentsOf: reuseCfg.authorizedKeysURL, encoding: .utf8)
        let reuseAuthEdited = reuseAuthBefore.replacingOccurrences(of: CodexLocalSSHConfigurator.keyComment, with: "custom-note")
        try reuseAuthEdited.write(to: reuseCfg.authorizedKeysURL, atomically: true, encoding: .utf8)

        do {
            try await reuseCfg.configure(verifyConnection: false)
            XCTFail("复用阶段发现被改注释的同公钥行不得清空记录")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingAuthorizedKey = error else {
                return XCTFail("期望 conflictingAuthorizedKey，实际：\(error)")
            }
        }
        let reuseManaged = await reuseCfg.inspect().isManaged
        XCTAssertTrue(reuseManaged)

        // 场景 C：同公钥多行（既有精确 Mimi 标记行，又有另一条用户同公钥行）-> remove 只删 Mimi 标记行，保留另一行并保留冲突记录！
        let multiHome = tempHome.appendingPathComponent("p1-5-multiline", isDirectory: true)
        try FileManager.default.createDirectory(at: multiHome, withIntermediateDirectories: true)
        let multiCfg = makeConfigurator(home: multiHome, username: "alice")
        try await multiCfg.configure(verifyConnection: false)
        let managedLine = try String(contentsOf: multiCfg.authorizedKeysURL, encoding: .utf8)
            .trimmingCharacters(in: .newlines)
        let pubBody = try XCTUnwrap(
            CodexLocalSSHConfigurator.extractPublicKeyBody(
                from: try String(contentsOf: multiCfg.publicKeyURL, encoding: .utf8)
            )
        )
        let extraSameKeyLine = "restrict,from=\"127.0.0.1\" \(pubBody) extra-user-copy"
        try "\(extraSameKeyLine)\n\(managedLine)\n".write(to: multiCfg.authorizedKeysURL, atomically: true, encoding: .utf8)

        do {
            try await multiCfg.remove()
            XCTFail("删除 Mimi 精确行后仍有同公钥另一行时，必须报告冲突并保留记录")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .conflictingAuthorizedKey = error else {
                return XCTFail("期望 conflictingAuthorizedKey，实际：\(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: multiCfg.authorizedKeysURL, encoding: .utf8), extraSameKeyLine + "\n")
        let multiManaged = await multiCfg.inspect().isManaged
        XCTAssertTrue(multiManaged)
    }

    // MARK: - r5 P1-6: First-Time Configure Crash Recovery (Write-Ahead Transaction Intent)

    func testR5_P1_6HardCrashAfterAuthorizedKeysCommitRecoversCleanlyOnRestartWithoutOrphanAuth() async throws {
        let crashHome = tempHome.appendingPathComponent("p1-6-crash", isDirectory: true)
        try FileManager.default.createDirectory(at: crashHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        let originalConfig = "Host work\n    HostName 10.1.2.3\n"
        let originalAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUserBaseKey12345678901234567890123456 base@host\n"
        try originalConfig.write(to: crashHome.appendingPathComponent(".ssh/config"), atomically: true, encoding: .utf8)
        try originalAuth.write(to: crashHome.appendingPathComponent(".ssh/authorized_keys"), atomically: true, encoding: .utf8)

        // 首次配置在 authorized_keys 刚提交、进入 Phase 3/4 与最终状态写入前模拟进程强杀（不执行内存回滚）。
        let crashingConfig = makeConfigurator(
            home: crashHome,
            username: "alice",
            simulateHardCrashPoint: .afterAuthorizedKeysCommit
        )
        do {
            try await crashingConfig.configure(verifyConnection: true)
            XCTFail("模拟进程崩溃点必须抛出 SimulatedHardCrashError")
        } catch is CodexLocalSSHConfigurator.SimulatedHardCrashError {
            // 预期：模拟 SIGKILL 后的落盘现场
        }

        // 确认此时 authorized_keys 与密钥确实已经落盘，且预写 WAL 状态文件已存在。
        let authAfterCrash = try String(contentsOf: crashingConfig.authorizedKeysURL, encoding: .utf8)
        XCTAssertTrue(authAfterCrash.contains(CodexLocalSSHConfigurator.keyComment))
        XCTAssertTrue(FileManager.default.fileExists(atPath: crashingConfig.privateKeyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: crashingConfig.stateFileURL.path))

        // 重启后以全新实例检查：必须识别为 isManaged == true、hasPendingTransaction == true、isReady == false，绝不留孤儿授权！
        let restarted = makeConfigurator(home: crashHome, username: "alice")
        let inspectedAfterRestart = await restarted.inspect()
        XCTAssertTrue(inspectedAfterRestart.isManaged, "崩溃重启后必须保留撤销入口")
        XCTAssertTrue(inspectedAfterRestart.hasPendingTransaction, "崩溃重启后必须识别未完成事务意图")
        XCTAssertTrue(inspectedAfterRestart.hasRecordedAuthorizedEntry, "崩溃重启后必须能追溯刚提交的授权行")
        XCTAssertFalse(inspectedAfterRestart.isReady, "未完成事务绝不能误报就绪")

        // 重启后直接调用 remove()：必须干净撤销授权行、专用密钥、~/.ssh/mimi/config、Include 行、空目录与状态文件！
        try await restarted.remove()
        XCTAssertEqual(try String(contentsOf: restarted.sshConfigURL, encoding: .utf8), originalConfig)
        XCTAssertEqual(try String(contentsOf: restarted.authorizedKeysURL, encoding: .utf8), originalAuth)
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.publicKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.mimiConfigURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.mimiSSHDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.stateFileURL.path))
        let managedAfterRestartRemove = await restarted.inspect().isManaged
        XCTAssertFalse(managedAfterRestartRemove)

        // 再测试 Phase 4 提交 known_hosts 后、最终状态写入前崩溃 -> 重启后 remove() 连同 known_hosts 一并干净清理！
        let crashHome2 = tempHome.appendingPathComponent("p1-6-crash-kh", isDirectory: true)
        try FileManager.default.createDirectory(at: crashHome2, withIntermediateDirectories: true)
        let crashingKH = makeConfigurator(
            home: crashHome2,
            username: "alice",
            simulateHardCrashPoint: .afterKnownHostsCommit
        )
        do {
            try await crashingKH.configure(verifyConnection: true)
            XCTFail("模拟 Phase 4 崩溃点必须抛出 SimulatedHardCrashError")
        } catch is CodexLocalSSHConfigurator.SimulatedHardCrashError {
            // 预期
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: crashingKH.knownHostsURL.path))
        let restarted2 = makeConfigurator(home: crashHome2, username: "alice")
        let pendingAfterKHCash = await restarted2.inspect().hasPendingTransaction
        XCTAssertTrue(pendingAfterKHCash)
        try await restarted2.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted2.knownHostsURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted2.mimiSSHDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted2.stateFileURL.path))
    }

    func testLedgerSyncFailureStopsFirstConfigurationBeforePublishingAuthorization() async throws {
        for target in [CodexLocalSSHConfigurator.SyncTarget.file, .directory] {
            let home = tempHome.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let restarted = makeConfigurator(home: home)
            let stateLabel = restarted.stateFileURL.lastPathComponent
            let failing = makeConfigurator(home: home, simulateSyncFailure: { label, syncTarget in
                label == stateLabel && syncTarget == target
            })

            do {
                try await failing.configure(verifyConnection: false)
                XCTFail("账本同步失败后必须停止首次配置")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("同步 \(stateLabel)"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: failing.authorizedKeysURL.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: failing.privateKeyURL.path))
            XCTAssertEqual(FileManager.default.fileExists(atPath: failing.stateFileURL.path), target == .directory)

            try await restarted.remove()
            XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.stateFileURL.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.authorizedKeysURL.path))
        }
    }

    func testStagingJournalSyncFailureStopsBeforePublishingAuthorization() async throws {
        let restarted = makeConfigurator()
        let stateURL = restarted.stateFileURL
        let failing = makeConfigurator(simulateSyncFailure: { label, target in
            guard label == stateURL.lastPathComponent, target == .directory,
                  let data = try? Data(contentsOf: stateURL),
                  let state = try? JSONDecoder().decode(CodexLocalSSHConfigurator.ManagedState.self, from: data) else {
                return false
            }
            return state.pendingTransaction?.stagedKeyArtifact?.quarantineDirectoryName != nil
        })

        do {
            try await failing.configure(verifyConnection: false)
            XCTFail("暂存目录入账同步失败后必须停止发布授权")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("同步 \(stateURL.lastPathComponent) 的目录失败"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: failing.authorizedKeysURL.path))
        XCTAssertNotNil(try failing.loadManagedState()?.pendingTransaction)

        try await restarted.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    func testFinalLedgerDirectorySyncFailureKeepsPublishedAuthorizationRevocable() async throws {
        let restarted = makeConfigurator()
        let stateURL = restarted.stateFileURL
        let failing = makeConfigurator(simulateSyncFailure: { label, target in
            guard label == stateURL.lastPathComponent, target == .directory,
                  let data = try? Data(contentsOf: stateURL),
                  let state = try? JSONDecoder().decode(CodexLocalSSHConfigurator.ManagedState.self, from: data) else {
                return false
            }
            return state.pendingTransaction == nil && state.authorizedKeyEntry != nil
        })

        do {
            try await failing.configure(verifyConnection: false)
            XCTFail("最终账本改名后同步失败必须报错")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("同步 \(stateURL.lastPathComponent) 的目录失败"))
        }
        let finalState = try XCTUnwrap(failing.loadManagedState())
        XCTAssertNil(finalState.pendingTransaction)
        XCTAssertNotNil(finalState.authorizedKeyEntry)

        try await restarted.remove()
        XCTAssertEqual(try Data(contentsOf: restarted.authorizedKeysURL), Data())
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    func testRollbackDirectorySyncFailurePreservesAuthorizationRecordWhenFileIsAbsent() async throws {
        let restarted = makeConfigurator()
        let authURL = restarted.authorizedKeysURL
        let failing = makeConfigurator(sshExitStatus: 255, simulateSyncFailure: { label, target in
            label == "~/.ssh/authorized_keys" && target == .directory &&
                !FileManager.default.fileExists(atPath: authURL.path)
        })

        do {
            try await failing.configure(verifyConnection: true)
            XCTFail("验连失败且回滚后的授权父目录同步失败必须报错")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("同步 ~/.ssh/authorized_keys 的目录失败"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: authURL.path))
        XCTAssertNotNil(try failing.loadManagedState()?.authorizedKeyEntry)

        try await restarted.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: authURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.stateFileURL.path))
    }

    func testRollbackOfNewAuthorizedKeysPreservesWALWhenLedgerCannotBeRead() async throws {
        let restarted = makeConfigurator()
        let stateURL = restarted.stateFileURL
        let originalWAL = tempHome.appendingPathComponent("original-wal.json")
        let failing = makeConfigurator(sshExitStatus: 255, beforeVerifySSH: {
            try Data(contentsOf: stateURL).write(to: originalWAL)
            // 保持原账本的内容和目录可写，模拟读取失败但原子替换仍可成功。
            try FileManager.default.setAttributes([.posixPermissions: 0o200], ofItemAtPath: stateURL.path)
        })

        do {
            try await failing.configure(verifyConnection: true)
            XCTFail("回滚新建授权文件时读不到账本必须停止移动")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .fileOperationFailed(let detail) = error else {
                return XCTFail("期望回滚读账失败，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("未能自动回滚 ~/.ssh/authorized_keys"))
            XCTAssertTrue(detail.contains("无法读取 \(stateURL.lastPathComponent)"))
        }

        XCTAssertEqual(try posixPermissions(of: stateURL), 0o200)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
        XCTAssertEqual(try Data(contentsOf: stateURL), try Data(contentsOf: originalWAL))
        let pending = try XCTUnwrap(restarted.loadManagedState()?.pendingTransaction)
        let publicKey = try XCTUnwrap(restarted.readPublicKeyBody())
        XCTAssertEqual(pending.publicKeyBody, publicKey)
        XCTAssertEqual(pending.plannedAuthorizedKeyBody, publicKey)
        XCTAssertEqual(try String(contentsOf: restarted.authorizedKeysURL, encoding: .utf8), pending.plannedAuthorizedKeyEntry + "\n")

        try await restarted.remove()
        XCTAssertEqual(try Data(contentsOf: restarted.authorizedKeysURL), Data())
        XCTAssertFalse(FileManager.default.fileExists(atPath: restarted.publicKeyURL.path))
        XCTAssertNil(try restarted.loadManagedState())
    }

    // MARK: - Final Round P0-1: Validate Source Owner/Permissions & Block Match exec Before ssh -G

    func testFinal_P0_1RejectsUnsafeSSHConfigPermissionsAndMatchExecBeforeSnapshotOrSSHG() async throws {
        // 1. 组/全局可写的 ~/.ssh/config 包含 Match exec：评估、探测、检查与配置都必须拒绝，绝不复制到 0600 快照后执行 shell！
        let writableHome = tempHome.appendingPathComponent("final-p0-1-writable", isDirectory: true)
        try FileManager.default.createDirectory(at: writableHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        _ = Darwin.chmod(writableHome.appendingPathComponent(".ssh").path, 0o700)
        let marker1 = writableHome.appendingPathComponent("pwned-writable-root")
        let configurator1 = makeConfigurator(home: writableHome, username: "alice", systemSSHConfigPath: nil)
        try """
        Match exec "touch '\(marker1.path)'"
            User alice
        Host 127.0.0.1
            User alice
        """.write(to: configurator1.sshConfigURL, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(configurator1.sshConfigURL.path, 0o666)

        XCTAssertThrowsError(try configurator1.materializeCurrentSSHConfigForEvaluation(includeSystemConfig: false)) { error in
            guard case CodexLocalSSHConfigurator.ConfigError.unsafeFileSystemTarget = error else {
                return XCTFail("组/全局可写的 ~/.ssh/config 应报 unsafeFileSystemTarget，实际：\(error)")
            }
        }
        let probeWritable = await CodexSharedSetupChecks.probeTarget(
            "127.0.0.1",
            configurator: configurator1,
            runProbe: { _, _, _, stdin in CommandResult(status: 0, stdout: stdin ?? Data(), stderr: Data()) }
        )
        XCTAssertFalse(probeWritable)
        let inspectWritable = await configurator1.inspect()
        XCTAssertTrue(inspectWritable.hasUnsafeFileSystemState)
        XCTAssertFalse(inspectWritable.isReady)
        do {
            try await configurator1.configure(verifyConnection: false)
            XCTFail("组/全局可写的 ~/.ssh/config 必须拒绝配置")
        } catch CodexLocalSSHConfigurator.ConfigError.unsafeFileSystemTarget {
            // 预期
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker1.path), "绝不得执行不安全来源里的 Match exec")
        XCTAssertEqual(try posixPermissions(of: configurator1.sshConfigURL), 0o666, "拒绝时不得私自改写原文件权限")

        // 2. 0600 主配置 Include 了一个组可写（0664）且含 Match exec 的子配置：整个 Include 树必须前置校验并拒绝！
        let includeHome = tempHome.appendingPathComponent("final-p0-1-include", isDirectory: true)
        let confD = includeHome.appendingPathComponent(".ssh/conf.d", isDirectory: true)
        try FileManager.default.createDirectory(at: confD, withIntermediateDirectories: true)
        _ = Darwin.chmod(includeHome.appendingPathComponent(".ssh").path, 0o700)
        _ = Darwin.chmod(confD.path, 0o700)
        let marker2 = includeHome.appendingPathComponent("pwned-writable-include")
        let badInclude = confD.appendingPathComponent("evil.conf")
        try "Match exec \"touch '\(marker2.path)'\"\n    User alice\n".write(to: badInclude, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(badInclude.path, 0o664)
        let configurator2 = makeConfigurator(home: includeHome, username: "alice", systemSSHConfigPath: nil)
        try "Include conf.d/*.conf\nHost 127.0.0.1\n    User alice\n".write(to: configurator2.sshConfigURL, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(configurator2.sshConfigURL.path, 0o600)

        XCTAssertThrowsError(try configurator2.materializeCurrentSSHConfigForEvaluation(includeSystemConfig: false)) { error in
            guard case CodexLocalSSHConfigurator.ConfigError.unsafeFileSystemTarget = error else {
                return XCTFail("组可写 Include 文件应报 unsafeFileSystemTarget，实际：\(error)")
            }
        }
        let probeBadInclude = await CodexSharedSetupChecks.probeTarget(
            "127.0.0.1",
            configurator: configurator2,
            runProbe: { _, _, _, stdin in CommandResult(status: 0, stdout: stdin ?? Data(), stderr: Data()) }
        )
        XCTAssertFalse(probeBadInclude)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker2.path), "Include 树内不安全来源的 Match exec 绝不得执行")

        // 3. 即便权限是 0600，被动只读评估也必须拒绝 Match exec / !exec / exec=，禁止在 ssh -G 中执行外部 shell！
        let execHome = tempHome.appendingPathComponent("final-p0-1-match-exec", isDirectory: true)
        try FileManager.default.createDirectory(at: execHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        _ = Darwin.chmod(execHome.appendingPathComponent(".ssh").path, 0o700)
        let marker3 = execHome.appendingPathComponent("pwned-0600-exec")
        let configurator3 = makeConfigurator(home: execHome, username: "alice", systemSSHConfigPath: nil)
        for rule in [
            "Match exec \"touch '\(marker3.path)'\"\n    User alice\n",
            "Match host * !exec \"touch '\(marker3.path)'\"\n    User alice\n",
            "Match all exec=\"touch '\(marker3.path)'\"\n    User alice\n",
        ] {
            try rule.write(to: configurator3.sshConfigURL, atomically: true, encoding: .utf8)
            _ = Darwin.chmod(configurator3.sshConfigURL.path, 0o600)
            XCTAssertThrowsError(try configurator3.materializeCurrentSSHConfigForEvaluation(includeSystemConfig: false)) { error in
                guard case CodexLocalSSHConfigurator.ConfigError.effectiveConfigConflict = error else {
                    return XCTFail("Match exec 应报 effectiveConfigConflict，实际：\(error)")
                }
            }
            let probeExec = await CodexSharedSetupChecks.probeTarget(
                "127.0.0.1",
                configurator: configurator3,
                runProbe: { _, _, _, stdin in CommandResult(status: 0, stdout: stdin ?? Data(), stderr: Data()) }
            )
            XCTAssertFalse(probeExec)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker3.path), "被动评估绝不得执行 Match exec：\(rule)")
        }
    }

    // MARK: - Final Round P0-2: Reject Group/World-Writable authorized_keys & .ssh Without Tightening

    func testFinal_P0_2RejectsGroupOrWorldWritableAuthorizedKeysAndSSHDirectoryWithoutTightening() async throws {
        // 1. authorized_keys 为 0664（组可写）和 0666（全局可写）：必须拒绝采纳且绝不收紧权限激活 StrictModes 拒绝的授权！
        let existingAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIUntrustedStrictModesKey1234567890123456 untrusted@host\n"
        for unsafeMode in [0o664, 0o666] {
            let authHome = tempHome.appendingPathComponent("final-p0-2-auth-\(String(unsafeMode, radix: 8))", isDirectory: true)
            try FileManager.default.createDirectory(at: authHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
            _ = Darwin.chmod(authHome.appendingPathComponent(".ssh").path, 0o700)
            let cfg = makeConfigurator(home: authHome, username: "alice", systemSSHConfigPath: nil)
            try existingAuth.write(to: cfg.authorizedKeysURL, atomically: true, encoding: .utf8)
            XCTAssertEqual(Darwin.chmod(cfg.authorizedKeysURL.path, mode_t(unsafeMode)), 0)

            let inspected = await cfg.inspect()
            XCTAssertTrue(inspected.hasUnsafeFileSystemState)
            XCTAssertFalse(inspected.isReady)

            do {
                try await cfg.configure(verifyConnection: false)
                XCTFail("权限 \(String(unsafeMode, radix: 8)) 的 authorized_keys 必须拒绝采纳")
            } catch CodexLocalSSHConfigurator.ConfigError.unsafeFileSystemTarget {
                // 预期
            }
            XCTAssertEqual(try posixPermissions(of: cfg.authorizedKeysURL), unsafeMode, "绝不得收紧组/全局可写的 authorized_keys 权限")
            XCTAssertEqual(try String(contentsOf: cfg.authorizedKeysURL, encoding: .utf8), existingAuth)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cfg.mimiSSHDirectory.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: cfg.stateFileURL.path))
        }

        // 2. ~/.ssh 目录为 0775（组可写）和 0777（全局可写）：同样必须拒绝采纳且绝不收紧 ~/.ssh 权限！
        for unsafeDirMode in [0o775, 0o777] {
            let dirHome = tempHome.appendingPathComponent("final-p0-2-dir-\(String(unsafeDirMode, radix: 8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dirHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
            let cfg = makeConfigurator(home: dirHome, username: "alice", systemSSHConfigPath: nil)
            try existingAuth.write(to: cfg.authorizedKeysURL, atomically: true, encoding: .utf8)
            XCTAssertEqual(Darwin.chmod(cfg.authorizedKeysURL.path, 0o600), 0)
            XCTAssertEqual(Darwin.chmod(cfg.sshDirectory.path, mode_t(unsafeDirMode)), 0)

            let inspected = await cfg.inspect()
            XCTAssertTrue(inspected.hasUnsafeFileSystemState)
            XCTAssertFalse(inspected.isReady)

            do {
                try await cfg.configure(verifyConnection: false)
                XCTFail("权限 \(String(unsafeDirMode, radix: 8)) 的 ~/.ssh 目录必须拒绝采纳")
            } catch CodexLocalSSHConfigurator.ConfigError.unsafeFileSystemTarget {
                // 预期
            }
            XCTAssertEqual(try posixPermissions(of: cfg.sshDirectory), unsafeDirMode, "绝不得收紧组/全局可写的 ~/.ssh 权限")
            XCTAssertEqual(try String(contentsOf: cfg.authorizedKeysURL, encoding: .utf8), existingAuth)
            XCTAssertFalse(FileManager.default.fileExists(atPath: cfg.mimiSSHDirectory.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: cfg.stateFileURL.path))
        }
    }

    // MARK: - Scope Cut & Security Regressions (Verify-Only, Unsafe Rollback, Frozen ssh -G, Inode Staging, Transient I/O)

    func testExistingConfigIsVerifyOnlyNeverRotatesKeysOrOverwritesPendingTransaction() async throws {
        let verifyHome = tempHome.appendingPathComponent("scope-verify-only", isDirectory: true)
        try FileManager.default.createDirectory(at: verifyHome, withIntermediateDirectories: true)
        let cfg = makeConfigurator(home: verifyHome, username: "alice", systemSSHConfigPath: nil)
        try await cfg.configure(verifyConnection: true)

        var privStBefore = stat()
        var pubStBefore = stat()
        XCTAssertEqual(Darwin.lstat(cfg.privateKeyURL.path, &privStBefore), 0)
        XCTAssertEqual(Darwin.lstat(cfg.publicKeyURL.path, &pubStBefore), 0)
        let privDataBefore = try Data(contentsOf: cfg.privateKeyURL)

        // 1. 已有健康配置再次调用 configure() 只做校验，不换钥、不改写磁盘文件。
        try await cfg.configure(verifyConnection: true)
        var privStAfter = stat()
        var pubStAfter = stat()
        XCTAssertEqual(Darwin.lstat(cfg.privateKeyURL.path, &privStAfter), 0)
        XCTAssertEqual(Darwin.lstat(cfg.publicKeyURL.path, &pubStAfter), 0)
        XCTAssertEqual(privStAfter.st_ino, privStBefore.st_ino)
        XCTAssertEqual(pubStAfter.st_ino, pubStBefore.st_ino)
        XCTAssertEqual(try Data(contentsOf: cfg.privateKeyURL), privDataBefore)

        // 2. 删除私钥后再次调用 configure()：绝不轮换生成新密钥，必须拒绝并提示先移除。
        try FileManager.default.removeItem(at: cfg.privateKeyURL)
        do {
            try await cfg.configure(verifyConnection: false)
            XCTFail("已有配置缺少私钥时不得轮换生成新密钥")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingKeyFiles {
            // 预期
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfg.privateKeyURL.path))

        // 3. 首次配置崩溃留下 pendingTransaction 后再次 configure()：绝不覆盖 pendingTransaction。
        let pendingHome = tempHome.appendingPathComponent("scope-pending-no-overwrite", isDirectory: true)
        try FileManager.default.createDirectory(at: pendingHome, withIntermediateDirectories: true)
        let crashingCfg = makeConfigurator(
            home: pendingHome,
            username: "alice",
            systemSSHConfigPath: nil,
            simulateHardCrashPoint: .afterAuthorizedKeysCommit
        )
        do {
            try await crashingCfg.configure(verifyConnection: true)
            XCTFail("应触发模拟崩溃")
        } catch is CodexLocalSSHConfigurator.SimulatedHardCrashError {}
        let stateBeforeRetry = try Data(contentsOf: crashingCfg.stateFileURL)

        let secondAttempt = makeConfigurator(home: pendingHome, username: "alice", systemSSHConfigPath: nil)
        do {
            try await secondAttempt.configure(verifyConnection: false)
            XCTFail("存在未完成 pendingTransaction 时再次配置必须拒绝，不得覆盖记录")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingKeyFiles {
            // 预期
        }
        XCTAssertEqual(try Data(contentsOf: crashingCfg.stateFileURL), stateBeforeRetry, "pendingTransaction 绝不得被覆盖")
    }

    func testRollbackRefusesUnsafeGroupOrWorldWritableAuthorizedKeysAndConfigWithoutTighteningOrPreservingEntries() async throws {
        // 1. 配置进行中 authorized_keys 被改成 0666 并追加未授权公钥，随后验连失败触发回滚：
        //    回滚必须直接拒绝修改 authorized_keys，绝不将其重写为 0600 激活其中条目！
        let authHome = tempHome.appendingPathComponent("p0-2-rollback-auth-unsafe", isDirectory: true)
        try FileManager.default.createDirectory(at: authHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        _ = Darwin.chmod(authHome.appendingPathComponent(".ssh").path, 0o700)
        let origAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOrigSafeKey1234567890123456789012345678 orig@host\n"
        let attackerKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAttackerKeyMustNotActivate123456789012 attacker@evil\n"
        let authURL = authHome.appendingPathComponent(".ssh/authorized_keys")
        try origAuth.write(to: authURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(Darwin.chmod(authURL.path, 0o600), 0)

        let failingAuthCfg = makeConfigurator(
            home: authHome,
            username: "alice",
            systemSSHConfigPath: nil,
            sshExitStatus: 255,
            sshStderr: "Connection refused",
            beforeVerifySSH: {
                let current = try String(contentsOf: authURL, encoding: .utf8)
                try (current + attackerKey).write(to: authURL, atomically: true, encoding: .utf8)
                _ = Darwin.chmod(authURL.path, 0o666)
            }
        )
        do {
            try await failingAuthCfg.configure(verifyConnection: true)
            XCTFail("验连与不安全回滚必须报错")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .fileOperationFailed(let detail) = error else {
                return XCTFail("期望 fileOperationFailed 报告回滚被拒，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("chmod 600 ~/.ssh/authorized_keys"), "应包含明确手动修复提示：\(detail)")
        }
        // 关键：权限仍为 0666（绝不能收紧为 0600 激活 attackerKey！），且状态保留以便用户手动核对修复后移除。
        XCTAssertEqual(try posixPermissions(of: authURL), 0o666, "回滚绝不得将组/全局可写的 authorized_keys 收紧为 0600")
        let inspectedUnsafeAuth = await failingAuthCfg.inspect()
        XCTAssertTrue(inspectedUnsafeAuth.hasUnsafeFileSystemState)
        XCTAssertTrue(inspectedUnsafeAuth.isManaged)

        // 2. 配置进行中 ~/.ssh/config 被改成 0666 并改动，随后验连失败触发回滚：同样绝不收紧权限或改写！
        let cfgHome = tempHome.appendingPathComponent("p0-2-rollback-cfg-unsafe", isDirectory: true)
        try FileManager.default.createDirectory(at: cfgHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        _ = Darwin.chmod(cfgHome.appendingPathComponent(".ssh").path, 0o700)
        let cfgURL = cfgHome.appendingPathComponent(".ssh/config")
        try "Host keep\n    HostName 10.0.0.1\n".write(to: cfgURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(Darwin.chmod(cfgURL.path, 0o600), 0)

        let failingCfg = makeConfigurator(
            home: cfgHome,
            username: "alice",
            systemSSHConfigPath: nil,
            sshExitStatus: 255,
            sshStderr: "Connection refused",
            beforeVerifySSH: {
                let current = try String(contentsOf: cfgURL, encoding: .utf8)
                try (current + "\nHost injected\n    HostName 10.9.9.9\n").write(to: cfgURL, atomically: true, encoding: .utf8)
                _ = Darwin.chmod(cfgURL.path, 0o666)
            }
        )
        do {
            try await failingCfg.configure(verifyConnection: true)
            XCTFail("config 变为 0666 后回滚必须拒绝修改")
        } catch let error as CodexLocalSSHConfigurator.ConfigError {
            guard case .fileOperationFailed(let detail) = error else {
                return XCTFail("期望 fileOperationFailed，实际：\(error)")
            }
            XCTAssertTrue(detail.contains("chmod 600 ~/.ssh/config"), "应包含明确手动修复提示：\(detail)")
        }
        XCTAssertEqual(try posixPermissions(of: cfgURL), 0o666, "回滚绝不得自动收紧不安全的 ~/.ssh/config 权限")

        // 3. 已存在的安全权限（~/.ssh 0755、config 0644）配置与撤销后保持原权限不变，绝不擅自 chmod。
        let keepModeHome = tempHome.appendingPathComponent("p0-2-keep-safe-modes", isDirectory: true)
        try FileManager.default.createDirectory(at: keepModeHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        let keepCfg = makeConfigurator(home: keepModeHome, username: "alice", systemSSHConfigPath: nil)
        try "Host work\n    HostName 10.1.1.1\n".write(to: keepCfg.sshConfigURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(Darwin.chmod(keepCfg.sshDirectory.path, 0o755), 0)
        XCTAssertEqual(Darwin.chmod(keepCfg.sshConfigURL.path, 0o644), 0)
        try await keepCfg.configure(verifyConnection: false)
        XCTAssertEqual(try posixPermissions(of: keepCfg.sshDirectory), 0o755)
        XCTAssertEqual(try posixPermissions(of: keepCfg.sshConfigURL), 0o644)
        try await keepCfg.remove()
        XCTAssertEqual(try posixPermissions(of: keepCfg.sshDirectory), 0o755)
        XCTAssertEqual(try posixPermissions(of: keepCfg.sshConfigURL), 0o644)
    }

    func testSSHGAlwaysUsesFrozenSnapshotAndNeverReadsLiveFiles() async throws {
        let frozenHome = tempHome.appendingPathComponent("p0-1-frozen-only", isDirectory: true)
        try FileManager.default.createDirectory(at: frozenHome, withIntermediateDirectories: true)
        let sshGArgsBox = IsolatedArgsRecorder()
        let cfg = CodexLocalSSHConfigurator(
            homeDirectory: frozenHome,
            username: "alice",
            systemSSHConfigPath: nil,
            runCommand: { executable, arguments, timeout, standardInput in
                if executable.lastPathComponent == "ssh-keygen" {
                    return try await CodexLocalSSHConfigurator.defaultCommandRunner(
                        executable: executable,
                        arguments: arguments,
                        timeout: timeout,
                        standardInput: standardInput
                    )
                }
                if executable.lastPathComponent == "ssh", arguments.first == "-G" {
                    await sshGArgsBox.record(arguments)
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
            }
        )

        try await cfg.configure(verifyConnection: true)
        _ = await cfg.inspect()

        let recorded = await sshGArgsBox.all
        XCTAssertFalse(recorded.isEmpty)
        for args in recorded {
            guard let fIdx = args.firstIndex(of: "-F"), fIdx + 1 < args.count else {
                return XCTFail("每次 ssh -G 都必须携带 -F 指向冻结快照：\(args)")
            }
            XCTAssertNotEqual(args[fIdx + 1], cfg.sshConfigURL.path, "ssh -G 绝不得直接读取实时 ~/.ssh/config：\(args)")
        }

        // 不带 -F 直接调用 resolveEffectiveSSHConfig(rawArguments:) 必须被拒绝。
        do {
            _ = try await cfg.resolveEffectiveSSHConfig(rawArguments: [CodexLocalSSHConfigurator.hostAlias])
            XCTFail("缺少 -F 冻结快照参数的 ssh -G 必须被拒绝")
        } catch CodexLocalSSHConfigurator.ConfigError.effectiveConfigConflict {
            // 预期
        }
    }

    func testSystemSSHKeygenZeroCopyAndStagingQuarantineCleanupOnlyDeletesRecordedInodes() async throws {
        // 1. 首次配置调用系统 /usr/bin/ssh-keygen 在 ~/.ssh/mimi/ 内生成 Ed25519 密钥对，ssh-keygen -y/-lf 与记录完全一致，不写额外临时私钥副本。
        let compatHome = tempHome.appendingPathComponent("openssh-keygen-compat", isDirectory: true)
        try FileManager.default.createDirectory(at: compatHome, withIntermediateDirectories: true)
        let keygenCallsBox = IsolatedArgsRecorder()
        let compatCfg = CodexLocalSSHConfigurator(
            homeDirectory: compatHome,
            username: "alice",
            systemSSHConfigPath: nil,
            runCommand: { executable, arguments, timeout, standardInput in
                if executable.lastPathComponent == "ssh-keygen" {
                    await keygenCallsBox.record(arguments)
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
                return CommandResult(status: 0, stdout: standardInput ?? Data(), stderr: Data())
            }
        )
        try await compatCfg.configure(verifyConnection: false)

        let recordedKeygen = await keygenCallsBox.all
        XCTAssertTrue(
            recordedKeygen.contains(where: { $0.contains("-t") && $0.contains("ed25519") }),
            "首次配置应通过系统 /usr/bin/ssh-keygen -t ed25519 生成密钥：\(recordedKeygen)"
        )
        for args in recordedKeygen {
            if let fIdx = args.firstIndex(of: "-f"), fIdx + 1 < args.count {
                XCTAssertTrue(
                    args[fIdx + 1].hasPrefix(compatCfg.mimiSSHDirectory.path + "/"),
                    "ssh-keygen 目标路径必须位于 ~/.ssh/mimi/ 内，不得产生临时目录副本：\(args)"
                )
            }
        }

        let pubText = try String(contentsOf: compatCfg.publicKeyURL, encoding: .utf8)
        let expectedPubBody = try XCTUnwrap(CodexLocalSSHConfigurator.extractPublicKeyBody(from: pubText))
        let expectedFP = try XCTUnwrap(CodexLocalSSHConfigurator.computeOpenSSHSHA256Fingerprint(fromKeyBody: expectedPubBody))

        let derivedResult = try await CodexLocalSSHConfigurator.defaultCommandRunner(
            executable: URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
            arguments: ["-y", "-P", "", "-f", compatCfg.privateKeyURL.path],
            timeout: .seconds(10)
        )
        XCTAssertEqual(derivedResult.status, 0, derivedResult.stderrText)
        XCTAssertEqual(
            CodexLocalSSHConfigurator.extractPublicKeyBody(from: derivedResult.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)),
            expectedPubBody
        )

        let fpResult = try await CodexLocalSSHConfigurator.defaultCommandRunner(
            executable: URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
            arguments: ["-lf", compatCfg.privateKeyURL.path],
            timeout: .seconds(10)
        )
        XCTAssertEqual(fpResult.status, 0, fpResult.stderrText)
        XCTAssertTrue(fpResult.stdoutText.contains(expectedFP), "ssh-keygen -lf 指纹必须与计算一致：\(fpResult.stdoutText)")

        // 2. staging 隔离清理必须严格核验目录与文件 inode：若目录或其中文件被同用户替换为不同 inode，或存在未知文件，绝不误删！
        let stageHome = tempHome.appendingPathComponent("inode-staging-guard", isDirectory: true)
        let cfg = makeConfigurator(home: stageHome, username: "alice", systemSSHConfigPath: nil)
        try FileManager.default.createDirectory(at: cfg.mimiSSHDirectory, withIntermediateDirectories: true)
        let dirName = "\(CodexLocalSSHConfigurator.keyStagingDirectoryPrefix)\(UUID().uuidString)"
        let stageDir = cfg.mimiSSHDirectory.appendingPathComponent(dirName, isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: false)
        let privFile = stageDir.appendingPathComponent(CodexLocalSSHConfigurator.keyFileName)
        let pubFile = stageDir.appendingPathComponent("\(CodexLocalSSHConfigurator.keyFileName).pub")
        try Data("orig-priv".utf8).write(to: privFile)
        try Data("orig-pub".utf8).write(to: pubFile)

        var dirSt = stat()
        var privSt = stat()
        var pubSt = stat()
        XCTAssertEqual(Darwin.lstat(stageDir.path, &dirSt), 0)
        XCTAssertEqual(Darwin.lstat(privFile.path, &privSt), 0)
        XCTAssertEqual(Darwin.lstat(pubFile.path, &pubSt), 0)

        let artifact = CodexLocalSSHConfigurator.StagedKeyArtifact(
            directoryName: dirName,
            directoryIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: dirSt.st_dev, ino: dirSt.st_ino),
            privateKeyIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: privSt.st_dev, ino: privSt.st_ino),
            publicKeyIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: pubSt.st_dev, ino: pubSt.st_ino)
        )

        // 替换私钥文件为新 inode：staging 清理必须拒绝删除替换文件！
        try FileManager.default.removeItem(at: privFile)
        let replacementPriv = Data("REPLACEMENT-KEY-MUST-SURVIVE".utf8)
        try replacementPriv.write(to: privFile)
        XCTAssertFalse(cfg.cleanupStagedKeyArtifact(artifact), "文件 inode 变化后 staging 清理必须拒绝删除")
        XCTAssertEqual(try Data(contentsOf: privFile), replacementPriv, "同名替换文件绝不得被 staging 清理误删")

        // 替换整个 staging 目录为新 inode：同样必须拒绝删除其中文件！
        let wrongDirArtifact = CodexLocalSSHConfigurator.StagedKeyArtifact(
            directoryName: dirName,
            directoryIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: dirSt.st_dev, ino: dirSt.st_ino &+ 999999),
            privateKeyIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: privSt.st_dev, ino: privSt.st_ino),
            publicKeyIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: pubSt.st_dev, ino: pubSt.st_ino)
        )
        XCTAssertFalse(cfg.cleanupStagedKeyArtifact(wrongDirArtifact), "目录 inode 不匹配时 staging 清理必须拒绝")
        XCTAssertEqual(try Data(contentsOf: privFile), replacementPriv)

        // 目录中出现未知文件时：拒绝删除任何文件并完整保留目录。
        var curPrivSt = stat()
        var curPubSt = stat()
        XCTAssertEqual(Darwin.lstat(privFile.path, &curPrivSt), 0)
        XCTAssertEqual(Darwin.lstat(pubFile.path, &curPubSt), 0)
        let matchingArtifact = CodexLocalSSHConfigurator.StagedKeyArtifact(
            directoryName: dirName,
            directoryIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: dirSt.st_dev, ino: dirSt.st_ino),
            privateKeyIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: curPrivSt.st_dev, ino: curPrivSt.st_ino),
            publicKeyIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: curPubSt.st_dev, ino: curPubSt.st_ino)
        )
        let unexpectedFile = stageDir.appendingPathComponent("user-note.txt")
        try Data("keep".utf8).write(to: unexpectedFile)
        XCTAssertFalse(cfg.cleanupStagedKeyArtifact(matchingArtifact), "目录中存在未知文件时必须拒绝清理")
        XCTAssertTrue(FileManager.default.fileExists(atPath: privFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unexpectedFile.path))
        try FileManager.default.removeItem(at: unexpectedFile)

        // 记录当前真实 inode 且目录无未知条目时，隔离核验后精准删除并移除目录。
        XCTAssertTrue(cfg.cleanupStagedKeyArtifact(matchingArtifact))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stageDir.path))
    }

    func testRollbackRetainsKeyOwnershipRecordAfterPermissionsOnlyChangeSoRemoveCanCleanUp() async throws {
        // 1. 生成密钥发布后仅被 chmod 0400，随后后续写入失败触发回滚：
        //    回滚不得删掉所有权记录而留下密钥；inspect 保留撤销入口，Remove 必须按指纹识别并彻底清理 0400 密钥与状态文件！
        let permHome = tempHome.appendingPathComponent("p1-rollback-chmod-0400", isDirectory: true)
        try FileManager.default.createDirectory(at: permHome, withIntermediateDirectories: true)
        let privURL = permHome.appendingPathComponent(".ssh/mimi/\(CodexLocalSSHConfigurator.keyFileName)")
        let pubURL = permHome.appendingPathComponent(".ssh/mimi/\(CodexLocalSSHConfigurator.keyFileName).pub")

        let failingCfg = makeConfigurator(
            home: permHome,
            username: "alice",
            systemSSHConfigPath: nil,
            beforeAtomicCommit: { targetURL in
                if targetURL.lastPathComponent == CodexLocalSSHConfigurator.mimiConfigFileName {
                    _ = Darwin.chmod(privURL.path, 0o400)
                    _ = Darwin.chmod(pubURL.path, 0o400)
                    throw CodexLocalSSHConfigurator.ConfigError.fileOperationFailed("模拟 mimi/config 写入失败")
                }
            }
        )
        do {
            try await failingCfg.configure(verifyConnection: false)
            XCTFail("后续写入失败且密钥权限变化阻断回滚时必须报错")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed {
            // 预期：回滚未能删掉已改权的密钥并保留状态记录
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: privURL.path), "已改权私钥在回滚期间应被保全")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pubURL.path), "已改权公钥在回滚期间应被保全")
        XCTAssertTrue(FileManager.default.fileExists(atPath: failingCfg.stateFileURL.path), "回滚保留密钥时绝不得删除所有权记录")

        let inspected = await failingCfg.inspect()
        XCTAssertTrue(inspected.isManaged, "保留所有权记录后 inspect 必须保持已托管以暴露撤销入口")
        XCTAssertTrue(inspected.keyExists, "仅权限变为 0400 的 Mimi 密钥仍应通过指纹归属核验")

        let cleanRemover = makeConfigurator(home: permHome, username: "alice", systemSSHConfigPath: nil)
        try await cleanRemover.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: privURL.path), "Remove 必须识别并清理仅改权的 Mimi 私钥")
        XCTAssertFalse(FileManager.default.fileExists(atPath: pubURL.path), "Remove 必须识别并清理仅改权的 Mimi 公钥")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanRemover.mimiSSHDirectory.path), "清理后空 ~/.ssh/mimi 应被移除")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanRemover.stateFileURL.path), "清理完成后状态文件应被移除")
        let managedAfterRemove = await cleanRemover.inspect().isManaged
        XCTAssertFalse(managedAfterRemove)

        // 2. 对照：若私钥在回滚前被替换为外部不同密钥，回滚同样保留记录，但 Remove 核验指纹不匹配时仍绝不误删外部替换私钥！
        let replacedHome = tempHome.appendingPathComponent("p1-rollback-replaced-key", isDirectory: true)
        try FileManager.default.createDirectory(at: replacedHome, withIntermediateDirectories: true)
        let replacedPrivURL = replacedHome.appendingPathComponent(".ssh/mimi/\(CodexLocalSSHConfigurator.keyFileName)")
        let replacementSentinel = Data("EXTERNAL-USER-KEY-MUST-NOT-BE-DELETED\n".utf8)

        let replacedCfg = makeConfigurator(
            home: replacedHome,
            username: "alice",
            systemSSHConfigPath: nil,
            beforeAtomicCommit: { targetURL in
                if targetURL.lastPathComponent == CodexLocalSSHConfigurator.mimiConfigFileName {
                    try FileManager.default.removeItem(at: replacedPrivURL)
                    try replacementSentinel.write(to: replacedPrivURL)
                    _ = Darwin.chmod(replacedPrivURL.path, 0o600)
                    throw CodexLocalSSHConfigurator.ConfigError.fileOperationFailed("模拟后续写入失败")
                }
            }
        )
        do {
            try await replacedCfg.configure(verifyConnection: false)
            XCTFail("后续写入失败必须报错")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed {}

        let replacedRemover = makeConfigurator(home: replacedHome, username: "alice", systemSSHConfigPath: nil)
        do {
            try await replacedRemover.remove()
            XCTFail("指纹不匹配的外部替换私钥在 Remove 时必须报错并保留")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingKeyFiles {}
        XCTAssertEqual(try Data(contentsOf: replacedPrivURL), replacementSentinel, "外部替换的异指纹私钥绝不得被 Remove 误删")
    }

    func testTransientIOErrorDuringRemoveDoesNotSetPersistentConflictFlagBlockingRetry() async throws {
        let retryHome = tempHome.appendingPathComponent("p2-2-transient-io-retry", isDirectory: true)
        try FileManager.default.createDirectory(at: retryHome, withIntermediateDirectories: true)
        let setupCfg = makeConfigurator(home: retryHome, username: "alice", systemSSHConfigPath: nil)
        try await setupCfg.configure(verifyConnection: true)

        // 首次 remove 在删除 known_hosts 前遇到临时 I/O 错误：不得置位 knownHostsConflict 阻断重试。
        let transientFailRemover = makeConfigurator(
            home: retryHome,
            username: "alice",
            systemSSHConfigPath: nil,
            beforeAtomicCommit: { targetURL in
                if targetURL.lastPathComponent == CodexLocalSSHConfigurator.knownHostsFileName {
                    throw CodexLocalSSHConfigurator.ConfigError.fileOperationFailed("模拟临时 I/O 错误")
                }
            }
        )
        do {
            try await transientFailRemover.remove()
            XCTFail("临时 I/O 错误应向上报告")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed {}

        // 重试 remove() 必须直接识别匹配版本的 known_hosts 并彻底清理！
        let retryRemover = makeConfigurator(home: retryHome, username: "alice", systemSSHConfigPath: nil)
        try await retryRemover.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.knownHostsURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.stateFileURL.path))
        let managedAfterRetry = await retryRemover.inspect().isManaged
        XCTAssertFalse(managedAfterRetry)
    }

    // MARK: - Final Round P1-2: Rollback Must Preserve External Deletions of authorized_keys & config

    func testFinal_P1_2RollbackPreservesExternallyDeletedAuthorizedKeysAndSSHConfig() async throws {
        // 1. 外部在 Mimi 写入后删除了 authorized_keys（吊销访问）：验连失败回滚绝不能重建原 authorized_keys！
        let authDelHome = tempHome.appendingPathComponent("final-p1-2-auth-deleted", isDirectory: true)
        try FileManager.default.createDirectory(at: authDelHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        let origAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIRevokedKeyMustStayDeleted12345678901234 revoked@host\n"
        let origConfig = "Host keep-me\n    HostName 10.9.9.9\n"
        try origAuth.write(to: authDelHome.appendingPathComponent(".ssh/authorized_keys"), atomically: true, encoding: .utf8)
        try origConfig.write(to: authDelHome.appendingPathComponent(".ssh/config"), atomically: true, encoding: .utf8)

        let authURL = authDelHome.appendingPathComponent(".ssh/authorized_keys")
        let cfgAuthDeleted = makeConfigurator(
            home: authDelHome,
            username: "alice",
            sshExitStatus: 255,
            sshStderr: "Connection refused",
            beforeVerifySSH: {
                try FileManager.default.removeItem(at: authURL)
            }
        )
        do {
            try await cfgAuthDeleted.configure(verifyConnection: true)
            XCTFail("验连失败必须报错并回滚")
        } catch CodexLocalSSHConfigurator.ConfigError.verificationFailed {
            // 预期
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: authURL.path), "回滚绝不得重建外部已删除的 authorized_keys（避免恢复被吊销访问）")
        XCTAssertEqual(try String(contentsOf: cfgAuthDeleted.sshConfigURL, encoding: .utf8), origConfig, "未改动的 config 应正常回滚恢复")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfgAuthDeleted.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfgAuthDeleted.mimiSSHDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfgAuthDeleted.stateFileURL.path))

        // 2. 外部在 Mimi 写入后删除了 ~/.ssh/config：验连失败回滚绝不能重建原 ~/.ssh/config！
        let cfgDelHome = tempHome.appendingPathComponent("final-p1-2-cfg-deleted", isDirectory: true)
        try FileManager.default.createDirectory(at: cfgDelHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        try origAuth.write(to: cfgDelHome.appendingPathComponent(".ssh/authorized_keys"), atomically: true, encoding: .utf8)
        try origConfig.write(to: cfgDelHome.appendingPathComponent(".ssh/config"), atomically: true, encoding: .utf8)

        let cfgURL = cfgDelHome.appendingPathComponent(".ssh/config")
        let cfgConfigDeleted = makeConfigurator(
            home: cfgDelHome,
            username: "alice",
            sshExitStatus: 255,
            sshStderr: "Connection refused",
            beforeVerifySSH: {
                try FileManager.default.removeItem(at: cfgURL)
            }
        )
        do {
            try await cfgConfigDeleted.configure(verifyConnection: true)
            XCTFail("验连失败必须报错并回滚")
        } catch CodexLocalSSHConfigurator.ConfigError.verificationFailed {
            // 预期
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfgURL.path), "回滚绝不得重建外部已删除的 ~/.ssh/config")
        XCTAssertEqual(try String(contentsOf: cfgConfigDeleted.authorizedKeysURL, encoding: .utf8), origAuth, "未改动的 authorized_keys 应正常回滚恢复")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfgConfigDeleted.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfgConfigDeleted.mimiSSHDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfgConfigDeleted.stateFileURL.path))
    }

    // MARK: - Final Round P1-3: Register Staging Inodes Before Key Write & Clean Across Actual Process Exit (SIGKILL)

    func testFinal_P1_3PreRegisteredStagingArtifactCleanedAfterRealSIGKILLProcessExit() async throws {
#if !DEBUG
        throw XCTSkip("真实 SIGKILL 暂存崩溃测试辅助入口仅在 Debug 构建编译。")
#else
        let hostExecutable = try XCTUnwrap(Bundle.main.executableURL, "测试宿主可执行文件应存在")
        let crashHome = tempHome.appendingPathComponent("final-p1-3-sigkill", isDirectory: true)
        try FileManager.default.createDirectory(at: crashHome, withIntermediateDirectories: true)

        // 启动真实子进程执行 configure()，在独占写入暂存私钥并持久化 inode 后立刻 SIGKILL 终止进程（完全跳过 Swift defer）。
        let process = Process()
        process.executableURL = hostExecutable
        process.arguments = []
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "XCTestConfigurationFilePath")
        env["MIMI_TEST_SSH_CRASH_STAGING_HOME"] = crashHome.path
        process.environment = env
        try process.run()

        // 有界等待（最多 15 秒），防止辅助入口不可用或异常时测试无限挂起。
        let deadline = Date().addingTimeInterval(15)
        while process.isRunning && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        if process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
            XCTFail("真实 SIGKILL 崩溃恢复测试子进程在 15 秒内未退出")
            return
        }

        XCTAssertEqual(process.terminationReason, .uncaughtSignal, "子进程应由真实信号终止而非正常退出")
        XCTAssertEqual(process.terminationStatus, SIGKILL, "子进程应由 SIGKILL 终止以跳过所有 Swift defer")

        let configurator = makeConfigurator(home: crashHome, username: "alice", systemSSHConfigPath: nil)
        // 验证：1) 密钥写入前已落盘登记 staging 目录与文件 inode；2) SIGKILL 确实在 ~/.ssh/mimi/.mimi-keygen-* 遗留了真实私钥且尚未发布。
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.privateKeyURL.path), "SIGKILL 发生在发布前，最终路径不应出现私钥")
        let mimiEntries = try FileManager.default.contentsOfDirectory(atPath: configurator.mimiSSHDirectory.path)
        let stagingDirs = mimiEntries.filter { $0.hasPrefix(CodexLocalSSHConfigurator.keyStagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirs.count, 1, "真实 SIGKILL 后应遗留 1 个密钥暂存目录")
        let stagingDirName = try XCTUnwrap(stagingDirs.first, "应安全解包暂存目录名称")
        let stagingDirURL = configurator.mimiSSHDirectory.appendingPathComponent(stagingDirName, isDirectory: true)
        let stagedPrivateKeyURL = stagingDirURL.appendingPathComponent(CodexLocalSSHConfigurator.keyFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedPrivateKeyURL.path), "SIGKILL 跳过 defer 后暂存私钥应留在磁盘上")

        let stateJSON = try String(contentsOf: configurator.stateFileURL, encoding: .utf8)
        XCTAssertTrue(stateJSON.contains(stagingDirName), "写入私钥前状态文件必须已登记该 staging 目录与 inode")

        // 新实例 inspect 应识别为已托管但未就绪，调用 remove() 必须按 inode 核验彻底清理暂存私钥、暂存目录、空 mimi 目录与状态文件。
        let inspected = await configurator.inspect()
        XCTAssertTrue(inspected.isManaged)
        XCTAssertTrue(inspected.hasPendingTransaction)
        XCTAssertFalse(inspected.isReady)

        try await configurator.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedPrivateKeyURL.path), "remove() 必须清理暂存私钥")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingDirURL.path), "remove() 必须清理暂存目录")
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.mimiSSHDirectory.path), "清理后空 ~/.ssh/mimi 应被移除")
        XCTAssertFalse(FileManager.default.fileExists(atPath: configurator.stateFileURL.path), "清理完成后状态文件应被移除")
        let managedAfterClean = await configurator.inspect().isManaged
        XCTAssertFalse(managedAfterClean)
#endif
    }

    // MARK: - Final Round P1-4: Read-Only Probe Allows Trusted Regular Symlink Config While Writes Refuse

    func testFinal_P1_4ReadOnlyProbeAllowsTrustedSymlinkConfigWhileWritesStillRefuse() async throws {
        let dotHome = tempHome.appendingPathComponent("final-p1-4-symlink", isDirectory: true)
        let dotfilesDir = dotHome.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfilesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dotHome.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        _ = Darwin.chmod(dotfilesDir.path, 0o755)
        _ = Darwin.chmod(dotHome.appendingPathComponent(".ssh").path, 0o700)

        let targetConfig = dotfilesDir.appendingPathComponent("ssh_config")
        let dotfileContent = """
        Host 127.0.0.1
            User alice
            AddressFamily inet
        """
        try dotfileContent.write(to: targetConfig, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(targetConfig.path, 0o644)

        let configurator = makeConfigurator(home: dotHome, username: "alice", systemSSHConfigPath: nil)
        try FileManager.default.createSymbolicLink(at: configurator.sshConfigURL, withDestinationURL: targetConfig)

        // 1. 只读探测与只读 ssh -G 评估允许可信的普通符号链接 config，dotfiles 用户不会失去向导按钮！
        let probeOK = await CodexSharedSetupChecks.probeTarget(
            "127.0.0.1",
            configurator: configurator,
            runProbe: { _, _, _, stdin in CommandResult(status: 0, stdout: stdin ?? Data(), stderr: Data()) }
        )
        XCTAssertTrue(probeOK, "可信普通符号链接 ~/.ssh/config 在只读探测中必须通过")

        let effective = try await configurator.resolveEffectiveSSHConfig(
            configPath: configurator.sshConfigURL.path,
            alias: "127.0.0.1",
            includeSystemConfig: true
        )
        XCTAssertEqual(effective.hostname, "127.0.0.1")
        XCTAssertEqual(effective.user, "alice")

        // 2. 写入路径（configure）仍必须拒绝符号链接且不改动目标文件内容与权限！
        do {
            try await configurator.configure(verifyConnection: false)
            XCTFail("写入路径必须继续拒绝符号链接 ~/.ssh/config")
        } catch CodexLocalSSHConfigurator.ConfigError.unsafeFileSystemTarget {
            // 预期
        }
        XCTAssertEqual(try String(contentsOf: targetConfig, encoding: .utf8), dotfileContent)
        XCTAssertEqual(try posixPermissions(of: targetConfig), 0o644)

        // 3. 若符号链接目标变为组可写（0664），只读探测也必须拒绝！
        _ = Darwin.chmod(targetConfig.path, 0o664)
        let probeWritableTarget = await CodexSharedSetupChecks.probeTarget(
            "127.0.0.1",
            configurator: configurator,
            runProbe: { _, _, _, stdin in CommandResult(status: 0, stdout: stdin ?? Data(), stderr: Data()) }
        )
        XCTAssertFalse(probeWritableTarget, "符号链接指向组/全局可写目标时只读探测必须拒绝")
    }

    // MARK: - Scope 3 P1-1: Never Delete Staging Files Without Recorded Inode

    func testScope3_P1_1StagingCleanupRefusesDeletingFileWithoutRecordedInode() async throws {
        // 1. 直接场景：暂存目录记录了目录 inode，但未记录文件 inode（nil），目录内出现同属主同名常规文件。
        //    cleanupStagedKeyArtifact 与 remove() 均必须保守保留该文件并报错，绝不误删！
        let directHome = tempHome.appendingPathComponent("scope3-p1-1-nil-inode", isDirectory: true)
        let cfg = makeConfigurator(home: directHome, username: "alice", systemSSHConfigPath: nil)
        try FileManager.default.createDirectory(at: cfg.mimiSSHDirectory, withIntermediateDirectories: true)
        _ = Darwin.chmod(cfg.sshDirectory.path, 0o700)
        _ = Darwin.chmod(cfg.mimiSSHDirectory.path, 0o700)

        let dirName = "\(CodexLocalSSHConfigurator.keyStagingDirectoryPrefix)\(UUID().uuidString)"
        let stageDir = cfg.mimiSSHDirectory.appendingPathComponent(dirName, isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: false)
        _ = Darwin.chmod(stageDir.path, 0o700)

        let preExistingSentinel = Data("PREEXISTING-UNOWNED-FILE-MUST-SURVIVE".utf8)
        let stagedPriv = stageDir.appendingPathComponent(CodexLocalSSHConfigurator.keyFileName)
        try preExistingSentinel.write(to: stagedPriv)
        _ = Darwin.chmod(stagedPriv.path, 0o600)

        var dirSt = stat()
        XCTAssertEqual(Darwin.lstat(stageDir.path, &dirSt), 0)
        let missingInodeArtifact = CodexLocalSSHConfigurator.StagedKeyArtifact(
            directoryName: dirName,
            directoryIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: dirSt.st_dev, ino: dirSt.st_ino),
            privateKeyIdentity: nil,
            publicKeyIdentity: nil
        )

        XCTAssertFalse(
            cfg.cleanupStagedKeyArtifact(missingInodeArtifact),
            "缺少已记录文件 inode 时必须保守拒绝清理，绝不得按文件名删除未知文件"
        )
        XCTAssertEqual(try Data(contentsOf: stagedPriv), preExistingSentinel)

        try cfg.saveManagedState(CodexLocalSSHConfigurator.ManagedState(stagedKeyArtifacts: [missingInodeArtifact]))
        do {
            try await cfg.remove()
            XCTFail("暂存目录包含未记录 inode 文件时 remove() 必须报错并保留文件与账本")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed(let detail) {
            XCTAssertTrue(detail.contains(dirName), "错误信息应提示用户手工核对暂存目录：\(detail)")
        }
        XCTAssertEqual(try Data(contentsOf: stagedPriv), preExistingSentinel)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cfg.stateFileURL.path), "未能清理时必须保留状态账本")

        // 用户手工移除未知文件后，空暂存目录可通过 remove() 正常清理。
        try FileManager.default.removeItem(at: stagedPriv)
        try await cfg.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stageDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfg.stateFileURL.path))

        // 2. 端到端场景：ssh-keygen 失败前在暂存目录留下未入账的文件（尚未记录文件 inode）。
        //    configure() 的错误处理不得删除该未记录 inode 的文件，必须保守保留并明确提示用户。
        let e2eHome = tempHome.appendingPathComponent("scope3-p1-1-keygen-partial", isDirectory: true)
        try FileManager.default.createDirectory(at: e2eHome, withIntermediateDirectories: true)
        let partialSentinel = Data("UNRECORDED-PARTIAL-OR-PREEXISTING-KEY".utf8)
        let partialCfg = CodexLocalSSHConfigurator(
            homeDirectory: e2eHome,
            username: "alice",
            systemSSHConfigPath: nil,
            runCommand: { executable, arguments, timeout, standardInput in
                if executable.lastPathComponent == "ssh-keygen" {
                    if let fIdx = arguments.firstIndex(of: "-f"), fIdx + 1 < arguments.count {
                        let targetPath = arguments[fIdx + 1]
                        try partialSentinel.write(to: URL(fileURLWithPath: targetPath))
                    }
                    return CommandResult(status: 1, stdout: Data(), stderr: Data("simulated failure".utf8))
                }
                if executable.lastPathComponent == "ssh", arguments.first == "-G" {
                    return try await CodexLocalSSHConfigurator.defaultCommandRunner(
                        executable: executable,
                        arguments: arguments,
                        timeout: timeout,
                        standardInput: standardInput
                    )
                }
                return CommandResult(status: 0, stdout: standardInput ?? Data(), stderr: Data())
            }
        )
        do {
            try await partialCfg.configure(verifyConnection: false)
            XCTFail("ssh-keygen 失败且遗留未入账文件时 configure() 必须报错")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed(let detail) {
            XCTAssertTrue(detail.contains("保守保留"), "错误应明确说明已保守保留未删除并提示核对：\(detail)")
        }
        let mimiEntries = try FileManager.default.contentsOfDirectory(atPath: partialCfg.mimiSSHDirectory.path)
        let stagingDirs = mimiEntries.filter { $0.hasPrefix(CodexLocalSSHConfigurator.keyStagingDirectoryPrefix) }
        XCTAssertEqual(stagingDirs.count, 1)
        let preservedFile = partialCfg.mimiSSHDirectory
            .appendingPathComponent(stagingDirs[0], isDirectory: true)
            .appendingPathComponent(CodexLocalSSHConfigurator.keyFileName)
        XCTAssertEqual(try Data(contentsOf: preservedFile), partialSentinel, "未记录 inode 的文件绝不得在错误处理器中被删除")
        XCTAssertTrue(FileManager.default.fileExists(atPath: partialCfg.stateFileURL.path))
    }

    // MARK: - Scope 3 P1-2: Record Quarantine Location Before Move & Revalidate Inode During Recovery

    func testScope3_P1_2StagingQuarantinePathRecordedBeforeMoveAndRevalidatedOnRecovery() async throws {
        // 1. 正常中断恢复：remove() 将暂存目录移入隔离目录后立即模拟进程中断。
        //    隔离路径必须在移动前已落盘入账；随后重新执行 remove() 必须复核隔离目录与内部文件 inode 并彻底清理，绝不出现“Remove 成功但文件残留”。
        let recoverHome = tempHome.appendingPathComponent("scope3-p1-2-quarantine-recover", isDirectory: true)
        try FileManager.default.createDirectory(at: recoverHome, withIntermediateDirectories: true)
        let baseCfg = makeConfigurator(home: recoverHome, username: "alice", systemSSHConfigPath: nil)
        try FileManager.default.createDirectory(at: baseCfg.mimiSSHDirectory, withIntermediateDirectories: true)
        _ = Darwin.chmod(baseCfg.sshDirectory.path, 0o700)
        _ = Darwin.chmod(baseCfg.mimiSSHDirectory.path, 0o700)

        let dirName = "\(CodexLocalSSHConfigurator.keyStagingDirectoryPrefix)\(UUID().uuidString)"
        let stageDir = baseCfg.mimiSSHDirectory.appendingPathComponent(dirName, isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: false)
        _ = Darwin.chmod(stageDir.path, 0o700)
        let privFile = stageDir.appendingPathComponent(CodexLocalSSHConfigurator.keyFileName)
        let pubFile = stageDir.appendingPathComponent("\(CodexLocalSSHConfigurator.keyFileName).pub")
        try Data("staged-priv-bytes".utf8).write(to: privFile)
        try Data("staged-pub-bytes".utf8).write(to: pubFile)

        var dirSt = stat()
        var privSt = stat()
        var pubSt = stat()
        XCTAssertEqual(Darwin.lstat(stageDir.path, &dirSt), 0)
        XCTAssertEqual(Darwin.lstat(privFile.path, &privSt), 0)
        XCTAssertEqual(Darwin.lstat(pubFile.path, &pubSt), 0)

        let artifact = CodexLocalSSHConfigurator.StagedKeyArtifact(
            directoryName: dirName,
            directoryIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: dirSt.st_dev, ino: dirSt.st_ino),
            privateKeyIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: privSt.st_dev, ino: privSt.st_ino),
            publicKeyIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: pubSt.st_dev, ino: pubSt.st_ino)
        )
        try baseCfg.saveManagedState(CodexLocalSSHConfigurator.ManagedState(stagedKeyArtifacts: [artifact]))

        let crashingRemover = makeConfigurator(
            home: recoverHome,
            username: "alice",
            systemSSHConfigPath: nil,
            afterStageQuarantineMove: { _ in
                throw CodexLocalSSHConfigurator.SimulatedHardCrashError(point: .afterStageQuarantineMove)
            }
        )
        do {
            try await crashingRemover.remove()
            XCTFail("应触发模拟隔离移动后的进程中断")
        } catch let crash as CodexLocalSSHConfigurator.SimulatedHardCrashError {
            XCTAssertEqual(crash.point, .afterStageQuarantineMove)
        }

        // 断言：原路径已移走，隔离路径中仍保留暂存私钥，且状态账本已记录隔离目录名与 inode。
        XCTAssertFalse(FileManager.default.fileExists(atPath: stageDir.path))
        let persistedState = try XCTUnwrap(try baseCfg.loadManagedState())
        let persistedArtifact = try XCTUnwrap(persistedState.stagedKeyArtifacts.first)
        let recordedQDir = try XCTUnwrap(persistedArtifact.quarantineDirectoryName, "移入隔离目录前必须已持久化隔离目录名")
        XCTAssertNotNil(persistedArtifact.quarantineDirectoryIdentity, "移入隔离目录前必须已持久化隔离目录 inode")
        let quarantinedPriv = baseCfg.mimiSSHDirectory
            .appendingPathComponent(recordedQDir, isDirectory: true)
            .appendingPathComponent("dir", isDirectory: true)
            .appendingPathComponent(CodexLocalSSHConfigurator.keyFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: quarantinedPriv.path), "中断后隔离目录内的暂存私钥应仍在磁盘上")

        // 恢复 remove()：复核隔离目录及文件 inode 并彻底清理，不留残留！
        let recoveryRemover = makeConfigurator(home: recoverHome, username: "alice", systemSSHConfigPath: nil)
        try await recoveryRemover.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: quarantinedPriv.path), "恢复 remove() 必须清理隔离目录内残留暂存私钥")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: baseCfg.mimiSSHDirectory.appendingPathComponent(recordedQDir).path),
            "恢复 remove() 必须清理隔离目录"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: baseCfg.mimiSSHDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: baseCfg.stateFileURL.path))

        // 2. 篡改对抗：隔离移动中断后，若隔离目录内的文件被替换为新 inode，恢复 remove() 必须拒绝删除并保留文件与账本！
        let tamperHome = tempHome.appendingPathComponent("scope3-p1-2-quarantine-tamper", isDirectory: true)
        try FileManager.default.createDirectory(at: tamperHome, withIntermediateDirectories: true)
        let tamperBase = makeConfigurator(home: tamperHome, username: "alice", systemSSHConfigPath: nil)
        try FileManager.default.createDirectory(at: tamperBase.mimiSSHDirectory, withIntermediateDirectories: true)
        _ = Darwin.chmod(tamperBase.sshDirectory.path, 0o700)
        _ = Darwin.chmod(tamperBase.mimiSSHDirectory.path, 0o700)

        let tamperDirName = "\(CodexLocalSSHConfigurator.keyStagingDirectoryPrefix)\(UUID().uuidString)"
        let tamperStageDir = tamperBase.mimiSSHDirectory.appendingPathComponent(tamperDirName, isDirectory: true)
        try FileManager.default.createDirectory(at: tamperStageDir, withIntermediateDirectories: false)
        _ = Darwin.chmod(tamperStageDir.path, 0o700)
        let tamperPriv = tamperStageDir.appendingPathComponent(CodexLocalSSHConfigurator.keyFileName)
        try Data("orig-staged-priv".utf8).write(to: tamperPriv)

        var tDirSt = stat()
        var tPrivSt = stat()
        XCTAssertEqual(Darwin.lstat(tamperStageDir.path, &tDirSt), 0)
        XCTAssertEqual(Darwin.lstat(tamperPriv.path, &tPrivSt), 0)
        let tamperArtifact = CodexLocalSSHConfigurator.StagedKeyArtifact(
            directoryName: tamperDirName,
            directoryIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: tDirSt.st_dev, ino: tDirSt.st_ino),
            privateKeyIdentity: CodexLocalSSHConfigurator.FileIdentity(dev: tPrivSt.st_dev, ino: tPrivSt.st_ino),
            publicKeyIdentity: nil
        )
        try tamperBase.saveManagedState(CodexLocalSSHConfigurator.ManagedState(stagedKeyArtifacts: [tamperArtifact]))

        let tamperCrashRemover = makeConfigurator(
            home: tamperHome,
            username: "alice",
            systemSSHConfigPath: nil,
            afterStageQuarantineMove: { _ in
                throw CodexLocalSSHConfigurator.SimulatedHardCrashError(point: .afterStageQuarantineMove)
            }
        )
        do {
            try await tamperCrashRemover.remove()
            XCTFail("应触发中断")
        } catch is CodexLocalSSHConfigurator.SimulatedHardCrashError {}

        let tamperState = try XCTUnwrap(try tamperBase.loadManagedState())
        let tamperQDir = try XCTUnwrap(tamperState.stagedKeyArtifacts.first?.quarantineDirectoryName)
        let tamperQPriv = tamperBase.mimiSSHDirectory
            .appendingPathComponent(tamperQDir, isDirectory: true)
            .appendingPathComponent("dir", isDirectory: true)
            .appendingPathComponent(CodexLocalSSHConfigurator.keyFileName)
        let replacementSentinel = Data("TAMPERED-IN-QUARANTINE-MUST-NOT-DELETE".utf8)
        try FileManager.default.removeItem(at: tamperQPriv)
        try replacementSentinel.write(to: tamperQPriv)

        let tamperRecovery = makeConfigurator(home: tamperHome, username: "alice", systemSSHConfigPath: nil)
        do {
            try await tamperRecovery.remove()
            XCTFail("隔离目录内文件 inode 被替换后恢复 remove() 必须拒绝删除并报错")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed(let detail) {
            XCTAssertTrue(detail.contains(tamperQDir), "报错信息应包含隔离目录提示：\(detail)")
        }
        XCTAssertEqual(try Data(contentsOf: tamperQPriv), replacementSentinel, "inode 不匹配的替换文件绝不得被删除")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tamperBase.stateFileURL.path), "未能清理时必须保留状态账本")
    }

    func testStagedCleanupPreservesFileReplacedAfterScan() async throws {
        try await assertStagedCleanupPreservesFileReplacedAfterScan(recovery: false)
    }

    func testStagedCleanupRecoveryPreservesFileReplacedAfterScan() async throws {
        try await assertStagedCleanupPreservesFileReplacedAfterScan(recovery: true)
    }

    private func assertStagedCleanupPreservesFileReplacedAfterScan(recovery: Bool) async throws {
        let name = CodexLocalSSHConfigurator.keyFileName
        let base = makeConfigurator(beforeAtomicCommit: { url in
            if url.lastPathComponent == name {
                throw CodexLocalSSHConfigurator.SimulatedHardCrashError(point: .afterStageQuarantineMove)
            }
        })
        do {
            try await base.configure(verifyConnection: false)
            XCTFail("应在密钥发布前留下暂存账本")
        } catch is CodexLocalSSHConfigurator.SimulatedHardCrashError {}
        if recovery {
            let interrupted = makeConfigurator(afterStageQuarantineMove: { _ in
                throw CodexLocalSSHConfigurator.SimulatedHardCrashError(point: .afterStageQuarantineMove)
            })
            do {
                try await interrupted.remove()
                XCTFail("应在移动暂存目录后中断")
            } catch is CodexLocalSSHConfigurator.SimulatedHardCrashError {}
        }
        let external = Data("外部换入的文件".utf8)
        let blocker = Data("外部还原路径占用项".utf8)
        let moved = base.homeDirectory.appendingPathComponent("moved-key")
        let remover = makeConfigurator(afterStagedKeyCleanupScan: { stage in
            let file = stage.appendingPathComponent(name)
            try FileManager.default.moveItem(at: file, to: moved)
            try external.write(to: file)
        }, afterFileQuarantineMove: { quarantine in
            try blocker.write(to: quarantine.appendingPathComponent("dir").appendingPathComponent(name))
        })
        do {
            try await remover.remove()
            XCTFail("并发替换未解决时应报告清理未完成")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed {}
        let artifact = try XCTUnwrap(try base.loadManagedState()?.stagedKeyArtifacts.first)
        let quarantine = base.mimiSSHDirectory.appendingPathComponent(try XCTUnwrap(artifact.quarantineDirectoryName))
        let item = try XCTUnwrap(artifact.fileCleanup)
        XCTAssertEqual(item.originalName, name)
        for retry in [false, true] {
            if retry {
                do {
                    try await makeConfigurator().remove()
                    XCTFail("原名仍被占用时应继续保全隔离项")
                } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed {}
            }
            XCTAssertEqual(try Data(contentsOf: quarantine.appendingPathComponent(item.isolatedName)), external)
            XCTAssertEqual(try Data(contentsOf: quarantine.appendingPathComponent("dir").appendingPathComponent(name)), blocker)
            XCTAssertEqual(try base.loadManagedState()?.stagedKeyArtifacts.first?.fileCleanup, item)
        }
    }

    func testStagedRenamePublicationPreservesReplacedTargetWithoutAuthorizing() async throws {
        try await assertStagedPublicationPreservesReplacedTarget(forceLink: false)
    }

    func testStagedLinkPublicationPreservesReplacedTargetWithoutAuthorizing() async throws {
        try await assertStagedPublicationPreservesReplacedTarget(forceLink: true)
    }

    private func assertStagedPublicationPreservesReplacedTarget(forceLink: Bool) async throws {
        let original = makeConfigurator()
        let authorization = Data("# external authorization\n".utf8)
        try FileManager.default.createDirectory(at: original.sshDirectory, withIntermediateDirectories: true)
        try authorization.write(to: original.authorizedKeysURL)
        let moved = original.homeDirectory.appendingPathComponent("published-key")
        let failing = makeConfigurator(afterStagedKeyPublication: { target in
            guard target == original.publicKeyURL else { return }
            let state = try XCTUnwrap(original.loadManagedState())
            let artifact = try XCTUnwrap(state.pendingTransaction?.stagedKeyArtifact)
            let source = original.mimiSSHDirectory.appendingPathComponent(artifact.directoryName)
                .appendingPathComponent(target.lastPathComponent)
            XCTAssertEqual(FileManager.default.fileExists(atPath: source.path), forceLink)
            // 字节相同的新 inode 也属于外部文件，恢复不能仅凭公钥指纹删除。
            try FileManager.default.moveItem(at: target, to: moved)
            try Data(contentsOf: moved).write(to: target)
        }, forceStagedKeyLinkPublication: forceLink)
        do {
            try await failing.configure(verifyConnection: false)
            XCTFail("目标回读发现换档时应停止配置")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingKeyFiles {}
        XCTAssertEqual(try Data(contentsOf: original.authorizedKeysURL), authorization)
        XCTAssertNotNil(try original.loadManagedState()?.pendingTransaction)
        do {
            try await original.remove()
            XCTFail("恢复应报告外部密钥冲突")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingKeyFiles {}
        XCTAssertEqual(try Data(contentsOf: original.publicKeyURL), try Data(contentsOf: moved))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.privateKeyURL.path))
        XCTAssertEqual(try Data(contentsOf: original.authorizedKeysURL), authorization)
    }

    // MARK: - Scope 3 P1-3: Verify Key Ownership From Captured Bytes Without Live-Path ssh-keygen TOCTOU

    func testScope3_P1_3RemoveVerifiesOwnershipFromCapturedBytesWithoutLivePathSubprocessTOCTOU() async throws {
        let toctouHome = tempHome.appendingPathComponent("scope3-p1-3-no-toctou", isDirectory: true)
        try FileManager.default.createDirectory(at: toctouHome, withIntermediateDirectories: true)

        let setupCfg = makeConfigurator(home: toctouHome, username: "alice", systemSSHConfigPath: nil)
        try await setupCfg.configure(verifyConnection: false)
        let ownedPubText = try String(contentsOf: setupCfg.publicKeyURL, encoding: .utf8)

        // 1. 核验 inspect() 与 remove() 绝不按实时路径启动 /usr/bin/ssh-keygen 子进程，彻底消除两次快照间的 TOCTOU。
        let noSubprocessCfg = CodexLocalSSHConfigurator(
            homeDirectory: toctouHome,
            username: "alice",
            systemSSHConfigPath: nil,
            runCommand: { executable, arguments, timeout, standardInput in
                if executable.lastPathComponent == "ssh-keygen" {
                    XCTFail("inspect/remove 必须从已抓取字节在内存核验私钥归属，不得按实时路径调用 ssh-keygen：\(arguments)")
                }
                return try await CodexLocalSSHConfigurator.defaultCommandRunner(
                    executable: executable,
                    arguments: arguments,
                    timeout: timeout,
                    standardInput: standardInput
                )
            }
        )
        let inspected = await noSubprocessCfg.inspect()
        XCTAssertTrue(inspected.keyExists, "纯内存字节核验应确认 Mimi 私钥归属")
        try await noSubprocessCfg.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.privateKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.publicKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.stateFileURL.path))

        // 2. 对抗验证：即使外部子进程试图在 ssh-keygen -y 期间伪造返回托管公钥，只要抓取到的目标文件字节不是受管私钥，remove() 必须拒绝删除！
        let spoofHome = tempHome.appendingPathComponent("scope3-p1-3-spoof-victim", isDirectory: true)
        try FileManager.default.createDirectory(at: spoofHome, withIntermediateDirectories: true)
        let spoofSetup = makeConfigurator(home: spoofHome, username: "alice", systemSSHConfigPath: nil)
        try await spoofSetup.configure(verifyConnection: false)
        let victimBytes = Data("VICTIM-FILE-REPLACED-AT-PRIVATE-KEY-PATH\n".utf8)
        try victimBytes.write(to: spoofSetup.privateKeyURL)
        _ = Darwin.chmod(spoofSetup.privateKeyURL.path, 0o600)

        let spoofRemover = CodexLocalSSHConfigurator(
            homeDirectory: spoofHome,
            username: "alice",
            systemSSHConfigPath: nil,
            runCommand: { executable, arguments, timeout, standardInput in
                if executable.lastPathComponent == "ssh-keygen" && arguments.contains("-y") {
                    // 若仍调用子进程则伪造返回合法公钥，用以证明不再依赖子进程实时路径。
                    return CommandResult(status: 0, stdout: Data(ownedPubText.utf8), stderr: Data())
                }
                return try await CodexLocalSSHConfigurator.defaultCommandRunner(
                    executable: executable,
                    arguments: arguments,
                    timeout: timeout,
                    standardInput: standardInput
                )
            }
        )
        do {
            try await spoofRemover.remove()
            XCTFail("被替换为非受管字节的私钥路径必须报 conflictingKeyFiles 且不得删除")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingKeyFiles {}
        XCTAssertEqual(try Data(contentsOf: spoofSetup.privateKeyURL), victimBytes, "受害者文件绝不得被删除")
    }

    // MARK: - Scope 3 P1-4: Remove Cleans Owned Private Key After Permissions-Only Change to 0640

    func testScope3_P1_4RemoveCleansOwnedPrivateKeyAfterPermissionsOnlyChangeTo0640() async throws {
        let perm0640Home = tempHome.appendingPathComponent("scope3-p1-4-chmod-0640", isDirectory: true)
        try FileManager.default.createDirectory(at: perm0640Home, withIntermediateDirectories: true)

        let setupCfg = makeConfigurator(home: perm0640Home, username: "alice", systemSSHConfigPath: nil)
        try await setupCfg.configure(verifyConnection: false)

        // 仅修改私钥权限为 0640（OpenSSH ssh-keygen -y 会因权限过宽拒绝读取，但文件内容仍为 Mimi 受管私钥）。
        XCTAssertEqual(Darwin.chmod(setupCfg.privateKeyURL.path, 0o640), 0)
        XCTAssertEqual(try posixPermissions(of: setupCfg.privateKeyURL), 0o640)

        // 佐证：系统 ssh-keygen -y 确实会拒绝 0640 权限的私钥，说明此场景曾直接触发误报冲突。
        let keygenCheck = try await CodexLocalSSHConfigurator.defaultCommandRunner(
            executable: URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
            arguments: ["-y", "-P", "", "-f", setupCfg.privateKeyURL.path],
            timeout: .seconds(10)
        )
        XCTAssertNotEqual(keygenCheck.status, 0, "OpenSSH ssh-keygen -y 应拒绝 0640 私钥，证实必须独立于权限位核验归属")

        let inspected = await setupCfg.inspect()
        XCTAssertTrue(inspected.isManaged)
        XCTAssertTrue(inspected.keyExists, "仅改权为 0640 的受管私钥仍应通过字节密码学归属核验")

        try await setupCfg.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.privateKeyURL.path), "Remove 必须清理仅改权为 0640 的受管私钥，不得报指纹冲突留钥")
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.publicKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.mimiSSHDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.stateFileURL.path))
        let managedAfter = await setupCfg.inspect().isManaged
        XCTAssertFalse(managedAfter)
    }

    // MARK: - PR #1169 r1 P0: OpenSSH Tokenizer Control Bytes, Quoting & Fail-Closed Freezer

    func testR1_P0TokenizerHandlesOpenSSHWhitespaceQuotingControlBytesAndFailsClosedOnUnrecognizedDirectives() async throws {
        let home = tempHome.appendingPathComponent("r1-p0-tokenizer", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".ssh"), withIntermediateDirectories: true)
        _ = Darwin.chmod(home.appendingPathComponent(".ssh").path, 0o700)

        let markerFile = tempHome.appendingPathComponent("p0-exec-marker-\(UUID().uuidString)")
        let extraInclude = home.appendingPathComponent(".ssh/extra.conf")
        try "Host *\n    User alice\n".write(to: extraInclude, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(extraInclude.path, 0o600)

        let cfg = makeConfigurator(home: home, username: "alice", systemSSHConfigPath: nil)

        // 1. 行内 \r、\v、\f、\0 等控制字节一律标为语法错误并被冻结器拒绝，绝不传给 ssh -G 执行 Match exec 或未冻结 Include。
        let dangerousLines: [(label: String, content: String)] = [
            ("inline CR Match exec", "Match\rexec \"touch '\(markerFile.path)'\"\n"),
            ("leading CR Match exec", "\rMatch exec \"touch '\(markerFile.path)'\"\n"),
            ("inline CR Include", "Include\r\"\(extraInclude.path)\"\n"),
            ("vertical tab Include", "\u{000B}Include \"\(extraInclude.path)\"\n"),
            ("form feed Match", "\u{000C}Match all\n"),
            ("NUL byte", "Host foo\0bar\n"),
            ("double-quoted Match exec", "\"Match\" exec \"touch '\(markerFile.path)'\"\n"),
            ("partial-quoted Match exec", "Ma\"tch\" exec \"touch '\(markerFile.path)'\"\n"),
            ("quoted exec criterion", "Match \"exec\" \"touch '\(markerFile.path)'\"\n"),
            ("Match=exec", "Match=exec \"touch '\(markerFile.path)'\"\n"),
            ("Match unknown criterion", "Match unknownattr foo\n"),
            ("Match empty equals", "Match host= foo\n"),
            ("Match bare", "Match\n"),
            ("unrecognized directive", "UnknownCustomDirective value\n"),
            ("unrecognized directive with tab", "\tBogusOption=123\n"),
        ]

        for item in dangerousLines {
            do {
                let frozen = try cfg.materializeEvaluationSSHConfig(
                    userConfigText: item.content,
                    includeSystemConfig: false
                )
                frozen.cleanup()
                XCTFail("\(item.label) 必须 fail closed 拒绝冻结，不得原样放行")
            } catch CodexLocalSSHConfigurator.ConfigError.effectiveConfigConflict {
                // 预期
            }
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: markerFile.path),
                "\(item.label) 绝不得触发外部 shell 执行"
            )
        }

        // 2. 双引号关键字 "Include" 与 Inc"lude" 按 OpenSSH 规则准确识别并冻结到临时目录，绝不遗漏原路径。
        let quotedIncludeConfig = """
        "Include" "\(extraInclude.path)"
        Host 127.0.0.1
            HostName=127.0.0.1
            AddressFamily\tinet
        """
        let frozenQuoted = try cfg.materializeEvaluationSSHConfig(
            userConfigText: quotedIncludeConfig,
            includeSystemConfig: false
        )
        defer { frozenQuoted.cleanup() }
        let frozenRootText = try String(contentsOf: frozenQuoted.configFileURL, encoding: .utf8)
        XCTAssertFalse(frozenRootText.contains(extraInclude.path), "双引号关键字 Include 必须被重写为冻结快照路径")
        XCTAssertTrue(frozenRootText.contains(frozenQuoted.tempDirectory.path))
    }

    // MARK: - PR #1169 r1 P1-1: Preserve POSIX Mode, ACL, Xattr & Group or Refuse Replacement

    func testR1_P1ReplaceExistingSSHFilePreservesModeACLXattrAndGroupOrRefuses() async throws {
        let home = tempHome.appendingPathComponent("r1-p1-metadata", isDirectory: true)
        let sshDir = home.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        _ = Darwin.chmod(sshDir.path, 0o700)

        let cfg = makeConfigurator(home: home, username: "alice", systemSSHConfigPath: nil)
        let originalConfig = "Host prod\n    HostName 10.0.0.5\n"
        let originalAuth = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMetadataPreservationKey1234567890123456789 user@host\n"
        try originalConfig.write(to: cfg.sshConfigURL, atomically: true, encoding: .utf8)
        try originalAuth.write(to: cfg.authorizedKeysURL, atomically: true, encoding: .utf8)

        let xattrName = "com.mimi.test.preserve"
        let xattrValue = Data("keep-this-xattr-payload".utf8)

        // 若当前用户属于多个辅助组，选一个不同于目录默认属组的 gid 以真实覆盖属组保留逻辑。
        var groups = [gid_t](repeating: 0, count: 64)
        let groupCount = Int(Darwin.getgroups(Int32(groups.count), &groups))
        var dirSt = stat()
        XCTAssertEqual(Darwin.lstat(sshDir.path, &dirSt), 0)
        let targetGID: gid_t = {
            if groupCount > 0 {
                for g in groups.prefix(groupCount) where g != dirSt.st_gid {
                    return g
                }
            }
            return dirSt.st_gid
        }()

        func readACLText(at url: URL) -> String? {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            guard let acl = Darwin.acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return nil }
            defer { Darwin.acl_free(UnsafeMutableRawPointer(acl)) }
            var len = 0
            guard let textPtr = Darwin.acl_to_text(acl, &len) else { return nil }
            defer { Darwin.acl_free(textPtr) }
            return String(cString: textPtr)
        }

        func readXattr(name: String, at url: URL) -> Data? {
            let size = Darwin.getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard size >= 0 else { return nil }
            var buf = [UInt8](repeating: 0, count: size)
            let got = Darwin.getxattr(url.path, name, &buf, buf.count, 0, XATTR_NOFOLLOW)
            guard got >= 0 else { return nil }
            return Data(buf.prefix(got))
        }

        for url in [cfg.sshConfigURL, cfg.authorizedKeysURL] {
            XCTAssertEqual(Darwin.chown(url.path, Darwin.geteuid(), targetGID), 0)
            XCTAssertEqual(Darwin.chmod(url.path, 0o640), 0)
            let rc: Int32 = xattrValue.withUnsafeBytes { raw in
                Darwin.setxattr(url.path, xattrName, raw.baseAddress, raw.count, 0, XATTR_NOFOLLOW)
            }
            XCTAssertEqual(rc, 0)
            let chmodACL = try await CodexLocalSSHConfigurator.defaultCommandRunner(
                executable: URL(fileURLWithPath: "/bin/chmod"),
                arguments: ["+a", "user:\(NSUserName()) allow read", url.path],
                timeout: .seconds(5)
            )
            XCTAssertEqual(chmodACL.status, 0)
        }

        let initialConfigACL = try XCTUnwrap(readACLText(at: cfg.sshConfigURL))
        let initialAuthACL = try XCTUnwrap(readACLText(at: cfg.authorizedKeysURL))

        // 1. configure() 替换已有文件后必须完整保留 mode (0640)、gid、xattr 与 ACL。
        try await cfg.configure(verifyConnection: false)

        for (url, expectedACL) in [(cfg.sshConfigURL, initialConfigACL), (cfg.authorizedKeysURL, initialAuthACL)] {
            var st = stat()
            XCTAssertEqual(Darwin.lstat(url.path, &st), 0)
            XCTAssertEqual(st.st_mode & 0o7777, 0o640, "替换后必须保留原 POSIX 权限")
            XCTAssertEqual(st.st_gid, targetGID, "替换后必须保留原属组 gid")
            XCTAssertEqual(readXattr(name: xattrName, at: url), xattrValue, "替换后必须保留原扩展属性")
            XCTAssertEqual(readACLText(at: url), expectedACL, "替换后必须保留原 ACL")
        }

        // 2. remove() 写回文件后同样必须保留 mode、gid、xattr 与 ACL。
        try await cfg.remove()
        for (url, expectedACL) in [(cfg.sshConfigURL, initialConfigACL), (cfg.authorizedKeysURL, initialAuthACL)] {
            var st = stat()
            XCTAssertEqual(Darwin.lstat(url.path, &st), 0)
            XCTAssertEqual(st.st_mode & 0o7777, 0o640)
            XCTAssertEqual(st.st_gid, targetGID)
            XCTAssertEqual(readXattr(name: xattrName, at: url), xattrValue)
            XCTAssertEqual(readACLText(at: url), expectedACL)
        }

        // 3. 无法保留元数据时必须拒绝替换、报错并保持原文件（inode/内容/ACL/xattr/权限）零修改！
        var beforeRefusalSt = stat()
        XCTAssertEqual(Darwin.lstat(cfg.sshConfigURL.path, &beforeRefusalSt), 0)
        let refusingCfg = makeConfigurator(
            home: home,
            username: "alice",
            systemSSHConfigPath: nil,
            injectMetadataPreservationError: { label in
                label == "~/.ssh/config" ? "模拟 ACL/属组无法保留" : nil
            }
        )
        do {
            try await refusingCfg.configure(verifyConnection: false)
            XCTFail("元数据无法保留时必须拒绝替换")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed(let detail) {
            XCTAssertTrue(detail.contains("拒绝替换"), "错误提示应明确说明已拒绝替换：\(detail)")
        }
        var afterRefusalSt = stat()
        XCTAssertEqual(Darwin.lstat(cfg.sshConfigURL.path, &afterRefusalSt), 0)
        XCTAssertEqual(afterRefusalSt.st_ino, beforeRefusalSt.st_ino, "拒绝替换后原文件 inode 不得改变")
        XCTAssertEqual(try String(contentsOf: cfg.sshConfigURL, encoding: .utf8), originalConfig)
        XCTAssertEqual(readXattr(name: xattrName, at: cfg.sshConfigURL), xattrValue)
        XCTAssertEqual(readACLText(at: cfg.sshConfigURL), initialConfigACL)
    }

    // MARK: - PR #1169 r1 P1-2: Journal File Quarantine Move Before Move & Recover Stranded Private Key

    func testR1_P1QuarantineMoveJournaledBeforeMoveAndRecoveredBeforeReportingRemovalComplete() async throws {
        // 1. 崩溃模拟：remove() 将托管私钥移入隔离目录后立即崩溃，账本必须在移动前已入账，重试 remove() 必须先回收滞留私钥。
        let crashHome = tempHome.appendingPathComponent("r1-p1-quarantine-crash", isDirectory: true)
        let setupCfg = makeConfigurator(home: crashHome, username: "alice", systemSSHConfigPath: nil)
        try await setupCfg.configure(verifyConnection: false)

        let crashRemover = makeConfigurator(
            home: crashHome,
            username: "alice",
            systemSSHConfigPath: nil,
            afterFileQuarantineMove: { qDirURL in
                if qDirURL.deletingLastPathComponent().lastPathComponent == CodexLocalSSHConfigurator.mimiDirectoryName {
                    throw CodexLocalSSHConfigurator.SimulatedHardCrashError(point: .afterFileQuarantineMove)
                }
            }
        )
        do {
            try await crashRemover.remove()
            XCTFail("应触发文件隔离移动后崩溃")
        } catch let crash as CodexLocalSSHConfigurator.SimulatedHardCrashError {
            XCTAssertEqual(crash.point, .afterFileQuarantineMove)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.privateKeyURL.path))
        let persisted = try XCTUnwrap(try setupCfg.loadManagedState())
        let journalEntry = try XCTUnwrap(persisted.quarantinedFileArtifacts.first, "隔离移动前必须持久化 quarantinedFileArtifacts")
        XCTAssertEqual(journalEntry.originalFileName, CodexLocalSSHConfigurator.keyFileName)
        let strandedKeyURL = setupCfg.mimiSSHDirectory
            .appendingPathComponent(journalEntry.quarantineDirectoryName, isDirectory: true)
            .appendingPathComponent("item", isDirectory: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: strandedKeyURL.path), "崩溃后私钥滞留在隔离目录中")

        let midInspect = await setupCfg.inspect()
        XCTAssertTrue(midInspect.isManaged, "存在滞留隔离私钥时仍必须保留撤销入口")
        XCTAssertTrue(midInspect.hasPendingTransaction)
        XCTAssertFalse(midInspect.isReady)

        // 重试 remove()：回收滞留隔离私钥并完整清理，绝不提前清账本留私钥。
        try await setupCfg.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: strandedKeyURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.mimiSSHDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: setupCfg.stateFileURL.path))

        // 2. unlink 失败场景：remove() 必须报错、保留隔离账本与归属记录，重试后完整恢复清理。
        let unlinkHome = tempHome.appendingPathComponent("r1-p1-quarantine-unlink-fail", isDirectory: true)
        let unlinkSetup = makeConfigurator(home: unlinkHome, username: "alice", systemSSHConfigPath: nil)
        try await unlinkSetup.configure(verifyConnection: false)
        let failingUnlinkRemover = makeConfigurator(
            home: unlinkHome,
            username: "alice",
            systemSSHConfigPath: nil,
            simulateUnlinkFailure: { label in label == CodexLocalSSHConfigurator.keyFileName }
        )
        do {
            try await failingUnlinkRemover.remove()
            XCTFail("unlink 失败时 remove() 不得报告成功")
        } catch CodexLocalSSHConfigurator.ConfigError.fileOperationFailed {}
        let afterFailState = try XCTUnwrap(try unlinkSetup.loadManagedState())
        XCTAssertFalse(afterFailState.quarantinedFileArtifacts.isEmpty, "unlink 失败后必须保留隔离账本")
        XCTAssertNotNil(afterFailState.keyFingerprint, "unlink 失败后不得清除私钥归属记录")

        try await unlinkSetup.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: unlinkSetup.mimiSSHDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unlinkSetup.stateFileURL.path))

        // 3. 篡改对抗：隔离目录内文件被替换成无关文件后，恢复 remove() 必须拒绝删除并保留文件与账本！
        let tamperHome = tempHome.appendingPathComponent("r1-p1-quarantine-tamper", isDirectory: true)
        let tamperSetup = makeConfigurator(home: tamperHome, username: "alice", systemSSHConfigPath: nil)
        try await tamperSetup.configure(verifyConnection: false)
        let tamperCrash = makeConfigurator(
            home: tamperHome,
            username: "alice",
            systemSSHConfigPath: nil,
            afterFileQuarantineMove: { _ in
                throw CodexLocalSSHConfigurator.SimulatedHardCrashError(point: .afterFileQuarantineMove)
            }
        )
        do {
            try await tamperCrash.remove()
            XCTFail("应触发崩溃")
        } catch is CodexLocalSSHConfigurator.SimulatedHardCrashError {}

        let tamperState = try XCTUnwrap(try tamperSetup.loadManagedState())
        let tamperArtifact = try XCTUnwrap(tamperState.quarantinedFileArtifacts.first)
        let tamperItem = tamperSetup.mimiSSHDirectory
            .appendingPathComponent(tamperArtifact.quarantineDirectoryName, isDirectory: true)
            .appendingPathComponent("item", isDirectory: false)
        let foreignBytes = Data("FOREIGN-REPLACED-QUARANTINE-FILE".utf8)
        try FileManager.default.removeItem(at: tamperItem)
        try foreignBytes.write(to: tamperItem)

        do {
            try await tamperSetup.remove()
            XCTFail("隔离目录内文件 inode/指纹不匹配时必须拒绝删除")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingKeyFiles {}
        XCTAssertEqual(try Data(contentsOf: tamperItem), foreignBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tamperSetup.stateFileURL.path))
    }

    // MARK: - PR #1169 r1 P1-3: Reject Duplicate Managed-Key Entries & Capability-Expanding Duplicates

    func testR1_P1RejectsDuplicateManagedKeyEntriesAndSameKeyWithExtraCapabilities() async throws {
        let keyBody = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDuplicateManagedKeyCheck1234567890123456789"
        let managed = CodexLocalSSHConfigurator.formatManagedAuthorizedKeyEntry(publicKeyBody: keyBody)

        // 1. 同公钥附加 pty / port-forwarding / agent-forwarding 等放宽权限选项 -> 即使同时存在精确 Mimi 行也必须拒绝！
        let withPTYDuplicate = """
        \(managed)
        restrict,pty,port-forwarding,from="127.0.0.1,::1" \(keyBody) extra-pty
        """
        let ptyEval = CodexLocalSSHConfigurator.evaluateAuthorizedKeys(
            content: withPTYDuplicate,
            keyBody: keyBody,
            recordedEntry: managed
        )
        XCTAssertTrue(ptyEval.hasConflict)
        XCTAssertFalse(ptyEval.hasValidLoopbackEntry)

        let withAgentFwdDuplicate = """
        \(managed)
        restrict,agent-forwarding,from="127.0.0.1,::1" \(keyBody) extra-agent
        """
        let agentEval = CodexLocalSSHConfigurator.evaluateAuthorizedKeys(
            content: withAgentFwdDuplicate,
            keyBody: keyBody,
            recordedEntry: managed
        )
        XCTAssertTrue(agentEval.hasConflict)
        XCTAssertFalse(agentEval.hasValidLoopbackEntry)

        // 2. 完全相同的托管行重复出现两次 -> 必须拒绝！
        let identicalDuplicate = "\(managed)\n\(managed)\n"
        let dupEval = CodexLocalSSHConfigurator.evaluateAuthorizedKeys(
            content: identicalDuplicate,
            keyBody: keyBody,
            recordedEntry: managed
        )
        XCTAssertTrue(dupEval.hasConflict)
        XCTAssertFalse(dupEval.hasValidLoopbackEntry)

        // 3. 端到端：configure 完成后往 authorized_keys 追加放宽能力的同公钥行 -> inspect().isReady 为 false，再次 configure 报冲突！
        let home = tempHome.appendingPathComponent("r1-p1-dup-auth", isDirectory: true)
        let cfg = makeConfigurator(home: home, username: "alice", systemSSHConfigPath: nil)
        try await cfg.configure(verifyConnection: false)

        let currentAuth = try String(contentsOf: cfg.authorizedKeysURL, encoding: .utf8)
        let actualKeyBody = try XCTUnwrap(cfg.readPublicKeyBody())
        let widenedAuth = currentAuth + #"restrict,pty,port-forwarding,from="127.0.0.1,::1" "# + actualKeyBody + " widened\n"
        try widenedAuth.write(to: cfg.authorizedKeysURL, atomically: true, encoding: .utf8)
        _ = Darwin.chmod(cfg.authorizedKeysURL.path, 0o600)

        let inspected = await cfg.inspect()
        XCTAssertTrue(inspected.hasConflictingAuthorizedKey)
        XCTAssertFalse(inspected.isReady)

        do {
            try await cfg.configure(verifyConnection: false)
            XCTFail("存在放宽能力的同公钥重复行时验收必须失败")
        } catch CodexLocalSSHConfigurator.ConfigError.conflictingAuthorizedKey {}
    }

    // MARK: - PR #1169 r1 P2-2: Verify-Only Retry Must Not Chmod App-Support Dir or Recreate/Chmod Lock File

    func testR1_P2VerifyOnlyRetryDoesNotChmodAppSupportDirOrCreateChmodLockFile() async throws {
        let home = tempHome.appendingPathComponent("r1-p2-readonly-lock", isDirectory: true)
        let cfg = makeConfigurator(home: home, username: "alice", systemSSHConfigPath: nil)
        try await cfg.configure(verifyConnection: false)

        let stateDir = cfg.stateFileURL.deletingLastPathComponent()
        XCTAssertEqual(Darwin.chmod(stateDir.path, 0o755), 0)
        try? FileManager.default.removeItem(at: cfg.lockFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfg.lockFileURL.path))

        // 1. 已有配置的只读重试：不得修改状态目录权限（保持 0755），也不得重新创建锁文件！
        try await cfg.configure(verifyConnection: false)
        XCTAssertEqual(try posixPermissions(of: stateDir), 0o755, "只读校验重试不得修改状态目录权限")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cfg.lockFileURL.path), "只读校验重试不得重新创建锁文件")

        // 2. 已有锁文件权限为 0640 时：只读校验重试直接复用该锁且不得 chmod 改权！
        try Data().write(to: cfg.lockFileURL)
        XCTAssertEqual(Darwin.chmod(cfg.lockFileURL.path, 0o640), 0)
        try await cfg.configure(verifyConnection: false)
        XCTAssertEqual(try posixPermissions(of: cfg.lockFileURL), 0o640, "只读校验重试不得修改现有锁文件权限")
        XCTAssertEqual(try posixPermissions(of: stateDir), 0o755)

        // 3. 锁文件被替换为符号链接时必须拒绝！
        try FileManager.default.removeItem(at: cfg.lockFileURL)
        let decoy = home.appendingPathComponent("decoy-lock")
        try Data().write(to: decoy)
        try FileManager.default.createSymbolicLink(at: cfg.lockFileURL, withDestinationURL: decoy)
        do {
            try await cfg.configure(verifyConnection: false)
            XCTFail("锁文件为符号链接时只读校验必须拒绝")
        } catch CodexLocalSSHConfigurator.ConfigError.unsafeFileSystemTarget {}
    }
}

private actor IsolatedArgsRecorder {
    var all: [[String]] = []
    func record(_ args: [String]) { all.append(args) }
}
