import SwiftUI

struct UserMessageFooterPresentation: Equatable {
    let statusText: String?
    let isFailure: Bool
    let timestampText: String?
    let isTimestampFallback: Bool
    let timestampDetails: String

    var isEmpty: Bool {
        statusText == nil && timestampText == nil
    }

    var timestampAccessibilityLabel: String? {
        guard let timestampText else { return nil }
        return isTimestampFallback
            ? L10n.format("ui.message_time_full_estimate_value", timestampText)
            : L10n.format("ui.message_time_value", timestampText)
    }

    var accessibilityLabel: String {
        switch (statusText, timestampAccessibilityLabel) {
        case let (status?, time?):
            return "\(status), \(time)"
        case let (status?, nil):
            return status
        case let (nil, time?):
            return time
        case (nil, nil):
            return ""
        }
    }

    /// 统一收敛用户消息底部的投递状态与时间，避免气泡内外各显示一套状态或两行叠字。
    static func make(
        for message: ConversationMessage,
        showsActiveDeliveryStatus: Bool,
        showsTimestamp: Bool
    ) -> Self {
        let (statusText, isFailure) = status(for: message, showsActiveDeliveryStatus: showsActiveDeliveryStatus)
        return Self(
            statusText: statusText,
            isFailure: isFailure,
            timestampText: showsTimestamp ? message.displayTimestampText : nil,
            isTimestampFallback: message.isTimestampFallback,
            timestampDetails: message.timestampCaptionText
        )
    }

    private static func status(
        for message: ConversationMessage,
        showsActiveDeliveryStatus: Bool
    ) -> (String?, Bool) {
        switch message.sendStatus {
        case .failed:
            return (L10n.text("ui.sending_failed"), true)
        case .sending:
            switch message.userDelivery {
            case .guided, .injected:
                return (L10n.text("ui.message_status_steering"), false)
            case .desktopQueued, .queued, nil:
                return (L10n.text("ui.sending"), false)
            }
        case .uncertain:
            if message.userDelivery == .desktopQueued {
                return (nil, false)
            }
            return (L10n.text("ui.message_status_unconfirmed"), false)
        case .sent:
            if message.userDelivery == .injected {
                return (L10n.text("ui.message_status_steered"), false)
            }
            guard showsActiveDeliveryStatus else {
                return (nil, false)
            }
            if message.userDelivery == .desktopQueued {
                return (L10n.text("ui.message_status_desktop_queued"), false)
            }
            return (L10n.text("ui.message_status_sent"), false)
        case .confirmed:
            if message.userDelivery == .injected {
                return (L10n.text("ui.message_status_steered"), false)
            }
            return (nil, false)
        case .local:
            let key = message.userDelivery == .queued ? "ui.message_status_queued" : "ui.to_be_sent"
            return (L10n.text(key), false)
        }
    }
}

struct MessageRow: View, Equatable {
    @ScaledMetric(relativeTo: .footnote) var captionSize: CGFloat = ConversationMetrics.metadataSize
    @ScaledMetric(relativeTo: .caption) private var timestampSize: CGFloat = 12
    @Environment(\.conversationTimestampPlacement) private var timestampPlacement
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let message: ConversationMessage
    let themeVersion: Int
    let layout: ConversationLayout
    let showsActiveDeliveryStatus: Bool
    let showsCrossSessionOrigin: Bool
    let skills: [SkillCapability]
    let retry: (ConversationMessage) -> Void
    let stop: () -> Void
    let previewFile: (String) async throws -> URL
    var htmlProvider: ConversationTimelineProvider?
    var suppressesDocumentFileReferences = false

    // 只有内容 fingerprint / 状态变化时才重绘；长消息内容本身不参与这里的逐行比较。
    static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.message.id == rhs.message.id
            && lhs.message.role == rhs.message.role
            && lhs.message.kind == rhs.message.kind
            && lhs.message.sendStatus == rhs.message.sendStatus
            && lhs.message.revision == rhs.message.revision
            && lhs.message.userDelivery == rhs.message.userDelivery
            && lhs.message.createdAt == rhs.message.createdAt
            && lhs.message.updatedAt == rhs.message.updatedAt
            && lhs.message.isTimestampFallback == rhs.message.isTimestampFallback
            && lhs.message.renderFingerprint == rhs.message.renderFingerprint
            && lhs.message.turnPayload == rhs.message.turnPayload
            && lhs.message.activityPayload == rhs.message.activityPayload
            && lhs.themeVersion == rhs.themeVersion
            && lhs.layout == rhs.layout
            && lhs.showsActiveDeliveryStatus == rhs.showsActiveDeliveryStatus
            && lhs.showsCrossSessionOrigin == rhs.showsCrossSessionOrigin
            && lhs.skills == rhs.skills
            && lhs.htmlProvider == rhs.htmlProvider
            && lhs.suppressesDocumentFileReferences == rhs.suppressesDocumentFileReferences
    }

    var body: some View {
        Group {
            switch message.role {
            case .user:
                userRow
            case .assistant:
                assistantRow
            case .system:
                systemRow
            }
        }
        .frame(maxWidth: .infinity, alignment: rowAlignment)
    }

    private var userRow: some View {
        HStack(spacing: 0) {
            Spacer(minLength: layout.messageSideSpacer)
            VStack(alignment: .trailing, spacing: 4) {
                if showsCrossSessionOrigin {
                    crossSessionOriginBadge
                }
                ConversationMessageContent(
                    message: message,
                    layout: layout,
                    skills: skills,
                    retry: retry,
                    stop: stop,
                    previewFile: previewFile
                )
                userFooterCaption
                    .padding(.trailing, 3)
            }
        }
    }

    private var crossSessionOriginBadge: some View {
        Label(L10n.text("ui.created_from_another_conversation"), systemImage: "arrow.triangle.branch")
            .font(themeStore.uiFont(size: captionSize, weight: .semibold))
            .foregroundStyle(themeStore.tokens(for: colorScheme).conversationSecondaryText)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                themeStore.tokens(for: colorScheme).selectionFill,
                in: Capsule(style: .continuous)
            )
            .accessibilityElement(children: .combine)
    }

    private var assistantRow: some View {
        HStack(spacing: 0) {
            if message.kind == .commentary {
                ConversationCommentaryRow(message: message, layout: layout, stop: stop)
            } else {
                ConversationMessageContent(
                    message: message,
                    layout: layout,
                    skills: skills,
                    retry: retry,
                    stop: stop,
                    previewFile: previewFile,
                    htmlProvider: htmlProvider,
                    suppressesDocumentFileReferences: suppressesDocumentFileReferences
                )
            }
            Spacer(minLength: layout.assistantSideSpacer)
        }
    }

    private var systemRow: some View {
        Group {
            if isCenteredSystemNotice {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    SystemNotice(message: message, layout: layout)
                    Spacer(minLength: 0)
                }
            } else {
                HStack(spacing: 0) {
                    RuntimeSummaryCard(message: message, layout: layout)
                    Spacer(minLength: layout.messageSideSpacer)
                }
            }
        }
    }

    private var isCenteredSystemNotice: Bool {
        message.kind == .message
    }

    private var showsUserTimestamp: Bool {
        timestampPlacement.showsInline(voiceOver: voiceOverEnabled)
    }

    // 所有用户气泡（纯文本、图片、Skill/文件、提问答复）共用这一行贴右元信息，
    // 平时仅显示时间，有投递态时收成“状态 · 时间”单行，避免状态与时间分两行堆叠。
    @ViewBuilder
    private var userFooterCaption: some View {
        let footer = UserMessageFooterPresentation.make(
            for: message,
            showsActiveDeliveryStatus: showsActiveDeliveryStatus,
            showsTimestamp: showsUserTimestamp
        )
        let tokens = themeStore.tokens(for: colorScheme)
        // 底部元信息行位于气泡外且不叠 sending 透明度，统一使用常态时间前景色，避免发送中时间偏亮、完成后跳变。
        let timestampForeground = tokens.userMessageTimestampForeground(isSending: false)
        let resolvedTimestampForeground = footer.isTimestampFallback
            ? tokens.conversationTertiaryText
            : timestampForeground
        let statusForeground: Color = footer.isFailure ? .red : tokens.conversationSecondaryText

        if let statusText = footer.statusText {
            Group {
                if let timestampText = footer.timestampText {
                    (
                        Text(statusText)
                            .foregroundStyle(statusForeground)
                        + Text(verbatim: " · ")
                            .foregroundStyle(resolvedTimestampForeground)
                        + Text(timestampText)
                            .monospacedDigit()
                            .foregroundStyle(resolvedTimestampForeground)
                    )
                    .font(themeStore.uiFont(size: timestampSize))
                    .accessibilityLabel(footer.accessibilityLabel)
                    .accessibilityValue(footer.timestampDetails)
                    .help(footer.timestampDetails)
                } else {
                    Text(statusText)
                        .font(themeStore.uiFont(size: timestampSize))
                        .foregroundStyle(statusForeground)
                }
            }
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
        } else if let timestampText = footer.timestampText {
            MessageTimestampCaption(
                text: timestampText,
                isFallback: footer.isTimestampFallback,
                foreground: timestampForeground,
                details: footer.timestampDetails
            )
        }
    }

    private var rowAlignment: Alignment {
        switch message.role {
        case .user:
            return .trailing
        case .assistant:
            return .leading
        case .system:
            return isCenteredSystemNotice ? .center : .leading
        }
    }
}
