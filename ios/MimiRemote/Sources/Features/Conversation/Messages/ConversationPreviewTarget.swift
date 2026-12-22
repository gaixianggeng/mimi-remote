import SwiftUI

extension EnvironmentValues {
    @Entry var automaticPreviewMessageID: String? = nil
}

enum ConversationPreviewTarget {
    /// Use the published timeline, not the network buffer. Loading earlier pages,
    /// transient tool output and unfinished assistant text never start a preview.
    static func latestReply(in rows: [ConversationTimelineItem]) -> String? {
        for row in rows.reversed() {
            guard case .message(let message) = row, message.activityPayload == nil else { continue }
            if message.role == .user { return nil }
            guard message.role == .assistant else { continue }
            guard message.sendStatus == .confirmed else { return nil }
            return message.stableID ?? message.id.uuidString
        }
        return nil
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
              let context, context.scope.permits(key.artifact) else { return nil }
        if case .controls = key.artifact {
            guard !context.previews.controls.busy else { return nil }
        } else {
            guard !context.previews.switching else { return nil }
        }
        return Target(key: key, scope: context.scope)
    }

    func body(content: Content) -> some View {
        let current = target
        content
            .onAppear { visible = true }
            .onScrollVisibilityChange(threshold: 0.04) { visible = $0 }
            .onDisappear { visible = false }
            .task(id: current) {
                guard let current, let context else { return }
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                guard !Task.isCancelled, store.htmlPreviewScope == current.scope,
                      store.canDisplayHTML(HTMLPreviewRequest(key: key, scope: current.scope)) else { return }
                let previews = context.previews
                if case .controls = key.artifact {
                    previews.controls.openAutomatically(key, in: current.scope, store: store)
                } else {
                    previews.activate(key, in: current.scope, automatic: true)
                }
            }
    }
}
