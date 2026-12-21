import SwiftUI

extension ComposerView {
    func captureDraftForQuote(_ request: ComposerQuotePreflight) {
        guard request.scope == activeComposerDraftScope,
              sessionStore.activeComposerInstanceID == composerInstanceID else { return }
        let editing = composerTextSubmitBridge.isEditing ? composerTextSubmitBridge.snapshotForSubmit() : nil
        guard editing?.isComposing != true, !clipboardImageState.isPreparing(activeComposerDraftScope) else {
            request.isBusy = true
            return
        }
        var snapshot = composerState.draftSnapshot()
        if let editing { snapshot.text = editing.text }
        request.snapshot = snapshot
    }

    // 全屏预览期间 SwiftUI 可能暂停订阅。只恢复当前主机、当前会话已经提交的整份草稿。
    func restoreUnobservedQuote() {
        guard let lease = sessionStore.unobservedQuote,
              lease.hostScope == sessionStore.appStore.activeHostScope,
              activeComposerDraftScope == .session(lease.sessionID) else { return }
        sessionStore.unobservedQuote = nil
        composerState.restoreDraftSnapshot(sessionStore.composerDraft(for: activeComposerDraftScope))
        composerTextExternalRevision += 1
    }

    /// 改动面板等外部入口往当前草稿末尾追加文字（#847）。仓里的草稿已由 SessionStore 先改好；
    /// 仍在层级里的输入框以自己的当前文本为准再追加一次并回写，避免旧内存草稿把追加内容盖掉。
    func applyExternalDraftAppend(_ event: ComposerDraftAppendEvent) {
        guard event.targetScope == activeComposerDraftScope else {
            return
        }
        if let committed = event.committedQuote {
            sessionStore.unobservedQuote = nil
            composerState.restoreDraftSnapshot(committed)
            composerTextExternalRevision += 1
            return
        }
        if composerTextSubmitBridge.isEditing {
            // 正在输入时 UIKit 文本（含输入法候选）可能比草稿新；先收下，再在末尾追加。
            synchronizeComposerTextBeforeDraftScopeChange()
        }
        composerState.draft = ComposerDraftTextAppend.appending(event.text, to: composerState.draft)
        composerTextExternalRevision += 1
        sessionStore.saveComposerDraft(composerState.draftSnapshot(), for: activeComposerDraftScope)
    }
}
