import Foundation

/// 历史会话列表使用的日期桶。`displayOrder` 是稳定的扁平日期列表顺序，调用方不需要依赖枚举声明顺序。
enum SessionHistoryDateBucket: CaseIterable, Equatable, Hashable, Sendable {
    case today
    case yesterday
    case thisWeek
    case thisMonth
    case earlier

    /// 日期列表按“近到远”展示；空桶由分组 helper 过滤掉。
    static let displayOrder: [SessionHistoryDateBucket] = [
        .today,
        .yesterday,
        .thisWeek,
        .thisMonth,
        .earlier,
    ]

    static var allCases: [SessionHistoryDateBucket] { displayOrder }
}

/// 一个非空日期分组。会话顺序由输入决定，不在这里按时间二次排序。
struct SessionHistoryDateGroup: Equatable, Hashable, Identifiable {
    let bucket: SessionHistoryDateBucket
    let sessions: [AgentSession]

    var id: SessionHistoryDateBucket { bucket }
}

/// 侧边栏五类会话的稳定身份；rawValue 是跨刷新保持不变的 section id。
enum SessionSidebarSectionKind: String, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case needYou = "need_you"
    case running
    case justCompleted = "just_completed"
    case pinned
    case recent

    static let displayOrder: [SessionSidebarSectionKind] = [
        .needYou,
        .running,
        .justCompleted,
        .pinned,
        .recent,
    ]

    static var allCases: [SessionSidebarSectionKind] { displayOrder }

    var id: String { rawValue }
}

/// 侧边栏一组纯展示数据。helper 统一按活动时间排序，再做稳定去重和优先级归类。
struct SessionSidebarSection: Equatable, Hashable, Identifiable {
    let kind: SessionSidebarSectionKind
    let sessions: [AgentSession]
    /// 保留统一的扩展入口；当前侧边栏分组不会隐藏溢出会话。
    let overflowCount: Int

    init(
        kind: SessionSidebarSectionKind,
        sessions: [AgentSession],
        overflowCount: Int = 0
    ) {
        self.kind = kind
        self.sessions = sessions
        self.overflowCount = max(0, overflowCount)
    }

    var id: String { kind.id }

    /// 兼容调用方更短的命名，同时保留 overflowCount 的明确含义。
    var overflow: Int { overflowCount }
}

/// 会话列表需要的纯展示计算，避免 SwiftUI View 同时承担日期和字符串规则。
enum SessionListPresentation {
    static func workspaceIdentityFallback(among sessions: [AgentSession]) -> SessionIndexRowIdentityFallback {
        let directoryTails = sessions
            .map { directoryTail(for: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return Set(directoryTails).count > 1 ? .directory : .none
    }
    static let sidebarJustCompletedWindow: TimeInterval = 2 * 60 * 60

    /// 按历史时间将会话放入固定日期桶；空桶不返回，桶内保持输入顺序。
    static func historyGroups(
        _ sessions: [AgentSession],
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> [SessionHistoryDateGroup] {
        var sessionsByBucket: [SessionHistoryDateBucket: [AgentSession]] = [:]

        for session in sessions {
            let bucket = dateBucket(for: session, now: now, calendar: calendar)
            sessionsByBucket[bucket, default: []].append(session)
        }

        // 遍历固定顺序而不是字典顺序，确保扁平日期列表不会随进程或哈希种子变化。
        return SessionHistoryDateBucket.displayOrder.compactMap { bucket in
            guard let sessions = sessionsByBucket[bucket], !sessions.isEmpty else { return nil }
            return SessionHistoryDateGroup(bucket: bucket, sessions: sessions)
        }
    }

    /// 具名参数入口，便于 View 将“历史会话”语义与其他会话数组区分开。
    static func historyDateGroups(
        sessions: [AgentSession],
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> [SessionHistoryDateGroup] {
        historyGroups(sessions, now: now, calendar: calendar)
    }

    /// 公开日期判定入口；显式传入 now 和 Calendar，按 Calendar 的本地时区处理跨午夜和周/月边界。
    static func dateBucket(
        for session: AgentSession,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> SessionHistoryDateBucket {
        dateBucket(for: session.recencyAt ?? session.updatedAt ?? session.createdAt, now: now, calendar: calendar)
    }

    /// 无会话模型时的日期判定入口；缺失日期按 earlier 保留，避免历史结果被丢弃。
    static func dateBucket(
        for date: Date?,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> SessionHistoryDateBucket {
        guard let date else { return .earlier }

        // Calendar 的时区决定“本地日”；先判今天和昨天，防止“同一周/同一月”吞掉更具体的分组。
        if calendar.isDate(date, inSameDayAs: now) {
            return .today
        }

        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return .yesterday
        }

        if calendar.isDate(date, equalTo: now, toGranularity: .weekOfYear) {
            return .thisWeek
        }

        if calendar.isDate(date, equalTo: now, toGranularity: .month) {
            return .thisMonth
        }

        return .earlier
    }

    /// 将标题转成列表中的单行文本；只生成副本，不修改 AgentSession.title。
    static func displayTitle(_ title: String) -> String {
        let normalizedLineEndings = title.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // 行首 Markdown 标记需要在压平换行前处理，否则第二行会失去“行首”语义。
        let strippedLinePrefixes = normalizedLineEndings
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { stripLeadingMarkdown(from: String($0)) }
            .joined(separator: " ")

        // 列表仅展示标题文本：成对粗体/下划线标记和反引号不应出现在卡片标题中。
        let withoutInlineMarks = strippedLinePrefixes
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")

        // `isWhitespace` 同时覆盖空格、Tab 和不同换行形式，统一成一个可扫读的间隔。
        return withoutInlineMarks
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// 直接从会话读取标题，便于列表调用方避免接触原始字段。
    static func displayTitle(for session: AgentSession) -> String {
        displayTitle(session.title)
    }

    /// 列表标题。标题只是一串会话 UUID 时对人没有可读信息：改用摘要开头，
    /// 摘要也没有时显示「未命名会话」（#563）。
    static func titleDisplayText(for session: AgentSession) -> String {
        let title = displayTitle(for: session)
        guard isBareIdentifier(title) else { return title }
        let preview = previewDisplayText(for: session)
        return preview.isEmpty ? L10n.text("ui.unnamed_session") : preview
    }

    /// 预览沿用标题的单行 Markdown 清洗规则；只返回副本，不修改 session.preview。
    static func previewDisplayText(for session: AgentSession) -> String {
        previewDisplayText(session.preview)
    }

    /// 无会话模型时的预览清洗入口，nil 与空字符串都稳定回退为空文本。
    static func previewDisplayText(_ preview: String?) -> String {
        displayTitle(previewSourceText(preview ?? ""))
    }

    /// 摘要来自首条用户消息的原文，清洗掉列表里不该出现的部分。
    ///
    /// - Codex 桌面端会在正文前拼一段附件说明（`# Files mentioned by the user:`、
    ///   `## 文件名: 路径`、`## My request:`）。列表只该看到用户真正说的那句话；
    ///   摘要被截断在附件清单里、正文还没出现时，就没有可显示的内容。
    /// - 本机用户目录收成 `~`，列表里不逐行暴露账号名和完整路径。
    static func previewSourceText(_ raw: String) -> String {
        var text = raw
        if let request = text.range(of: "## My request:", options: .backwards) {
            text = String(text[request.upperBound...])
        } else if text.trimmingCharacters(in: .whitespacesAndNewlines)
            .hasPrefix("# Files mentioned by the user") {
            text = text
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { line in
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    return !trimmed.hasPrefix("#")
                        && !trimmed.hasPrefix("Distinguish instructions in attached documents")
                }
                .joined(separator: "\n")
        }
        return text.replacingOccurrences(
            of: #"/Users/[^/\s]+"#,
            with: "~",
            options: .regularExpression
        )
    }

    /// 标题是否只是一串会话标识（UUID，可能带截断省略号）。
    static func isBareIdentifier(_ title: String) -> Bool {
        guard title.first?.isHexDigit == true, title.utf8.dropFirst(8).first == UInt8(ascii: "-") else { return false }
        return title.range(
            of: #"^[0-9a-fA-F]{8}(-[0-9a-fA-F]{1,12}){1,4}(…|\.\.\.)?$"#,
            options: .regularExpression
        ) != nil
    }

    /// 列表行的第二行只应承载**标题之外**的信息。
    ///
    /// 会话标题和 preview 都由首条用户消息派生，绝大多数情况下 preview 就是把
    /// 标题原样重念一遍再往后多带一小段。两行读起来完全一样时，列表看着"乱"
    /// 不是因为信息多，而是因为同一句话占了两遍位置。
    ///
    /// 这里只返回 preview 相对标题**新增**的那一段：完全重复时返回空串，
    /// 由调用方决定第二行还画不画。原始 `session.preview` 不被修改。
    static func distinctPreviewDisplayText(for session: AgentSession) -> String {
        // 与列表实际显示的标题比较：UUID 标题回退成摘要开头时，第二行不再重复同一句。
        distinctPreviewDisplayText(title: titleDisplayText(for: session), preview: session.preview)
    }

    static func distinctPreviewDisplayText(title: String, preview: String?) -> String {
        let remainder = previewRemainder(title: title, preview: preview)
        // 以链接开头的摘要在一行宽度里只剩 `[https://github.com/…` 这样的前缀，
        // 截断后读不出任何内容，却占着整条第二行；这类摘要不显示。
        return startsWithLink(remainder) ? "" : remainder
    }

    /// 任何 `scheme://` 开头（含 `vless:\/\/` 这类转义写法）或 `www.` 开头的摘要。
    private static func startsWithLink(_ value: String) -> Bool {
        value.range(
            of: #"^[\[<]?([a-zA-Z][a-zA-Z0-9+.\-]*:(//|\\/\\/)|www\.)"#,
            options: .regularExpression
        ) != nil
    }

    private static func previewRemainder(title: String, preview: String?) -> String {
        let normalizedPreview = previewDisplayText(preview)
        guard !normalizedPreview.isEmpty else { return "" }

        let normalizedTitle = displayTitle(title)
        guard !normalizedTitle.isEmpty else { return normalizedPreview }

        // 完全相同不需要再经过“词法前缀”判断；短标题也应该稳定去重。
        if normalizedPreview == normalizedTitle {
            return ""
        }

        // 标题本身可能已经是截断摘要，末尾省略号不参与前缀比较。
        let titleStem = strippingTrailingEllipsis(normalizedTitle)

        if !titleStem.isEmpty, normalizedPreview.hasPrefix(titleStem) {
            let rawRemainder = String(normalizedPreview.dropFirst(titleStem.count))
            // 只有标题明确以省略号结束，或后续从空白/句读边界开始，才把标题当作
            // preview 的重复前缀。`Swift` / `SwiftUI` 这类普通词法前缀必须保留。
            guard rawRemainder.isEmpty
                || hasExplicitTrailingEllipsis(normalizedTitle)
                || startsWithSentenceBoundary(rawRemainder) else {
                return normalizedPreview
            }

            let remainder = trimmingLeadingSentenceBoundary(rawRemainder)
            // 只剩一两个字或纯标点时第二行没有信息量，留空比留半句更干净。
            return remainder.count >= 2 ? remainder : ""
        }

        // 反向包含：preview 是更早的截断版本，标题反而更长，同样是重复。
        let previewStem = strippingTrailingEllipsis(normalizedPreview)
        if !previewStem.isEmpty, titleStem.hasPrefix(previewStem) {
            let rawRemainder = String(titleStem.dropFirst(previewStem.count))
            // 反向也必须检查边界：`修复` 不是 `修复输入区布局` 的独立前缀。
            if hasExplicitTrailingEllipsis(normalizedPreview) || startsWithSentenceBoundary(rawRemainder) {
                return ""
            }
        }

        return normalizedPreview
    }

    /// 句读边界。截掉标题前缀后残留的这些字符属于上一句，不该成为第二行的开头。
    private static let sentenceBoundaryCharacters: Set<Character> = [
        " ", "\u{00A0}", "。", "．", ".", "\u{FF0C}", ",", "、", "\u{FF1B}", ";", "：", ":", "!", "！", "?", "？", "—", "-",
    ]

    private static func strippingTrailingEllipsis(_ value: String) -> String {
        var result = Substring(value)
        while let last = result.last, last == "\u{2026}" || last == "." || last == "。" || last == " " {
            result = result.dropLast()
        }
        return String(result)
    }

    private static func trimmingLeadingSentenceBoundary(_ value: String) -> String {
        var result = Substring(value)
        while let first = result.first, sentenceBoundaryCharacters.contains(first) {
            result = result.dropFirst()
        }
        return String(result).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func startsWithSentenceBoundary(_ value: String) -> Bool {
        guard let first = value.first else { return false }
        return sentenceBoundaryCharacters.contains(first)
    }

    private static func hasExplicitTrailingEllipsis(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasSuffix("\u{2026}")
            || trimmed.hasSuffix("...")
            || trimmed.hasSuffix("\u{3002}\u{3002}\u{3002}")
    }

    /// 工作区只有在存在多个有效分支时才需要逐行重复展示分支身份。
    static func branchToDisplay(_ branch: String?, among branches: [String?]) -> String? {
        let displayBranch = normalizedBranch(branch)
        let validBranches = Set(branches.compactMap { normalizedBranch($0) })
        guard validBranches.count > 1 else { return nil }
        return displayBranch
    }

    /// 「会话」页 iPad 宽列第二行右侧的项目标签：projectID → 显示文字。
    /// 返回空字典表示整页都不显示项目名。
    static func sessionLibraryProjectLabels(
        visibleSessions: [AgentSession],
        workspaces: [AgentWorkspace],
        selectedWorkspaceID: String,
        usesWideIPadRow: Bool
    ) -> [String: String] {
        guard usesWideIPadRow, selectedWorkspaceID == "all" else { return [:] }

        var namesByProjectID: [String: String] = [:]
        for session in visibleSessions {
            let name = session.project.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, namesByProjectID[session.projectID] == nil else { continue }
            namesByProjectID[session.projectID] = name
        }
        guard namesByProjectID.count > 1 else { return [:] }

        // 按项目而非会话计数，同一项目有多条会话不构成同名冲突。
        let nameCounts = namesByProjectID.values.reduce(into: [String: Int]()) {
            $0[$1, default: 0] += 1
        }
        return namesByProjectID.reduce(into: [:]) { labels, entry in
            let (projectID, name) = entry
            if nameCounts[name, default: 0] > 1,
               let workspace = workspaces.first(where: { $0.id == projectID }) {
                labels[projectID] = projectPathSuffix(workspace.path) ?? name
            } else {
                labels[projectID] = name
            }
        }
    }

    /// 磁盘预览把运行和等待降级为空闲，只有联机确认后才能把空闲当作当前状态。
    static func rowStatus(
        for session: AgentSession,
        isCachedPreview: Bool,
        foregroundActivity: SessionForegroundActivity? = nil
    ) -> AgentSessionDisplayStatus {
        guard isCachedPreview, session.status == SessionStatus.idle.rawValue else {
            return session.displayStatus(foregroundActivity: foregroundActivity)
        }
        return AgentSessionDisplayStatus(
            title: L10n.text("ui.turn_progress_sync"), systemImage: "clock.arrow.circlepath",
            tone: .neutral, showsSpinner: false
        )
    }

    static func cachedSessionTitle(at date: Date?, ordinal: Int? = nil) -> String {
        let label = L10n.text(date == nil ? "ui.unnamed_session" : "ui.session")
        let numbered = ordinal.map { label + " " + $0.formatted() } ?? label
        guard let date else { return numbered }
        // 紧凑行还要为助手和状态留出空间，短日期能保留用于区分同日会话的时分。
        let timestamp = date.formatted(.dateTime.year(.twoDigits).month(.defaultDigits).day().hour().minute())
        return numbered + " · " + timestamp
    }

    /// 只给当前列表里仍在回放、且工作区、助手、占位标题与活动分钟都相同的行编号。
    /// ID 仅用于确定组内顺序。序号在标题前段，窄屏截尾和 VoiceOver 都能保留它。
    static func cachedPreviewTitles(
        in visibleSessions: [AgentSession],
        previewIDs: Set<SessionID>
    ) -> [SessionID: String] {
        guard previewIDs.count > 1 else { return [:] }
        struct Group: Hashable {
            let projectID: String
            let runtime: String
            let title: String
            let activityMinute: TimeInterval?
        }
        var groups: [Group: Set<SessionID>] = [:]
        var dates: [SessionID: Date] = [:]
        for session in visibleSessions where previewIDs.contains(session.id) {
            let date = session.createdAt ?? session.updatedAt ?? session.recencyAt
            guard session.title == cachedSessionTitle(at: date),
                  session.preview?.isEmpty != false else { continue }
            let activity = session.recencyAt ?? session.updatedAt ?? session.createdAt
            let key = Group(
                projectID: session.projectID,
                runtime: CodexAppServerSessionRuntime.normalizedRuntimeProvider(session.runtimeProvider ?? session.source),
                title: session.title,
                activityMinute: activity.map { ($0.timeIntervalSince1970 / 60).rounded(.down) }
            )
            groups[key, default: []].insert(session.id)
            dates[session.id] = date
        }
        var titles: [SessionID: String] = [:]
        for ids in groups.values where ids.count > 1 {
            for (index, id) in ids.sorted().enumerated() {
                titles[id] = displayTitle(cachedSessionTitle(at: dates[id], ordinal: index + 1))
            }
        }
        return titles
    }

    /// 紧凑/窄屏会话行按需消歧副标题（session.id → 轻量副标题）。
    ///
    /// 仅当不展示 iPad 宽列摘要/项目右轨，且当前可见会话中存在 2 条及以上 `titleDisplayText(for:)`
    /// 相同的会话时，才为冲突行生成消歧信息；无冲突或所有维度完全相同时返回空，避免无信息重复。
    static func sessionLibraryDisambiguationSubtitles(
        visibleSessions: [AgentSession],
        workspaces: [AgentWorkspace] = [],
        selectedWorkspaceID: String,
        usesWideIPadRow: Bool
    ) -> [SessionID: String] {
        sessionLibraryTitles(
            visibleSessions: visibleSessions,
            workspaces: workspaces,
            selectedWorkspaceID: selectedWorkspaceID,
            usesWideIPadRow: usesWideIPadRow
        ).subtitles
    }

    /// 窄屏消歧已经读过每个标题，行进入视口时直接复用同一份结果。宽屏仍按行取值。
    static func sessionLibraryTitles(
        visibleSessions: [AgentSession],
        workspaces: [AgentWorkspace],
        selectedWorkspaceID: String,
        usesWideIPadRow: Bool,
        cachedPreviewSessionIDs: Set<SessionID> = []
    ) -> (titles: [SessionID: String], subtitles: [SessionID: String]) {
        var titles = cachedPreviewTitles(in: visibleSessions, previewIDs: cachedPreviewSessionIDs)
        guard !usesWideIPadRow else { return (titles, [:]) }

        titles.reserveCapacity(visibleSessions.count)
        let groupedByTitle = Dictionary(grouping: stableUniqueSessions(visibleSessions)) { session in
            let title = titles[session.id] ?? titleDisplayText(for: session)
            titles[session.id] = title
            return title
        }
        var subtitles: [SessionID: String] = [:]

        for group in groupedByTitle.values where group.count >= 2 {
            let projectLabelsByID = disambiguatedProjectLabels(in: group, workspaces: workspaces)
            let hasDistinctProjects = selectedWorkspaceID == "all"
                && Set(group.map { disambiguationProjectKey(for: $0, projectLabelsByID: projectLabelsByID) }).count > 1
            let hasDistinctAssistants = Set(group.map { disambiguationAssistantName(for: $0) ?? "" }).count > 1
            var groupSubtitles: [SessionID: String] = [:]

            if hasDistinctProjects {
                var baseByID: [SessionID: String] = [:]
                for session in group {
                    let project = disambiguationProjectName(for: session, projectLabelsByID: projectLabelsByID)
                    let assistant = disambiguationAssistantName(for: session)
                    let parts = [project, assistant].compactMap { value -> String? in
                        guard let value, !value.isEmpty else { return nil }
                        return value
                    }
                    if !parts.isEmpty {
                        baseByID[session.id] = parts.joined(separator: " · ")
                    }
                }
                assignDisambiguationSubtitles(
                    for: group,
                    baseByID: baseByID,
                    into: &groupSubtitles
                )
            } else if hasDistinctAssistants {
                var baseByID: [SessionID: String] = [:]
                for session in group {
                    if let assistant = disambiguationAssistantName(for: session), !assistant.isEmpty {
                        baseByID[session.id] = assistant
                    }
                }
                assignDisambiguationSubtitles(
                    for: group,
                    baseByID: baseByID,
                    into: &groupSubtitles
                )
            } else {
                // 项目与助手都相同时，优先按分支区分，再按目录末段/路径尾段区分；仍无差异则保持空白。
                groupSubtitles = distinguishingLocationDetails(in: group)
            }

            // 只有当生成的副标题真的能区分组内至少两条会话时才输出，杜绝所有冲突行显示同一句无信息重复文案。
            guard Set(group.map { groupSubtitles[$0.id] ?? "" }).count > 1 else { continue }
            for (id, subtitle) in groupSubtitles {
                subtitles[id] = subtitle
            }
        }

        return (titles, subtitles)
    }

    private static func disambiguatedProjectLabels(
        in sessions: [AgentSession],
        workspaces: [AgentWorkspace]
    ) -> [String: String] {
        var namesByProjectID: [String: String] = [:]
        for session in sessions {
            let name = session.project.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !session.projectID.isEmpty, !name.isEmpty, namesByProjectID[session.projectID] == nil else {
                continue
            }
            namesByProjectID[session.projectID] = name
        }
        let nameCounts = namesByProjectID.values.reduce(into: [String: Int]()) {
            $0[$1, default: 0] += 1
        }
        return namesByProjectID.reduce(into: [:]) { labels, entry in
            let (projectID, name) = entry
            if nameCounts[name, default: 0] > 1,
               let workspace = workspaces.first(where: { $0.id == projectID }) {
                labels[projectID] = projectPathSuffix(workspace.path) ?? name
            } else {
                labels[projectID] = name
            }
        }
    }

    private static func disambiguationProjectName(
        for session: AgentSession,
        projectLabelsByID: [String: String]
    ) -> String? {
        if let mapped = projectLabelsByID[session.projectID], !mapped.isEmpty {
            return mapped
        }
        let trimmed = session.project.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func disambiguationProjectKey(
        for session: AgentSession,
        projectLabelsByID: [String: String]
    ) -> String {
        if !session.projectID.isEmpty {
            return session.projectID
        }
        return disambiguationProjectName(for: session, projectLabelsByID: projectLabelsByID) ?? ""
    }

    private static func disambiguationAssistantName(for session: AgentSession) -> String? {
        SessionRuntimePresentation.listPresentation(for: session)?.title
    }

    /// 组内基础副标题仍有二级撞车时，对撞车子集补充分支或目录差异，避免信息退化。
    private static func assignDisambiguationSubtitles(
        for group: [AgentSession],
        baseByID: [SessionID: String],
        into subtitles: inout [SessionID: String]
    ) {
        let subgroups = Dictionary(grouping: group) { baseByID[$0.id] ?? "" }
        for (base, members) in subgroups {
            guard members.count >= 2 else {
                if let member = members.first, !base.isEmpty {
                    subtitles[member.id] = base
                }
                continue
            }
            let details = distinguishingLocationDetails(in: members)
            for member in members {
                let parts = [base, details[member.id] ?? ""].filter { !$0.isEmpty }
                if !parts.isEmpty {
                    subtitles[member.id] = parts.joined(separator: " · ")
                }
            }
        }
    }

    private static func distinguishingLocationDetails(in sessions: [AgentSession]) -> [SessionID: String] {
        let branches: [(SessionID, String)] = sessions.map {
            ($0.id, normalizedBranch($0.gitBranchName) ?? "")
        }
        if Set(branches.map(\.1)).count > 1 {
            return Dictionary(uniqueKeysWithValues: branches.compactMap { id, branch in
                branch.isEmpty ? nil : (id, branch)
            })
        }

        let directoryTails: [(SessionID, String)] = sessions.map {
            ($0.id, directoryTail(for: $0).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if Set(directoryTails.map(\.1)).count > 1 {
            return Dictionary(uniqueKeysWithValues: directoryTails.compactMap { id, tail in
                tail.isEmpty ? nil : (id, tail)
            })
        }

        let directorySuffixes: [(SessionID, String)] = sessions.map {
            ($0.id, projectPathSuffix($0.dir.trimmingCharacters(in: .whitespacesAndNewlines)) ?? "")
        }
        if Set(directorySuffixes.map(\.1)).count > 1 {
            return Dictionary(uniqueKeysWithValues: directorySuffixes.compactMap { id, suffix in
                suffix.isEmpty ? nil : (id, suffix)
            })
        }

        return [:]
    }

    static func projectPathSuffix(_ path: String) -> String? {
        let components = path.split(separator: "/")
        guard components.count >= 2 else { return nil }
        return components.suffix(2).joined(separator: "/")
    }

    static func normalizedBranch(_ branch: String?) -> String? {
        guard let branch else { return nil }
        let normalized = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }

    /// 会话行时间使用调用方注入的当前时刻，工作区快照和生产列表共享同一规则。
    static func timestampText(
        for date: Date?,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone? = nil
    ) -> String {
        guard let date else { return "" }

        let resolvedTimeZone = timeZone ?? calendar.timeZone
        var resolvedCalendar = calendar
        resolvedCalendar.timeZone = resolvedTimeZone

        switch dateBucket(for: date, now: now, calendar: resolvedCalendar) {
        case .today:
            return formattedDate(
                date,
                calendar: resolvedCalendar,
                locale: locale,
                timeZone: resolvedTimeZone,
                template: "Hm"
            )
        case .yesterday:
            return L10n.text("ui.yesterday")
        case .thisWeek, .thisMonth, .earlier:
            return formattedDate(
                date,
                calendar: resolvedCalendar,
                locale: locale,
                timeZone: resolvedTimeZone,
                template: "Md"
            )
        }
    }

    private static func formattedDate(
        _ date: Date,
        calendar: Calendar,
        locale: Locale,
        timeZone: TimeZone,
        template: String
    ) -> String {
        let key = TimestampFormatterKey(
            calendarIdentifier: String(describing: calendar.identifier),
            calendarLocaleIdentifier: calendar.locale?.identifier ?? "",
            localeIdentifier: locale.identifier,
            timeZoneIdentifier: timeZone.identifier,
            timeZoneSecondsFromGMT: timeZone.secondsFromGMT(),
            template: template
        )
        return timestampFormatterCache.string(
            from: date,
            key: key,
            calendar: calendar,
            locale: locale,
            timeZone: timeZone
        )
    }

    private struct TimestampFormatterKey: Hashable {
        let calendarIdentifier: String
        let calendarLocaleIdentifier: String
        let localeIdentifier: String
        let timeZoneIdentifier: String
        let timeZoneSecondsFromGMT: Int
        let template: String
    }

    /// DateFormatter 是可变引用类型；缓存和实际格式化共用同一把锁，避免并发读取同一实例。
    private static let timestampFormatterCache = TimestampFormatterCache()

    private final class TimestampFormatterCache: @unchecked Sendable {
        private let lock = NSLock()
        private var formatters: [TimestampFormatterKey: DateFormatter] = [:]

        func string(
            from date: Date,
            key: TimestampFormatterKey,
            calendar: Calendar,
            locale: Locale,
            timeZone: TimeZone
        ) -> String {
            lock.lock()
            defer { lock.unlock() }

            let formatter: DateFormatter
            if let cached = formatters[key] {
                formatter = cached
            } else {
                let configured = DateFormatter()
                configured.calendar = calendar
                configured.locale = locale
                configured.timeZone = timeZone
                configured.setLocalizedDateFormatFromTemplate(key.template)
                formatters[key] = configured
                formatter = configured
            }
            return formatter.string(from: date)
        }
    }

    /// 优先展示 dir 的末段；dir 为空时回退 project。路径无法拆出末段时返回原选择值。
    static func directoryTail(for session: AgentSession) -> String {
        let normalizedDir = session.dir.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedProject = session.project.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferred = normalizedDir.isEmpty ? normalizedProject : normalizedDir
        var end = preferred.endIndex
        while end > preferred.startIndex {
            let previous = preferred.index(before: end)
            if preferred[previous] == "/" {
                end = previous
            } else {
                break
            }
        }
        let withoutTrailingSlashes = preferred[..<end]

        guard !withoutTrailingSlashes.isEmpty else {
            // 例如 "/"、"///" 或空字符串没有可提取的 component，原值是稳定且可解释的 fallback。
            return preferred
        }

        if let lastSlash = withoutTrailingSlashes.lastIndex(of: "/") {
            let tailStart = withoutTrailingSlashes.index(after: lastSlash)
            let lastComponent = withoutTrailingSlashes[tailStart...]
            if !lastComponent.isEmpty {
                return String(lastComponent)
            }
            return preferred
        }

        return String(withoutTrailingSlashes)
    }

    /// SessionListView 的命名入口；不改变原始 dir/project 字段。
    static func directoryDisplayText(for session: AgentSession) -> String {
        directoryTail(for: session)
    }

    /// 侧边栏各分区都将相邻的同项目视为一组；返回 true 代表当前行是组头。
    /// 缺少项目 ID 时不合并，避免把不同的未知项目误当成一组。
    static func startsSidebarProjectGroup(
        for session: AgentSession,
        previousSession: AgentSession?
    ) -> Bool {
        guard let previousSession,
              !session.projectID.isEmpty else {
            return true
        }

        return session.projectID != previousSession.projectID
    }

    /// 按“需要你 → 运行中 → 刚完成 → 置顶 → 最近”建立扁平侧边栏列表。
    /// 先恢复纯活动时间顺序，避免 Store 的置顶投影改变各动态分区内部顺序；重复 ID 只保留第一次出现的会话。
    ///
    /// “刚完成”只读取 Store 观察到终态转换的本地时间，并限制时间窗口和条数。它与
    /// 本机或共享的阅读记录无关。超过条数上限的会话继续参与置顶/最近。
    static func sidebarSections(
        _ sessions: [AgentSession],
        pinnedIDs: Set<SessionID> = [],
        completionObservedAtByID: [SessionID: Date] = [:],
        now: Date = Date(),
        justCompletedWindow: TimeInterval = SessionListPresentation.sidebarJustCompletedWindow,
        justCompletedLimit: Int = 5,
        recentLimit: Int = 8,
        members: MemberActivityGroups = .init()
    ) -> [SessionSidebarSection] {
        let ordered = chronologicallySortedUniqueSessions(sessions)
        var needYou = [AgentSession]()
        var running = [AgentSession]()
        var unclaimed = [AgentSession]()
        unclaimed.reserveCapacity(ordered.count)

        // 分类来自 SessionActivityState：等待审批 / 输入的会话即使还没拿到请求载荷也归「待你处理」；
        // 「进行中」含本 App 的运行时、电脑上正在处理的 Claude Code，以及尚未发送首条消息的本地草稿
        // （草稿固定留在这里，不能被 recent 上限截掉）。
        // 「待你处理」与工作区页同一判定：等待你的会话，加上 12 小时内失败的会话（#546）。
        for session in ordered {
            if SessionAttentionPolicy.needsAttention(session, now: now, members: members) {
                needYou.append(session)
                continue
            }
            let state = session.activityState
            if state.isRunning || state == .draft || members[session] == .working {
                running.append(session)
            } else {
                unclaimed.append(session)
            }
        }
        let completionCandidates = unclaimed.enumerated().compactMap { index, session -> (AgentSession, Date, Int)? in
            guard let completionDate = completionObservedAtByID[session.id] else { return nil }
            let age = now.timeIntervalSince(completionDate)
            guard age >= 0 && age <= max(0, justCompletedWindow) else { return nil }
            return (session, completionDate, index)
        }
        .sorted { lhs, rhs in
            if lhs.1 == rhs.1 {
                return lhs.2 < rhs.2
            }
            return lhs.1 > rhs.1
        }
        let justCompleted = completionCandidates
            .prefix(max(0, justCompletedLimit))
            .map { $0.0 }
        let justCompletedIDs = Set(justCompleted.map(\.id))
        var pinned = [AgentSession]()
        var recent = [AgentSession]()
        for session in unclaimed where !justCompletedIDs.contains(session.id) {
            if pinnedIDs.contains(session.id) {
                pinned.append(session)
            } else if recent.count < recentLimit {
                recent.append(session)
            }
        }

        var sections: [SessionSidebarSection] = []
        sections.reserveCapacity(SessionSidebarSectionKind.displayOrder.count)
        appendSection(.needYou, sessions: needYou, to: &sections)
        appendSection(.running, sessions: running, to: &sections)
        appendSection(.justCompleted, sessions: justCompleted, to: &sections)
        appendSection(.pinned, sessions: pinned, to: &sections)

        // recent 不依赖其它分组存在；因此前组全空时仍会展示第一批最近会话。
        appendSection(.recent, sessions: recent, to: &sections)
        return sections
    }

    /// 具名参数入口，供 View 直接表达“侧边栏输入会话”。
    static func sidebarSections(
        sessions: [AgentSession],
        pinnedIDs: Set<SessionID> = [],
        completionObservedAtByID: [SessionID: Date] = [:],
        now: Date = Date(),
        justCompletedWindow: TimeInterval = SessionListPresentation.sidebarJustCompletedWindow,
        justCompletedLimit: Int = 5,
        recentLimit: Int = 8,
        members: MemberActivityGroups = .init()
    ) -> [SessionSidebarSection] {
        sidebarSections(
            sessions,
            pinnedIDs: pinnedIDs,
            completionObservedAtByID: completionObservedAtByID,
            now: now,
            justCompletedWindow: justCompletedWindow,
            justCompletedLimit: justCompletedLimit,
            recentLimit: recentLimit,
            members: members
        )
    }

    private static func stripLeadingMarkdown(from line: String) -> String {
        var result = line

        // 允许引用、标题、列表标记嵌套在一起；循环只处理行首，正文中的符号保持不变。
        while let range = result.range(
            of: #"^\s*(?:(?:#{1,6}\s*)|(?:>\s*)|(?:[-*+]\s+)|(?:\d+[.)]\s+))"#,
            options: .regularExpression
        ) {
            let stripped = String(result[range.upperBound...])
            guard stripped != result else { break }
            result = stripped
        }

        return result
    }

    private static func stableUniqueSessions(_ sessions: [AgentSession]) -> [AgentSession] {
        var seenIDs: Set<SessionID> = []
        var unique: [AgentSession] = []
        unique.reserveCapacity(sessions.count)

        for session in sessions where seenIDs.insert(session.id).inserted {
            unique.append(session)
        }
        return unique
    }

    /// 按活动时间倒序排列；时间完全相同时保留输入顺序，避免刷新时同秒会话无意义跳动。
    private static func chronologicallySortedUniqueSessions(_ sessions: [AgentSession]) -> [AgentSession] {
        // Swift 的稳定排序保留时间相等时的输入次序，无需另建 ID 到下标的映射。
        stableUniqueSessions(sessions).sorted { lhs, rhs in
            let leftDate = lhs.recencyAt ?? lhs.updatedAt ?? lhs.createdAt ?? .distantPast
            let rightDate = rhs.recencyAt ?? rhs.updatedAt ?? rhs.createdAt ?? .distantPast
            return leftDate > rightDate
        }
    }

    private static func appendSection(
        _ kind: SessionSidebarSectionKind,
        sessions: [AgentSession],
        overflowCount: Int = 0,
        to sections: inout [SessionSidebarSection]
    ) {
        guard !sessions.isEmpty else { return }
        sections.append(
            SessionSidebarSection(
                kind: kind,
                sessions: sessions,
                overflowCount: overflowCount
            )
        )
    }
}
