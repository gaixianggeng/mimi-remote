import Foundation

enum ConversationFileChangeKind: String, Codable, Hashable {
    case add
    case update
    case delete
    case move

    var badgeText: String {
        switch self {
        case .add: "A"
        case .update: "M"
        case .delete: "D"
        case .move: "R"
        }
    }

    static func parse(from value: CodexAppServerJSONValue?) -> (kind: Self, movePath: String?) {
        guard let value else { return (.update, nil) }
        if let raw = value.stringValue {
            return (fromToken(raw), nil)
        }
        if let object = value.objectValue {
            let movePath = (object["move_path"]?.stringValue ?? object["movePath"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let nonEmptyMovePath = movePath?.isEmpty == false ? movePath : nil
            if nonEmptyMovePath != nil {
                return (.move, nonEmptyMovePath)
            }
            let typeToken = object["type"]?.stringValue ?? object["kind"]?.stringValue ?? ""
            return (fromToken(typeToken), nil)
        }
        return (.update, nil)
    }

    private static func fromToken(_ raw: String) -> Self {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "add", "added", "create", "created", "new":
            .add
        case "delete", "deleted", "remove", "removed":
            .delete
        case "move", "moved", "rename", "renamed":
            .move
        default:
            .update
        }
    }
}

struct ConversationFileChangeEntry: Codable, Hashable, Identifiable {
    static let inlineDiffLimit = 24_000

    let path: String
    let movePath: String?
    let kind: ConversationFileChangeKind
    let addedLines: Int
    let removedLines: Int
    let diff: String?

    var id: String { path }

    enum CodingKeys: String, CodingKey {
        case path
        case movePath = "move_path"
        case kind
        case addedLines = "added_lines"
        case removedLines = "removed_lines"
        case diff
    }

    init(
        path: String,
        movePath: String? = nil,
        kind: ConversationFileChangeKind = .update,
        addedLines: Int = 0,
        removedLines: Int = 0,
        diff: String? = nil
    ) {
        self.path = path
        self.movePath = movePath
        self.kind = kind
        self.addedLines = max(0, addedLines)
        self.removedLines = max(0, removedLines)
        self.diff = diff
    }

    static func entries(from changes: [[String: CodexAppServerJSONValue]]) -> [Self] {
        changes.compactMap { change in
            let rawPath = ["path", "filePath", "relativePath", "filename"]
                .lazy
                .compactMap { change[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            guard let path = rawPath else { return nil }

            let parsedKind = ConversationFileChangeKind.parse(from: change["kind"])
            let rawDiff = change["diff"]?.stringValue
            let trimmedDiff = rawDiff?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nonEmptyDiff = trimmedDiff?.isEmpty == false ? rawDiff : nil
            let counts = nonEmptyDiff.map(countDiffLines(in:)) ?? (added: 0, removed: 0)
            let boundedDiff = nonEmptyDiff.map { bounded($0, limit: inlineDiffLimit) }
            return Self(
                path: path,
                movePath: parsedKind.movePath,
                kind: parsedKind.kind,
                addedLines: counts.added,
                removedLines: counts.removed,
                diff: boundedDiff
            )
        }
    }

    static func countDiffLines(in diff: String) -> (added: Int, removed: Int) {
        var added = 0
        var removed = 0
        var inHunk = false
        for line in diff.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.hasPrefix("@@") {
                inHunk = true
                continue
            }
            if line.hasPrefix("diff --git ") {
                inHunk = false
                continue
            }
            if !inHunk && (line.hasPrefix("+++ ") || line.hasPrefix("--- ") || line.hasPrefix("index ")) {
                continue
            }
            if line.hasPrefix("+") {
                added += 1
            } else if line.hasPrefix("-") {
                removed += 1
            }
        }
        return (added, removed)
    }

    private static func bounded(_ text: String, limit: Int) -> String {
        let prefix = text.prefix(limit)
        guard prefix.endIndex != text.endIndex else { return text }
        return String(prefix) + "\n... diff truncated"
    }
}

struct TurnFileChangeItem: Identifiable, Hashable {
    let id: String
    let path: String
    let previewPath: String?
    let displayName: String
    let displayDirectory: String?
    let kind: ConversationFileChangeKind
    let addedLines: Int
    let removedLines: Int
    let diff: String?
    let historyOutputID: String?
    let sourceMessageIDs: [UUID]

    var isPreviewable: Bool {
        ConversationFileReferenceDetector.isPreviewablePath(previewPath ?? path)
    }
}

struct TurnFileChangesSummary: Equatable {
    let changes: ConversationFileChanges
    let modifiedFiles: [TurnFileChangeItem]
    let referencedFiles: [ConversationFileReference]

    var totalAddedLines: Int {
        modifiedFiles.reduce(0) { $0 + $1.addedLines }
    }

    var totalRemovedLines: Int {
        modifiedFiles.reduce(0) { $0 + $1.removedLines }
    }

    var hasLineStats: Bool {
        totalAddedLines > 0 || totalRemovedLines > 0
    }

    var isEmpty: Bool {
        modifiedFiles.isEmpty && referencedFiles.isEmpty
    }

    static func build(
        for changes: ConversationFileChanges,
        messagesByID: [UUID: ConversationMessage],
        references: [ConversationFileReference] = [],
        workspacePath: String? = nil
    ) -> Self {
        struct Accumulator {
            let key: String
            var path: String
            var previewPath: String?
            var kind: ConversationFileChangeKind
            var addedLines: Int
            var removedLines: Int
            var diffs: [String]
            var historyOutputID: String?
            var sourceMessageIDs: [UUID]
        }

        var order: [String] = []
        var table: [String: Accumulator] = [:]

        func merge(
            path: String,
            kind: ConversationFileChangeKind,
            addedLines: Int,
            removedLines: Int,
            diff: String?,
            historyOutputID: String?,
            messageID: UUID
        ) {
            let key = normalizedComparisonKey(for: path, workspacePath: workspacePath)
            guard !key.isEmpty else { return }
            let absoluteCandidate = resolvedAbsolutePath(for: path, workspacePath: workspacePath)
            if var existing = table[key] {
                if !existing.path.hasPrefix("/"), path.hasPrefix("/") {
                    existing.path = path
                }
                if existing.previewPath == nil {
                    existing.previewPath = absoluteCandidate
                }
                if kind == .delete {
                    existing.kind = .delete
                } else if existing.kind == .delete && kind == .add {
                    existing.kind = .update
                } else if kind == .move {
                    existing.kind = .move
                }
                existing.addedLines += addedLines
                existing.removedLines += removedLines
                if let diff, !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   !existing.diffs.contains(diff) {
                    existing.diffs.append(diff)
                }
                if existing.historyOutputID == nil {
                    existing.historyOutputID = historyOutputID
                }
                if !existing.sourceMessageIDs.contains(messageID) {
                    existing.sourceMessageIDs.append(messageID)
                }
                table[key] = existing
            } else {
                order.append(key)
                let initialDiffs: [String] = if let diff, !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    [diff]
                } else {
                    []
                }
                table[key] = Accumulator(
                    key: key,
                    path: path,
                    previewPath: absoluteCandidate,
                    kind: kind,
                    addedLines: addedLines,
                    removedLines: removedLines,
                    diffs: initialDiffs,
                    historyOutputID: historyOutputID,
                    sourceMessageIDs: [messageID]
                )
            }
        }

        for messageID in changes.messageIDs {
            guard let message = messagesByID[messageID] else { continue }
            let payload = message.activityPayload
            let fallbackDiff = fallbackDiffText(for: message)
            if let entries = payload?.fileChanges, !entries.isEmpty {
                for entry in entries {
                    let targetPath = entry.movePath ?? entry.path
                    merge(
                        path: targetPath,
                        kind: entry.kind,
                        addedLines: entry.addedLines,
                        removedLines: entry.removedLines,
                        diff: entry.diff ?? (entries.count == 1 ? fallbackDiff : nil),
                        historyOutputID: payload?.historyOutputID,
                        messageID: messageID
                    )
                }
            } else if let paths = payload?.filePaths, !paths.isEmpty {
                for path in paths {
                    let diffForPath = paths.count == 1 ? fallbackDiff : nil
                    let counts = diffForPath.map(ConversationFileChangeEntry.countDiffLines(in:)) ?? (added: 0, removed: 0)
                    merge(
                        path: path,
                        kind: .update,
                        addedLines: counts.added,
                        removedLines: counts.removed,
                        diff: diffForPath,
                        historyOutputID: payload?.historyOutputID,
                        messageID: messageID
                    )
                }
            }
        }

        // 若正文引用给出了同名改动文件的绝对路径，补充 previewPath 并从「相关产物」中去重。
        var remainingReferences: [ConversationFileReference] = []
        var seenRefKeys = Set<String>()
        for reference in references {
            let key = normalizedComparisonKey(for: reference.path, workspacePath: workspacePath)
            if var existing = table[key] {
                if existing.previewPath == nil {
                    existing.previewPath = reference.path
                    table[key] = existing
                }
                continue
            }
            if seenRefKeys.insert(key).inserted {
                remainingReferences.append(reference)
            }
        }

        let items: [TurnFileChangeItem] = order.compactMap { key in
            guard let acc = table[key] else { return nil }
            let relative = relativeDisplayPath(for: acc.path, workspacePath: workspacePath)
            let url = URL(fileURLWithPath: relative)
            let name = url.lastPathComponent.isEmpty ? relative : url.lastPathComponent
            let dir = displayDirectory(for: relative)
            return TurnFileChangeItem(
                id: acc.key,
                path: relative,
                previewPath: acc.previewPath,
                displayName: name,
                displayDirectory: dir,
                kind: acc.kind,
                addedLines: acc.addedLines,
                removedLines: acc.removedLines,
                diff: acc.diffs.isEmpty ? nil : acc.diffs.joined(separator: "\n\n"),
                historyOutputID: acc.historyOutputID,
                sourceMessageIDs: acc.sourceMessageIDs
            )
        }

        return Self(changes: changes, modifiedFiles: items, referencedFiles: remainingReferences)
    }

    static func normalizedComparisonKey(for rawPath: String, workspacePath: String?) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let standardized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        let relative = relativeDisplayPath(for: trimmed.hasPrefix("/") ? standardized : trimmed, workspacePath: workspacePath)
        return relative.hasPrefix("./") ? String(relative.dropFirst(2)) : relative
    }

    static func relativeDisplayPath(for rawPath: String, workspacePath: String?) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawPath }
        if let workspacePath {
            let cleanedRoot = URL(fileURLWithPath: workspacePath.trimmingCharacters(in: .whitespacesAndNewlines))
                .standardizedFileURL.path
            let prefix = cleanedRoot.hasSuffix("/") ? cleanedRoot : cleanedRoot + "/"
            if trimmed.hasPrefix(prefix) {
                let tail = String(trimmed.dropFirst(prefix.count))
                if !tail.isEmpty { return tail }
            }
        }
        return trimmed.hasPrefix("./") ? String(trimmed.dropFirst(2)) : trimmed
    }

    static func displayDirectory(for relativePath: String) -> String? {
        guard let slashIndex = relativePath.lastIndex(of: "/") else { return nil }
        let dir = String(relativePath[...slashIndex])
        return dir == "/" || dir.isEmpty ? nil : dir
    }

    static func resolvedAbsolutePath(for path: String, workspacePath: String?) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            return trimmed
        }
        guard let workspacePath = workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              workspacePath.hasPrefix("/") else {
            return nil
        }
        return URL(fileURLWithPath: workspacePath).appendingPathComponent(trimmed).standardizedFileURL.path
    }

    private static func fallbackDiffText(for message: ConversationMessage) -> String? {
        // 脱水历史项的 outputPreview 是 changes 数组的截断 JSON 预览，不是可解析的统一 Diff，
        // 留空让详情页展示「打开完整输出」按钮按需拉取完整内容。
        if message.activityPayload?.historyOutputID != nil {
            return nil
        }
        let content = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = message.activityPayload?.summaryText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !content.isEmpty, content != summary {
            return content
        }
        let preview = message.activityPayload?.outputPreview?.trimmingCharacters(in: .whitespacesAndNewlines)
        return preview?.isEmpty == false ? preview : nil
    }
}

struct ParsedUnifiedDiffLine: Identifiable, Hashable {
    enum Kind: Hashable {
        case context
        case addition
        case deletion
        case meta
    }

    let id: Int
    let kind: Kind
    let lineNumber: Int?
    let sign: String
    let text: String
}

struct ParsedUnifiedDiffHunk: Identifiable, Hashable {
    let id: Int
    let header: String
    let lines: [ParsedUnifiedDiffLine]

    static func parse(_ raw: String) -> [Self] {
        let rawLines = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var hunks: [Self] = []
        var currentHeader: String?
        var inHunk = false
        var currentLines: [ParsedUnifiedDiffLine] = []
        var oldLine = 1
        var newLine = 1
        var lineIndex = 0

        func flush() {
            guard !currentLines.isEmpty else { return }
            hunks.append(Self(id: hunks.count, header: currentHeader ?? "@@", lines: currentLines))
            currentLines.removeAll(keepingCapacity: true)
        }

        for rawLine in rawLines {
            if rawLine.hasPrefix("@@") {
                flush()
                currentHeader = rawLine
                inHunk = true
                let starts = parseHunkStarts(from: rawLine)
                oldLine = starts.old
                newLine = starts.new
                continue
            }
            if rawLine.hasPrefix("diff --git ") {
                flush()
                currentHeader = nil
                inHunk = false
                continue
            }
            if !inHunk && (rawLine.hasPrefix("index ") || rawLine.hasPrefix("--- ") || rawLine.hasPrefix("+++ ")) {
                continue
            }
            if currentHeader == nil {
                currentHeader = ""
            }
            let line: ParsedUnifiedDiffLine
            if rawLine.hasPrefix("+") {
                line = ParsedUnifiedDiffLine(
                    id: lineIndex,
                    kind: .addition,
                    lineNumber: newLine,
                    sign: "+",
                    text: String(rawLine.dropFirst())
                )
                newLine += 1
            } else if rawLine.hasPrefix("-") {
                line = ParsedUnifiedDiffLine(
                    id: lineIndex,
                    kind: .deletion,
                    lineNumber: oldLine,
                    sign: "-",
                    text: String(rawLine.dropFirst())
                )
                oldLine += 1
            } else if rawLine.hasPrefix(" ") {
                line = ParsedUnifiedDiffLine(
                    id: lineIndex,
                    kind: .context,
                    lineNumber: newLine,
                    sign: " ",
                    text: String(rawLine.dropFirst())
                )
                oldLine += 1
                newLine += 1
            } else {
                line = ParsedUnifiedDiffLine(
                    id: lineIndex,
                    kind: .meta,
                    lineNumber: nil,
                    sign: " ",
                    text: rawLine
                )
            }
            currentLines.append(line)
            lineIndex += 1
        }
        flush()
        return hunks
    }

    private static func parseHunkStarts(from header: String) -> (old: Int, new: Int) {
        let pattern = #"@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)),
              let oldRange = Range(match.range(at: 1), in: header),
              let newRange = Range(match.range(at: 2), in: header) else {
            return (1, 1)
        }
        return (Int(header[oldRange]) ?? 1, Int(header[newRange]) ?? 1)
    }
}
