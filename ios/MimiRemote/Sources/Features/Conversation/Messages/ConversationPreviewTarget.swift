import SwiftUI

extension EnvironmentValues {
    @Entry var automaticPreviewMessageID: String? = nil
}

enum ConversationPreviewTarget {
    /// Use the published timeline, not the network buffer. Loading earlier pages,
    /// transient tool output, unfinished turns, and failed or interrupted turns
    /// never start an automatic preview.
    static func latestReply(in rows: [ConversationTimelineItem]) -> String? {
        var interruptedAssistantIDs: Set<String> = []
        var candidate: ConversationMessage?
        var candidateIndex: Int?

        for index in rows.indices.reversed() {
            switch rows[index] {
            case .message(let message):
                if message.role == .user { return nil }
                // 最新回合若已记录进行中、失败或中断，不能跳过它去展开更早的消息。
                if isNonCompletedLifecycle(message.turnLifecycle) { return nil }
                if message.role == .system {
                    if message.kind == .error || message.kind == .approval || message.kind == .userInput {
                        return nil
                    }
                    if message.kind == .warning {
                        for id in [message.stableID, message.itemID].compactMap({ $0 }) {
                            if id.hasSuffix("-interrupted") {
                                interruptedAssistantIDs.insert(String(id.dropLast("-interrupted".count)))
                            }
                        }
                    }
                    continue
                }
                guard message.activityPayload == nil else { continue }
                guard message.role == .assistant else { continue }
                guard message.sendStatus == .confirmed, message.kind != .error else { return nil }
                let id = message.stableID ?? message.id.uuidString
                if interruptedAssistantIDs.contains(id) { return nil }
                if let itemID = message.itemID, interruptedAssistantIDs.contains(itemID) { return nil }
                candidate = message
                candidateIndex = index
            case .processGroup(let group):
                if isNonCompletedLifecycle(group.lifecycle) { return nil }
            case .activity(let message), .processMessage(let message):
                if isNonCompletedLifecycle(message.turnLifecycle)
                    || message.activityPayload?.isInProgress == true {
                    return nil
                }
            case .fileChanges, .progress:
                continue
            }
            if candidate != nil { break }
        }

        guard let candidate, let candidateIndex else { return nil }
        // 同一回合更早的条目若已标记失败、中断或仍在执行，也不能把本条回复当作正常完成。
        if let turnID = normalizedTurnID(candidate.turnID) {
            for index in (0..<candidateIndex).reversed() {
                let row = rows[index]
                if case .message(let earlier) = row, earlier.role == .user {
                    if normalizedTurnID(earlier.turnID) == turnID,
                       isNonCompletedLifecycle(earlier.turnLifecycle) {
                        return nil
                    }
                    break
                }
                guard let rowTurn = normalizedTurnID(row.turnID) else { continue }
                guard rowTurn == turnID else { break }
                switch row {
                case .message(let earlier):
                    if earlier.kind == .error || isNonCompletedLifecycle(earlier.turnLifecycle) {
                        return nil
                    }
                case .processGroup(let group):
                    if isNonCompletedLifecycle(group.lifecycle) { return nil }
                case .activity(let earlier), .processMessage(let earlier):
                    if isNonCompletedLifecycle(earlier.turnLifecycle)
                        || earlier.activityPayload?.isInProgress == true {
                        return nil
                    }
                case .fileChanges, .progress:
                    continue
                }
            }
        }
        return candidate.stableID ?? candidate.id.uuidString
    }

    private static func isNonCompletedLifecycle(_ lifecycle: ConversationTurnLifecycle?) -> Bool {
        switch lifecycle {
        case .inProgress, .failed, .interrupted: true
        case .completed, .unknown, nil: false
        }
    }

    private static func normalizedTurnID(_ turnID: TurnID?) -> TurnID? {
        guard let trimmed = turnID?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Wait for an actual visible row, not List's prefetched cells. The task identity
/// includes the connection, so an old callback cannot open a new host's file.
struct AutomaticConversationPreview: ViewModifier {
    let key: HTMLPreviewKey
    var preferred = true
    @Environment(\.automaticPreviewMessageID) private var latest
    @Environment(\.conversationHTMLContext) private var context
    @Environment(\.scenePhase) private var phase
    @EnvironmentObject private var store: SessionStore
    @State private var visible = false

    private struct Target: Equatable {
        let key: HTMLPreviewKey
        let scope: HTMLPreviewScope
    }

    private var target: Target? {
        guard preferred, visible, phase == .active, latest == key.messageID,
              let context, context.scope.permits(key.artifact),
              !context.previews.switching else { return nil }
        return Target(key: key, scope: context.scope)
    }

    func body(content: Content) -> some View {
        let current = target
        let visibleScope = visible && phase == .active && key.artifact.isVisualization ? context?.scope : nil
        content
            .onAppear { visible = true }
            .onScrollVisibilityChange(threshold: 0.04) { visible = $0 }
            .onDisappear { visible = false }
            .task(id: visibleScope) {
                // 本机直连或 WebSocket 先连上时，启动探测可能没有读取版本。只补查未协商的主机。
                guard let scope = visibleScope, scope.available, scope.provider == .codex,
                      !scope.allowsVisualization, scope == store.htmlPreviewScope,
                      store.appStore.isConfigured, !store.appStore.activeHostState.capabilityNegotiation.wasNegotiated
                else { return }
                _ = await store.appStore.refreshCapabilityNegotiationForCurrentHost(capability: "interactive_artifact_v1")
            }
            .task(id: current) {
                guard let current, let context else { return }
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                guard !Task.isCancelled, store.htmlPreviewScope == current.scope,
                      store.canDisplayHTML(HTMLPreviewRequest(key: key, scope: current.scope)) else { return }
                context.previews.activate(key, in: current.scope, automatic: true)
            }
    }
}
