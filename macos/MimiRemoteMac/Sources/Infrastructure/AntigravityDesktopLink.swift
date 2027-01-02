import AppKit
import Darwin
import Foundation

/// 从 `thread/turns/list`（或兼容旧响应的 `thread/read`）提取的精简对话轮次，仅保留用户与助手正文，
/// 明确排除工具调用输出、终端日志与思考过程，避免敏感输出外泄。
struct DesktopSessionTurn: Equatable, Sendable {
    let id: String
    let status: String
    let userTexts: [String]
    let assistantTexts: [String]

    var isEmpty: Bool {
        userTexts.isEmpty && assistantTexts.isEmpty
    }

    static func parseTurns(from thread: [String: Any]) -> [DesktopSessionTurn] {
        guard let rawTurns = thread["turns"] as? [[String: Any]] else { return [] }
        return parseTurns(fromArray: rawTurns)
    }

    static func parseTurns(fromPage result: [String: Any]) -> [DesktopSessionTurn] {
        let rawTurns = (result["data"] as? [[String: Any]])
            ?? (result["turns"] as? [[String: Any]])
            ?? []
        return parseTurns(fromArray: rawTurns)
    }

    static func parseTurns(fromArray rawTurns: [[String: Any]]) -> [DesktopSessionTurn] {
        rawTurns.enumerated().compactMap { index, turn in
            let id = (turn["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let status = (turn["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let items = turn["items"] as? [[String: Any]] ?? []
            var userTexts: [String] = []
            var assistantTexts: [String] = []
            for item in items {
                guard let type = item["type"] as? String else { continue }
                switch type {
                case "userMessage":
                    let text = extractUserText(from: item["content"])
                    if !text.isEmpty { userTexts.append(text) }
                case "agentMessage":
                    if let raw = item["text"] as? String {
                        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { assistantTexts.append(text) }
                    }
                default:
                    // 工具输出、命令执行结果与推理片段不进入交接记录，避免携带凭据或大段噪音。
                    continue
                }
            }
            let parsed = DesktopSessionTurn(
                id: (id?.isEmpty == false ? id! : "turn-\(index + 1)"),
                status: status,
                userTexts: userTexts,
                assistantTexts: assistantTexts
            )
            return parsed.isEmpty ? nil : parsed
        }
    }

    private static func extractUserText(from rawContent: Any?) -> String {
        if let text = rawContent as? String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let parts = rawContent as? [[String: Any]] else { return "" }
        let pieces: [String] = parts.compactMap { part in
            guard let type = part["type"] as? String else { return nil }
            switch type {
            case "text":
                let text = (part["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return text.isEmpty ? nil : text
            default:
                return nil
            }
        }
        return pieces.joined(separator: "\n")
    }
}

/// 在 Antigravity 桌面版新会话中继续（#1787）。
///
/// 上游 `Antigravity.app` 当前不提供按会话 ID 直达已有会话的深链，但支持
/// `antigravity://open?project=<projectId>&prompt=<text>`（切到项目首页、预填提示词、不自动发送）。
/// 本模块只读匹配 `~/.gemini/config/projects/*.json` 的项目 ID，并将完整可读对话写入 `0600` 临时文件，
/// URL 的 `prompt` 参数仅放精简续接指令，避免冷启动日志记录完整历史或敏感内容。
enum AntigravityDesktopLink {
    struct ProjectEntry: Equatable, Sendable {
        let id: String
        let folderPaths: [String]
    }

    struct PreparedHandoff: Equatable, Sendable {
        let url: URL
        let projectID: String?
        let prompt: String
        let contextFilePath: String?
    }

    /// URL query 中的 `prompt` 长度上限，防止超长深链和日志噪声。
    static let maxDeepLinkPromptLength = 700
    /// 临时交接文件的最长保留时间（24 小时），写入新文件时顺带清理过期文件。
    static let handoffFileMaxAge: TimeInterval = 24 * 60 * 60

    /// 安全会话 ID 字符集，与适配器保持一致，防止路径穿越。
    private static let safeIDAllowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))

    /// 构建 `antigravity://open` 深链。使用 `URLComponents` 安全编码参数，避免 `+`/`&`/`#` 破坏解析。
    static func url(projectID: String?, prompt: String) -> URL? {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "antigravity"
        components.host = "open"
        var queryItems: [URLQueryItem] = []
        if let projectID = normalizedProjectID(projectID) {
            queryItems.append(URLQueryItem(name: "project", value: projectID))
        }
        queryItems.append(URLQueryItem(name: "prompt", value: trimmedPrompt))
        components.queryItems = queryItems
        // JS URLSearchParams 会把未编码的 `+` 解码为空格，这里显式转义成 `%2B`。
        if let encoded = components.percentEncodedQuery {
            components.percentEncodedQuery = encoded.replacingOccurrences(of: "+", with: "%2B")
        }
        return components.url
    }

    /// 从 Antigravity 本机项目配置目录（默认 `~/.gemini/config/projects`）只读解析项目映射。
    static func loadProjects(projectsDirectory: URL? = nil, fileManager: FileManager = .default) -> [ProjectEntry] {
        let directory = projectsDirectory
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini", isDirectory: true)
                .appendingPathComponent("config", isDirectory: true)
                .appendingPathComponent("projects", isDirectory: true)
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { fileURL in
                guard let data = try? Data(contentsOf: fileURL) else { return nil }
                return parseProjectEntry(from: data)
            }
    }

    static func parseProjectEntry(from data: Data) -> ProjectEntry? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = normalizedProjectID(object["id"] as? String) else {
            return nil
        }
        let resources = (object["projectResources"] as? [String: Any])?["resources"] as? [[String: Any]] ?? []
        var paths: [String] = []
        for resource in resources {
            let rawURI = (resource["gitFolder"] as? [String: Any])?["folderUri"] as? String
                ?? resource["folderUri"] as? String
            if let rawURI, let path = normalizedFolderPath(fromURI: rawURI), !paths.contains(path) {
                paths.append(path)
            }
        }
        guard !paths.isEmpty else { return nil }
        return ProjectEntry(id: id, folderPaths: paths)
    }

    /// 根据工作目录匹配最贴合的 Antigravity 项目 ID：精确匹配优先，其次取最近父目录（兼容子目录或 worktree）。
    static func matchProjectID(for cwd: String, projects: [ProjectEntry]) -> String? {
        guard let target = normalizedFilePath(cwd) else { return nil }
        var bestMatch: (id: String, pathLength: Int)?
        for project in projects {
            for candidate in project.folderPaths {
                guard let normalized = normalizedFilePath(candidate) else { continue }
                if target == normalized {
                    return project.id
                }
                let prefix = normalized == "/" ? "/" : normalized + "/"
                if target.hasPrefix(prefix) {
                    if bestMatch == nil || normalized.count > bestMatch!.pathLength {
                        bestMatch = (project.id, normalized.count)
                    }
                }
            }
        }
        return bestMatch?.id
    }

    /// 桌面版来源会话若存在原 `transcript.jsonl`，可直接提供路径，避免重复写文件。
    static func existingDesktopTranscriptPath(
        for session: DesktopSession,
        homeDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> String? {
        guard session.source == .other, isSafeIdentifier(session.threadID) else { return nil }
        let home = homeDirectory ?? fileManager.homeDirectoryForCurrentUser
        let transcript = home
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent("antigravity", isDirectory: true)
            .appendingPathComponent("brain", isDirectory: true)
            .appendingPathComponent(session.threadID, isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("transcript.jsonl", isDirectory: false)
        return fileManager.isReadableFile(atPath: transcript.path) ? transcript.path : nil
    }

    /// 将脱敏后的对话历史写入权限 `0600` 的本机临时交接 Markdown 文件（目录 `0700`）。
    static func writeHandoffContextFile(
        session: DesktopSession,
        turns: [DesktopSessionTurn],
        didInterrupt: Bool,
        directory: URL? = nil,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) -> String? {
        guard !turns.isEmpty, isSafeIdentifier(session.threadID) else { return nil }
        let baseDir = directory ?? defaultHandoffDirectory(fileManager: fileManager)
        do {
            try fileManager.createDirectory(
                at: baseDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = chmod(baseDir.path, 0o700)
            cleanupExpiredHandoffFiles(in: baseDir, now: now, fileManager: fileManager)
            let markdown = renderContextMarkdown(session: session, turns: turns, didInterrupt: didInterrupt)
            let targetURL = baseDir.appendingPathComponent("antigravity-\(session.threadID).md", isDirectory: false)
            let tempURL = baseDir.appendingPathComponent(".antigravity-\(session.threadID)-\(UUID().uuidString).tmp", isDirectory: false)
            let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try handle.write(contentsOf: Data(markdown.utf8))
                try handle.close()
                _ = chmod(tempURL.path, 0o600)
                if fileManager.fileExists(atPath: targetURL.path) {
                    _ = try fileManager.replaceItemAt(targetURL, withItemAt: tempURL)
                } else {
                    try fileManager.moveItem(at: tempURL, to: targetURL)
                }
                _ = chmod(targetURL.path, 0o600)
                return targetURL.path
            } catch {
                try? fileManager.removeItem(at: tempURL)
                return nil
            }
        } catch {
            return nil
        }
    }

    /// 构造放入 `antigravity://open?prompt=` 的精简续接提示词。
    ///
    /// 安全边界：Antigravity 桌面版冷启动路径会记录启动 URL 且不脱敏 `prompt`，
    /// 因此这里绝不拼入原始工具输出或完整对话，只保留脱敏后的元信息、最新诉求概要与交接文件路径。
    static func buildDeepLinkPrompt(
        session: DesktopSession,
        turns: [DesktopSessionTurn],
        didInterrupt: Bool,
        contextFilePath: String?
    ) -> String {
        let introLine = "请接续以下原 Antigravity 会话的工作，在当前项目继续推进。先核对当前工作区状态和已有改动，再接着做下一步。"
        let cwdLine = session.cwd.isEmpty ? nil : "项目目录：\(session.cwd)"
        let idLine = "原会话 ID：\(session.threadID)"
        let interruptLine = didInterrupt
            ? "交接状态：原会话正在运行的回合已先中断停稳，请先检查中途产物和 git 状态。"
            : nil
        let contextLine = contextFilePath.flatMap { path -> String? in
            path.isEmpty ? nil : "原会话上下文记录：\(path)（按需读取）"
        }

        // 先为固定元信息与完整上下文文件路径预留预算，避免尾部截断破坏可读路径。
        let fixedLines = [introLine, cwdLine, idLine, interruptLine, contextLine].compactMap { $0 }
        let fixedLength = fixedLines.reduce(0) { $0 + $1.count } + max(0, fixedLines.count - 1)
        var remainingBudget = max(0, maxDeepLinkPromptLength - fixedLength)

        // 预算不足时优先压缩或省略「最近一次要求」，再压缩「原会话标题」。
        let cleanTitle = sanitizeForDeepLink(session.title, maxLength: 100)
        let titleLine = fitDeepLinkField(prefix: "原会话标题：", value: cleanTitle, budget: remainingBudget)
        if let titleLine {
            remainingBudget = max(0, remainingBudget - (1 + titleLine.count))
        }

        let rawLatestUser = turns.reversed().compactMap { $0.userTexts.last }.first ?? ""
        let cleanLatestUser = sanitizeForDeepLink(rawLatestUser, maxLength: 140)
        let latestUserLine = fitDeepLinkField(prefix: "最近一次要求：", value: cleanLatestUser, budget: remainingBudget)

        var lines: [String] = [introLine]
        if let cwdLine {
            lines.append(cwdLine)
        }
        if let titleLine {
            lines.append(titleLine)
        }
        lines.append(idLine)
        if let interruptLine {
            lines.append(interruptLine)
        }
        if let latestUserLine {
            lines.append(latestUserLine)
        }
        if let contextLine {
            lines.append(contextLine)
        }

        let joined = lines.joined(separator: "\n")
        if joined.count <= maxDeepLinkPromptLength || contextLine != nil {
            return joined
        }
        return truncate(joined, maxLength: maxDeepLinkPromptLength)
    }

    /// 组合项目匹配、交接上下文写入与深链生成。
    static func prepareHandoff(
        session: DesktopSession,
        turns: [DesktopSessionTurn],
        didInterrupt: Bool,
        projectsDirectory: URL? = nil,
        handoffDirectory: URL? = nil,
        homeDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> PreparedHandoff? {
        let projects = loadProjects(projectsDirectory: projectsDirectory, fileManager: fileManager)
        let projectID = matchProjectID(for: session.cwd, projects: projects)
        let contextPath: String?
        if let written = writeHandoffContextFile(
            session: session,
            turns: turns,
            didInterrupt: didInterrupt,
            directory: handoffDirectory,
            fileManager: fileManager
        ) {
            contextPath = written
        } else {
            contextPath = existingDesktopTranscriptPath(
                for: session,
                homeDirectory: homeDirectory,
                fileManager: fileManager
            )
        }
        let prompt = buildDeepLinkPrompt(
            session: session,
            turns: turns,
            didInterrupt: didInterrupt,
            contextFilePath: contextPath
        )
        guard let url = url(projectID: projectID, prompt: prompt) else { return nil }
        return PreparedHandoff(url: url, projectID: projectID, prompt: prompt, contextFilePath: contextPath)
    }

    @MainActor
    static func open(url: URL) async throws {
        guard let appURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: SessionOpenTarget.antigravityDesktopBundleID
        ) else {
            throw NSError(domain: "MimiRemoteMac.AntigravityDesktopLink", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "没有找到 Antigravity 桌面版。",
            ])
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
    }

    /// 生成供新会话按需查阅的精简 Markdown 记录：保留首轮目标 + 最近若干轮对话正文并做凭据脱敏。
    static func renderContextMarkdown(
        session: DesktopSession,
        turns: [DesktopSessionTurn],
        didInterrupt: Bool
    ) -> String {
        var lines: [String] = [
            "# Antigravity 会话交接记录",
            "",
            "- 原会话标题：\(redactSensitiveTokens(session.title))",
            "- 原会话 ID：`\(session.threadID)`",
        ]
        if !session.cwd.isEmpty {
            lines.append("- 项目目录：`\(session.cwd)`")
        }
        lines.append("- 交接方式：\(didInterrupt ? "已先中断原运行中回合，后切换至新会话" : "原会话空闲后切换至新会话")")
        lines.append("")

        let selected: [(index: Int, turn: DesktopSessionTurn)]
        let maxRecentTurns = 6
        if turns.count <= maxRecentTurns + 1 {
            selected = turns.enumerated().map { ($0.offset + 1, $0.element) }
        } else {
            let head = [(1, turns[0])]
            let tailStart = turns.count - maxRecentTurns
            let tail = turns[tailStart...].enumerated().map { (tailStart + $0.offset + 1, $0.element) }
            selected = head + tail
        }

        var previousIndex = 0
        for (index, turn) in selected {
            if previousIndex > 0, index > previousIndex + 1 {
                lines.append("…（中间省略 \(index - previousIndex - 1) 轮）…")
                lines.append("")
            }
            previousIndex = index
            let statusNote = turn.status.isEmpty ? "" : "（\(turn.status)）"
            lines.append("## 第 \(index) 轮\(statusNote)")
            lines.append("")
            for userText in turn.userTexts {
                lines.append("**用户：**")
                lines.append(truncate(redactSensitiveTokens(userText), maxLength: 1_600))
                lines.append("")
            }
            for assistantText in turn.assistantTexts {
                lines.append("**助手：**")
                lines.append(truncate(redactSensitiveTokens(assistantText), maxLength: 2_400))
                lines.append("")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// 脱敏常见密钥/令牌片段，避免写入 URL 参数或交接文件。
    static func redactSensitiveTokens(_ text: String) -> String {
        let patterns = [
            #"(?i)(authorization\s*[:=]\s*bearer\s+)[A-Za-z0-9._\-+/=]{8,}"#,
            #"(?i)\b(bearer\s+)[A-Za-z0-9._\-+/=]{16,}"#,
            #"\b(sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,}|AIza[0-9A-Za-z\-_]{20,}|xox[baprs]-[A-Za-z0-9-]{16,})\b"#,
            #"(?i)\b((?:api[_-]?key|access[_-]?token|refresh[_-]?token|secret|password|token)\s*[:=]\s*["']?)[^\s"'`&]{8,}"#,
        ]
        var result = text
        for (index, pattern) in patterns.enumerated() {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(result.startIndex..., in: result)
            let template = index == 2 ? "[REDACTED]" : "$1[REDACTED]"
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: template)
        }
        return result
    }

    private static func fitDeepLinkField(prefix: String, value: String, budget: Int) -> String? {
        guard !value.isEmpty else { return nil }
        // 每条可选行拼入主文本时都需要额外占用 1 个换行符与字段前缀。
        let contentBudget = budget - 1 - prefix.count
        guard contentBudget > 0 else { return nil }
        if value.count <= contentBudget {
            return "\(prefix)\(value)"
        }
        guard contentBudget >= 2 else { return nil }
        return "\(prefix)\(truncate(value, maxLength: contentBudget))"
    }

    private static func sanitizeForDeepLink(_ text: String, maxLength: Int) -> String {
        let singleLine = redactSensitiveTokens(text)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return truncate(singleLine, maxLength: maxLength)
    }

    private static func truncate(_ text: String, maxLength: Int) -> String {
        guard text.count > maxLength, maxLength > 1 else { return text }
        return String(text.prefix(maxLength - 1)) + "…"
    }

    private static func isSafeIdentifier(_ value: String) -> Bool {
        !value.isEmpty
            && value != "."
            && value != ".."
            && value.unicodeScalars.allSatisfy(safeIDAllowed.contains)
    }

    private static func normalizedProjectID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.count <= 128,
              !trimmed.contains(".."),
              trimmed.unicodeScalars.allSatisfy(safeIDAllowed.contains) else {
            return nil
        }
        return trimmed
    }

    private static func normalizedFolderPath(fromURI rawURI: String) -> String? {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("file://"), let url = URL(string: trimmed), url.isFileURL {
            return normalizedFilePath(url.path)
        }
        if trimmed.hasPrefix("/") {
            return normalizedFilePath(trimmed)
        }
        return nil
    }

    private static func normalizedFilePath(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") else { return nil }
        let resolved = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
        if resolved.count > 1, resolved.hasSuffix("/") {
            return String(resolved.dropLast())
        }
        return resolved
    }

    private static func defaultHandoffDirectory(fileManager: FileManager) -> URL {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return caches
            .appendingPathComponent("com.gaixianggeng.mimi.mac", isDirectory: true)
            .appendingPathComponent("handoff", isDirectory: true)
    }

    private static func cleanupExpiredHandoffFiles(in directory: URL, now: Date, fileManager: FileManager) {
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for file in files where file.lastPathComponent.hasPrefix("antigravity-") && file.pathExtension == "md" {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(modified) > handoffFileMaxAge {
                try? fileManager.removeItem(at: file)
            }
        }
    }
}
