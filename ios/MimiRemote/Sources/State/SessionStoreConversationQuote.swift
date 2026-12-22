import Foundation

/// On the main actor the visible composer can contribute text still held by UIKit before the single commit.
@MainActor
final class ComposerQuotePreflight {
    let scope: ComposerDraftScopeKey
    var snapshot: ComposerDraftSnapshot?
    var isBusy = false

    init(scope: ComposerDraftScopeKey) {
        self.scope = scope
    }
}

enum ConversationQuoteDestination: Equatable {
    case draft(images: Bool)
    case desktop(HostSessionLease)

    var acceptsImage: Bool { self == .draft(images: true) }
}

enum ConversationQuoteFailure: LocalizedError {
    case unavailable, busy, full, tooLarge, invalidImage

    var errorDescription: String? {
        switch self {
        case .unavailable: L10n.text("ui.html_quote_unavailable")
        case .busy: L10n.text("ui.html_quote_busy")
        case .full: L10n.format("ui.at_most_images_can_be_added_to_each", ComposerView.maximumImageAttachmentCount)
        case .tooLarge: L10n.text("ui.quote_draft_too_large")
        case .invalidImage: L10n.text("ui.image_annotation_failed")
        }
    }
}

extension SessionStore {
    private func hasUnobservedQuote(for scope: ComposerDraftScopeKey) -> Bool {
        guard let lease = unobservedQuote else { return false }
        return lease.hostScope == appStore.activeHostScope && scope == .session(lease.sessionID)
    }

    // A disappearing or inactive editor may still hold its pre-quote snapshot.
    // The committed draft stays authoritative until the active editor receives it.
    func saveObservedComposerDraft(_ snapshot: ComposerDraftSnapshot, for scope: ComposerDraftScopeKey) {
        guard !hasUnobservedQuote(for: scope) else { return }
        saveComposerDraft(snapshot, for: scope)
    }

    func takeUnobservedQuote(for scope: ComposerDraftScopeKey) -> ComposerDraftSnapshot? {
        guard hasUnobservedQuote(for: scope), let selectedSessionID,
              scope == .session(selectedSessionID) else { return nil }
        unobservedQuote = nil
        return composerDraft(for: scope)
    }

    func quoteDestination(for selection: SessionSelectionLease) -> ConversationQuoteDestination? {
        guard isSelectionLeaseCurrent(selection), isSessionActionHostCurrent(selection.hostScope),
              let session = selectedSession, selection.sessionID == session.id,
              !isConnectionSwitchInProgress, connectionTermination == nil, !appStore.requiresRePairing,
              !isProtocolReadOnlySession(session) else { return nil }
        if let lease = selectedWriterConflictLease {
            guard lease == desktopQueueLease, let state = desktopQueues[lease],
                  state.available, state.delivery != .unsupported, state.pendingID == nil,
                  !isNetworkUnavailable else { return nil }
            return .desktop(lease)
        }
        guard canControlSession(session) else { return nil }
        return .draft(images: RuntimeFeatureSupport.supportsAttachments(for: session.runtimeProvider ?? session.source))
    }
}

/// Created once per native confirmation flow. Retrying a failed encode is safe, as is a duplicate callback.
@MainActor
final class ConversationQuote {
    let id = UUID()
    let selection: SessionSelectionLease
    private(set) var committed = false

    init(selection: SessionSelectionLease) {
        self.selection = selection
    }

    func append(
        to store: SessionStore, destination: ConversationQuoteDestination,
        text: String, image: PreparedImageAttachment? = nil
    ) throws {
        guard !committed else { return }
        let addition = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !addition.isEmpty || image != nil, let sessionID = selection.sessionID,
              store.quoteDestination(for: selection) == destination,
              image == nil || destination.acceptsImage else { throw ConversationQuoteFailure.unavailable }
        if case .desktop(let lease) = destination {
            guard let state = store.desktopQueues[lease] else { throw ConversationQuoteFailure.unavailable }
            store.updateDesktopText(ComposerDraftTextAppend.appending(addition, to: state.text), for: lease)
            committed = true
            return
        }
        let scope = ComposerDraftScopeKey.session(sessionID)
        let request = ComposerQuotePreflight(scope: scope)
        store.composerQuotePreflights.send(request)
        guard !request.isBusy else { throw ConversationQuoteFailure.busy }
        var draft = request.snapshot ?? store.composerDraft(for: scope)
        if let image {
            guard ComposerView.availableImageSlots(in: draft.attachments) > 0 else {
                throw ConversationQuoteFailure.full
            }
            guard image.encodedByteCount > 0, image.encodedByteCount <= ImageAttachmentEncoder.targetEncodedByteCount,
                  image.pixelWidth > 0, image.pixelHeight > 0, image.dataURL.hasPrefix("data:image/jpeg;base64,"),
                  image.dataURL.utf8.count == "data:image/jpeg;base64,".utf8.count + (image.encodedByteCount + 2) / 3 * 4 else {
                throw ConversationQuoteFailure.invalidImage
            }
            draft.attachments.append(.image(url: image.dataURL, detail: .auto))
        }
        guard store.quoteDestination(for: selection) == destination else { throw ConversationQuoteFailure.unavailable }
        if !addition.isEmpty { draft.text = ComposerDraftTextAppend.appending(addition, to: draft.text) }
        guard ComposerDraftCache.estimatedByteCount(of: draft) <= ComposerDraftCache.retainedDraftByteLimit else {
            throw ConversationQuoteFailure.tooLarge
        }
        committed = true
        store.saveComposerDraft(draft, for: scope)
        store.unobservedQuote = HostSessionLease(hostScope: selection.hostScope, sessionID: sessionID)
        store.composerDraftAppends.send(
            ComposerDraftAppendEvent(id: id, text: addition, targetScope: scope, committedQuote: draft)
        )
    }
}
