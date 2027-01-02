import SwiftUI

/// 首次引导的打开动作由所在页面处理。与 Sheet 共享展示和排序，各自保留导航生命周期。
struct WorkspaceSuggestionsView: View {
    @State private var openingProjectID: String?
    @State private var errorMessage: String?

    let projects: [AgentProject]
    let onOpen: (AgentProject) async -> WorkspaceOpenOutcome
    let onBrowseOther: () -> Void

    var body: some View {
        WorkspaceProjectPicker(
            projects: projects, opened: [], embedded: true,
            openingID: openingProjectID, errorMessage: errorMessage,
            onPick: { project, _ in open(project) }, onBrowse: onBrowseOther
        )
    }

    private func open(_ project: AgentProject) {
        guard openingProjectID == nil else { return }
        openingProjectID = project.id
        errorMessage = nil
        Task {
            let outcome = await onOpen(project)
            openingProjectID = nil
            if case .failed(let message) = outcome {
                errorMessage = OpenWorkspaceSheetModel.userFacingOpenFailure(message)
            }
        }
    }

    /// 隐去电脑上的用户名：降低视觉噪音，也避免屏幕共享时反复露出完整路径。
    /// 覆盖 macOS `/Users/<名>`、Linux `/home/<名>` 与 `/root`、Windows `<盘符>:\Users\<名>`。
    static func compactPath(_ path: String) -> String {
        if path.hasPrefix("/") {
            let components = path.split(separator: "/", omittingEmptySubsequences: true)
            let homeDepth: Int
            switch components.first {
            case "Users", "home": homeDepth = 2
            case "root": homeDepth = 1
            default: return path
            }
            guard components.count >= homeDepth else { return path }
            return homeRelativePath(components.dropFirst(homeDepth), separator: "/")
        }
        // Windows 路径两种分隔符都可能出现，盘符与 Users 不区分大小写。
        let components = path.split(whereSeparator: { $0 == "\\" || $0 == "/" })
        guard components.count >= 3,
              components[0].count == 2,
              components[0].first?.isLetter == true,
              components[0].last == ":",
              components[1].caseInsensitiveCompare("Users") == .orderedSame else {
            return path
        }
        return homeRelativePath(components.dropFirst(3), separator: path.contains("\\") ? "\\" : "/")
    }

    private static func homeRelativePath(_ components: ArraySlice<Substring>, separator: String) -> String {
        components.isEmpty ? "~" : "~" + separator + components.joined(separator: separator)
    }
}
