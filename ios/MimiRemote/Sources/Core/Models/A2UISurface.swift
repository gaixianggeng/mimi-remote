import Foundation

/// A resolved, inert subset of A2UI. No source JSON, arbitrary data-model values,
/// web content or outgoing actions survive decoding.
struct A2UISurface: Equatable, Sendable {
    let id: String
    let generation: Int
    let version: String
    let nodes: [String: Node]
    let fields: [Field]

    enum TextStyle: String, Equatable, Sendable {
        case h1, h2, h3, h4, h5, body, caption

        var isHeader: Bool {
            switch self {
            case .h1, .h2, .h3, .h4, .h5: true
            case .body, .caption: false
            }
        }
    }

    enum Node: Equatable, Sendable {
        case column([String])
        case row([String])
        case text(String, style: TextStyle)
        case divider
        case field(Field)
        case illustration(Illustration)
        case ring(Ring)
        case presets(Presets)
        case conditional(Branch)
    }

    struct Option: Equatable, Sendable {
        let value: String
        let label: String
    }

    struct Scale: Equatable, Sendable {
        let min: Double
        let max: Double
        let divisions: Int?

        var step: Double? { divisions.map { (max - min) / Double($0) } }

        func snapped(_ value: Double) -> Double {
            guard let step, let divisions else { return Swift.min(max, Swift.max(min, value)) }
            let index = ((value - min) / step).rounded()
            if index <= 0 { return min }
            if index >= Double(divisions) { return max }
            return min + (max - min) * index / Double(divisions)
        }

        func accepts(_ value: Double) -> Bool {
            guard value.isFinite, (min...max).contains(value) else { return false }
            guard let step else { return true }
            return abs(snapped(value) - value) <= step * 1e-7
        }
    }

    enum Value: Equatable, Sendable {
        case choices([String])
        case number(Double)
    }

    struct Field: Identifiable, Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case picker([Option], multiple: Bool)
            case slider(Scale)
            case countdown(IntervalUnit)
        }

        let id: String
        let label: String
        let path: String?
        let kind: Kind
        let initial: Value
        var chips = false

        func accepts(_ value: Value) -> Bool {
            switch (kind, value) {
            case (.picker(let options, let multiple), .choices(let selection)):
                let unique = Set(selection)
                return (multiple || selection.count <= 1) && unique.count == selection.count
                    && unique.isSubset(of: options.map(\.value))
            case (.slider(let scale), .number(let number)):
                return scale.accepts(number)
            case (.countdown(let unit), .number(let number)):
                return unit.accepts(number)
            default:
                return false
            }
        }

        func equivalent(_ lhs: Value, _ rhs: Value) -> Bool {
            switch (kind, lhs, rhs) {
            case (.slider(let scale), .number(let left), .number(let right)):
                if left == right { return true }
                if let step = scale.step { return abs(left - right) <= step * 1e-7 }
                return Self.visibleNumber(left) == Self.visibleNumber(right)
            default:
                return lhs == rhs
            }
        }

        func visibleLabels(_ value: Value) -> [String] {
            guard case .picker(let options, _) = kind, case .choices(let selection) = value else { return [] }
            return options.filter { selection.contains($0.value) }.map(\.label)
        }

        func display(_ value: Value) -> String {
            switch value {
            case .number(let number):
                if case .countdown(let unit) = kind { return unit.display(number) }
                return Self.format(number)
            case .choices: return visibleLabels(value).joined(separator: " · ")
            }
        }

        static func visibleNumber(_ value: Double) -> Double {
            (value * 1_000_000).rounded() / 1_000_000
        }

        static func format(_ value: Double) -> String {
            visibleNumber(value).formatted(.number.grouping(.never).precision(.fractionLength(0...6)))
        }
    }
}

/// The original surface is immutable. Keep only local changes, keyed by component ID.
/// A new document can replace a control's definition without silently accepting its new meaning.
struct A2UIForm: Equatable, Sendable {
    typealias Field = A2UISurface.Field
    typealias Value = A2UISurface.Value

    struct Conflict: Equatable, Sendable {
        let previous: String
        let canKeep: Bool
    }

    let surface: A2UISurface
    private(set) var edits: [String: Value] = [:]
    private(set) var conflicts: [String: Conflict] = [:]
    private(set) var clocks: [String: A2UICountdown] = [:]

    init(_ surface: A2UISurface, restoring old: Self? = nil) {
        self.surface = surface
        guard let old, old.surface.id == surface.id, old.surface.generation == surface.generation else { return }
        for field in surface.fields {
            guard case .field(let previous) = old.surface.nodes[field.id] else { continue }
            if let conflict = old.conflicts[field.id], !conflict.canKeep {
                conflicts[field.id] = conflict
                continue
            }
            let ticking = old.clocks[field.id]
            guard let edit = old.edits[field.id] ?? (ticking != nil ? previous.initial : nil) else { continue }
            let label = previous.display(edit)
            guard previous.path == field.path, previous.label == field.label, field.accepts(edit),
                  previous.intervalUnit == field.intervalUnit,
                  previous.visibleLabels(edit) == field.visibleLabels(edit) else {
                conflicts[field.id] = Conflict(previous: label, canKeep: false)
                continue
            }
            if let ticking { clocks[field.id] = ticking }
            guard !field.equivalent(edit, field.initial) else { continue }
            edits[field.id] = edit
            if !field.equivalent(previous.initial, field.initial) || old.conflicts[field.id] != nil {
                conflicts[field.id] = Conflict(previous: label, canKeep: true)
            }
        }
    }

    func value(for field: Field) -> Value {
        edits[field.id] ?? field.initial
    }

    var canQuote: Bool {
        !surface.fields.isEmpty && conflicts.isEmpty && surface.fields.allSatisfy {
            if case .choices(let values) = value(for: $0) { return !values.isEmpty }
            return true
        }
    }

    mutating func set(_ value: Value, for field: Field) {
        guard surface.nodes[field.id] == .field(field), field.accepts(value) else { return }
        if !field.equivalent(value, self.value(for: field)) { clocks[field.id] = nil }
        edits[field.id] = field.equivalent(value, field.initial) ? nil : value
        conflicts[field.id] = nil
    }

    mutating func choose(_ option: A2UISurface.Option, for field: Field) {
        guard case .picker(let options, let multiple) = field.kind, options.contains(option),
              case .choices(let current) = value(for: field) else { return }
        var values = Set(multiple ? current : [])
        if !values.insert(option.value).inserted { values.remove(option.value) }
        set(.choices(options.map(\.value).filter(values.contains)), for: field)
    }

    /// Both formats disclose exactly the same visible fields. Catalog identifiers, binding
    /// paths, hidden option values and the rest of the data model never enter the draft.
    func summary(asJSON: Bool, at now: A2UICountdown.Instant = .now) -> String? {
        guard canQuote else { return nil }
        func visible(_ field: Field) -> String {
            let text = field.display(value(for: field))
            guard let clock = clocks[field.id] else { return text }
            return text + " · " + clock.reading(at: now).description
        }
        if !asJSON {
            return surface.fields.map { "\($0.label) · \(visible($0))" }.joined(separator: "\n")
        }
        var rows = [[String: Any]]()
        for field in surface.fields {
            let value = value(for: field)
            switch value {
            case .choices:
                rows.append(["label": field.label, "value": field.visibleLabels(value)])
            case .number where field.intervalUnit != nil:
                rows.append(["label": field.label, "value": visible(field)])
            case .number(let number):
                rows.append(["label": field.label, "value": Field.visibleNumber(number)])
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

extension A2UIForm {
    func countdown(_ id: String) -> A2UICountdown? {
        guard case .field(let field) = surface.nodes[id], case .countdown(let unit) = field.kind,
              case .number(let amount) = value(for: field), unit.accepts(amount) else { return nil }
        return clocks[id] ?? A2UICountdown(seconds: Int(amount) * unit.seconds)
    }

    mutating func toggleClock(
        _ id: String, expecting phase: A2UICountdown.Phase? = nil, at now: A2UICountdown.Instant = .now
    ) {
        guard conflicts[id] == nil, var timer = countdown(id) else { return }
        // A pause tap arriving just as the clock expires must not restart it.
        if let phase, timer.reading(at: now).phase != phase { return }
        timer.toggle(at: now)
        clocks[id] = timer
    }

    func comparisonSnapshot(at now: A2UICountdown.Instant = .now) -> Self {
        var frozen = self
        frozen.clocks = clocks.mapValues { $0.snapshot(at: now) }
        return frozen
    }

    mutating func resetClock(_ id: String) {
        clocks[id] = nil
    }
}
