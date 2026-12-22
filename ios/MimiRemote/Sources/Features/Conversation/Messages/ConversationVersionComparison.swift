import SwiftUI

/// Static snapshots only. Never reload an earlier page or send changes from a comparison.
struct ConversationVersionComparison: View {
    enum Versions {
        case selections(A2UIForm, A2UIForm)
        case images(HTMLVersionComparison)
    }

    let versions: Versions
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var theme: ThemeStore
    @Environment(\.dynamicTypeSize) private var dynamicType
    var typography = A2UITypography()
    @ScaledMetric(relativeTo: .body) private var minimum: CGFloat = 232
    @State private var contentHeight: CGFloat?

    private var detents: Set<PresentationDetent> {
        guard case .selections = versions, !dynamicType.isAccessibilitySize else { return [.large] }
        return [.height(max(320, (contentHeight ?? 404) + 76)), .large]
    }

    var body: some View {
        NavigationStack {
            Group {
                switch versions {
                case .selections(let before, let current):
                    ScrollView {
                        A2UIColumns(minimum: minimum, spacing: 16) {
                            version(L10n.text("ui.a2ui_before"), form: before, other: current)
                            version(L10n.text("ui.a2ui_now"), form: current, other: before)
                        }
                        .padding(16)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
                    }
                case .images(let pair):
                    HTMLComparisonImages(pair: pair)
                }
            }
            .background(theme.tokens(for: scheme).surface)
            .navigationTitle(L10n.text("ui.a2ui_comparison"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("ui.done")) { dismiss() }
                        .accessibilityIdentifier("conversation.versions.done")
                }
            }
        }
        .presentationSizing(ComparisonSheetSize(contentHeight: contentHeight))
        .presentationDetents(detents)
    }

    static func snapshotNodeIDs(in form: A2UIForm) -> [String] {
        A2UISelectionSnapshot.rows("root", in: form)
    }

    private func version(_ title: String, form: A2UIForm, other: A2UIForm) -> some View {
        let colors = theme.tokens(for: scheme)
        return VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title)
                .font(theme.uiFont(size: typography.body)).foregroundStyle(colors.primaryText)
                .accessibilityAddTraits(.isHeader)
            A2UISelectionSnapshot(form: form, other: other)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(colors.elevatedSurface, in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct ComparisonSheetSize: PresentationSizing {
    let contentHeight: CGFloat?

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        var size = PagePresentationSizing.page.proposedSize(for: root, context: context)
        size.width = min(880, size.width ?? 880)
        if let contentHeight {
            let height = max(300, contentHeight + 76)
            size.height = min(size.height ?? height, height)
        }
        return size
    }
}

private struct A2UISelectionSnapshot: View {
    let form: A2UIForm
    let other: A2UIForm
    @EnvironmentObject private var theme: ThemeStore
    var typography = A2UITypography()
    @Environment(\.colorScheme) private var scheme

    static func rows(_ id: String, in document: A2UIForm) -> [String] {
        switch document.surface.nodes[id] {
        case .column(let ids), .row(let ids): ids.flatMap { rows($0, in: document) }
        case .conditional(let branch): document.activeChild(branch).map { rows($0, in: document) } ?? []
        case .text, .field, .illustration, .ring: [id]
        default: []
        }
    }

    private func display(_ id: String, in document: A2UIForm) -> String? {
        switch document.surface.nodes[id] {
        case .text(let text, _): return text
        case .field(let field):
            let value = field.display(document.value(for: field))
            return field.label + " · " + (value.isEmpty ? L10n.text("ui.a2ui_empty") : value)
        default: return nil
        }
    }

    var body: some View {
        let colors = theme.tokens(for: scheme)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Self.rows("root", in: form), id: \.self) { id in
                switch form.surface.nodes[id] {
                case .illustration(let image):
                    A2UIIllustrationView(image: image, form: form, live: false)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                case .ring(let ring):
                    A2UIRingView(id: id, ring: ring, form: form, live: false)
                        .frame(height: 152)
                default:
                    if let text = display(id, in: form) {
                        let changed = text != display(id, in: other)
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            if changed {
                                Image(systemName: "circle.fill").font(.caption2).foregroundStyle(colors.accent)
                                    .accessibilityLabel(L10n.text("ui.a2ui_changed"))
                            }
                            Text(verbatim: text)
                                .font(theme.uiFont(size: typography.subheadline, weight: changed ? .semibold : .regular))
                                .foregroundStyle(changed ? colors.primaryText : colors.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }
}

struct HTMLVersionComparison: Identifiable {
    let id = UUID()
    let before: UIImage
    let current: UIImage
}

/// Keep the two viewports visible together, even on a phone. In the single-image
/// modes the picker stays in place so switching versions does not move the page.
private struct HTMLComparisonImages: View {
    private enum Display { case before, both, current }
    let pair: HTMLVersionComparison
    @State private var display: Display = .both
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var theme: ThemeStore
    var typography = A2UITypography()

    var body: some View {
        VStack(spacing: 16) {
            Picker(L10n.text("ui.a2ui_comparison"), selection: $display) {
                Text(L10n.text("ui.a2ui_before")).tag(Display.before)
                Text(L10n.text("ui.a2ui_both")).tag(Display.both)
                Text(L10n.text("ui.a2ui_now")).tag(Display.current)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 460)
            .accessibilityIdentifier("conversation.versions.mode")
            Group {
                if display == .both {
                    HStack(alignment: .top, spacing: 12) {
                        thumbnail(.before, title: L10n.text("ui.a2ui_before"), image: pair.before)
                        thumbnail(.current, title: L10n.text("ui.a2ui_now"), image: pair.current)
                    }
                } else {
                    Image(uiImage: display == .before ? pair.before : pair.current)
                        .resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel(L10n.text(display == .before ? "ui.a2ui_before" : "ui.a2ui_now"))
                        .accessibilityIdentifier("conversation.versions.focus")
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(16)
    }

    private func thumbnail(_ mode: Display, title: String, image: UIImage) -> some View {
        let colors = theme.tokens(for: scheme)
        return Button { display = mode } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 4) {
                    Text(verbatim: title).font(theme.uiFont(size: typography.subheadline, weight: .medium))
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up.left.and.arrow.down.right").font(.footnote)
                }
                .foregroundStyle(colors.primaryText)
                Image(uiImage: image).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(colors.border) }
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityIdentifier(mode == .before ? "conversation.versions.previous" : "conversation.versions.current")
    }
}
