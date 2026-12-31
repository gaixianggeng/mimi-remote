import Foundation

struct ConversationTimelineItemBuilder {
    static func items(
        from messages: [ConversationMessage],
        provider: ConversationTimelineProvider = .codex,
        showsDetailedTranscript: Bool = false,
        expandedProcessMessageIDs: Set<UUID> = [],
        collapsedProcessMessageIDs: Set<UUID> = [],
        activeTurn: ConversationTimelineActiveTurn? = nil
    ) -> [ConversationTimelineItem] {
        let lifecycles = effectiveTurnLifecycles(in: messages)
        var result: [ConversationTimelineItem] = []
        var pendingFileIDs: [UUID] = []
        var pendingFileTurnID: TurnID?
        var pendingTurnHints: [ConversationMessage] = []
        var pendingHintTurnID: TurnID?
        var index = messages.startIndex

        func flushFileChanges() {
            guard !pendingFileIDs.isEmpty else { return }
            result.append(.fileChanges(ConversationFileChanges(messageIDs: pendingFileIDs)))
            pendingFileIDs.removeAll()
        }

        func flushTurnHints() {
            guard !pendingTurnHints.isEmpty else { return }
            // 文件入口也是本轮结果，必须先于「下一步」卡片展示。
            flushFileChanges()
            result.append(contentsOf: pendingTurnHints.map { .message($0) })
            pendingTurnHints.removeAll()
            pendingHintTurnID = nil
        }

        while index < messages.endIndex {
            let message = messages[index]
            // 缺失 turnID 也不能把文件入口接到下一段已知轮次之后。
            if message.role == .user || message.turnID != pendingFileTurnID {
                flushFileChanges()
            }
            // 只在明确相同的回合内延后；用户消息和缺失 ID 都是边界，不能猜测旧记录所属轮次。
            if message.role == .user || message.turnID != pendingHintTurnID {
                flushTurnHints()
            }
            if message.role != .user, message.activityPayload?.turnHint?.kind == .nextStep,
               let turnID = message.turnID, !turnID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // wrap_up 后仍可能继续输出正文，保留原始身份并在每次投影时将卡片留在本轮底部。
                pendingHintTurnID = turnID
                pendingTurnHints.append(message)
                index += 1
                continue
            }
            guard isProcessMessage(message) else {
                result.append(.message(message))
                if message.role == .assistant, message.kind == .message, !pendingFileIDs.isEmpty {
                    flushFileChanges()
                }
                index += 1
                continue
            }

            var children: [ConversationMessage] = []
            while index < messages.endIndex, isProcessMessage(messages[index]),
                  messages[index].turnID == message.turnID {
                children.append(messages[index])
                index += 1
            }
            let lifecycle = message.turnID.flatMap { lifecycles[$0] }
                ?? fallbackTurnLifecycle(for: children, nextIndex: index, messages: messages)
            // 所有进行中与已完成的轮次一律默认收起过程步骤（命令行、查看/修改文件、思考等）；
            // 仅用户手动点击「查看过程」展开或开启完整记录时展开，按原始消息 ID 记录，
            // 后续流式/增量更新与历史前插均不重置用户手动展开状态。
            let expanded = showsDetailedTranscript
                || children.contains { expandedProcessMessageIDs.contains($0.id) }
            let group = ConversationProcessGroup(messages: children, lifecycle: lifecycle, isExpanded: expanded)
            result.append(.processGroup(group))
            if expanded {
                result.append(contentsOf: children.map { isActivityMessage($0) ? .activity($0) : .processMessage($0) })
            }
            pendingFileTurnID = message.turnID
            pendingFileIDs.append(contentsOf: group.fileMessageIDs)
        }
        // 失败、中断或没有最终答复时，文件结果仍有入口，不依赖模型一定给出 final。
        flushFileChanges()
        flushTurnHints()
        return result
    }

    private static func isProcessMessage(_ message: ConversationMessage) -> Bool {
        guard message.role != .user else { return false }
        // 回合提示沿用 tool activity 的协议投影，但必须作为独立卡片留在主时间线。
        if message.activityPayload?.turnHint != nil
            || message.activityPayload?.asyncQuestion != nil
            || message.activityPayload?.needsDesktopWorktreeNotice == true { return false }
        switch message.kind {
        case .plan:
            // turn/plan/updated 是执行步骤；独立 plan item 是交给用户阅读的完整计划。
            return message.itemID == "turn-plan"
        case .reasoningSummary, .commandSummary, .fileChangeSummary, .context:
            return true
        case .approval, .userInput:
            return isResolvedInteractionMessage(message)
        case .commentary, .message, .questionReply, .warning, .error:
            // 阶段性文字汇报（commentary）、普通答复、异常与待处理交互始终留在主时间线可见；
            // 仅命令行、查看/修改文件、思考与已决交互收进「查看过程」。
            return false
        }
    }

    private static func isActivityMessage(_ message: ConversationMessage) -> Bool {
        switch message.kind {
        case .reasoningSummary, .commandSummary, .fileChangeSummary, .context: true
        default: message.activityPayload != nil
        }
    }

    private static func isResolvedInteractionMessage(_ message: ConversationMessage) -> Bool {
        switch message.kind {
        case .approval:
            return message.approvalOutcome != .pending
        case .userInput:
            return message.timelineUserInputOutcome != nil
        default: return false
        }
    }

    private static func isCompletedAssistantMessage(_ message: ConversationMessage) -> Bool {
        guard message.role == .assistant && message.kind == .message else {
            return false
        }
        return message.sendStatus == .confirmed || message.sendStatus == .sent
    }

    private static func effectiveTurnLifecycles(
        in messages: [ConversationMessage]
    ) -> [TurnID: ConversationTurnLifecycle] {
        struct LifecycleFacts {
            var hasFailed = false
            var hasInterrupted = false
            var hasCompleted = false
            var hasInProgress = false
            var hasCompletedAssistant = false
            var onlyUnknownOrMissingLifecycle = true
        }

        var factsByTurnID: [TurnID: LifecycleFacts] = [:]
        for message in messages {
            guard let turnID = message.turnID, !turnID.isEmpty else {
                continue
            }
            var facts = factsByTurnID[turnID] ?? LifecycleFacts()
            facts.hasFailed = facts.hasFailed
                || message.turnLifecycle == .failed
                || (message.role == .assistant && message.sendStatus == .failed)
            facts.hasInterrupted = facts.hasInterrupted || message.turnLifecycle == .interrupted
            facts.hasCompleted = facts.hasCompleted || message.turnLifecycle == .completed
            facts.hasInProgress = facts.hasInProgress
                || message.turnLifecycle == .inProgress
                || message.activityPayload?.isInProgress == true
            facts.hasCompletedAssistant = facts.hasCompletedAssistant || isCompletedAssistantMessage(message)
            if let lifecycle = message.turnLifecycle, lifecycle != .unknown {
                facts.onlyUnknownOrMissingLifecycle = false
            }
            factsByTurnID[turnID] = facts
        }

        var result: [TurnID: ConversationTurnLifecycle] = [:]
        for (turnID, facts) in factsByTurnID {
            if facts.hasFailed {
                result[turnID] = .failed
                continue
            }
            if facts.hasInterrupted {
                result[turnID] = .interrupted
                continue
            }
            if facts.hasCompleted {
                result[turnID] = .completed
                continue
            }
            // 旧 gateway 没有可靠 lifecycle 时才回退到 final；显式 inProgress 不能被提前收口。
            if facts.onlyUnknownOrMissingLifecycle, facts.hasCompletedAssistant {
                result[turnID] = .completed
                continue
            }
            result[turnID] = facts.hasInProgress ? .inProgress : .unknown
        }
        return result
    }

    private static func fallbackTurnLifecycle(
        for processMessages: [ConversationMessage],
        nextIndex: [ConversationMessage].Index,
        messages: [ConversationMessage]
    ) -> ConversationTurnLifecycle {
        guard processMessages.first?.turnID == nil,
              let next = messages[safe: nextIndex],
              next.role == .assistant else {
            return .unknown
        }
        if next.sendStatus == .failed {
            return .failed
        }
        return isCompletedAssistantMessage(next) ? .completed : .unknown
    }

}

private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension ConversationMessage {
    enum TimelineUserInputOutcome { case submitted, skipped }

    /// 旧版历史只保存当时语言的状态文案。只影响展示，不能据此提交、跳过或恢复请求。
    var timelineUserInputOutcome: TimelineUserInputOutcome? {
        guard kind == .userInput else { return nil }
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        for language in [AppLanguage.simplifiedChinese, .english] {
            if text.hasPrefix(L10n.text("ui.additional_information_has_been_submitted", language: language))
                || text.hasPrefix(L10n.text("ui.boot_input_submitted", language: language)) {
                return .submitted
            }
            if text.hasPrefix(L10n.text("ui.additional_information_skipped", language: language))
                || text.hasPrefix(L10n.text("ui.boot_input_skipped", language: language)) {
                return .skipped
            }
        }
        return nil
    }
}
