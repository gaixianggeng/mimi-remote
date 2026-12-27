import QuickLook
import SwiftUI

struct TurnFilesSheetContext: Identifiable, Equatable {
    let summary: TurnFileChangesSummary
    let workspacePath: String?

    var id: String { summary.changes.id }
}

struct TurnFilesSheet: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let context: TurnFilesSheetContext
    let onLocateInProcess: (ConversationFileChanges) -> Void

    @State private var previewURL: URL?
    @State private var previewingPath: String?
    @State private var previewError: String?

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !context.summary.modifiedFiles.isEmpty {
                            modifiedFilesCard(tokens: tokens)
                        }
                        if !context.summary.referencedFiles.isEmpty {
                            referencedFilesSection(tokens: tokens)
                        }
                        if let previewError {
                            Text(previewError)
                                .font(themeStore.uiFont(.caption2))
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(14)
                }

                footerBar(tokens: tokens)
            }
            .background(tokens.background)
            .navigationTitle(L10n.text("ui.turn_files_sheet_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button {
                            let changes = context.summary.changes
                            dismiss()
                            onLocateInProcess(changes)
                        } label: {
                            Label(L10n.text("ui.turn_files_locate_in_process"), systemImage: "list.bullet.indent")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(tokens.secondaryText)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.text("ui.done")) { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .quickLookPreview($previewURL)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func modifiedFilesCard(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L10n.plural("ui.turn_files_count", count: context.summary.modifiedFiles.count))
                    .font(themeStore.uiFont(.caption, weight: .semibold))
                    .foregroundStyle(tokens.secondaryText)
                if context.summary.hasLineStats {
                    HStack(spacing: 5) {
                        if context.summary.totalAddedLines > 0 {
                            Text(verbatim: "+\(context.summary.totalAddedLines)")
                                .foregroundStyle(tokens.success)
                        }
                        if context.summary.totalRemovedLines > 0 {
                            Text(verbatim: "-\(context.summary.totalRemovedLines)")
                                .foregroundStyle(Color.red)
                        }
                    }
                    .font(themeStore.codeFont(.caption2, weight: .semibold))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 2)

            VStack(spacing: 0) {
                ForEach(Array(context.summary.modifiedFiles.enumerated()), id: \.element.id) { index, file in
                    NavigationLink {
                        TurnFileDiffDetailView(
                            files: context.summary.modifiedFiles,
                            initialIndex: index,
                            workspacePath: context.workspacePath
                        )
                    } label: {
                        modifiedFileRow(file: file, tokens: tokens)
                    }
                    .buttonStyle(.plain)

                    if index < context.summary.modifiedFiles.count - 1 {
                        Rectangle()
                            .fill(tokens.settingsRowSeparator)
                            .frame(height: 1)
                    }
                }
            }
            .background(tokens.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(tokens.groupRule, lineWidth: 1)
            }
        }
    }

    private func modifiedFileRow(file: TurnFileChangeItem, tokens: ThemeTokens) -> some View {
        HStack(spacing: 10) {
            TurnFileKindBadge(kind: file.kind)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: file.displayName)
                    .font(themeStore.uiFont(.subheadline, weight: .medium))
                    .foregroundStyle(tokens.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(file.displayDirectory ?? L10n.text("ui.turn_files_repo_root"))
                    .font(themeStore.codeFont(.caption2))
                    .foregroundStyle(tokens.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if file.addedLines > 0 || file.removedLines > 0 {
                    HStack(spacing: 4) {
                        if file.addedLines > 0 {
                            Text(verbatim: "+\(file.addedLines)")
                                .foregroundStyle(tokens.success)
                        }
                        if file.removedLines > 0 {
                            Text(verbatim: "-\(file.removedLines)")
                                .foregroundStyle(Color.red)
                        }
                    }
                    .font(themeStore.codeFont(.caption2, weight: .semibold))
                }
                Image(systemName: "chevron.right")
                    .font(themeStore.uiFont(.caption2, weight: .semibold))
                    .foregroundStyle(tokens.tertiaryText)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }

    private func referencedFilesSection(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("ui.turn_files_artifacts_section"))
                .font(themeStore.uiFont(.caption, weight: .semibold))
                .foregroundStyle(tokens.secondaryText)
                .padding(.horizontal, 2)

            VStack(spacing: 0) {
                ForEach(Array(context.summary.referencedFiles.enumerated()), id: \.element.id) { index, reference in
                    Button {
                        Task { await preview(path: reference.path) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: reference.documentSymbol)
                                .font(themeStore.uiFont(.caption, weight: .semibold))
                                .foregroundStyle(tokens.secondaryText)
                                .frame(width: 22, height: 22)
                                .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: reference.name)
                                    .font(themeStore.uiFont(.subheadline, weight: .medium))
                                    .foregroundStyle(tokens.primaryText)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(verbatim: TurnFileChangesSummary.displayDirectory(for: reference.path) ?? reference.path)
                                    .font(themeStore.codeFont(.caption2))
                                    .foregroundStyle(tokens.secondaryText)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            if previewingPath == reference.path {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "chevron.right")
                                    .font(themeStore.uiFont(.caption2, weight: .semibold))
                                    .foregroundStyle(tokens.tertiaryText)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(previewingPath != nil)

                    if index < context.summary.referencedFiles.count - 1 {
                        Rectangle()
                            .fill(tokens.settingsRowSeparator)
                            .frame(height: 1)
                    }
                }
            }
            .background(tokens.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(tokens.groupRule, lineWidth: 1)
            }
        }
    }

    private func footerBar(tokens: ThemeTokens) -> some View {
        HStack(spacing: 10) {
            Text(L10n.plural("ui.turn_files_count", count: context.summary.modifiedFiles.count))
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.secondaryText)
            Spacer(minLength: 0)
            NavigationLink {
                DiffPanelView(workspacePath: context.workspacePath)
                    .navigationTitle(L10n.text("ui.git_changes"))
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                Text(L10n.text("ui.turn_files_open_git_panel"))
                    .font(themeStore.uiFont(.caption, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .background(tokens.elevatedSurface, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(tokens.groupRule, lineWidth: 1)
                    }
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(tokens.surface)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(tokens.settingsRowSeparator)
                .frame(height: 1)
        }
    }

    @MainActor
    private func preview(path: String) async {
        guard previewingPath == nil else { return }
        previewingPath = path
        previewError = nil
        defer {
            if previewingPath == path { previewingPath = nil }
        }
        do {
            previewURL = try await sessionStore.previewFile(path: path)
        } catch {
            previewError = FilePreviewErrorPresentation.message(for: error)
        }
    }
}

private struct TurnFileKindBadge: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let kind: ConversationFileChangeKind

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let foreground: Color = switch kind {
        case .add: tokens.success
        case .update: tokens.accent
        case .delete: .red
        case .move: tokens.warning
        }

        Text(verbatim: kind.badgeText)
            .font(themeStore.codeFont(.caption2, weight: .bold))
            .foregroundStyle(foreground)
            .frame(width: 22, height: 22)
            .background(foreground.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct TurnFileDiffDetailView: View {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    let files: [TurnFileChangeItem]
    let workspacePath: String?
    @State private var selectedIndex: Int
    @State private var previewURL: URL?
    @State private var isLoadingPreview = false
    @State private var previewError: String?

    init(files: [TurnFileChangeItem], initialIndex: Int, workspacePath: String?) {
        self.files = files
        self.workspacePath = workspacePath
        let clamped = files.isEmpty ? 0 : min(max(0, initialIndex), files.count - 1)
        _selectedIndex = State(initialValue: clamped)
    }

    private var currentFile: TurnFileChangeItem? {
        guard files.indices.contains(selectedIndex) else { return nil }
        return files[selectedIndex]
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Group {
            if let file = currentFile {
                GeometryReader { proxy in
                    let minHunkWidth = max(0, proxy.size.width - 24)
                    VStack(spacing: 0) {
                        subHeader(file: file, tokens: tokens)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                if let previewError {
                                    Text(previewError)
                                        .font(themeStore.uiFont(.caption2))
                                        .foregroundStyle(.red)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                diffContent(file: file, minHunkWidth: minHunkWidth, tokens: tokens)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .background(tokens.background)
                .navigationTitle(file.displayName)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .quickLookPreview($previewURL)
    }

    private func subHeader(file: TurnFileChangeItem, tokens: ThemeTokens) -> some View {
        let canPreview = file.isPreviewable && file.previewPath != nil
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TurnFileKindBadge(kind: file.kind)
                Text(verbatim: file.path)
                    .font(themeStore.codeFont(.caption2))
                    .foregroundStyle(tokens.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if file.addedLines > 0 || file.removedLines > 0 {
                    HStack(spacing: 4) {
                        if file.addedLines > 0 {
                            Text(verbatim: "+\(file.addedLines)")
                                .foregroundStyle(tokens.success)
                        }
                        if file.removedLines > 0 {
                            Text(verbatim: "-\(file.removedLines)")
                                .foregroundStyle(Color.red)
                        }
                    }
                    .font(themeStore.codeFont(.caption2, weight: .semibold))
                }
            }

            if canPreview || files.count > 1 {
                HStack(spacing: 8) {
                    if canPreview, let previewPath = file.previewPath {
                        Button {
                            Task { await openPreview(path: previewPath) }
                        } label: {
                            HStack(spacing: 5) {
                                if isLoadingPreview {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "doc.viewfinder")
                                }
                                Text(L10n.text("ui.turn_files_preview_original"))
                            }
                            .font(themeStore.uiFont(.caption, weight: .medium))
                            .foregroundStyle(tokens.primaryText)
                            .padding(.horizontal, 10)
                            .frame(height: 30)
                            .background(tokens.elevatedSurface, in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(tokens.groupRule, lineWidth: 1)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(isLoadingPreview)
                    }

                    Spacer(minLength: 0)

                    if files.count > 1 {
                        HStack(spacing: 6) {
                            pagerButton(systemImage: "chevron.left", label: L10n.text("ui.turn_files_previous_file"), disabled: selectedIndex <= 0, tokens: tokens) {
                                selectedIndex = max(0, selectedIndex - 1)
                                previewError = nil
                            }
                            Text(verbatim: "\(selectedIndex + 1) / \(files.count)")
                                .font(themeStore.codeFont(.caption2))
                                .foregroundStyle(tokens.secondaryText)
                            pagerButton(systemImage: "chevron.right", label: L10n.text("ui.turn_files_next_file"), disabled: selectedIndex >= files.count - 1, tokens: tokens) {
                                selectedIndex = min(files.count - 1, selectedIndex + 1)
                                previewError = nil
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(tokens.surface)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(tokens.settingsRowSeparator)
                .frame(height: 1)
        }
    }

    private func pagerButton(
        systemImage: String,
        label: String,
        disabled: Bool,
        tokens: ThemeTokens,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(themeStore.uiFont(.caption2, weight: .semibold))
                .foregroundStyle(disabled ? tokens.tertiaryText : tokens.primaryText)
                .frame(width: 28, height: 28)
                .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(tokens.groupRule, lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private func diffContent(file: TurnFileChangeItem, minHunkWidth: CGFloat, tokens: ThemeTokens) -> some View {
        let hunks = file.diff.map(ParsedUnifiedDiffHunk.parse) ?? []
        if !hunks.isEmpty {
            ForEach(hunks) { hunk in
                VStack(alignment: .leading, spacing: 0) {
                    if !hunk.header.isEmpty {
                        Text(verbatim: hunk.header)
                            .font(themeStore.codeFont(.caption2))
                            .foregroundStyle(tokens.secondaryText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(tokens.elevatedSurface)
                            .overlay(alignment: .bottom) {
                                Rectangle().fill(tokens.settingsRowSeparator).frame(height: 1)
                            }
                    }
                    ScrollView(.horizontal, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(hunk.lines) { line in
                                diffLineView(line: line, tokens: tokens)
                            }
                        }
                        .frame(minWidth: minHunkWidth, alignment: .leading)
                        .padding(.vertical, 4)
                    }
                    .textSelection(.enabled)
                }
                .background(tokens.surface)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(tokens.groupRule, lineWidth: 1)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("ui.turn_files_no_inline_diff"))
                    .font(themeStore.uiFont(.caption))
                    .foregroundStyle(tokens.secondaryText)
                HStack(spacing: 10) {
                    if let historyOutputID = file.historyOutputID {
                        Button {
                            Task { await openHistoryOutput(id: historyOutputID) }
                        } label: {
                            Label(L10n.text("ui.open_full_output"), systemImage: "doc.text.magnifyingglass")
                                .font(themeStore.uiFont(.caption, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isLoadingPreview)
                    }
                    NavigationLink {
                        DiffPanelView(workspacePath: workspacePath)
                            .navigationTitle(L10n.text("ui.git_changes"))
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Text(L10n.text("ui.turn_files_open_git_panel"))
                            .font(themeStore.uiFont(.caption, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tokens.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tokens.groupRule, lineWidth: 1)
            }
        }
    }

    private func diffLineView(line: ParsedUnifiedDiffLine, tokens: ThemeTokens) -> some View {
        let rowBackground: Color = switch line.kind {
        case .addition: tokens.success.opacity(0.14)
        case .deletion: Color.red.opacity(0.13)
        case .context, .meta: .clear
        }
        let accentColor: Color = switch line.kind {
        case .addition: tokens.success
        case .deletion: .red
        case .context, .meta: tokens.tertiaryText
        }

        return HStack(spacing: 0) {
            Text(verbatim: line.lineNumber.map(String.init) ?? "")
                .foregroundStyle(accentColor)
                .frame(width: 38, alignment: .trailing)
                .padding(.trailing, 6)
            Text(verbatim: line.sign)
                .foregroundStyle(accentColor)
                .fontWeight(.semibold)
                .frame(width: 14, alignment: .center)
            Text(verbatim: line.text)
                .foregroundStyle(tokens.primaryText)
                .padding(.trailing, 12)
        }
        .font(themeStore.codeFont(.caption2))
        .padding(.vertical, 1.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackground)
    }

    @MainActor
    private func openPreview(path: String) async {
        guard !isLoadingPreview else { return }
        isLoadingPreview = true
        previewError = nil
        defer { isLoadingPreview = false }
        do {
            previewURL = try await sessionStore.previewFile(path: path)
        } catch {
            previewError = FilePreviewErrorPresentation.message(for: error)
        }
    }

    @MainActor
    private func openHistoryOutput(id: String) async {
        guard !isLoadingPreview else { return }
        isLoadingPreview = true
        previewError = nil
        defer { isLoadingPreview = false }
        do {
            previewURL = try await sessionStore.previewHistoryOutput(id: id)
        } catch {
            previewError = UserFacingError(error, context: .historyOutput).message
        }
    }
}
