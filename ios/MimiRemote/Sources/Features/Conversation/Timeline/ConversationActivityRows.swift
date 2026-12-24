import QuickLook
import SwiftUI

/// 结果层只保留一个轻量入口；状态刷新不比较隐藏的完整工具输出。
/// 实时计时与阶段只在时间线尾部的状态行出现，分组头保持静态（#537）。
struct ConversationProcessGroupRow: View, Equatable {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let group: ConversationProcessGroup
    let layout: ConversationLayout
    let showsDetailedTranscript: Bool
    let toggle: () -> Void
    var inline = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inline == rhs.inline
            && lhs.group.id == rhs.group.id
            && lhs.group.isExpanded == rhs.group.isExpanded
            && lhs.group.lifecycle == rhs.group.lifecycle
            && lhs.group.failedCount == rhs.group.failedCount
            && lhs.layout == rhs.layout
            && lhs.showsDetailedTranscript == rhs.showsDetailedTranscript
    }

    var body: some View {
        if inline {
            disclosure
        } else {
            disclosure
                .frame(maxWidth: layout.assistantBubbleMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var disclosure: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let warning = group.lifecycle == .failed || group.failedCount > 0
        Group {
            if showsDetailedTranscript {
                HStack(spacing: 8) {
                    Text(warning || group.lifecycle == .interrupted ? group.title : L10n.text("ui.detailed_transcript"))
                    if group.failedCount > 0 {
                        Text(L10n.plural("ui.items_unsuccessful_count", count: group.failedCount))
                    }
                }
                .font(themeStore.uiFont(.subheadline, weight: .medium))
                .foregroundStyle(warning ? tokens.warning : tokens.conversationSecondaryText)
                .frame(minHeight: 28)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
            } else {
                Button(action: toggle) {
                    ConversationTranscriptLabel(group: group, warning: warning)
                }
                .buttonStyle(.plain)
                .accessibilityValue(group.isExpanded ? L10n.text("ui.expanded") : L10n.text("ui.collected"))
                .accessibilityHint(L10n.text("ui.process_disclosure_hint"))
            }
        }
        .accessibilityIdentifier("conversation.process.\(group.id)")
    }
}

private struct ConversationTranscriptLabel: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let group: ConversationProcessGroup
    let warning: Bool

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let interrupted = group.lifecycle == .interrupted
        let failed = group.lifecycle == .failed
        HStack(spacing: 6) {
            Image(systemName: interrupted ? "stop.circle" : warning ? "exclamationmark.circle" : "list.bullet")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(warning ? tokens.warning : tokens.accent)
                .accessibilityHidden(true)
            if interrupted || failed {
                Text(interrupted ? L10n.text("ui.interrupted_status") : L10n.text("ui.failed_status"))
                    .foregroundStyle(warning ? tokens.warning : tokens.primaryText)
                Rectangle()
                    .fill(tokens.settingsRowSeparator)
                    .frame(width: 1, height: 13)
            }
            Text(L10n.text("ui.view_process"))
            if group.failedCount > 0 {
                Text(L10n.plural("ui.items_unsuccessful_count", count: group.failedCount))
                    .foregroundStyle(tokens.warning)
            }
            Image(systemName: group.isExpanded ? "chevron.up" : "chevron.down")
                .font(themeStore.uiFont(.caption2, weight: .semibold))
                .foregroundStyle(tokens.tertiaryText)
                .accessibilityHidden(true)
        }
        .font(themeStore.uiFont(.caption, weight: .medium))
        .multilineTextAlignment(.leading)
        .foregroundStyle(tokens.conversationSecondaryText)
        .fixedSize(horizontal: false, vertical: true)
        .conversationActionCapsule()
        .accessibilityElement(children: .combine)
    }
}

struct ConversationActivityRow: View, Equatable {
    @EnvironmentObject private var sessionStore: SessionStore
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var activityTitleSize: CGFloat = ConversationMetrics.metadataSize
    @ScaledMetric(relativeTo: .footnote) private var activityDetailSize: CGFloat = 12
    @ScaledMetric(relativeTo: .caption) private var activityMarkerSize: CGFloat = 11
    @State private var historyOutputPreviewURL: URL?
    @State private var isOpeningHistoryOutput = false
    @State private var historyOutputError: String?
    @State private var outputQuote: ConversationOutputQuote?
    @State private var isReasoningDetailExpanded = false
    let message: ConversationMessage
    let layout: ConversationLayout
    let provider: ConversationTimelineProvider
    let showsDetailedTranscript: Bool
    let isExpanded: Bool
    let toggle: () -> Void

    static func == (lhs: ConversationActivityRow, rhs: ConversationActivityRow) -> Bool {
        lhs.message.id == rhs.message.id
            && lhs.message.renderFingerprint == rhs.message.renderFingerprint
            && lhs.message.activityPayload == rhs.message.activityPayload
            && lhs.layout == rhs.layout
            && lhs.provider == rhs.provider
            && lhs.showsDetailedTranscript == rhs.showsDetailedTranscript
            && lhs.isExpanded == rhs.isExpanded
    }

    var body: some View {
        HStack(spacing: 0) {
            rowSurface
                .contentShape(.interaction, Rectangle())
                .contentShape(.contextMenuPreview, Rectangle())
                .messageContextMenu(for: message)
                .frame(maxWidth: layout.assistantBubbleMaxWidth, alignment: .leading)

            Spacer(minLength: layout.messageSideSpacer)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .quickLookPreview($historyOutputPreviewURL)
    }

    @ViewBuilder
    private var rowSurface: some View {
        VStack(alignment: .leading, spacing: 0) {
            if hasExpandableDetails, !showsDetailedTranscript {
                Button(action: toggle) {
                    rowContent
                }
                .buttonStyle(.plain)
                .accessibilityLabel(activityAccessibilityDescription)
                .accessibilityValue(isExpanded ? L10n.text("ui.expanded") : L10n.text("ui.collected"))
                .accessibilityHint(isExpanded ? L10n.text("ui.collapse_current_process_details") : L10n.text("ui.expand_current_process_details"))
            } else {
                rowContent
            }

            if isExpanded, isReasoning, foldedReasoningOutput.isFoldable {
                ConversationFoldToggleButton(
                    isExpanded: isReasoningDetailExpanded,
                    accessibilityIDPrefix: "conversation.activity.reasoning"
                ) {
                    isReasoningDetailExpanded.toggle()
                }
                .padding(.leading, markerWidth + 8)
                .padding(.bottom, 4)
            }

            if isExpanded, hasExpandableDetails, !isReasoning {
                expandedDetails
                    .padding(.leading, markerWidth + 8)
                    .padding(.bottom, 6)
            }
        }
        .onChange(of: isExpanded) { _, expanded in
            if !expanded {
                isReasoningDetailExpanded = false
            }
        }
    }

    private var rowContent: some View {
        HStack(alignment: isReasoning ? .top : .firstTextBaseline, spacing: 8) {
            activityMarker

            if isReasoning {
                // 两个渠道都直接显示思考内容：折叠时一行预览，展开后在原位读全文。
                Text(reasoningText)
                    .font(themeStore.uiFont(size: activityTitleSize))
                    .italic()
                    .foregroundStyle(tokens.conversationSecondaryText)
                    .lineLimit(isExpanded ? nil : (dynamicTypeSize.isAccessibilitySize ? 3 : 1))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(activityTitle)
                        .font(themeStore.uiFont(size: activityTitleSize, weight: .medium))
                        .foregroundStyle(activityTint)
                        .lineLimit(isExpanded && titleIncludesOnlyPath ? nil : (dynamicTypeSize.isAccessibilitySize ? 3 : 1))
                        // 命令开头最能说明在做什么；路径和工具名保留首尾。
                        .truncationMode(isRawCommandTitle ? .tail : .middle)
                    if let detail = activityDetail {
                        Text(detail)
                            .font(themeStore.uiFont(size: activityDetailSize))
                            .foregroundStyle(tokens.conversationTertiaryText)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if hasExpandableDetails, !showsDetailedTranscript {
                Image(systemName: "chevron.right")
                    .font(themeStore.uiFont(.caption2, weight: .semibold))
                    .foregroundStyle(tokens.conversationTertiaryText)
                    .frame(minWidth: 12, minHeight: 16)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
        }
        .padding(.vertical, 4)
        // 展开后的步骤首尾相接、整行可点；单行步骤保持紧凑，触控区不低于 36pt。
        .frame(minHeight: hasExpandableDetails ? 36 : 28)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(activityAccessibilityDescription)
    }

    @ViewBuilder
    private var expandedDetails: some View {
        if let payload = message.activityPayload {
            VStack(alignment: .leading, spacing: 4) {
                if let command = payload.command?.conversationActivityTrimmedNonEmpty {
                    activityDetailLine(L10n.text("ui.command"), value: command, monospaced: true)
                }
                if let cwd = payload.cwd?.conversationActivityTrimmedNonEmpty {
                    activityDetailLine(L10n.text("ui.directory"), value: cwd, monospaced: true)
                }
                if !payload.filePaths.isEmpty, !titleIncludesOnlyPath {
                    activityDetailLine(L10n.text("ui.file"), value: payload.filePaths.joined(separator: "\n"), monospaced: true)
                }
                let status = [
                    payload.displayStatusText,
                    payload.exitCode.map { L10n.format("ui.exit_code_value", $0) }
                ]
                    .compactMap { $0 }
                    .joined(separator: " · ")
                if !status.isEmpty {
                    activityDetailLine(L10n.text("ui.status"), value: status)
                }
                if let detailText = fullDetailText {
                    ConversationFoldableOutputView(
                        text: detailText,
                        kind: ConversationOutputFoldingPolicy.kind(for: message, text: detailText),
                        font: themeStore.codeFont(scaledMetric: activityDetailSize),
                        foreground: tokens.conversationSecondaryText,
                        selectable: true,
                        accessibilityIDPrefix: "conversation.activity.detail",
                        onQuote: quoteAction(for: payload)
                    )
                    .sheet(item: $outputQuote) {
                        ConversationOutputQuoteView($0).environmentObject(sessionStore)
                    }
                }
                if let historyOutputID = payload.historyOutputID {
                    Button {
                        Task { await openHistoryOutput(id: historyOutputID) }
                    } label: {
                        HStack(spacing: 6) {
                            Label(historyOutputButtonTitle(payload), systemImage: "doc.text.magnifyingglass")
                            if isOpeningHistoryOutput {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                        }
                        // iPad 上可见表面保持紧凑，但原生 Button 触控区仍至少 44pt。
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isOpeningHistoryOutput)
                    .accessibilityHint(L10n.text("ui.open_full_output"))
                }
                if let historyOutputError {
                    Text(historyOutputError)
                        .font(themeStore.uiFont(.caption2))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func quoteAction(for payload: ConversationActivityPayload) -> ((String, Bool) -> Void)? {
        guard payload.category == .runCommand, !payload.isInProgress,
              let code = payload.exitCode, code != 0 else { return nil }
        let selection = sessionStore.currentSelectionLease()
        guard let destination = sessionStore.quoteDestination(for: selection) else { return nil }
        return { displayed, folded in
            outputQuote = ConversationOutputQuote(payload: payload, visible: displayed, folded: folded,
                                                   selection: selection, destination: destination)
        }
    }

    private func historyOutputButtonTitle(_ payload: ConversationActivityPayload) -> String {
        guard let bytes = payload.outputByteCount, bytes > 0 else {
            return L10n.text("ui.open_full_output")
        }
        return [
            L10n.text("ui.open_full_output"),
            ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file),
        ].joined(separator: " · ")
    }

    @MainActor
    private func openHistoryOutput(id: String) async {
        guard !isOpeningHistoryOutput else {
            return
        }
        isOpeningHistoryOutput = true
        historyOutputError = nil
        defer { isOpeningHistoryOutput = false }
        do {
            historyOutputPreviewURL = try await sessionStore.previewHistoryOutput(id: id)
        } catch is CancellationError {
            return
        } catch {
            historyOutputError = userFacingHistoryOutputError(error)
        }
    }

    private func userFacingHistoryOutputError(_ error: Error) -> String {
        if case AgentAPIError.server(let status, _) = error, status == 404 {
            return L10n.text("ui.the_historical_output_cache_has_expired_please_refresh")
        }
        return UserFacingError(error, context: .historyOutput).message
    }

    private func activityDetailLine(_ label: String, value: String, monospaced: Bool = false) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
        return layout {
            Text(label)
                .font(themeStore.uiFont(size: activityDetailSize, weight: .medium))
                .foregroundStyle(tokens.conversationTertiaryText)
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
            Text(value)
                .font(monospaced ? themeStore.codeFont(scaledMetric: activityDetailSize) : themeStore.uiFont(size: activityDetailSize))
                .foregroundStyle(tokens.conversationSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var markerWidth: CGFloat {
        max(14, ceil(activityMarkerSize * 1.25))
    }

    @ViewBuilder
    private var activityMarker: some View {
        if isRunning {
            // 转圈没有文字基线；借一个隐藏字符与标题首行对齐，单行步骤里也居中在文字行上。
            Text(verbatim: "\u{2007}")
                .font(themeStore.uiFont(size: activityTitleSize, weight: .medium))
                .hidden()
                .frame(width: markerWidth)
                .overlay {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(activityTint)
                }
        } else {
            Image(systemName: markerSymbol)
                .font(themeStore.uiFont(
                    size: markerSymbol == "circle.fill" ? activityMarkerSize * 0.45 : activityMarkerSize,
                    weight: .semibold
                ))
                .foregroundStyle(activityTint)
                .frame(width: markerWidth, height: max(16, markerWidth))
        }
    }

    private var isReasoning: Bool {
        message.kind == .reasoningSummary
    }

    private var foldedReasoningOutput: ConversationFoldedOutput {
        let full = ConversationActivityPresentationText.reasoningText(for: message, isExpanded: true)
        return ConversationOutputFoldingPolicy.evaluate(full, kind: .reasoning)
    }

    private var reasoningText: String {
        guard isExpanded else {
            return ConversationActivityPresentationText.reasoningPreview(for: message)
        }
        return foldedReasoningOutput.displayedText(isExpanded: isReasoningDetailExpanded)
    }

    private var isRawCommandTitle: Bool {
        message.activityPayload.map(ConversationActivityPresentationText.isRawCommandTitle) ?? false
    }

    private var activityTitle: String {
        if let payload = message.activityPayload {
            return ConversationActivityPresentationText.title(for: payload)
        }
        switch message.kind {
        case .commentary:
            return message.content
        case .commandSummary:
            return message.content.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? L10n.text("ui.run_command")
        case .fileChangeSummary:
            return message.content.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? L10n.text("ui.file_changes")
        case .approval:
            switch message.approvalOutcome {
            case .approved:
                return L10n.text("ui.approval_approved")
            case .declined:
                return L10n.text("ui.approval_rejected")
            case .resolved:
                return L10n.text("ui.approval_resolved")
            case .pending, nil:
                return L10n.text("ui.approval_status")
            }
        case .userInput:
            return isSkippedInteraction ? L10n.text("ui.additional_information_skipped") : L10n.text("ui.additional_information_has_been_submitted")
        default:
            return message.content
        }
    }

    // 唯一路径已完整出现在标题中时，让展开的标题换行，省去重复的文件行。
    private var titleIncludesOnlyPath: Bool {
        guard let payload = message.activityPayload, payload.category == .editFile,
              payload.filePaths.count == 1, let path = payload.filePaths.first, !path.isEmpty else { return false }
        return payload.displayTitle == path || payload.displayTitle.hasSuffix(" " + path)
    }

    private var activityDetail: String? {
        guard let payload = message.activityPayload else {
            return interactionDetail
        }
        switch payload.category {
        case .editFile:
            if isExpanded { return nil }
            if payload.filePaths.isEmpty { return payload.displayStatusText }
            return titleIncludesOnlyPath ? nil : payload.filePaths.prefix(4).joined(separator: ", ")
        case .runCommand:
            // 工作目录几乎每行相同，只在展开详情里显示。
            return compactActivityDetail(
                ConversationActivityPresentationText.noteworthyStatus(for: payload),
                compactOutputPreview
            )
        case .toolCall:
            return compactActivityDetail(
                payload.subtitle?.conversationActivityTrimmedNonEmpty,
                ConversationActivityPresentationText.noteworthyStatus(for: payload),
                compactOutputPreview
            )
        case .thinking:
            return provider == .claude ? nil : payload.subtitle.map(ConversationActivityPayload.plainProgressText)
        case .plan, .error, .context:
            return payload.subtitle.map(ConversationActivityPayload.plainProgressText)
        }
    }

    private func compactActivityDetail(_ values: String?...) -> String? {
        values
            .compactMap { $0?.conversationActivityTrimmedNonEmpty }
            .joined(separator: " · ")
            .conversationActivityTrimmedNonEmpty
    }

    private var compactOutputPreview: String? {
        guard let preview = ConversationActivityPresentationText.compactPreview(for: message) else { return nil }
        // 展开后，预览已经出现在输出开头时只留正文。不同的摘要仍独立保留。
        if isExpanded, message.content.prefix(256).contains(preview)
            || (message.content.isEmpty && message.activityPayload?.outputPreview == preview) {
            return nil
        }
        return preview
    }

    private var fullDetailText: String? {
        ConversationActivityPresentationText.fullDetail(for: message)
    }

    private var interactionDetail: String? {
        guard message.kind == .approval || message.kind == .userInput else {
            return nil
        }
        let content = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        if let separator = content.firstIndex(where: { $0 == "：" || $0 == ":" }) {
            return String(content[content.index(after: separator)...]).conversationActivityTrimmedNonEmpty
        }
        return nil
    }

    private var hasExpandableDetails: Bool {
        if isReasoning {
            let preview = ConversationActivityPresentationText.reasoningPreview(for: message)
            let full = ConversationActivityPresentationText.reasoningText(for: message, isExpanded: true)
            // 预览只有一行；超过约一行宽度的内容也给展开入口。
            return full != preview || preview.count > ConversationActivityPresentationText.reasoningPreviewExpandableLength
        }
        guard let payload = message.activityPayload else {
            return false
        }
        return payload.command?.conversationActivityTrimmedNonEmpty != nil ||
            payload.cwd?.conversationActivityTrimmedNonEmpty != nil ||
            !payload.filePaths.isEmpty ||
            fullDetailText != nil ||
            payload.historyOutputID != nil
    }

    private var isRunning: Bool {
        message.activityPayload?.isInProgress == true
    }

    private var isFailure: Bool {
        message.activityPayload?.isFailure == true
    }

    private var isInterrupted: Bool {
        message.activityPayload?.isInterrupted == true
    }

    private var activityAccessibilityDescription: String {
        if isReasoning {
            return ConversationActivityPresentationText.reasoningAccessibilityLabel(for: message, isExpanded: isExpanded)
        }
        return message.activityPayload?.accessibilityDescription ?? [
            activityTitle,
            activityDetail,
        ]
            .compactMap { $0?.conversationActivityTrimmedNonEmpty }
            .joined(separator: L10n.text("ui.list_separator"))
    }

    private var markerSymbol: String {
        if isFailure {
            return "exclamationmark.circle.fill"
        }
        if isInterrupted {
            return "stop.circle.fill"
        }
        if isApprovedInteraction || (message.kind == .userInput && !isSkippedInteraction) {
            return "checkmark.circle.fill"
        }
        if isDeclinedInteraction || isSkippedInteraction {
            return "xmark.circle"
        }
        if message.activityPayload?.category == .editFile {
            return "pencil"
        }
        if let toolKind = message.activityPayload?.toolPresentationKind {
            return toolKind.systemImageName
        }
        return "circle.fill"
    }

    private var activityTint: Color {
        if isFailure {
            return .red
        }
        if isRunning {
            // 运行中的转圈统一使用主题紫；完成态继续保持中性，避免整页到处发亮。
            return tokens.accent
        }
        if isApprovedInteraction || (message.kind == .userInput && !isSkippedInteraction) {
            return tokens.success
        }
        if message.activityPayload?.category == .editFile {
            return tokens.accent
        }
        return tokens.conversationSecondaryText
    }

    private var isApprovedInteraction: Bool {
        message.approvalOutcome == .approved
    }

    private var isDeclinedInteraction: Bool {
        message.approvalOutcome == .declined
    }

    private var isSkippedInteraction: Bool {
        message.timelineUserInputOutcome == .skipped
    }

    private var tokens: ThemeTokens {
        themeStore.tokens(for: colorScheme)
    }
}

enum ProcessedActivitySymbol {
    static func symbolName(for payload: ConversationActivityPayload) -> String {
        if let toolKind = payload.toolPresentationKind {
            return toolKind.systemImageName
        }
        return symbolName(for: payload.category)
    }

    static func symbolName(for category: ConversationActivityCategory) -> String {
        switch category {
        case .thinking:
            return "brain.head.profile"
        case .plan:
            return "list.clipboard"
        case .runCommand:
            return "terminal"
        case .editFile:
            return "doc.text"
        case .toolCall:
            return "wrench.and.screwdriver"
        case .error:
            return "exclamationmark.triangle"
        case .context:
            return "info.circle"
        }
    }
}

enum ConversationActivityPresentationText {
    /// 约等于 iPhone 竖屏一行能放下的中文字数。
    static let reasoningPreviewExpandableLength = 24

    /// 折叠态只取思考内容的第一段非空行；没有正文时退回条目标题。
    static func reasoningPreview(for message: ConversationMessage) -> String {
        let text = reasoningText(for: message, isExpanded: false)
        return text.split(separator: "\n", omittingEmptySubsequences: true)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
            ?? message.activityPayload?.displayTitle
            ?? text
    }

    /// 视觉上只显示思考内容，旁白仍要读出进行中、失败或中断等状态。
    static func reasoningAccessibilityLabel(for message: ConversationMessage, isExpanded: Bool) -> String {
        [
            isExpanded ? reasoningText(for: message, isExpanded: true) : reasoningPreview(for: message),
            message.activityPayload?.displayStatusText,
        ]
            .compactMap { $0?.conversationActivityTrimmedNonEmpty }
            .joined(separator: L10n.text("ui.list_separator"))
    }

    /// 成功与进行中已由图标、转圈和底部状态行表达；只有异常或等待需要文字。
    static func noteworthyStatus(for payload: ConversationActivityPayload) -> String? {
        guard !payload.isInProgress else { return nil }
        if let code = payload.exitCode, code != 0 {
            return L10n.format("ui.exit_code_value", code)
        }
        guard let status = payload.displayStatusText, status != L10n.text("ui.completed_status") else {
            return nil
        }
        return status
    }

    /// 没有动作摘要的命令直接以命令作标题。
    static func isRawCommandTitle(_ payload: ConversationActivityPayload) -> Bool {
        guard payload.category == .runCommand,
              let command = payload.command?.conversationActivityTrimmedNonEmpty else {
            return false
        }
        return payload.displayTitle == L10n.format("ui.run_value", command)
    }

    /// 开头切到工作目录的 `cd … &&` 不含信息，还会在截断后挤掉真正的命令；
    /// 完整命令仍在展开详情中。
    static func title(for payload: ConversationActivityPayload) -> String {
        guard isRawCommandTitle(payload), let command = payload.command?.conversationActivityTrimmedNonEmpty else {
            return payload.displayTitle
        }
        return L10n.format("ui.run_value", commandWithoutLeadingDirectoryChange(command))
    }

    static func commandWithoutLeadingDirectoryChange(_ command: String) -> String {
        guard let range = command.range(
            of: #"^cd\s+(?:"[^"]*"|'[^']*'|[^\s;&|]+)\s*&&\s*"#,
            options: .regularExpression
        ), range.upperBound < command.endIndex else {
            return command
        }
        return String(command[range.upperBound...])
    }

    static func reasoningText(for message: ConversationMessage, isExpanded: Bool) -> String {
        let payload = message.activityPayload
        let source: String
        if isExpanded {
            source = fullDetail(for: message)
                ?? payload?.subtitle?.conversationActivityTrimmedNonEmpty
                ?? message.content
        } else {
            source = payload?.subtitle?.conversationActivityTrimmedNonEmpty
                ?? message.content
        }
        return ConversationActivityPayload.plainProgressText(source)
    }

    static func compactPreview(for message: ConversationMessage, limit: Int = 140) -> String? {
        guard let preview = message.activityPayload?.outputPreview?.conversationActivityTrimmedNonEmpty,
              let firstLine = preview.split(separator: "\n", omittingEmptySubsequences: true).first else {
            return nil
        }
        let value = String(firstLine)
        guard value.count > limit else { return value }
        return String(value.prefix(max(0, limit - 1))) + "…"
    }

    static func fullDetail(for message: ConversationMessage) -> String? {
        guard let payload = message.activityPayload else {
            return nil
        }
        let content = message.content.conversationActivityTrimmedNonEmpty
        if payload.category == .thinking {
            return content ?? payload.subtitle?.conversationActivityTrimmedNonEmpty
        }
        if let content,
           content != payload.summaryText.trimmingCharacters(in: .whitespacesAndNewlines) {
            return content
        }
        // 旧 history 只把 summaryText 写进 content；此时仍保留已有短预览。
        return payload.outputPreview?.conversationActivityTrimmedNonEmpty
    }
}

private extension String {
    var conversationActivityTrimmedNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
