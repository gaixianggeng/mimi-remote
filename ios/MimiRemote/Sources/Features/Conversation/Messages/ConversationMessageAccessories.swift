import SwiftUI
import UIKit

/// 相邻的图片共用网格；文档穿插在图片之间时，保持回复里的阅读顺序。
struct FileReferenceGroup: Identifiable {
    let id: String
    let containsImages: Bool
    private(set) var references: [ConversationFileReference]

    static func ordered(_ references: [ConversationFileReference]) -> [Self] {
        var groups: [Self] = []
        for reference in references {
            let isImage = ConversationFileReferenceDetector.isImagePath(reference.path)
            if groups.last?.containsImages == isImage {
                groups[groups.count - 1].references.append(reference)
            } else {
                groups.append(Self(id: reference.path, containsImages: isImage, references: [reference]))
            }
        }
        return groups
    }
}

extension ConversationFileReference {
    var documentSymbol: String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "md", "txt", "rtf", "log", "doc", "docx", "pages": "doc.text"
        case "pdf": "doc.richtext"
        case "csv", "xls", "xlsx", "numbers": "tablecells"
        case "ppt", "pptx": "rectangle.on.rectangle"
        case "html": "globe"
        case "json", "yaml", "yml": "chevron.left.forwardslash.chevron.right"
        case "zip": "doc.zipper"
        default: "doc"
        }
    }
}

struct FileReferencePreviewStrip: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let references: [ConversationFileReference]
    let imageGallery: ConversationImageGalleryContext
    let style: MarkdownStyle
    let availableWidth: CGFloat
    let previewingPath: String?
    let previewError: String?
    let onPreview: (ConversationFileReference) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(FileReferenceGroup.ordered(references)) { group in
                if group.containsImages {
                    imageGroup(group.references)
                } else {
                    ForEach(group.references) { reference in
                        documentButton(reference)
                    }
                }
            }

            if let previewError {
                Text(previewError)
                    .font(themeStore.uiFont(.caption2))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func imageGroup(_ images: [ConversationFileReference]) -> some View {
        if images.count == 1, let reference = images.first {
            imageTile(reference, isSingle: true)
        } else {
            let columns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .topLeading),
                                count: dynamicTypeSize.isAccessibilitySize ? 1 : 2)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                ForEach(images) { reference in
                    imageTile(reference, isSingle: false)
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
        }
    }

    private func imageTile(_ reference: ConversationFileReference, isSingle: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ConversationImagePreview(
                source: .localPath(reference.path),
                title: reference.name,
                style: style,
                maxHeight: isSingle ? 240 : 148,
                showsCaption: false,
                fillsAvailableWidth: !isSingle,
                contentAlignment: isSingle ? .leading : .topLeading,
                contentSizedMaxWidth: isSingle ? min(availableWidth, 360) : nil,
                galleryPresentationOverride: imageGallery.presentation(forFilePath: reference.path)
            )
            // 缩略图可能仍在加载或因旧版主机而失败，文件名始终可以直接打开原预览。
            Button {
                onPreview(reference)
            } label: {
                Text(verbatim: reference.name)
                    .font(style.captionFont)
                    .foregroundStyle(style.secondaryColor)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .truncationMode(.middle)
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.format("ui.preview_value", reference.name))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: reference.name))
    }

    private func documentButton(_ reference: ConversationFileReference) -> some View {
        let tokens = themeStore.tokens(for: colorScheme)
        return Button {
            onPreview(reference)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: reference.documentSymbol)
                    .font(themeStore.uiFont(.body, weight: .medium))
                    .foregroundStyle(tokens.accent)
                    .frame(width: 30, height: 30)
                    .background(tokens.selectionFill, in: RoundedRectangle(cornerRadius: 7))
                    .accessibilityHidden(true)
                Text(verbatim: reference.name)
                    .font(themeStore.uiFont(.subheadline, weight: .medium))
                    .foregroundStyle(tokens.primaryText)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if previewingPath == reference.path {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "chevron.right")
                        .font(themeStore.uiFont(.caption2, weight: .semibold))
                        .foregroundStyle(tokens.secondaryText)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(tokens.border, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .frame(maxWidth: 420, alignment: .leading)
        .buttonStyle(.plain)
        .disabled(previewingPath != nil)
        .accessibilityLabel(L10n.format("ui.preview_value", reference.name))
    }
}

struct SystemNotice: View {
    @ScaledMetric(relativeTo: .footnote) private var noticeSize: CGFloat = 14
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let message: ConversationMessage
    let layout: ConversationLayout

    var body: some View {
        noticeSurface
            .contentShape(.interaction, RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 16, style: .continuous))
            .messageContextMenu(for: message)
            .frame(maxWidth: layout.systemMaxWidth)
    }

    private var noticeSurface: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        return VStack(alignment: .trailing, spacing: 3) {
            Text(message.content)
                .font(themeStore.uiFont(size: noticeSize))
                .foregroundStyle(tokens.conversationSecondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            MessageTimestampCaption(text: message.timestampCaptionText, isFallback: message.isTimestampFallback)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(tokens.systemBubble, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

struct RuntimeSummaryCard: View {
    var typography = ConversationTypography()
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var isRetryingClaudeAuthentication = false
    let message: ConversationMessage
    let layout: ConversationLayout

    var body: some View {
        cardSurface
            .contentShape(.interaction, RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 8, style: .continuous))
            .messageContextMenu(for: message)
            .frame(maxWidth: cardMaxWidth, alignment: .leading)
    }

    private var cardSurface: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbolName)
                .font(themeStore.uiFont(.caption, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 16, height: 18)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(themeStore.uiFont(.caption, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                contentView
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    MessageTimestampCaption(text: message.timestampCaptionText, isFallback: message.isTimestampFallback)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 1)
        }
    }

    @ViewBuilder
    private var contentView: some View {
        if let payload = message.activityPayload {
            activityContent(payload)
        } else if message.kind == .plan {
            planMarkdownContent
        } else if message.kind == .error {
            RuntimeErrorCardContent(
                content: message.content,
                font: themeStore.uiFont(.caption),
                foreground: tokens.secondaryText
            )
            .id(message.renderFingerprint)
        } else if message.kind == .reasoningSummary || message.kind == .commandSummary || message.kind == .fileChangeSummary {
            ConversationFoldableOutputView(
                text: message.content,
                kind: ConversationOutputFoldingPolicy.kind(for: message, text: message.content),
                font: message.kind == .reasoningSummary
                    ? themeStore.uiFont(.caption)
                    : themeStore.uiFont(.caption2).monospaced(),
                foreground: tokens.secondaryText,
                accessibilityIDPrefix: "conversation.runtimeSummary.content"
            )
        } else {
            Text(message.content)
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.secondaryText)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func activityContent(_ payload: ConversationActivityPayload) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if payload.isClaudeAuthenticationRecovery {
                Text(payload.subtitle ?? ClaudeAuthenticationRecovery.recoveryMessage)
                    .font(themeStore.uiFont(.caption))
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    claudeAuthenticationActions(stacked: false)
                    claudeAuthenticationActions(stacked: true)
                }
                .padding(.top, 3)
            } else if payload.category == .plan {
                planMarkdownContent
            } else if payload.category == .thinking, let subtitle = payload.subtitle {
                ConversationFoldableOutputView(
                    text: subtitle,
                    kind: .reasoning,
                    font: themeStore.uiFont(.caption),
                    foreground: tokens.secondaryText,
                    accessibilityIDPrefix: "conversation.runtimeSummary.reasoning"
                )
            } else {
                if let command = payload.command {
                    activityDetailRow(L10n.text("ui.command"), value: command, monospaced: true)
                }
                if let cwd = payload.cwd {
                    activityDetailRow(L10n.text("ui.directory"), value: cwd, monospaced: true)
                }
                if !payload.filePaths.isEmpty {
                    activityDetailRow(L10n.text("ui.file"), value: payload.filePaths.prefix(5).joined(separator: ", "), monospaced: true)
                }
                if let toolName = payload.toolName, payload.category == .toolCall {
                    activityDetailRow(L10n.text("ui.tools"), value: toolName, monospaced: true)
                }
                let statusText = [payload.displayStatusText.map { L10n.format("ui.status_value", $0) }, payload.exitCode.map { L10n.format("ui.exit_code_value", $0) }]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                if !statusText.isEmpty {
                    Text(statusText)
                        .font(themeStore.uiFont(.caption2, weight: .medium))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                }
                if let output = payload.outputPreview {
                    ConversationFoldableOutputView(
                        text: output,
                        kind: ConversationOutputFoldingPolicy.kind(for: message, text: output),
                        font: themeStore.uiFont(.caption2).monospaced(),
                        foreground: tokens.secondaryText,
                        accessibilityIDPrefix: "conversation.runtimeSummary.output"
                    )
                    .padding(.top, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func claudeAuthenticationActions(stacked: Bool) -> some View {
        if stacked {
            VStack(alignment: .leading, spacing: 8) {
                copyClaudeLoginCommandButton
                retryClaudeRequestButton
            }
        } else {
            HStack(spacing: 8) {
                copyClaudeLoginCommandButton
                retryClaudeRequestButton
            }
        }
    }

    private var copyClaudeLoginCommandButton: some View {
        Button {
            UIPasteboard.general.string = ClaudeAuthenticationRecovery.loginCommand
            sessionStore.setStatusMessage(L10n.text("ui.claude_login_command_copied"))
        } label: {
            Label(L10n.text("ui.copy_login_command"), systemImage: "doc.on.doc")
                // small control 的样式还会补齐边距，最终保持至少 44pt 的触控区域。
                .frame(minHeight: 36)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        // 不依赖页面或系统的默认 tint：深色外观的浅色 accent 会让白色
        // doc.on.doc 图标和按钮底色融在一起，主操作色才是可读的实色背景。
        .tint(tokens.primaryAction)
        .foregroundStyle(tokens.primaryActionForeground)
        .accessibilityHint(L10n.text("ui.copy_login_command_hint"))
        .accessibilityIdentifier("conversation.claudeAuthentication.copyLoginCommand")
    }

    private var retryClaudeRequestButton: some View {
        Button {
            guard !isRetryingClaudeAuthentication else { return }
            isRetryingClaudeAuthentication = true
            Task {
                _ = await sessionStore.retryClaudeAuthenticationFailure(message)
                isRetryingClaudeAuthentication = false
            }
        } label: {
            HStack(spacing: 5) {
                if isRetryingClaudeAuthentication {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
                Text(L10n.text("ui.try_again"))
            }
            .frame(minHeight: 36)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(isRetryingClaudeAuthentication)
    }

    private func activityDetailRow(_ label: String, value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(themeStore.uiFont(.caption2, weight: .semibold))
                .foregroundStyle(tokens.secondaryText.opacity(0.82))
                .frame(width: 30, alignment: .leading)
            Text(value)
                .font(monospaced ? themeStore.uiFont(.caption2).monospaced() : themeStore.uiFont(.caption2))
                .foregroundStyle(tokens.secondaryText)
                .lineLimit(2)
                .truncationMode(.middle)
        }
    }

    private var planMarkdownContent: some View {
        let style = MarkdownStyle.make(
            role: .assistant,
            colorScheme: colorScheme,
            fontScale: typography.scale(preference: themeStore.fontScale) * 0.94,
            tokens: tokens
        )
        let plan = MessageRenderPlanCache.shared.plan(for: message)
        let blocks = displayBlocks(for: plan)
        let galleryContext = ConversationImageGalleryCollector.context(from: blocks)

        return VStack(alignment: .leading, spacing: style.blockSpacing) {
            ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                MarkdownBlockView(block: block, style: style, blockPath: [index])
            }
        }
        .environment(\.conversationImageGalleryContext, galleryContext)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var cardMaxWidth: CGFloat {
        message.kind == .plan ? layout.assistantBubbleMaxWidth : layout.runtimeCardMaxWidth
    }

    private func displayBlocks(for plan: MessageRenderPlan) -> [MarkdownBlock] {
        guard plan.blocks.count == 1,
              case let .proposedPlan(blocks, _) = plan.blocks[0].kind
        else {
            return plan.blocks
        }
        return blocks
    }

    private var title: String {
        if let payload = message.activityPayload {
            return payload.displayTitle
        }
        switch message.kind {
        case .commentary:
            return L10n.text("ui.process_description")
        case .plan:
            return L10n.text("ui.plan")
        case .reasoningSummary:
            return L10n.text("ui.reasoning_summary")
        case .commandSummary:
            return L10n.text("ui.command")
        case .fileChangeSummary:
            return L10n.text("ui.file_changes")
        case .approval:
            switch message.approvalOutcome {
            case .approved:
                return L10n.text("ui.approval_approved")
            case .declined:
                return L10n.text("ui.approval_rejected")
            case .resolved:
                return L10n.text("ui.approval_resolved")
            case .pending, nil:
                return L10n.text("ui.waiting_for_approval")
            }
        case .userInput:
            if message.content.hasPrefix(L10n.text("ui.additional_information_skipped")) || message.content.hasPrefix(L10n.text("ui.boot_input_skipped")) {
                return L10n.text("ui.supplementary_information_skipped")
            }
            if message.content.hasPrefix(L10n.text("ui.additional_information_has_been_submitted")) || message.content.hasPrefix(L10n.text("ui.boot_input_submitted")) {
                return L10n.text("ui.additional_information_has_been_submitted")
            }
            return L10n.text("ui.waiting_for_additional_information")
        case .questionReply:
            return L10n.text("ui.question_reply_label")
        case .error:
            return L10n.text("ui.abnormal_operation")
        case .warning:
            return L10n.text("ui.run_warning")
        case .context:
            return L10n.text("ui.context")
        case .message:
            return L10n.text("ui.status")
        }
    }

    private var symbolName: String {
        if let payload = message.activityPayload {
            return ProcessedActivitySymbol.symbolName(for: payload)
        }
        switch message.kind {
        case .commentary:
            return "text.bubble"
        case .plan:
            return "list.clipboard"
        case .reasoningSummary:
            return "brain.head.profile"
        case .commandSummary:
            return "terminal"
        case .fileChangeSummary:
            return "doc.text.magnifyingglass"
        case .approval:
            switch message.approvalOutcome {
            case .approved:
                return "checkmark.circle"
            case .declined:
                return "xmark.circle"
            case .resolved:
                return "checkmark.shield"
            case .pending, nil:
                return "exclamationmark.shield"
            }
        case .userInput:
            return "questionmark.bubble"
        case .questionReply:
            return "arrowshape.turn.up.left"
        case .error:
            return "exclamationmark.triangle"
        case .warning:
            return "exclamationmark.triangle"
        case .context:
            return "info.circle"
        case .message:
            return "info.circle"
        }
    }

    private var tint: Color {
        if let category = message.activityPayload?.category {
            switch category {
            case .plan, .editFile:
                return tokens.accent
            case .error:
                return .red
            case .thinking, .runCommand, .toolCall, .context:
                return tokens.secondaryText
            }
        }
        switch message.kind {
        case .plan:
            return tokens.accent
        case .approval:
            switch message.approvalOutcome {
            case .approved:
                return tokens.success
            case .declined:
                return .red
            case .resolved:
                // 不知道具体决定，只表达「已处理」，不借用成功或警示色。
                return tokens.secondaryText
            case .pending, nil:
                return tokens.warning
            }
        case .userInput:
            return tokens.accent
        case .error:
            return .red
        case .warning:
            return tokens.warning
        case .fileChangeSummary:
            return tokens.accent
        default:
            return tokens.secondaryText
        }
    }

    private var background: Color {
        if let category = message.activityPayload?.category {
            switch category {
            case .plan:
                return tokens.accent.opacity(0.08)
            case .editFile:
                return tokens.accent.opacity(0.10)
            case .error:
                return Color.red.opacity(0.10)
            case .thinking, .runCommand, .toolCall, .context:
                return tokens.systemBubble
            }
        }
        switch message.kind {
        case .plan:
            return tokens.accent.opacity(0.08)
        case .approval:
            switch message.approvalOutcome {
            case .approved:
                return tokens.success.opacity(0.10)
            case .declined:
                return Color.red.opacity(0.10)
            case .resolved:
                return tokens.systemBubble
            case .pending, nil:
                return tokens.warning.opacity(0.12)
            }
        case .error:
            return Color.red.opacity(0.10)
        case .warning:
            return tokens.warning.opacity(0.12)
        case .fileChangeSummary:
            return tokens.accent.opacity(0.10)
        default:
            return tokens.systemBubble
        }
    }

    private var tokens: ThemeTokens {
        themeStore.tokens(for: colorScheme)
    }
}

private struct RuntimeErrorCardContent: View {
    let content: String
    let font: Font
    let foreground: Color
    @State private var showsDetail = false

    var body: some View {
        let presentation = UserFacingError(runtimeFailureMessage: content)
        let hasTechnicalDetail = presentation.technicalDetail != nil
        VStack(alignment: .leading, spacing: 4) {
            Text(hasTechnicalDetail ? presentation.message : content)
                .font(font)
                .foregroundStyle(foreground)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
            if hasTechnicalDetail {
                TechnicalDetailToggle(isExpanded: $showsDetail)
                if showsDetail {
                    TechnicalDetailPanel(detail: content)
                }
            }
        }
    }
}

private struct MessageContextMenuModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let message: ConversationMessage
    let hasSelectableBody: Bool
    let retry: (() -> Void)?
    let stop: (() -> Void)?
    @State private var isSelectingCardText = false
    @State private var isMenuPresented = false

    func body(content: Content) -> some View {
        Group {
            if usesNativeTextActions {
                // 正文自己协调长按菜单和系统选区，外层不再安装会抢占同一手势的 contextMenu。
                content.environment(\.messageTextActions, MessageTextActions(
                    copyText: message.visibleCopyText,
                    retry: message.role == .user && message.sendStatus == .failed ? retry : nil,
                    stop: message.role == .assistant && message.sendStatus == .sending ? stop : nil,
                    menuPresentationChanged: { isMenuPresented = $0 }
                ))
                .modifier(MessageMenuLift(isPresented: isMenuPresented, role: message.role, reduceMotion: reduceMotion))
                .onDisappear { isMenuPresented = false }
            } else {
                content.contextMenu {
                    Button {
                        UIPasteboard.general.string = message.visibleCopyText
                    } label: {
                        Label(L10n.text("ui.copy"), systemImage: "doc.on.doc")
                    }

                    if !selectableText.isEmpty {
                        Button {
                            isSelectingCardText = true
                        } label: {
                            Label(L10n.text("ui.select_text"), systemImage: "text.cursor")
                        }
                    }

                    if message.role == .user && message.sendStatus == .failed, let retry {
                        Button(action: retry) {
                            Label(L10n.text("ui.try_again"), systemImage: "arrow.clockwise")
                        }
                    }

                    if message.role == .assistant && message.sendStatus == .sending, let stop {
                        Button(role: .destructive, action: stop) {
                            Label(L10n.text("ui.stop"), systemImage: "stop.circle")
                        }
                    }
                }
                .sheet(isPresented: $isSelectingCardText) {
                    MessageTextSelectionSheet(text: selectableText)
                }
            }
        }
    }

    private var usesNativeTextActions: Bool {
        hasSelectableBody && message.role != .system && (message.kind == .message || message.kind == .commentary)
    }

    private var selectableText: String {
        message.visibleCopyText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct MessageMenuLift: ViewModifier {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let isPresented: Bool
    let role: ConversationMessage.Role
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        let moves = isPresented && !reduceMotion
        content
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(themeStore.tokens(for: colorScheme).surface)
                    .padding(-8)
                    .opacity(isPresented && role == .assistant ? 1 : 0)
            }
            .shadow(color: .black.opacity(isPresented ? (colorScheme == .dark ? 0.3 : 0.14) : 0), radius: 12, y: 6)
            .visualEffect { effect, geometry in
                // 只变换显示层；长回复最多放大 8pt，避免远离按下位置，也不触发布局重排。
                effect
                    .scaleEffect(moves ? 1 + min(0.015, 8 / max(1, geometry.size.width, geometry.size.height)) : 1,
                                 anchor: role == .user ? .trailing : .leading)
                    .offset(y: moves ? -3 : 0)
            }
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.28, dampingFraction: 1), value: isPresented)
    }
}

/// 转写草稿及非正文卡片保留独立页面；普通消息在同一富文本视图里选文。
struct MessageTextSelectionSheet: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    let text: String

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        NavigationStack {
            ScrollView {
                Text(text)
                    .font(themeStore.uiFont(.body))
                    .foregroundStyle(tokens.primaryText)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .background(tokens.background)
            .navigationTitle(L10n.text("ui.select_text"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L10n.text("ui.close")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = text
                        dismiss()
                    } label: {
                        Label(L10n.text("ui.copy"), systemImage: "doc.on.doc")
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }
}

extension View {
    func messageContextMenu(
        for message: ConversationMessage,
        hasSelectableBody: Bool = true,
        retry: (() -> Void)? = nil,
        stop: (() -> Void)? = nil
    ) -> some View {
        modifier(MessageContextMenuModifier(message: message, hasSelectableBody: hasSelectableBody, retry: retry, stop: stop))
    }
}

private struct ConversationRepeatedTimestampKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var conversationRepeatedTimestamp: Bool {
        get { self[ConversationRepeatedTimestampKey.self] }
        set { self[ConversationRepeatedTimestampKey.self] = newValue }
    }
}

struct MessageTimestampCaption: View {
    @ScaledMetric(relativeTo: .caption) private var timestampSize: CGFloat = 12
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    var isFallback = false
    var foreground: Color?
    var details: String?

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        // 估算时间不再在可见文字前拼“~ ”，避免与发送状态混淆；
        // 视觉上保持柔和的 tertiaryText，VoiceOver 仍通过完整本地化文案明确朗读“估算”。
        Text(text)
            .font(themeStore.uiFont(size: timestampSize))
            .monospacedDigit()
            .foregroundStyle(isFallback ? tokens.conversationTertiaryText : (foreground ?? tokens.conversationTertiaryText))
            .lineLimit(1)
            .minimumScaleFactor(0.88)
            .accessibilityLabel(isFallback ? L10n.format("ui.message_time_full_estimate_value", text) : L10n.format("ui.message_time_value", text))
            .accessibilityValue(details ?? "")
            .help(details ?? text)
    }
}

extension ConversationMessage {
    var displayTimestamp: Date {
        role == .assistant && sendStatus != .sending ? (updatedAt ?? createdAt) : createdAt
    }

    var displayTimestampText: String {
        Self.compactTime(displayTimestamp)
    }

    var timestampCaptionText: String {
        let text: String
        switch role {
        case .user:
            text = L10n.format("ui.issue_value", Self.compactTime(createdAt))
        case .assistant:
            guard sendStatus != .sending else {
                let started = Self.compactTime(createdAt)
                guard let updatedAt else {
                    return L10n.format("ui.start_value", started)
                }
                let latest = Self.compactTime(updatedAt)
                return started == latest ? L10n.format("ui.start_value", started) : L10n.format("ui.started_value_last_value", started, latest)
            }
            let completedAt = updatedAt ?? createdAt
            let started = Self.compactTime(createdAt)
            let completed = Self.compactTime(completedAt)
            // 同一分钟内开始和完成显示相同时间时，只保留完成时间，减少气泡右下角噪音。
            if started == completed {
                text = L10n.format("ui.complete_value", completed)
            } else {
                text = L10n.format("ui.start_value_complete_value", started, completed)
            }
        case .system:
            if let updatedAt, Self.compactTime(updatedAt) != Self.compactTime(createdAt) {
                text = "\(Self.compactTime(createdAt)) · \(Self.compactTime(updatedAt))"
            } else {
                text = Self.compactTime(createdAt)
            }
        }
        return text
    }

    private static func compactTime(_ date: Date) -> String {
        // FormatStyle 默认跟着系统时区，不读测试里设置的 TimeZone.current。
        // 属性赋值后，会话快照可以把进程时区固定在东八区，和旧基线的 12:21 一致。
        let timeZone = TimeZone.current
        var calendar = Calendar.autoupdatingCurrent
        calendar.timeZone = timeZone
        var style = calendar.isDateInToday(date)
            ? Date.FormatStyle.dateTime.hour().minute()
            : Date.FormatStyle.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()
        style.timeZone = timeZone
        return date.formatted(style)
    }
}

/// D6 / O21 超长输出默认折叠分类。
enum ConversationOutputFoldingKind: Equatable {
    /// 工具与命令输出：默认折叠阈值 20 行 / 2,000 字符。
    case toolOutput
    /// 思考与推理过程：默认折叠阈值 30 行。
    case reasoning
    /// 统一 diff / patch：单 hunk 阈值 40 行，multi-hunk 仅展示前 3 个 hunk。
    case diff
}

struct ConversationFoldedOutput: Equatable {
    let kind: ConversationOutputFoldingKind
    let fullText: String
    let collapsedText: String
    let isFoldable: Bool
    let totalLineCount: Int
    let hiddenLineCount: Int
    let hiddenCharacterCount: Int
    let totalHunkCount: Int
    let hiddenHunkCount: Int

    func displayedText(isExpanded: Bool) -> String {
        (isExpanded || !isFoldable) ? fullText : collapsedText
    }
}

/// 严格遵循阿城定稿 O21 阈值的纯逻辑折叠策略（前缀裁剪，不做首尾拼贴）。
enum ConversationOutputFoldingPolicy {
    static let toolOutputMaxLines = 20
    static let toolOutputMaxCharacters = 2_000
    static let reasoningMaxLines = 30
    static let hunkMaxLines = 40
    static let multiHunkMaxVisibleCount = 3

    static func kind(for message: ConversationMessage, text: String) -> ConversationOutputFoldingKind {
        if message.kind == .reasoningSummary || message.activityPayload?.category == .thinking {
            return .reasoning
        }
        if message.kind == .fileChangeSummary
            || message.activityPayload?.category == .editFile
            || containsUnifiedDiffHunk(text) {
            return .diff
        }
        return .toolOutput
    }

    static func isDiffLanguage(_ language: String?) -> Bool {
        guard let normalized = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return false
        }
        return normalized == "diff" || normalized == "patch" || normalized == "udiff"
    }

    static func isUnifiedDiffHunkHeader(_ line: Substring) -> Bool {
        line.hasPrefix("@@ ") || (line.hasPrefix("@@") && line.dropFirst(2).contains("@@"))
    }

    static func containsUnifiedDiffHunk(_ text: String) -> Bool {
        logicalLines(in: text).contains(where: isUnifiedDiffHunkHeader)
    }

    static func logicalLines(in text: String) -> [Substring] {
        guard !text.isEmpty else { return [] }
        let scalars = text.unicodeScalars
        var end = scalars.endIndex
        // 仅剥离末尾单个换行符（兼容 \r\n、\n、\r），保留正文中间所有空行。
        if end > scalars.startIndex {
            let lastIdx = scalars.index(before: end)
            if scalars[lastIdx] == "\n" {
                end = lastIdx
                if end > scalars.startIndex {
                    let prevIdx = scalars.index(before: end)
                    if scalars[prevIdx] == "\r" {
                        end = prevIdx
                    }
                }
            } else if scalars[lastIdx] == "\r" {
                end = lastIdx
            }
        }
        guard end > scalars.startIndex else { return [] }

        var lines: [Substring] = []
        var lineStart = scalars.startIndex
        var cursor = scalars.startIndex
        while cursor < end {
            let scalar = scalars[cursor]
            if scalar == "\n" {
                lines.append(text[lineStart..<cursor])
                cursor = scalars.index(after: cursor)
                lineStart = cursor
            } else if scalar == "\r" {
                lines.append(text[lineStart..<cursor])
                let next = scalars.index(after: cursor)
                if next < end, scalars[next] == "\n" {
                    cursor = scalars.index(after: next)
                } else {
                    cursor = next
                }
                lineStart = cursor
            } else {
                cursor = scalars.index(after: cursor)
            }
        }
        lines.append(text[lineStart..<end])
        return lines
    }

    static func evaluate(_ text: String, kind: ConversationOutputFoldingKind) -> ConversationFoldedOutput {
        switch kind {
        case .toolOutput:
            return evaluateToolOutput(text)
        case .reasoning:
            return evaluateReasoning(text)
        case .diff:
            return evaluateDiff(text)
        }
    }

    private static func evaluateToolOutput(_ text: String) -> ConversationFoldedOutput {
        let lines = logicalLines(in: text)
        let totalLines = lines.count
        let exceedsLines = totalLines > toolOutputMaxLines
        let exceedsChars = text.count > toolOutputMaxCharacters
        guard exceedsLines || exceedsChars else {
            return ConversationFoldedOutput(
                kind: .toolOutput,
                fullText: text,
                collapsedText: text,
                isFoldable: false,
                totalLineCount: totalLines,
                hiddenLineCount: 0,
                hiddenCharacterCount: 0,
                totalHunkCount: 0,
                hiddenHunkCount: 0
            )
        }
        var preview = exceedsLines
            ? lines.prefix(toolOutputMaxLines).joined(separator: "\n")
            : text
        if preview.count > toolOutputMaxCharacters {
            preview = String(preview.prefix(toolOutputMaxCharacters))
        }
        let visibleLines = logicalLines(in: preview).count
        return ConversationFoldedOutput(
            kind: .toolOutput,
            fullText: text,
            collapsedText: preview,
            isFoldable: true,
            totalLineCount: totalLines,
            hiddenLineCount: max(0, totalLines - visibleLines),
            hiddenCharacterCount: max(0, text.count - preview.count),
            totalHunkCount: 0,
            hiddenHunkCount: 0
        )
    }

    private static func evaluateReasoning(_ text: String) -> ConversationFoldedOutput {
        let lines = logicalLines(in: text)
        let totalLines = lines.count
        guard totalLines > reasoningMaxLines else {
            return ConversationFoldedOutput(
                kind: .reasoning,
                fullText: text,
                collapsedText: text,
                isFoldable: false,
                totalLineCount: totalLines,
                hiddenLineCount: 0,
                hiddenCharacterCount: 0,
                totalHunkCount: 0,
                hiddenHunkCount: 0
            )
        }
        let preview = lines.prefix(reasoningMaxLines).joined(separator: "\n")
        return ConversationFoldedOutput(
            kind: .reasoning,
            fullText: text,
            collapsedText: preview,
            isFoldable: true,
            totalLineCount: totalLines,
            hiddenLineCount: totalLines - reasoningMaxLines,
            hiddenCharacterCount: max(0, text.count - preview.count),
            totalHunkCount: 0,
            hiddenHunkCount: 0
        )
    }

    private struct ParsedDiffHunk {
        var leadingLines: [Substring]
        let headerLine: Substring
        var bodyLines: [Substring]
    }

    private static func evaluateDiff(_ text: String) -> ConversationFoldedOutput {
        let lines = logicalLines(in: text)
        let totalLines = lines.count
        var preamble: [Substring] = []
        var hunks: [ParsedDiffHunk] = []

        for line in lines {
            if isUnifiedDiffHunkHeader(line) {
                var leading: [Substring] = []
                if !hunks.isEmpty {
                    leading = extractTrailingFileHeaderLines(from: &hunks[hunks.count - 1].bodyLines)
                }
                hunks.append(ParsedDiffHunk(leadingLines: leading, headerLine: line, bodyLines: []))
            } else if hunks.isEmpty {
                preamble.append(line)
            } else {
                hunks[hunks.count - 1].bodyLines.append(line)
            }
        }

        // 无 @@ hunk 头的纯 diff 文本按单 hunk 40 行阈值处理。
        if hunks.isEmpty {
            guard totalLines > hunkMaxLines else {
                return ConversationFoldedOutput(
                    kind: .diff,
                    fullText: text,
                    collapsedText: text,
                    isFoldable: false,
                    totalLineCount: totalLines,
                    hiddenLineCount: 0,
                    hiddenCharacterCount: 0,
                    totalHunkCount: 0,
                    hiddenHunkCount: 0
                )
            }
            let preview = lines.prefix(hunkMaxLines).joined(separator: "\n")
            return ConversationFoldedOutput(
                kind: .diff,
                fullText: text,
                collapsedText: preview,
                isFoldable: true,
                totalLineCount: totalLines,
                hiddenLineCount: totalLines - hunkMaxLines,
                hiddenCharacterCount: max(0, text.count - preview.count),
                totalHunkCount: 0,
                hiddenHunkCount: 0
            )
        }

        let totalHunks = hunks.count
        let visibleHunkCount = min(totalHunks, multiHunkMaxVisibleCount)
        let hiddenHunks = max(0, totalHunks - visibleHunkCount)
        var foldedAnyHunk = false
        var hiddenLines = 0
        var outputLines: [Substring] = preamble

        for index in 0..<visibleHunkCount {
            let hunk = hunks[index]
            outputLines.append(contentsOf: hunk.leadingLines)
            outputLines.append(hunk.headerLine)
            if hunk.bodyLines.count > hunkMaxLines {
                foldedAnyHunk = true
                hiddenLines += hunk.bodyLines.count - hunkMaxLines
                outputLines.append(contentsOf: hunk.bodyLines.prefix(hunkMaxLines))
            } else {
                outputLines.append(contentsOf: hunk.bodyLines)
            }
        }
        for index in visibleHunkCount..<totalHunks {
            hiddenLines += 1 + hunks[index].bodyLines.count
        }

        guard hiddenHunks > 0 || foldedAnyHunk else {
            return ConversationFoldedOutput(
                kind: .diff,
                fullText: text,
                collapsedText: text,
                isFoldable: false,
                totalLineCount: totalLines,
                hiddenLineCount: 0,
                hiddenCharacterCount: 0,
                totalHunkCount: totalHunks,
                hiddenHunkCount: 0
            )
        }

        let collapsed = outputLines.joined(separator: "\n")
        return ConversationFoldedOutput(
            kind: .diff,
            fullText: text,
            collapsedText: collapsed,
            isFoldable: true,
            totalLineCount: totalLines,
            hiddenLineCount: hiddenLines,
            hiddenCharacterCount: max(0, text.count - collapsed.count),
            totalHunkCount: totalHunks,
            hiddenHunkCount: hiddenHunks
        )
    }

    /// 剥离紧邻下一个 `@@` 前的文件头（含 `diff --git` / `---` / `+++` / 文件路径行），
    /// 避免被错算进上一个 hunk 的正文行数，或在 multi-hunk 折叠时残留孤立文件头。
    private static func extractTrailingFileHeaderLines(from previousBody: inout [Substring]) -> [Substring] {
        var moved: [Substring] = []
        var sawPlusHeader = false
        while let tail = previousBody.last {
            if tail.hasPrefix("+++ ") {
                sawPlusHeader = true
                moved.append(previousBody.removeLast())
            } else if sawPlusHeader && tail.hasPrefix("--- ") {
                moved.append(previousBody.removeLast())
            } else if isUnambiguousFileHeaderLine(tail) {
                moved.append(previousBody.removeLast())
            } else {
                break
            }
        }
        if !moved.isEmpty, let separator = previousBody.last, separator.isEmpty {
            moved.append(previousBody.removeLast())
        }
        return moved.reversed()
    }

    private static func isUnambiguousFileHeaderLine(_ line: Substring) -> Bool {
        if line.isEmpty {
            return false
        }
        if line.hasPrefix("diff --git ")
            || line.hasPrefix("index ")
            || line.hasPrefix("new file mode ")
            || line.hasPrefix("deleted file mode ")
            || line.hasPrefix("old mode ")
            || line.hasPrefix("new mode ")
            || line.hasPrefix("rename from ")
            || line.hasPrefix("rename to ") {
            return true
        }
        // 标准 unified diff 正文行以空格、+、- 或 \ 开头；其他非空行（如 fileChange 的文件路径头）属于下一文件头。
        guard let first = line.first else { return false }
        return first != " " && first != "+" && first != "-" && first != "\\"
    }
}

struct ConversationFoldToggleButton: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let isExpanded: Bool
    let accessibilityIDPrefix: String
    let toggle: () -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        Button(action: toggle) {
            HStack(spacing: 4) {
                Text(L10n.text(isExpanded ? "ui.show_less" : "ui.show_more"))
                    .font(themeStore.uiFont(.caption, weight: .medium))
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(themeStore.uiFont(.caption2, weight: .semibold))
            }
            .foregroundStyle(tokens.accentText)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? L10n.text("ui.expanded") : L10n.text("ui.collected"))
        .accessibilityIdentifier("\(accessibilityIDPrefix).toggle")
    }
}

struct ConversationFoldableOutputView: View {
    let text: String
    let kind: ConversationOutputFoldingKind
    let font: Font
    let foreground: Color
    var italic: Bool = false
    var selectable: Bool = false
    var accessibilityIDPrefix: String = "conversation.foldableOutput"
    var onQuote: ((String, Bool) -> Void)? = nil
    @State private var isExpanded = false

    var body: some View {
        let folded = ConversationOutputFoldingPolicy.evaluate(text, kind: kind)
        let displayed = folded.displayedText(isExpanded: isExpanded)
        VStack(alignment: .leading, spacing: 4) {
            outputText(displayed)

            if let onQuote {
                Button { onQuote(displayed, folded.isFoldable && !isExpanded) } label: {
                    Label(L10n.text("ui.output_quote"), systemImage: "quote.opening")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .font(.footnote)
                .accessibilityIdentifier("conversation.output.quote")
            }
            if folded.isFoldable {
                ConversationFoldToggleButton(
                    isExpanded: isExpanded,
                    accessibilityIDPrefix: accessibilityIDPrefix
                ) {
                    isExpanded.toggle()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func outputText(_ value: String) -> some View {
        let base = Text(value)
            .font(font)
            .foregroundStyle(foreground)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        if italic {
            if selectable {
                base.italic().textSelection(.enabled)
            } else {
                base.italic()
            }
        } else if selectable {
            base.textSelection(.enabled)
        } else {
            base
        }
    }
}
