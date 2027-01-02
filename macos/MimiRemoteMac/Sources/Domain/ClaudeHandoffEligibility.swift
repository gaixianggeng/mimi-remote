import Foundation

/// 描述本次 Claude 执行环境。即使没有发现第三方端点，也不能据此认定桌面版已登录。
enum ClaudeProvider: String, Sendable {
    case officialCandidate, customEndpoint, thirdPartyProvider, unknown
}

enum ClaudeDesktopAvailability: Equatable, Sendable {
    case available
    case notInstalled
    case unsupportedVersion
    case invalidHandler
    case disabledByPolicy

    var reason: String? {
        switch self {
        case .available: nil
        case .notInstalled: "未安装，请在终端继续。"
        case .unsupportedVersion: "版本过旧或无法识别，请更新 Claude 桌面版。"
        case .invalidHandler: "链接未关联 Claude 桌面版，请在终端继续。"
        case .disabledByPolicy: "管理策略已停用深链，请在终端继续。"
        }
    }
}

enum ClaudeHandoffEligibility {
    static func isValidSessionID(_ id: String) -> Bool {
        guard id.utf8.count == 36, let uuid = UUID(uuidString: id) else { return false }
        return withUnsafeBytes(of: uuid.uuid) { $0.contains(where: { $0 != 0 }) }
    }

    /// 列表先给出可解释的原因。回合是否真正由 Mimi 托管、可否中断要由交接前的实时读取核实。
    static func unavailableReason(
        for session: DesktopSession,
        target: SessionOpenTarget,
        desktop: ClaudeDesktopAvailability = .notInstalled
    ) -> String? {
        guard session.runtime == .claude else { return "只有 Claude 会话能在 Claude 桌面版打开。" }
        guard isValidSessionID(session.threadID) else { return "Claude 会话 ID 无效，请刷新后重试。" }
        guard !session.cwdMissing, session.cwd.hasPrefix("/"), !session.cwd.contains("\0") else {
            return "工作目录缺失或无效，请恢复目录后重试。"
        }
        switch session.holder {
        case .claudeDesktop: return "Claude 桌面版正在使用这条会话。"
        case .claudeTerminal: return "这条会话已经在终端里打开。"
        case .some: return "电脑上另一个 Claude 正在使用这条会话。"
        case nil: break
        }
        guard !session.directInputDenied else { return "这条 Claude 会话当前只允许查看。" }
        if case .terminal = target { return nil }
        guard target == .claudeDesktop else { return "无效的 Claude 打开方式。" }
        if let reason = desktop.reason { return reason }
        if session.claudeProvider == .customEndpoint || session.claudeProvider == .thirdPartyProvider {
            return "第三方模型服务可能不兼容，请在终端继续。"
        }
        guard let visible = session.claudeDesktopHistoryVisible else {
            return "无法核实历史记录，请更新 Mimi 服务。"
        }
        return visible ? nil : "无法共享原会话记录，请在终端继续。"
    }
}
