import CryptoKit
import Darwin
import Foundation

extension CodexLocalSSHConfigurator {
    // MARK: - System ssh-keygen Staging & In-Memory Cryptographic Verification

    struct KeyMaterial {
        let publicKeyBody: String
        let fingerprint: String
    }

    struct StagedKeyPairBundle {
        let artifact: StagedKeyArtifact
        let privateKeyIdentity: FileIdentity
        let publicKeyIdentity: FileIdentity
        let privateSnapshot: FileSnapshot
        let publicSnapshot: FileSnapshot
        let publicKeyBody: String
        let fingerprint: String
    }

    struct StagedCleanupResult: Equatable, Sendable {
        let cleaned: Bool
        let artifact: StagedKeyArtifact
    }

    // MARK: - Exclusive Inode-Tracked Key Staging & Publication

    typealias MimiDirectoryRegistration = (identity: FileIdentity, createdByMimi: Bool)

    /// 在 `~/.ssh/mimi/` 内独占创建 `0700` 暂存目录并先持久化其 `(dev, ino)`，再调用系统 `/usr/bin/ssh-keygen`
    /// 直接在 Mimi 私有暂存目录内生成 Ed25519 密钥对（零额外私钥副本），记录确切文件 `(dev, ino)` 并在内存核验
    /// 抓取到的私钥字节与 `.pub` 一致后持久化完整 WAL；任何无法用已记录 `(dev, ino)` 证明归属的文件一律不删。
    func stageFreshKeyPairAndPersistWAL(
        plannedAuthorizedKeyAddedLeadingNewline: Bool,
        plannedAuthorizedKeysOriginalEndedWithCR: Bool,
        plannedUsername: String,
        plannedMimiConfigVersion: FileVersionFingerprint,
        mimiDirectory: MimiDirectoryRegistration
    ) async throws -> (bundle: StagedKeyPairBundle, intentState: ManagedState) {
        let dirName = "\(Self.keyStagingDirectoryPrefix)\(UUID().uuidString)"
        guard Self.isValidStagedKeyDirectoryName(dirName) else {
            throw ConfigError.unsafeFileSystemTarget("非法的密钥暂存目录名称。")
        }

        let mimiDirFD = try openVerifiedParentDirectoryFD(for: privateKeyURL, label: "~/.ssh/mimi")
        defer { Darwin.close(mimiDirFD) }
        var st = stat()
        guard Darwin.fstat(mimiDirFD, &st) == 0, mimiDirectory.identity.matches(st) else {
            throw ConfigError.concurrentModification("~/.ssh/mimi 在暂存密钥前已被替换。")
        }

        // 1. 独占创建 staging 目录（遇 EEXIST 立即失败，不登记、不删除任何已有目录）。
        guard Darwin.mkdirat(mimiDirFD, dirName, 0o700) == 0 else {
            throw ConfigError.fileOperationFailed("无法独占创建密钥临时目录：\(Self.posixErrorMessage())")
        }

        let stageFD = Darwin.openat(mimiDirFD, dirName, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        guard stageFD >= 0 else {
            throw ConfigError.fileOperationFailed("无法打开独占密钥临时目录：\(Self.posixErrorMessage())")
        }
        var stageClosed = false
        defer {
            if !stageClosed { Darwin.close(stageFD) }
        }
        guard Darwin.fchmod(stageFD, 0o700) == 0 else {
            throw ConfigError.fileOperationFailed("设置密钥临时目录权限失败：\(Self.posixErrorMessage())")
        }
        var stageSt = stat()
        guard Darwin.fstat(stageFD, &stageSt) == 0,
              (stageSt.st_mode & S_IFMT) == S_IFDIR,
              stageSt.st_uid == Darwin.geteuid() else {
            throw ConfigError.unsafeFileSystemTarget("密钥临时目录属主或类型异常。")
        }
        let dirIdentity = FileIdentity(dev: stageSt.st_dev, ino: stageSt.st_ino)
        let preKeygenArtifact = StagedKeyArtifact(
            directoryName: dirName,
            directoryIdentity: dirIdentity,
            privateKeyIdentity: nil,
            publicKeyIdentity: nil
        )

        // 2. 调用 ssh-keygen 写盘前，先把独占创建的 staging 目录 inode 落盘登记。
        do {
            try saveManagedState(ManagedState(stagedKeyArtifacts: [preKeygenArtifact], mimiDirectory: mimiDirectory), invokeHook: false)
        } catch ConfigError.committedDirectorySyncFailed(let detail) {
            throw ConfigError.committedDirectorySyncFailed(detail)
        } catch {
            // 状态尚未落盘且暂存目录刚创建为空：仅在确证目录仍为空且 inode 匹配时移除空目录，不创建未登记的隔离目录。
            var checkSt = stat()
            let emptyAndMatching = Darwin.fstat(stageFD, &checkSt) == 0 &&
                dirIdentity.matches(checkSt) &&
                verifyStagedDirectoryContents(stageFD: stageFD, artifact: preKeygenArtifact)
            Darwin.close(stageFD)
            stageClosed = true
            if emptyAndMatching {
                _ = Darwin.unlinkat(mimiDirFD, dirName, AT_REMOVEDIR)
            }
            throw error
        }

        let stagingDirURL = mimiSSHDirectory.appendingPathComponent(dirName, isDirectory: true)
        let stagedPrivateURL = stagingDirURL.appendingPathComponent(Self.keyFileName, isDirectory: false)
        let pubFileName = "\(Self.keyFileName).pub"
        var cleanupArtifact = preKeygenArtifact

        do {
            // 确认暂存目录内不存在同名残留，拒绝覆盖任何已有文件。
            var existingSt = stat()
            if Darwin.fstatat(stageFD, Self.keyFileName, &existingSt, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT {
                throw ConfigError.conflictingKeyFiles("暂存目录中已存在同名私钥或无法检查目标路径。")
            }
            if Darwin.fstatat(stageFD, pubFileName, &existingSt, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT {
                throw ConfigError.conflictingKeyFiles("暂存目录中已存在同名公钥或无法检查目标路径。")
            }

            // 3. 调用系统 /usr/bin/ssh-keygen 在 Mimi 私有 0700 暂存目录生成 Ed25519 密钥对（空 stdin 拒绝交互覆盖）。
            let keygenResult: CommandResult
            do {
                keygenResult = try await runCommand(
                    URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
                    ["-q", "-t", "ed25519", "-N", "", "-C", Self.keyComment, "-f", stagedPrivateURL.path],
                    .seconds(15),
                    Data()
                )
            } catch {
                throw ConfigError.keyGenerationFailed(error.localizedDescription)
            }
            guard keygenResult.status == 0 else {
                throw ConfigError.keyGenerationFailed(keygenResult.stderrText.trimmingCharacters(in: .whitespacesAndNewlines))
            }

            // 4. 在独占目录描述符下校验并收紧为 0600，记录确切 (dev, ino) 与快照。
            let privFD = Darwin.openat(stageFD, Self.keyFileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard privFD >= 0 else {
                throw ConfigError.keyGenerationFailed("未能在暂存目录打开新建私钥：\(Self.posixErrorMessage())")
            }
            let privateSnapshot: FileSnapshot
            let privIdentity: FileIdentity
            do {
                defer { Darwin.close(privFD) }
                var privSt = stat()
                guard Darwin.fstat(privFD, &privSt) == 0,
                      (privSt.st_mode & S_IFMT) == S_IFREG,
                      privSt.st_uid == Darwin.geteuid() else {
                    throw ConfigError.unsafeFileSystemTarget("新建暂存私钥类型或属主异常。")
                }
                guard Darwin.fchmod(privFD, 0o600) == 0 else {
                    throw ConfigError.fileOperationFailed("设置暂存私钥权限失败：\(Self.posixErrorMessage())")
                }
                guard Darwin.fstat(privFD, &privSt) == 0 else {
                    throw ConfigError.fileOperationFailed("无法读取暂存私钥快照：\(Self.posixErrorMessage())")
                }
                let privData = try readAllBytes(from: privFD, label: Self.keyFileName)
                guard !privData.isEmpty else {
                    throw ConfigError.keyGenerationFailed("新建暂存私钥内容为空。")
                }
                let privMetadata = try captureFileAccessMetadata(fromFD: privFD, label: Self.keyFileName)
                privIdentity = FileIdentity(dev: privSt.st_dev, ino: privSt.st_ino)
                privateSnapshot = FileSnapshot(exists: true, info: LStatInfo(stat: privSt), metadata: privMetadata, data: privData)
            }
            cleanupArtifact.privateKeyIdentity = privIdentity

            let pubFD = Darwin.openat(stageFD, pubFileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard pubFD >= 0 else {
                try? saveManagedState(ManagedState(stagedKeyArtifacts: [cleanupArtifact], mimiDirectory: mimiDirectory), invokeHook: false)
                throw ConfigError.keyGenerationFailed("未能在暂存目录打开新建公钥：\(Self.posixErrorMessage())")
            }
            let publicSnapshot: FileSnapshot
            let pubIdentity: FileIdentity
            do {
                defer { Darwin.close(pubFD) }
                var pubSt = stat()
                guard Darwin.fstat(pubFD, &pubSt) == 0,
                      (pubSt.st_mode & S_IFMT) == S_IFREG,
                      pubSt.st_uid == Darwin.geteuid() else {
                    throw ConfigError.unsafeFileSystemTarget("新建暂存公钥类型或属主异常。")
                }
                guard Darwin.fchmod(pubFD, 0o600) == 0 else {
                    throw ConfigError.fileOperationFailed("设置暂存公钥权限失败：\(Self.posixErrorMessage())")
                }
                guard Darwin.fstat(pubFD, &pubSt) == 0 else {
                    throw ConfigError.fileOperationFailed("无法读取暂存公钥快照：\(Self.posixErrorMessage())")
                }
                let pubData = try readAllBytes(from: pubFD, label: pubFileName)
                let pubMetadata = try captureFileAccessMetadata(fromFD: pubFD, label: pubFileName)
                pubIdentity = FileIdentity(dev: pubSt.st_dev, ino: pubSt.st_ino)
                publicSnapshot = FileSnapshot(exists: true, info: LStatInfo(stat: pubSt), metadata: pubMetadata, data: pubData)
            }

            let artifact = StagedKeyArtifact(
                directoryName: dirName,
                directoryIdentity: dirIdentity,
                privateKeyIdentity: privIdentity,
                publicKeyIdentity: pubIdentity
            )
            cleanupArtifact = artifact
            // 立即将双文件确切 inode 持久化落盘，保证后续校验或写入失败时能精准证明归属。
            try saveManagedState(ManagedState(stagedKeyArtifacts: [artifact], mimiDirectory: mimiDirectory), invokeHook: false)

            Darwin.close(stageFD)
            stageClosed = true

            guard let pubText = String(data: publicSnapshot.data, encoding: .utf8),
                  let publicKeyBody = Self.extractPublicKeyBody(from: pubText.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let fingerprint = Self.computeOpenSSHSHA256Fingerprint(fromKeyBody: publicKeyBody) else {
                throw ConfigError.keyGenerationFailed("未读取到有效公钥内容。")
            }

            // 直接基于已抓取的私钥快照字节在内存做密码学推导与比对，彻底消除子进程重开实时路径的 TOCTOU 窗口。
            guard let derivedBody = Self.derivePublicKeyBody(fromOpenSSHPrivateKeyData: privateSnapshot.data),
                  derivedBody == publicKeyBody else {
                throw ConfigError.keyGenerationFailed("生成的私钥与公钥不匹配。")
            }

            // 5. 将确切目录/文件 inode 及完整 WAL 意图持久化落盘。
            let plannedAuthorizedKeyEntry = Self.formatManagedAuthorizedKeyEntry(publicKeyBody: publicKeyBody)
            let intentState = ManagedState(
                stagedKeyArtifacts: [artifact],
                pendingTransaction: PendingTransaction(
                    transactionID: UUID().uuidString,
                    keyFingerprint: fingerprint,
                    publicKeyBody: publicKeyBody,
                    plannedAuthorizedKeyEntry: plannedAuthorizedKeyEntry,
                    plannedAuthorizedKeyBody: publicKeyBody,
                    authorizedKeyAddedLeadingNewline: plannedAuthorizedKeyAddedLeadingNewline,
                    authorizedKeysOriginalEndedWithCR: plannedAuthorizedKeysOriginalEndedWithCR,
                    plannedHostAlias: Self.hostAlias,
                    plannedUsername: plannedUsername,
                    plannedMimiConfigVersion: plannedMimiConfigVersion,
                    plannedKnownHostsVersion: nil,
                    stagedKeyArtifact: artifact
                ),
                pendingKeyIdentities: [Self.keyFileName: privIdentity, pubFileName: pubIdentity],
                mimiDirectory: mimiDirectory
            )
            try saveManagedState(intentState, invokeHook: false)

            let bundle = StagedKeyPairBundle(
                artifact: artifact,
                privateKeyIdentity: privIdentity,
                publicKeyIdentity: pubIdentity,
                privateSnapshot: privateSnapshot,
                publicSnapshot: publicSnapshot,
                publicKeyBody: publicKeyBody,
                fingerprint: fingerprint
            )
            return (bundle, intentState)
        } catch ConfigError.committedDirectorySyncFailed(let detail) {
            // 保留已经改名的账本和对应的暂存文件，交给下次撤销核验。
            throw ConfigError.committedDirectorySyncFailed(detail)
        } catch {
            if !stageClosed {
                Darwin.close(stageFD)
                stageClosed = true
            }
            let cleanupResult = (try? cleanupStagedKeyArtifactWithLedger(
                cleanupArtifact,
                persistQuarantine: { updated in
                    cleanupArtifact = updated
                    try saveManagedState(ManagedState(stagedKeyArtifacts: [updated], mimiDirectory: mimiDirectory), invokeHook: false)
                }
            )) ?? StagedCleanupResult(cleaned: false, artifact: cleanupArtifact)
            if cleanupResult.cleaned {
                try? removeManagedState()
                throw error
            }
            // 保守保留无法以已记录 inode 证明归属的文件，不删不覆盖，并明确提示用户手工核对。
            try? saveManagedState(ManagedState(stagedKeyArtifacts: [cleanupResult.artifact], mimiDirectory: mimiDirectory), invokeHook: false)
            let stagingPath = mimiSSHDirectory.appendingPathComponent(dirName, isDirectory: true).path
            if case ConfigError.conflictingKeyFiles(let detail) = error {
                throw ConfigError.conflictingKeyFiles(
                    "\(detail)（暂存目录 \(stagingPath) 存在无法用已记录 inode 证明归属的文件，已保守保留未删除，请手工核对。）"
                )
            }
            let baseMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw ConfigError.fileOperationFailed(
                "\(baseMessage)（暂存目录 \(stagingPath) 存在无法用已记录 inode 证明归属的文件，已保守保留未删除，请手工核对后清理。）"
            )
        }
    }

    func cleanupMimiDirectoryAfterStagingFailure(_ identity: FileIdentity) throws {
        var state = try loadManagedState() ?? ManagedState(mimiDirectory: (identity, true))
        let previousIdentity = state.mimiDirectoryIdentity
        do {
            let result = try removeOwnedMimiSSHDirectoryIfEmpty(identity, quarantine: nil) { quarantine in
                state.mimiDirectoryIdentity = identity
                state.mimiDirectoryQuarantine = quarantine
                try saveManagedState(state, invokeHook: false)
            }
            if state.mimiDirectoryQuarantine != nil {
                state.mimiDirectoryQuarantine = nil
                state.mimiDirectoryIdentity = result == .notEmpty ? previousIdentity : nil
                if state.isEmpty { try removeManagedState() }
                else { try saveManagedState(state, invokeHook: false) }
            }
        } catch let cleanupError {
            do {
                state.mimiDirectoryIdentity = identity
                try saveManagedState(state, invokeHook: false)
            } catch {
                throw ConfigError.fileOperationFailed("\(cleanupError.localizedDescription)；保留目录清理记录失败：\(error.localizedDescription)")
            }
            throw cleanupError
        }
    }

    static func isValidStagedKeyDirectoryName(_ name: String) -> Bool {
        name.hasPrefix(keyStagingDirectoryPrefix) &&
            name.count > keyStagingDirectoryPrefix.count &&
            !name.contains("/") &&
            !name.contains("\\") &&
            !name.contains("..")
    }

    static func isValidQuarantineDirectoryName(_ name: String) -> Bool {
        name.hasPrefix(keyQuarantineDirectoryPrefix) &&
            name.count > keyQuarantineDirectoryPrefix.count &&
            !name.contains("/") &&
            !name.contains("\\") &&
            !name.contains("..")
    }

    /// 核验暂存目录内的全部条目：仅允许本次生成且已记录确切 `(dev, ino)` 的密钥/公钥普通文件；
    /// 任何未记录 inode（`nil`）、inode 不匹配、属主异常或未知文件一律返回 `false`，保守拒绝删除。
    private func verifyStagedDirectoryContents(stageFD: Int32, artifact: StagedKeyArtifact) -> Bool {
        let dupFD = Darwin.dup(stageFD)
        guard dupFD >= 0 else { return false }
        guard let dir = Darwin.fdopendir(dupFD) else {
            Darwin.close(dupFD)
            return false
        }
        defer { Darwin.closedir(dir) }

        let expectedIdentities: [String: FileIdentity?] = [
            Self.keyFileName: artifact.privateKeyIdentity,
            "\(Self.keyFileName).pub": artifact.publicKeyIdentity,
        ]
        let currentUID = Darwin.geteuid()

        while let entryPtr = Darwin.readdir(dir) {
            let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }
            guard let expectedIdentityOptional = expectedIdentities[name],
                  let expectedIdentity = expectedIdentityOptional else {
                // 未知文件名或未记录 inode（nil）：无法证明归属，宁可保守失败也不删除。
                return false
            }
            var fileSt = stat()
            guard Darwin.fstatat(stageFD, name, &fileSt, AT_SYMLINK_NOFOLLOW) == 0,
                  (fileSt.st_mode & S_IFMT) == S_IFREG,
                  fileSt.st_uid == currentUID,
                  expectedIdentity.matches(fileSt) else {
                return false
            }
        }
        return true
    }

    private func cleanupStagedKeyFiles(
        stageFD: Int32, quarantineFD: Int32, directory: URL, artifact: inout StagedKeyArtifact,
        persist: ((StagedKeyArtifact) throws -> Void)?
    ) throws -> Bool {
        let files = [
            (Self.keyFileName, artifact.privateKeyIdentity),
            ("\(Self.keyFileName).pub", artifact.publicKeyIdentity),
        ]

        func finishFile(_ file: StagedKeyArtifact.FileCleanup) throws -> Bool {
            // 先同步移动，再在紧邻 unlink 的位置核验实际目录项。
            try syncCommittedDirectory(stageFD, label: artifact.directoryName)
            try syncCommittedDirectory(quarantineFD, label: directory.lastPathComponent)
            var st = stat()
            var restoredConflict = false
            if Darwin.fstatat(quarantineFD, file.isolatedName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
                if (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == Darwin.geteuid(), file.identity.matches(st) {
                    guard simulateUnlinkFailure?(file.originalName) != true,
                          Darwin.unlinkat(quarantineFD, file.isolatedName, 0) == 0 else { return false }
                } else {
                    // 扫描后换入的目录项归外部所有。原名被占用时，隔离项仍由账本定位。
                    guard Darwin.renameatx_np(quarantineFD, file.isolatedName, stageFD, file.originalName, UInt32(RENAME_EXCL)) == 0 else {
                        return false
                    }
                    restoredConflict = true
                }
            } else if errno != ENOENT {
                return false
            }
            // 同时保留原名和隔离名，直至移动、还原或删除已在两个目录同步。
            if restoredConflict {
                try syncCommittedDirectory(stageFD, label: artifact.directoryName)
            }
            try syncCommittedDirectory(quarantineFD, label: directory.lastPathComponent)
            var updated = artifact
            updated.fileCleanup = nil
            try persist?(updated)
            artifact = updated
            return !restoredConflict
        }

        if let file = artifact.fileCleanup {
            guard files.contains(where: { $0.0 == file.originalName && $0.1 == file.identity }),
                  UUID(uuidString: file.isolatedName) != nil,
                  try finishFile(file) else { return false }
        }
        guard verifyStagedDirectoryContents(stageFD: stageFD, artifact: artifact) else { return false }
        try afterStagedKeyCleanupScan?(directory.appendingPathComponent("dir", isDirectory: true))
        for (name, identity) in files {
            guard let identity else { continue }
            var st = stat()
            if Darwin.fstatat(stageFD, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { return false }
                continue
            }
            let file = StagedKeyArtifact.FileCleanup(originalName: name, isolatedName: UUID().uuidString, identity: identity)
            // 独占隔离名先入账，移动后才按真实 inode 判定归属。
            var updated = artifact
            updated.fileCleanup = file
            try persist?(updated)
            artifact = updated
            if Darwin.renameatx_np(stageFD, name, quarantineFD, file.isolatedName, UInt32(RENAME_EXCL)) == 0 {
                try afterFileQuarantineMove?(directory)
            } else if errno != ENOENT {
                return false
            }
            guard try finishFile(file) else { return false }
        }
        return true
    }

    private func removeRecordedStagedDirectory(parentFD: Int32, name: String, identity: FileIdentity) -> Bool {
        var st = stat()
        guard Darwin.fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == Darwin.geteuid(), identity.matches(st) else { return false }
        return Darwin.unlinkat(parentFD, name, AT_REMOVEDIR) == 0
    }

    /// 兼容无持久化回调的直接调用入口（主要用于单元测试直接校验 inode 防护）。
    func cleanupStagedKeyArtifact(_ artifact: StagedKeyArtifact) -> Bool {
        (try? cleanupStagedKeyArtifactWithLedger(artifact, persistQuarantine: nil).cleaned) ?? false
    }

    /// 隔离-入账-核验-清理本次独占创建的 `~/.ssh/mimi/.mimi-keygen-*` 暂存目录与文件：
    /// 1. 若账本已记录隔离目录（上次移入隔离目录后进程中断），优先定位并复核隔离目录及内部目录/文件的全部 `(dev, ino)` 再清理；
    /// 2. 移入隔离目录前，先通过 `persistQuarantine` 将隔离目录名与 `(dev, ino)` 持久化入账，绝不向未入账路径移动暂存文件；
    /// 3. 任何未记录 inode 或 inode 不匹配的目录/文件一律保守保留，返回 `cleaned = false` 并保留账本供用户核对。
    func cleanupStagedKeyArtifactWithLedger(
        _ artifact: StagedKeyArtifact,
        verifiedMimiFD: Int32? = nil,
        persistQuarantine: ((StagedKeyArtifact) throws -> Void)?
    ) throws -> StagedCleanupResult {
        let dirName = artifact.directoryName
        guard Self.isValidStagedKeyDirectoryName(dirName) else {
            return StagedCleanupResult(cleaned: false, artifact: artifact)
        }
        if verifiedMimiFD == nil, (try? validateDirectoryIfPresent(mimiSSHDirectory, label: "~/.ssh/mimi")) == nil {
            var st = stat()
            let missing = Darwin.lstat(mimiSSHDirectory.path, &st) != 0 && errno == ENOENT
            return StagedCleanupResult(cleaned: missing, artifact: artifact)
        }
        let parentFD = verifiedMimiFD ?? Darwin.open(mimiSSHDirectory.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        guard parentFD >= 0 else {
            return StagedCleanupResult(cleaned: errno == ENOENT, artifact: artifact)
        }
        defer { if verifiedMimiFD == nil { Darwin.close(parentFD) } }

        let currentUID = Darwin.geteuid()
        var parentSt = stat()
        guard Darwin.fstat(parentFD, &parentSt) == 0,
              (parentSt.st_mode & S_IFMT) == S_IFDIR,
              parentSt.st_uid == currentUID else {
            return StagedCleanupResult(cleaned: false, artifact: artifact)
        }

        var workingArtifact = artifact

        // 0. 中断恢复：若账本中已有隔离目录登记，必须先按已记录 (dev, ino) 核验并清理隔离路径，绝不因原路径 ENOENT 误判已清理。
        if let recordedQDirName = workingArtifact.quarantineDirectoryName {
            guard Self.isValidQuarantineDirectoryName(recordedQDirName),
                  let recordedQIdentity = workingArtifact.quarantineDirectoryIdentity else {
                // 隔离目录名非法或缺少隔离目录 inode：保守保留，拒绝盲删。
                return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
            }
            let existingQFD = Darwin.openat(parentFD, recordedQDirName, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
            if existingQFD >= 0 {
                var existingQSt = stat()
                guard Darwin.fstat(existingQFD, &existingQSt) == 0,
                      (existingQSt.st_mode & S_IFMT) == S_IFDIR,
                      existingQSt.st_uid == currentUID,
                      recordedQIdentity.matches(existingQSt) else {
                    Darwin.close(existingQFD)
                    return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
                }

                let recoveredStageFD = Darwin.openat(existingQFD, "dir", O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
                if recoveredStageFD >= 0 {
                    let cleaned: Bool
                    do {
                        defer { Darwin.close(recoveredStageFD) }
                        var recoveredStageSt = stat()
                        cleaned = try Darwin.fstat(recoveredStageFD, &recoveredStageSt) == 0 &&
                            recoveredStageSt.st_uid == currentUID &&
                            workingArtifact.directoryIdentity.matches(recoveredStageSt) &&
                            cleanupStagedKeyFiles(
                                stageFD: recoveredStageFD, quarantineFD: existingQFD,
                                directory: mimiSSHDirectory.appendingPathComponent(recordedQDirName, isDirectory: true),
                                artifact: &workingArtifact, persist: persistQuarantine
                            )
                    } catch {
                        Darwin.close(existingQFD)
                        throw error
                    }
                    guard cleaned else {
                        Darwin.close(existingQFD)
                        return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
                    }
                    let removedInner = removeRecordedStagedDirectory(
                        parentFD: existingQFD, name: "dir", identity: workingArtifact.directoryIdentity
                    )
                    Darwin.close(existingQFD)
                    guard removedInner else {
                        return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
                    }
                    let removedOuter = removeRecordedStagedDirectory(
                        parentFD: parentFD, name: recordedQDirName, identity: recordedQIdentity
                    )
                    guard removedOuter else {
                        return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
                    }
                    workingArtifact.quarantineDirectoryName = nil
                    workingArtifact.quarantineDirectoryIdentity = nil
                    return StagedCleanupResult(cleaned: true, artifact: workingArtifact)
                } else {
                    let innerErr = errno
                    Darwin.close(existingQFD)
                    if innerErr == ENOENT {
                        // 可能在登记隔离目录后、移入 dir 前中断：隔离目录应为空，仅移除空隔离目录后继续处理原路径。
                        if removeRecordedStagedDirectory(parentFD: parentFD, name: recordedQDirName, identity: recordedQIdentity) {
                            workingArtifact.quarantineDirectoryName = nil
                            workingArtifact.quarantineDirectoryIdentity = nil
                        } else {
                            return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
                        }
                    } else {
                        return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
                    }
                }
            } else if errno == ENOENT, workingArtifact.fileCleanup == nil {
                workingArtifact.quarantineDirectoryName = nil
                workingArtifact.quarantineDirectoryIdentity = nil
            } else {
                return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
            }
        }

        // 1. 无破坏预检：目录或文件 inode 未登记/不匹配时直接返回，不移动外部替换目录或未知文件。
        let preStageFD = Darwin.openat(parentFD, dirName, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        if preStageFD < 0 {
            return StagedCleanupResult(cleaned: errno == ENOENT, artifact: workingArtifact)
        }
        var preStageSt = stat()
        let preOK: Bool = {
            defer { Darwin.close(preStageFD) }
            guard Darwin.fstat(preStageFD, &preStageSt) == 0,
                  (preStageSt.st_mode & S_IFMT) == S_IFDIR,
                  preStageSt.st_uid == currentUID,
                  workingArtifact.directoryIdentity.matches(preStageSt) else {
                return false
            }
            return verifyStagedDirectoryContents(stageFD: preStageFD, artifact: workingArtifact)
        }()
        guard preOK else {
            return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
        }

        // 2. 创建独占 0700 隔离目录并先将其路径与 (dev, ino) 持久化入账，再原子移入暂存目录。
        let qDirName = "\(Self.keyQuarantineDirectoryPrefix)\(UUID().uuidString)"
        guard Darwin.mkdirat(parentFD, qDirName, 0o700) == 0 else {
            return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
        }
        let qDirFD = Darwin.openat(parentFD, qDirName, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        guard qDirFD >= 0 else {
            _ = Darwin.unlinkat(parentFD, qDirName, AT_REMOVEDIR)
            return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
        }
        guard Darwin.fchmod(qDirFD, 0o700) == 0 else {
            Darwin.close(qDirFD)
            _ = Darwin.unlinkat(parentFD, qDirName, AT_REMOVEDIR)
            return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
        }
        var qDirSt = stat()
        guard Darwin.fstat(qDirFD, &qDirSt) == 0,
              (qDirSt.st_mode & S_IFMT) == S_IFDIR,
              qDirSt.st_uid == currentUID else {
            Darwin.close(qDirFD)
            _ = Darwin.unlinkat(parentFD, qDirName, AT_REMOVEDIR)
            return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
        }

        var quarantinedArtifact = workingArtifact
        quarantinedArtifact.quarantineDirectoryName = qDirName
        let qDirIdentity = FileIdentity(dev: qDirSt.st_dev, ino: qDirSt.st_ino)
        quarantinedArtifact.quarantineDirectoryIdentity = qDirIdentity

        var keepQuarantineDir = false
        defer {
            Darwin.close(qDirFD)
            if !keepQuarantineDir {
                _ = removeRecordedStagedDirectory(parentFD: parentFD, name: qDirName, identity: qDirIdentity)
            }
        }

        try syncCommittedDirectory(parentFD, label: qDirName)
        // 入账失败必须中止配置，调用方保留原事务供下次撤销。
        try persistQuarantine?(quarantinedArtifact)

        if Darwin.renameatx_np(parentFD, dirName, qDirFD, "dir", UInt32(RENAME_EXCL)) != 0 {
            return StagedCleanupResult(cleaned: errno == ENOENT, artifact: workingArtifact)
        }

        // 移入隔离目录后默认保留隔离目录，直到确认删除或成功恢复回原路径，确保测试钩子模拟中断时不误删。
        keepQuarantineDir = true
        let quarantineURL = mimiSSHDirectory.appendingPathComponent(qDirName, isDirectory: true)
        try syncCommittedDirectory(qDirFD, label: qDirName)
        try syncCommittedDirectory(parentFD, label: qDirName)
        try afterStageQuarantineMove?(quarantineURL)

        // 3. 在隔离目录内复核目录与全部文件的 inode 及属主；不匹配时原子无覆盖恢复。
        let isoStageFD = Darwin.openat(qDirFD, "dir", O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        let verifiedInQuarantine: Bool
        if isoStageFD >= 0 {
            var isoStageSt = stat()
            verifiedInQuarantine = Darwin.fstat(isoStageFD, &isoStageSt) == 0 &&
                (isoStageSt.st_mode & S_IFMT) == S_IFDIR &&
                isoStageSt.st_uid == currentUID &&
                workingArtifact.directoryIdentity.matches(isoStageSt)
        } else {
            verifiedInQuarantine = false
        }

        guard verifiedInQuarantine else {
            if isoStageFD >= 0 {
                Darwin.close(isoStageFD)
            }
            if Darwin.renameatx_np(qDirFD, "dir", parentFD, dirName, UInt32(RENAME_EXCL)) == 0 {
                keepQuarantineDir = false
                return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
            }
            return StagedCleanupResult(cleaned: false, artifact: quarantinedArtifact)
        }

        let cleaned: Bool
        do {
            defer { Darwin.close(isoStageFD) }
            cleaned = try cleanupStagedKeyFiles(
                stageFD: isoStageFD, quarantineFD: qDirFD, directory: quarantineURL,
                artifact: &quarantinedArtifact, persist: persistQuarantine
            )
        }
        guard cleaned else {
            if quarantinedArtifact.fileCleanup == nil,
               Darwin.renameatx_np(qDirFD, "dir", parentFD, dirName, UInt32(RENAME_EXCL)) == 0 {
                keepQuarantineDir = false
                return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
            }
            return StagedCleanupResult(cleaned: false, artifact: quarantinedArtifact)
        }

        if removeRecordedStagedDirectory(parentFD: qDirFD, name: "dir", identity: workingArtifact.directoryIdentity) {
            guard removeRecordedStagedDirectory(parentFD: parentFD, name: qDirName, identity: qDirIdentity) else {
                return StagedCleanupResult(cleaned: false, artifact: quarantinedArtifact)
            }
            return StagedCleanupResult(cleaned: true, artifact: workingArtifact)
        }
        if Darwin.renameatx_np(qDirFD, "dir", parentFD, dirName, UInt32(RENAME_EXCL)) == 0 {
            keepQuarantineDir = false
            return StagedCleanupResult(cleaned: false, artifact: workingArtifact)
        }
        return StagedCleanupResult(cleaned: false, artifact: quarantinedArtifact)
    }

    func publishStagedKeyPairBundle(
        _ bundle: StagedKeyPairBundle,
        rollback: inout RollbackRecord
    ) throws -> KeyMaterial {
        let publishedPrivateSnapshot = try publishStagedKeyFile(
            inStagingDirectory: bundle.artifact.directoryName,
            expectedDirectoryIdentity: bundle.artifact.directoryIdentity,
            fileName: Self.keyFileName,
            expectedFileIdentity: bundle.privateKeyIdentity,
            stagedSnapshot: bundle.privateSnapshot,
            to: privateKeyURL,
            label: Self.keyFileName
        )
        rollback.createdPrivateKey = true
        rollback.createdPrivateKeySnapshot = publishedPrivateSnapshot
        rollback.generatedKeyBody = bundle.publicKeyBody
        rollback.generatedKeyFingerprint = bundle.fingerprint

        let publishedPublicSnapshot = try publishStagedKeyFile(
            inStagingDirectory: bundle.artifact.directoryName,
            expectedDirectoryIdentity: bundle.artifact.directoryIdentity,
            fileName: "\(Self.keyFileName).pub",
            expectedFileIdentity: bundle.publicKeyIdentity,
            stagedSnapshot: bundle.publicSnapshot,
            to: publicKeyURL,
            label: "\(Self.keyFileName).pub"
        )
        rollback.createdPublicKey = true
        rollback.createdPublicKeySnapshot = publishedPublicSnapshot

        return KeyMaterial(publicKeyBody: bundle.publicKeyBody, fingerprint: bundle.fingerprint)
    }

    func verifyOwnedKeyPair(expectedBody: String, expectedFingerprint: String) async -> Bool {
        guard let pubBody = readPublicKeyBody(),
              pubBody == expectedBody,
              Self.computeOpenSSHSHA256Fingerprint(fromKeyBody: pubBody) == expectedFingerprint else {
            return false
        }
        guard let derivedBody = await derivePublicKeyBodyFromPrivateKey(),
              derivedBody == expectedBody else {
            return false
        }
        return true
    }

    func verifyPartialOwnedKey(
        privateExists: Bool,
        publicExists: Bool,
        expectedBody: String,
        expectedFingerprint: String
    ) async -> Bool {
        if privateExists {
            guard let derived = await derivePublicKeyBodyFromPrivateKey(),
                  derived == expectedBody,
                  Self.computeOpenSSHSHA256Fingerprint(fromKeyBody: derived) == expectedFingerprint else {
                return false
            }
            return true
        }
        if publicExists {
            guard let pubBody = readPublicKeyBody(),
                  pubBody == expectedBody,
                  Self.computeOpenSSHSHA256Fingerprint(fromKeyBody: pubBody) == expectedFingerprint else {
                return false
            }
            return true
        }
        return true
    }

    func removeOwnedKeyFilesIfVerified(
        state: ManagedState,
        mimiFD: Int32,
        journalQuarantine: ((QuarantinedFileArtifact) throws -> Void)? = nil,
        clearQuarantine: ((QuarantinedFileArtifact) throws -> Void)? = nil
    ) throws -> Bool {
        let privateName = Self.keyFileName
        let publicName = "\(privateName).pub"
        let privateSnapshot = try captureSnapshot(inDirectoryFD: mimiFD, fileName: privateName, label: privateName)
        let publicSnapshot = try captureSnapshot(inDirectoryFD: mimiFD, fileName: publicName, label: publicName)
        guard privateSnapshot.exists || publicSnapshot.exists else { return true }

        guard let expectedBody = state.effectiveKeyBody,
              let expectedFP = state.effectiveKeyFingerprint else {
            throw ConfigError.conflictingKeyFiles("存在未记录归属的同名密钥文件，撤销时已保留未删除。")
        }

        var mismatchDetails: [String] = []
        var preservedConflictMessages: [String] = []
        var verifiedPrivateSnapshot: FileSnapshot?
        var verifiedPublicSnapshot: FileSnapshot?

        if privateSnapshot.exists {
            if let info = privateSnapshot.info,
               state.pendingKeyIdentities?[Self.keyFileName]?.matches(info) ?? (state.pendingKeyIdentities == nil),
               let derived = Self.derivePublicKeyBody(fromOpenSSHPrivateKeyData: privateSnapshot.data),
               let derivedFP = Self.computeOpenSSHSHA256Fingerprint(fromKeyBody: derived),
               derived == expectedBody, derivedFP == expectedFP {
                verifiedPrivateSnapshot = privateSnapshot
            } else {
                mismatchDetails.append(Self.keyFileName)
            }
        }
        if publicSnapshot.exists {
            if let info = publicSnapshot.info,
               state.pendingKeyIdentities?["\(Self.keyFileName).pub"]?.matches(info) ?? (state.pendingKeyIdentities == nil),
               let raw = String(data: publicSnapshot.data, encoding: .utf8),
               let pubBody = Self.extractPublicKeyBody(from: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
               let pubFP = Self.computeOpenSSHSHA256Fingerprint(fromKeyBody: pubBody),
               pubBody == expectedBody, pubFP == expectedFP {
                verifiedPublicSnapshot = publicSnapshot
            } else {
                mismatchDetails.append("\(Self.keyFileName).pub")
            }
        }

        if let privSnapshot = verifiedPrivateSnapshot {
            do {
                try removeFileMatchingSnapshot(
                    privateKeyURL,
                    expectedSnapshot: privSnapshot,
                    label: Self.keyFileName,
                    invokeHook: true,
                    verifiedParentFD: mimiFD,
                    journalQuarantine: journalQuarantine,
                    clearQuarantine: clearQuarantine
                )
            } catch let crash as SimulatedHardCrashError {
                throw crash
            } catch ConfigError.conflictingKeyFiles(let detail) {
                mismatchDetails.append(Self.keyFileName)
                preservedConflictMessages.append(detail)
            }
        }
        if let pubSnapshot = verifiedPublicSnapshot {
            do {
                try removeFileMatchingSnapshot(
                    publicKeyURL,
                    expectedSnapshot: pubSnapshot,
                    label: "\(Self.keyFileName).pub",
                    invokeHook: true,
                    verifiedParentFD: mimiFD,
                    journalQuarantine: journalQuarantine,
                    clearQuarantine: clearQuarantine
                )
            } catch let crash as SimulatedHardCrashError {
                throw crash
            } catch ConfigError.conflictingKeyFiles(let detail) {
                mismatchDetails.append("\(Self.keyFileName).pub")
                preservedConflictMessages.append(detail)
            }
        }

        if !mismatchDetails.isEmpty {
            let extra = preservedConflictMessages.isEmpty ? "" : "（\(preservedConflictMessages.joined(separator: "；"))）"
            throw ConfigError.conflictingKeyFiles("密钥文件 \(mismatchDetails.joined(separator: "、")) 与 Mimi 记录的指纹不匹配或在删除前被替换，已保留未删除\(extra)。")
        }
        return true
    }

    private func derivePublicKeyBodyFromPrivateKey() async -> String? {
        guard let snapshot = try? captureSnapshot(of: privateKeyURL, label: Self.keyFileName), snapshot.exists else {
            return nil
        }
        return Self.derivePublicKeyBody(fromOpenSSHPrivateKeyData: snapshot.data)
    }

    /// 纯内存解析并密码学校验已抓取的 OpenSSH v1 未加密 Ed25519 私钥字节，推导 `ssh-ed25519 <base64>` 公钥主体：
    /// - 完全基于已捕获快照字节核验，绝不再次按实时路径启动子进程（消除 TOCTOU）；
    /// - 独立于文件系统权限位（例如仅改权为 `0640` / `0400` 的 Mimi 私钥仍能可靠证明归属并清理）。
    static func derivePublicKeyBody(fromOpenSSHPrivateKeyData data: Data) -> String? {
        guard !data.isEmpty,
              let pem = String(data: data, encoding: .utf8) else {
            return nil
        }
        let lines = pem
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 3,
              isOpenSSHPrivateKeyBoundary(lines.first!, kind: "BEGIN"),
              isOpenSSHPrivateKeyBoundary(lines.last!, kind: "END") else {
            return nil
        }
        let bodyBase64 = lines.dropFirst().dropLast().joined()
        guard let payload = Data(base64Encoded: bodyBase64) else {
            return nil
        }

        let magic = Data("openssh-key-v1\0".utf8)
        guard payload.starts(with: magic) else { return nil }
        var offset = magic.count

        guard let cipherName = readSSHString(from: payload, offset: &offset),
              cipherName == Data("none".utf8),
              let kdfName = readSSHString(from: payload, offset: &offset),
              kdfName == Data("none".utf8),
              let kdfOptions = readSSHString(from: payload, offset: &offset),
              kdfOptions.isEmpty,
              let keyCount = readSSHUInt32(from: payload, offset: &offset),
              keyCount == 1,
              let pubWireBlob = readSSHString(from: payload, offset: &offset),
              let privSection = readSSHString(from: payload, offset: &offset),
              offset == payload.count,
              privSection.count % 8 == 0 else {
            return nil
        }

        var pubOffset = 0
        guard let pubKeyType = readSSHString(from: pubWireBlob, offset: &pubOffset),
              pubKeyType == Data("ssh-ed25519".utf8),
              let headerPub32 = readSSHString(from: pubWireBlob, offset: &pubOffset),
              headerPub32.count == 32,
              pubOffset == pubWireBlob.count else {
            return nil
        }

        var privOffset = 0
        guard let check1 = readSSHUInt32(from: privSection, offset: &privOffset),
              let check2 = readSSHUInt32(from: privSection, offset: &privOffset),
              check1 == check2,
              let privKeyType = readSSHString(from: privSection, offset: &privOffset),
              privKeyType == Data("ssh-ed25519".utf8),
              let privPub32 = readSSHString(from: privSection, offset: &privOffset),
              privPub32 == headerPub32,
              let priv64 = readSSHString(from: privSection, offset: &privOffset),
              priv64.count == 64,
              readSSHString(from: privSection, offset: &privOffset) != nil else {
            return nil
        }

        // 核验剩余填充字节严格遵循 OpenSSH 1, 2, 3... 规则。
        let remaining = privSection.count - privOffset
        guard remaining < 8 else { return nil }
        for idx in 0..<remaining {
            if privSection[privOffset + idx] != UInt8(idx + 1) {
                return nil
            }
        }

        let seed32 = priv64.prefix(32)
        let embeddedPub32 = priv64.suffix(32)
        guard embeddedPub32 == headerPub32,
              let signingKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed32),
              signingKey.publicKey.rawRepresentation == headerPub32 else {
            return nil
        }

        return "ssh-ed25519 \(pubWireBlob.base64EncodedString())"
    }

    private static func isOpenSSHPrivateKeyBoundary(_ line: String, kind: String) -> Bool {
        let dashes = String(repeating: "-", count: 5)
        guard line.hasPrefix(dashes), line.hasSuffix(dashes), line.count > 10 else {
            return false
        }
        let inner = line.dropFirst(5).dropLast(5)
        let tokens = inner.split(separator: " ", omittingEmptySubsequences: false)
        return tokens.count == 4 &&
            tokens[0] == Substring(kind) &&
            tokens[1] == "OPENSSH" &&
            tokens[2] == "PRIVATE" &&
            tokens[3] == "KEY"
    }

    private static func readSSHUInt32(from data: Data, offset: inout Int) -> UInt32? {
        guard offset + 4 <= data.count else { return nil }
        let b0 = UInt32(data[offset]) << 24
        let b1 = UInt32(data[offset + 1]) << 16
        let b2 = UInt32(data[offset + 2]) << 8
        let b3 = UInt32(data[offset + 3])
        offset += 4
        return b0 | b1 | b2 | b3
    }

    private static func readSSHString(from data: Data, offset: inout Int) -> Data? {
        guard let length = readSSHUInt32(from: data, offset: &offset) else { return nil }
        let byteCount = Int(length)
        guard byteCount >= 0, offset + byteCount <= data.count else { return nil }
        let slice = data[offset..<(offset + byteCount)]
        offset += byteCount
        return Data(slice)
    }

    /// 基于已抓取快照字节推导公钥主体（不再按实时路径调用子进程）。
    func derivePublicKeyBody(at keyURL: URL, expectedSnapshot: FileSnapshot) async -> String? {
        guard expectedSnapshot.exists, !expectedSnapshot.data.isEmpty else { return nil }
        return Self.derivePublicKeyBody(fromOpenSSHPrivateKeyData: expectedSnapshot.data)
    }

    // MARK: - Transactional Rollback (First-Time Setup Only)

    enum KnownHostsMutation {
        case unchanged
        case created(writtenSnapshot: FileSnapshot)
    }

    struct RollbackRecord {
        var createdSSHDirectory: Bool = false
        var mimiDirectory: MimiDirectoryRegistration
        var createdPrivateKey: Bool = false
        var createdPrivateKeySnapshot: FileSnapshot?
        var createdPublicKey: Bool = false
        var createdPublicKeySnapshot: FileSnapshot?
        var generatedKeyBody: String?
        var generatedKeyFingerprint: String?
        var wroteMimiConfig: Bool = false
        var writtenMimiConfigSnapshot: FileSnapshot?
        var wroteSSHConfig: Bool = false
        var originalConfigSnapshot: FileSnapshot = .missing
        var originalHadManagedInclude: Bool = false
        var writtenConfigSnapshot: FileSnapshot?
        var writtenUsername: String?
        var wroteAuthorizedKeys: Bool = false
        var originalAuthSnapshot: FileSnapshot = .missing
        var writtenAuthSnapshot: FileSnapshot?
        var addedAuthorizedKeyEntry: String?
        var addedAuthorizedKeyBody: String?
        var addedAuthorizedKeyLeadingNewline: Bool = false
        var knownHostsMutation: KnownHostsMutation = .unchanged
        var residualStagedKeyArtifacts: [StagedKeyArtifact] = []
    }

    struct RollbackOutcome {
        var fullyRolledBack: Bool = true
        var detail: String?
    }

    func performRollback(_ rollback: RollbackRecord) async throws -> RollbackOutcome {
        var failures: [String] = []
        var fallbackState = ManagedState(mimiDirectory: rollback.mimiDirectory)

        var residualAuthorizedEntry: String?
        var residualAuthBodies: [String] = []
        var residualConfigManaged = false
        var residualMimiConfigVersion: FileVersionFingerprint?
        var residualMimiConfigConflict = false
        var residualKeyIdentities: [String: FileIdentity] = [:]
        var residualKnownHostsVersion: FileVersionFingerprint?
        var residualKnownHostsConflict = false
        var residualQuarantinedFiles: [QuarantinedFileArtifact] = []
        var rollbackJournalReadError: Error?

        func loadRollbackJournal() throws -> ManagedState {
            if let rollbackJournalReadError { throw rollbackJournalReadError }
            do {
                guard let state = try loadManagedState(), state.pendingTransaction != nil else {
                    throw ConfigError.fileOperationFailed("回滚前未找到完整的 Mimi SSH 事务账本。")
                }
                return state
            } catch {
                // 无法核验完整账本时停止移动，保留原 WAL 供下次撤销。
                rollbackJournalReadError = error
                throw error
            }
        }
        let journalRollbackQuarantine: (QuarantinedFileArtifact) throws -> Void = { artifact in
            var persisted = try loadRollbackJournal()
            if !residualQuarantinedFiles.contains(artifact) {
                residualQuarantinedFiles.append(artifact)
            }
            if !persisted.quarantinedFileArtifacts.contains(artifact) {
                persisted.quarantinedFileArtifacts.append(artifact)
            }
            try saveManagedState(persisted, invokeHook: false)
        }
        let clearRollbackQuarantine: (QuarantinedFileArtifact) throws -> Void = { artifact in
            residualQuarantinedFiles.removeAll { $0 == artifact }
        }
        var hasPendingAuthorizedKeysSwap = false
        let journalRollbackSwap: AuthorizedKeysSwapJournal = { identity, artifact in
            var persisted = try loadRollbackJournal()
            if artifact != nil {
                hasPendingAuthorizedKeysSwap = true
                guard persisted.authorizedKeysSwaps.allSatisfy({ $0.directoryIdentity == identity }) else {
                    throw ConfigError.swapRecoveryUnconfirmed("回滚前仍有未完成的授权交换，请先撤销 Mimi SSH 配置。")
                }
            }
            persisted.updateAuthorizedKeysSwap(identity, artifact: artifact)
            try saveManagedState(persisted, invokeHook: false)
            hasPendingAuthorizedKeysSwap = !persisted.authorizedKeysSwaps.isEmpty
        }

        // 1. 回滚本次对 authorized_keys 的写入：
        //    - 外部已删除时保留删除，绝不重建；
        //    - 若 ~/.ssh 或 authorized_keys 权限/属主变为不安全（组/全局可写等），直接拒绝修改且绝不收紧权限或保留其条目！
        if rollback.wroteAuthorizedKeys {
            var authReverted = false
            do {
                if let sshDirInfo = try validateDirectoryIfPresent(sshDirectory, label: "~/.ssh") {
                    try ensureNotGroupOrWorldWritable(
                        sshDirInfo,
                        label: "~/.ssh",
                        reason: "回滚期间检测到 ~/.ssh 权限不安全，已拒绝自动修改权限，请先手工修复权限（chmod 700 ~/.ssh）后再点击「移除本机 SSH 配置」。"
                    )
                }
                let snapshot = try captureSnapshot(of: authorizedKeysURL, label: "~/.ssh/authorized_keys")
                if !snapshot.exists {
                    // 外部进程已在 Mimi 写入后删除了 authorized_keys（例如吊销全部授权），必须保留该删除，绝不重建原文件！
                    authReverted = true
                } else {
                    if let info = snapshot.info {
                        try ensureNotGroupOrWorldWritable(
                            info,
                            label: "~/.ssh/authorized_keys",
                            reason: "回滚期间检测到 ~/.ssh/authorized_keys 权限变为组或其他用户可写，已拒绝修改权限或保留其中条目；请先手工核对文件内容并执行 chmod 600 ~/.ssh/authorized_keys。"
                        )
                    }
                    if let writtenSnap = rollback.writtenAuthSnapshot, snapshot.data == writtenSnap.data {
                        // 内容字节与本次写入完全一致（将字节比对与元数据比对解耦）：
                        // - 若新建且元数据也未变，直接移除文件；
                        // - 若新建但外部仅改了元数据（如 chmod 0640），保留文件与当前元数据并清空托管行；
                        // - 若原本存在，逐字节恢复 originalAuthSnapshot.data（保真 UTF-8 BOM / 尾裸 CR），同时保留当前元数据（含外部 chmod 0640）。
                        if !rollback.originalAuthSnapshot.exists {
                            if Self.snapshotsMatch(writtenSnap, snapshot) {
                                try removeFileMatchingSnapshot(
                                    authorizedKeysURL,
                                    expectedSnapshot: writtenSnap,
                                    label: "~/.ssh/authorized_keys",
                                    invokeHook: false,
                                    journalQuarantine: journalRollbackQuarantine,
                                    clearQuarantine: clearRollbackQuarantine
                                )
                            } else {
                                let mode = Self.preservedSafeFileMode(existing: snapshot.mode, defaultMode: 0o600)
                                _ = try writeFileAtomically(
                                    Data(),
                                    to: authorizedKeysURL,
                                    mode: mode,
                                    expectedSnapshot: snapshot,
                                    label: "~/.ssh/authorized_keys",
                                    invokeHook: false,
                                    revokingAuthorization: true,
                                    journalAuthorizedKeysSwap: journalRollbackSwap
                                )
                            }
                        } else {
                            let mode = Self.preservedSafeFileMode(existing: snapshot.mode, defaultMode: 0o600)
                            _ = try writeFileAtomically(
                                rollback.originalAuthSnapshot.data,
                                to: authorizedKeysURL,
                                mode: mode,
                                expectedSnapshot: snapshot,
                                label: "~/.ssh/authorized_keys",
                                invokeHook: false,
                                revokingAuthorization: true,
                                journalAuthorizedKeysSwap: journalRollbackSwap
                            )
                        }
                        authReverted = true
                    } else {
                        // 外部已并发修改内容字节：绝不删除文件也绝不覆盖外部内容/元数据，仅按原始 UTF-8 字节剥离 Mimi 标记行。
                        let text = try decodeUTF8(snapshot.data, label: "~/.ssh/authorized_keys")
                        var working = text
                        var changed = false

                        let targetKeyBody = rollback.addedAuthorizedKeyBody ?? rollback.generatedKeyBody
                        if let entry = rollback.addedAuthorizedKeyEntry, let keyBody = targetKeyBody {
                            let reverted = Self.removeExactAuthorizedKeyEntry(
                                entry,
                                expectedKeyBody: keyBody,
                                addedLeadingNewline: rollback.addedAuthorizedKeyLeadingNewline,
                                originalEndedWithCR: rollback.originalAuthSnapshot.data.last == 0x0D,
                                from: working
                            )
                            if reverted.removed {
                                working = reverted.text
                                changed = true
                            }
                        }

                        if changed {
                            let mode = Self.preservedSafeFileMode(existing: snapshot.mode, defaultMode: 0o600)
                            _ = try writeFileAtomically(
                                Data(working.utf8),
                                to: authorizedKeysURL,
                                mode: mode,
                                expectedSnapshot: snapshot,
                                label: "~/.ssh/authorized_keys",
                                invokeHook: false,
                                revokingAuthorization: true,
                                journalAuthorizedKeysSwap: journalRollbackSwap
                            )
                        }

                        if let keyBody = targetKeyBody {
                            let residuals = Self.findResidualAuthorizedKeyBodies([keyBody], in: working)
                            if !residuals.isEmpty {
                                authReverted = false
                                residualAuthBodies.append(contentsOf: residuals)
                                failures.append("~/.ssh/authorized_keys 中本次新增公钥的授权行已被外部修改，未能自动撤销，已保留外部改动与撤销记录")
                            } else {
                                authReverted = true
                            }
                        } else {
                            authReverted = true
                        }
                    }
                }
                if authReverted {
                    try syncAuthorizedKeysDirectory()
                }
            } catch let crash as SimulatedHardCrashError {
                throw crash
            } catch {
                // 未决交换须与首次配置的完整账本一起保留，供重启后的撤销恢复。
                if hasPendingAuthorizedKeysSwap { throw error }
                authReverted = false
                if let body = rollback.addedAuthorizedKeyBody ?? rollback.generatedKeyBody {
                    residualAuthBodies.append(body)
                }
                failures.append("未能自动回滚 ~/.ssh/authorized_keys（\(error.localizedDescription)）")
            }

            if !authReverted {
                residualAuthorizedEntry = rollback.addedAuthorizedKeyEntry
            }
        }

        // 2. 回滚本次对 ~/.ssh/config 单行 Include 的写入：
        //    - 外部已删除时保留删除，绝不重建；
        //    - 权限/属主不安全时直接拒绝修改，不自动改权、不在回滚中保留其条目。
        if rollback.wroteSSHConfig {
            var configReverted = false
            do {
                if let sshDirInfo = try validateDirectoryIfPresent(sshDirectory, label: "~/.ssh") {
                    try ensureNotGroupOrWorldWritable(
                        sshDirInfo,
                        label: "~/.ssh",
                        reason: "回滚期间检测到 ~/.ssh 权限不安全，已拒绝自动修改权限，请先手工修复权限（chmod 700 ~/.ssh）。"
                    )
                }
                let snapshot = try captureSnapshot(of: sshConfigURL, label: "~/.ssh/config")
                if !snapshot.exists {
                    // 外部进程已删除 ~/.ssh/config，保留外部删除，绝不重建！
                    configReverted = true
                } else {
                    if let info = snapshot.info {
                        try ensureNotGroupOrWorldWritable(
                            info,
                            label: "~/.ssh/config",
                            reason: "回滚期间检测到 ~/.ssh/config 权限变为组或其他用户可写，已拒绝修改权限或保留其中条目；请先手工核对文件内容并执行 chmod 600 ~/.ssh/config。"
                        )
                    }
                    if let writtenSnap = rollback.writtenConfigSnapshot, snapshot.data == writtenSnap.data {
                        // 内容字节与本次写入完全一致（将字节比对与元数据比对解耦）：
                        if !rollback.originalConfigSnapshot.exists {
                            if Self.snapshotsMatch(writtenSnap, snapshot) {
                                try removeFileMatchingSnapshot(
                                    sshConfigURL,
                                    expectedSnapshot: writtenSnap,
                                    label: "~/.ssh/config",
                                    invokeHook: false,
                                    journalQuarantine: journalRollbackQuarantine,
                                    clearQuarantine: clearRollbackQuarantine
                                )
                            } else {
                                let mode = Self.preservedSafeFileMode(existing: snapshot.mode, defaultMode: 0o600)
                                _ = try writeFileAtomically(
                                    Data(),
                                    to: sshConfigURL,
                                    mode: mode,
                                    expectedSnapshot: snapshot,
                                    label: "~/.ssh/config",
                                    invokeHook: false
                                )
                            }
                        } else {
                            let mode = Self.preservedSafeFileMode(existing: snapshot.mode, defaultMode: 0o600)
                            _ = try writeFileAtomically(
                                rollback.originalConfigSnapshot.data,
                                to: sshConfigURL,
                                mode: mode,
                                expectedSnapshot: snapshot,
                                label: "~/.ssh/config",
                                invokeHook: false
                            )
                        }
                        configReverted = true
                    } else {
                        // 外部已并发修改内容或元数据：绝不删除文件，仅剥离本次写入的 Mimi 标记 Include 并保留当前元数据。
                        let text = try decodeUTF8(snapshot.data, label: "~/.ssh/config")
                        let currentStripped = try Self.stripManagedIncludeLine(from: text)
                        if rollback.originalHadManagedInclude {
                            configReverted = true
                        } else if currentStripped.hadManagedInclude {
                            let mode = Self.preservedSafeFileMode(existing: snapshot.mode, defaultMode: 0o600)
                            _ = try writeFileAtomically(
                                Data(currentStripped.remaining.utf8),
                                to: sshConfigURL,
                                mode: mode,
                                expectedSnapshot: snapshot,
                                label: "~/.ssh/config",
                                invokeHook: false
                            )
                            configReverted = true
                        } else {
                            configReverted = true
                        }
                    }
                }
            } catch {
                configReverted = false
                failures.append("未能自动回滚 ~/.ssh/config（\(error.localizedDescription)）")
            }

            if !configReverted {
                residualConfigManaged = true
            }
        }

        // 3. 回滚本次新建的 ~/.ssh/mimi/config（仅匹配本次写入快照时删除；外部修改或替换则保全并记录冲突版本）
        if rollback.wroteMimiConfig, let writtenMimiSnap = rollback.writtenMimiConfigSnapshot {
            do {
                try removeFileMatchingSnapshot(
                    mimiConfigURL,
                    expectedSnapshot: writtenMimiSnap,
                    label: "~/.ssh/mimi/config",
                    invokeHook: false
                )
            } catch {
                residualMimiConfigVersion = FileVersionFingerprint.from(data: writtenMimiSnap.data)
                if case ConfigError.conflictingKeyFiles = error {
                    residualMimiConfigConflict = true
                }
                failures.append("未能自动回滚 ~/.ssh/mimi/config（\(error.localizedDescription)）")
            }
        }

        // 4. 回滚本次新建的 ~/.ssh/mimi/known_hosts（仅匹配本次写入快照时删除；外部替换则保全并记录冲突）
        switch rollback.knownHostsMutation {
        case .unchanged:
            break
        case .created(let writtenSnapshot):
            do {
                try removeFileMatchingSnapshot(
                    knownHostsURL,
                    expectedSnapshot: writtenSnapshot,
                    label: "~/.ssh/mimi/\(Self.knownHostsFileName)",
                    invokeHook: false
                )
            } catch {
                residualKnownHostsVersion = FileVersionFingerprint.from(data: writtenSnapshot.data)
                if case ConfigError.conflictingKeyFiles = error {
                    residualKnownHostsConflict = true
                }
                failures.append("未能回滚新建的 ~/.ssh/mimi/\(Self.knownHostsFileName)（\(error.localizedDescription)）")
            }
        }

        // 5. 按发布快照隔离回滚本次新建的密钥文件（绝不删外部替换的同名文件，隔离前先入账）。
        //    只记录原发布 inode，重试时仍可清理仅改过权限的密钥，但不会认领相同字节的替换文件。
        if rollback.createdPrivateKey, let snapshot = rollback.createdPrivateKeySnapshot, let info = snapshot.info {
            do {
                try removeFileMatchingSnapshot(
                    privateKeyURL,
                    expectedSnapshot: snapshot,
                    label: Self.keyFileName,
                    invokeHook: false,
                    journalQuarantine: journalRollbackQuarantine,
                    clearQuarantine: clearRollbackQuarantine
                )
            } catch ConfigError.conflictingKeyFiles {
                residualKeyIdentities[Self.keyFileName] = FileIdentity(dev: info.dev, ino: info.ino)
                failures.append("私钥 \(Self.keyFileName) 在回滚前权限或内容发生变化，已保留未删除与归属记录")
            } catch {
                residualKeyIdentities[Self.keyFileName] = FileIdentity(dev: info.dev, ino: info.ino)
                failures.append("未能回滚新建私钥 \(Self.keyFileName)（\(error.localizedDescription)）")
            }
        }
        if rollback.createdPublicKey, let snapshot = rollback.createdPublicKeySnapshot, let info = snapshot.info {
            do {
                try removeFileMatchingSnapshot(
                    publicKeyURL,
                    expectedSnapshot: snapshot,
                    label: "\(Self.keyFileName).pub",
                    invokeHook: false,
                    journalQuarantine: journalRollbackQuarantine,
                    clearQuarantine: clearRollbackQuarantine
                )
            } catch ConfigError.conflictingKeyFiles {
                residualKeyIdentities["\(Self.keyFileName).pub"] = FileIdentity(dev: info.dev, ino: info.ino)
                failures.append("公钥 \(Self.keyFileName).pub 在回滚前权限或内容发生变化，已保留未删除与归属记录")
            } catch {
                residualKeyIdentities["\(Self.keyFileName).pub"] = FileIdentity(dev: info.dev, ino: info.ino)
                failures.append("未能回滚新建公钥 \(Self.keyFileName).pub（\(error.localizedDescription)）")
            }
        }

        // 6. 恢复或保留可撤销状态账本（明确区分已证实归属版本与待处理冲突）。
        if let residualAuthorizedEntry {
            fallbackState.authorizedKeyEntry = residualAuthorizedEntry
            fallbackState.authorizedKeyBody = rollback.addedAuthorizedKeyBody ?? rollback.generatedKeyBody
            fallbackState.authorizedKeyAddedLeadingNewline = rollback.addedAuthorizedKeyLeadingNewline
        }
        if residualAuthorizedEntry != nil || !residualAuthBodies.isEmpty {
            fallbackState.authorizedKeysOriginalEndedWithCR = rollback.originalAuthSnapshot.data.last == 0x0D
        }
        for body in residualAuthBodies where !fallbackState.residualAuthorizedKeyBodies.contains(body) {
            fallbackState.residualAuthorizedKeyBodies.append(body)
        }
        if residualConfigManaged {
            fallbackState.managedHostAlias = Self.hostAlias
            fallbackState.managedUsername = rollback.writtenUsername
        }
        if let ver = residualMimiConfigVersion {
            fallbackState.mimiConfigVersion = ver
        }
        if residualMimiConfigConflict {
            fallbackState.mimiConfigConflict = true
        }
        if !residualKeyIdentities.isEmpty {
            fallbackState.pendingKeyIdentities = residualKeyIdentities
            if let fp = rollback.generatedKeyFingerprint { fallbackState.keyFingerprint = fp }
            if let body = rollback.generatedKeyBody { fallbackState.publicKeyBody = body }
        }
        if let ver = residualKnownHostsVersion {
            fallbackState.managedKnownHosts = true
            fallbackState.knownHostsVersion = ver
        }
        if residualKnownHostsConflict {
            fallbackState.managedKnownHosts = true
            fallbackState.knownHostsConflict = true
        }
        for artifact in rollback.residualStagedKeyArtifacts where !fallbackState.stagedKeyArtifacts.contains(artifact) {
            fallbackState.stagedKeyArtifacts.append(artifact)
            failures.append("未能清理密钥暂存目录 ~/.ssh/mimi/\(artifact.directoryName)")
        }
        for artifact in residualQuarantinedFiles where !fallbackState.quarantinedFileArtifacts.contains(artifact) {
            fallbackState.quarantinedFileArtifacts.append(artifact)
            failures.append("未能清理隔离文件 ~/.ssh/mimi/\(artifact.quarantineDirectoryName)")
        }

        if rollback.mimiDirectory.createdByMimi {
            let identity = rollback.mimiDirectory.identity
            do {
                let result = try removeOwnedMimiSSHDirectoryIfEmpty(identity, quarantine: nil) { quarantine in
                    var persisted = try loadRollbackJournal()
                    persisted.mimiDirectoryIdentity = identity
                    persisted.mimiDirectoryQuarantine = quarantine
                    fallbackState.mimiDirectoryQuarantine = quarantine
                    try saveManagedState(persisted, invokeHook: false)
                }
                fallbackState.mimiDirectoryQuarantine = nil
                fallbackState.mimiDirectoryIdentity = nil
                switch result {
                case .removed, .missing: break
                case .notEmpty, .notOwned:
                    if !fallbackState.isEmpty { fallbackState.mimiDirectoryIdentity = identity }
                }
            } catch {
                failures.append("未能清理 ~/.ssh/mimi（\(error.localizedDescription)）")
            }
        }
        if rollbackJournalReadError == nil {
            do {
                if !failures.isEmpty && !fallbackState.isEmpty {
                    try saveManagedState(fallbackState, invokeHook: false)
                } else {
                    try removeManagedState()
                }
            } catch {
                failures.append("未能恢复 Mimi SSH 状态文件（\(error.localizedDescription)）")
            }
        }

        if failures.isEmpty {
            return RollbackOutcome(fullyRolledBack: true, detail: nil)
        }
        return RollbackOutcome(
            fullyRolledBack: false,
            detail: "部分已写入项未能自动回滚，请点击「移除本机 SSH 配置」清理：\(failures.joined(separator: "；"))"
        )
    }

    // MARK: - OpenSSH Multi-Profile Effective Config & Isolated Verification (Frozen Snapshot Only)

    func validateCandidateSSHConfig(
        candidateUserConfig: String,
        candidateMimiConfig: String,
        expectedUser: String
    ) async throws {
        let materialized = try materializeEvaluationSSHConfig(
            userConfigText: candidateUserConfig,
            includeSystemConfig: true,
            virtualFileOverrides: [mimiConfigURL.path: candidateMimiConfig]
        )
        defer { materialized.cleanup() }

        try await validateManagedEffectiveProfiles(
            frozenConfigPath: materialized.configFileURL.path,
            expectedUser: expectedUser,
            probeVerifyArguments: nil,
            txKnownHostsPath: nil
        )
    }

    /// 跨「无命令基准」「/bin/cat 探测命令」「Codex 桌面代理命令」与「实际验连参数」均仅针对同一份冻结快照执行 `ssh -G` 校验，
    /// 绝不重新读取实时 `~/.ssh/config` 或 `/etc/ssh/ssh_config`。
    func validateManagedEffectiveProfiles(
        frozenConfigPath: String,
        expectedUser: String,
        probeVerifyArguments: [String]?,
        txKnownHostsPath: String?
    ) async throws {
        // 1. 冻结快照：无命令基准
        let baseEffective = try await resolveEffectiveSSHConfig(
            configPath: frozenConfigPath,
            alias: Self.hostAlias,
            includeSystemConfig: false
        )
        if let conflict = Self.validateEffectiveLoopbackConfig(
            baseEffective,
            expectedUser: expectedUser,
            expectedIdentityFile: expectedIdentityFileConfigValue,
            expectedKnownHostsFile: expectedKnownHostsPath
        ) {
            throw ConfigError.effectiveConfigConflict(conflict)
        }

        // 2. 冻结快照：/bin/cat 探测命令
        let catEffective = try await resolveEffectiveSSHConfig(
            configPath: frozenConfigPath,
            alias: Self.hostAlias,
            includeSystemConfig: false,
            extraOptions: ["-T"],
            remoteCommand: [Self.probeRemoteCommand]
        )
        if let conflict = Self.validateEffectiveLoopbackConfig(
            catEffective,
            expectedUser: expectedUser,
            expectedIdentityFile: expectedIdentityFileConfigValue,
            expectedKnownHostsFile: expectedKnownHostsPath
        ) {
            throw ConfigError.effectiveConfigConflict("探测命令（/bin/cat）有效配置异常：\(conflict)")
        }
        guard Self.effectiveEndpointAuthAndTrustMatch(baseEffective, catEffective) else {
            throw ConfigError.effectiveConfigConflict("探测命令（/bin/cat）与基准配置的有效端点、身份或信任参数不一致。")
        }

        // 3. 冻结快照：Codex 桌面版代理命令画像（捕获 Match command "*codex*" 等规则）
        for proxyCmd in Self.desktopProxyRemoteCommands {
            let proxyEffective = try await resolveEffectiveSSHConfig(
                configPath: frozenConfigPath,
                alias: Self.hostAlias,
                includeSystemConfig: false,
                extraOptions: ["-T"],
                remoteCommand: proxyCmd
            )
            if let conflict = Self.validateEffectiveLoopbackConfig(
                proxyEffective,
                expectedUser: expectedUser,
                expectedIdentityFile: expectedIdentityFileConfigValue,
                expectedKnownHostsFile: expectedKnownHostsPath
            ) {
                throw ConfigError.effectiveConfigConflict("Codex 桌面代理命令有效配置异常：\(conflict)")
            }
            guard Self.effectiveEndpointAuthAndTrustMatch(catEffective, proxyEffective) else {
                throw ConfigError.effectiveConfigConflict("Codex 桌面代理命令与探测命令的有效端点、身份或信任参数不一致。")
            }
        }

        // 4. 实际验连命令行参数（绑定同一份冻结快照 + 事务内 known_hosts 副本）
        if let probeVerifyArguments, let txKnownHostsPath {
            let probeEffective = try await resolveEffectiveSSHConfig(rawArguments: probeVerifyArguments)
            if let conflict = Self.validateEffectiveLoopbackConfig(
                probeEffective,
                expectedUser: expectedUser,
                expectedIdentityFile: expectedIdentityFileConfigValue,
                expectedKnownHostsFile: txKnownHostsPath
            ) {
                throw ConfigError.effectiveConfigConflict("实际验连参数有效配置异常：\(conflict)")
            }
            guard Self.effectiveEndpointAuthAndTrustMatch(baseEffective, probeEffective, ignoreKnownHostsPath: true) else {
                throw ConfigError.effectiveConfigConflict("实际验连参数与托管配置的有效端点、身份或信任参数不一致。")
            }
        }
    }

    /// 始终针对冻结快照执行 `ssh -G`（始终显式传递 `-F <frozenPath>`，绝不读取实时 `~/.ssh/config` 或系统实时配置）。
    func resolveEffectiveSSHConfig(
        configPath: String,
        alias: String,
        includeSystemConfig: Bool = true,
        extraOptions: [String] = [],
        remoteCommand: [String] = []
    ) async throws -> EffectiveSSHConfig {
        var materialized: MaterializedSSHConfig?
        defer { materialized?.cleanup() }

        var rawArgs: [String] = []
        if includeSystemConfig {
            let rawText: String
            if let rawData = try readEvaluationRegularFileIfPresent(at: URL(fileURLWithPath: configPath), label: "~/.ssh/config") {
                rawText = try decodeUTF8(rawData, label: "~/.ssh/config")
            } else {
                rawText = ""
            }
            let snapshot = try materializeEvaluationSSHConfig(
                userConfigText: rawText,
                includeSystemConfig: true
            )
            materialized = snapshot
            rawArgs.append(contentsOf: ["-F", snapshot.configFileURL.path])
        } else {
            rawArgs.append(contentsOf: ["-F", configPath])
        }
        rawArgs.append(contentsOf: extraOptions)
        rawArgs.append(alias)
        rawArgs.append(contentsOf: remoteCommand)

        return try await resolveEffectiveSSHConfig(rawArguments: rawArgs)
    }

    func resolveEffectiveSSHConfig(rawArguments: [String]) async throws -> EffectiveSSHConfig {
        guard let fIndex = rawArguments.firstIndex(of: "-F"),
              fIndex + 1 < rawArguments.count,
              !rawArguments[fIndex + 1].isEmpty else {
            throw ConfigError.effectiveConfigConflict("ssh -G 必须绑定冻结快照配置文件（-F），已拒绝读取实时 SSH 配置。")
        }
        let arguments = ["-G"] + rawArguments
        let result: CommandResult
        do {
            result = try await runCommand(
                URL(fileURLWithPath: "/usr/bin/ssh"),
                arguments,
                .seconds(10),
                nil
            )
        } catch {
            throw ConfigError.effectiveConfigConflict("无法解析 SSH 配置：\(error.localizedDescription)")
        }
        guard result.status == 0 else {
            let stderr = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ConfigError.effectiveConfigConflict(stderr.isEmpty ? "ssh -G 返回状态码 \(result.status)" : stderr)
        }
        return Self.parseEffectiveSSHConfig(result.stdoutText)
    }

    /// 构造绑定到冻结配置快照与事务内专用 `known_hosts` 副本的验连参数：
    /// 显式固定 `HostKeyAlias`、`AddressFamily=inet`、`IdentityFile`、`IdentitiesOnly=yes`、`NoHostAuthenticationForLocalhost=no`、`HashKnownHosts=no`、`KnownHostsCommand=none` 与 `VerifyHostKeyDNS=no`。
    func buildVerifyLoopbackSSHArguments(
        username: String,
        verifiedConfigPath: String,
        txKnownHostsPath: String,
        strictHostKeyChecking: String = "accept-new"
    ) -> [String] {
        [
            "-F", verifiedConfigPath,
            "-T",
            "-o", "BatchMode=yes",
            "-o", "HostName=127.0.0.1",
            "-o", "AddressFamily=inet",
            "-o", "Port=22",
            "-o", "User=\(username)",
            "-o", "HostKeyAlias=\(Self.hostAlias)",
            "-o", "IdentityFile=\"\(privateKeyURL.path)\"",
            "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none",
            "-o", "PubkeyAuthentication=yes",
            "-o", "PreferredAuthentications=publickey",
            "-o", "PasswordAuthentication=no",
            "-o", "KbdInteractiveAuthentication=no",
            "-o", "UserKnownHostsFile=\"\(txKnownHostsPath)\"",
            "-o", "GlobalKnownHostsFile=none",
            "-o", "KnownHostsCommand=none",
            "-o", "VerifyHostKeyDNS=no",
            "-o", "NoHostAuthenticationForLocalhost=no",
            "-o", "HashKnownHosts=no",
            "-o", "StrictHostKeyChecking=\(strictHostKeyChecking)",
            "-o", "UpdateHostKeys=no",
            "-o", "ClearAllForwardings=yes",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "ProxyJump=none",
            "-o", "ProxyCommand=none",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ControlPersist=no",
            "-o", "CanonicalizeHostname=no",
            "-o", "PermitLocalCommand=no",
            "-o", "RemoteCommand=none",
            "-o", "RequestTTY=no",
            "-o", "SessionType=default",
            "-o", "ForkAfterAuthentication=no",
            "-o", "ConnectTimeout=5",
            Self.hostAlias,
            Self.probeRemoteCommand,
        ]
    }

    func verifyLoopbackSSH(arguments: [String]) async throws {
        let probePayload = Data("mimi-ssh-probe-\(UUID().uuidString)\n".utf8)
        let result: CommandResult
        do {
            result = try await runCommand(
                URL(fileURLWithPath: "/usr/bin/ssh"),
                arguments,
                .seconds(12),
                probePayload
            )
        } catch {
            throw ConfigError.verificationFailed(error.localizedDescription)
        }
        guard result.status == 0 else {
            let stderr = result.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            if stderr.localizedCaseInsensitiveContains("Connection refused") {
                throw ConfigError.verificationFailed("本机 22 端口未响应，请先完成第 1 步打开「远程登录」。")
            }
            throw ConfigError.verificationFailed(stderr)
        }
        guard result.stdout == probePayload else {
            throw ConfigError.verificationFailed("本机 SSH 双向输入输出握手未通过，Codex 桌面版代理可能无法正常通信（请检查 StdinNull 或 shell 启动输出）。")
        }
    }

    // MARK: - Concurrency Serialization (In-process + Cross-process Anchor, Directory & File Advisory Locks)

    /// 解析为真实物理路径（使用 POSIX `realpath`，消除 `URL.resolvingSymlinksInPath()` 不解析 `/var` 等边界）。
    private static func canonicalExistingPath(for url: URL) -> String? {
        guard let cPath = Darwin.realpath(url.path, nil) else { return nil }
        defer { Darwin.free(cPath) }
        return String(cString: cPath)
    }

    /// 跨进程锁锚点目录（解析为经校验的真实当前用户目录）：
    /// 允许 `homeDirectory` 本身为指向当前用户真实目录的符号链接（如 `/var` -> `/private/var` 或符号链接主目录），
    /// 同时保留对 `~/.ssh`、`stateDir`、锁文件等全部受管路径的严格 `O_NOFOLLOW` 符号链接拒绝。
    var lockAnchorDirectoryURL: URL {
        let stateDir = stateFileURL.deletingLastPathComponent().standardizedFileURL
        let home = homeDirectory.standardizedFileURL
        let startURL: URL = (stateDir.path == home.path || stateDir.path.hasPrefix(home.path + "/"))
            ? home
            : stateDir
        var cursor = startURL
        while true {
            if let realPath = Self.canonicalExistingPath(for: cursor) {
                var st = stat()
                if Darwin.lstat(realPath, &st) == 0,
                   (st.st_mode & S_IFMT) == S_IFDIR,
                   st.st_uid == Darwin.geteuid() {
                    return URL(fileURLWithPath: realPath, isDirectory: true)
                }
                // 路径已存在但不是当前用户目录（例如指向他人目录或普通文件的符号链接）：交由 validatedLockAnchorDirectoryURL 报错。
                return URL(fileURLWithPath: realPath, isDirectory: true)
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        return home.resolvingSymlinksInPath().standardizedFileURL
    }

    private func validatedLockAnchorDirectoryURL() throws -> URL {
        // 若 homeDirectory 本身已存在（含符号链接），其目标必须是当前用户拥有的真实目录（绝不放行悬空符号链接或指向他人目录的符号链接）。
        var homeLSt = stat()
        if Darwin.lstat(homeDirectory.path, &homeLSt) == 0 {
            guard let realHome = Self.canonicalExistingPath(for: homeDirectory) else {
                throw ConfigError.unsafeFileSystemTarget("用户主目录是悬空符号链接或无法解析。")
            }
            var realSt = stat()
            guard Darwin.lstat(realHome, &realSt) == 0,
                  (realSt.st_mode & S_IFMT) == S_IFDIR,
                  realSt.st_uid == Darwin.geteuid() else {
                throw ConfigError.unsafeFileSystemTarget("用户主目录不是有效的当前用户目录。")
            }
        }
        let anchor = lockAnchorDirectoryURL
        var st = stat()
        guard Darwin.lstat(anchor.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == Darwin.geteuid() else {
            throw ConfigError.unsafeFileSystemTarget("锁锚点目录（\(anchor.lastPathComponent)）不是有效的当前用户目录。")
        }
        return anchor
    }

    /// 跨进程写锁：固定按「锚点目录独占锁 -> 创建/校验状态目录 -> 状态目录独占锁 -> 锁文件独占锁」顺序加锁，
    /// 确保即便状态目录与锁文件均尚未存在，也能与只读优先校验严格互斥且无死锁。
    func withSerializedLock<T: Sendable>(_ operation: () async throws -> T) async throws -> T {
        let anchorDir = try validatedLockAnchorDirectoryURL()
        return try await CodexLocalSSHOperationLock.shared.withLock(key: anchorDir.path) {
            let anchorLockFD = try await acquireDirectoryAdvisoryLock(at: anchorDir, exclusive: true)
            defer {
                if let anchorLockFD { Darwin.close(anchorLockFD) }
            }
            try ensureStateDirectory()
            let stateDir = stateFileURL.deletingLastPathComponent().standardizedFileURL
            let dirLockFD: Int32? = Self.canonicalExistingPath(for: stateDir) == anchorDir.path
                ? nil
                : try await acquireDirectoryAdvisoryLock(at: stateDir, exclusive: true)
            defer {
                if let dirLockFD { Darwin.close(dirLockFD) }
            }
            let fileLockFD = try await acquireAdvisoryFileLock(at: lockFileURL)
            defer {
                Darwin.close(fileLockFD)
            }
            return try await operation()
        }
    }

    /// 供 `configure()` 使用的只读优先串行锁：
    /// 先在不创建/不改权任何状态目录与锁文件的前提下，按「锚点目录共享锁 -> 状态目录共享锁（若存在）-> 锁文件共享锁（若存在）」加锁；
    /// 即使状态目录初始不存在，也能通过锚点目录共享锁与跨进程写者严格互斥；仅当确需首次写入状态时才释放共享锁并按同序升级为独占写锁。
    func withReadOnlyFirstSerializedLock<T: Sendable>(
        tryReadOnly: () async throws -> T?,
        performWrite: () async throws -> T
    ) async throws -> T {
        let anchorDir = try validatedLockAnchorDirectoryURL()
        return try await CodexLocalSSHOperationLock.shared.withLock(key: anchorDir.path) {
            let stateDir = stateFileURL.deletingLastPathComponent().standardizedFileURL
            let stateSameAsAnchor = Self.canonicalExistingPath(for: stateDir) == anchorDir.path
            var readAnchorLockFD = try await acquireDirectoryAdvisoryLock(at: anchorDir, exclusive: false)
            var readDirLockFD: Int32?
            var readFileLockFD: Int32?
            func releaseReadLocks() {
                if let fd = readFileLockFD {
                    Darwin.close(fd)
                    readFileLockFD = nil
                }
                if let fd = readDirLockFD {
                    Darwin.close(fd)
                    readDirLockFD = nil
                }
                if let fd = readAnchorLockFD {
                    Darwin.close(fd)
                    readAnchorLockFD = nil
                }
            }
            do {
                if !stateSameAsAnchor {
                    readDirLockFD = try await acquireDirectoryAdvisoryLock(at: stateDir, exclusive: false)
                }
                if readDirLockFD != nil || stateSameAsAnchor {
                    readFileLockFD = try await acquireExistingValidatedAdvisoryFileLockIfPresent(at: lockFileURL)
                }
                if let result = try await tryReadOnly() {
                    releaseReadLocks()
                    return result
                }
            } catch {
                releaseReadLocks()
                throw error
            }
            releaseReadLocks()

            let writeAnchorLockFD = try await acquireDirectoryAdvisoryLock(at: anchorDir, exclusive: true)
            defer {
                if let writeAnchorLockFD { Darwin.close(writeAnchorLockFD) }
            }
            try ensureStateDirectory()
            let writeDirLockFD: Int32? = Self.canonicalExistingPath(for: stateDir) == anchorDir.path
                ? nil
                : try await acquireDirectoryAdvisoryLock(at: stateDir, exclusive: true)
            defer {
                if let writeDirLockFD { Darwin.close(writeDirLockFD) }
            }
            let writeFileLockFD = try await acquireAdvisoryFileLock(at: lockFileURL)
            defer {
                Darwin.close(writeFileLockFD)
            }
            return try await performWrite()
        }
    }

    private func acquireDirectoryAdvisoryLock(at dirURL: URL, exclusive: Bool) async throws -> Int32? {
        guard try validateDirectoryIfPresent(dirURL, label: dirURL.lastPathComponent) != nil else {
            return nil
        }
        let lockFlag = exclusive ? O_EXLOCK : O_SHLOCK
        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            let fd = Darwin.open(dirURL.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | lockFlag | O_NONBLOCK)
            if fd >= 0 {
                var st = stat()
                guard Darwin.fstat(fd, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFDIR,
                      st.st_uid == Darwin.geteuid() else {
                    Darwin.close(fd)
                    throw ConfigError.unsafeFileSystemTarget("\(dirURL.lastPathComponent) 类型或属主不安全。")
                }
                return fd
            }
            let err = errno
            if err == ENOENT {
                return nil
            }
            if err == ELOOP {
                throw ConfigError.unsafeFileSystemTarget("\(dirURL.lastPathComponent) 是符号链接。")
            }
            if err != EWOULDBLOCK && err != EAGAIN && err != EINTR {
                throw ConfigError.fileOperationFailed("获取目录并发锁失败：\(Self.posixErrorMessage(err))")
            }
            if ContinuousClock.now >= deadline {
                throw ConfigError.concurrentModification("等待另一项 SSH 配置操作超时。")
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func acquireExistingValidatedAdvisoryFileLockIfPresent(at url: URL) async throws -> Int32? {
        guard try validateRegularFileIfPresent(url, label: url.lastPathComponent) != nil else {
            return nil
        }
        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_SHLOCK | O_NONBLOCK)
            if fd >= 0 {
                var st = stat()
                guard Darwin.fstat(fd, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFREG,
                      st.st_uid == Darwin.geteuid() else {
                    Darwin.close(fd)
                    throw ConfigError.unsafeFileSystemTarget("\(url.lastPathComponent) 类型或属主不安全。")
                }
                return fd
            }
            let err = errno
            if err == ENOENT {
                return nil
            }
            if err == ELOOP {
                throw ConfigError.unsafeFileSystemTarget("\(url.lastPathComponent) 是符号链接。")
            }
            if err != EWOULDBLOCK && err != EAGAIN && err != EINTR {
                throw ConfigError.fileOperationFailed("获取只读并发锁失败：\(Self.posixErrorMessage(err))")
            }
            if ContinuousClock.now >= deadline {
                throw ConfigError.concurrentModification("等待另一项 SSH 配置操作超时。")
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    private func acquireAdvisoryFileLock(at url: URL) async throws -> Int32 {
        try validateRegularFileIfPresent(url, label: url.lastPathComponent)
        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK, 0o600)
            if fd >= 0 {
                var st = stat()
                guard Darwin.fstat(fd, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFREG,
                      st.st_uid == Darwin.geteuid() else {
                    Darwin.close(fd)
                    throw ConfigError.unsafeFileSystemTarget("\(url.lastPathComponent) 类型或属主不安全。")
                }
                _ = Darwin.fchmod(fd, 0o600)
                return fd
            }
            let err = errno
            if err == ELOOP {
                throw ConfigError.unsafeFileSystemTarget("\(url.lastPathComponent) 是符号链接。")
            }
            if err != EWOULDBLOCK && err != EAGAIN && err != EINTR {
                throw ConfigError.fileOperationFailed("获取并发锁失败：\(Self.posixErrorMessage(err))")
            }
            if ContinuousClock.now >= deadline {
                throw ConfigError.concurrentModification("等待另一项 SSH 配置操作超时。")
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}

/// 进程内按目录串行化所有 SSH 配置读写与撤销，避免双入口或重入并发写盘。
private actor CodexLocalSSHOperationLock {
    static let shared = CodexLocalSSHOperationLock()

    private var lockedKeys: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func withLock<T: Sendable>(key: String, operation: () async throws -> T) async throws -> T {
        await acquire(key: key)
        defer { release(key: key) }
        return try await operation()
    }

    private func acquire(key: String) async {
        if !lockedKeys.contains(key) {
            lockedKeys.insert(key)
            return
        }
        await withCheckedContinuation { continuation in
            waiters[key, default: []].append(continuation)
        }
    }

    private func release(key: String) {
        if var queue = waiters[key], !queue.isEmpty {
            let next = queue.removeFirst()
            if queue.isEmpty {
                waiters.removeValue(forKey: key)
            } else {
                waiters[key] = queue
            }
            next.resume()
        } else {
            lockedKeys.remove(key)
        }
    }
}
