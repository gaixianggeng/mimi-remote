import Foundation

/// 可读取会话的助手。列出会话与将会话交给其他 App 是两项独立的能力。
enum SessionRuntime: String, CaseIterable, Identifiable, Sendable {
    case codex
    case claude
    case agy
    case deepseek

    var id: String { rawValue }

    var title: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude"
        case .agy: "Antigravity"
        case .deepseek: "DeepSeek"
        }
    }

    var module: HostModuleID {
        switch self {
        case .codex: .codex
        case .claude: .claude
        case .agy: .agy
        case .deepseek: .deepseek
        }
    }

    /// 旧版服务在状态刷新间隙可能缺失模块开关，保留原有的两路发现行为（#991）。
    static func enabled(in modules: AgentModuleStatus?) -> [SessionRuntime] {
        guard let modules else { return [.codex, .claude] }
        return allCases.filter { $0.isEnabled(in: modules) }
    }

    func isEnabled(in modules: AgentModuleStatus) -> Bool {
        switch self {
        case .codex: modules.codexEnabled
        case .claude: modules.claudeEnabled
        case .agy: modules.agyEnabled
        case .deepseek: false // Harness 的开关来自独立配置和运行时快照。
        }
    }

    @MainActor
    static func enabled(for host: HostStore) -> [SessionRuntime] {
        let modules = host.status?.moduleStatus
        var enabled = Self.enabled(in: modules)
        if modules == nil {
            if !host.codexEnabled { enabled.removeAll { $0 == .codex } }
            if host.claudeConfiguration != nil || host.runtime(for: .claude) != nil, !host.claudeEnabled {
                enabled.removeAll { $0 == .claude }
            }
            if host.agyEnabled { enabled.append(.agy) }
        }
        if host.deepSeekEnabled { enabled.append(.deepseek) }
        return enabled
    }

    var brandMark: RuntimeBrandMark {
        switch self {
        case .codex: .openAI
        case .claude: .claude
        case .agy: .antigravity
        case .deepseek: .deepSeek
        }
    }

    /// 与 agentd handoff-command 支持的运行时保持一致。
    var supportsTerminalHandoff: Bool {
        self == .codex || self == .claude || self == .agy
    }

    var desktopOpenTarget: SessionOpenTarget? {
        switch self {
        case .codex: .codexDesktop
        case .agy: .antigravityDesktop
        case .claude: .claudeDesktop
        case .deepseek: nil
        }
    }

    var openTargetPreferenceKey: String {
        "sessions.openTarget.\(rawValue)"
    }
}

/// 会话窗口里的一行。字段只取列表展示与后续交接需要的部分，不保存会话内容。
struct DesktopSession: Identifiable, Equatable, Sendable {
    enum Activity: Equatable, Sendable {
        case idle
        case running
        case waitingForApproval
        case waitingForInput
        case failed
    }

    /// 电脑上另一个进程正占着这条会话。手机端的「电脑上已打开」用的是同一组信号。
    enum Holder: Equatable, Sendable {
        /// Codex 的写入锁在共享服务以外的进程手里，通常是 Codex 桌面版的「This Mac」。
        case otherCodexProcess
        case claudeDesktop
        case claudeTerminal
        case otherClaudeProcess
        case agyDesktop
    }

    /// 会话来源，用于区分可经 CLI 直接续接与桌面版独立数据目录（#1683）。
    enum Source: Equatable, Sendable {
        case cli
        case other
        case unknown
    }

    let threadID: String
    let runtime: SessionRuntime
    let title: String
    let projectName: String
    let cwd: String
    let cwdMissing: Bool
    let directInputDenied: Bool
    let updatedAt: Date?
    let activity: Activity
    let holder: Holder?
    let source: Source
    let claudeProvider: ClaudeProvider
    let claudeDesktopHistoryVisible: Bool?

    init(
        threadID: String,
        runtime: SessionRuntime,
        title: String,
        projectName: String,
        cwd: String,
        cwdMissing: Bool = false,
        directInputDenied: Bool = false,
        updatedAt: Date?,
        activity: Activity,
        holder: Holder?,
        source: Source = .unknown,
        claudeProvider: ClaudeProvider = .unknown,
        claudeDesktopHistoryVisible: Bool? = nil
    ) {
        self.threadID = threadID
        self.runtime = runtime
        self.title = title
        self.projectName = projectName
        self.cwd = cwd
        self.cwdMissing = cwdMissing
        self.directInputDenied = directInputDenied
        self.updatedAt = updatedAt
        self.activity = activity
        self.holder = holder
        self.source = source
        self.claudeProvider = claudeProvider
        self.claudeDesktopHistoryVisible = claudeDesktopHistoryVisible
    }

    /// 各个 runtime 的会话 ID 各自生成，合并列表时要带上 runtime 才唯一。
    var id: String { runtime.rawValue + ":" + threadID }

    /// 这条会话是否支持在终端交接。Antigravity 仅 CLI 来源会话支持 `agy --conversation` 续接。
    var supportsTerminalHandoff: Bool {
        guard runtime.supportsTerminalHandoff else { return false }
        if runtime == .agy {
            return source == .cli
        }
        return true
    }

    /// 这条会话对应的桌面版打开目标（独立于终端续接能力，避免纯桌面来源被终端能力门控）。
    var desktopOpenTarget: SessionOpenTarget? {
        runtime.desktopOpenTarget
    }

    /// 当前会话是否处于 Mimi 托管的运行中回合（需要用户确认先中断再续接）。
    var isActiveTurn: Bool {
        switch activity {
        case .running, .waitingForApproval, .waitingForInput: true
        case .idle, .failed: false
        }
    }

    func matches(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return title.localizedStandardContains(trimmed)
            || projectName.localizedStandardContains(trimmed)
    }
}

/// 把网关 `thread/list` 的结果翻译成会话行。规则与手机端一致：
/// 标题取 name，没有就取预览第一行；子任务不单独列出；项目名以网关裁剪时附带的为准。
enum DesktopSessionParser {
    struct Page: Equatable, Sendable {
        let sessions: [DesktopSession]
        let nextCursor: String?
    }

    static let untitled = "未命名会话"

    static func page(from result: [String: Any], runtime: SessionRuntime) -> Page {
        let items = result["data"] as? [[String: Any]] ?? []
        let cursor = (result["nextCursor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Page(sessions: items.compactMap { session(from: $0, runtime: runtime) }, nextCursor: cursor)
    }

    static func session(from thread: [String: Any], runtime: SessionRuntime) -> DesktopSession? {
        guard let id = nonEmpty(thread["id"] as? String), !isSubagent(thread) else { return nil }
        let annotation = thread["mimiRemote"] as? [String: Any]
        let missingDirectory = (runtime == .agy || runtime == .claude)
            && (thread["cwdMissing"] as? Bool == true || annotation?["cwdMissing"] as? Bool == true)
        let cwd = missingDirectory ? "" : (nonEmpty(thread["cwd"] as? String) ?? "")
        let projectName = nonEmpty(annotation?["projectName"] as? String)
            ?? (cwd.isEmpty ? "" : URL(fileURLWithPath: cwd).lastPathComponent)
        return DesktopSession(
            threadID: id,
            runtime: runtime,
            title: title(from: thread),
            projectName: projectName,
            cwd: cwd,
            cwdMissing: missingDirectory,
            directInputDenied: (runtime == .agy || runtime == .claude) && (annotation?["readOnly"] as? Bool == true
                || thread["canAcceptDirectInput"] as? Bool == false),
            updatedAt: date(from: thread["updatedAt"]),
            activity: activity(from: thread["status"]),
            holder: holder(from: thread, runtime: runtime),
            source: source(from: thread),
            claudeProvider: ClaudeProvider(rawValue: thread["claudeProvider"] as? String ?? "") ?? .unknown,
            claudeDesktopHistoryVisible: thread["claudeDesktopHistoryVisible"] as? Bool
        )
    }

    /// 解析 `thread.source`：区分 CLI 来源（`"cli"`）与 Antigravity 桌面版来源（`{"custom": "other"}`）。
    static func source(from thread: [String: Any]) -> DesktopSession.Source {
        if let raw = nonEmpty(thread["source"] as? String)?.lowercased() {
            return raw == "cli" ? .cli : .unknown
        }
        if let object = thread["source"] as? [String: Any],
           nonEmpty(object["custom"] as? String)?.lowercased() == "other" {
            return .other
        }
        return .unknown
    }

    static func title(from thread: [String: Any]) -> String {
        if let name = nonEmpty(thread["name"] as? String) { return name }
        let firstLine = (thread["preview"] as? String)?
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)
        return nonEmpty(firstLine) ?? untitled
    }

    /// 只认结构上的父会话或明确的 subAgent 来源；普通 fork 来源不算子任务。
    static func isSubagent(_ thread: [String: Any]) -> Bool {
        if nonEmpty(thread["parentThreadId"] as? String) != nil { return true }
        if (thread["threadSource"] as? String)?.lowercased().hasPrefix("subagent") == true { return true }
        if (thread["source"] as? String)?.lowercased().hasPrefix("subagent") == true { return true }
        if let source = thread["source"] as? [String: Any] {
            return source.keys.contains { $0.lowercased() == "subagent" }
        }
        return false
    }

    static func activity(from value: Any?) -> DesktopSession.Activity {
        let type: String
        var flags: [String] = []
        if let text = value as? String {
            type = text
        } else if let object = value as? [String: Any] {
            type = object["type"] as? String ?? ""
            flags = object["activeFlags"] as? [String] ?? []
        } else {
            return .idle
        }
        switch type {
        case "active":
            if flags.contains("waitingOnApproval") { return .waitingForApproval }
            if flags.contains("waitingOnUserInput") { return .waitingForInput }
            return .running
        case "systemError":
            return .failed
        default:
            return .idle
        }
    }

    /// 严格校验交接前实时读取的原始 `status`：缺失、畸形或未知状态返回 nil，
    /// 仅接受适配器正常声明的 `notLoaded`、`idle`、`systemError` 与 `active`（#1683）。
    static func validatedLiveActivity(from value: Any?) -> DesktopSession.Activity? {
        let type: String
        var flags: [String] = []
        if let text = value as? String {
            type = text
        } else if let object = value as? [String: Any], let rawType = object["type"] as? String {
            type = rawType
            if let rawFlags = object["activeFlags"] {
                guard let parsedFlags = rawFlags as? [String] else { return nil }
                flags = parsedFlags
            }
        } else {
            return nil
        }
        switch type {
        case "notLoaded", "idle":
            return flags.isEmpty ? .idle : nil
        case "systemError":
            return flags.isEmpty ? .failed : nil
        case "active":
            if flags.contains("waitingOnApproval") { return .waitingForApproval }
            if flags.contains("waitingOnUserInput") { return .waitingForInput }
            return .running
        default:
            return nil
        }
    }

    static func holder(from thread: [String: Any], runtime: SessionRuntime) -> DesktopSession.Holder? {
        switch runtime {
        case .codex:
            return (thread["writerHeldElsewhere"] as? Bool) == true ? .otherCodexProcess : nil
        case .claude:
            guard let owner = thread["claudeOwner"] as? [String: Any] else { return nil }
            // 配了第三方模型网关的桌面版登记为 claude-desktop-3p（#991 复测），按前缀认。
            let entrypoint = owner["entrypoint"] as? String ?? ""
            if entrypoint.hasPrefix("claude-desktop") { return .claudeDesktop }
            return entrypoint == "cli" ? .claudeTerminal : .otherClaudeProcess
        case .agy:
            // Antigravity 适配器复用 claudeOwner 描述外部进程，不代表当前在使用 Claude。
            let owner = thread["claudeOwner"] as? [String: Any]
            return owner?["entrypoint"] as? String == "desktop" ? .agyDesktop : nil
        case .deepseek:
            return nil
        }
    }

    /// 历史上出现过秒和毫秒两种数字形态，按数量级区分。
    static func date(from value: Any?) -> Date? {
        let number: Double?
        switch value {
        case let value as NSNumber: number = value.doubleValue
        case let value as String: number = Double(value)
        default: number = nil
        }
        guard let number, number.isFinite, number > 0 else { return nil }
        return Date(timeIntervalSince1970: number > 10_000_000_000 ? number / 1_000 : number)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// 按最后活动时间分组：今天、昨天、最近 7 天、更早。没有时间的排在最后。
enum DesktopSessionGrouping {
    struct Section: Identifiable, Equatable {
        let title: String
        let sessions: [DesktopSession]
        var id: String { title }
    }

    static func sections(
        _ sessions: [DesktopSession],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [Section] {
        let sorted = sessions.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let startOfWeek = calendar.date(byAdding: .day, value: -6, to: startOfToday) ?? startOfToday
        let titles = ["今天", "昨天", "最近 7 天", "更早"]
        var buckets: [String: [DesktopSession]] = [:]
        for session in sorted {
            let title: String
            switch session.updatedAt {
            case let date? where date >= startOfToday: title = titles[0]
            case let date? where date >= startOfYesterday: title = titles[1]
            case let date? where date >= startOfWeek: title = titles[2]
            default: title = titles[3]
            }
            buckets[title, default: []].append(session)
        }
        return titles.compactMap { title in
            buckets[title].map { Section(title: title, sessions: $0) }
        }
    }
}

/// 每条会话能做的交接操作（#991）。规则集中在这里，界面只负责展示。
enum DesktopSessionActions {
    /// 不能在终端继续的原因；nil 表示可以。
    static func terminalUnavailableReason(for session: DesktopSession) -> String? {
        if session.runtime == .agy {
            switch session.source {
            case .cli:
                break
            case .other:
                return "这条会话来自 Antigravity 桌面版，暂不支持在终端继续。"
            case .unknown:
                return "无法确认这条 Antigravity 会话的来源，暂不支持在终端继续。"
            }
        }
        if session.cwdMissing {
            return "这条会话的工作目录不存在，无法在终端继续。"
        }
        guard !session.cwd.isEmpty else { return "读不到这条会话的工作目录。" }
        switch session.runtime {
        case .codex:
            // 终端接的是共用服务；锁在别的 Codex 进程手里时接不上。
            return session.holder == .otherCodexProcess ? "电脑上的 Codex 正在使用这条会话。" : nil
        case .claude:
            return ClaudeHandoffEligibility.unavailableReason(for: session, target: .terminal(.terminal))
        case .agy:
            if session.holder == .agyDesktop {
                return "Antigravity 桌面版正在使用这条会话。"
            }
            guard session.activity == .idle || session.activity == .failed else {
                return "这一轮结束后才能在终端继续。"
            }
            return session.directInputDenied ? "这条会话当前只允许查看，无法在终端继续。" : nil
        case .deepseek:
            return "暂不支持在终端继续 \(session.runtime.title) 会话。"
        }
    }

    /// 不能在 Antigravity 桌面版新会话中续接的原因；nil 表示可以触发（运行中会在点击后弹确认先中断）。
    static func antigravityDesktopUnavailableReason(
        for session: DesktopSession,
        installedBundleIDs: Set<String>
    ) -> String? {
        guard session.runtime == .agy else { return "只有 Antigravity 会话能在 Antigravity 桌面版打开。" }
        guard installedBundleIDs.contains(SessionOpenTarget.antigravityDesktopBundleID) else {
            return "没有找到 Antigravity 桌面版。"
        }
        if session.holder == .agyDesktop {
            return "Antigravity 桌面版正在使用这条会话，请先在原窗口停止或等待结束后再试。"
        }
        if session.cwdMissing {
            return "这条会话的工作目录不存在，无法在 Antigravity 中续接。"
        }
        guard !session.cwd.isEmpty else {
            return "读不到这条会话的工作目录，无法在 Antigravity 中续接。"
        }
        if session.isActiveTurn, session.directInputDenied {
            return "这条会话当前只允许查看，无法中断正在运行的回合。"
        }
        return nil
    }

    /// 详情页在会话不支持任何打开目标时展示的说明。
    static func unsupportedHandoffDescription(for session: DesktopSession) -> String {
        if session.runtime == .agy {
            switch session.source {
            case .other:
                return "请在 Antigravity 桌面版中继续这条会话。桌面版会话暂不支持在终端打开。"
            case .unknown:
                return "无法确认这条 Antigravity 会话的来源，暂不支持在终端继续。"
            case .cli:
                break
            }
        }
        return "\(session.runtime.title) 目前支持在 Mac 查看会话信息。请在原 App 中继续对话。"
    }
}
