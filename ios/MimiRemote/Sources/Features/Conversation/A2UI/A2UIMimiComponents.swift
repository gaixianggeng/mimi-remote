import A2UICore
import A2UISwiftUI
import BasicCatalog
import OrderedJSON
import SwiftUI

/// 通过官方 `A2UISwiftUI.ComponentImplementation` 注册 Mimi 定制样式的 6 个 P0 控件。
///
/// 不链接 `BasicCatalogSwiftUI`（避免未使用的 18 组件实现与 `AVKit`），
/// 并直接修正官方默认 `ChoicePicker` 的 59×34pt 命中区问题，确保所有选项命中区 ≥ 44×44pt。
@MainActor
enum A2UIMimiCatalog {
    static let catalog: Catalog<ComponentImplementation> = Catalog(
        id: V10BasicCatalog.catalogURI,
        protocolVersion: .v10,
        components: [
            ComponentImplementation(api: V10BasicCatalogComponents.column) { node in
                A2UIMimiColumnView(node: node)
            },
            ComponentImplementation(api: V10BasicCatalogComponents.row) { node in
                A2UIMimiRowView(node: node)
            },
            ComponentImplementation(api: V10BasicCatalogComponents.text) { node in
                A2UIMimiTextView(node: node)
            },
            ComponentImplementation(api: V10BasicCatalogComponents.divider) { node in
                A2UIMimiDividerView(node: node)
            },
            ComponentImplementation(api: V10BasicCatalogComponents.choicePicker) { node in
                A2UIMimiChoicePickerView(node: node)
            },
            ComponentImplementation(api: V10BasicCatalogComponents.slider) { node in
                A2UIMimiSliderView(node: node)
            },
        ],
        functions: []
    )
}

private struct A2UIMimiColumnView: View {
    let node: Node
    @Environment(\.a2uiCatalogs) private var catalogs
    @Environment(\.a2uiDefaultCatalogID) private var defaultCatalogID

    private var children: [Node] {
        node.renderedChildren(for: "children", in: catalogs, defaultCatalogID: defaultCatalogID)
    }

    private var alignment: HorizontalAlignment {
        switch node.string(for: "align") {
        case "center": return .center
        case "end": return .trailing
        default: return .leading
        }
    }

    var body: some View {
        VStack(alignment: alignment, spacing: 12) {
            ForEach(children, id: \.id) { child in
                ComponentNodeView(node: child)
            }
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .top))
        .a2uiAccessibilityElement(for: node, children: .contain)
    }
}

private struct A2UIMimiRowView: View {
    let node: Node
    @Environment(\.a2uiCatalogs) private var catalogs
    @Environment(\.a2uiDefaultCatalogID) private var defaultCatalogID

    private var children: [Node] {
        node.renderedChildren(for: "children", in: catalogs, defaultCatalogID: defaultCatalogID)
    }

    private var alignment: VerticalAlignment {
        switch node.string(for: "align") {
        case "center": return .center
        case "end": return .bottom
        default: return .top
        }
    }

    var body: some View {
        let justify = node.string(for: "justify") ?? "start"
        let distributed = justify == "spaceBetween" || justify == "spaceAround" || justify == "spaceEvenly"
        HStack(alignment: alignment, spacing: distributed ? 0 : 10) {
            if justify == "end" || justify == "center" || justify == "spaceAround" || justify == "spaceEvenly" {
                Spacer(minLength: 0)
            }
            ForEach(Array(children.enumerated()), id: \.element.id) { index, child in
                ComponentNodeView(node: child)
                    .frame(maxWidth: justify == "stretch" ? .infinity : nil, alignment: .leading)
                if distributed, index < children.count - 1 {
                    Spacer(minLength: 0)
                }
            }
            if justify == "center" || justify == "spaceAround" || justify == "spaceEvenly" {
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .a2uiAccessibilityElement(for: node, children: .contain)
    }
}

private struct A2UIMimiTextView: View {
    let node: Node
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let text = node.string(for: "text") ?? ""
        let isCaption = node.string(for: "variant") == "caption"

        Text(verbatim: text)
            .font(isCaption ? themeStore.uiFont(.footnote) : themeStore.uiFont(.body, weight: .medium))
            .foregroundStyle(isCaption ? tokens.conversationSecondaryText : tokens.conversationPrimaryText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .a2uiAccessibleText(text)
    }
}

private struct A2UIMimiDividerView: View {
    let node: Node
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let isVertical = node.string(for: "axis") == "vertical"
        if isVertical {
            Rectangle()
                .fill(tokens.settingsRowSeparator)
                .frame(width: 1)
                .frame(minHeight: 20)
                .accessibilityHidden(true)
        } else {
            Rectangle()
                .fill(tokens.settingsRowSeparator)
                .frame(maxWidth: .infinity, minHeight: 1, maxHeight: 1)
                .accessibilityHidden(true)
        }
    }
}

/// Mimi 样式的 `ChoicePicker`：直接读写官方 `DataBinding<[String]>`，
/// 满足单选必选、多选允许为空、浅/深主题对比度、Dynamic Type、VoiceOver 以及 ≥ 44×44pt 命中区。
private struct A2UIMimiChoicePickerView: View {
    let node: Node
    @Environment(\.a2uiRingsByFieldID) private var rings
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Option: Identifiable {
        let id: String
        let value: String
        let label: String
    }

    private var label: String {
        (node.string(for: "label") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isMultiSelect: Bool {
        node.string(for: "variant") == "multipleSelection"
    }

    private var isChipsStyle: Bool {
        node.string(for: "displayStyle") == "chips"
    }

    private var options: [Option] {
        if let array = node.array(for: "options") {
            return array.compactMap { element -> Option? in
                guard let dict = element as? ResolvedDictionary else { return nil }
                let label = (dict["label"] as? String)
                    ?? (dict["label"] as? DataBinding<String>)?.value
                    ?? ""
                let value = (dict["value"] as? String)
                    ?? (dict["value"] as? DataBinding<String>)?.value
                    ?? ""
                guard !value.isEmpty, !label.isEmpty else { return nil }
                return Option(id: value, value: value, label: label)
            }
        }
        if let json = node.jsonValue(for: "options"), let array = json.arrayValue {
            return array.compactMap { item in
                guard let value = item["value"]?.stringValue,
                      let label = item["label"]?.stringValue,
                      !value.isEmpty, !label.isEmpty else { return nil }
                return Option(id: value, value: value, label: label)
            }
        }
        return []
    }

    private var valueBinding: DataBinding<[String]>? {
        node.dataBinding(for: "value")
    }

    private var selectedValues: [String] {
        valueBinding?.value ?? []
    }

    private func toggleOption(_ optionValue: String) {
        guard let binding = valueBinding else { return }
        if isMultiSelect {
            var next = Set(selectedValues)
            if next.contains(optionValue) {
                next.remove(optionValue)
            } else {
                next.insert(optionValue)
            }
            let ordered = options.map(\.value).filter { next.contains($0) }
            binding.set(ordered)
        } else {
            // 单选要求始终保持一个有效选中项；重复点按已选项保持不变。
            guard selectedValues != [optionValue] else { return }
            binding.set([optionValue])
        }
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let accent = A2UISceneAccent(tint: rings[node.id]?.tint, tokens: tokens)
        let selectedSet = Set(selectedValues)

        VStack(alignment: .leading, spacing: 8) {
            if !label.isEmpty {
                Text(verbatim: label)
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
            }

            if isChipsStyle {
                A2UIFlowChipsLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                    ForEach(options) { option in
                        chipButton(for: option, isSelected: selectedSet.contains(option.value), tokens: tokens, accent: accent)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(options) { option in
                        rowButton(for: option, isSelected: selectedSet.contains(option.value), tokens: tokens, accent: accent)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .a2uiAccessibilityElement(for: node, children: .contain)
    }

    private func rowButton(for option: Option, isSelected: Bool, tokens: ThemeTokens, accent: A2UISceneAccent) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            toggleOption(option.value)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: indicatorSymbol(isSelected: isSelected))
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(isSelected ? accent.indicator : tokens.secondaryText)
                    .accessibilityHidden(true)

                Text(verbatim: option.label)
                    .font(themeStore.uiFont(.body, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(tokens.primaryText)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            .background(isSelected ? accent.selectionFill : tokens.elevatedSurface, in: shape)
            .overlay {
                shape.strokeBorder(isSelected ? accent.indicator : tokens.border, lineWidth: isSelected ? 1.25 : 0.75)
            }
            .contentShape(shape)
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(Text(verbatim: option.label))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityIdentifier("a2ui.choice.\(node.id).\(option.value)")
    }

    private func chipButton(for option: Option, isSelected: Bool, tokens: ThemeTokens, accent: A2UISceneAccent) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            toggleOption(option.value)
        } label: {
            HStack(spacing: 6) {
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .accessibilityHidden(true)
                }
                Text(verbatim: option.label)
                    .font(themeStore.uiFont(.subheadline, weight: isSelected ? .semibold : .medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(isSelected ? accent.text : tokens.primaryText)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minWidth: 44, minHeight: 44)
            .background(isSelected ? accent.fill : tokens.elevatedSurface, in: shape)
            .overlay {
                shape.strokeBorder(isSelected ? accent.fill : tokens.border, lineWidth: 0.75)
            }
            .contentShape(shape)
        }
        .buttonStyle(MimiPressButtonStyle(reduceMotion: reduceMotion))
        .accessibilityLabel(Text(verbatim: option.label))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .accessibilityIdentifier("a2ui.choice.\(node.id).\(option.value)")
    }

    private func indicatorSymbol(isSelected: Bool) -> String {
        if isMultiSelect {
            return isSelected ? "checkmark.square.fill" : "square"
        }
        return isSelected ? "largecircle.fill.circle" : "circle"
    }
}

/// Mimi 样式的 `Slider`：直接绑定官方 `DataBinding<Double>`，支持 `steps` 步进与 `@metadata.extensions.unit` 单位展示。
private struct A2UIMimiSliderView: View {
    let node: Node
    @Environment(\.a2uiRingsByFieldID) private var rings
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.colorScheme) private var colorScheme

    private var label: String {
        (node.string(for: "label") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var minValue: Double {
        node.double(for: "min") ?? 0
    }

    private var maxValue: Double {
        node.double(for: "max") ?? 100
    }

    private var stepIncrement: Double? {
        guard let steps = node.int(for: "steps"), steps > 0, maxValue > minValue else {
            return nil
        }
        let increment = (maxValue - minValue) / Double(steps)
        return increment > 0 ? increment : nil
    }

    private var unit: String? {
        let trimmed = node.extensions?["unit"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    private var sliderBinding: Binding<Double> {
        node.binding(for: "value", default: minValue)
    }

    private var formattedCurrentValue: String {
        A2UIFieldValue.number(sliderBinding.wrappedValue)
            .formattedText(
                for: .slider(min: minValue, max: maxValue, steps: node.int(for: "steps"), unit: unit),
                emptySelectionLabel: ""
            )
    }

    var body: some View {
        let tokens = themeStore.tokens(for: colorScheme)
        let accent = A2UISceneAccent(tint: rings[node.id]?.tint, tokens: tokens)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: label)
                    .font(themeStore.uiFont(.subheadline, weight: .semibold))
                    .foregroundStyle(tokens.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)

                Spacer(minLength: 8)

                Text(verbatim: formattedCurrentValue)
                    .font(themeStore.uiFont(.subheadline, weight: .semibold).monospacedDigit())
                    .foregroundStyle(accent.indicator)
                    .accessibilityHidden(true)
                    .accessibilityIdentifier("a2ui.slider.value.\(node.id)")
            }

            sliderControl
                .tint(accent.fill)
                .frame(minHeight: 44)
                .accessibilityValue(Text(verbatim: formattedCurrentValue))
                .a2uiAccessibilityControl(for: node, defaultLabel: label)
                .accessibilityIdentifier("a2ui.slider.\(node.id)")

            HStack {
                Text(verbatim: A2UIFieldValue.formatNumber(minValue))
                Spacer()
                Text(verbatim: A2UIFieldValue.formatNumber(maxValue))
            }
            .font(themeStore.uiFont(.caption).monospacedDigit())
            .foregroundStyle(tokens.conversationTertiaryText)
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var sliderControl: some View {
        let range = minValue...maxValue
        if let stepIncrement {
            Slider(value: sliderBinding, in: range, step: stepIncrement)
        } else {
            Slider(value: sliderBinding, in: range)
        }
    }
}

/// 轻量自适应换行布局，用于 `chips` 样式选项在多屏宽与 Dynamic Type 下自然折行。
private struct A2UIFlowChipsLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widestRow: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if currentX > 0 && currentX + horizontalSpacing + size.width > maxWidth {
                widestRow = max(widestRow, currentX)
                currentX = 0
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            if currentX > 0 {
                currentX += horizontalSpacing
            }
            currentX += size.width
            rowHeight = max(rowHeight, size.height)
        }

        widestRow = max(widestRow, currentX)
        return CGSize(width: proposal.width ?? widestRow, height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if currentX > bounds.minX && (currentX - bounds.minX) + horizontalSpacing + size.width > maxWidth {
                currentX = bounds.minX
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            if currentX > bounds.minX {
                currentX += horizontalSpacing
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(width: min(size.width, maxWidth), height: size.height)
            )
            currentX += size.width
            rowHeight = max(rowHeight, size.height)
        }
    }
}
