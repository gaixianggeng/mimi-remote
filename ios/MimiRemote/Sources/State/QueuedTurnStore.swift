import Foundation

struct QueuedTurnProfileSnapshot: Codable, Equatable {
    static let schemaVersion = 1

    var version = Self.schemaVersion
    let profileID: String
    var queuesBySessionID: [SessionID: [QueuedTurnEntry]]
    var pendingPermissionTurnBoundariesBySessionID: [SessionID: [PendingPermissionTurnBoundary]]
    /// 明确拒绝的权限消息已离开队列，但重试时仍必须恢复 fresh-turn 约束。
    var permissionTurnRetryRequirementsByClientMessageID: [ClientMessageID: PendingPermissionTurnBoundary]

    init(
        version: Int = Self.schemaVersion,
        profileID: String,
        queuesBySessionID: [SessionID: [QueuedTurnEntry]],
        pendingPermissionTurnBoundariesBySessionID: [SessionID: [PendingPermissionTurnBoundary]] = [:],
        permissionTurnRetryRequirementsByClientMessageID: [ClientMessageID: PendingPermissionTurnBoundary] = [:]
    ) {
        self.version = version
        self.profileID = profileID
        self.queuesBySessionID = queuesBySessionID
        self.pendingPermissionTurnBoundariesBySessionID = pendingPermissionTurnBoundariesBySessionID
        self.permissionTurnRetryRequirementsByClientMessageID = permissionTurnRetryRequirementsByClientMessageID
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case profileID
        case queuesBySessionID
        case pendingPermissionTurnBoundariesBySessionID
        case permissionTurnRetryRequirementsByClientMessageID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        profileID = try container.decode(String.self, forKey: .profileID)
        queuesBySessionID = try container.decode(
            [SessionID: [QueuedTurnEntry]].self,
            forKey: .queuesBySessionID
        )
        // 已发布的 v1 文件没有这些字段。早期 MIM-189 开发版还把每个 Session 编码成单条边界。
        if !container.contains(.pendingPermissionTurnBoundariesBySessionID) {
            pendingPermissionTurnBoundariesBySessionID = [:]
        } else if let boundaries = try? container.decode(
            [SessionID: [PendingPermissionTurnBoundary]].self,
            forKey: .pendingPermissionTurnBoundariesBySessionID
        ) {
            pendingPermissionTurnBoundariesBySessionID = boundaries
        } else {
            // Only the known legacy shape is safe to upgrade. Invalid metadata
            // must not be interpreted as permission to drop all boundaries.
            let legacy = try container.decode(
                [SessionID: PendingPermissionTurnBoundary].self,
                forKey: .pendingPermissionTurnBoundariesBySessionID
            )
            pendingPermissionTurnBoundariesBySessionID = legacy.mapValues { [$0] }
        }
        permissionTurnRetryRequirementsByClientMessageID = try container.decodeIfPresent(
            [ClientMessageID: PendingPermissionTurnBoundary].self,
            forKey: .permissionTurnRetryRequirementsByClientMessageID
        ) ?? [:]
    }

    // Client IDs are used for cross-session lookups and permission reordering.
    // Reject ambiguous routing before changing dispatch state or saving a repair.
    func validateRouting() throws {
        guard version == Self.schemaVersion else { throw QueuedTurnStoreError.unsupportedVersion(version) }
        var queued = Set<ClientMessageID>()
        for (id, entries) in queuesBySessionID {
            for entry in entries {
                guard !id.isEmpty, entry.sessionID == id, !entry.clientMessageID.isEmpty,
                      queued.insert(entry.clientMessageID).inserted else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        var pending = Set<ClientMessageID>()
        for (id, boundaries) in pendingPermissionTurnBoundariesBySessionID {
            for boundary in boundaries {
                guard !id.isEmpty, boundary.sessionID == id, !boundary.clientMessageID.isEmpty,
                      pending.insert(boundary.clientMessageID).inserted else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        for (id, boundary) in permissionTurnRetryRequirementsByClientMessageID {
            guard !id.isEmpty, id == boundary.clientMessageID else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(profileID, forKey: .profileID)
        try container.encode(queuesBySessionID, forKey: .queuesBySessionID)
        try container.encode(
            pendingPermissionTurnBoundariesBySessionID,
            forKey: .pendingPermissionTurnBoundariesBySessionID
        )
        try container.encode(
            permissionTurnRetryRequirementsByClientMessageID,
            forKey: .permissionTurnRetryRequirementsByClientMessageID
        )
    }
}

struct QueuedTurnRestoreFailure {
    let error: Error
    private let affectedSessionIDs: Set<SessionID>?

    init(error: Error, repair: QueuedTurnProfileSnapshot?) {
        self.error = error
        // A failed recovery write follows a validated read. Retain only the
        // affected IDs so unrelated idle conversations can still resume.
        affectedSessionIDs = repair.map { snapshot in
            var ids = Set(snapshot.queuesBySessionID.compactMap { $1.isEmpty ? nil : $0 })
            ids.formUnion(snapshot.pendingPermissionTurnBoundariesBySessionID.compactMap { $1.isEmpty ? nil : $0 })
            ids.formUnion(snapshot.permissionTurnRetryRequirementsByClientMessageID.values.map(\.sessionID))
            return ids
        }
    }

    func blocksResume(_ id: SessionID) -> Bool {
        if let affectedSessionIDs { return affectedSessionIDs.contains(id) }
        // An invalid or incompatible file stays read-only. It cannot supply
        // a deliverable queue and must not permanently lock every conversation.
        if error is DecodingError || error is QueuedTurnStoreError { return false }
        if (error as? CocoaError)?.code == .fileReadCorruptFile { return false }
        // A temporarily inaccessible file may still contain a valid queue.
        return true
    }
}

enum QueuedTurnStoreError: LocalizedError {
    case invalidProfile
    case unsupportedVersion(Int)
    case storageTooLarge(maximumBytes: Int)

    var errorDescription: String? {
        switch self {
        case .invalidProfile:
            return L10n.text("ui.the_local_queue_does_not_belong_to_the")
        case .unsupportedVersion(let version):
            return L10n.format("ui.the_local_queue_version_is_not_supported_v", version)
        case .storageTooLarge(let maximumBytes):
            return L10n.format("ui.the_local_queue_exceeds_value_mb_please_delete", maximumBytes / 1_024 / 1_024)
        }
    }
}

protocol QueuedTurnPersisting {
    func load(profileID: String) throws -> QueuedTurnProfileSnapshot
    func save(_ snapshot: QueuedTurnProfileSnapshot) throws
    func remove(profileID: String) throws
}

struct FileQueuedTurnStore: QueuedTurnPersisting {
    static let maximumEncodedByteCount = 64 * 1_024 * 1_024

    let directoryURL: URL
    let fileManager: FileManager
    let maximumEncodedByteCount: Int

    init(
        directoryURL: URL? = nil,
        fileManager: FileManager = .default,
        maximumEncodedByteCount: Int = Self.maximumEncodedByteCount
    ) {
        self.fileManager = fileManager
        self.maximumEncodedByteCount = maximumEncodedByteCount
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fileManager.temporaryDirectory
            self.directoryURL = applicationSupport
                .appendingPathComponent("MimiRemote", isDirectory: true)
                .appendingPathComponent("QueuedTurns", isDirectory: true)
                .appendingPathComponent("v1", isDirectory: true)
        }
    }

    func load(profileID: String) throws -> QueuedTurnProfileSnapshot {
        let url = fileURL(profileID: profileID)
        let data: Data
        do {
            let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            if let bytes, bytes > maximumEncodedByteCount {
                throw QueuedTurnStoreError.storageTooLarge(maximumBytes: maximumEncodedByteCount)
            }
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch CocoaError.fileReadNoSuchFile {
            return QueuedTurnProfileSnapshot(profileID: profileID, queuesBySessionID: [:])
        }
        // Recheck the actual bytes in case the file was replaced after stat.
        guard data.count <= maximumEncodedByteCount else {
            throw QueuedTurnStoreError.storageTooLarge(maximumBytes: maximumEncodedByteCount)
        }
        let snapshot = try JSONDecoder().decode(QueuedTurnProfileSnapshot.self, from: data)
        guard snapshot.version == QueuedTurnProfileSnapshot.schemaVersion else {
            throw QueuedTurnStoreError.unsupportedVersion(snapshot.version)
        }
        guard snapshot.profileID == profileID else {
            throw QueuedTurnStoreError.invalidProfile
        }
        return snapshot
    }

    func save(_ snapshot: QueuedTurnProfileSnapshot) throws {
        let data = try QueuedTurnJSON.encode(snapshot, limit: maximumEncodedByteCount)
        guard data.count <= maximumEncodedByteCount else {
            throw QueuedTurnStoreError.storageTooLarge(maximumBytes: maximumEncodedByteCount)
        }
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        var directoryValues = URLResourceValues()
        directoryValues.isExcludedFromBackup = true
        var mutableDirectoryURL = directoryURL
        try? mutableDirectoryURL.setResourceValues(directoryValues)

        let url = fileURL(profileID: snapshot.profileID)
        try data.write(to: url, options: [.atomic])
        var fileValues = URLResourceValues()
        fileValues.isExcludedFromBackup = true
        var mutableFileURL = url
        try? mutableFileURL.setResourceValues(fileValues)
#if os(iOS)
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
#endif
    }

    func remove(profileID: String) throws {
        let url = fileURL(profileID: profileID)
        guard fileManager.fileExists(atPath: url.path) else {
            return
        }
        try fileManager.removeItem(at: url)
    }

    func fileURL(profileID: String) -> URL {
        directoryURL.appendingPathComponent(Self.stableDigest(profileID) + ".json", isDirectory: false)
    }

    static func stableDigest(_ value: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16)
    }
}

// The persisted format stays v1 JSON. Encode all fields with Codable, leaving
// short references only for large image URLs that cannot require JSON escapes.
// No encoded images survive this save, and there is still one atomic write.
private enum QueuedTurnJSON {
    private static let minimumImageBytes = 256 * 1_024
    private static let imageAlphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/:;,-._="
    private static let imagePrefix = "__mimi_queue_image_"
    private static let quotedPrefix = Data(("\"" + imagePrefix).utf8)

    static func encode(_ snapshot: QueuedTurnProfileSnapshot, limit: Int) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var reduced = snapshot
        var images: [String: String] = [:]
        var extraBytes = 0
        for (session, entries) in snapshot.queuesBySessionID {
            var queue = entries
            let originalCount = images.count
            for (index, entry) in entries.enumerated() {
                for (position, input) in entry.payload.input.enumerated() {
                    guard case .image(let url, let detail) = input else { continue }
                    let size = url.utf8.count
                    guard size >= minimumImageBytes, url.hasPrefix("data:image/") else { continue }
                    guard size <= limit - extraBytes else {
                        throw QueuedTurnStoreError.storageTooLarge(maximumBytes: limit)
                    }
                    // strspn stops at the first disallowed byte, including embedded NUL.
                    // Quotes, backslashes, controls and non-ASCII use the regular encoder.
                    guard url.withCString({ strspn($0, imageAlphabet) == size }) else { continue }
                    let reference = imagePrefix + String(images.count)
                    images[reference] = url
                    extraBytes += size - reference.utf8.count
                    queue[index].payload.input[position] = .image(url: reference, detail: detail)
                }
            }
            if images.count != originalCount { reduced.queuesBySessionID[session] = queue }
        }
        let data = try encoder.encode(reduced)
        guard data.count <= limit - extraBytes else {
            throw QueuedTurnStoreError.storageTooLarge(maximumBytes: limit)
        }
        guard !images.isEmpty else { return data }

        // Codable dictionaries have no fixed order. Expand only complete quoted
        // references, exactly once each. A collision with any user field or a
        // changed wire representation falls back to encoding the original value.
        var output = Data(capacity: data.count + extraBytes)
        var start = data.startIndex
        while let match = data.range(of: quotedPrefix, in: start..<data.endIndex) {
            guard let end = data[match.upperBound...].prefix(16).firstIndex(of: 0x22) else {
                return try encoder.encode(snapshot)
            }
            let reference = String(decoding: data[(match.lowerBound + 1)..<end], as: UTF8.self)
            guard let url = images.removeValue(forKey: reference) else { return try encoder.encode(snapshot) }
            output.append(data[start...match.lowerBound])
            if url.utf8.withContiguousStorageIfAvailable({ output.append($0) }) == nil {
                output.append(Data(url.utf8))
            }
            start = end
        }
        output.append(data[start...])
        guard images.isEmpty, output.count == data.count + extraBytes else { return try encoder.encode(snapshot) }
        return output
    }
}
