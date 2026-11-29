import Darwin
import Foundation

extension CodexLocalSSHConfigurator {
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
        clearConfirmedRevocation: (() throws -> Void)? = nil
    ) throws -> Bool {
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
        if staged != nil {
            let current = try authorizedKeysSwapEntry(in: stageFD, name: "item")
            guard try matchesAuthorizedKeysSwapVersion(versionToClean, entry: current, in: stageFD, name: "item") else { return false }
            // 保留旧文件直到撤销已持久化清账，否则重启将无法区分已清理和外部隔离版本丢失。
            if versionToClean != publication {
                guard let clearConfirmedRevocation else { return false }
                try clearConfirmedRevocation()
            }
            guard Darwin.unlinkat(stageFD, "item", 0) == 0 else { return false }
            try syncCommittedDirectory(stageFD, label: artifact.directoryName)
        }
        return true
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

    struct AuthorizedKeysRemovalOutcome {
        let removedAny: Bool
        let residualBodies: [String]
    }

    func removeTrackedAuthorizedEntry(
        entry: String?,
        expectedKeyBody: String?,
        addedLeadingNewline: Bool,
        trackedBodies: [String],
        journalAuthorizedKeysSwap: @escaping (AuthorizedKeysSwapArtifact?) throws -> Void
    ) throws -> AuthorizedKeysRemovalOutcome {
        let snapshot = try captureSnapshot(of: authorizedKeysURL, label: "~/.ssh/authorized_keys")
        guard snapshot.exists else {
            try syncAuthorizedKeysDirectory()
            return AuthorizedKeysRemovalOutcome(removedAny: false, residualBodies: [])
        }
        if let info = snapshot.info {
            try ensureNotGroupOrWorldWritable(
                info,
                label: "~/.ssh/authorized_keys",
                reason: "请先手工核对授权条目并在终端执行 chmod 600 ~/.ssh/authorized_keys 后再试。"
            )
        }
        let content = try decodeUTF8(snapshot.data, label: "~/.ssh/authorized_keys")
        var working = content
        var removedAny = false

        if let entry, let keyBody = expectedKeyBody ?? Self.parseAuthorizedKeyLine(entry)?.keyBody {
            let result = Self.removeExactAuthorizedKeyEntry(
                entry,
                expectedKeyBody: keyBody,
                addedLeadingNewline: addedLeadingNewline,
                from: working
            )
            if result.removed {
                working = result.text
                removedAny = true
            }
        }

        if removedAny {
            let targetMode = Self.preservedSafeFileMode(existing: snapshot.mode, defaultMode: 0o600)
            _ = try writeFileAtomically(
                Data(working.utf8),
                to: authorizedKeysURL,
                mode: targetMode,
                expectedSnapshot: snapshot,
                label: "~/.ssh/authorized_keys",
                revokingAuthorization: true,
                journalAuthorizedKeysSwap: journalAuthorizedKeysSwap
            )
        }

        // 重试可能看到上次已改名但尚未同步的结果，文件无需改写时也要等待目录持久化。
        try syncAuthorizedKeysDirectory()

        // 共用按公钥残留检查：即便精确 Mimi 标记行已删，只要同公钥还有其他授权行就必须保留记录并报告冲突！
        let residuals = Self.findResidualAuthorizedKeyBodies(trackedBodies, in: working)
        return AuthorizedKeysRemovalOutcome(removedAny: removedAny, residualBodies: residuals)
    }
}
