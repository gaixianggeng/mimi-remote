import SwiftUI

/// 单行文件胶囊（高度 34pt、触控区 44pt），供回合末尾与正文非图片文档复用。
struct FileReferenceCapsuleButton: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let reference: ConversationFileReference
    let isLoading: Bool
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        Button(action: action) {
            HStack(spacing: 6) {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: reference.documentSymbol)
                        .font(themeStore.uiFont(.caption, weight: .medium))
                        .foregroundStyle(tokens.secondaryText)
                        .frame(width: 14, height: 14)
                        .accessibilityHidden(true)
                }
                Text(verbatim: reference.name)
                    .font(themeStore.uiFont(.caption, weight: .medium))
                    .foregroundStyle(tokens.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 168, alignment: .leading)
            }
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(tokens.surface, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(tokens.groupRule, lineWidth: 1)
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(L10n.format("ui.preview_value", reference.name))
    }
}

/// 回合末尾默认收起的单行紧凑胶囊条（参考 Amp 样式）：
/// 改动文件收进一枚汇总胶囊，未改动的可预览产物紧跟其后一键直达 QuickLook。
struct TurnFilesCapsuleBar: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let summary: TurnFileChangesSummary
    let maxWidth: CGFloat
    let previewingPath: String?
    let previewError: String?
    let onOpenChangesSheet: () -> Void
    let onPreviewReference: (ConversationFileReference) -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    changesCapsule(tokens: tokens)
                    deliverableCapsules(tokens: tokens)
                }
            }
            .frame(maxWidth: maxWidth, alignment: .leading)

            if let previewError {
                Text(previewError)
                    .font(themeStore.uiFont(.caption2))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: maxWidth, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func changesCapsule(tokens: ThemeTokens) -> some View {
        let fileCount = summary.modifiedFiles.count
        let opensSheet = !summary.modifiedFiles.isEmpty || !summary.referencedFiles.isEmpty
        let countLabel = fileCount > 0
            ? L10n.plural("ui.turn_files_count", count: fileCount)
            : L10n.text("ui.view_file_changes")

        return Button(action: onOpenChangesSheet) {
            HStack(spacing: 6) {
                changeStatusDot(tokens: tokens)

                if summary.hasLineStats {
                    HStack(spacing: 4) {
                        if summary.totalAddedLines > 0 {
                            Text(verbatim: "+\(summary.totalAddedLines)")
                                .foregroundStyle(tokens.success)
                        }
                        if summary.totalRemovedLines > 0 {
                            Text(verbatim: "-\(summary.totalRemovedLines)")
                                .foregroundStyle(Color.red)
                        }
                    }
                    .font(themeStore.codeFont(.caption2, weight: .semibold))

                    Rectangle()
                        .fill(tokens.settingsRowSeparator)
                        .frame(width: 1, height: 13)
                }

                Text(countLabel)
                    .font(themeStore.uiFont(.caption, weight: .medium))
                    .foregroundStyle(summary.hasLineStats ? tokens.secondaryText : tokens.primaryText)
                    .lineLimit(1)

                Image(systemName: opensSheet ? "chevron.down" : "chevron.right")
                    .font(themeStore.uiFont(.caption2, weight: .semibold))
                    .foregroundStyle(tokens.tertiaryText)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(tokens.surface, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(tokens.groupRule, lineWidth: 1)
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(changesAccessibilityLabel(countLabel: countLabel))
        .accessibilityIdentifier("conversation.fileChanges.\(summary.changes.id)")
    }

    private func changeStatusDot(tokens: ThemeTokens) -> some View {
        ZStack {
            Circle()
                .stroke(tokens.accent, lineWidth: 1.8)
                .frame(width: 13, height: 13)
            Circle()
                .fill(tokens.accent)
                .frame(width: 4.5, height: 4.5)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func deliverableCapsules(tokens: ThemeTokens) -> some View {
        let refs = summary.referencedFiles
        if refs.count <= 2 {
            ForEach(refs) { reference in
                FileReferenceCapsuleButton(
                    reference: reference,
                    isLoading: previewingPath == reference.path,
                    isDisabled: previewingPath != nil,
                    action: { onPreviewReference(reference) }
                )
            }
        } else {
            Button(action: onOpenChangesSheet) {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(themeStore.uiFont(.caption, weight: .medium))
                        .foregroundStyle(tokens.secondaryText)
                        .accessibilityHidden(true)
                    Text(L10n.plural("ui.turn_files_artifacts_count", count: refs.count))
                        .font(themeStore.uiFont(.caption, weight: .medium))
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(themeStore.uiFont(.caption2, weight: .semibold))
                        .foregroundStyle(tokens.tertiaryText)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 11)
                .frame(height: 34)
                .background(tokens.surface, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(tokens.groupRule, lineWidth: 1)
                }
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.plural("ui.turn_files_artifacts_count", count: refs.count))
        }
    }

    private func changesAccessibilityLabel(countLabel: String) -> String {
        guard summary.hasLineStats else { return countLabel }
        return "\(countLabel), +\(summary.totalAddedLines) -\(summary.totalRemovedLines)"
    }
}
