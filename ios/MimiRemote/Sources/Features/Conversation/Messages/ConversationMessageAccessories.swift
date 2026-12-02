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
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let message: ConversationMessage
    let layout: ConversationLayout

    var body: some View {
        noticeSurface
            .contentShape(.interaction, Capsule())
            .contentShape(.contextMenuPreview, Capsule())
            .messageContextMenu(for: message)
            .frame(maxWidth: layout.systemMaxWidth)
    }

    private var noticeSurface: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        return ZStack(alignment: .bottomTrailing) {
            Text(message.content)
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 14)
            MessageTimestampCaption(text: message.timestampCaptionText, isFallback: message.isTimestampFallback)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(tokens.systemBubble, in: Capsule())
    }
}

struct RuntimeSummaryCard: View {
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
        } else {
            Text(message.content)
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.secondaryText)
                .lineLimit(message.kind == .error ? nil : 3)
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
                Text(subtitle)
                    .font(themeStore.uiFont(.caption))
                    .foregroundStyle(tokens.secondaryText)
                    .lineLimit(3)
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
                    Text(output)
                        .font(themeStore.uiFont(.caption2).monospaced())
                        .foregroundStyle(tokens.secondaryText)
                        .lineLimit(6)
                        .fixedSize(horizontal: false, vertical: true)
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
            fontScale: themeStore.fontScale * 0.94,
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

struct MessageTimestampCaption: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let text: String
    var isFallback = false
    var foreground: Color?
    var details: String?

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        // 估算时间不使用 warning 色，改用 tertiaryText，并在可见文字前加“~ ”；
        // VoiceOver 仍通过完整本地化文案明确朗读“估算”，不依赖颜色或符号猜测。
        Text(isFallback ? "~ \(text)" : text)
            .font(themeStore.uiFont(.caption2, weight: .medium))
            .foregroundStyle(isFallback ? tokens.tertiaryText : (foreground ?? tokens.tertiaryText))
            .lineLimit(1)
            .minimumScaleFactor(0.88)
            .accessibilityLabel(isFallback ? L10n.format("ui.message_time_full_estimate_value", text) : L10n.format("ui.message_time_value", text))
            .accessibilityValue(details ?? "")
            .help(details ?? text)
    }
}

extension ConversationMessage {
    var displayTimestampText: String {
        Self.compactTime(role == .assistant && sendStatus != .sending ? (updatedAt ?? createdAt) : createdAt)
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
