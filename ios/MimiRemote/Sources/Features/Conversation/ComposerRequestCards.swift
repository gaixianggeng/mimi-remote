import SwiftUI
import UIKit

extension Notification.Name {
    static let agentQuestionInputFocusDidChange = Notification.Name("MimiRemote.agentQuestionInputFocusDidChange")
}

/// 审批和补充信息属于同一类“Agent 等待用户处理”的卡片。
/// 统一 Codex、Claude Code 与 DeepSeek 的头部标识、卡片底板、分步切换器、编号选项行与自由输入框风格。
struct AgentRequestRuntimeIcon: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    let presentation: SessionRuntimePresentation
    var size: CGFloat = 28

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        RuntimeBrandMarkIcon(mark: presentation.brandMark, size: size * 0.56)
            .frame(width: size, height: size)
            .background(tokens.elevatedSurface, in: RoundedRectangle(cornerRadius: size * 0.32, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
                    .strokeBorder(tokens.border.opacity(0.75), lineWidth: 0.75)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(presentation.title)
    }
}

struct AgentRequestCardSurface: ViewModifier {
    let tokens: ThemeTokens
    let borderColor: Color

    func body(content: Content) -> some View {
        content
            .background(
                tokens.surface,
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            }
    }
}

/// 与 Desktop 一致的多题分步切换器（`< 1 / 2 >`）。
struct AgentQuestionStepPager: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    @Binding var stepIndex: Int
    let totalSteps: Int
    var numberedHeader: String? = nil
    var onStepWillChange: (() -> Void)?

    var body: some View {
        if totalSteps > 1 {
            let clamped = min(max(stepIndex, 0), totalSteps - 1)
            let tokens = themeStore.tokens(for: colorScheme)

            HStack(spacing: 2) {
                Button {
                    guard clamped > 0 else { return }
                    onStepWillChange?()
                    stepIndex = clamped - 1
                } label: {
                    Image(systemName: "chevron.left")
                        .font(themeStore.uiFont(.caption2, weight: .bold))
                        .foregroundStyle(clamped > 0 ? tokens.secondaryText : tokens.tertiaryText.opacity(0.45))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(clamped <= 0)
                .accessibilityIdentifier("conversation.questionPager.previous")

                let current = numberedHeader ?? String(clamped + 1)
                Text("\(current) / \(totalSteps)")
                    .font(themeStore.uiFont(.caption, weight: .semibold).monospacedDigit())
                    .foregroundStyle(tokens.secondaryText)
                    .padding(.horizontal, 2)

                Button {
                    guard clamped < totalSteps - 1 else { return }
                    onStepWillChange?()
                    stepIndex = clamped + 1
                } label: {
                    Image(systemName: "chevron.right")
                        .font(themeStore.uiFont(.caption2, weight: .bold))
                        .foregroundStyle(clamped < totalSteps - 1 ? tokens.secondaryText : tokens.tertiaryText.opacity(0.45))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(clamped >= totalSteps - 1)
                .accessibilityIdentifier("conversation.questionPager.next")
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .background(tokens.elevatedSurface, in: Capsule())
            .overlay {
                Capsule()
                    .strokeBorder(tokens.border.opacity(0.75), lineWidth: 0.75)
            }
        }
    }
}

/// 与 Desktop 一致的编号选项行（[1] 苹果 / [2] 香蕉，选中后切换为高亮勾选）。
struct AgentQuestionOptionRow: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    let index: Int
    var allowsMultipleSelection: Bool? = nil
    let label: String
    let description: String?
    let isSelected: Bool
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Button(action: action) {
            HStack(alignment: description == nil ? .center : .top, spacing: 10) {
                if let allowsMultipleSelection {
                    let symbol = allowsMultipleSelection ? "square" : "circle"
                    Image(systemName: isSelected ? "checkmark.\(symbol).fill" : symbol)
                        .font(themeStore.uiFont(.title3, weight: .regular))
                        .foregroundStyle(isSelected ? tokens.accent : tokens.secondaryText)
                        .frame(minWidth: 24, minHeight: 24)
                        .accessibilityHidden(true)
                } else if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(themeStore.uiFont(.callout, weight: .semibold))
                        .foregroundStyle(tokens.accent)
                        .frame(width: 24, height: 24)
                } else {
                    Text("\(index + 1)")
                        .font(themeStore.uiFont(.caption, weight: .semibold))
                        .foregroundStyle(tokens.secondaryText)
                        .frame(width: 24, height: 24)
                        .background(
                            tokens.elevatedSurface,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(tokens.border.opacity(0.8), lineWidth: 1)
                        }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(label)
                        .font(themeStore.uiFont(.subheadline, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(tokens.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    if let description = description?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !description.isEmpty {
                        Text(description)
                            .font(themeStore.uiFont(.caption))
                            .foregroundStyle(tokens.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, allowsMultipleSelection == nil ? 9 : 12)
            .frame(maxWidth: .infinity, minHeight: allowsMultipleSelection == nil ? 42 : 44, alignment: .leading)
            .background(
                isSelected ? tokens.selectionFill : tokens.inputBackground,
                in: RoundedRectangle(cornerRadius: allowsMultipleSelection == nil ? 10 : 0, style: .continuous)
            )
            .overlay {
                if allowsMultipleSelection == nil {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            isSelected ? tokens.accent.opacity(0.55) : tokens.border.opacity(0.75),
                            lineWidth: 1
                        )
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .disabled(isDisabled)
    }
}

/// 与 Desktop 一致的 `[✏️] 或自行撰写回复 / 回复…` 单行自由输入框。
/// 使用标准单行 UITextField 而非 axis: .vertical，避免 List Cell 在横竖屏弹出键盘时发生高度抖动与错位。
struct AgentQuestionOtherField: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var localFocused: Bool

    let questionID: String
    var placeholder: String = L10n.text("ui.other")
    let isSecret: Bool
    let isDisabled: Bool
    var submitLabel: SubmitLabel = .done
    @Binding var text: String
    var focusedQuestionID: FocusState<String?>.Binding?
    var onSubmit: (() -> Void)?

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isFocused = localFocused || focusedQuestionID?.wrappedValue == questionID
        let isHighlighted = !trimmed.isEmpty || isFocused

        HStack(spacing: 10) {
            Image(systemName: isSecret ? "lock" : "pencil")
                .font(themeStore.uiFont(.caption, weight: .semibold))
                .foregroundStyle(isHighlighted ? tokens.accent : tokens.tertiaryText)
                .frame(width: 24, height: 24)

            Group {
                if isSecret {
                    SecureField(placeholder, text: $text)
                        .textFieldStyle(.plain)
                        .font(themeStore.uiFont(.subheadline))
                        .foregroundStyle(tokens.primaryText)
                        .submitLabel(submitLabel)
                        .onSubmit {
                            localFocused = false
                            focusedQuestionID?.wrappedValue = nil
                            onSubmit?()
                        }
                } else {
                    TextField(placeholder, text: $text)
                        .textFieldStyle(.plain)
                        .font(themeStore.uiFont(.subheadline))
                        .foregroundStyle(tokens.primaryText)
                        .submitLabel(submitLabel)
                        .onSubmit {
                            localFocused = false
                            focusedQuestionID?.wrappedValue = nil
                            onSubmit?()
                        }
                }
            }
            .focused($localFocused)
            .modifier(
                PendingUserInputQuestionFocusModifier(
                    questionID: questionID,
                    focusedQuestionID: focusedQuestionID
                )
            )
            .disabled(isDisabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
        .background(
            isHighlighted ? tokens.selectionFill : tokens.inputBackground.opacity(0.72),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isFocused ? tokens.accent.opacity(0.75) : (isHighlighted ? tokens.accent.opacity(0.5) : tokens.border.opacity(0.7)),
                    lineWidth: isFocused ? 1.25 : 1
                )
        }
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture {
            guard !isDisabled else { return }
            localFocused = true
            focusedQuestionID?.wrappedValue = questionID
        }
        .onChange(of: localFocused) { _, focused in
            NotificationCenter.default.post(
                name: .agentQuestionInputFocusDidChange,
                object: nil,
                userInfo: ["isFocused": focused]
            )
        }
        .onDisappear {
            if localFocused {
                NotificationCenter.default.post(
                    name: .agentQuestionInputFocusDidChange,
                    object: nil,
                    userInfo: ["isFocused": false]
                )
            }
        }
    }
}

/// 分步提问主体（每次展示当前步骤的一道题，和 Mac Codex Desktop `< 1 of N >` 交互完全对齐）。
private extension AgyFormField {
    var guidance: String {
        var hints = [L10n.text(required ? "ui.agy_form_required" : "ui.agy_form_optional")]
        switch type {
        case "integer": hints.append(L10n.text("ui.agy_form_integer"))
        case "number": hints.append(L10n.text("ui.agy_form_number"))
        case "string" where minimum != nil || maximum != nil: hints.append(L10n.text("ui.agy_form_characters"))
        case "array": hints.append(L10n.text("ui.multiple_selections_possible"))
        default: break
        }
        if let minimum, let maximum {
            hints.append(minimum == maximum ? minimum.formatted() : "\(minimum.formatted())–\(maximum.formatted())")
        } else if let minimum {
            hints.append("≥ \(minimum.formatted())")
        } else if let maximum {
            hints.append("≤ \(maximum.formatted())")
        }
        return hints.joined(separator: " · ")
    }
}

struct AgentQuestionStepBody: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    let request: AgentUserInputRequest
    let stepIndex: Int
    let isDisabled: Bool
    @Binding var draft: PendingUserInputDraft
    let focusedQuestionID: FocusState<String?>.Binding?
    var numberedHeader: String? = nil
    var onPrimaryStepAction: (() -> Void)?

    var body: some View {
        if !request.questions.isEmpty {
            let clamped = min(max(stepIndex, 0), request.questions.count - 1)
            let question = request.questions[clamped]
            let isLastStep = clamped >= request.questions.count - 1
            let tokens = themeStore.tokens(for: colorScheme)
            let titles = resolvedTitles(for: question)

            VStack(alignment: .leading, spacing: 10) {
                if let badge = titles.badge, numberedHeader == nil {
                    Text(badge)
                        .font(themeStore.uiFont(.caption, weight: .semibold))
                        .foregroundStyle(tokens.secondaryText)
                }
                if let title = titles.title {
                    Text(title)
                        .font(themeStore.uiFont(.body, weight: .semibold))
                        .foregroundStyle(tokens.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let field = question.agyField {
                    Text(field.guidance)
                        .font(themeStore.uiFont(.caption))
                        .foregroundStyle(draft.isValid(question) || !draft.hasAnswer(for: question) ? tokens.secondaryText : tokens.primaryText)
                }
                if !question.options.isEmpty {
                    if question.allowsMultipleSelection && question.agyField == nil {
                        Text(L10n.text("ui.multiple_selections_possible"))
                            .font(themeStore.uiFont(.caption2))
                            .foregroundStyle(tokens.secondaryText)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(question.options.enumerated()), id: \.element.id) { index, option in
                            if index > 0 {
                                Divider().padding(.leading, 46)
                            }
                            AgentQuestionOptionRow(
                                index: index,
                                allowsMultipleSelection: question.allowsMultipleSelection,
                                label: option.label,
                                description: option.description,
                                isSelected: draft.isSelected(option.label, for: question.id),
                                isDisabled: isDisabled
                            ) {
                                focusedQuestionID?.wrappedValue = nil
                                draft.toggleOption(option.label, for: question)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(tokens.inputBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(tokens.border.opacity(0.7), lineWidth: 0.75)
                    }
                }
                if question.isOther || question.options.isEmpty {
                    AgentQuestionOtherField(
                        questionID: question.id,
                        placeholder: question.options.isEmpty
                            ? L10n.text("ui.question_reply_placeholder")
                            : L10n.text("ui.question_custom_reply_placeholder"),
                        isSecret: question.isSecret,
                        isDisabled: isDisabled,
                        submitLabel: isLastStep ? .send : .next,
                        text: Binding(
                            get: { draft.freeformAnswer(for: question.id) },
                            set: { draft.setFreeformAnswer($0, for: question) }
                        ),
                        focusedQuestionID: focusedQuestionID,
                        onSubmit: {
                            guard !isDisabled, draft.hasAnswer(for: question), draft.isValid(question),
                                  !isLastStep || draft.validFormAnswers(for: request) else { return }
                            onPrimaryStepAction?()
                        }
                    )
                }
            }
            .id(question.id)
        }
    }

    private func resolvedTitles(for question: AgentUserInputQuestion) -> (badge: String?, title: String?) {
        let header = question.header.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = question.question.trimmingCharacters(in: .whitespacesAndNewlines)
        if !header.isEmpty && !prompt.isEmpty && header != prompt {
            return (header, prompt)
        }
        let singleTitle = !prompt.isEmpty ? prompt : (header.isEmpty ? nil : header)
        return (nil, singleTitle)
    }
}

/// 分步提问底部操作栏：非末题为 `[跳过] [下一步]`，末题为 `[跳过] [提交]`，与桌面端操作流一致。
struct AgentQuestionStepActionBar: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let request: AgentUserInputRequest
    @Binding var stepIndex: Int
    let isSubmitting: Bool
    var isDisabled: Bool = false
    var allowsEmptySubmission: Bool = true
    var skipAccessibilityIdentifier: String?
    var primaryAccessibilityIdentifier: String?
    @Binding var draft: PendingUserInputDraft
    let onPrepareAction: () -> Void
    var onCancel: (() -> Bool)?
    let onSubmit: ([String: [String]]) -> Bool

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let totalSteps = max(1, request.questions.count)
        let clamped = min(max(stepIndex, 0), totalSteps - 1)
        let isLastStep = clamped >= totalSteps - 1
        let currentQuestion = request.questions.indices.contains(clamped) ? request.questions[clamped] : nil
        let hasCurrentAnswer = currentQuestion.map { draft.hasAnswer(for: $0) } ?? true
        let field = currentQuestion?.agyField
        let isValid = currentQuestion.map { draft.isValid($0) } ?? true
        let canAdvanceOrSubmit = !isSubmitting && !isDisabled && isValid && (!isLastStep || draft.validFormAnswers(for: request)) && (
            isLastStep
                ? (hasCurrentAnswer || (!allowsEmptySubmission && draft.hasAnyAnswer(in: request)))
                : hasCurrentAnswer
        )
        let canSkipCurrentStep = !isSubmitting && !isDisabled && field?.required != true && (
            field == nil || !isLastStep || (draft.hasAnyAnswer(in: request, excluding: currentQuestion?.id)
                && draft.validFormAnswers(for: request, excluding: currentQuestion?.id))
        ) && (
            !isLastStep
                || allowsEmptySubmission
                || draft.hasAnyAnswer(in: request, excluding: currentQuestion?.id)
        )
        let primaryTitle: String = {
            if isSubmitting {
                return L10n.text("ui.submitting")
            }
            return isLastStep ? L10n.text("ui.submit") : L10n.text("ui.turn_hint_next_step")
        }()

        HStack(spacing: 10) {
            if field != nil {
                if let onCancel {
                    Button(L10n.text("ui.cancel")) {
                        onPrepareAction()
                        _ = onCancel()
                    }
                    .disabled(isSubmitting || isDisabled)
                }
                Button(L10n.text("ui.reject"), role: .destructive) {
                    onPrepareAction()
                    _ = onSubmit([:])
                }
                .disabled(isSubmitting || isDisabled)
            }
            Spacer(minLength: 0)

            if field?.required != true {
                Button {
                    onPrepareAction()
                    if let currentQuestion {
                        draft.clearAnswer(for: currentQuestion.id)
                    }
                    if isLastStep {
                        _ = onSubmit(draft.answerPayload(for: request))
                    } else {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                            stepIndex = clamped + 1
                        }
                    }
                } label: {
                    Text(L10n.text("ui.skip"))
                        .font(themeStore.uiFont(.subheadline, weight: .medium))
                        .foregroundStyle(canSkipCurrentStep ? tokens.primaryText : tokens.tertiaryText)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 38)
                        .background(
                            tokens.elevatedSurface,
                            in: Capsule(style: .continuous)
                        )
                        .overlay {
                            Capsule(style: .continuous)
                                .strokeBorder(tokens.border.opacity(0.85), lineWidth: 1)
                        }
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
                .frame(minHeight: 44)
                .disabled(!canSkipCurrentStep)
                .modifier(OptionalAccessibilityIdentifierModifier(identifier: skipAccessibilityIdentifier))
            }

            Button {
                onPrepareAction()
                if isLastStep {
                    _ = onSubmit(draft.answerPayload(for: request))
                } else {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                        stepIndex = clamped + 1
                    }
                }
            } label: {
                Text(primaryTitle)
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(canAdvanceOrSubmit ? tokens.primaryActionForeground : tokens.tertiaryText)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 38)
                    .background(
                        canAdvanceOrSubmit ? tokens.primaryAction : tokens.selectionFill,
                        in: Capsule(style: .continuous)
                    )
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .frame(minHeight: 44)
            .disabled(!canAdvanceOrSubmit)
            .modifier(OptionalAccessibilityIdentifierModifier(identifier: primaryAccessibilityIdentifier))
        }
    }
}

private struct OptionalAccessibilityIdentifierModifier: ViewModifier {
    let identifier: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let identifier {
            content.accessibilityIdentifier(identifier)
        } else {
            content
        }
    }
}

private struct PhoneConversationAvailableHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

private struct PhoneApprovalMaximumHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var phoneConversationAvailableHeight: CGFloat? {
        get { self[PhoneConversationAvailableHeightKey.self] }
        set { self[PhoneConversationAvailableHeightKey.self] = newValue }
    }

    var phoneApprovalMaximumHeight: CGFloat? {
        get { self[PhoneApprovalMaximumHeightKey.self] }
        set { self[PhoneApprovalMaximumHeightKey.self] = newValue }
    }
}

enum PhoneApprovalCardDisplayMode: Equatable {
    case expanded(maxHeight: CGFloat)
    case collapsedToInlineSummary
    case collapsedToSheetSummary
}

enum PhoneApprovalCardLayout {
    static let maximumExpandedHeight: CGFloat = 240
    static let minimumExpandedHeight: CGFloat = 156
    static let minimumTimelineHeight: CGFloat = 180
    static let verticalChromeSpacing: CGFloat = 24
    static let maximumDetailHeightRatio: CGFloat = 0.36

    /// 基于详情容器和输入框的实测高度计算审批卡上限；空间不够时返回较小值，绝不硬保留最小高度。
    static func maximumCardHeight(
        availableDetailHeight: CGFloat,
        measuredComposerHeight: CGFloat,
        keyboardVisible: Bool
    ) -> CGFloat {
        guard !keyboardVisible else { return 0 }
        let remaining = availableDetailHeight
            - measuredComposerHeight
            - verticalChromeSpacing
            - minimumTimelineHeight
        return max(0, min(maximumExpandedHeight, availableDetailHeight * maximumDetailHeightRatio, remaining))
    }

    static func displayMode(
        maximumHeight: CGFloat,
        isManuallyCollapsed: Bool,
        keyboardVisible: Bool,
        isAccessibilitySize: Bool
    ) -> PhoneApprovalCardDisplayMode {
        if keyboardVisible {
            return isAccessibilitySize ? .collapsedToSheetSummary : .collapsedToInlineSummary
        }
        if isAccessibilitySize || maximumHeight < minimumExpandedHeight {
            return .collapsedToSheetSummary
        }
        if isManuallyCollapsed {
            return .collapsedToInlineSummary
        }
        return .expanded(maxHeight: maximumHeight)
    }
}

struct PendingApprovalActionCard: View {
    @ScaledMetric(relativeTo: .footnote) private var commandSize: CGFloat = 13
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.phoneConversationKeyboardVisible) private var phoneKeyboardVisible
    @Environment(\.phoneApprovalMaximumHeight) private var phoneApprovalMaximumHeight
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let approval: ApprovalSummary
    let runtimePresentation: SessionRuntimePresentation
    let isSendingDecision: Bool
    let onDecision: (String) -> Void

    @State private var persistentGrant: PersistentPermissionGrant?
    @State private var isDetailsExpanded = false
    @State private var isPhoneCardCollapsed = false
    @State private var showsPhoneApprovalSheet = false

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)

        Group {
            if let maximumHeight = phoneApprovalMaximumHeight {
                phoneCard(maximumHeight: maximumHeight, tokens: tokens)
            } else {
                legacyCard(tokens: tokens)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(AgentRequestCardSurface(tokens: tokens, borderColor: tokens.border))
        .accessibilityElement(children: .contain)
        .sheet(item: $persistentGrant) { grant in
            PersistentPermissionConfirmationSheet(grant: grant) {
                onDecision("acceptWithPermissionUpdate")
            }
            .environmentObject(themeStore)
        }
    }

    private func legacyCard(tokens: ThemeTokens) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            approvalHeader(tokens: tokens)
            approvalContent(tokens: tokens, scrollsDetails: true)
            approvalButtons(tokens: tokens)
            primaryApprovalButtons(tokens: tokens)
        }
        .padding(16)
    }

    private func phoneCard(maximumHeight: CGFloat, tokens: ThemeTokens) -> some View {
        let mode = PhoneApprovalCardLayout.displayMode(
            maximumHeight: maximumHeight,
            isManuallyCollapsed: isPhoneCardCollapsed,
            keyboardVisible: phoneKeyboardVisible == true,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )
        return Group {
            switch mode {
            case .collapsedToInlineSummary, .collapsedToSheetSummary:
                phoneSummaryButton(
                    opensSheet: mode == .collapsedToSheetSummary,
                    tokens: tokens
                )
            case .expanded(let resolvedMaxHeight):
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        approvalHeader(tokens: tokens)
                        Button {
                            isPhoneCardCollapsed = true
                        } label: {
                            Image(systemName: "chevron.up")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.text("ui.hide_details"))
                        .accessibilityIdentifier("approval.collapseCard")
                    }
                    // 正文和扩展授权共用一个滚动区。一次允许和拒绝固定在卡片底部。
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            approvalContent(tokens: tokens, scrollsDetails: false)
                            approvalButtons(tokens: tokens)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    primaryApprovalButtons(tokens: tokens)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .frame(maxHeight: resolvedMaxHeight)
            }
        }
        .onChange(of: approval.id) { _, _ in
            // 只对当前审批保留折叠和确认状态。新请求到达时丢弃上一个确认入口。
            isPhoneCardCollapsed = false
            isDetailsExpanded = false
            persistentGrant = nil
            showsPhoneApprovalSheet = false
        }
        .sheet(isPresented: $showsPhoneApprovalSheet) {
            NavigationStack {
                ScrollView {
                    PendingApprovalActionCard(
                        approval: approval,
                        runtimePresentation: runtimePresentation,
                        isSendingDecision: isSendingDecision,
                        onDecision: onDecision
                    )
                    .environment(\.phoneApprovalMaximumHeight, nil)
                    .padding()
                }
                .navigationTitle(L10n.text("ui.waiting_for_approval"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.text("ui.done")) {
                            showsPhoneApprovalSheet = false
                        }
                    }
                }
            }
            .presentationDragIndicator(.visible)
        }
    }

    private func phoneSummaryButton(opensSheet: Bool, tokens: ThemeTokens) -> some View {
        Button {
            isPhoneCardCollapsed = false
            if phoneKeyboardVisible == true {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                if opensSheet {
                    showsPhoneApprovalSheet = true
                }
            } else if opensSheet {
                showsPhoneApprovalSheet = true
            }
        } label: {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("\(approvalHeaderTitle) · \(kindLabel)", systemImage: "exclamationmark.shield")
                        .font(themeStore.uiFont(.subheadline, weight: .semibold))
                        .foregroundStyle(tokens.primaryText)
                        .lineLimit(approval.isFromSubagent ? nil : 2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if approval.kind == CodexMCPToolApprovalProtocol.kind {
                        approvalSummary(tokens: tokens)
                    }
                    if let riskLabel {
                        Text(riskLabel)
                            .font(themeStore.uiFont(.caption2, weight: .semibold))
                            .foregroundStyle(riskTone(tokens: tokens))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(riskTone(tokens: tokens).opacity(0.10), in: Capsule())
                            .overlay {
                                Capsule()
                                    .strokeBorder(riskTone(tokens: tokens).opacity(0.24), lineWidth: 1)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .foregroundStyle(tokens.secondaryText)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(L10n.text("ui.show_details"))
        .accessibilityIdentifier("approval.expandCard")
    }

    @ViewBuilder
    private func approvalContent(tokens: ThemeTokens, scrollsDetails: Bool) -> some View {
        approvalSummary(tokens: tokens)
        if let previewText {
            approvalDetailsDisclosure(previewText, tokens: tokens, scrollsDetails: scrollsDetails)
        }
        if !approval.hasDecisionContext {
            missingContextWarning(tokens: tokens)
        }
        if isSendingDecision {
            sendingDecisionStatus(tokens: tokens)
        }
    }

    private var previewText: String? {
        if let body = approval.body?.trimmingCharacters(in: .whitespacesAndNewlines), !body.isEmpty {
            return body
        }
        let title = approval.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title == summaryTitle ? nil : title
    }

    private var summaryTitle: String {
        switch approval.kind {
        case "command":
            return L10n.text("ui.agent_requests_to_execute_a_command")
        case "file_change":
            return L10n.text("ui.agent_requests_to_modify_a_file")
        case "permission":
            return L10n.text("ui.agent_requests_elevated_privileges")
        default:
            return approval.title
        }
    }

    private var kindLabel: String {
        switch approval.kind {
        case "command":
            return L10n.text("ui.command")
        case "file_change":
            return L10n.text("ui.file_changes")
        case "permission":
            return L10n.text("ui.permissions_request_approval")
        case "mcp_elicitation", CodexMCPToolApprovalProtocol.kind:
            return L10n.text("ui.mcp_service")
        default:
            return approval.kind.replacingOccurrences(of: "_", with: " ")
        }
    }

    private var riskLabel: String? {
        guard let risk = approval.risk?.trimmingCharacters(in: .whitespacesAndNewlines), !risk.isEmpty else {
            return nil
        }
        return L10n.format("ui.risk_badge_value", ApprovalRiskText.localized(risk))
    }

    private func riskTone(tokens: ThemeTokens) -> Color {
        switch approval.risk?.lowercased() {
        case "high", "critical", "danger":
            return .red
        case "low":
            return tokens.success
        default:
            return tokens.warning
        }
    }

    private var approvalHeaderTitle: String {
        if let name = approval.sourceSubagentDisplayName {
            return L10n.format("ui.sub_agent_approval_from", name)
        }
        if runtimePresentation.kind == .antigravity,
           let name = SwarmMemberPresentation.memberLabel(from: approval.title, approval.body) {
            return L10n.format("ui.sub_agent_approval_from", name)
        }
        return L10n.text("ui.waiting_for_approval")
    }

    private func approvalHeader(tokens: ThemeTokens) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Label(approvalHeaderTitle, systemImage: "exclamationmark.shield")
                .font(themeStore.uiFont(.caption, weight: .semibold))
                .foregroundStyle(tokens.secondaryText)
                .lineLimit(approval.isFromSubagent ? nil : 1)
                .fixedSize(horizontal: false, vertical: approval.isFromSubagent)
                .minimumScaleFactor(0.85)
                .accessibilityIdentifier(
                    approval.isFromSubagent ? "approval.subagentHeader" : "approval.sessionHeader"
                )

            if approval.kind != "command" {
                Text(kindLabel)
                    .font(themeStore.uiFont(.caption2, weight: .medium))
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let riskLabel {
                Text(riskLabel)
                    .font(themeStore.uiFont(.caption2, weight: .semibold))
                    .foregroundStyle(riskTone(tokens: tokens))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(riskTone(tokens: tokens).opacity(0.10), in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)
            }

            Spacer(minLength: 0)

            if let count = approval.count {
                Text(L10n.plural("ui.items_count", count: count))
                    .font(themeStore.uiFont(.caption2, weight: .medium))
                    .foregroundStyle(tokens.tertiaryText)
                    .fixedSize(horizontal: true, vertical: false)
            }

            AgentRequestRuntimeIcon(presentation: runtimePresentation, size: 26)
        }
    }

    private var mcpScopes: String {
        var scopes: [String] = []
        if approval.hasDecisionContext {
            if approval.canApproveOnce { scopes.append(L10n.text("ui.allow_once")) }
            if approval.canAcceptMCPToolForSession { scopes.append(L10n.text("ui.allow_for_this_session")) }
            if approval.canAlwaysAllowMCPTool { scopes.append(L10n.text("ui.always_allow_this_tool")) }
        }
        scopes.append(L10n.text("ui.reject"))
        return scopes.joined(separator: " · ")
    }

    @ViewBuilder
    private func approvalSummary(tokens: ThemeTokens) -> some View {
        Text(verbatim: summaryTitle)
            .font(themeStore.uiFont(.body, weight: .semibold))
            .foregroundStyle(tokens.primaryText)
            .fixedSize(horizontal: false, vertical: true)
        if approval.kind == CodexMCPToolApprovalProtocol.kind {
            Text(mcpScopes)
                .font(themeStore.uiFont(.caption))
                .foregroundStyle(tokens.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("approval.mcpScopes")
        }
    }

    private func approvalDetailsDisclosure(_ text: String, tokens: ThemeTokens, scrollsDetails: Bool) -> some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.92)) {
                    isDetailsExpanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    if approval.kind == "command", !isDetailsExpanded {
                        Text(verbatim: text)
                            .font(themeStore.codeFont(scaledMetric: commandSize))
                            .foregroundStyle(tokens.codeText)
                            .lineSpacing(3)
                            .lineLimit(horizontalSizeClass == .compact ? 3 : 4)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel(L10n.text("ui.approval_details"))
                            .accessibilityValue(text)
                    } else {
                        Text(L10n.text("ui.approval_details"))
                            .font(themeStore.uiFont(.subheadline, weight: .medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Image(systemName: "chevron.down")
                        .font(themeStore.uiFont(.caption, weight: .bold))
                        .foregroundStyle(tokens.secondaryText)
                        .rotationEffect(.degrees(isDetailsExpanded ? 180 : 0))
                }
                .foregroundStyle(tokens.primaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .accessibilityIdentifier("approval.details")
            .accessibilityHint(L10n.text(isDetailsExpanded ? "ui.hide_details" : "ui.show_details"))

            if isDetailsExpanded {
                Divider()
                    .overlay(tokens.border.opacity(0.7))

                Group {
                    if scrollsDetails {
                        ScrollView { approvalDetailsText(text, tokens: tokens) }
                            .frame(maxHeight: horizontalSizeClass == .compact ? 170 : 230)
                    } else {
                        approvalDetailsText(text, tokens: tokens)
                    }
                }
                .background(tokens.codeBlock)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(approval.kind == "command" ? tokens.codeBlock : tokens.elevatedSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func approvalDetailsText(_ text: String, tokens: ThemeTokens) -> some View {
        Text(verbatim: text)
            .font(themeStore.codeFont(scaledMetric: commandSize))
            .foregroundStyle(tokens.codeText)
            .lineSpacing(3)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
    }

    private func missingContextWarning(tokens: ThemeTokens) -> some View {
        Label(
            L10n.text("ui.claude_bridge_provides_no_verifiable_command_path_or"),
            systemImage: "exclamationmark.triangle.fill"
        )
        .font(themeStore.uiFont(.footnote, weight: .medium))
        .foregroundStyle(tokens.warning)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func sendingDecisionStatus(tokens: ThemeTokens) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(L10n.text("ui.approval_decision_is_being_sent"))
                .font(themeStore.uiFont(.footnote, weight: .medium))
        }
        .foregroundStyle(tokens.secondaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func approvalButtons(tokens: ThemeTokens) -> some View {
        if approval.canPersistPermission, let rules = approval.persistentPermissionRules {
            Button {
                persistentGrant = PersistentPermissionGrant(
                    id: approval.id,
                    approvalTitle: approval.title,
                    rules: rules
                )
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield")
                        .font(themeStore.uiFont(.caption, weight: .semibold))
                        .foregroundStyle(tokens.accent)
                        .frame(width: 24, height: 24)
                        .background(
                            tokens.elevatedSurface,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(tokens.border.opacity(0.8), lineWidth: 1)
                        }
                    Text(L10n.text("ui.always_allowed"))
                        .font(themeStore.uiFont(.subheadline, weight: .medium))
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(themeStore.uiFont(.caption, weight: .bold))
                        .foregroundStyle(tokens.secondaryText)
                }
                .foregroundStyle(tokens.primaryText)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(tokens.inputBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(tokens.border.opacity(0.75), lineWidth: 1)
                }
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
            .disabled(isSendingDecision || !approval.hasDecisionContext)
            .accessibilityIdentifier("approval.alwaysAllow")
            .accessibilityHint(L10n.text("ui.after_confirmation_write_the_precise_rules_suggested_by"))
        }

        if approval.canAcceptForSession {
            sessionTrustButton(
                title: L10n.text("ui.allow_for_this_session"),
                systemImage: "clock.badge.checkmark",
                decision: "acceptForSession",
                identifier: "approval.allowForSession",
                accessibilityHint: nil,
                tokens: tokens
            )
        }

        if approval.canAcceptAlways {
            let alwaysTitle: String = {
                if let label = approval.alwaysAllowLabel, !label.isEmpty {
                    return "\(L10n.text("ui.always_allowed")) (\(label))"
                }
                return L10n.text("ui.always_allowed")
            }()
            sessionTrustButton(
                title: alwaysTitle,
                systemImage: "checkmark.shield",
                decision: "acceptAlways",
                identifier: "approval.allowAlways",
                accessibilityHint: approval.alwaysAllowScopeNotice ?? approval.alwaysAllowLabel,
                tokens: tokens
            )
            if let scopeNotice = approval.alwaysAllowScopeNotice {
                Label(scopeNotice, systemImage: "info.circle")
                    .font(themeStore.uiFont(.footnote))
                    .foregroundStyle(tokens.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("approval.allowAlwaysScopeNotice")
            }
        }
    }

    @ViewBuilder
    private func primaryApprovalButtons(tokens: ThemeTokens) -> some View {
        if approval.canAcceptMCPToolForSession || approval.canAlwaysAllowMCPTool {
            HStack(spacing: 8) {
                immediateApprovalButtons(tokens: tokens)
                MCPTrustOptions(approval: approval, isSending: isSendingDecision, onDecision: onDecision)
                    .id(approval)
            }
        } else {
            immediateApprovalButtons(tokens: tokens)
        }
    }

    @ViewBuilder
    private func immediateApprovalButtons(tokens: ThemeTokens) -> some View {
        if approval.canApproveOnce {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    approveButton(tokens: tokens)
                    rejectButton(tokens: tokens)
                }

                VStack(spacing: 10) {
                    approveButton(tokens: tokens)
                    rejectButton(tokens: tokens)
                }
            }
        } else {
            rejectButton(tokens: tokens)
        }
    }

    private func sessionTrustButton(
        title: String,
        systemImage: String,
        decision: String,
        identifier: String,
        accessibilityHint: String?,
        tokens: ThemeTokens
    ) -> some View {
        Button {
            onDecision(decision)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(themeStore.uiFont(.caption, weight: .semibold))
                    .foregroundStyle(tokens.accent)
                    .frame(width: 24, height: 24)
                    .background(
                        tokens.elevatedSurface,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(tokens.border.opacity(0.8), lineWidth: 1)
                    }
                Text(title)
                    .font(themeStore.uiFont(.subheadline, weight: .medium))
                    .foregroundStyle(tokens.primaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(tokens.inputBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tokens.border.opacity(0.75), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .disabled(isSendingDecision || !approval.hasDecisionContext)
        .accessibilityIdentifier(identifier)
        .accessibilityHint(accessibilityHint ?? "")
    }

    private func rejectButton(tokens: ThemeTokens) -> some View {
        Button(role: .destructive) {
            onDecision("decline")
        } label: {
            Text(L10n.text("ui.reject"))
                .font(themeStore.uiFont(.subheadline, weight: .medium))
                .foregroundStyle(tokens.primaryText)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(tokens.selectionFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .disabled(isSendingDecision)
        .accessibilityIdentifier("approval.reject")
        .accessibilityLabel(L10n.text("ui.deny_approval"))
        .accessibilityHint(L10n.text("ui.deny_is_always_available"))
    }

    private func approveButton(tokens: ThemeTokens) -> some View {
        let isEnabled = !isSendingDecision && approval.hasDecisionContext
        let title = approval.kind == CodexMCPToolApprovalProtocol.kind
            ? L10n.text("ui.allow_once")
            : L10n.text("ui.approve_once")
        return Button {
            onDecision("accept")
        } label: {
            Text(title)
                .font(themeStore.uiFont(.subheadline, weight: .medium))
                .foregroundStyle(isEnabled ? tokens.accentText : tokens.tertiaryText)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    isEnabled ? tokens.accent.opacity(0.10) : tokens.selectionFill,
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .disabled(!isEnabled)
        .accessibilityIdentifier("approval.approveOnce")
        .accessibilityLabel(approval.kind == CodexMCPToolApprovalProtocol.kind ? title : L10n.text("ui.approval_36f0d72e"))
        .accessibilityValue(approval.hasDecisionContext ? L10n.text("ui.available") : L10n.text("ui.approval_details_not_available"))
        .accessibilityHint(approval.hasDecisionContext ? L10n.text("ui.approve_this_request") : L10n.text("ui.approval_details_are_missing_and_cannot_be_approved"))
    }
}

/// 操作范围不会随同位置的新请求复用。只有显式确认后才发出长期授权。
private struct MCPTrustOptions: View {
    let approval: ApprovalSummary
    let isSending: Bool
    let onDecision: (String) -> Void
    @State private var showingOptions = false
    @State private var confirmationReady = false
    @State private var choice: Scope?

    private enum Scope: String, CaseIterable {
        case session = "acceptForSession"
        case always = "acceptAlways"

        var title: String {
            self == .session ? L10n.text("ui.allow_for_this_session") : L10n.text("ui.always_allow_this_tool")
        }

        var notice: String {
            self == .session ? L10n.text("ui.mcp_session_permission_notice") : L10n.text("ui.mcp_always_permission_notice")
        }

        func supported(by approval: ApprovalSummary) -> Bool {
            self == .session ? approval.canAcceptMCPToolForSession : approval.canAlwaysAllowMCPTool
        }
    }

    var body: some View {
        Button {
            choice = nil
            confirmationReady = false
            showingOptions = true
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text("ui.mcp_more_permissions"))
        .accessibilityIdentifier("approval.mcpOptions")
        .disabled(isSending || !approval.hasDecisionContext)
        .sheet(isPresented: $showingOptions) {
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(verbatim: approval.title)
                            .font(.headline)
                        if let choice {
                            Text(choice.notice)
                                .font(.body)
                                .accessibilityIdentifier("approval.mcpScopeNotice")
                        } else {
                            ForEach(Scope.allCases.filter { $0.supported(by: approval) }, id: \.rawValue) { scope in
                                Button {
                                    choice = scope
                                } label: {
                                    HStack {
                                        Text(scope.title)
                                        Spacer()
                                        Image(systemName: "chevron.right").accessibilityHidden(true)
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .accessibilityIdentifier(scope == .session ? "approval.allowMCPForSession" : "approval.alwaysAllowMCPTool")
                                .accessibilityHint(scope.notice)
                            }
                            Text(L10n.text("ui.codex_saves_this_choice_on_the_mac"))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let choice {
                        confirmationButton(for: choice)
                    }
                }
                .navigationTitle(choice == nil ? L10n.text("ui.mcp_more_permissions") : L10n.text("ui.confirm_permission"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.text("ui.cancel")) { showingOptions = false }
                            .accessibilityIdentifier("approval.cancelMCPTrust")
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    // 确认键固定在底部，避开上一页两行选项。小窗口或辅助字号可能使热区重叠，
    // 在连续点按结束前保持禁用，不能让选择范围的第二次点按直接授予权限。
    private func confirmationButton(for scope: Scope) -> some View {
        Button {
            guard confirmationReady, choice == scope, scope.supported(by: approval),
                  approval.hasDecisionContext, !isSending, showingOptions else { return }
            confirmationReady = false
            showingOptions = false
            onDecision(scope.rawValue)
        } label: {
            Text(scope.title)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!confirmationReady || isSending || !approval.hasDecisionContext || !scope.supported(by: approval))
        .accessibilityIdentifier("approval.confirmMCPTrust")
        .padding()
        .task(id: scope) {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard !Task.isCancelled, showingOptions, choice == scope else { return }
            confirmationReady = true
        }
    }
}

struct PersistentPermissionGrant: Identifiable {
    let id: String
    let approvalTitle: String
    let rules: [String]
}

struct PersistentPermissionConfirmationSheet: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let grant: PersistentPermissionGrant
    let onConfirm: () -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(L10n.text("ui.current_request"), systemImage: "exclamationmark.shield")
                            .font(themeStore.uiFont(.caption, weight: .semibold))
                            .foregroundStyle(tokens.secondaryText)
                        Text(grant.approvalTitle)
                            .font(themeStore.uiFont(.body, weight: .semibold))
                            .foregroundStyle(tokens.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(AgentRequestCardSurface(tokens: tokens, borderColor: tokens.border))

                    VStack(alignment: .leading, spacing: 8) {
                        Text(L10n.text("ui.will_always_be_allowed"))
                            .font(themeStore.uiFont(.caption, weight: .semibold))
                            .foregroundStyle(tokens.secondaryText)
                        ForEach(Array(grant.rules.enumerated()), id: \.offset) { index, rule in
                            HStack(spacing: 10) {
                                Text("\(index + 1)")
                                    .font(themeStore.uiFont(.caption, weight: .semibold))
                                    .foregroundStyle(tokens.secondaryText)
                                    .frame(width: 24, height: 24)
                                    .background(
                                        tokens.elevatedSurface,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(tokens.border.opacity(0.8), lineWidth: 1)
                                    }
                                Text(rule)
                                    .font(themeStore.codeFont(.footnote))
                                    .foregroundStyle(tokens.primaryText)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(
                                tokens.inputBackground,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(tokens.border.opacity(0.75), lineWidth: 1)
                            }
                        }
                        Text(L10n.text("ui.claude_will_append_the_above_precise_rules_to"))
                            .font(themeStore.uiFont(.caption))
                            .foregroundStyle(tokens.secondaryText)
                            .padding(.top, 2)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(AgentRequestCardSurface(tokens: tokens, borderColor: tokens.border))
                }
                .padding(16)
            }
            .background(tokens.background)
            .navigationTitle(L10n.text("ui.confirm_always_allow"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("ui.confirm_permission")) {
                        onConfirm()
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.large])
    }
}

struct PendingUserInputDraft: Equatable {
    private(set) var selectedAnswers: [String: Set<String>] = [:]
    private(set) var freeformAnswers: [String: String] = [:]

    mutating func toggleOption(_ label: String, for question: AgentUserInputQuestion) {
        if question.allowsMultipleSelection {
            if selectedAnswers[question.id, default: []].contains(label) {
                selectedAnswers[question.id, default: []].remove(label)
            } else {
                selectedAnswers[question.id, default: []].insert(label)
            }
        } else {
            selectedAnswers[question.id] = [label]
            // 单选题选中预设项时清空同一题的自定义文本，避免无意间拼接两份回答。
            freeformAnswers.removeValue(forKey: question.id)
        }
    }

    mutating func setFreeformAnswer(_ answer: String, for questionID: String) {
        freeformAnswers[questionID] = answer
    }

    mutating func setFreeformAnswer(_ answer: String, for question: AgentUserInputQuestion) {
        freeformAnswers[question.id] = answer
        if !question.allowsMultipleSelection,
           !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selectedAnswers.removeValue(forKey: question.id)
        }
    }

    mutating func clearAnswer(for questionID: String) {
        selectedAnswers.removeValue(forKey: questionID)
        freeformAnswers.removeValue(forKey: questionID)
    }

    func isSelected(_ label: String, for questionID: String) -> Bool {
        selectedAnswers[questionID, default: []].contains(label)
    }

    func freeformAnswer(for questionID: String) -> String {
        freeformAnswers[questionID] ?? ""
    }

    func hasAnswer(for question: AgentUserInputQuestion) -> Bool {
        answers(for: question) != nil
    }

    func hasAnyAnswer(in request: AgentUserInputRequest, excluding excludedQuestionID: String? = nil) -> Bool {
        request.questions.contains { question in
            guard question.id != excludedQuestionID else { return false }
            return hasAnswer(for: question)
        }
    }

    func answerPayload(for request: AgentUserInputRequest) -> [String: [String]] {
        var payload: [String: [String]] = [:]
        for question in request.questions {
            payload[question.id] = answers(for: question)
        }
        return payload
    }

    func isValid(_ question: AgentUserInputQuestion) -> Bool {
        question.agyField?.accepts(answers(for: question) ?? []) ?? true
    }

    func validFormAnswers(for request: AgentUserInputRequest, excluding id: String? = nil) -> Bool {
        request.questions.allSatisfy { $0.id == id || isValid($0) }
    }

    func canSubmit(_ request: AgentUserInputRequest) -> Bool {
        guard !request.questions.isEmpty else { return true }
        if request.questions.first?.agyField != nil {
            return hasAnyAnswer(in: request) && validFormAnswers(for: request)
        }
        return request.questions.allSatisfy { hasAnswer(for: $0) }
    }

    private func answers(for question: AgentUserInputQuestion) -> [String]? {
        let selected = selectedAnswers[question.id] ?? []
        // 选项按服务端给出的顺序生成 payload；Set 只用于去重和快速切换，不能决定传输顺序。
        var values = question.options.map(\.label).filter { selected.contains($0) }
        let freeform = freeformAnswer(for: question.id).trimmingCharacters(in: .whitespacesAndNewlines)
        if !freeform.isEmpty {
            values.append(freeform)
        }
        if values.isEmpty && question.agyField?.submitsEmptyArray != true { return nil }
        return values
    }
}

struct PendingUserInputPresentation: Identifiable, Equatable {
    let request: AgentUserInputRequest
    let runtimePresentation: SessionRuntimePresentation

    var id: String {
        Self.id(for: request)
    }

    static func id(for request: AgentUserInputRequest) -> String {
        let parts: [String?] = [request.threadID, request.turnID, request.id, request.itemID, request.sourceMemberID]
        return parts.map { value in
            value.map { "\($0.utf8.count):\($0)" } ?? "-"
        }.joined()
    }
}

struct PendingUserInputFormState: Equatable {
    private(set) var activePresentationID: String?
    var draft = PendingUserInputDraft()

    @discardableResult
    mutating func resetIfSessionChanged(from previousSessionID: SessionID?, to currentSessionID: SessionID?) -> Bool {
        // previous 为 nil 也可能只是横竖屏导致 View 重建，不能据此清空刚从内存缓存恢复的答案。
        guard let previousSessionID, previousSessionID != currentSessionID else {
            return false
        }
        resetForSessionChange()
        return true
    }

    mutating func activate(_ presentationID: String) {
        guard activePresentationID != presentationID else {
            return
        }
        // 同一请求关闭再打开要保留答案；只有 thread/request 真正变化时才清空。
        activePresentationID = presentationID
        draft = PendingUserInputDraft()
    }

    mutating func synchronize(
        _ next: PendingUserInputPresentation, narrow: Bool, presented: PendingUserInputPresentation?
    ) -> PendingUserInputPresentation? {
        activate(next.id)
        // A progress shortcut can also open a sheet above the wide inline form.
        return narrow || presented != nil ? next : nil
    }

    mutating func resetForSessionChange() {
        activePresentationID = nil
        draft = PendingUserInputDraft()
    }
}

struct PendingUserInputSelectionIdentity: Equatable {
    let sessionID: SessionID?
    let requestPresentationID: String?
}

private extension AgentUserInputRequest {
    // 仅将同一前缀、逐题连续编号的短题头并入进度，保留每道题的完整正文。
    func numberedHeader(at index: Int) -> String? {
        guard questions.count > 1, questions.indices.contains(index) else { return nil }
        let header = questions[index].header.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = header.dropLast(String(index + 1).count)
        guard prefix.count <= 10, questions.enumerated().allSatisfy({ offset, question in
            let title = question.header.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = question.question.trimmingCharacters(in: .whitespacesAndNewlines)
            return !prompt.isEmpty && title != prompt && title == "\(prefix)\(offset + 1)"
        }) else { return nil }
        return header
    }
}

struct PendingUserInputActionCard: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedQuestionID: String?
    @State private var stepIndex = 0
    let request: AgentUserInputRequest
    let runtimePresentation: SessionRuntimePresentation
    let isSubmitting: Bool
    @Binding var draft: PendingUserInputDraft
    var onCancel: (() -> Bool)?
    let onSubmit: ([String: [String]]) -> Bool

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let totalSteps = max(1, request.questions.count)
        let clampedStep = min(max(stepIndex, 0), totalSteps - 1)
        let allowsEmptySubmission = runtimePresentation.brandMark != .deepSeek

        VStack(alignment: .leading, spacing: 14) {
            PendingUserInputHeader(
                request: request,
                runtimePresentation: runtimePresentation,
                isSubmitting: isSubmitting,
                showsSectionLabel: true,
                stepIndex: $stepIndex,
                onStepWillChange: { focusedQuestionID = nil }
            )
            AgentQuestionStepBody(
                request: request,
                stepIndex: clampedStep,
                isDisabled: isSubmitting,
                draft: $draft,
                focusedQuestionID: $focusedQuestionID,
                numberedHeader: request.numberedHeader(at: clampedStep),
                onPrimaryStepAction: {
                    if clampedStep >= totalSteps - 1 {
                        _ = onSubmit(draft.answerPayload(for: request))
                    } else {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                            stepIndex = clampedStep + 1
                        }
                    }
                }
            )
            AgentQuestionStepActionBar(
                request: request,
                stepIndex: $stepIndex,
                isSubmitting: isSubmitting,
                allowsEmptySubmission: allowsEmptySubmission,
                draft: $draft,
                onPrepareAction: { focusedQuestionID = nil },
                onCancel: onCancel,
                onSubmit: onSubmit
            )
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(
            AgentRequestCardSurface(
                tokens: tokens,
                borderColor: tokens.border
            )
        )
        .onChange(of: request.id) { _, _ in
            stepIndex = 0
        }
        .onChange(of: request.questions.count) { _, newCount in
            if stepIndex >= max(1, newCount) {
                stepIndex = max(0, newCount - 1)
            }
        }
    }
}

struct PendingUserInputResumeButton: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let request: AgentUserInputRequest
    let runtimePresentation: SessionRuntimePresentation
    let isSubmitting: Bool
    let action: () -> Void

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "questionmark.bubble")
                    .font(themeStore.uiFont(.callout, weight: .semibold))
                    .foregroundStyle(tokens.accent)
                    .frame(width: 28, height: 28)
                    .background(
                        tokens.elevatedSurface,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("ui.continue_filling_supplementary_information"))
                        .font(themeStore.uiFont(.subheadline, weight: .semibold))
                        .foregroundStyle(tokens.primaryText)
                    Text(request.title)
                        .font(themeStore.uiFont(.caption))
                        .foregroundStyle(tokens.secondaryText)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                AgentRequestRuntimeIcon(presentation: runtimePresentation, size: 26)
                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "chevron.up")
                        .font(themeStore.uiFont(.caption2, weight: .bold))
                        .foregroundStyle(tokens.tertiaryText)
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 56)
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .modifier(
            AgentRequestCardSurface(
                tokens: tokens,
                borderColor: tokens.border
            )
        )
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .disabled(isSubmitting)
        .accessibilityLabel(L10n.text("ui.continue_filling_supplementary_information"))
        .accessibilityValue(request.title)
    }
}

struct PendingUserInputSheet: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedQuestionID: String?
    @State private var stepIndex = 0
    let presentation: PendingUserInputPresentation
    let isSubmitting: Bool
    @Binding var draft: PendingUserInputDraft
    var onCancel: (() -> Bool)?
    let onSubmit: ([String: [String]]) -> Bool

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let request = presentation.request
        let totalSteps = max(1, request.questions.count)
        let clampedStep = min(max(stepIndex, 0), totalSteps - 1)
        let allowsEmptySubmission = presentation.runtimePresentation.brandMark != .deepSeek

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let member = request.sourceMemberID {
                        MemberQuestionAttribution(parent: request.threadID, member: member)
                    }
                    PendingUserInputHeader(
                        request: request,
                        runtimePresentation: presentation.runtimePresentation,
                        isSubmitting: isSubmitting,
                        showsSectionLabel: false,
                        stepIndex: $stepIndex,
                        onStepWillChange: { focusedQuestionID = nil }
                    )
                    AgentQuestionStepBody(
                        request: request,
                        stepIndex: clampedStep,
                        isDisabled: isSubmitting,
                        draft: $draft,
                        focusedQuestionID: $focusedQuestionID,
                        numberedHeader: request.numberedHeader(at: clampedStep),
                        onPrimaryStepAction: {
                            if clampedStep >= totalSteps - 1 {
                                _ = submitAndDismiss(draft.answerPayload(for: request))
                            } else {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                                    stepIndex = clampedStep + 1
                                }
                            }
                        }
                    )
                }
                .frame(maxWidth: 640, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                AgentQuestionStepActionBar(
                    request: request,
                    stepIndex: $stepIndex,
                    isSubmitting: isSubmitting,
                    allowsEmptySubmission: allowsEmptySubmission,
                    draft: $draft,
                    onPrepareAction: { focusedQuestionID = nil },
                    onCancel: {
                        guard onCancel?() == true else { return false }
                        dismiss()
                        return true
                    },
                    onSubmit: submitAndDismiss
                )
                .frame(maxWidth: 640)
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background {
                    if reduceTransparency {
                        tokens.background
                    } else {
                        Rectangle()
                            .fill(WorkbenchMaterial.surface)
                            .overlay(tokens.background.opacity(colorScheme == .light ? 0.76 : 0.62))
                    }
                }
                .shadow(color: .black.opacity(tokens.resolvedScheme == .light ? 0.08 : 0.24), radius: 12, y: -3)
            }
            .background(tokens.background)
            .navigationTitle(L10n.text("ui.supplementary_information"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("ui.close")) {
                        focusedQuestionID = nil
                        dismiss()
                    }
                }
            }
            .onChange(of: request.id) { _, _ in
                stepIndex = 0
            }
        }
        // 只使用 .large，杜绝横屏 .medium 半高把底部输入框和按钮裁切遮挡。
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func submitAndDismiss(_ answers: [String: [String]]) -> Bool {
        focusedQuestionID = nil
        let accepted = onSubmit(answers)
        if accepted {
            dismiss()
        }
        return accepted
    }
}

private struct PendingUserInputHeader: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    let request: AgentUserInputRequest
    let runtimePresentation: SessionRuntimePresentation
    let isSubmitting: Bool
    let showsSectionLabel: Bool
    @Binding var stepIndex: Int
    var onStepWillChange: (() -> Void)?

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        HStack(alignment: .center, spacing: 8) {
            if showsSectionLabel {
                Label(L10n.text("ui.supplementary_information"), systemImage: "questionmark.bubble")
                    .font(themeStore.uiFont(.caption, weight: .semibold))
                    .foregroundStyle(tokens.secondaryText)
            } else {
                AgentRequestRuntimeIcon(presentation: runtimePresentation, size: 26)
            }

            if isSubmitting {
                Label(L10n.text("ui.answer_sent"), systemImage: "hourglass")
                    .font(themeStore.uiFont(.caption2))
                    .foregroundStyle(tokens.secondaryText)
            }

            Spacer(minLength: 0)

            AgentQuestionStepPager(
                stepIndex: $stepIndex,
                totalSteps: request.questions.count,
                numberedHeader: request.numberedHeader(at: stepIndex),
                onStepWillChange: onStepWillChange
            )

            if showsSectionLabel {
                AgentRequestRuntimeIcon(presentation: runtimePresentation, size: 26)
            }
        }
    }
}

struct PendingUserInputQuestionFocusModifier: ViewModifier {
    let questionID: String
    let focusedQuestionID: FocusState<String?>.Binding?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let focusedQuestionID {
            content.focused(focusedQuestionID, equals: questionID)
        } else {
            content
        }
    }
}
