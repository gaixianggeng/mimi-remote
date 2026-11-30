import Darwin
import Foundation

extension CodexLocalSSHConfigurator.ManagedState {
    mutating func updateAuthorizedKeysSwap(
        _ identity: CodexLocalSSHConfigurator.FileIdentity,
        artifact: CodexLocalSSHConfigurator.AuthorizedKeysSwapArtifact?
    ) {
        if let index = authorizedKeysSwaps.firstIndex(where: { $0.directoryIdentity == identity }) {
            if let artifact {
                authorizedKeysSwaps[index] = artifact
            } else {
                authorizedKeysSwaps.remove(at: index)
            }
        } else if let artifact {
            authorizedKeysSwaps.append(artifact)
        }
    }
}

extension CodexLocalSSHConfigurator {
    typealias AuthorizedKeysSwapJournal = (FileIdentity, AuthorizedKeysSwapArtifact?) throws -> Void

    static func authorizedKeysAccessVersion(_ snapshot: FileSnapshot) throws -> FileVersionFingerprint {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return .from(data: try encoder.encode(snapshot.metadata))
    }

    func replaceExistingFileWithSwapCAS(
        _ data: Data,
        to targetURL: URL,
        mode: mode_t,
        expectedSnapshot: FileSnapshot,
        label: String,
        invokeHook: Bool,
        revokingAuthorization: Bool,
        journalAuthorizedKeysSwap: AuthorizedKeysSwapJournal?
    ) throws -> FileSnapshot {
        let parentFD = try openVerifiedParentDirectoryFD(for: targetURL, label: label)
        defer { Darwin.close(parentFD) }
        let parentDir = targetURL.deletingLastPathComponent()
        let targetName = targetURL.lastPathComponent

        let stageDirName = ".mimi-cas-\(UUID().uuidString)"
        guard Darwin.mkdirat(parentFD, stageDirName, 0o700) == 0 else {
            throw ConfigError.fileOperationFailed("无法创建原子交换暂存目录更新 \(label)：\(Self.posixErrorMessage())")
        }
        let stageDirFD = Darwin.openat(parentFD, stageDirName, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        guard stageDirFD >= 0 else {
            _ = Darwin.unlinkat(parentFD, stageDirName, AT_REMOVEDIR)
            throw ConfigError.fileOperationFailed("无法打开原子交换暂存目录更新 \(label)：\(Self.posixErrorMessage())")
        }
        _ = Darwin.fchmod(stageDirFD, 0o700)

        var keepStageDir = false
        var itemPresentInStage = false
        defer {
            if itemPresentInStage && !keepStageDir {
                _ = Darwin.unlinkat(stageDirFD, "item", 0)
            }
            Darwin.close(stageDirFD)
            if !keepStageDir {
                _ = Darwin.unlinkat(parentFD, stageDirName, AT_REMOVEDIR)
            }
        }

        let writtenSnapshot = try writeStagedItem(
            data,
            inDirectoryFD: stageDirFD,
            fileName: "item",
            mode: mode,
            preserveFrom: expectedSnapshot,
            label: label
        )
        itemPresentInStage = true

        if invokeHook, let beforeAtomicCommit {
            try beforeAtomicCommit(targetURL)
        }

        // 写前基于父目录描述符重验目标文件类型、属主与完整快照。
        let preSwapSnapshot = try captureSnapshot(inDirectoryFD: parentFD, fileName: targetName, label: label)
        try verifySnapshotUnchanged(expectedSnapshot, current: preSwapSnapshot, label: label)

        // 确定性测试钩子：模拟在最终快照核验通过之后、原子交换之前瞬间发生外部换档/写入。
        if invokeHook || revokingAuthorization, let afterVerifyBeforeCommit {
            try afterVerifyBeforeCommit(targetURL)
        }

        var swapArtifact: AuthorizedKeysSwapArtifact?
        if let journalAuthorizedKeysSwap {
            var stageSt = stat()
            guard Darwin.fstat(stageDirFD, &stageSt) == 0,
                  stageSt.st_uid == Darwin.geteuid(), (stageSt.st_mode & 0o7777) == 0o700,
                  let publishedInfo = writtenSnapshot.info else {
                throw ConfigError.unsafeFileSystemTarget(stageDirName)
            }
            var artifact = try AuthorizedKeysSwapArtifact(
                directoryName: stageDirName,
                directoryIdentity: FileIdentity(dev: stageSt.st_dev, ino: stageSt.st_ino),
                publishedInfo: publishedInfo,
                publishedVersion: .from(data: writtenSnapshot.data),
                publishedAccessVersion: Self.authorizedKeysAccessVersion(writtenSnapshot)
            )
            if revokingAuthorization, let info = expectedSnapshot.info {
                artifact.expectedDisplaced = try .init(
                    info: info,
                    data: .from(data: expectedSnapshot.data),
                    access: Self.authorizedKeysAccessVersion(expectedSnapshot)
                )
            }
            // 先同步隔离位置，再持久化账本。交换中断后必须能按记录找到实际换下的文件。
            try syncDescriptor(stageDirFD, target: .directory, label: stageDirName)
            try syncDescriptor(parentFD, target: .directory, label: stageDirName)
            do {
                try journalAuthorizedKeysSwap(artifact.directoryIdentity, artifact)
            } catch ConfigError.committedDirectorySyncFailed(let detail) {
                keepStageDir = true
                throw ConfigError.committedDirectorySyncFailed(detail)
            }
            swapArtifact = artifact
            // 从入账起，只有可重试的清理流程可以删除该目录及其条目。
            keepStageDir = true
        }

        // 原子交换：一次系统调用将目标换为新版本，同时把实际被换下的真实目录项保全在独占 0700 stageDirFD/item 中。
        if Darwin.renameatx_np(stageDirFD, "item", parentFD, targetName, UInt32(RENAME_SWAP)) != 0 {
            let err = errno
            if let swapArtifact, let journalAuthorizedKeysSwap {
                try finishAuthorizedKeysSwap(
                    swapArtifact, cleaning: swapArtifact.publication, parentFD: parentFD,
                    stageFD: stageDirFD, journal: journalAuthorizedKeysSwap
                )
            }
            if err == ENOENT {
                throw ConfigError.concurrentModification("\(label) 在原子替换瞬间已被外部删除。")
            }
            throw ConfigError.fileOperationFailed("原子交换 \(label) 失败：\(Self.posixErrorMessage(err))")
        }
        if swapArtifact != nil, revokingAuthorization, simulateHardCrashPoint == .afterAuthorizedKeysRevocationSwap {
            keepStageDir = true
            throw SimulatedHardCrashError(point: .afterAuthorizedKeysRevocationSwap)
        }

        let displacedMatch = Result {
            try matchesDisplacedSwapFile(expectedSnapshot, stageFD: stageDirFD, label: label, revokingAuthorization: revokingAuthorization)
        }
        if revokingAuthorization, case .failure(let error) = displacedMatch {
            // 无法确认换下的是外部版本时，保留已生效的撤销版和账本，避免恢复托管授权。
            keepStageDir = true
            _ = try? syncCommittedDirectory(stageDirFD, label: stageDirName)
            _ = try? syncCommittedDirectory(parentFD, label: label)
            throw error
        }

        if case .success(true) = displacedMatch {
            if let swapArtifact, let journalAuthorizedKeysSwap, let info = expectedSnapshot.info {
                try syncCommittedDirectory(stageDirFD, label: stageDirName)
                try syncCommittedDirectory(parentFD, label: label)
                let displaced = try AuthorizedKeysSwapArtifact.Version(
                    info: info, data: .from(data: expectedSnapshot.data),
                    access: Self.authorizedKeysAccessVersion(expectedSnapshot)
                )
                try finishAuthorizedKeysSwap(
                    swapArtifact, cleaning: displaced, parentFD: parentFD,
                    stageFD: stageDirFD, journal: journalAuthorizedKeysSwap
                )
                return writtenSnapshot
            }
            // 实际被换下的文件与预期快照完全一致，可以安全销毁旧版本。
            _ = Darwin.unlinkat(stageDirFD, "item", 0)
            itemPresentInStage = false
            return writtenSnapshot
        }

        // 交换已发布新版本。只有确认外部版本已换回且父目录已同步，才允许清理暂存项。
        keepStageDir = true
        let preservedPath = parentDir.appendingPathComponent(stageDirName).appendingPathComponent("item").path
        if let swapArtifact, let journalAuthorizedKeysSwap {
            if !(invokeHook && simulateSwapBackFailure?(label) == true) {
                do {
                    if try recoverAuthorizedKeysSwap(
                        swapArtifact, parentFD: parentFD, stageFD: stageDirFD, journal: journalAuthorizedKeysSwap
                    ) {
                        throw ConfigError.concurrentModification("\(label) 在最终校验后被外部修改，已无损恢复外部版本。")
                    }
                } catch let error as ConfigError {
                    switch error {
                    case .committedDirectorySyncFailed, .concurrentModification: throw error
                    default: break
                    }
                    throw ConfigError.swapRecoveryUnconfirmed("无法确认已换回 \(label)，请核对 \(preservedPath)：\(error.localizedDescription)")
                }
            }
            throw ConfigError.swapRecoveryUnconfirmed("无法确认已换回 \(label)，请核对已保全的 \(preservedPath)。")
        }
        var curTargetSt = stat()
        if Darwin.fstatat(parentFD, targetName, &curTargetSt, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT,
               Darwin.renameatx_np(stageDirFD, "item", parentFD, targetName, UInt32(RENAME_EXCL)) == 0 {
                itemPresentInStage = false
                try syncCommittedDirectory(parentFD, label: label)
                keepStageDir = false
                throw ConfigError.concurrentModification("\(label) 在最终校验后被外部修改，已无损恢复外部版本。")
            }
            throw ConfigError.swapRecoveryUnconfirmed("无法确认已换回 \(label)，已将外部版本完整保留于 \(preservedPath)。")
        }

        if Self.statMatchesSnapshot(curTargetSt, writtenSnapshot),
           !(invokeHook && simulateSwapBackFailure?(label) == true),
           Darwin.renameatx_np(stageDirFD, "item", parentFD, targetName, UInt32(RENAME_SWAP)) == 0 {
            // 期间若又有外部进程换档，换入暂存目录的文件也必须保全。
            var backSt = stat()
            guard Darwin.fstatat(stageDirFD, "item", &backSt, AT_SYMLINK_NOFOLLOW) == 0,
                  Self.statMatchesSnapshot(backSt, writtenSnapshot) else {
                throw ConfigError.swapRecoveryUnconfirmed("换回 \(label) 时发生并发写入，已将冲突版本完整保留于 \(preservedPath)。")
            }
            try syncCommittedDirectory(parentFD, label: label)
            keepStageDir = false
            throw ConfigError.concurrentModification("\(label) 在最终校验后被外部修改，已无损恢复外部版本。")
        }

        throw ConfigError.swapRecoveryUnconfirmed("无法确认已换回 \(label)，已将外部版本完整保留于 \(preservedPath)。")
    }

    private func matchesDisplacedSwapFile(
        _ expected: FileSnapshot, stageFD: Int32, label: String, revokingAuthorization: Bool
    ) throws -> Bool {
        guard let info = try authorizedKeysSwapEntry(in: stageFD, name: "item"),
              info.isRegularFile, info.uid == Darwin.geteuid() else { return false }
        if revokingAuthorization {
            guard info == expected.info else { return false }
            // 复用交换后的读取故障钩子，覆盖撤销时首次读取换下文件的路径。
            if simulateRecoveredPublicationReadFailure?() == true {
                throw ConfigError.fileOperationFailed("读取换下的授权文件失败（\(Self.posixErrorMessage(EIO))）。")
            }
        }
        let snapshot = try captureSnapshot(inDirectoryFD: stageFD, fileName: "item", label: label)
        return Self.snapshotsMatch(expected, snapshot)
    }

    func authorizedKeysSwapEntry(in directoryFD: Int32, name: String) throws -> LStatInfo? {
        var st = stat()
        if Darwin.fstatat(directoryFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 { return LStatInfo(stat: st) }
        let err = errno
        if err == ENOENT { return nil }
        throw ConfigError.fileOperationFailed("无法检查授权交换目录项 \(name)：\(Self.posixErrorMessage(err))")
    }

    func matchesAuthorizedKeysSwapVersion(
        _ version: AuthorizedKeysSwapArtifact.Version, entry: LStatInfo?, in directoryFD: Int32, name: String
    ) throws -> Bool {
        guard entry == version.info else { return false }
        let snapshot = try captureSnapshot(inDirectoryFD: directoryFD, fileName: name, label: name)
        guard snapshot.info == version.info, version.data.matches(data: snapshot.data) else { return false }
        return try version.access == Self.authorizedKeysAccessVersion(snapshot)
    }

    func recoverAuthorizedKeysSwap(
        _ artifact: AuthorizedKeysSwapArtifact,
        parentFD: Int32,
        stageFD: Int32,
        journal: AuthorizedKeysSwapJournal
    ) throws -> Bool {
        if let confirmed = artifact.confirmedCleanup {
            try finishAuthorizedKeysSwap(artifact, cleaning: confirmed, parentFD: parentFD, stageFD: stageFD, journal: journal)
            return true
        }
        let label = "~/.ssh/authorized_keys"
        let name = authorizedKeysURL.lastPathComponent
        let publication = artifact.publication
        let active = try authorizedKeysSwapEntry(in: parentFD, name: name)
        let staged = try authorizedKeysSwapEntry(in: stageFD, name: "item")
        var versionToClean = publication
        var verification: Result<Bool, Error> = .success(true)
        if try matchesAuthorizedKeysSwapVersion(publication, entry: active, in: parentFD, name: name) {
            guard let staged, try !matchesAuthorizedKeysSwapVersion(publication, entry: staged, in: stageFD, name: "item") else {
                throw ConfigError.swapRecoveryUnconfirmed("在 ~/.ssh/\(artifact.directoryName)/item 找不到此前的授权文件。")
            }
            if let expected = artifact.expectedDisplaced,
               try matchesAuthorizedKeysSwapVersion(expected, entry: staged, in: stageFD, name: "item") {
                // 撤销已换下预期文件。重试只清理旧文件，避免重新启用托管授权。
                versionToClean = expected
            } else {
                // 外部项可能是符号链接。只按目录项身份将它换回，不读取链接目标。
                guard Darwin.renameatx_np(stageFD, "item", parentFD, name, UInt32(RENAME_SWAP)) == 0 else {
                    let err = errno
                    if err == ENOENT {
                        let current = try authorizedKeysSwapEntry(in: parentFD, name: name)
                        if try !matchesAuthorizedKeysSwapVersion(publication, entry: current, in: parentFD, name: name) {
                            return false
                        }
                    }
                    throw ConfigError.swapRecoveryUnconfirmed("换回隔离的授权文件失败：\(Self.posixErrorMessage(err))")
                }
                verification = Result {
                    try verifyRestoredAuthorizedKeys(
                        publication, restored: staged, parentFD: parentFD, stageFD: stageFD, name: name
                    )
                }
            }
        } else if staged != nil, try !matchesAuthorizedKeysSwapVersion(publication, entry: staged, in: stageFD, name: "item") {
            return false
        }
        // 核验读失败时也同步两个目录，保留已换回的外部项和账本供重试。
        let stageSync = Result { try syncCommittedDirectory(stageFD, label: artifact.directoryName) }
        try syncCommittedDirectory(parentFD, label: label)
        try stageSync.get()
        guard try verification.get() else { return false }
        try finishAuthorizedKeysSwap(artifact, cleaning: versionToClean, parentFD: parentFD, stageFD: stageFD, journal: journal)
        return true
    }

    func recoverAuthorizedKeysSwapsForRemoval(
        _ artifacts: [AuthorizedKeysSwapArtifact], journal: AuthorizedKeysSwapJournal
    ) throws -> (canRevoke: Bool, errors: [ConfigError]) {
        var errors: [ConfigError] = []
        for artifact in artifacts.reversed() {
            var cleanupConfirmed = artifact.confirmedCleanup != nil
            var journalFailed = false
            do {
                let recovered = try recoverAuthorizedKeysSwap(artifact) { identity, update in
                    do {
                        try journal(identity, update)
                        cleanupConfirmed = update?.confirmedCleanup != nil
                    } catch {
                        journalFailed = true
                        throw error
                    }
                }
                guard recovered else {
                    errors.append(.swapRecoveryUnconfirmed(
                        "无法解决 ~/.ssh/authorized_keys 的交换冲突，请核对隔离目录 ~/.ssh/\(artifact.directoryName) 与当前授权文件。"
                    ))
                    return (false, errors)
                }
            } catch let crash as SimulatedHardCrashError {
                throw crash
            } catch where journalFailed {
                throw error
            } catch let error as ConfigError {
                errors.append(error)
                // 只有账本已确认无需换回旧文件时，纯清理冲突才不阻断精确撤销。
                if cleanupConfirmed {
                    switch error {
                    case .swapRecoveryUnconfirmed, .committedDirectorySyncFailed: continue
                    default: break
                    }
                }
                return (false, errors)
            } catch {
                errors.append(.fileOperationFailed(error.localizedDescription))
                return (false, errors)
            }
        }
        return (true, errors)
    }

    private func recoverAuthorizedKeysSwap(_ artifact: AuthorizedKeysSwapArtifact, journal: AuthorizedKeysSwapJournal) throws -> Bool {
        let prefix = ".mimi-cas-"
        let name = artifact.directoryName
        let label = "~/.ssh/authorized_keys"
        guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else {
            throw ConfigError.swapRecoveryUnconfirmed("授权交换账本中的隔离目录名无效，请手工核对。")
        }
        if case .missing = try probePath(sshDirectory, label: "~/.ssh") {
            try syncAuthorizedKeysDirectory()
            try journal(artifact.directoryIdentity, nil)
            return true
        }
        let parentFD = try openVerifiedParentDirectoryFD(for: authorizedKeysURL, label: label)
        defer { Darwin.close(parentFD) }
        let stageFD = Darwin.openat(parentFD, name, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        if stageFD < 0, errno == ENOENT {
            if let confirmed = artifact.confirmedCleanup {
                try finishAuthorizedKeysSwap(artifact, cleaning: confirmed, parentFD: parentFD, stageFD: nil, journal: journal)
                return true
            }
            let activeName = authorizedKeysURL.lastPathComponent
            let active = try authorizedKeysSwapEntry(in: parentFD, name: activeName)
            guard try !matchesAuthorizedKeysSwapVersion(artifact.publication, entry: active, in: parentFD, name: activeName) else {
                throw ConfigError.swapRecoveryUnconfirmed("缺少授权交换隔离目录 ~/.ssh/\(name)，无法恢复此前的授权文件。")
            }
            try syncCommittedDirectory(parentFD, label: label)
            try journal(artifact.directoryIdentity, nil)
            return true
        }
        guard stageFD >= 0 else {
            throw ConfigError.swapRecoveryUnconfirmed("无法打开授权交换隔离目录 ~/.ssh/\(name)，请手工核对。")
        }
        defer { Darwin.close(stageFD) }
        var st = stat()
        guard Darwin.fstat(stageFD, &st) == 0, st.st_uid == Darwin.geteuid(),
              (st.st_mode & 0o7777) == 0o700, artifact.directoryIdentity.matches(st) else {
            throw ConfigError.swapRecoveryUnconfirmed("授权交换隔离目录 ~/.ssh/\(name) 与账本不符，请手工核对。")
        }
        return try recoverAuthorizedKeysSwap(artifact, parentFD: parentFD, stageFD: stageFD, journal: journal)
    }

    func syncAuthorizedKeysDirectory() throws {
        let label = "~/.ssh/authorized_keys"
        do {
            if try validateDirectoryIfPresent(sshDirectory, label: "~/.ssh") != nil {
                let fd = try openVerifiedParentDirectoryFD(for: authorizedKeysURL, label: label)
                defer { Darwin.close(fd) }
                try syncDescriptor(fd, target: .directory, label: label)
            }
            // 若 .ssh 整体已缺失，仍需确认它在主目录中的目录项已持久化。
            let resolvedSSHPath = homeDirectory.resolvingSymlinksInPath().appendingPathComponent(".ssh")
            let homeFD = try openVerifiedParentDirectoryFD(for: resolvedSSHPath, label: "~/.ssh")
            defer { Darwin.close(homeFD) }
            try syncDescriptor(homeFD, target: .directory, label: "~/.ssh")
        } catch ConfigError.fileOperationFailed(let detail) {
            throw ConfigError.committedDirectorySyncFailed(detail)
        } catch {
            throw ConfigError.committedDirectorySyncFailed(error.localizedDescription)
        }
    }

    func finishAuthorizedKeysSwap(
        _ artifact: AuthorizedKeysSwapArtifact, cleaning version: AuthorizedKeysSwapArtifact.Version,
        parentFD: Int32, stageFD: Int32?, journal: AuthorizedKeysSwapJournal
    ) throws {
        let name = artifact.directoryName
        let label = "~/.ssh/authorized_keys"
        let identity = artifact.directoryIdentity
        var confirmed = artifact
        confirmed.confirmedCleanup = version
        if artifact.confirmedCleanup == nil {
            // 先提交已确认的旧版本，再进入隔离目录清理阶段。提交失败时不能继续撤销。
            do {
                try journal(identity, confirmed)
            } catch ConfigError.committedDirectorySyncFailed(let detail) {
                throw ConfigError.committedDirectorySyncFailed(detail)
            } catch {
                throw ConfigError.swapRecoveryUnconfirmed("无法登记已确认的授权交换 ~/.ssh/\(name)：\(error.localizedDescription)")
            }
            if simulateHardCrashPoint == .afterAuthorizedKeysSwapCleanupConfirmed {
                throw SimulatedHardCrashError(point: .afterAuthorizedKeysSwapCleanupConfirmed)
            }
        }
        do {
            if let stageFD {
                try verifyAuthorizedKeysSwapDirectory(name, identity: identity, parentFD: parentFD)
                if let entry = try authorizedKeysSwapEntry(in: stageFD, name: "item") {
                    guard try matchesAuthorizedKeysSwapVersion(version, entry: entry, in: stageFD, name: "item") else {
                        throw ConfigError.swapRecoveryUnconfirmed("授权交换隔离项 ~/.ssh/\(name)/item 与已确认版本不符。")
                    }
                    let unlinkError = simulateUnlinkFailure?(label) == true ? EIO :
                        (Darwin.unlinkat(stageFD, "item", 0) == 0 ? 0 : errno)
                    guard unlinkError == 0 else {
                        throw ConfigError.swapRecoveryUnconfirmed("删除授权交换隔离项失败：\(Self.posixErrorMessage(unlinkError))")
                    }
                }
                try syncCommittedDirectory(stageFD, label: name)
                try verifyAuthorizedKeysSwapDirectory(name, identity: identity, parentFD: parentFD)
                guard Darwin.unlinkat(parentFD, name, AT_REMOVEDIR) == 0 else {
                    throw ConfigError.swapRecoveryUnconfirmed("删除授权交换隔离目录失败：\(Self.posixErrorMessage())")
                }
            } else if try authorizedKeysSwapEntry(in: parentFD, name: name) != nil {
                throw ConfigError.swapRecoveryUnconfirmed("授权交换隔离目录 ~/.ssh/\(name) 已被替换。")
            }
            try syncCommittedDirectory(parentFD, label: label)
        } catch ConfigError.committedDirectorySyncFailed(let detail) {
            throw ConfigError.committedDirectorySyncFailed(detail)
        } catch {
            throw ConfigError.swapRecoveryUnconfirmed("无法完成授权交换清理 ~/.ssh/\(name)：\(error.localizedDescription)")
        }
        do {
            try journal(identity, nil)
        } catch ConfigError.committedDirectorySyncFailed(let detail) {
            // 清账的改名已可见但同步失败。尽力写回确认记录，让下次可从已删目录处续做。
            try? journal(identity, confirmed)
            throw ConfigError.committedDirectorySyncFailed(detail)
        } catch {
            throw ConfigError.swapRecoveryUnconfirmed("无法清除授权交换记录 ~/.ssh/\(name)：\(error.localizedDescription)")
        }
    }

    private func verifyAuthorizedKeysSwapDirectory(_ name: String, identity: FileIdentity, parentFD: Int32) throws {
        var st = stat()
        guard Darwin.fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == Darwin.geteuid(),
              (st.st_mode & 0o7777) == 0o700, identity.matches(st) else {
            throw ConfigError.swapRecoveryUnconfirmed("授权交换隔离目录 ~/.ssh/\(name) 与账本不符。")
        }
    }

    private func verifyRestoredAuthorizedKeys(
        _ publication: AuthorizedKeysSwapArtifact.Version, restored: LStatInfo, parentFD: Int32, stageFD: Int32, name: String
    ) throws -> Bool {
        guard let moved = try authorizedKeysSwapEntry(in: stageFD, name: "item") else {
            throw ConfigError.swapRecoveryUnconfirmed("找不到刚换下的授权目录项，已保留交换账本。")
        }
        if moved == publication.info {
            if simulateRecoveredPublicationReadFailure?() == true {
                throw ConfigError.fileOperationFailed("读取隔离的授权发布版本失败（\(Self.posixErrorMessage(EIO))）。")
            }
            let snapshot = try captureSnapshot(inDirectoryFD: stageFD, fileName: "item", label: "item")
            guard snapshot.info == moved else {
                throw ConfigError.swapRecoveryUnconfirmed("读取隔离的授权目录项时发现目录项已变化，已保留交换账本。")
            }
            if publication.data.matches(data: snapshot.data),
               try publication.access == Self.authorizedKeysAccessVersion(snapshot) {
                return try authorizedKeysSwapEntry(in: parentFD, name: name) == restored
            }
        }
        // 只有明确核验不符且两侧仍是刚交换的目录项，才把实际换下的并发版本还回原位。
        guard try authorizedKeysSwapEntry(in: stageFD, name: "item") == moved,
              try authorizedKeysSwapEntry(in: parentFD, name: name) == restored else {
            throw ConfigError.swapRecoveryUnconfirmed("授权恢复时目录项已变化，已保留交换账本。")
        }
        guard Darwin.renameatx_np(stageFD, "item", parentFD, name, UInt32(RENAME_SWAP)) == 0 else {
            throw ConfigError.swapRecoveryUnconfirmed("还回并发授权版本失败（\(Self.posixErrorMessage())）。")
        }
        guard try authorizedKeysSwapEntry(in: parentFD, name: name) == moved,
              try authorizedKeysSwapEntry(in: stageFD, name: "item") == restored else {
            throw ConfigError.swapRecoveryUnconfirmed("无法确认并发授权版本已还回原位，已保留交换账本。")
        }
        return false
    }

    func authorizedKeysParentIdentityForRemoval() throws -> FileIdentity? {
        guard let info = try validateDirectoryIfPresent(sshDirectory, label: "~/.ssh") else { return nil }
        try ensureNotGroupOrWorldWritable(
            info,
            label: "~/.ssh",
            reason: "请先手工核对目录内容并在终端执行 chmod 700 ~/.ssh 后再试。"
        )
        return FileIdentity(dev: info.dev, ino: info.ino)
    }

    func captureActiveAuthorizedKeys(parentIdentity: FileIdentity?) throws -> FileSnapshot {
        let label = "~/.ssh/authorized_keys"
        let parentChanged = ConfigError.concurrentModification("~/.ssh 在撤销授权期间已被替换，已保留撤销记录。")
        guard try authorizedKeysParentIdentityForRemoval() == parentIdentity else { throw parentChanged }
        guard let parentIdentity else { return .missing }
        let parentFD = try openVerifiedParentDirectoryFD(for: authorizedKeysURL, label: label)
        defer { Darwin.close(parentFD) }
        var parent = stat()
        guard Darwin.fstat(parentFD, &parent) == 0, parentIdentity.matches(parent) else {
            throw parentChanged
        }
        let name = authorizedKeysURL.lastPathComponent
        let snapshot = try captureSnapshot(inDirectoryFD: parentFD, fileName: name, label: label)
        guard try authorizedKeysSwapEntry(in: parentFD, name: name) == snapshot.info else {
            throw ConfigError.concurrentModification("\(label) 在读取期间已被修改，已保留撤销记录。")
        }
        guard try authorizedKeysParentIdentityForRemoval() == parentIdentity else { throw parentChanged }
        if let info = snapshot.info {
            try ensureNotGroupOrWorldWritable(
                info,
                label: "~/.ssh/authorized_keys",
                reason: "请先手工核对授权条目并在终端执行 chmod 600 ~/.ssh/authorized_keys 后再试。"
            )
        }
        return snapshot
    }

    func removeTrackedAuthorizedEntry(
        entry: String?,
        expectedKeyBody: String?,
        addedLeadingNewline: Bool,
        originalTailFingerprint: FileVersionFingerprint?,
        trackedBodies: [String],
        parentIdentity: FileIdentity?,
        journalAuthorizedKeysSwap: @escaping AuthorizedKeysSwapJournal
    ) throws -> [String] {
        let label = "~/.ssh/authorized_keys"
        let snapshot = try captureActiveAuthorizedKeys(parentIdentity: parentIdentity)
        let content = try decodeUTF8(snapshot.data, label: label)

        func removingTrackedEntry(from text: String) -> (text: String, removed: Bool) {
            guard let entry, let keyBody = expectedKeyBody ?? Self.parseAuthorizedKeyLine(entry)?.keyBody else {
                return (text, false)
            }
            return Self.removeExactAuthorizedKeyEntry(
                entry,
                expectedKeyBody: keyBody,
                addedLeadingNewline: addedLeadingNewline,
                originalTailFingerprint: originalTailFingerprint,
                from: text
            )
        }

        let removal = removingTrackedEntry(from: content)
        if removal.removed {
            let targetMode = Self.preservedSafeFileMode(existing: snapshot.mode, defaultMode: 0o600)
            _ = try writeFileAtomically(
                Data(removal.text.utf8),
                to: authorizedKeysURL,
                mode: targetMode,
                expectedSnapshot: snapshot,
                label: label,
                revokingAuthorization: true,
                journalAuthorizedKeysSwap: journalAuthorizedKeysSwap
            )
        }

        // 重试可能看到上次已改名但尚未同步的结果，文件无需改写时也要等待目录持久化。
        try syncAuthorizedKeysDirectory()

        // 交换可能在已换走的 .ssh 上成功，必须从当前路径确认撤销才可清账。
        let active = try captureActiveAuthorizedKeys(parentIdentity: parentIdentity)
        let activeContent = try decodeUTF8(active.data, label: label)
        guard !removingTrackedEntry(from: activeContent).removed else {
            throw ConfigError.concurrentModification("\(label) 仍含托管授权行，已保留撤销记录。")
        }
        return Self.findResidualAuthorizedKeyBodies(trackedBodies, in: activeContent)
    }
}
