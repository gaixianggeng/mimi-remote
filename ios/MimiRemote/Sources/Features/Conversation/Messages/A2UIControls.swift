import SwiftUI

/// Carry system Dynamic Type measurements through Mimi's configured font and scale.
struct A2UITypography: DynamicProperty {
    @ScaledMetric(relativeTo: .title3) var title: CGFloat = 20
    @ScaledMetric(relativeTo: .body) var body: CGFloat = 17
    @ScaledMetric(relativeTo: .subheadline) var subheadline: CGFloat = 15
    @ScaledMetric(relativeTo: .footnote) var footnote: CGFloat = 13
    @ScaledMetric(relativeTo: .caption) var caption: CGFloat = 12
}

/// Rows and short choices use equal columns when they fit. Stack them in reading
/// order when a narrow split view or a large font leaves too little room.
struct A2UIColumns: Layout {
    let minimum: CGFloat
    var spacing: CGFloat = 10

    private func metrics(_ proposal: ProposedViewSize, _ subviews: Subviews) -> (CGFloat, CGFloat, Bool) {
        let proposed = proposal.width ?? minimum
        let width = proposed.isFinite ? max(0, proposed) : minimum
        let count = CGFloat(max(subviews.count, 1))
        let cell = (width - spacing * (count - 1)) / count
        return (width, cell >= minimum ? cell : width, cell >= minimum)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let (width, cell, horizontal) = metrics(proposal, subviews)
        let heights = subviews.map { $0.sizeThatFits(.init(width: cell, height: nil)).height }
        let total = heights.reduce(0, +) + spacing * CGFloat(max(0, heights.count - 1))
        return CGSize(width: width, height: horizontal ? heights.max() ?? 0 : total)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let (_, cell, horizontal) = metrics(.init(width: bounds.width, height: nil), subviews)
        let size = ProposedViewSize(width: cell, height: nil)
        var origin = bounds.origin
        for subview in subviews {
            subview.place(at: origin, anchor: .topLeading, proposal: size)
            if horizontal { origin.x += cell + spacing }
            else { origin.y += subview.sizeThatFits(size).height + spacing }
        }
    }
}

struct A2UIControlNode: View {
    let id: String
    let panel: A2UIPanel
    @EnvironmentObject private var theme: ThemeStore
    private var typography = A2UITypography()
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .subheadline) private var cellWidth: CGFloat = 120

    private var colors: ThemeTokens { theme.tokens(for: scheme) }

    var body: some View {
        if let form = panel.form, let node = form.surface.nodes[id] {
            switch node {
            case .column(let ids):
                VStack(alignment: .leading, spacing: id == "root" ? 16 : 5) {
                    ForEach(ids, id: \.self) { A2UIControlNode(id: $0, panel: panel) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            case .row(let ids):
                A2UIColumns(minimum: theme.scaledFontSize(cellWidth)) {
                    ForEach(ids, id: \.self) { child in
                        A2UIControlNode(id: child, panel: panel)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            case .text(let value, let style):
                textView(value, style: style)
            case .divider:
                Divider()
            case .field(let field):
                fieldView(field, form: form)
            }
        }
    }

    private func textView(_ value: String, style: A2UISurface.TextStyle) -> some View {
        let size: CGFloat = switch style {
        case .h1: typography.title
        case .h2: typography.body
        case .h3, .h4, .h5, .body: typography.subheadline
        case .caption: typography.footnote
        }
        let weight: Font.Weight = switch style {
        case .h1, .h2, .h3, .h4, .h5: .semibold
        case .body: .medium
        case .caption: .regular
        }
        return Text(verbatim: value)
            .font(theme.uiFont(size: size, weight: weight))
            .foregroundStyle(style == .caption ? colors.secondaryText : colors.primaryText)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(style.isHeader ? .isHeader : [])
    }

    private func fieldView(_ field: A2UISurface.Field, form: A2UIForm) -> some View {
        let current = form.value(for: field)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: field.label)
                    .font(theme.uiFont(size: typography.subheadline, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if case .number = current {
                    Text(verbatim: field.display(current))
                        .font(theme.uiFont(size: typography.body, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(colors.accent)
                        .accessibilityIdentifier("conversation.controls.value.\(id)")
                } else if case .picker(_, true) = field.kind {
                    Text(L10n.text("ui.a2ui_multiple"))
                        .font(theme.uiFont(size: typography.caption)).foregroundStyle(colors.secondaryText)
                }
            }
            switch field.kind {
            case .picker(let options, let multiple):
                A2UIColumns(minimum: theme.scaledFontSize(cellWidth), spacing: 8) {
                    ForEach(Array(options.enumerated()), id: \.element.value) { index, option in
                        choice(option, index: index, field: field, selected: form.value(for: field), multiple: multiple)
                    }
                }
            case .slider(let scale):
                slider(field, scale)
            }
            if let conflict = form.conflicts[id] {
                conflictView(conflict, field: field)
            }
        }
        .foregroundStyle(colors.primaryText)
        .accessibilityElement(children: .contain)
    }

    private func choice(
        _ option: A2UISurface.Option, index: Int, field: A2UISurface.Field,
        selected: A2UISurface.Value, multiple: Bool
    ) -> some View {
        let values = if case .choices(let values) = selected { values } else { [String]() }
        let active = values.contains(option.value)
        let symbol = multiple ? (active ? "checkmark.square.fill" : "square") : (active ? "checkmark.circle.fill" : "circle")
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            panel.form?.choose(option, for: field)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(active ? colors.accent : colors.secondaryText)
                    .accessibilityHidden(true)
                Text(verbatim: option.label)
                    .font(theme.uiFont(size: typography.subheadline, weight: active ? .semibold : .regular))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 11).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
            .background(active ? colors.selectionFill : colors.surface, in: shape)
            .overlay { shape.strokeBorder(active ? colors.accent : colors.border, lineWidth: active ? 1.5 : 1) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("conversation.controls.option.\(id).\(index)")
    }

    private func slider(_ field: A2UISurface.Field, _ scale: A2UISurface.Scale) -> some View {
        let value = Binding<Double>(
            get: {
                guard let form = panel.form, case .number(let v) = form.value(for: field) else { return scale.min }
                return v
            },
            set: { panel.form?.set(.number(scale.snapped($0)), for: field) }
        )
        return VStack(spacing: 0) {
            Group {
                if let step = scale.step {
                    Slider(value: value, in: scale.min...scale.max, step: step)
                } else {
                    Slider(value: value, in: scale.min...scale.max)
                }
            }
            .frame(minHeight: 44)
            .tint(colors.accent)
            .accessibilityLabel(Text(verbatim: field.label))
            .accessibilityValue(Text(verbatim: A2UISurface.Field.format(value.wrappedValue)))
            .accessibilityIdentifier("conversation.controls.slider.\(id)")
            HStack {
                Text(verbatim: A2UISurface.Field.format(scale.min))
                Spacer()
                Text(verbatim: A2UISurface.Field.format(scale.max))
            }
            .font(theme.uiFont(size: typography.caption)).monospacedDigit().foregroundStyle(colors.secondaryText)
            .accessibilityHidden(true)
        }
    }

    private func conflictView(_ conflict: A2UIForm.Conflict, field: A2UISurface.Field) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(conflict.canKeep ? L10n.format("ui.a2ui_conflict", conflict.previous)
                                  : L10n.format("ui.a2ui_reselect", conflict.previous))
                .font(theme.uiFont(size: typography.footnote))
                .foregroundStyle(colors.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            A2UIColumns(minimum: theme.scaledFontSize(cellWidth)) {
                if conflict.canKeep {
                    Button(L10n.text("ui.a2ui_keep")) {
                        guard let edit = panel.form?.edits[id] else { return }
                        panel.form?.set(edit, for: field)
                    }
                    .accessibilityIdentifier("conversation.controls.keep.\(id)")
                }
                if !field.display(field.initial).isEmpty {
                    Button(L10n.format("ui.a2ui_default", field.display(field.initial))) {
                        panel.form?.set(field.initial, for: field)
                    }
                    .accessibilityIdentifier("conversation.controls.accept.\(id)")
                }
            }
            .buttonStyle(.bordered).controlSize(.regular)
        }
    }
}
