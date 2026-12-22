import SwiftUI
import UIKit

enum HTMLArtifact: Hashable {
    struct Item: Hashable, Sendable {
        let turnID: String
        let itemID: String

        init?(turnID: String?, itemID: String?) {
            guard let turnID, !turnID.isEmpty, let itemID, !itemID.isEmpty else { return nil }
            self.turnID = turnID
            self.itemID = itemID
        }
    }

    case file(ConversationFileReference, embedded: Bool)
    case controls(ConversationFileReference)
    case visualization(Item, blockID: String)

    var name: String {
        switch self {
        case .file(let reference, _), .controls(let reference): Self.cleanLabel(reference.name)
        case .visualization: L10n.text("ui.html_codex_title")
        }
    }

    /// A page may supply a display label, never an address or a second line of instructions.
    static func cleanLabel(_ text: String) -> String {
        let visible = text.prefix(200).unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !$0.properties.isBidiControl
        }
        let label = String(visible).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.hasPrefix("/"), !label.hasPrefix("~/"), !label.contains("://") else { return "" }
        return String(label.prefix(80))
    }

    var allowsAgyStyles: Bool {
        if case .file(_, let embedded) = self { return embedded }
        return false
    }

    var isVisualization: Bool {
        if case .visualization = self { return true }
        return false
    }
}

struct HTMLPreviewKey: Hashable {
    let messageID: String
    let artifact: HTMLArtifact
    let ordinal: Int
}

/// The same thread and file name can appear in multiple runtimes or successive connections.
struct HTMLPreviewScope: Equatable {
    let selection: SessionSelectionLease
    let provider: ConversationTimelineProvider
    let workspace: String?
    let socketGeneration: Int
    let credentialGeneration: UInt64
    let allowsVisualization: Bool
    let available: Bool

    func permits(_ artifact: HTMLArtifact) -> Bool {
        guard available, provider != .deepseek, selection.sessionID != nil else { return false }
        switch artifact {
        case .controls(let file): return A2UIDocument.permits(file.path, workspace: workspace)
        case .file(_, let embedded): return !embedded || provider == .agy
        case .visualization: return provider == .codex && allowsVisualization
        }
    }
}

struct HTMLPreviewRequest: Identifiable {
    let id = UUID()
    let key: HTMLPreviewKey
    let scope: HTMLPreviewScope
    var selection: SessionSelectionLease { scope.selection }
    var artifact: HTMLArtifact { key.artifact }
}

struct HTMLLastView {
    let version: String
    let title: String?
    let thumbnail: UIImage?
    let widgetState: Data?
    let scene: Int?

    var canRestore: Bool { scene != nil || widgetState != nil }

    var cost: Int {
        guard let cg = thumbnail?.cgImage else { return widgetState?.count ?? 0 }
        return cg.bytesPerRow * cg.height + (widgetState?.count ?? 0)
    }
}

/// One owner above the List. A row holds no live page, network task or unscoped document copy.
@Observable @MainActor
final class ConversationHTMLPreviews {
    let controls = ConversationA2UIPanels()
    var presented: HTMLPreviewRequest?
    private(set) var player: HTMLPreviewPlayer?
    private(set) var switching = false
    private var scope: HTMLPreviewScope?
    @ObservationIgnored private var openedMessages: [String] = []
    @ObservationIgnored private var parking: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    private var entries: [(key: HTMLPreviewKey, view: HTMLLastView)] = []

    func lastView(_ key: HTMLPreviewKey, in selection: HTMLPreviewScope) -> HTMLLastView? {
        guard scope == selection, selection.permits(key.artifact) else { return nil }
        return entries.last(where: { $0.key == key })?.view
    }

    func previousImage(for request: HTMLPreviewRequest, excluding version: String) -> UIImage? {
        guard scope == request.scope, request.scope.permits(request.artifact),
              presented?.id == request.id, !version.isEmpty else { return nil }
        return previousThumbnail(for: request, excluding: version)
    }

    func previousThumbnail(for request: HTMLPreviewRequest, excluding version: String) -> UIImage? {
        guard scope == request.scope, request.scope.permits(request.artifact),
              player?.request.id == request.id, !version.isEmpty else { return nil }
        return entries.last {
            $0.key.artifact == request.artifact && $0.view.version != version
        }?.view.thumbnail
    }

    func activate(_ key: HTMLPreviewKey, in selection: HTMLPreviewScope, automatic: Bool, reload: Bool = false) {
        guard presented == nil, selection.permits(key.artifact) else { return }
        switch key.artifact {
        case .controls: return
        case .file(let file, _):
            if automatic, !ProjectArtifactPath.permits(file.path, workspace: selection.workspace, suffix: ".html") { return }
        case .visualization: break
        }
        if let scope, scope != selection { reset() }
        guard !switching, player?.reviewing != true, !automatic || !openedMessages.contains(key.messageID) else { return }
        guard reload || player?.request.key != key else { return }
        scope = selection
        // Opening another message should not undo an explicit collapse when
        // the latest reply scrolls back into view. Bound this like the cache.
        openedMessages.removeAll { $0 == key.messageID }
        openedMessages.append(key.messageID)
        if openedMessages.count > 12 { openedMessages.removeFirst() }
        let request = HTMLPreviewRequest(key: key, scope: selection)
        replace(with: HTMLPreviewPlayer(request: request, automatic: automatic))
    }

    func collapse(_ current: HTMLPreviewPlayer) {
        guard player === current, presented == nil, !switching, !current.reviewing else { return }
        replace(with: nil)
    }

    private func replace(with next: HTMLPreviewPlayer?) {
        guard let old = player, old.session.ready else {
            player?.stop()
            player = next
            return
        }
        switching = true
        parking = Task { [weak self, weak old] in
            guard let old else { return }
            let last = await old.lastView()
            self?.finishReplacing(old, with: next, saving: last)
        }
        // Never block the rest of the conversation on a stalled page.
        timeout = Task { [weak self, weak old] in
            do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            if let old { self?.finishReplacing(old, with: next, saving: nil) }
        }
    }

    private func finishReplacing(_ old: HTMLPreviewPlayer, with next: HTMLPreviewPlayer?, saving view: HTMLLastView?) {
        guard player === old, switching, old.request.scope == scope else { return }
        if let view { record(view, for: old.request) }
        stopPlayer()
        player = next
    }

    private func stopPlayer() {
        parking?.cancel()
        parking = nil
        timeout?.cancel()
        timeout = nil
        switching = false
        player?.stop()
        player = nil
    }

    func open(_ key: HTMLPreviewKey, in selection: HTMLPreviewScope) {
        guard selection.permits(key.artifact), presented == nil, !switching else { return }
        if player?.request.key != key || scope != selection { activate(key, in: selection, automatic: false) }
        guard let current = player, current.request.key == key, current.request.scope == selection else { return }
        presented = current.request
    }

    func save(_ view: HTMLLastView?, for request: HTMLPreviewRequest) {
        guard scope == request.scope, presented?.id == request.id else { return }
        guard let view else {
            entries.removeAll { $0.key == request.key }
            return
        }
        record(view, for: request)
    }

    private func record(_ view: HTMLLastView, for request: HTMLPreviewRequest) {
        // Retain only the latest two distinct rendered versions of this document.
        // Never keep executable HTML. A different message can compare but cannot restore state.
        let previous = entries.last {
            $0.key.artifact == request.artifact && $0.view.version != view.version
        }?.view.version
        entries.removeAll { stored in
            guard stored.key.artifact == request.artifact else { return false }
            if stored.view.version == view.version { return stored.key == request.key }
            return stored.view.version != previous
        }
        entries.append((request.key, view))
        while entries.count > 12 || entries.reduce(0, { $0 + $1.view.cost }) > 8 * 1_024 * 1_024 {
            entries.removeFirst()
        }
    }

    func reset() {
        presented = nil
        scope = nil
        openedMessages.removeAll()
        releaseThumbnails()
    }

    func releaseThumbnails() {
        if presented == nil { stopPlayer() }
        entries.removeAll()
        controls.reset()
    }
}

struct ConversationHTMLContext {
    let scope: HTMLPreviewScope
    var workspace: String? { scope.workspace }
    let previews: ConversationHTMLPreviews
}

extension EnvironmentValues {
    @Entry var conversationHTMLContext: ConversationHTMLContext? = nil
}

struct HTMLPreviewCard: View {
    @Environment(\.conversationHTMLContext) private var context
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.horizontalSizeClass) private var horizontalSize
    @EnvironmentObject private var themeStore: ThemeStore

    let key: HTMLPreviewKey
    var systemPreview: (() -> Void)? = nil

    var body: some View {
        let tokens = themeStore.tokens(for: scheme)
        let last = context.flatMap { $0.previews.lastView(key, in: $0.scope) }
        let unavailable = context?.scope.permits(key.artifact) != true
        let title = last?.title ?? key.artifact.name
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        VStack(spacing: 0) {
            if let thumbnail = last?.thumbnail {
                Button(action: open) {
                    Color.clear
                        .aspectRatio(1.35, contentMode: .fit)
                        .frame(maxHeight: horizontalSize == .compact ? 260 : 164, alignment: .top)
                        .frame(maxWidth: .infinity)
                        .overlay(alignment: .top) {
                            Image(uiImage: thumbnail).resizable().scaledToFill()
                        }
                        .clipped()
                        .overlay(alignment: .bottomTrailing) {
                            Text(L10n.text("ui.html_last_viewed"))
                                .font(themeStore.uiFont(.caption2, weight: .medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 9).padding(.vertical, 5)
                                .background(.regularMaterial, in: Capsule())
                                .padding(10)
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L10n.text("ui.html_last_viewed"))
                .accessibilityIdentifier("conversation.html.lastView")
                Divider()
            }
            HStack(spacing: 4) {
                Button(action: systemPreview ?? open) {
                    HStack(spacing: 10) {
                        if last?.thumbnail == nil {
                            Image(systemName: "rectangle.and.hand.point.up.left")
                                .font(themeStore.uiFont(.body, weight: .medium))
                                .foregroundStyle(tokens.accent)
                                .frame(width: 34, height: 34)
                                .background(tokens.selectionFill, in: RoundedRectangle(cornerRadius: 10))
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: title)
                                .font(themeStore.uiFont(.subheadline, weight: .semibold))
                                .foregroundStyle(tokens.primaryText)
                                .lineLimit(dynamicType.isAccessibilitySize ? nil : 2)
                                .truncationMode(.middle)
                            if key.artifact.isVisualization || systemPreview != nil {
                                Text(L10n.text(systemPreview == nil ? "ui.html_current_file" : "ui.html_system_preview"))
                                    .font(themeStore.uiFont(.caption))
                                    .foregroundStyle(tokens.secondaryText)
                            }
                        }
                        Spacer(minLength: 0)
                        if systemPreview == nil { interactiveLabel }
                    }
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .disabled(systemPreview == nil && unavailable)
                .accessibilityLabel(L10n.format("ui.preview_value", key.artifact.name))
                .accessibilityHint(L10n.text(systemPreview == nil ? "ui.html_interactive" : "ui.html_system_preview"))
                if systemPreview != nil {
                    Button(action: open) { interactiveLabel }
                        .disabled(unavailable)
                        .accessibilityIdentifier("conversation.html.interactive")
                }
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 500, alignment: .leading)
        .background(tokens.elevatedSurface, in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(tokens.border, lineWidth: 1) }
    }

    private var interactiveLabel: some View {
        HStack(spacing: 5) {
            if context?.scope.permits(key.artifact) == true {
                Text(L10n.text("ui.html_interactive"))
                Image(systemName: "arrow.up.right.and.arrow.down.left").imageScale(.small)
            } else {
                Text(L10n.text("ui.html_unavailable"))
            }
        }
        .font(themeStore.uiFont(.footnote, weight: .medium))
        .foregroundStyle(themeStore.tokens(for: scheme).accent)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }

    private func open() {
        guard let context else { return }
        context.previews.activate(key, in: context.scope, automatic: false)
    }
}
