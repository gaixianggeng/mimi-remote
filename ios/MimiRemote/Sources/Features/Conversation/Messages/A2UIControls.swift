import SwiftUI

/// Carry system Dynamic Type measurements through Mimi's configured font and scale.
struct A2UITypography: DynamicProperty {
    @ScaledMetric(relativeTo: .title3) var title: CGFloat = 20
    @ScaledMetric(relativeTo: .body) var body: CGFloat = 17
    @ScaledMetric(relativeTo: .subheadline) var subheadline: CGFloat = 15
    @ScaledMetric(relativeTo: .footnote) var footnote: CGFloat = 13
    @ScaledMetric(relativeTo: .caption) var caption: CGFloat = 12
}

/// Layout rows stack in reading order when they don't fit. Choices and quick
/// values can instead wrap to balanced rows, e.g. two rows of two on a phone.
struct A2UIColumns: Layout {
    let minimum: CGFloat
    var spacing: CGFloat = 10
    var wraps = false

    func columnCount(width: CGFloat, count: Int) -> Int {
        guard count > 1 else { return 1 }
        let capacity = (1...count).last { CGFloat($0) * (minimum + spacing) <= width + spacing } ?? 1
        if !wraps { return capacity == count ? count : 1 }
        let rows = (count + capacity - 1) / capacity
        return (count + rows - 1) / rows
    }

    private func arrange(width: CGFloat, subviews: Subviews, at origin: CGPoint? = nil) -> CGFloat {
        let columns = columnCount(width: width, count: subviews.count)
        let cell = (width - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        let proposal = ProposedViewSize(width: cell, height: nil)
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let column = index % columns
            if column == 0, index > 0 {
                y += rowHeight + spacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, subview.sizeThatFits(proposal).height)
            if let origin {
                let x = origin.x + CGFloat(column) * (cell + spacing)
                subview.place(at: CGPoint(x: x, y: origin.y + y), anchor: .topLeading, proposal: proposal)
            }
        }
        return y + rowHeight
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposed = proposal.width ?? minimum
        let width = proposed.isFinite ? max(0, proposed) : minimum
        return CGSize(width: width, height: arrange(width: width, subviews: subviews))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = arrange(width: bounds.width, subviews: subviews, at: bounds.origin)
    }
}

struct A2UIControlNode: View {
    let id: String
    let panel: A2UIPanel
    @Environment(\.a2uiAccent) private var accent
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
                    ForEach(ids, id: \.self) { child in
                        A2UIControlNode(id: child, panel: panel)
                            .padding(.horizontal, id == "root" && form.surface.cover != nil && child != ids.first ? 14 : 0)
                    }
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
            case .illustration(let image):
                A2UIIllustrationView(image: image, form: form)
                    .clipShape(RoundedRectangle(cornerRadius: form.surface.cover == image ? 0 : 16))
            case .ring(let ring):
                A2UIRingView(id: id, ring: ring, form: form)
                    .frame(height: 196)
            case .conditional(let branch):
                ForEach([form.activeChild(branch)].compactMap { $0 }, id: \.self) { child in
                    A2UIControlNode(id: child, panel: panel)
                }
            case .presets(let presets):
                A2UIPresetsView(id: id, presets: presets, panel: panel)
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
        VStack(alignment: .leading, spacing: 8) {
            if field.intervalUnit != nil {
                A2UITimingControls(field: field, panel: panel)
            } else {
                standardInput(field, form: form)
            }
            if let conflict = form.conflicts[id] {
                conflictView(conflict, field: field)
            }
        }
        .foregroundStyle(colors.primaryText)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func standardInput(_ field: A2UISurface.Field, form: A2UIForm) -> some View {
        let current = form.value(for: field)
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: field.label)
                .font(theme.uiFont(size: typography.subheadline, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if case .number = current {
                Text(verbatim: field.display(current))
                    .font(theme.uiFont(size: typography.body, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(accent?.fill ?? colors.accent)
                    .accessibilityIdentifier("conversation.controls.value.\(id)")
            } else if case .picker(_, true) = field.kind {
                Text(L10n.text("ui.a2ui_multiple"))
                    .font(theme.uiFont(size: typography.caption)).foregroundStyle(colors.secondaryText)
            }
        }
        switch field.kind {
        case .picker(let options, let multiple):
            A2UIColumns(minimum: theme.scaledFontSize(cellWidth), spacing: 8, wraps: field.chips) {
                ForEach(Array(options.enumerated()), id: \.element.value) { index, option in
                    if field.chips, case .choices(let selected) = current {
                        A2UIChip(title: option.label, selected: selected.contains(option.value)) {
                            panel.form?.choose(option, for: field)
                        }
                        .accessibilityIdentifier("conversation.controls.option.\(id).\(index)")
                    } else {
                        choice(option, index: index, field: field, selected: current, multiple: multiple)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: field.label))
        case .slider(let scale):
            slider(field, scale)
        case .countdown:
            EmptyView()
        }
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
            .tint(accent?.fill ?? colors.accent)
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
