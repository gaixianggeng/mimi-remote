import SwiftUI

/// One panel per message occurrence. Edits survive row recycling, but not a host,
/// session, authorization or connection change. Reload is always a user action.
@Observable @MainActor
final class A2UIPanel {
    enum Problem {
        case unreadable, invalid, unsupported, large, deleted

        var description: String {
            switch self {
            case .unreadable: L10n.text("ui.a2ui_unreadable")
            case .invalid: L10n.text("ui.a2ui_invalid")
            case .unsupported: L10n.text("ui.a2ui_unsupported")
            case .large: L10n.text("ui.a2ui_large")
            case .deleted: L10n.text("ui.a2ui_deleted")
            }
        }
    }

    let request: HTMLPreviewRequest
    var form: A2UIForm?
    private(set) var previous: A2UIForm?
    private(set) var problem: Problem?
    var isExpanded = true
    private(set) var loading = false
    @ObservationIgnored private var task: Task<Void, Never>?

    init(request: HTMLPreviewRequest) {
        self.request = request
    }

    func load(from store: SessionStore, comparing other: A2UIForm?, onFinish: (@MainActor () -> Void)? = nil) {
        guard !loading, store.canDisplayHTML(request) else { return }
        loading = true
        isExpanded = true
        task = Task { [weak self, weak store, request] in
            guard let store else { return }
            let result: Result<A2UISurface?, Error>
            do { result = .success(try await store.readA2UI(request)) }
            catch { result = .failure(error) }
            guard let self, !Task.isCancelled, store.canDisplayHTML(request) else { return }
            self.task = nil
            self.loading = false
            switch result {
            case .success(let surface): self.apply(surface, comparing: other)
            case .failure(A2UIDocument.Failure.limit): self.problem = .large
            case .failure(A2UIDocument.Failure.unsupported): self.problem = .unsupported
            case .failure(A2UIDocument.Failure.malformed): self.problem = .invalid
            case .failure: self.problem = .unreadable
            }
            onFinish?()
        }
    }

    func apply(_ surface: A2UISurface?, comparing other: A2UIForm?) {
        guard let surface else {
            clear()
            problem = .deleted
            return
        }
        problem = nil
        let candidate = form ?? other
        if candidate?.surface.id != surface.id || candidate?.surface.generation != surface.generation {
            previous = nil
        } else if candidate?.surface.version != surface.version {
            previous = candidate?.comparisonSnapshot()
        }
        // Another reply can supply comparison context, never the new reply's edits.
        form = A2UIForm(surface, restoring: form)
    }

    func clear() {
        task?.cancel()
        task = nil
        loading = false
        form = nil
        previous = nil
        problem = nil
    }
}

@Observable @MainActor
final class ConversationA2UIPanels {
    private var panels: [A2UIPanel] = []
    @ObservationIgnored private var pendingAutomatic: [(key: HTMLPreviewKey, scope: HTMLPreviewScope)] = []

    func panel(for key: HTMLPreviewKey, in scope: HTMLPreviewScope) -> A2UIPanel? {
        guard scope.permits(key.artifact) else { return nil }
        return panels.first { $0.request.key == key && $0.request.scope == scope }
    }

    var busy: Bool { panels.filter(\.loading).count >= 2 }

    func openAutomatically(_ key: HTMLPreviewKey, in scope: HTMLPreviewScope, store: SessionStore) {
        guard case .controls = key.artifact, scope == store.htmlPreviewScope,
              scope.permits(key.artifact), panel(for: key, in: scope) == nil else { return }
        // Leave room for an explicit tap, and never reopen a collapsed card.
        let openedCount = panels.filter { $0.request.key.messageID == key.messageID && $0.request.scope == scope }.count
        guard openedCount < 2 else { return }
        if busy {
            pendingAutomatic.removeAll { $0.scope != scope || $0.key.messageID != key.messageID }
            guard !pendingAutomatic.contains(where: { $0.key == key }),
                  openedCount + pendingAutomatic.count < 2 else { return }
            pendingAutomatic.append((key: key, scope: scope))
            return
        }
        pendingAutomatic.removeAll { $0.key == key && $0.scope == scope }
        open(key, in: scope, store: store)
    }

    func open(_ key: HTMLPreviewKey, in scope: HTMLPreviewScope, store: SessionStore) {
        guard case .controls = key.artifact, scope == store.htmlPreviewScope,
              scope.permits(key.artifact) else { return }
        if let first = panels.first, first.request.scope != scope { reset() }
        guard !busy else { return }
        let panel = panel(for: key, in: scope) ?? A2UIPanel(request: HTMLPreviewRequest(key: key, scope: scope))
        guard !panel.loading, store.canDisplayHTML(panel.request) else { return }
        pendingAutomatic.removeAll { $0.key == key && $0.scope == scope }
        panels.removeAll { $0 === panel }
        let previous = panels.last { $0.request.artifact == key.artifact && $0.problem == nil && !$0.loading }?.form
        if panels.count >= 8, let oldest = panels.firstIndex(where: { !$0.loading }) {
            panels.remove(at: oldest).clear()
        }
        panels.append(panel)
        panel.load(from: store, comparing: previous) { [weak self, weak store] in
            guard let self, let store else { return }
            self.drainPendingAutomatic(store: store)
        }
    }

    private func drainPendingAutomatic(store: SessionStore) {
        while !busy, !pendingAutomatic.isEmpty {
            let next = pendingAutomatic.removeFirst()
            openAutomatically(next.key, in: next.scope, store: store)
        }
    }

    func accepts(_ panel: A2UIPanel, snapshot: A2UIForm, store: SessionStore) -> Bool {
        panels.contains { $0 === panel } && !panel.loading && panel.problem == nil
            && snapshot.canQuote && snapshot == panel.form && store.canDisplayHTML(panel.request)
    }

    func reset() {
        pendingAutomatic.removeAll()
        for panel in panels { panel.clear() }
        panels.removeAll()
    }
}
