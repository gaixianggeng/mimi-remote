import SwiftUI

/// 路径属于远端主机。POSIX 保留大小写与合法的反斜杠，Windows 单独统一盘符与分隔符。
enum PickerPath {
    static func isWindows(_ path: String) -> Bool {
        path.hasPrefix("\\\\") || (path.first?.isLetter == true && path.dropFirst().first == ":")
    }

    static func key(_ path: String) -> String {
        guard isWindows(path) else { return WorkspacePathIdentity.normalizedPath(path) }
        var normalized = path.replacingOccurrences(of: "\\", with: "/")
        if normalized.hasPrefix("//?/") { normalized.removeFirst(4) }
        var components: [Substring] = []
        for part in normalized.lowercased().split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                if components.count > 1 { components.removeLast() }
            } else {
                components.append(part)
            }
        }
        return components.joined(separator: "/")
    }

    static func contains(_ root: String, _ child: String) -> Bool {
        let prefix = key(root)
        let path = key(child)
        return path == prefix || path.hasPrefix(prefix.hasSuffix("/") ? prefix : prefix + "/")
    }

    static func rootLabel(_ root: DirectoryRoot) -> String {
        let compact = WorkspaceSuggestionsView.compactPath(root.path)
        guard compact.count > 26 else { return compact }
        let separator = isWindows(compact) && compact.contains("\\") ? "\\" : "/"
        let parts = compact.split(separator: Character(separator))
        guard parts.count > 2 else { return compact }
        let prefix = compact.hasPrefix("/") ? "" : String(parts[0])
        return prefix + separator + "…" + separator + parts.suffix(2).joined(separator: separator)
    }

    static func root(for path: String, in roots: [DirectoryRoot]) -> String? {
        roots.map(\.path).filter { contains($0, path) }.max { key($0).count < key($1).count }
    }

    struct Crumb: Identifiable {
        let name: String
        let path: String
        var id: String { path }
    }

    static func crumbs(_ path: String) -> [Crumb] {
        guard !path.isEmpty else { return [] }
        let windows = isWindows(path)
        let separator = windows && path.contains("\\") ? "\\" : "/"
        var parts = path.split { $0 == "/" || (windows && $0 == "\\") }[...]
        var current = ""
        var result: [Crumb] = []
        if windows, let drive = parts.popFirst() {
            current = (path.hasPrefix("\\\\") ? "\\\\" : "") + drive + separator
            result.append(Crumb(name: current, path: current))
        } else if path.hasPrefix("/") {
            current = "/"
            result.append(Crumb(name: current, path: current))
        }
        for part in parts {
            if !current.hasSuffix(separator) { current += separator }
            current += part
            result.append(Crumb(name: String(part), path: current))
        }
        return result
    }
}

struct WorkspacePickerSections {
    let recent: [AgentProject]
    let others: [AgentProject]

    init(projects: [AgentProject], query: String) {
        let ids = Set(projects.map(\.id))
        // 先判定父子与归并关系，再搜索；搜索结果变少时不会把根目录重新当成项目。
        let candidates = projects.filter { project in
            guard let main = project.worktreeOfProjectID else { return true }
            return main == project.id || !ids.contains(main)
        }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = candidates.filter { project in
            if project.isScanRoot == true && project.isGitRepo != true && project.lastSessionAt == nil &&
                candidates.contains(where: {
                    $0.id != project.id && PickerPath.contains(project.path, $0.path)
                }) { return false }
            return text.isEmpty || project.name.localizedStandardContains(text)
                || project.path.localizedStandardContains(text)
                || WorkspaceSuggestionsView.compactPath(project.path).localizedStandardContains(text)
                || project.sessionSources?.contains(where: { $0.localizedStandardContains(text) }) == true
        }
        recent = visible.filter { $0.lastSessionAt != nil }.sorted {
            let left = $0.lastSessionAt ?? .distantPast
            let right = $1.lastSessionAt ?? .distantPast
            return left == right ? Self.byName($0, $1) : left > right
        }
        others = visible.filter { $0.lastSessionAt == nil }.sorted {
            let git = $0.isGitRepo == true
            if git != ($1.isGitRepo == true) { return git }
            let left = $0.modifiedAt ?? .distantPast
            let right = $1.modifiedAt ?? .distantPast
            return left == right ? Self.byName($0, $1) : left > right
        }
    }

    private static func byName(_ lhs: AgentProject, _ rhs: AgentProject) -> Bool {
        let order = lhs.name.localizedStandardCompare(rhs.name)
        return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
    }

    static func opened(_ project: AgentProject, in opened: [AgentProject]) -> AgentProject? {
        guard !opened.isEmpty else { return nil }
        let key = PickerPath.key(project.canonicalPath ?? project.path)
        let alias = PickerPath.key(project.path)
        return opened.first {
            let openedKey = PickerPath.key($0.path)
            return openedKey == key || openedKey == alias
        }
    }
}

/// 仅选择器订阅项目列表；进入浏览页后，后台轮询不会重建路径输入框。
struct WorkspaceSheetPicker: View {
    @EnvironmentObject private var store: SessionStore
    let openingID: String?
    let errorMessage: String?
    let onPick: (AgentProject, AgentProject?) -> Void
    let onBrowse: () -> Void

    var body: some View {
        ScrollView {
            WorkspaceProjectPicker(
                projects: store.projects, opened: store.sidebarProjects, embedded: false,
                openingID: openingID, errorMessage: errorMessage, onPick: onPick, onBrowse: onBrowse
            )
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .task {
            // 重开项目选择器时拉取最新活跃会话与目录状态；失败静默保留当前缓存，不中断页面。
            try? await store.refreshWorkspaceCatalog()
        }
    }
}

struct WorkspaceProjectPicker: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore
    @State private var query = ""
    let projects: [AgentProject]
    let opened: [AgentProject]
    let embedded: Bool
    let openingID: String?
    let errorMessage: String?
    let onPick: (AgentProject, AgentProject?) -> Void
    let onBrowse: () -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let sections = WorkspacePickerSections(projects: projects, query: query)
        VStack(alignment: .leading, spacing: 0) {
            search(tokens)
            if embedded && query.isEmpty {
                Text(L10n.text("ui.project_picker_intro"))
                    .font(themeStore.uiFont(.subheadline))
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(themeStore.uiFont(.footnote))
                    .foregroundStyle(tokens.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
                    .accessibilityIdentifier("workspace.suggestions.error")
            }
            if !sections.recent.isEmpty {
                section("ui.project_picker_recent", projects: sections.recent, tokens: tokens)
            }
            if !sections.others.isEmpty {
                section(sections.recent.isEmpty ? "ui.projects_on_this_computer" : "ui.project_picker_other",
                        projects: sections.others, tokens: tokens)
            } else if sections.recent.isEmpty {
                Text(L10n.text(query.isEmpty ? "ui.project_picker_empty" : "ui.project_picker_no_results"))
                    .font(themeStore.uiFont(.subheadline))
                    .foregroundStyle(tokens.secondaryText)
                    .padding(.vertical, 20)
            }
            Button(action: onBrowse) {
                HStack(spacing: 12) {
                    icon("folder.badge.plus", color: tokens.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L10n.text("ui.project_picker_browse"))
                            .font(themeStore.uiFont(.body))
                            .foregroundStyle(tokens.primaryText)
                        Text(L10n.text("ui.project_picker_browse_hint"))
                            .font(themeStore.uiFont(.footnote))
                            .foregroundStyle(tokens.secondaryText)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(themeStore.uiFont(size: 13, weight: .semibold))
                        .foregroundStyle(tokens.tertiaryText)
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 12)
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(openingID != nil)
            .accessibilityIdentifier("workspace.suggestions.browse")

            Text(L10n.text("ui.project_picker_scope"))
                .font(themeStore.uiFont(.footnote))
                .foregroundStyle(tokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
                .accessibilityIdentifier("workspace.suggestions.footer")
        }
        .frame(maxWidth: 560, alignment: .leading)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.suggestions")
    }

    private func search(_ tokens: ThemeTokens) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(tokens.secondaryText)
            TextField(L10n.text("ui.project_picker_search"), text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("workspace.suggestions.search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(tokens.secondaryText)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("ui.clear_search"))
            }
        }
        .font(themeStore.uiFont(.subheadline))
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(tokens.searchFieldBackground, in: RoundedRectangle(cornerRadius: 12))
    }

    private func section(_ title: String, projects: [AgentProject], tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L10n.text(title))
                .pageSectionHeaderStyle()
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 20)
                .padding(.bottom, 4)
            ForEach(projects) { project in
                let existing = WorkspacePickerSections.opened(project, in: opened)
                Button {
                    onPick(project, existing)
                } label: {
                    HStack(spacing: 12) {
                        icon(project.lastSessionAt == nil ? "folder" : "folder.fill",
                             color: project.lastSessionAt == nil ? tokens.settingsIconTint : tokens.accent)
                        details(project, tokens: tokens)
                        Spacer(minLength: 4)
                        if openingID == project.id {
                            ProgressView().controlSize(.small)
                        } else if existing != nil {
                            Label(L10n.text("ui.project_picker_opened"), systemImage: "checkmark")
                                .font(themeStore.uiFont(.footnote))
                                .foregroundStyle(tokens.success)
                                .fixedSize(horizontal: true, vertical: false)
                        } else {
                            Text(L10n.text("ui.open"))
                                .font(themeStore.uiFont(.subheadline))
                                .foregroundStyle(tokens.accent)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(tokens.accentSoft, in: Capsule())
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(.vertical, 10)
                    .frame(minHeight: 60)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(openingID != nil)
                .accessibilityIdentifier("workspace.suggestion.\(project.id)")
                Divider().overlay(tokens.settingsRowSeparator).padding(.leading, 36)
            }
        }
    }

    private func details(_ project: AgentProject, tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(project.name)
                .font(themeStore.uiFont(.body))
                .foregroundStyle(tokens.primaryText)
                .lineLimit(1)
            Text(WorkspaceSuggestionsView.compactPath(project.path))
                .font(themeStore.uiFont(.footnote))
                .foregroundStyle(tokens.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            if let at = project.lastSessionAt {
                let sources = (project.sessionSources ?? []).map { $0.capitalized }.joined(separator: " / ")
                HStack(spacing: 4) {
                    Text(at, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                    if !sources.isEmpty { Text(verbatim: "· " + sources) }
                }
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.secondaryText)
            }
            if let count = project.foldedWorktreeCount, count > 0 {
                Text(L10n.plural("ui.project_picker_folded_count", count: count))
                    .font(themeStore.uiFont(.caption))
                    .foregroundStyle(tokens.secondaryText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(tokens.sidebarHoverFill, in: Capsule())
            }
        }
    }

    private func icon(_ name: String, color: Color) -> some View {
        Image(systemName: name)
            .font(themeStore.uiFont(size: 17))
            .foregroundStyle(color)
            .frame(width: 24)
            .accessibilityHidden(true)
    }
}

struct WorkspaceBrowseRoots: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeStore: ThemeStore
    @ObservedObject var model: OpenWorkspaceSheetModel

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        VStack(alignment: .leading, spacing: 2) {
            Text(L10n.text("ui.project_picker_roots"))
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.secondaryText)
                .padding(.horizontal, 16)
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.browseRoots) { root in
                        let selected = model.browseRootPath.map { PickerPath.key($0) == PickerPath.key(root.path) } ?? false
                        Button {
                            Task { await model.browse(to: root.path) }
                        } label: {
                            Text(PickerPath.rootLabel(root))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 176)
                                .font(themeStore.uiFont(.subheadline))
                                .foregroundStyle(selected ? tokens.accent : tokens.secondaryText)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(selected ? tokens.accentSoft : tokens.sidebarHoverFill, in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(model.isOpening)
                        .accessibilityLabel(WorkspaceSuggestionsView.compactPath(root.path))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("workspace.open.root.\(root.path)")
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .padding(.top, 8)
    }
}
